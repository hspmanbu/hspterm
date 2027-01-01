//! Current process only. No raw foreign errors, command/output, credentials or
//! paths enter this sink; callers provide audited messages and numeric metadata.
use parking_lot::Mutex;
use std::{
    collections::VecDeque,
    sync::OnceLock,
    time::{Instant, SystemTime, UNIX_EPOCH},
};
const BUDGET: usize = 4 * 1024 * 1024;
struct Log {
    started: Instant,
    unix_ms: u128,
    bytes: usize,
    dropped: u64,
    lines: VecDeque<String>,
}
impl Log {
    fn new() -> Self {
        Self {
            started: Instant::now(),
            unix_ms: SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_millis(),
            bytes: 0,
            dropped: 0,
            lines: VecDeque::new(),
        }
    }
    fn push(&mut self, level: &str, module: &str, message: &str) {
        let line = format!(
            "{} +{}ms [{level}] {module}: {message}\n",
            self.unix_ms + self.started.elapsed().as_millis(),
            self.started.elapsed().as_millis()
        );
        if line.len() > 4096 {
            self.dropped += 1;
            return;
        }
        while self.bytes + line.len() > BUDGET {
            if let Some(old) = self.lines.pop_front() {
                self.bytes -= old.len();
                self.dropped += 1;
            } else {
                break;
            }
        }
        self.bytes += line.len();
        self.lines.push_back(line);
    }
    fn export(&self) -> String {
        let mut out = format!(
            "HSPTerm native current-process log v1\nstart-unix-ms={} budget-bytes={} dropped={}\n",
            self.unix_ms, BUDGET, self.dropped
        );
        for line in &self.lines {
            out.push_str(line);
        }
        out
    }
}
fn log() -> &'static Mutex<Log> {
    static LOG: OnceLock<Mutex<Log>> = OnceLock::new();
    LOG.get_or_init(|| Mutex::new(Log::new()))
}
pub(crate) fn prepare() {
    let _ = log();
}
pub(crate) fn state(
    code: crate::diagnostics::DiagnosticCode,
    id: Option<u32>,
    generation: Option<u64>,
) {
    let level = match code {
        crate::diagnostics::DiagnosticCode::ConnectionRejected
        | crate::diagnostics::DiagnosticCode::StateFailed
        | crate::diagnostics::DiagnosticCode::TransferRequestRejected
        | crate::diagnostics::DiagnosticCode::CoreWorkerPanicked => "ERROR",
        crate::diagnostics::DiagnosticCode::HostKeyRejected
        | crate::diagnostics::DiagnosticCode::ConnectionInterrupted => "WARN",
        _ => "INFO",
    };
    log().lock().push(
        level,
        "core",
        &format!("{code:?} terminal={id:?} generation={generation:?}"),
    );
}
pub(crate) fn decision(operation: &'static str, reason: &'static str, id: u32, generation: u64) {
    log().lock().push(
        "INFO",
        operation,
        &format!("{reason} terminal={id} generation={generation}"),
    );
}
/// Typed configuration-sync failure category: bounded enum names only, never
/// foreign error text, credentials or endpoints.
/// `detail` is the structured reason of the failure (step, check, error
/// variant, transport outcome, unit counts): fixed words and numbers built by
/// the sync driver, never a foreign error text or an endpoint.
pub(crate) fn sync_failure(code: &'static str, kind: &'static str, detail: &str) {
    log().lock().push(
        "ERROR",
        "configuration_sync",
        &format!("status={code} kind={kind} {detail}"),
    );
}
/// The user replaced a cloud object this device could not open with this
/// device's configuration (see `Exchange::accept_replace`): the replaced
/// object's size and byte-shape class, and the published unit count. Fixed
/// words and numbers only.
pub(crate) fn sync_replace(bytes: usize, kind: &str, units: usize) {
    log().lock().push(
        "WARN",
        "configuration_sync",
        &format!("replaced_unreadable_object object={bytes}bytes/{kind} units={units}"),
    );
}
/// The device recovered configuration that had diverged from its
/// acknowledged ledger without a journal stamp (see
/// `Baseline::restamp_unjournaled`): counts and fixed words only.
pub(crate) fn sync_recovery(units: usize, kinds: &str, refs: &str) {
    log().lock().push(
        "WARN",
        "configuration_sync",
        &format!("recovered_unstamped units={units} kinds={kinds} units_ref={refs}"),
    );
}
pub(crate) fn failure(
    error: &anyhow::Error,
    safe_message: &str,
    caller: &std::panic::Location<'_>,
) {
    // The public boundary has already audited safe_message. Include typed OS /
    // SSH categories and source coordinates, never Debug or source-chain text.
    let (level, kind, detail) =
        if let Some(withdrawn) = error.downcast_ref::<crate::directories::DirectoryCancelled>() {
            // A listing request withdrawn by a newer one or by its own close is
            // the designed path, not a failure: INFO, and a distinct class so a
            // real "目录读取失败" is never confused with it.
            (
                "INFO",
                match withdrawn {
                    crate::directories::DirectoryCancelled::Superseded => "cancelled.superseded",
                    crate::directories::DirectoryCancelled::Closed => "cancelled.closed",
                }
                .to_owned(),
                String::new(),
            )
        } else if let Some(directory) =
            error.downcast_ref::<hspterm_ssh_core::directory::DirectoryError>()
        {
            use hspterm_ssh_core::directory::DirectoryError;
            let (class, status) = match directory {
                DirectoryError::Realpath(remote)
                | DirectoryError::Opendir(remote)
                | DirectoryError::Remote(remote) => hspterm_ssh_core::sftp_class(remote),
                _ => ("", None),
            };
            let mut detail = format!(" stage={}", directory.stage());
            if !class.is_empty() {
                detail.push_str(&format!(" variant={class}"));
                if let Some(code) = status {
                    detail.push_str(&format!(" status={code}"));
                }
            }
            ("ERROR", "directory".to_owned(), detail)
        } else if let Some(ssh) = error.downcast_ref::<hspterm_ssh_core::SshError>() {
            use hspterm_ssh_core::SshError;
            match ssh {
                SshError::Io(io) => (
                    "ERROR",
                    format!("ssh.io.{:?} os-code={:?}", io.kind(), io.raw_os_error()),
                    String::new(),
                ),
                SshError::Timeout(stage) => (
                    "ERROR",
                    format!("ssh.timeout.{}", stage.word()),
                    String::new(),
                ),
                SshError::RequestDenied(stage) => (
                    "ERROR",
                    format!("ssh.denied.{}", stage.word()),
                    String::new(),
                ),
                // The protocol class is what separates a server refusing a channel
                // (ChannelOpenFailure + its reason code, e.g. past MaxSessions) from
                // a stalled or dying transport; bounded names and numbers only.
                SshError::Protocol(russh) => {
                    let (class, reason) = hspterm_ssh_core::protocol_class(russh);
                    (
                        "ERROR",
                        "ssh.protocol".to_owned(),
                        match reason {
                            Some(code) => format!(" variant={class} reason={code}"),
                            None => format!(" variant={class}"),
                        },
                    )
                }
                SshError::Sftp(remote) => {
                    let (class, status) = hspterm_ssh_core::sftp_class(remote);
                    (
                        "ERROR",
                        "ssh.sftp".to_owned(),
                        match status {
                            Some(code) => format!(" variant={class} status={code}"),
                            None => format!(" variant={class}"),
                        },
                    )
                }
                _ => ("ERROR", "ssh.operation".to_owned(), String::new()),
            }
        } else if let Some(io) = error.downcast_ref::<std::io::Error>() {
            (
                "ERROR",
                format!("io.{:?} os-code={:?}", io.kind(), io.raw_os_error()),
                String::new(),
            )
        } else if error.is::<serde_json::Error>() {
            ("ERROR", "data.format".into(), String::new())
        } else {
            ("ERROR", "operation".into(), String::new())
        };
    let source = caller.file().rsplit(['/', '\\']).next().unwrap_or("native");
    log().lock().push(
        level,
        "native",
        &format!(
            "{source}:{} kind={kind}{detail} {safe_message}",
            caller.line()
        ),
    );
}
/// Structured, address-free trace of one batched remote delete: fixed stage
/// and outcome words, the batch count and elapsed milliseconds. Never a
/// path, a command, server text or a channel id — the user's log from the
/// "deleting 5 items forever" report had no delete line at all, so every
/// stage the batch passes through is recorded here.
pub(crate) fn remote_delete(
    stage: &'static str,
    batch: usize,
    elapsed_ms: u64,
    detail: &str,
    id: u32,
    generation: u64,
) {
    log().lock().push(
        "INFO",
        "remote_delete",
        &format!("stage={stage} batch={batch} elapsedMs={elapsed_ms}{detail} terminal={id} generation={generation}"),
    );
}
/// Structured, address-free diagnostics of a directory listing that failed
/// for a real reason (a withdrawn request never reaches this): fixed step,
/// stage and class words, the directory request count on the terminal and
/// the hashed local channel numbers of every SFTP channel its transport had
/// open. Never a path, an address, server text or a channel id.
pub(crate) fn directory_failure(
    generation: u64,
    request: u64,
    record: crate::directories::DirectoryDiagnostic,
) {
    let hashes = record
        .channels
        .iter()
        .map(|hash| format!("{hash:016x}"))
        .collect::<Vec<_>>()
        .join(",");
    log().lock().push(
        "WARN",
        "directory",
        &format!(
            "step={} stage={} class={}{}{} requests={} channels={} hashes=[{}] generation={generation} request={request}",
            record.step,
            record.stage,
            record.class,
            record
                .detail
                .map_or_else(String::new, |detail| format!(" variant={detail}")),
            record
                .status
                .map_or_else(String::new, |status| format!(" status={status}")),
            record.requests,
            record.channels.len(),
            hashes
        ),
    );
}
/// Structured, address-free diagnostics of a remote inspection that was not
/// confirmed: fixed action/stage words, waited and parked milliseconds and a
/// hashed local channel number. Never a command, path, address or peer text.
pub(crate) fn inspection(
    action: &'static str,
    trace: hspterm_ssh_core::inspection::InspectionTrace,
    id: u32,
    generation: u64,
) {
    let optional = |value: Option<u64>| value.map_or("-".to_owned(), |v| v.to_string());
    log().lock().push(
        "WARN",
        "inspection",
        &format!(
            "action={action} stage={} waitedMs={} channel={:016x} degraded={} degradedForMs={} lateAckMs={} terminal={id} generation={generation}",
            trace.stage,
            trace.waited_ms,
            trace.channel,
            trace.degraded,
            optional(trace.degraded_for_ms),
            optional(trace.late_ack_ms)
        ),
    );
}
pub(crate) fn panic_location(location: Option<&std::panic::Location<'_>>) {
    // Panic hook must never wait for a lock already held by the failing thread.
    if let Some(mut sink) = log().try_lock() {
        let message = location
            .map(|loc| {
                format!(
                    "{}:{}",
                    loc.file().rsplit(['/', '\\']).next().unwrap_or("native"),
                    loc.line()
                )
            })
            .unwrap_or_else(|| "unknown-location".into());
        sink.push("ERROR", "native.panic", &message);
    }
}
pub(crate) fn export() -> String {
    log().lock().export()
}
pub(crate) fn clear() {
    let mut log = log().lock();
    log.lines.clear();
    log.bytes = 0;
    log.dropped = 0;
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn logs_are_bounded_and_a_new_process_store_has_no_previous_entries() {
        let mut first = Log::new();
        first.push("INFO", "test", "synthetic-first-run");
        assert!(first.export().contains("synthetic-first-run"));
        let second = Log::new();
        assert!(!second.export().contains("synthetic-first-run"));
        for _ in 0..20000 {
            first.push("INFO", "test", &"x".repeat(512));
        }
        assert!(first.bytes <= BUDGET && first.dropped > 0);
    }
    #[test]
    fn foreign_error_body_never_enters_log() {
        let error = anyhow::anyhow!("password=synthetic-secret /private/fixture");
        let safe = crate::public_errors::summary(&error);
        failure(&error, &safe, std::panic::Location::caller());
        let out = export();
        assert!(!out.contains("synthetic-secret") && !out.contains("/private/fixture"));
        assert!(out.contains("ERROR") && out.contains("kind=operation"));
    }
    #[test]
    fn a_withdrawn_listing_request_is_not_a_failure_but_a_real_one_is_classified() {
        use crate::directories::{DirectoryCancelled, DirectoryDiagnostic};
        use hspterm_ssh_core::directory::DirectoryError;
        let caller = std::panic::Location::caller();
        let superseded = anyhow::Error::new(DirectoryCancelled::Superseded);
        failure(
            &superseded,
            &crate::public_errors::summary(&superseded),
            caller,
        );
        let closed = anyhow::Error::new(DirectoryCancelled::Closed);
        failure(&closed, &crate::public_errors::summary(&closed), caller);
        // A server status reply carries a path in its message; only the code
        // and the fixed class may reach the log.
        let realpath = anyhow::Error::from(DirectoryError::Realpath(
            russh_sftp::client::error::Error::Status(russh_sftp::protocol::Status {
                id: 3,
                status_code: russh_sftp::protocol::StatusCode::PermissionDenied,
                error_message: "synthetic-private-path /fixture".into(),
                language_tag: String::new(),
            }),
        ));
        failure(&realpath, &crate::public_errors::summary(&realpath), caller);
        directory_failure(
            2,
            12,
            DirectoryDiagnostic {
                step: "channel",
                stage: "channel",
                class: "ssh.protocol",
                detail: Some("ChannelOpenFailure"),
                status: Some(1),
                requests: 2,
                channels: vec![0x1234, 0xabcd],
            },
        );
        let out = export();
        let line = |needle: &str| out.lines().rfind(|line| line.contains(needle));
        let superseded = line("kind=cancelled.superseded").expect("superseded class");
        assert!(superseded.contains("[INFO]") && superseded.contains("目录请求已被更新请求替代"));
        let closed = line("kind=cancelled.closed").expect("closed class");
        assert!(closed.contains("[INFO]") && closed.contains("目录请求已取消"));
        assert!(
            !out.contains("ERROR] native: api.rs") || !out.contains("目录请求已被更新请求替代")
        );
        // The fixed texts only ever appear on INFO lines.
        assert!(
            out.lines()
                .filter(|line| line.contains("[ERROR]"))
                .all(|line| !line.contains("目录请求已被更新请求替代")
                    && !line.contains("kind=cancelled"))
        );
        let realpath = line("kind=directory").expect("directory class");
        assert!(
            realpath.contains("[ERROR]")
                && realpath.contains("stage=realpath variant=Status status=3")
        );
        let record = line("directory: step=channel").expect("structured directory record");
        assert!(
            record.contains("[WARN]")
                && record.contains("class=ssh.protocol variant=ChannelOpenFailure status=1")
        );
        assert!(
            record.contains("requests=2 channels=2 hashes=[0000000000001234,000000000000abcd]")
        );
        assert!(record.contains("generation=2 request=12"));
        assert!(!out.contains("synthetic-private-path") && !out.contains("/fixture"));
    }
}
