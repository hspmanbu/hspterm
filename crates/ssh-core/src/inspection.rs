//! Explicit, bounded inspection of the original SSH Transport. No arbitrary PTY input,
//! automatic SSH connection or arbitrary remote exec API. The visible tmux
//! history rail polls bounded metadata on its explicitly attached Transport.
use crate::{Client, SshError};
use russh::{Channel, ChannelMsg, client};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashSet,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio::sync::{Semaphore, oneshot};
use tokio_util::sync::CancellationToken;

const SCRIPT: &str = include_str!("inspection/probe.py");
const OUTPUT_LIMIT: usize = 256 * 1024;
const DEADLINE: Duration = Duration::from_secs(8);
/// Bounded CHANNEL_OPEN wait. A peer that never ACKs an open must not pin
/// admission (and the sampling lane) indefinitely; the pending open request
/// is abandoned and the permit released. Strictly inside the caller's
/// `deadline + 2s` receive bound for short actions.
const OPEN_DEADLINE: Duration = Duration::from_secs(9);
/// How long a channel whose CLOSE was not acknowledged in time keeps being
/// watched for the peer's retirement. OpenSSH acknowledges CHANNEL_CLOSE for
/// a session channel only after its command has exited (verified against a
/// real sshd), so a probe that overran `DEADLINE` always lands here; the
/// acknowledgement normally follows within seconds of the remote command's
/// own exit. No admission is held while waiting.
const RETIRE_DEADLINE: Duration = Duration::from_secs(60);
/// One server-side `rm -rf --` for a whole delete batch. SFTP's per-entry
/// REMOVE/RMDIR walk needs two or more round trips per entry and has no
/// overall bound, which is how a multi-select with folders stayed "deleting"
/// for minutes. Operands are validated absolute paths only; the batch is
/// one command on one channel.
pub const REMOVE_MAX_PATHS: usize = 10_000;
/// Longer operands fall back to the SFTP walk on the bridge side.
pub const REMOVE_MAX_PATH_BYTES: usize = 4096;
/// russh serializes the exec request as one SSH packet; a packet past the
/// peer's 256 KiB limit is a protocol violation that drops the connection.
pub const REMOVE_MAX_COMMAND_BYTES: usize = 64 * 1024;
/// `rm -rf` of any realistic tree finishes in seconds; past this the channel
/// is abandoned (parked until the peer retires it) and the caller verifies.
pub const REMOVE_DEADLINE: Duration = Duration::from_secs(60);
// The command bound must stay well inside OpenSSH's 256 KiB packet limit.
const _: () = assert!(REMOVE_MAX_COMMAND_BYTES < 256 * 1024);

/// Bounded, address-free record of how the last action on this Root ended
/// and how long the inspector has been parked. Numbers and fixed words only.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct InspectionTrace {
    /// `"ok"`: the channel was retired in time. Otherwise why the caller's
    /// result was not confirmed: `"deadline"` (the command overran), or
    /// `"cancelled"` (a local cancellation abandoned it).
    pub stage: &'static str,
    /// Milliseconds the caller waited for the answer.
    pub waited_ms: u64,
    /// SipHash of the local channel number: lets one log correlate the
    /// probe and its late retirement without exposing an address or id.
    pub channel: u64,
    /// Whether the peer's CLOSE is still outstanding.
    pub degraded: bool,
    /// For how long, in milliseconds, when `degraded` is set.
    pub degraded_for_ms: Option<u64>,
    /// Milliseconds after the close was sent until the late acknowledgement
    /// retired the channel, when that happened.
    pub late_ack_ms: Option<u64>,
}

fn channel_hash(id: russh::ChannelId) -> u64 {
    use std::hash::Hasher;
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    hasher.write_u64(u64::from(id.number()));
    hasher.finish()
}
#[derive(Debug, thiserror::Error)]
pub enum InspectionError {
    #[error("远端检查正在处理或等待旧通道结束；未开始新请求")]
    Busy,
    #[error("远端检查通道未释放；已暂停检查，建议重连会话后重试")]
    Degraded,
    #[error("远端资源检查不可用或响应无效；需要 Linux procfs 与 Python 3")]
    Unavailable,
    #[error("远端检查已取消或超时；原 SSH 不会自动重连，结束进程结果可能未确认")]
    Unconfirmed,
    #[error("进程身份无效或原列表已过期；未开始发送信号")]
    Identity,
}
/// Cell geometry from the displayed frame; only bounded arrow-key movement.
#[derive(Clone, Serialize)]
pub struct CursorMove {
    pub column: u16,
    pub row: u16,
    pub cursor_column: u16,
    pub cursor_row: u16,
    pub steps: u16,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Sample {
    pub version: u32,
    pub boot: String,
    pub millis: u64,
    pub cpu_total: u64,
    pub cpu_idle: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cpu_iowait: Option<u64>,
    pub memory_total: u64,
    pub memory_available: u64,
    pub disk_total: u64,
    pub disk_available: u64,
    #[serde(default)]
    pub network: String,
    pub rx: u64,
    pub tx: u64,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Process {
    pub pid: u32,
    pub name: String,
    pub state: String,
    pub start: u64,
    pub ticks: u64,
    pub rss: u64,
    pub uid: u32,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Processes {
    pub version: u32,
    pub boot: String,
    pub processes: Vec<Process>,
    pub truncated: bool,
    pub skipped: u32,
    pub can_signal: bool,
}
fn valid_boot(value: &str) -> bool {
    value.len() == 36
        && value.bytes().enumerate().all(|(i, c)| {
            if [8, 13, 18, 23].contains(&i) {
                c == b'-'
            } else {
                c.is_ascii_hexdigit() && !c.is_ascii_uppercase()
            }
        })
}
impl Sample {
    fn parse(raw: &[u8]) -> Result<Self, InspectionError> {
        let result: Self = serde_json::from_slice(raw).map_err(|_| InspectionError::Unavailable)?;
        if result.version != 1
            || !valid_boot(&result.boot)
            || result.network.len() > 2048
            || !result
                .network
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"_.-:,".contains(&c))
            || result.cpu_idle > result.cpu_total
            || result.cpu_iowait.is_some_and(|wait| wait > result.cpu_idle)
            || result.memory_total == 0
            || result.memory_available > result.memory_total
            || result.disk_total == 0
            || result.disk_available > result.disk_total
        {
            return Err(InspectionError::Unavailable);
        }
        Ok(result)
    }
}
impl Processes {
    fn parse(raw: &[u8]) -> Result<Self, InspectionError> {
        let result: Self = serde_json::from_slice(raw).map_err(|_| InspectionError::Unavailable)?;
        let mut ids = HashSet::new();
        if result.version != 1
            || !valid_boot(&result.boot)
            || result.processes.len() > 512
            || result.skipped > 4096
            || result.processes.iter().any(|p| {
                p.pid == 0
                    || !ids.insert(p.pid)
                    || p.name.len() > 256
                    || p.name.chars().any(|c| {
                        c.is_control()
                            || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
                    })
                    || p.state.len() != 1
                    || !matches!(
                        p.state.as_str(),
                        "R" | "S" | "D" | "Z" | "T" | "t" | "X" | "x" | "K" | "W" | "P" | "I"
                    )
            })
        {
            return Err(InspectionError::Unavailable);
        }
        Ok(result)
    }
}
// Only this private typed enum can become a command; callers cannot supply a
// shell script, path, signal number, command name or unquoted remote text.
enum Action {
    Sample,
    Processes,
    ServerCopy(String),
    TmuxHistory(String),
    TmuxClick(String),
    DirSize(String),
    /// One `rm -rf --` over validated absolute paths: the batched remote
    /// delete. Every operand is re-validated by [command]; the bridge admits
    /// and verifies the paths on SFTP before and after.
    Remove(Vec<String>),
    Terminate {
        pid: u32,
        start: u64,
        boot: String,
    },
}
/// Which admission lane an action takes and how long its command may run.
/// Deletion owns a third one-slot lane: a slow DirSize/ServerCopy walk must
/// not turn a user-confirmed delete into the slow SFTP fallback, and a
/// running `rm -rf` must not block sampling or history reads either.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Lane {
    Short { queued: bool },
    Long,
    Remove,
}
fn lane(action: &Action) -> Lane {
    match action {
        Action::ServerCopy(_) | Action::DirSize(_) => Lane::Long,
        Action::Remove(_) => Lane::Remove,
        _ => Lane::Short {
            queued: matches!(action, Action::Sample | Action::TmuxClick(_)),
        },
    }
}
fn deadline(action: &Action) -> Duration {
    match lane(action) {
        Lane::Long => Duration::from_secs(120),
        Lane::Remove => REMOVE_DEADLINE,
        Lane::Short { .. } => DEADLINE,
    }
}
/// A delete operand fit for `rm -rf`: an absolute POSIX path without
/// control bytes, a `..` component or a leading `~` (never expanded by the
/// remote shell here, but refused so a hand-edited selection cannot mean a
/// different directory than the one listed), and not the root itself.
pub fn validate_remove_path(path: &str) -> Result<(), InspectionError> {
    let trimmed = path.trim_end_matches('/');
    if !trimmed.starts_with('/')
        || trimmed.is_empty()
        || path.len() > REMOVE_MAX_PATH_BYTES
        || path.starts_with('~')
        || path.split('/').any(|component| component == "..")
        || path.bytes().any(|b| b < 0x20 || b == 0x7f)
    {
        return Err(InspectionError::Identity);
    }
    Ok(())
}
fn command(action: &Action) -> Result<String, InspectionError> {
    if let Action::TmuxHistory(request) | Action::TmuxClick(request) = action {
        if request.is_empty()
            || request.len() > 4096
            || !request.bytes().all(|b| b.is_ascii_hexdigit())
        {
            return Err(InspectionError::Identity);
        }
        return Ok(format!(
            "python3 -I -S -c '{}' {request}",
            include_str!("inspection/tmux_history.py").replace('\'', "'\\''")
        ));
    }

    if let Action::DirSize(path) = action {
        // Fixed script, plain argv: the path is never interpolated into a
        // shell string, and only an absolute POSIX path is accepted.
        if !path.starts_with('/')
            || path.len() > 16384
            || path.contains('\u{0000}')
            || path.bytes().any(|b| b < 0x20)
        {
            return Err(InspectionError::Identity);
        }
        // No `--` separator: with -c, python passes the remaining argv to the
        // script verbatim and a literal "--" would arrive as sys.argv[1],
        // breaking every invocation (2026-11-06: this exact bug silently
        // forced the slow SFTP fallback). The path is single-quoted as one
        // shell word and validated above.
        return Ok(format!(
            "python3 -I -S -c '{}' {}",
            include_str!("inspection/dir_size.py").replace('\'', "'\\''"),
            path.replace('\'', "'\\''"),
        ));
    }
    if let Action::ServerCopy(request) = action {
        if request.len() > 200_000 || !request.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(InspectionError::Identity);
        }
        return Ok(format!(
            "python3 -I -S -c '{}' {request}",
            include_str!("inspection/server_copy.py").replace('\'', "'\\''"),
        ));
    }
    if let Action::Remove(paths) = action {
        // `--` ends option parsing, so a leading '-' cannot turn an operand
        // into a flag; each path is one single-quoted word with any inner
        // quote closed, escaped and reopened (`'\''`), which every POSIX
        // shell (sh/bash/dash/zsh/ksh and fish alike) reads back literally.
        // Nothing else of the path is interpreted: no tilde, parameter,
        // command or arithmetic expansion happens inside single quotes.
        if paths.is_empty() || paths.len() > REMOVE_MAX_PATHS {
            return Err(InspectionError::Identity);
        }
        let mut script = String::from("rm -rf --");
        for path in paths {
            validate_remove_path(path)?;
            script.push_str(" '");
            script.push_str(&path.replace('\'', "'\\''"));
            script.push('\'');
        }
        if script.len() > REMOVE_MAX_COMMAND_BYTES {
            return Err(InspectionError::Identity);
        }
        return Ok(script);
    }
    let args = match action {
        Action::Sample => "sample".into(),
        Action::Processes => "processes".into(),
        Action::Terminate { pid, start, boot } if *pid > 1 && *start > 0 && valid_boot(boot) => {
            format!("terminate {pid} {start} {boot}")
        }
        _ => return Err(InspectionError::Identity),
    };
    Ok(format!(
        "python3 -I -S -c '{}' {args}",
        SCRIPT.replace('\'', "'\\''")
    ))
}
/// Two independent one-slot lanes per Transport: short probes (sample,
/// history, processes, terminate) and long tasks (DirSize/ServerCopy). An
/// unacknowledged channel-open is abandoned after OPEN_DEADLINE; a channel
/// whose CLOSE is never acknowledged parks the Inspector degraded instead of
/// holding its lane. Totals from the fixed server-side size walk.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DirectorySize {
    pub size: u64,
    pub files: u64,
    pub directories: u64,
}

#[derive(Clone)]
pub struct Inspector {
    handle: Arc<client::Handle<Client>>,
    transport: CancellationToken,
    /// Short probes (sample/history/processes/terminate): one at a time.
    slot: Arc<Semaphore>,
    /// Long tasks (DirSize/ServerCopy): one at a time on their own lane so a
    /// 120s walk cannot starve periodic sampling and tmux history reads.
    long_slot: Arc<Semaphore>,
    /// Batched `rm -rf` deletes: one at a time, independent of both other
    /// lanes so a slow walk never forces a delete onto the SFTP fallback.
    remove_slot: Arc<Semaphore>,
    sample_waiter: Arc<Semaphore>,
    /// Set when a completed action's channel never acknowledged CLOSE. Later
    /// actions report the definite Degraded error instead of endless Busy;
    /// only a recovery probe fully retiring its channel (or a rebuilt Root)
    /// clears it. Shared by every clone of this Root's inspector.
    degraded: Arc<AtomicBool>,
    /// When the current degraded state began (per Root, reset on recovery).
    parked_at: Arc<parking_lot::Mutex<Option<std::time::Instant>>>,
    /// How the last action on this Root ended; diagnostics only.
    trace: Arc<parking_lot::Mutex<InspectionTrace>>,
    tmux: Arc<parking_lot::Mutex<Option<crate::tmux::Identity>>>,
    readonly: bool,
}
impl Inspector {
    pub(crate) fn new(
        handle: Arc<client::Handle<Client>>,
        transport: CancellationToken,
        tmux: Option<crate::tmux::Identity>,
        readonly: bool,
    ) -> Self {
        Self {
            handle,
            transport,
            slot: Arc::new(Semaphore::new(1)),
            long_slot: Arc::new(Semaphore::new(1)),
            remove_slot: Arc::new(Semaphore::new(1)),
            sample_waiter: Arc::new(Semaphore::new(1)),
            degraded: Arc::new(AtomicBool::new(false)),
            parked_at: Arc::new(parking_lot::Mutex::new(None)),
            trace: Arc::new(parking_lot::Mutex::new(InspectionTrace::default())),
            tmux: Arc::new(parking_lot::Mutex::new(tmux)),
            readonly,
        }
    }
    /// Whether a channel this Root opened is still awaiting the peer's CLOSE.
    /// While parked, only a sample is admitted (as the explicit recovery
    /// probe); other actions report `Degraded`.
    pub fn degraded(&self) -> bool {
        self.degraded.load(Ordering::Acquire)
    }
    /// Bounded diagnostics of the last action (numbers and fixed words).
    pub fn trace(&self) -> InspectionTrace {
        let mut trace = *self.trace.lock();
        trace.degraded = self.degraded.load(Ordering::Acquire);
        trace.degraded_for_ms = match (*self.parked_at.lock(), trace.degraded) {
            (Some(since), true) => {
                Some(since.elapsed().as_millis().min(u128::from(u64::MAX)) as u64)
            }
            _ => None,
        };
        trace
    }
    fn record(&self, stage: &'static str, channel: u64, waited: Duration) {
        *self.trace.lock() = InspectionTrace {
            stage,
            waited_ms: waited.as_millis().min(u128::from(u64::MAX)) as u64,
            channel,
            ..InspectionTrace::default()
        };
    }
    fn park(&self) {
        *self.parked_at.lock() = Some(std::time::Instant::now());
        self.degraded.store(true, Ordering::Release);
    }
    fn unpark(&self, late_ack_ms: Option<u64>) {
        *self.parked_at.lock() = None;
        let mut trace = self.trace.lock();
        trace.late_ack_ms = late_ack_ms;
        if late_ack_ms.is_some() {
            // The late acknowledgement retired the channel that overran.
            trace.stage = "retired";
        }
        self.degraded.store(false, Ordering::Release);
    }
    pub(crate) fn clear_tmux(&self) {
        self.tmux.lock().take();
    }
    /// A caller-owned cancellation bound to this inspector's original
    /// Transport Root: it fires when the session retires that generation
    /// (close or reconnect), aborting bound long actions instead of letting
    /// them run to their full deadline on a dead Root.
    pub fn transport_cancel(&self) -> CancellationToken {
        self.transport.child_token()
    }
    pub(crate) async fn wait_closed(&self) {
        // Called only AFTER original Root cancellation. Pending open workers
        // then retire; this does not wait for a peer that can no longer reply.
        let (short, long, remove) = (
            self.slot.acquire(),
            self.long_slot.acquire(),
            self.remove_slot.acquire(),
        );
        tokio::pin!(short, long, remove);
        let _ = (&mut short).await;
        let _ = (&mut long).await;
        let _ = (&mut remove).await;
    }
    async fn execute(
        &self,
        action: Action,
        cancel: CancellationToken,
    ) -> Result<Vec<u8>, SshError> {
        let deadline = deadline(&action);
        let command = command(&action)?;
        let started = std::time::Instant::now();
        if self.transport.is_cancelled() || self.handle.is_closed() {
            return Err(SshError::Disconnected);
        }
        if cancel.is_cancelled() {
            return Err(InspectionError::Unconfirmed.into());
        }
        // A channel whose CLOSE was never acknowledged parks this Inspector:
        // every later action reports the definite Degraded state instead of
        // endless Busy retries. A sample is still admitted as the explicit
        // recovery probe; only its fully retired channel (or a rebuilt Root)
        // clears the state.
        if self.degraded.load(Ordering::Acquire) && !matches!(action, Action::Sample) {
            return Err(InspectionError::Degraded.into());
        }
        // Short probes, long walks and deletes take separate one-slot lanes
        // so none can starve another: a long DirSize/ServerCopy never turns
        // a delete into the SFTP fallback, and a running `rm -rf` never
        // blocks sampling or history reads.
        let (slot, queued) = match lane(&action) {
            Lane::Long => (&self.long_slot, false),
            Lane::Remove => (&self.remove_slot, false),
            Lane::Short { queued } => (&self.slot, queued),
        };
        let permit =
            acquire_slot(slot, &self.sample_waiter, queued, &cancel, &self.transport).await?;
        let local = cancel.child_token();
        let _lifetime = crate::transport::Lifetime(local.clone());
        let worker_cancel = local.clone();
        let root = self.transport.clone();
        let handle = self.handle.clone();
        let this = self.clone();
        let (send, receive) = oneshot::channel();
        tokio::spawn(async move {
            let _permit = permit;
            let result = async {
                let mut channel = tokio::select! {
                    biased;
                    _ = root.cancelled() => return Err(SshError::Disconnected),
                    // Local cancellation abandons the pending open too: the
                    // permit is released instead of waiting for a late ACK.
                    _ = worker_cancel.cancelled() => return Err(InspectionError::Unconfirmed.into()),
                    // Bounded CHANNEL_OPEN: an unacknowledged open is abandoned
                    // (dropping the reply receiver) and admission released.
                    opened = tokio::time::timeout(OPEN_DEADLINE, handle.channel_open_session_flow_controlled()) => {
                        match opened {
                            Ok(result) => result?,
                            Err(_unacknowledged) => return Err(InspectionError::Unconfirmed.into()),
                        }
                    }
                };
                // Never abandon an owned channel on local timeout: once the
                // open is confirmed, cancellation drops only this channel.
                let mut peer_closed = false;
                let result = tokio::select! {
                    biased;
                    _ = root.cancelled() => Err(SshError::Disconnected),
                    _ = worker_cancel.cancelled() => Err(InspectionError::Unconfirmed.into()),
                    result = tokio::time::timeout(deadline, collect(&mut channel, &command, &mut peer_closed)) => result.unwrap_or_else(|_| Err(InspectionError::Unconfirmed.into())),
                };
                if root.is_cancelled() {
                    return result;
                }
                // `deadline` fired with the remote command still running.
                let overran = !worker_cancel.is_cancelled()
                    && matches!(result, Err(SshError::Inspection(InspectionError::Unconfirmed)));
                this.record(
                    if overran {
                        "deadline"
                    } else if worker_cancel.is_cancelled() {
                        "cancelled"
                    } else {
                        "ok"
                    },
                    channel_hash(channel.id()),
                    started.elapsed(),
                );
                // Sending CLOSE only queues it. Require peer retirement as
                // well before admitting another exec on this original Root.
                let closed_at = std::time::Instant::now();
                let closed = tokio::select! {
                    _ = root.cancelled() => false,
                    value = tokio::time::timeout(Duration::from_secs(2), close_channel(&mut channel, peer_closed)) => matches!(value, Ok(Ok(()))),
                };
                if root.is_cancelled() {
                    return result;
                }
                if closed {
                    // A fully retired channel proves the inspection path works
                    // again; this also clears a previous parked state when the
                    // admitted action was the recovery probe.
                    this.unpark(None);
                    return result;
                }
                // The peer has not acknowledged CLOSE. Release admission now
                // and park: later actions get the definite Degraded error
                // (never Busy) instead of piling exec channels on a server
                // that is not retiring them. OpenSSH acknowledges the close of
                // a session channel only once its command has exited (a real
                // sshd never ACKs a running `sleep`), which is exactly the
                // state a deadline hit leaves behind — so keep listening on
                // this channel (no admission held) and unpark as soon as the
                // late acknowledgement arrives, instead of dropping the only
                // receiver that could ever observe it.
                this.park();
                let watcher = this.clone();
                tokio::spawn(async move {
                    let acked = tokio::select! {
                        _ = root.cancelled() => None,
                        value = tokio::time::timeout(RETIRE_DEADLINE, close_channel(&mut channel, peer_closed)) => {
                            matches!(value, Ok(Ok(()))).then(|| closed_at.elapsed())
                        }
                    };
                    if let Some(took) = acked {
                        watcher.unpark(Some(took.as_millis().min(u128::from(u64::MAX)) as u64));
                    }
                    // Otherwise the channel is dropped still unacknowledged:
                    // the Root stays parked until a recovery probe retires its
                    // own channel or the Root is rebuilt.
                });
                Err(InspectionError::Unconfirmed.into())
            }.await;
            // The reply certifies local channel retirement. Release admission
            // before waking a caller that can immediately submit another action.
            drop(_permit);
            drop(send.send(result));
        });
        tokio::select! {
            biased;
            _ = self.transport.cancelled() => Err(SshError::Disconnected),
            _ = local.cancelled() => Err(InspectionError::Unconfirmed.into()),
            result = tokio::time::timeout(deadline + Duration::from_secs(2), receive) => result.map_err(|_| InspectionError::Unconfirmed)?.map_err(|_| InspectionError::Unconfirmed)?,
        }
    }
    /// Only a fixed server-side file copier, never arbitrary shell commands.
    /// The bridge owns the SFTP namespace marker and validates these fields.
    /// Server-local directory size for the properties dialog: one fixed
    /// read-only python walk (same execution model as the server copy), a
    /// single round trip instead of per-directory SFTP listings.
    pub async fn directory_size(
        &self,
        path: &str,
        cancel: CancellationToken,
    ) -> Result<DirectorySize, SshError> {
        let raw = self
            .execute(Action::DirSize(path.to_owned()), cancel)
            .await?;
        let line = raw
            .split(|&b| b == b'\n')
            .rev()
            .find(|line| line.starts_with(b"{"))
            .ok_or(InspectionError::Unconfirmed)?;
        let value: serde_json::Value =
            serde_json::from_slice(line).map_err(|_| InspectionError::Unconfirmed)?;
        if value.get("error").is_some() {
            return Err(InspectionError::Unavailable.into());
        }
        let pick = |key: &str| {
            value
                .get(key)
                .and_then(serde_json::Value::as_u64)
                .ok_or(InspectionError::Unconfirmed)
        };
        Ok(DirectorySize {
            size: pick("size")?,
            files: pick("files")?,
            directories: pick("dirs")?,
        })
    }

    pub async fn copy_file(
        &self,
        request: serde_json::Value,
        cancel: CancellationToken,
    ) -> Result<(), SshError> {
        let nonce = request
            .get("nonce")
            .and_then(serde_json::Value::as_str)
            .filter(|value| {
                value.len() == 64
                    && value
                        .bytes()
                        .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
            })
            .ok_or(InspectionError::Identity)?;
        let acknowledgement = format!("\nHSPTERM_SERVER_COPY_V1_{nonce}\n");
        let payload = serde_json::to_vec(&request).map_err(|_| InspectionError::Identity)?;
        let hex: String = payload.iter().map(|b| format!("{b:02x}")).collect();
        let result = self.execute(Action::ServerCopy(hex), cancel).await?;
        if !result
            .windows(acknowledgement.len())
            .any(|part| part == acknowledgement.as_bytes())
        {
            return Err(InspectionError::Unconfirmed.into());
        }
        Ok(())
    }
    /// Removes every validated absolute path server-side with one
    /// `rm -rf --` on one exec channel. Success means the shell accepted the
    /// request and `rm` exited 0; it does NOT by itself prove that every
    /// operand is gone, so the caller verifies each path afterwards (an
    /// SFTP-only account, `ForceCommand`, rbash or a chroot without `rm`
    /// ends as `Unavailable`, a stalled exec as `Unconfirmed`).
    pub async fn remove_paths(
        &self,
        paths: Vec<String>,
        cancel: CancellationToken,
    ) -> Result<(), SshError> {
        self.execute(Action::Remove(paths), cancel).await?;
        Ok(())
    }
    /// Uses the identity remembered at attach, never a caller-supplied session.
    pub async fn tmux_history(
        &self,
        pane: Option<String>,
        offset: Option<u32>,
        cancel: CancellationToken,
    ) -> Result<serde_json::Value, SshError> {
        self.tmux_request(pane, offset, None, cancel).await
    }
    pub async fn tmux_click_cursor(
        &self,
        pane: String,
        click: CursorMove,
        cancel: CancellationToken,
    ) -> Result<serde_json::Value, SshError> {
        self.tmux_request(Some(pane), None, Some(click), cancel)
            .await
    }
    async fn tmux_request(
        &self,
        pane: Option<String>,
        offset: Option<u32>,
        click: Option<CursorMove>,
        cancel: CancellationToken,
    ) -> Result<serde_json::Value, SshError> {
        let moving = click.is_some();
        let identity = self
            .tmux
            .lock()
            .clone()
            .ok_or(InspectionError::Unavailable)?;
        if (offset.is_some() || moving)
            && (self.readonly
                || pane.as_ref().is_none_or(|p| {
                    p.len() < 2
                        || !p.starts_with('%')
                        || p.len() > 13
                        || !p[1..].bytes().all(|b| b.is_ascii_digit())
                }))
        {
            return Err(InspectionError::Identity.into());
        }
        let mut request = serde_json::to_value(identity).map_err(|_| InspectionError::Identity)?;
        request["pane"] = serde_json::json!(pane);
        request["offset"] = serde_json::json!(offset);
        request["readonly"] = serde_json::json!(self.readonly);
        request["click"] = serde_json::to_value(click).map_err(|_| InspectionError::Identity)?;
        let payload = serde_json::to_vec(&request).map_err(|_| InspectionError::Identity)?;
        let hex = payload.iter().map(|b| format!("{b:02x}")).collect();
        let action = if moving {
            Action::TmuxClick(hex)
        } else {
            Action::TmuxHistory(hex)
        };
        let output = self.execute(action, cancel).await?;
        let line = output
            .split(|b| *b == b'\n')
            .rev()
            .find(|l| !l.is_empty())
            .ok_or(InspectionError::Unavailable)?;
        serde_json::from_slice(line).map_err(|_| InspectionError::Unavailable.into())
    }
    pub async fn sample(&self, cancel: CancellationToken) -> Result<Sample, SshError> {
        Ok(Sample::parse(&self.execute(Action::Sample, cancel).await?)?)
    }
    pub async fn processes(&self, cancel: CancellationToken) -> Result<Processes, SshError> {
        Ok(Processes::parse(
            &self.execute(Action::Processes, cancel).await?,
        )?)
    }
    /// The application must bind this frozen identity to an unexpired list and
    /// receive explicit consent. SIGTERM ACK does NOT prove process exit.
    pub async fn terminate(
        &self,
        process: &Process,
        boot: &str,
        cancel: CancellationToken,
    ) -> Result<(), SshError> {
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Reply {
            version: u32,
            sent: bool,
        }
        let raw = self
            .execute(
                Action::Terminate {
                    pid: process.pid,
                    start: process.start,
                    boot: boot.into(),
                },
                cancel,
            )
            .await?;
        let reply: Reply =
            serde_json::from_slice(&raw).map_err(|_| InspectionError::Unconfirmed)?;
        if reply.version != 1 || !reply.sent {
            return Err(InspectionError::Unconfirmed.into());
        }
        Ok(())
    }
}
// Fair admission for a metrics request waiting on a short tmux history probe.
// One waiter, one active channel; history/CRUD continue to fail fast.
async fn acquire_slot(
    slot: &Arc<Semaphore>,
    waiter: &Arc<Semaphore>,
    sample: bool,
    cancel: &CancellationToken,
    root: &CancellationToken,
) -> Result<tokio::sync::OwnedSemaphorePermit, SshError> {
    if !sample {
        return slot
            .clone()
            .try_acquire_owned()
            .map_err(|_| InspectionError::Busy.into());
    }
    let _waiting = waiter
        .clone()
        .try_acquire_owned()
        .map_err(|_| InspectionError::Busy)?;
    tokio::select! {
        biased;
        _ = root.cancelled() => Err(SshError::Disconnected),
        _ = cancel.cancelled() => Err(InspectionError::Unconfirmed.into()),
        permit = tokio::time::timeout(Duration::from_secs(2), slot.clone().acquire_owned()) => {
            permit.map_err(|_| InspectionError::Busy)?.map_err(|_| InspectionError::Busy.into())
        }
    }
}

async fn close_channel(
    channel: &mut Channel<client::Msg>,
    mut peer_closed: bool,
) -> Result<(), ()> {
    channel.close().await.map_err(|_| ())?;
    let mut discarded = 0usize;
    let mut events = 0u32;
    while !peer_closed {
        events = events.wrapping_add(1);
        if events.is_multiple_of(64) {
            tokio::task::yield_now().await;
        }
        match channel.wait().await {
            Some(ChannelMsg::Close) | None => peer_closed = true,
            Some(ChannelMsg::Data { data } | ChannelMsg::ExtendedData { data, .. }) => {
                discarded = discarded.checked_add(data.len()).ok_or(())?;
                if discarded > OUTPUT_LIMIT {
                    return Err(());
                }
            }
            _ => {}
        }
    }
    Ok(())
}
async fn collect(
    channel: &mut Channel<client::Msg>,
    command: &str,
    peer_closed: &mut bool,
) -> Result<Vec<u8>, SshError> {
    channel.exec(true, command.as_bytes()).await?;
    channel.eof().await?;
    let mut output = Vec::new();
    let mut bytes = 0usize;
    let mut accepted = false;
    let mut status = None;
    let mut events = 0u32;
    loop {
        events = events.wrapping_add(1);
        if events.is_multiple_of(64) {
            tokio::task::yield_now().await;
        }
        match channel.wait().await {
            Some(ChannelMsg::Success) if !accepted => accepted = true,
            Some(ChannelMsg::Data { data }) => {
                bytes = bytes
                    .checked_add(data.len())
                    .ok_or(InspectionError::Unavailable)?;
                if bytes > OUTPUT_LIMIT {
                    return Err(InspectionError::Unavailable.into());
                }
                output.extend_from_slice(&data);
            }
            Some(ChannelMsg::ExtendedData { data, .. }) => {
                bytes = bytes
                    .checked_add(data.len())
                    .ok_or(InspectionError::Unavailable)?;
                if bytes > OUTPUT_LIMIT {
                    return Err(InspectionError::Unavailable.into());
                }
                // Never expose the remote shell's stderr or Python diagnostics.
            }
            Some(ChannelMsg::ExitStatus { exit_status }) if status.is_none() => {
                status = Some(exit_status)
            }
            Some(ChannelMsg::Eof | ChannelMsg::WindowAdjusted { .. }) => {}
            Some(ChannelMsg::Close) | None => {
                *peer_closed = true;
                if !accepted || status != Some(0) {
                    return Err(InspectionError::Unavailable.into());
                }
                return Ok(output);
            }
            _ => return Err(InspectionError::Unavailable.into()),
        }
    }
}

#[cfg(test)]
#[cfg(unix)]
mod dir_size_tests {
    // Runs the shipped script exactly as sshd would (`python3 -I -S -c ...`)
    // against a synthetic tree with a symlink and nested directories.
    #[test]
    fn script_matches_du_and_find_on_synthetic_tree() {
        let dir = std::env::temp_dir().join(format!("hspterm-du-{}", std::process::id(),));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("a/b")).unwrap();
        std::fs::write(dir.join("f1.txt"), b"12345").unwrap();
        std::fs::write(dir.join("a/f2.txt"), b"1234567890").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(dir.join("f1.txt"), dir.join("link")).unwrap();
        // Direct argv here (no shell quoting, unlike the production command).
        let script = include_str!("inspection/dir_size.py");
        let output = std::process::Command::new("python3")
            .arg("-I")
            .arg("-S")
            .arg("-c")
            .arg(script)
            .arg(&dir)
            .output()
            .expect("python3 required for this test");
        assert!(
            output.status.success(),
            "python failed: {}",
            String::from_utf8_lossy(&output.stderr),
        );
        let stdout = String::from_utf8_lossy(&output.stdout);
        let line = stdout.lines().last().unwrap();
        let value: serde_json::Value = serde_json::from_str(line).unwrap();
        assert_eq!(value["size"], 15, "symlink must not count");
        assert_eq!(value["files"], 2);
        assert_eq!(value["dirs"], 3, "root + a + b");
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn metrics_wait_fairly_without_extra_channels_or_unbounded_waiters() {
        let slot = Arc::new(Semaphore::new(1));
        let waiter = Arc::new(Semaphore::new(1));
        let cancel = CancellationToken::new();
        let root = CancellationToken::new();
        let old = slot.clone().try_acquire_owned().unwrap();
        let pending = acquire_slot(&slot, &waiter, true, &cancel, &root);
        tokio::pin!(pending);
        tokio::select! {
            biased;
            _ = &mut pending => panic!("sample admitted before old channel retired"),
            _ = std::future::ready(()) => {}
        }
        assert!(matches!(
            acquire_slot(&slot, &waiter, true, &cancel, &root).await,
            Err(SshError::Inspection(InspectionError::Busy))
        ));
        drop(old);
        // The queued metrics request owns next admission, even if history polls.
        assert!(matches!(
            acquire_slot(&slot, &waiter, false, &cancel, &root).await,
            Err(SshError::Inspection(InspectionError::Busy))
        ));
        let metrics = pending.await.unwrap();
        assert_eq!(slot.available_permits(), 0);
        drop(metrics);
        assert_eq!(slot.available_permits(), 1);
        cancel.cancel();
        assert!(matches!(
            acquire_slot(&slot, &waiter, true, &cancel, &root).await,
            Err(SshError::Inspection(InspectionError::Unconfirmed))
        ));
        assert_eq!(slot.available_permits(), 1);
    }
    #[tokio::test]
    async fn long_tasks_and_short_probes_have_independent_lanes() {
        let slot = Arc::new(Semaphore::new(1));
        let long_slot = Arc::new(Semaphore::new(1));
        let waiter = Arc::new(Semaphore::new(1));
        let cancel = CancellationToken::new();
        let root = CancellationToken::new();
        let _short_held = slot.clone().try_acquire_owned().unwrap();
        // DirSize/ServerCopy admission uses its own lane: a held short lane
        // (sample/tmux history) must not turn a long task into Busy.
        let long_permit = acquire_slot(&long_slot, &waiter, false, &cancel, &root)
            .await
            .unwrap();
        assert_eq!(slot.available_permits(), 0);
        assert_eq!(long_slot.available_permits(), 0);
        // A second long task is still refused while one walk owns the lane.
        assert!(matches!(
            acquire_slot(&long_slot, &waiter, false, &cancel, &root).await,
            Err(SshError::Inspection(InspectionError::Busy))
        ));
        drop(long_permit);
        assert_eq!(long_slot.available_permits(), 1);
        assert_eq!(slot.available_permits(), 0);
    }
    const BOOT: &str = "01234567-89ab-cdef-0123-456789abcdef";
    #[test]
    fn terminate_arguments_are_typed_and_reject_shell_fragments_or_pid_one() {
        for (pid, start, boot) in [(1, 1, BOOT), (2, 0, BOOT), (2, 1, "x; touch /tmp/unsafe")] {
            assert!(
                command(&Action::Terminate {
                    pid,
                    start,
                    boot: boot.into()
                })
                .is_err()
            );
        }
        let cmd = command(&Action::Terminate {
            pid: 123,
            start: 456,
            boot: BOOT.into(),
        })
        .unwrap();
        assert!(cmd.ends_with(&format!("terminate 123 456 {BOOT}")));
        assert!(cmd.starts_with("python3 -I -S -c '"));
    }
    #[test]
    fn remove_operands_are_single_quoted_and_inner_quotes_escaped() {
        let paths = [
            "/tmp/a b.txt",
            "/tmp/中文 目录/说明.txt",
            "/tmp/it's.txt",
            "/tmp/-rf",
            "/tmp/$(rm -rf /tmp/x)",
            "/tmp/`id`",
            "/tmp/a;rm -rf /",
            "/tmp/a/./b",
            "/tmp/..hidden",
            "/tmp/'",
            "/tmp/trailing/",
        ];
        let script = command(&Action::Remove(
            paths.iter().map(|p| p.to_string()).collect(),
        ))
        .unwrap();
        assert_eq!(
            script,
            concat!(
                "rm -rf -- '/tmp/a b.txt' '/tmp/中文 目录/说明.txt' '/tmp/it'\\''s.txt' ",
                "'/tmp/-rf' '/tmp/$(rm -rf /tmp/x)' '/tmp/`id`' '/tmp/a;rm -rf /' ",
                "'/tmp/a/./b' '/tmp/..hidden' '/tmp/'\\''' '/tmp/trailing/'",
            ),
            "every operand is one single-quoted word; `--` precedes them"
        );
        // A batch of one keeps the same shape.
        assert_eq!(
            command(&Action::Remove(vec!["/x".into()])).unwrap(),
            "rm -rf -- '/x'"
        );
    }
    #[test]
    fn dangerous_remove_paths_are_refused_before_any_command() {
        for path in [
            "",
            "/",
            "//",
            "///",
            ".",
            "..",
            "../..",
            "/a/../b",
            "/a/b/../../c",
            "~",
            "~/x",
            "~user/x",
            "relative/x",
            "/tmp/a\nb",
            "/tmp/a\u{7f}b",
            "/tmp/a\0b",
        ] {
            assert!(
                command(&Action::Remove(vec![path.to_string()])).is_err(),
                "{path:?} must never become an rm operand"
            );
        }
        // The quoted apostrophe and the dotted name are ordinary operands.
        assert!(validate_remove_path("/tmp/it's.txt").is_ok());
        assert!(validate_remove_path("/tmp/..hidden").is_ok());
        assert!(validate_remove_path("/tmp/trailing/").is_ok());
        // Operand count and the one-packet command bound.
        let long = format!("/tmp/{}", "x".repeat(REMOVE_MAX_PATH_BYTES));
        assert!(command(&Action::Remove(vec![long])).is_err());
        let many: Vec<String> = (0..=REMOVE_MAX_PATHS)
            .map(|i| format!("/tmp/{i}"))
            .collect();
        assert!(command(&Action::Remove(many)).is_err());
        let wide: Vec<String> = (0..100)
            .map(|i| format!("/tmp/{}/{}", i, "y".repeat(1000)))
            .collect();
        assert!(wide.iter().all(|path| validate_remove_path(path).is_ok()));
        assert!(
            command(&Action::Remove(wide)).is_err(),
            "command over 64 KiB"
        );
        assert_eq!(REMOVE_MAX_COMMAND_BYTES, 64 * 1024);
        // An empty batch is not a command either.
        assert!(command(&Action::Remove(vec![])).is_err());
    }
    /// The real `/bin/sh` parser reads every operand back byte-for-byte:
    /// quoting does not depend on the remote shell being bash.
    #[cfg(unix)]
    #[test]
    fn posix_shell_reads_each_operand_back_literally() {
        let paths = [
            "/tmp/a b.txt",
            "/tmp/中文 目录/说明.txt",
            "/tmp/it's.txt",
            "/tmp/-rf",
            "/tmp/$(rm -rf /tmp/x)",
            "/tmp/`id`",
            "/tmp/a;rm -rf /",
            "/tmp/*",
            "/tmp/$HOME",
            "/tmp/\\n",
            "/tmp/'\\''",
        ];
        let script = command(&Action::Remove(
            paths.iter().map(|p| p.to_string()).collect(),
        ))
        .unwrap();
        let operands = script.strip_prefix("rm -rf -- ").unwrap();
        let output = std::process::Command::new("/bin/sh")
            .args(["-c", &format!("printf '%s\\n' {operands}")])
            .output()
            .expect("/bin/sh");
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let lines: Vec<&[u8]> = output.stdout.split(|b| *b == b'\n').collect();
        assert_eq!(lines.len(), paths.len() + 1, "one line per operand");
        for (path, line) in paths.iter().zip(&lines) {
            assert_eq!(*line, path.as_bytes(), "{path:?}");
        }
        assert!(lines.last().unwrap().is_empty());
    }
    #[test]
    fn deletion_has_its_own_lane_and_deadline() {
        assert_eq!(lane(&Action::Remove(vec!["/x".into()])), Lane::Remove);
        assert_eq!(
            deadline(&Action::Remove(vec!["/x".into()])),
            REMOVE_DEADLINE
        );
        assert_eq!(REMOVE_DEADLINE, Duration::from_secs(60));
        assert_eq!(lane(&Action::DirSize("/x".into())), Lane::Long);
        assert_eq!(
            deadline(&Action::DirSize("/x".into())),
            Duration::from_secs(120)
        );
        assert_eq!(lane(&Action::Processes), Lane::Short { queued: false });
        assert_eq!(lane(&Action::Sample), Lane::Short { queued: true });
        assert_eq!(deadline(&Action::Sample), DEADLINE);
    }
    #[test]
    fn malformed_metadata_and_duplicate_processes_are_not_partially_published() {
        let row = Process {
            pid: 123,
            start: 45,
            name: "synthetic".into(),
            state: "S".into(),
            ticks: 4,
            rss: 4096,
            uid: 1000,
        };
        let mut list = Processes {
            version: 1,
            boot: BOOT.into(),
            processes: vec![row.clone()],
            truncated: true,
            skipped: 3,
            can_signal: false,
        };
        assert!(
            Processes::parse(&serde_json::to_vec(&list).unwrap())
                .unwrap()
                .truncated
        );
        list.processes.push(row);
        assert!(Processes::parse(&serde_json::to_vec(&list).unwrap()).is_err());
        list.processes.pop();
        list.processes[0].name = "bad\u{202e}name".into();
        assert!(Processes::parse(&serde_json::to_vec(&list).unwrap()).is_err());
    }
    #[test]
    fn impossible_sample_values_and_unknown_fields_fail_closed() {
        let mut s = Sample {
            version: 1,
            boot: BOOT.into(),
            millis: 100,
            cpu_total: 40,
            cpu_idle: 10,
            cpu_iowait: Some(3),
            memory_total: 100,
            memory_available: 50,
            disk_total: 1000,
            disk_available: 10,
            network: "eth0:2".into(),
            rx: 12,
            tx: 40,
        };
        assert!(Sample::parse(&serde_json::to_vec(&s).unwrap()).is_ok());
        s.cpu_iowait = Some(11);
        assert!(Sample::parse(&serde_json::to_vec(&s).unwrap()).is_err());
        s.cpu_iowait = None;
        assert!(Sample::parse(&serde_json::to_vec(&s).unwrap()).is_ok());
        s.memory_available = 101;
        assert!(Sample::parse(&serde_json::to_vec(&s).unwrap()).is_err());
        assert!(Sample::parse(br#"{"version":1,"unexpected":"private"}"#).is_err());
    }
}
