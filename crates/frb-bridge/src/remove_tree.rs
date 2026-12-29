//! Recursive SFTP deletion engine plus the server-side fast path. Source-only
//! private module: the FRB input is `crate::api` alone, so none of these
//! bounded types become bindings.
//!
//! A batched delete first runs one `rm -rf -- '<p1>' '<p2>' …` on the
//! session's exec channel (round trips: LSTAT per root, one exec, LSTAT per
//! root) and only falls back to the per-entry SFTP walk below when the exec
//! path is unavailable, refused or leaves roots behind. The SFTP engine
//! needs two or more round trips per entry with no overall bound, which is
//! how a multi-select with folders could stay "deleting" for minutes.
//!
//! Per-entry errors accumulate into [RemoveOutcome] instead of aborting
//! siblings; NO_SUCH_FILE at any step counts as achieved (rm -f semantics);
//! SSH_FX_FAILURE on the mutating/listing primitives gets one short back-off
//! retry; budgets produce explicit failure rows, never silent truncation.
use anyhow::{Result, bail, ensure};
use futures_util::{StreamExt, stream};
use hspterm_ssh_core::SftpSession;
use hspterm_ssh_core::SshError;
use hspterm_ssh_core::inspection::{self, InspectionError, Inspector};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;
use tokio_util::sync::CancellationToken;

/// Restricted delete-failure taxonomy crossing the bridge as a stable
/// `reason_code` plus its fixed public phrase. Raw server payloads never do.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RemoveFailureCode {
    PermissionDenied,
    Failure,
    NoSuchFile,
    NameInvalid,
    Timeout,
    Unknown,
}
impl RemoveFailureCode {
    pub fn code(self) -> &'static str {
        match self {
            Self::PermissionDenied => "PermissionDenied",
            Self::Failure => "Failure",
            Self::NoSuchFile => "NoSuchFile",
            Self::NameInvalid => "NameInvalid",
            Self::Timeout => "Timeout",
            Self::Unknown => "Unknown",
        }
    }
    fn text(self) -> &'static str {
        match self {
            Self::PermissionDenied => "权限不足",
            Self::Failure => "被占用或目录非空",
            Self::NoSuchFile => "文件已不存在（建议刷新）",
            // A lossy U+FFFD name can never address the original bytes again.
            Self::NameInvalid => "名称含非UTF-8字节，SFTP协议无法定位该文件",
            Self::Timeout => "服务器响应超时",
            Self::Unknown => "服务器拒绝",
        }
    }
}

/// One refused entry. The phrase normally mirrors the code's fixed text;
/// budget and root-guard anomalies carry their own fixed wording.
pub(crate) struct RemoveFailure {
    pub path: String,
    pub code: RemoveFailureCode,
    pub text: &'static str,
}
impl RemoveFailure {
    pub(crate) fn new(path: impl Into<String>, code: RemoveFailureCode) -> Self {
        Self {
            path: path.into(),
            code,
            text: code.text(),
        }
    }
    fn fixed(path: impl Into<String>, code: RemoveFailureCode, text: &'static str) -> Self {
        Self {
            path: path.into(),
            code,
            text,
        }
    }
    fn classified(path: impl Into<String>, error: &russh_sftp::client::error::Error) -> Self {
        Self::new(path, classify_remove_error(error))
    }
}

/// Internal accumulation mirrored into the public batch outcome.
#[derive(Default)]
pub(crate) struct RemoveOutcome {
    pub succeeded: Vec<String>,
    pub failed: Vec<RemoveFailure>,
}

/// Bounded delete budgets in the Capacity spirit of ssh-core directory.rs: a
/// limit trip becomes explicit failure rows, never silent truncation.
pub(crate) const REMOVE_MAX_ROOTS: usize = 10_000;
pub(crate) const REMOVE_MAX_ENTRIES: usize = 100_000;
const REMOVE_MAX_DEPTH: u32 = 128;
const REMOVE_RETRY_BACKOFF: std::time::Duration = std::time::Duration::from_millis(200);
const REMOVE_CAPACITY_TEXT: &str = "目录内容超过安全容量，未继续删除剩余条目";
const REMOVE_DEPTH_TEXT: &str = "目录层级超过安全深度，未继续删除该子树";
const REMOVE_ROOT_TEXT: &str = "不能删除根目录";
/// The SSH session retired while the batch ran; `rm -rf` may have removed an
/// unknown subset, so the honest report is "unconfirmed", never "nothing
/// was deleted" nor a per-entry classification the dead channel invents.
const REMOVE_SESSION_TEXT: &str = "SSH会话在删除期间已断开；删除结果未确认，请刷新后核对";
/// LSTAT probes on the one SFTP channel, multiplexed by russh-sftp's request
/// ids: bounded so a 10 000-root batch cannot open as many concurrent
/// requests, parallel so admission and verification are a few round trips.
const PROBE_PARALLELISM: usize = 8;

fn remove_no_such_file(error: &russh_sftp::client::error::Error) -> bool {
    matches!(
        error,
        russh_sftp::client::error::Error::Status(status)
            if status.status_code == russh_sftp::protocol::StatusCode::NoSuchFile
    )
}

fn remove_busy_failure(error: &russh_sftp::client::error::Error) -> bool {
    matches!(
        error,
        russh_sftp::client::error::Error::Status(status)
            if status.status_code == russh_sftp::protocol::StatusCode::Failure
    )
}

fn classify_remove_error(error: &russh_sftp::client::error::Error) -> RemoveFailureCode {
    use russh_sftp::client::error::Error as RemoteError;
    use russh_sftp::protocol::StatusCode;
    match error {
        RemoteError::Status(status) => match status.status_code {
            StatusCode::NoSuchFile => RemoveFailureCode::NoSuchFile,
            StatusCode::PermissionDenied => RemoveFailureCode::PermissionDenied,
            StatusCode::Failure
            | StatusCode::BadMessage
            | StatusCode::NoConnection
            | StatusCode::ConnectionLost => RemoveFailureCode::Failure,
            _ => RemoveFailureCode::Unknown,
        },
        RemoteError::Timeout => RemoveFailureCode::Timeout,
        _ => RemoveFailureCode::Unknown,
    }
}

pub(crate) fn remove_lossy(path: &str) -> bool {
    // The SFTP codec decodes names with from_utf8_lossy; any U+FFFD means the
    // original server bytes are no longer addressable through this protocol.
    path.contains('\u{FFFD}')
}

/// One short back-off retry on SSH_FX_FAILURE absorbs transient NAS/FUSE
/// "resource busy" moments on the mutating and listing primitives.
async fn remove_file_with_retry(
    remote: &hspterm_ssh_core::SftpSession,
    path: &str,
) -> std::result::Result<(), russh_sftp::client::error::Error> {
    match remote.remove_file(path.to_owned()).await {
        Err(error) if remove_busy_failure(&error) => {
            tokio::time::sleep(REMOVE_RETRY_BACKOFF).await;
            remote.remove_file(path.to_owned()).await
        }
        other => other,
    }
}

async fn remove_dir_with_retry(
    remote: &hspterm_ssh_core::SftpSession,
    path: &str,
) -> std::result::Result<(), russh_sftp::client::error::Error> {
    match remote.remove_dir(path.to_owned()).await {
        Err(error) if remove_busy_failure(&error) => {
            tokio::time::sleep(REMOVE_RETRY_BACKOFF).await;
            remote.remove_dir(path.to_owned()).await
        }
        other => other,
    }
}

async fn open_dir_with_retry(
    remote: &hspterm_ssh_core::SftpSession,
    path: &str,
) -> std::result::Result<russh_sftp::client::fs::ReadDirStream, russh_sftp::client::error::Error> {
    match remote.read_dir_stream(path.to_owned()).await {
        Err(error) if remove_busy_failure(&error) => {
            tokio::time::sleep(REMOVE_RETRY_BACKOFF).await;
            remote.read_dir_stream(path.to_owned()).await
        }
        other => other,
    }
}

/// One stack entry: Probe decides an entry's fate; RemoveDir runs after its
/// children, keeping the previous depth-first order. A precomputed lstat
/// result (used for the user-selected root) saves its extra round trip.
enum RemoveVisit {
    Probe(String, u32, Option<russh_sftp::protocol::FileAttributes>),
    RemoveDir(String),
}

/// Expansion result for one directory listing.
enum RemoveExpansion {
    /// Every child was queued: the caller may attempt RMDIR.
    Complete,
    /// NO_SUCH_FILE while listing: the entry is already gone (rm -f).
    Vanished,
    /// Listing refused or budget tripped: a failure row was recorded.
    Refused,
}

/// Queues the children of one verified directory. Returns
/// [RemoveExpansion::Complete] only after a fully consumed page stream, so
/// RMDIR runs exactly when the directory can actually be empty.
async fn expand_remote_directory(
    path: &str,
    depth: u32,
    mut stream: russh_sftp::client::fs::ReadDirStream,
    budget: &mut usize,
    pending: &mut Vec<RemoveVisit>,
    outcome: &mut RemoveOutcome,
) -> Result<RemoveExpansion> {
    let mut refused = None;
    let mut vanished = false;
    let mut exhausted = false;
    loop {
        match stream.next_page().await {
            Ok(Some(files)) => {
                for file in files {
                    let name = file.filename;
                    if name == "." || name == ".." {
                        continue;
                    }
                    if name.contains('/') || name.contains('\0') {
                        bail!("服务器返回无效文件名");
                    }
                    if *budget == 0 {
                        exhausted = true;
                        break;
                    }
                    *budget -= 1;
                    let child = format!("{}/{}", path.trim_end_matches('/'), name);
                    if remove_lossy(&name) {
                        outcome
                            .failed
                            .push(RemoveFailure::new(child, RemoveFailureCode::NameInvalid));
                        continue;
                    }
                    pending.push(RemoveVisit::Probe(child, depth + 1, None));
                }
            }
            Ok(None) => break,
            Err(ref error) if remove_no_such_file(error) => {
                vanished = true;
                break;
            }
            Err(error) => {
                refused = Some(RemoveFailure::classified(path, &error));
                break;
            }
        }
        if exhausted {
            break;
        }
    }
    // An incomplete stream drops with a best-effort close_nowait; the recorded
    // refusal below is what reports the real state, not the handle release.
    if let Some(failure) = refused {
        outcome.failed.push(failure);
        return Ok(RemoveExpansion::Refused);
    }
    if exhausted {
        outcome.failed.push(RemoveFailure::fixed(
            path,
            RemoveFailureCode::Unknown,
            REMOVE_CAPACITY_TEXT,
        ));
        return Ok(RemoveExpansion::Refused);
    }
    if vanished {
        outcome.succeeded.push(path.to_owned());
        return Ok(RemoveExpansion::Vanished);
    }
    Ok(RemoveExpansion::Complete)
}

/// Deletes one absolute path, recursively when [recursive]. Per-entry errors
/// accumulate in [outcome] instead of aborting siblings; NO_SUCH_FILE at any
/// step counts as achieved (rm -f semantics); the user-selected root is
/// canonicalized exactly once, and only when it is a real directory (an
/// unlinked symlink pointing to "/" stays deletable), for the root guard.
pub(crate) async fn remove_remote_tree(
    remote: &hspterm_ssh_core::SftpSession,
    root: String,
    recursive: bool,
    budget: &mut usize,
    outcome: &mut RemoveOutcome,
) -> Result<()> {
    let root = root.trim_end_matches('/').to_owned();
    if root.is_empty() {
        bail!("不能删除根目录");
    }
    let mut pending = vec![RemoveVisit::Probe(root, 0, None)];
    while let Some(visit) = pending.pop() {
        match visit {
            RemoveVisit::RemoveDir(path) => match remove_dir_with_retry(remote, &path).await {
                Ok(()) => outcome.succeeded.push(path),
                Err(ref error) if remove_no_such_file(error) => {
                    outcome.succeeded.push(path);
                }
                Err(error) => outcome.failed.push(RemoveFailure::classified(path, &error)),
            },
            RemoveVisit::Probe(path, depth, probed_attributes) => {
                if *budget == 0 {
                    outcome.failed.push(RemoveFailure::fixed(
                        path,
                        RemoveFailureCode::Unknown,
                        REMOVE_CAPACITY_TEXT,
                    ));
                    continue;
                }
                *budget -= 1;
                if depth > REMOVE_MAX_DEPTH {
                    outcome.failed.push(RemoveFailure::fixed(
                        path,
                        RemoveFailureCode::Unknown,
                        REMOVE_DEPTH_TEXT,
                    ));
                    continue;
                }
                let attributes = match probed_attributes {
                    Some(attributes) => attributes,
                    None => match remote.symlink_metadata(path.clone()).await {
                        Ok(attributes) => attributes,
                        Err(ref error) if remove_no_such_file(error) => {
                            outcome.succeeded.push(path);
                            continue;
                        }
                        Err(error) => {
                            outcome.failed.push(RemoveFailure::classified(path, &error));
                            continue;
                        }
                    },
                };
                // The user-selected root is canonicalized exactly once, and
                // only when it is a real directory: an unlinked symlink whose
                // target happens to "/" stays deletable, and a refused
                // REALPATH must never mask the delete's own classification.
                if depth == 0 && attributes.is_dir() && !attributes.is_symlink() {
                    match remote.canonicalize(path.clone()).await {
                        Ok(canonical) if canonical == "/" || canonical.is_empty() => {
                            outcome.failed.push(RemoveFailure::fixed(
                                path,
                                RemoveFailureCode::Unknown,
                                REMOVE_ROOT_TEXT,
                            ));
                            continue;
                        }
                        _ => {}
                    }
                }
                // Servers that omit permission flags make is_dir() falsely
                // report a plain file; OPENDIR probes the real type once and
                // its stream doubles as the listing.
                let mut probed = None;
                let directory = if attributes.is_dir() && !attributes.is_symlink() {
                    true
                } else if attributes.permissions.is_none() && !attributes.is_symlink() {
                    match open_dir_with_retry(remote, &path).await {
                        Ok(stream) => {
                            probed = Some(stream);
                            true
                        }
                        Err(ref error) if remove_no_such_file(error) => {
                            outcome.succeeded.push(path);
                            continue;
                        }
                        // A plain file's OPENDIR fails harmlessly: REMOVE
                        // follows and classifies the true condition.
                        Err(_) => false,
                    }
                } else {
                    false
                };
                if !directory {
                    match remove_file_with_retry(remote, &path).await {
                        Ok(()) => outcome.succeeded.push(path),
                        Err(ref error) if remove_no_such_file(error) => {
                            outcome.succeeded.push(path);
                        }
                        Err(error) => {
                            outcome.failed.push(RemoveFailure::classified(path, &error));
                        }
                    }
                    continue;
                }
                if !recursive {
                    // Single-entry mode: RMDIR alone decides emptiness.
                    pending.push(RemoveVisit::RemoveDir(path));
                    continue;
                }
                let stream = match probed {
                    Some(stream) => stream,
                    None => match open_dir_with_retry(remote, &path).await {
                        Ok(stream) => stream,
                        Err(ref error) if remove_no_such_file(error) => {
                            outcome.succeeded.push(path);
                            continue;
                        }
                        Err(error) => {
                            outcome.failed.push(RemoveFailure::classified(path, &error));
                            continue;
                        }
                    },
                };
                let stack_base = pending.len();
                let expansion =
                    expand_remote_directory(&path, depth, stream, budget, &mut pending, outcome)
                        .await?;
                if let RemoveExpansion::Complete = expansion {
                    // The children queued by the expansion sit at or above
                    // `stack_base`; parking the parent's RMDIR right below them
                    // makes LIFO processing delete every subtree entry first
                    // and the directory last, for arbitrarily deep nesting. (A
                    // plain push would RMDIR before the children — ENOTEMPTY;
                    // insert(0) would order an ancestor's RMDIR before a
                    // descendant's once a grandchild expands.)
                    // Even with failed siblings, the root RMDIR is still
                    // attempted: it classifies the final state truthfully.
                    pending.insert(stack_base, RemoveVisit::RemoveDir(path));
                }
            }
        }
    }
    Ok(())
}

/// How the server-side `rm -rf` attempt ended. Pure data, so the follow-up
/// decision ([follow_up]) is a table testable without a server.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ExecEnd {
    /// The shell accepted the request and `rm` exited 0.
    Done,
    /// The exec request was refused or `rm` exited non-zero: SFTP-only
    /// account, ForceCommand, rbash, a chroot without `rm`, or a child it
    /// could not remove. Nothing is assumed about what it removed.
    Unavailable,
    /// Another delete owns the exec lane.
    Busy,
    /// A previous exec channel on this session never retired.
    Degraded,
    /// Channel open or the command overran REMOVE_DEADLINE, or the caller's
    /// token fired. `rm` may still be running server-side.
    Unconfirmed,
    /// The SSH session is gone.
    Disconnected,
    /// No attempt: a previous attempt on this session stalled.
    Skipped,
}
impl ExecEnd {
    fn word(self) -> &'static str {
        match self {
            Self::Done => "done",
            Self::Unavailable => "unavailable",
            Self::Busy => "busy",
            Self::Degraded => "degraded",
            Self::Unconfirmed => "unconfirmed",
            Self::Disconnected => "disconnected",
            Self::Skipped => "skipped",
        }
    }
}

/// What happens to the exec-ready roots after an attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FollowUp {
    /// Nothing ran: hand the roots to the SFTP walk as they are.
    Fallback,
    /// Something may have run: LSTAT each root, then the SFTP walk for what
    /// remains (it classifies the reason per entry).
    Verify,
    /// The session is gone: stop with the unconfirmed report.
    Stop,
}
fn follow_up(end: ExecEnd) -> FollowUp {
    match end {
        ExecEnd::Done | ExecEnd::Unavailable | ExecEnd::Unconfirmed => FollowUp::Verify,
        ExecEnd::Busy | ExecEnd::Degraded | ExecEnd::Skipped => FollowUp::Fallback,
        ExecEnd::Disconnected => FollowUp::Stop,
    }
}

/// Admission for one user-selected root, shared by the single and batched
/// entry points: trims trailing slashes and refuses the entries that must
/// never be deleted whatever engine runs. A `..` component or a leading `~`
/// is refused as well: single quotes keep them literal for `rm`, but a
/// hand-edited selection must not silently mean a different directory than
/// the one the user saw listed.
pub(crate) fn admit_root(path: &str) -> Result<String> {
    let root = path.trim_end_matches('/').to_owned();
    ensure!(
        !root.is_empty() && ![".", ".."].contains(&root.as_str()),
        "不能删除根目录或当前目录入口"
    );
    ensure!(
        !root.starts_with('~') && !root.split('/').any(|part| part == ".."),
        "删除清单含不安全路径（上级目录引用或用户目录简写）；未执行删除"
    );
    Ok(root)
}

/// Whether [validate_remove_path] accepts every root, so the whole batch can
/// be one `rm -rf`. A non-exec-ready root (relative, overlong, control
/// bytes) sends the batch down the SFTP walk unchanged, never an error.
pub(crate) fn exec_ready(roots: &[String]) -> bool {
    !roots.is_empty()
        && roots.len() <= inspection::REMOVE_MAX_PATHS
        && roots
            .iter()
            .all(|root| inspection::validate_remove_path(root).is_ok())
}

/// The exec side of a batch: the session's inspector, a token that fires when
/// the session's Root retires, and the per-session memory that an attempt
/// stalled (so an account whose exec hangs pays REMOVE_DEADLINE once, not on
/// every delete).
pub(crate) struct RemoveExec<'a> {
    pub inspector: Inspector,
    pub cancel: CancellationToken,
    pub stalled: &'a AtomicBool,
}

type Stat =
    std::result::Result<russh_sftp::protocol::FileAttributes, russh_sftp::client::error::Error>;

/// LSTAT every root with at most [PROBE_PARALLELISM] requests in flight on the
/// one SFTP channel; results keep the input order. The stream yields owned
/// paths: a probe future borrowing its operand cannot cross the FRB async
/// boundary ("FnOnce is not general enough").
async fn stat_roots(remote: &SftpSession, roots: &[String]) -> Vec<Stat> {
    stream::iter(roots.iter().cloned())
        .map(|root| remote.symlink_metadata(root))
        .buffered(PROBE_PARALLELISM)
        .collect()
        .await
}

/// Stage 1 of the exec path: LSTAT every exec-ready root. An absent root is
/// achieved now (rm -f); a real directory is REALPATH'd once so a root that
/// resolves to "/" is refused exactly as the SFTP engine refuses it; any
/// other refusal becomes that root's failure row. Returns the roots that
/// still exist and may be handed to `rm`.
async fn admit_exec_roots(
    remote: &SftpSession,
    roots: &[String],
    outcome: &mut RemoveOutcome,
) -> Result<Vec<String>> {
    let mut ready = Vec::with_capacity(roots.len());
    let mut directories = Vec::new();
    for (root, stat) in roots.iter().zip(stat_roots(remote, roots).await) {
        match stat {
            Ok(attributes) if attributes.is_dir() && !attributes.is_symlink() => {
                directories.push((root.clone(), ready.len()));
                ready.push(root.clone());
            }
            Ok(_) => ready.push(root.clone()),
            Err(ref error) if remove_no_such_file(error) => outcome.succeeded.push(root.clone()),
            Err(error) => outcome.failed.push(RemoveFailure::classified(root, &error)),
        }
    }
    let canonical: Vec<std::result::Result<String, _>> = stream::iter(
        directories
            .iter()
            .map(|(root, _)| root.clone())
            .collect::<Vec<_>>(),
    )
    .map(|root| remote.canonicalize(root))
    .buffered(PROBE_PARALLELISM)
    .collect()
    .await;
    // Refused roots are removed back to front so earlier indexes stay valid.
    for ((root, index), result) in directories.iter().zip(canonical).rev() {
        if let Ok(canonical) = result
            && (canonical == "/" || canonical.is_empty())
        {
            ready.remove(*index);
            outcome.failed.push(RemoveFailure::fixed(
                root.clone(),
                RemoveFailureCode::Unknown,
                REMOVE_ROOT_TEXT,
            ));
        }
    }
    Ok(ready)
}

/// After the exec: LSTAT each root again. Absent means achieved; present or
/// unstatable goes back to the SFTP walk, which names the actual reason.
async fn verify_exec_roots(
    remote: &SftpSession,
    roots: &[String],
    outcome: &mut RemoveOutcome,
) -> Result<Vec<String>> {
    let mut remaining = Vec::new();
    for (root, stat) in roots.iter().zip(stat_roots(remote, roots).await) {
        match stat {
            Err(ref error) if remove_no_such_file(error) => outcome.succeeded.push(root.clone()),
            _ => remaining.push(root.clone()),
        }
    }
    Ok(remaining)
}

/// One `rm -rf --` over the admitted roots on the session's exec channel,
/// bounded by REMOVE_DEADLINE and the transport token; records the stage
/// and the outcome word (counts only) in the run log.
async fn run_exec(exec: &RemoveExec<'_>, roots: &[String], id: u32, generation: u64) -> ExecEnd {
    let started = Instant::now();
    crate::run_log::remote_delete("exec", roots.len(), 0, "", id, generation);
    let end = match exec
        .inspector
        .remove_paths(roots.to_vec(), exec.cancel.clone())
        .await
    {
        Ok(()) => ExecEnd::Done,
        Err(SshError::Inspection(InspectionError::Unavailable | InspectionError::Identity)) => {
            ExecEnd::Unavailable
        }
        Err(SshError::Inspection(InspectionError::Busy)) => ExecEnd::Busy,
        Err(SshError::Inspection(InspectionError::Degraded)) => ExecEnd::Degraded,
        Err(SshError::Inspection(InspectionError::Unconfirmed)) => ExecEnd::Unconfirmed,
        Err(_) => ExecEnd::Disconnected,
    };
    match end {
        ExecEnd::Done => exec.stalled.store(false, Ordering::Release),
        ExecEnd::Unconfirmed => exec.stalled.store(true, Ordering::Release),
        _ => {}
    }
    if matches!(end, ExecEnd::Unconfirmed | ExecEnd::Degraded) {
        crate::run_log::inspection("remove", exec.inspector.trace(), id, generation);
    }
    crate::run_log::remote_delete(
        "exec_end",
        roots.len(),
        started.elapsed().as_millis().min(u128::from(u64::MAX)) as u64,
        &format!(" result={}", end.word()),
        id,
        generation,
    );
    end
}

/// Deletes every root in order with one shared entry budget, mirroring the
/// result into the public batch outcome. With an exec handle the batch first
/// takes the server-side `rm -rf` path; `method` tells the UI which engine
/// actually did the work (`exec`, `exec_then_sftp`, `sftp`, or empty when
/// nothing ran), so a fallback is a visible notice rather than silence.
/// Every stage is traced in the run log with counts and elapsed time only.
pub(crate) async fn remove_remote_paths(
    remote: &SftpSession,
    roots: Vec<String>,
    recursive: bool,
    exec: Option<RemoveExec<'_>>,
    id: u32,
    generation: u64,
) -> Result<crate::api::SftpRemoveBatchOutcome> {
    let started = Instant::now();
    let elapsed = |since: Instant| since.elapsed().as_millis().min(u128::from(u64::MAX)) as u64;
    let mut outcome = RemoveOutcome::default();
    let mut budget = REMOVE_MAX_ENTRIES;
    let mut pending: Vec<String> = Vec::with_capacity(roots.len());
    for root in roots {
        // A lossy U+FFFD path can never address the original bytes; classify
        // it without a doomed request.
        if remove_lossy(&root) {
            outcome
                .failed
                .push(RemoveFailure::new(root, RemoveFailureCode::NameInvalid));
            continue;
        }
        pending.push(root);
    }
    let mut method = "";
    let mut detail = String::new();
    let ready_for_exec = recursive && exec_ready(&pending);
    if let Some(exec) = exec.as_ref().filter(|_| ready_for_exec) {
        let trace = |stage: &'static str, batch: usize, detail: &str| {
            crate::run_log::remote_delete(stage, batch, elapsed(started), detail, id, generation);
        };
        trace("start", pending.len(), " engine=exec");
        // A previous attempt on this transport overran its deadline: no exec
        // this time, the SFTP walk takes the batch (ExecEnd::Skipped keeps
        // the decision table complete). Admission still runs first so roots
        // that are already absent are achieved without a walk.
        let stalled = exec.stalled.load(Ordering::Acquire);
        let ready = admit_exec_roots(remote, &pending, &mut outcome).await?;
        trace(
            "admit",
            ready.len(),
            &format!(
                " absent={} refused={}",
                pending.len() - ready.len() - outcome.failed.len(),
                outcome.failed.len()
            ),
        );
        if ready.is_empty() {
            // Everything was already absent (or refused at admission).
            pending.clear();
            method = "exec";
        } else {
            let end = if stalled {
                trace("exec", 0, " result=skipped reason=stalled");
                ExecEnd::Skipped
            } else {
                run_exec(exec, &ready, id, generation).await
            };
            match follow_up(end) {
                FollowUp::Stop => bail!(REMOVE_SESSION_TEXT),
                FollowUp::Fallback => {
                    pending = ready;
                    method = "sftp";
                    detail = if stalled {
                        " reason=stalled"
                    } else {
                        " reason=exec_unavailable"
                    }
                    .to_owned();
                }
                FollowUp::Verify => {
                    // A session that retired under the command leaves the
                    // outcome unconfirmed; a dead channel must not invent a
                    // per-entry classification for what `rm` may have removed.
                    if exec.cancel.is_cancelled() || remote.local_io_closed() {
                        bail!(REMOVE_SESSION_TEXT);
                    }
                    let remaining = verify_exec_roots(remote, &ready, &mut outcome).await?;
                    trace("verify", remaining.len(), "");
                    if remaining.is_empty() {
                        pending.clear();
                        method = "exec";
                    } else {
                        pending = remaining;
                        method = "exec_then_sftp";
                    }
                }
            }
        }
    } else {
        let engine = if exec.is_some() {
            "sftp_unready"
        } else {
            "sftp_noexec"
        };
        crate::run_log::remote_delete(
            "start",
            pending.len(),
            0,
            &format!(" engine={engine}"),
            id,
            generation,
        );
        if !pending.is_empty() {
            method = "sftp";
        }
    }
    if method == "sftp" || method == "exec_then_sftp" {
        crate::run_log::remote_delete(
            "fallback",
            pending.len(),
            elapsed(started),
            &format!(" from={method}{detail}"),
            id,
            generation,
        );
    }
    for root in pending {
        remove_remote_tree(remote, root, recursive, &mut budget, &mut outcome).await?;
    }
    crate::run_log::remote_delete(
        "done",
        outcome.succeeded.len() + outcome.failed.len(),
        elapsed(started),
        &format!(" failed={} method={method}", outcome.failed.len()),
        id,
        generation,
    );
    Ok(crate::api::SftpRemoveBatchOutcome {
        succeeded: outcome.succeeded,
        failed: outcome
            .failed
            .iter()
            .map(|failure| crate::api::SftpRemoveFailure {
                path: failure.path.clone(),
                reason_code: failure.code.code().to_owned(),
                reason_text: failure.text.to_owned(),
            })
            .collect(),
        method: method.to_owned(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn admission_refuses_root_entries_and_parent_references_for_both_engines() {
        for path in ["/", "//", ".", "..", "~/x", "~", "/a/../b", "/a/b/../../c"] {
            assert!(admit_root(path).is_err(), "{path:?}");
        }
        assert_eq!(admit_root("/home/user/dir/").unwrap(), "/home/user/dir");
        assert_eq!(
            admit_root("/home/user/..hidden").unwrap(),
            "/home/user/..hidden"
        );
        assert_eq!(admit_root("/home/user/it's").unwrap(), "/home/user/it's");
        assert_eq!(admit_root("/home/~weird").unwrap(), "/home/~weird");
    }

    #[test]
    fn only_fully_validated_absolute_batches_take_the_exec_path() {
        let ok = vec![
            "/a".to_owned(),
            "/b/c d.txt".to_owned(),
            "/b/it's".to_owned(),
        ];
        assert!(exec_ready(&ok));
        assert!(!exec_ready(&[]));
        assert!(!exec_ready(&["relative".to_owned(), "/a".to_owned()]));
        assert!(!exec_ready(&["/a\n".to_owned()]));
        assert!(!exec_ready(&["/a/../b".to_owned()]));
        assert!(!exec_ready(&["/".to_owned()]));
        let long = format!("/{}", "x".repeat(inspection::REMOVE_MAX_PATH_BYTES));
        assert!(!exec_ready(&[long]));
        // The command-size bound lives in the command builder; a wide but
        // valid batch is still exec-ready and is refused there, which the
        // bridge surfaces as Unavailable and falls back.
        let many: Vec<String> = (0..=inspection::REMOVE_MAX_PATHS)
            .map(|i| format!("/tmp/{i}"))
            .collect();
        assert!(!exec_ready(&many));
    }

    /// The decision table: only a dead session stops the batch; a refused,
    /// busy or skipped exec goes straight to the SFTP walk; an attempt that
    /// may have run (ok, non-zero exit, or timed out with `rm` possibly
    /// still running) is verified first and what remains falls back.
    #[test]
    fn exec_outcomes_decide_fallback_verification_or_stop() {
        assert_eq!(follow_up(ExecEnd::Done), FollowUp::Verify);
        assert_eq!(follow_up(ExecEnd::Unavailable), FollowUp::Verify);
        assert_eq!(follow_up(ExecEnd::Unconfirmed), FollowUp::Verify);
        assert_eq!(follow_up(ExecEnd::Busy), FollowUp::Fallback);
        assert_eq!(follow_up(ExecEnd::Degraded), FollowUp::Fallback);
        assert_eq!(follow_up(ExecEnd::Skipped), FollowUp::Fallback);
        assert_eq!(follow_up(ExecEnd::Disconnected), FollowUp::Stop);
    }

    #[test]
    fn outcome_words_are_fixed_and_logged_without_paths() {
        for (end, word) in [
            (ExecEnd::Done, "done"),
            (ExecEnd::Unavailable, "unavailable"),
            (ExecEnd::Busy, "busy"),
            (ExecEnd::Degraded, "degraded"),
            (ExecEnd::Unconfirmed, "unconfirmed"),
            (ExecEnd::Disconnected, "disconnected"),
            (ExecEnd::Skipped, "skipped"),
        ] {
            assert_eq!(end.word(), word);
        }
        crate::run_log::remote_delete("start", 5, 0, " engine=exec", 1, 1);
        crate::run_log::remote_delete("done", 5, 1200, " failed=0 method=exec", 1, 1);
        let out = crate::run_log::export();
        let line = |needle: &str| {
            out.lines()
                .rfind(|line| line.contains(needle))
                .unwrap_or_default()
                .to_owned()
        };
        assert!(
            line("stage=start").contains("batch=5 elapsedMs=0 engine=exec terminal=1 generation=1")
        );
        assert!(line("stage=done").contains("batch=5 elapsedMs=1200 failed=0 method=exec"));
    }
}
