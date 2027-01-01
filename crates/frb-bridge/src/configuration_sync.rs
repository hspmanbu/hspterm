//! Application-owned sync monitor and one original-source operation. No HTTP at
//! registration, stream subscription or timer tick; Dart coalesces edit events.
use anyhow::{Context, Result, ensure};
use hspterm_storage_sync::{
    backup,
    cloud_sync::{
        self as cloud, Acknowledged, Baseline, Exchange, ExchangeStep, LocalProposal, drive_files,
        drive_oauth, settings, webdav,
    },
};
use parking_lot::Mutex;
use serde::Serialize;
use std::{
    sync::{
        Arc, OnceLock,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio::sync::{OwnedSemaphorePermit, Semaphore, watch};
use tokio_util::sync::CancellationToken;
#[cfg(test)]
#[path = "configuration_sync_tests.rs"]
mod tests;
#[cfg(test)]
#[path = "configuration_sync_webdav_tests.rs"]
mod webdav_tests;

#[derive(Clone, Serialize)]
pub(crate) struct Review {
    token: String,
    endpoint: String,
    collection: String,
    summary: cloud::MergeSummary,
    uploads: bool,
    references: bool,
}
#[derive(Clone, Serialize)]
pub(crate) struct Status {
    owner: String,
    vault_scope: String,
    sequence: u64,
    eligible: bool,
    operation: Option<String>,
    phase: &'static str,
    error: Option<&'static str>,
    /// Structured reason of the last failure. Unlike `error` (one status
    /// code for many causes) it names the step, the check, the error's own
    /// variant and the exchange context, so an exported log locates the
    /// cause without the user's vault. Fixed words and counts only.
    detail: Option<Detail>,
    review: Option<Review>,
    snapshots: Vec<cloud::SnapshotInfo>,
    commits: u64,
    configuration_updates: u64,
    remote_published: bool,
    write_unknown: bool,
    authorization_unknown: bool,
}
/// Structured, non-secret reason of a failed operation. Nothing here is a
/// host name, address, user name, credential, command, URL, ETag, header
/// value or record body: steps and checks are fixed words, errors are
/// reported by their variant name, diverged units by category and a short
/// digest of the opaque id, and the transport by method/status/ETag state
/// plus, for a write no server ETag guards, the GET that served as its
/// comparison or verification (`step`).
#[derive(Clone, Debug, Default, Serialize)]
pub(crate) struct Detail {
    /// The driver step that failed (`prepare.capture`, `confirm.publish`, ...).
    stage: Option<&'static str>,
    /// The check inside the step that rejected the exchange.
    reason: Option<&'static str>,
    /// Variant name of the error the step returned.
    error: Option<&'static str>,
    /// Variant name of an error wrapped by it (a backup/restore failure
    /// surfaces as one sync error; its own variant tells the causes apart).
    inner: Option<&'static str>,
    diverged: Vec<cloud::diag::DivergedUnit>,
    diverged_total: usize,
    diverged_by_kind: Vec<(&'static str, usize)>,
    ledger: Option<bool>,
    ledger_items: Option<usize>,
    journal_pending: Option<usize>,
    first_contact: Option<bool>,
    derivation: Option<&'static str>,
    folds: Option<usize>,
    reads: Option<u8>,
    restamped: Option<usize>,
    http: Option<webdav::RequestDiag>,
    /// The stored cloud object as read: size in bytes and byte-shape class
    /// (`hspsyn01`, `empty`, `truncated`, `html`, ...), for a failed decrypt.
    object_bytes: Option<usize>,
    object_kind: Option<&'static str>,
}
fn word(parts: &mut Vec<String>, key: &str, value: impl std::fmt::Display) {
    parts.push(format!("{key}={value}"));
}
fn optional(parts: &mut Vec<String>, key: &str, value: Option<impl std::fmt::Display>) {
    if let Some(value) = value {
        word(parts, key, value);
    }
}
fn unit_state(state: cloud::diag::UnitState) -> &'static str {
    match state {
        cloud::diag::UnitState::LocalOnly => "local_only",
        cloud::diag::UnitState::LedgerOnly => "ledger_only",
        cloud::diag::UnitState::Different => "different",
    }
}
fn etag_state(state: webdav::EtagState) -> &'static str {
    match state {
        webdav::EtagState::NotApplicable => "n/a",
        webdav::EtagState::Strong => "strong",
        webdav::EtagState::Missing => "missing",
        webdav::EtagState::Weak => "weak",
        webdav::EtagState::Malformed => "malformed",
        webdav::EtagState::Multiple => "multiple",
    }
}
impl Detail {
    /// The same detail as one bounded run-log line.
    fn line(&self) -> String {
        let mut parts = Vec::new();
        optional(&mut parts, "stage", self.stage);
        optional(&mut parts, "reason", self.reason);
        optional(&mut parts, "error", self.error);
        optional(&mut parts, "inner", self.inner);
        if self.diverged_total > 0 || !self.diverged_by_kind.is_empty() {
            let kinds: Vec<String> = self
                .diverged_by_kind
                .iter()
                .map(|(kind, count)| format!("{kind}:{count}"))
                .collect();
            word(
                &mut parts,
                "diverged",
                format!("{}[{}]", self.diverged_total, kinds.join(",")),
            );
            let units: Vec<String> = self
                .diverged
                .iter()
                .map(|unit| format!("{}:{}:{}", unit.kind, unit.unit, unit_state(unit.state)))
                .collect();
            if !units.is_empty() {
                word(&mut parts, "units", units.join(","));
            }
        }
        if let Some(present) = self.ledger {
            word(
                &mut parts,
                "ledger",
                if present {
                    format!("present:{}", self.ledger_items.unwrap_or(0))
                } else {
                    "none".to_owned()
                },
            );
        } else {
            optional(&mut parts, "ledger_items", self.ledger_items);
        }
        optional(&mut parts, "journal_pending", self.journal_pending);
        optional(
            &mut parts,
            "first_contact",
            self.first_contact
                .map(|first| if first { "yes" } else { "no" }),
        );
        optional(&mut parts, "derivation", self.derivation);
        optional(&mut parts, "folds", self.folds);
        optional(&mut parts, "reads", self.reads);
        optional(&mut parts, "restamped", self.restamped);
        if let Some(kind) = self.object_kind {
            word(
                &mut parts,
                "object",
                format!("{}bytes/{kind}", self.object_bytes.unwrap_or(0)),
            );
        } else {
            optional(&mut parts, "object_bytes", self.object_bytes);
        }
        if let Some(http) = &self.http {
            word(
                &mut parts,
                "http",
                format!(
                    "{}:status={},etag={},failure={}{}",
                    http.method,
                    http.status
                        .map(|status| status.to_string())
                        .unwrap_or_else(|| "-".into()),
                    etag_state(http.etag),
                    http.failure.unwrap_or("-"),
                    http.step
                        .map(|step| format!(",step={step}"))
                        .unwrap_or_default()
                ),
            );
        }
        parts.join(" ")
    }
}
struct Owner {
    status: Mutex<Status>,
    operation: Mutex<Option<Arc<Operation>>>,
    stop: CancellationToken,
    changes: watch::Sender<u64>,
    initial_versions: std::collections::BTreeMap<String, u64>,
}
struct Operation {
    id: String,
    cancel: CancellationToken,
    gate: Arc<Semaphore>,
    pending: Mutex<Option<Workflow>>,
    started: AtomicBool,
    attempting_put: AtomicBool,
    remote_published: AtomicBool,
    authorization_unknown: AtomicBool,
    /// The driver step currently running; the failure detail names it.
    stage: Mutex<&'static str>,
    /// Error variant of the failure that ended this operation.
    error: Mutex<Option<&'static str>>,
    /// Context gathered while the operation ran (see [`Detail`]).
    progress: Mutex<Progress>,
    /// Reason the last failing blocking step left on its worker thread.
    notes: Mutex<Option<cloud::diag::Notes>>,
    _permit: OwnedSemaphorePermit,
}
/// Context of the running operation, filled in as the steps complete.
#[derive(Clone, Default)]
struct Progress {
    baseline: Option<cloud::BaselineInfo>,
    derivation: Option<&'static str>,
    folds: Option<usize>,
    reads: Option<u8>,
    restamped: Option<usize>,
    http: Option<webdav::RequestDiag>,
    /// The stored object as read for a replace: size and byte-shape class.
    object: Option<(usize, &'static str)>,
}
impl Operation {
    fn at(&self, stage: &'static str) {
        *self.stage.lock() = stage;
    }
    fn progress(&self, edit: impl FnOnce(&mut Progress)) {
        edit(&mut self.progress.lock());
    }
    fn detail(&self) -> Detail {
        let notes = self.notes.lock().clone().unwrap_or_default();
        let progress = self.progress.lock().clone();
        Detail {
            stage: Some(*self.stage.lock()),
            reason: notes.reason,
            error: *self.error.lock(),
            inner: notes.inner,
            diverged: notes.diverged,
            diverged_total: notes.diverged_total,
            diverged_by_kind: notes.diverged_by_kind,
            ledger: progress.baseline.map(|info| info.ledger).or(notes.ledger),
            ledger_items: progress
                .baseline
                .map(|info| info.ledger_items)
                .or(notes.ledger_items),
            journal_pending: progress
                .baseline
                .and_then(|info| info.journal_pending)
                .or(notes.journal_pending),
            first_contact: progress
                .baseline
                .map(|info| info.first_contact)
                .or(notes.first_contact),
            derivation: progress.derivation,
            folds: progress.folds,
            reads: progress.reads,
            restamped: progress.restamped,
            http: progress.http,
            object_bytes: notes.object_bytes,
            object_kind: notes.object_kind,
        }
    }
}
struct Workflow {
    baseline: Baseline,
    proposal: LocalProposal,
    target: settings::ActiveTarget,
    transport: Transport,
    exchange: Exchange,
    step: Option<ExchangeStep>,
    review: Option<String>,
    restore: bool,
    /// The whole-direction choice the user already made for this exact
    /// dataset and local source, replayed without asking again.
    remembered: Option<cloud::Divergence>,
}
enum Transport {
    WebDav(webdav::WebDav),
    Drive {
        files: drive_files::DriveFiles,
        id: String,
        collection: String,
    },
}
impl Transport {
    async fn read(
        &self,
        cancel: &CancellationToken,
    ) -> std::result::Result<cloud::RemoteRead, webdav::TransportError> {
        match self {
            Self::WebDav(client) => client.read(cancel).await,
            Self::Drive {
                files,
                id,
                collection,
            } => files.read(id, collection, cancel).await,
        }
    }
    async fn publish(
        &self,
        upload: cloud::PendingUpload,
        cancel: &CancellationToken,
    ) -> std::result::Result<webdav::PutResponse, webdav::TransportError> {
        match self {
            Self::WebDav(client) => client.publish(upload, cancel).await,
            Self::Drive { files, id, .. } => files.publish(id, upload, cancel).await,
        }
    }
    /// Outcome of the last request this transport sent (WebDAV only; the
    /// Drive transport reports its errors through the typed error alone).
    fn diagnostic(&self) -> Option<webdav::RequestDiag> {
        match self {
            Self::WebDav(client) => client.diagnostic(),
            Self::Drive { .. } => None,
        }
    }
}
fn registry() -> &'static Mutex<Option<Arc<Owner>>> {
    static OWNER: OnceLock<Mutex<Option<Arc<Owner>>>> = OnceLock::new();
    OWNER.get_or_init(Default::default)
}
fn gate() -> Arc<Semaphore> {
    static GATE: OnceLock<Arc<Semaphore>> = OnceLock::new();
    GATE.get_or_init(|| Arc::new(Semaphore::new(1))).clone()
}
fn retiring() -> &'static Mutex<std::collections::BTreeMap<String, Arc<Owner>>> {
    static RETIRING: OnceLock<Mutex<std::collections::BTreeMap<String, Arc<Owner>>>> =
        OnceLock::new();
    RETIRING.get_or_init(Default::default)
}
fn owner(id: &str) -> Result<Arc<Owner>> {
    let current = registry()
        .lock()
        .as_ref()
        .filter(|o| o.status.lock().owner == id)
        .cloned();
    current
        .or_else(|| retiring().lock().get(id).cloned())
        .context("同步监视器已关闭或属于原配置库")
}
impl Owner {
    fn emit(&self, edit: impl FnOnce(&mut Status)) {
        let mut state = self.status.lock();
        edit(&mut state);
        state.sequence = state.sequence.wrapping_add(1);
        self.changes.send_replace(state.sequence);
    }
    fn operation(&self, id: &str) -> Result<Arc<Operation>> {
        self.operation
            .lock()
            .as_ref()
            .filter(|o| o.id == id)
            .cloned()
            .context("原同步操作已结束")
    }
    fn check(&self, op: &Operation) -> Result<()> {
        let state = self.status.lock();
        ensure!(
            !self.stop.is_cancelled()
                && !op.cancel.is_cancelled()
                && self
                    .operation
                    .lock()
                    .as_ref()
                    .is_some_and(|o| o.id == op.id),
            "原同步操作已取消"
        );
        ensure!(
            state.operation.as_deref() == Some(op.id.as_str()),
            "同步操作身份已改变"
        );
        Ok(())
    }
}
impl Drop for Owner {
    fn drop(&mut self) {
        self.stop.cancel();
    }
}
struct AbortGuard {
    op: Arc<Operation>,
    completed: bool,
}
impl Drop for AbortGuard {
    fn drop(&mut self) {
        if !self.completed {
            self.op.cancel.cancel();
        }
    }
}
/// Run one vault step on a blocking worker. The step records WHY it rejected
/// the exchange in a thread-local note (`cloud::diag`); it is drained here, on
/// the same worker thread right after the step, and kept for the failure
/// detail. A step that succeeds leaves nothing behind.
async fn blocking<T: Send + 'static>(
    op: &Arc<Operation>,
    lease: &Arc<OwnedSemaphorePermit>,
    f: impl FnOnce() -> Result<T> + Send + 'static,
) -> Result<T> {
    let op = op.clone();
    let lease = lease.clone();
    tokio::task::spawn_blocking(move || {
        let _lease = lease;
        let result = f();
        let notes = cloud::diag::take();
        if result.is_err() {
            *op.notes.lock() = Some(notes);
        }
        result
    })
    .await
    .map_err(|_| anyhow::anyhow!("同步后台工作未正常结束"))?
}
/// Variant name of the sync error, without any payload.
fn sync_variant(error: &cloud::SyncError) -> &'static str {
    match error {
        cloud::SyncError::Invalid => "SyncError::Invalid",
        cloud::SyncError::Capacity => "SyncError::Capacity",
        cloud::SyncError::Changed => "SyncError::Changed",
        cloud::SyncError::RemoteMoved => "SyncError::RemoteMoved",
        cloud::SyncError::Clock => "SyncError::Clock",
        cloud::SyncError::References => "SyncError::References",
        cloud::SyncError::TargetChange => "SyncError::TargetChange",
        cloud::SyncError::KeyChange => "SyncError::KeyChange",
        cloud::SyncError::LegacyCollection => "SyncError::LegacyCollection",
        cloud::SyncError::NewerDataset => "SyncError::NewerDataset",
        cloud::SyncError::CredentialTarget => "SyncError::CredentialTarget",
        cloud::SyncError::Authorization => "SyncError::Authorization",
        cloud::SyncError::Storage(_) => "SyncError::Storage",
    }
}
fn transport_variant(error: &webdav::TransportError) -> &'static str {
    match error {
        webdav::TransportError::Configuration => "TransportError::Configuration",
        webdav::TransportError::Cancelled => "TransportError::Cancelled",
        webdav::TransportError::Network => "TransportError::Network",
        webdav::TransportError::Denied => "TransportError::Denied",
        webdav::TransportError::Response => "TransportError::Response",
        webdav::TransportError::Directory => "TransportError::Directory",
        webdav::TransportError::Capacity => "TransportError::Capacity",
        webdav::TransportError::WriteUnknown => "TransportError::WriteUnknown",
    }
}
fn authorization_variant(error: &drive_oauth::AuthorizationError) -> &'static str {
    use drive_oauth::AuthorizationError as E;
    match error {
        E::Busy => "AuthorizationError::Busy",
        E::Configuration => "AuthorizationError::Configuration",
        E::Cancelled => "AuthorizationError::Cancelled",
        E::Denied => "AuthorizationError::Denied",
        E::Response => "AuthorizationError::Response",
        E::Network => "AuthorizationError::Network",
        E::Listener => "AuthorizationError::Listener",
        E::RevokeUnknown => "AuthorizationError::RevokeUnknown",
    }
}
/// The error's own name for the failure detail: a variant name, or the static
/// message literal of an `ensure!`/`bail!` in this module. A foreign error
/// (I/O, database) contributes nothing beyond `io::Error`: its text can hold
/// a path, an address or a response body.
fn variant_name(error: &anyhow::Error) -> Option<&'static str> {
    if error.is::<FirstReadMismatch>() {
        return Some("FirstReadMismatch");
    }
    if error.is::<LegacyCollectionDataset>() {
        return Some("LegacyCollectionDataset");
    }
    if let Some(e) = error.downcast_ref::<cloud::SyncError>() {
        return Some(sync_variant(e));
    }
    if let Some(e) = error.downcast_ref::<webdav::TransportError>() {
        return Some(transport_variant(e));
    }
    if let Some(e) = error.downcast_ref::<drive_oauth::AuthorizationError>() {
        return Some(authorization_variant(e));
    }
    if error.is::<std::io::Error>() {
        return Some("io::Error");
    }
    // `ensure!(.., "literal")`/`bail!("literal")` errors carry their message
    // as a `&'static str`: a compile-time literal of this crate.
    error.downcast_ref::<&'static str>().copied()
}
fn failure(error: &anyhow::Error, op: &Operation) -> &'static str {
    if op.cancel.is_cancelled() {
        return "cancelled";
    }
    if error.is::<FirstReadMismatch>() {
        return "first_read_decrypt";
    }
    if error.is::<LegacyCollectionDataset>() {
        return "first_read_legacy_collection";
    }
    if let Some(e) = error.downcast_ref::<cloud::SyncError>() {
        return match e {
            cloud::SyncError::Changed => "source_changed",
            cloud::SyncError::RemoteMoved => "remote_changed",
            cloud::SyncError::References => "references",
            cloud::SyncError::Clock => "clock",
            cloud::SyncError::Capacity => "capacity",
            cloud::SyncError::Authorization => "authorization",
            // A dataset written by a newer HSPTerm: nothing a retry, another
            // password or a new device can fix — only an upgrade.
            cloud::SyncError::NewerDataset => "newer_dataset",
            _ => "data",
        };
    }
    if let Some(e) = error.downcast_ref::<drive_oauth::AuthorizationError>() {
        return match e {
            drive_oauth::AuthorizationError::Denied => "authorization",
            drive_oauth::AuthorizationError::Cancelled => "cancelled",
            drive_oauth::AuthorizationError::Configuration => "data",
            drive_oauth::AuthorizationError::Busy => "authorization_busy",
            _ => "network",
        };
    }
    if let Some(e) = error.downcast_ref::<webdav::TransportError>() {
        return match e {
            webdav::TransportError::WriteUnknown => "write_unknown",
            webdav::TransportError::Denied => "denied",
            webdav::TransportError::Directory => "directory",
            webdav::TransportError::Cancelled => "cancelled",
            webdav::TransportError::Capacity => "capacity",
            _ => "network",
        };
    }
    "failed"
}
fn finish(owner: &Owner, op: &Operation, code: &'static str) {
    let mut state = owner.status.lock();
    let mut current = owner.operation.lock();
    if !current.as_ref().is_some_and(|o| o.id == op.id) {
        return;
    }
    current.take();
    state.phase = if code == "cancelled" {
        "cancelled"
    } else {
        "failed"
    };
    state.error = Some(code);
    state.detail = (code != "cancelled").then(|| op.detail());
    state.review = None;
    state.remote_published = op.remote_published.load(Ordering::Acquire);
    state.write_unknown = op.attempting_put.load(Ordering::Acquire) || code == "write_unknown";
    state.authorization_unknown = op.authorization_unknown.load(Ordering::Acquire);
    state.sequence = state.sequence.wrapping_add(1);
    owner.changes.send_replace(state.sequence);
    op.cancel.cancel();
}
/// End the operation for `error`: the status code, the structured detail, the
/// status panel and the run log all state the same cause. Used for every
/// failure path, confirm included (it used to log nothing but the public
/// blanket message, which hid the real code and step).
fn fail(owner: &Owner, op: &Operation, error: &anyhow::Error) -> &'static str {
    let code = failure(error, op);
    *op.error.lock() = variant_name(error);
    finish(owner, op, code);
    if code != "cancelled" {
        let line = owner
            .status
            .lock()
            .detail
            .as_ref()
            .map(Detail::line)
            .unwrap_or_default();
        crate::run_log::sync_failure(code, typed_kind(error).unwrap_or("operation"), &line);
    }
    code
}
/// A recovered unstamped divergence is a real repair of this device's sync
/// state: the run log records what was re-stamped.
fn recovered(op: &Operation, units: &[String]) {
    if units.is_empty() {
        return;
    }
    let mut kinds: Vec<(&'static str, usize)> = Vec::new();
    let mut references = Vec::new();
    for id in units {
        let kind = cloud::diag::unit_kind(id);
        match kinds.iter_mut().find(|(k, _)| *k == kind) {
            Some((_, count)) => *count += 1,
            None => kinds.push((kind, 1)),
        }
        references.push(format!("{kind}:{}", cloud::diag::unit_ref(id)));
    }
    op.progress(|progress| progress.restamped = Some(units.len()));
    let kinds: Vec<String> = kinds
        .into_iter()
        .map(|(kind, count)| format!("{kind}:{count}"))
        .collect();
    crate::run_log::sync_recovery(units.len(), &kinds.join(","), &references.join(","));
}
pub(crate) fn open() -> Result<String> {
    crate::api::with_vault(|v| {
        let eligible = settings::eligible(v)?;
        let mut global = registry().lock();
        ensure!(
            global.as_ref().is_none_or(|o| o.stop.is_cancelled()),
            "已有活动同步监视器"
        );
        let id = format!("sync-owner-{:032x}", rand::random::<u128>());
        let (changes, _) = watch::channel(0);
        let initial_versions = cloud::journal::versions().borrow().clone();
        let root = Arc::new(Owner {
            status: Mutex::new(Status {
                owner: id.clone(),
                vault_scope: v.instance_id().into(),
                sequence: 0,
                eligible,
                operation: None,
                phase: "idle",
                error: None,
                detail: None,
                review: None,
                snapshots: vec![],
                commits: 0,
                configuration_updates: 0,
                remote_published: false,
                write_unknown: false,
                authorization_unknown: false,
            }),
            operation: Mutex::new(None),
            stop: CancellationToken::new(),
            changes,
            initial_versions,
        });
        *global = Some(root);
        Ok(id)
    })
}
pub(crate) fn status(id: &str) -> Result<String> {
    Ok(serde_json::to_string(&*owner(id)?.status.lock())?)
}
pub(crate) async fn watch_status(
    id: String,
    sink: crate::frb_generated::StreamSink<String>,
) -> Result<()> {
    let root = owner(&id)?;
    let mut changes = root.changes.subscribe();
    let mut edits = cloud::journal::versions();
    // Snapshot only. Persisted dirty state at startup is not a new edit.
    let mut seen = root.initial_versions.clone();
    if sink
        .add(serde_json::to_string(
            &serde_json::json!({ "kind":"state", "value": &*root.status.lock() }),
        )?)
        .is_err()
    {
        return Ok(());
    }
    let current = edits.borrow_and_update().clone();
    let scope = root.status.lock().vault_scope.clone();
    if current.contains_key(&scope)
        && current.get(&scope) != seen.get(&scope)
        && sink
            .add(serde_json::to_string(
                &serde_json::json!({"kind":"configurationEdited","owner":id,"vault_scope":scope}),
            )?)
            .is_err()
    {
        return Ok(());
    }
    seen = current;
    loop {
        tokio::select! { biased;
            _ = root.stop.cancelled() => break,
            changed = changes.changed() => {
                if changed.is_err() { break; }
                let state = root.status.lock().clone();
                if sink.add(serde_json::to_string(&serde_json::json!({"kind":"state","value":state}))?).is_err() { break; }
            }
            edited = edits.changed() => {
                if edited.is_err() { break; }
                let versions = edits.borrow_and_update().clone();
                let state = root.status.lock().clone();
                let current = versions.get(&state.vault_scope).copied();
                let is_new = current.is_some() && current != seen.get(&state.vault_scope).copied();
                seen = versions;
                if is_new && sink.add(serde_json::to_string(&serde_json::json!({"kind":"configurationEdited","owner":id,"vault_scope":state.vault_scope}))?).is_err() { break; }
            }
        }
    }
    Ok(())
}
pub(crate) fn settings_saved(scope: &str, eligible: bool) {
    let root = registry().lock().clone();
    let Some(root) = root else {
        return;
    };
    if root.status.lock().vault_scope != scope || root.stop.is_cancelled() {
        return;
    }
    // Cancel an original-target request before another round can be issued.
    if let Some(op) = root.operation.lock().clone() {
        op.cancel.cancel();
    }
    root.emit(|s| {
        s.eligible = eligible;
        s.snapshots.clear();
    });
}
pub(crate) fn authorization_changed(
    target: &settings::View,
    account: &hspterm_storage_sync::google_drive_account::View,
) {
    let Some(target_value) = &target.target else {
        return;
    };
    let Some(binding) = &target_value.drive else {
        return;
    };
    if target.vault_scope != account.vault_scope {
        return;
    }
    let eligible = target_value.enabled
        && account.client_id.as_deref() == Some(binding.client_id.as_str())
        && account.authorization_id.as_deref() == Some(binding.authorization_id.as_str());
    // A Drive login/logout must not cancel an unrelated WebDAV operation.
    settings_saved(&target.vault_scope, eligible);
}
pub(crate) fn vault_replaced() {
    if let Some(root) = registry().lock().take() {
        root.stop.cancel();
        let operation = root.operation.lock().clone();
        if let Some(op) = operation {
            op.cancel.cancel();
            // Keep the original owner discoverable until the actual worker
            // gate drains. The application can still await close/cancel after
            // a backup restore or a successful Vault switch. One global
            // operation permit bounds owners with live resources to one.
            let id = root.status.lock().owner.clone();
            retiring().lock().insert(id.clone(), root.clone());
            tokio::spawn(async move {
                let _lease = op.gate.clone().acquire_owned().await;
                op.pending.lock().take();
                finish(&root, &op, "cancelled");
                retiring().lock().remove(&id);
            });
        }
    }
}
pub(crate) fn reserve(id: &str) -> Result<String> {
    let root = owner(id)?;
    let mut state = root.status.lock();
    let mut current = root.operation.lock();
    ensure!(
        !root.stop.is_cancelled() && current.is_none(),
        "另一项同步尚未结束"
    );
    let permit = gate()
        .try_acquire_owned()
        .context("上一次同步仍在释放资源，请稍后重试")?;
    let operation = format!("sync-operation-{:032x}", rand::random::<u128>());
    let op = Arc::new(Operation {
        id: operation.clone(),
        cancel: root.stop.child_token(),
        gate: Arc::new(Semaphore::new(1)),
        pending: Mutex::new(None),
        started: AtomicBool::new(false),
        attempting_put: AtomicBool::new(false),
        remote_published: AtomicBool::new(false),
        authorization_unknown: AtomicBool::new(false),
        stage: Mutex::new("reserved"),
        error: Mutex::new(None),
        progress: Mutex::new(Progress::default()),
        notes: Mutex::new(None),
        _permit: permit,
    });
    *current = Some(op.clone());
    state.operation = Some(operation.clone());
    state.phase = "reserved";
    state.error = None;
    state.detail = None;
    state.review = None;
    state.remote_published = false;
    state.write_unknown = false;
    state.authorization_unknown = false;
    state.sequence = state.sequence.wrapping_add(1);
    root.changes.send_replace(state.sequence);
    drop(current);
    drop(state);
    let weak = Arc::downgrade(&root);
    let weak_op = Arc::downgrade(&op);
    tokio::spawn(async move {
        tokio::select! { _ = op_stop(&weak_op) => {}, _ = tokio::time::sleep(Duration::from_secs(300)) => {} }
        if let (Some(root), Some(op)) = (weak.upgrade(), weak_op.upgrade())
            && root.operation(&op.id).is_ok()
        {
            op.cancel.cancel();
            let _lease = op.gate.clone().acquire_owned().await;
            op.pending.lock().take();
            finish(&root, &op, "cancelled");
        }
    });
    Ok(operation)
}
async fn op_stop(op: &std::sync::Weak<Operation>) {
    let token = op.upgrade().map(|o| o.cancel.clone());
    if let Some(token) = token {
        token.cancelled().await;
    }
}
fn acquire(root: &Arc<Owner>, op: &Arc<Operation>) -> Result<Arc<OwnedSemaphorePermit>> {
    root.check(op)?;
    Ok(Arc::new(
        op.gate
            .clone()
            .try_acquire_owned()
            .context("同步操作仍在处理中")?,
    ))
}
fn ensure_source(root: &Owner, op: &Operation, flow: &Workflow) -> Result<()> {
    crate::api::with_vault(|v| {
        root.check(op)?;
        flow.target.ensure_proposal(&flow.proposal)?;
        flow.target.ensure_current(v)?;
        flow.baseline
            .ensure_current(v, &flow.proposal, cloud::journal::now_millis()?)?;
        Ok(())
    })
}
/// The first verified read of an existing remote object cannot be decrypted
/// by this device: the sync password participates in collection derivation,
/// so it must match the device that originally created the dataset. Distinct
/// from a generic Invalid so the status panel can state the real cause.
#[derive(Debug)]
struct FirstReadMismatch;
impl std::fmt::Display for FirstReadMismatch {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("无法读取云端配置：同步密码不匹配、版本不支持或数据损坏，未修改本机配置")
    }
}
impl std::error::Error for FirstReadMismatch {}

/// The remote object decrypts under this device's password but carries a
/// different collection identifier: a dataset created by an OLD (manual or
/// random collection) version. This device never synchronized that
/// identifier, so it must not silently adopt it — the original device
/// re-saves its sync target to migrate the dataset to the derived
/// identifier first. Distinct from a password mismatch.
#[derive(Debug)]
struct LegacyCollectionDataset;
impl std::fmt::Display for LegacyCollectionDataset {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(
            "云端数据集由旧版本标识创建：需在原设备重新保存同步目标迁移后再接入，未应用任何配置",
        )
    }
}
impl std::error::Error for LegacyCollectionDataset {}

/// Stable, typed run-log category for the configuration sync failure causes
/// that users can act on. Never formats foreign error payloads.
pub(crate) fn typed_kind(error: &anyhow::Error) -> Option<&'static str> {
    if error.is::<FirstReadMismatch>() {
        return Some("sync.first_read_decrypt");
    }
    if error.is::<LegacyCollectionDataset>() {
        return Some("sync.first_read_legacy_collection");
    }
    if let Some(e) = error.downcast_ref::<cloud::SyncError>() {
        return Some(match e {
            cloud::SyncError::Invalid => "sync.invalid",
            cloud::SyncError::Capacity => "sync.capacity",
            cloud::SyncError::Changed => "sync.changed",
            cloud::SyncError::RemoteMoved => "sync.remote_changed",
            cloud::SyncError::Clock => "sync.clock",
            cloud::SyncError::References => "sync.references",
            cloud::SyncError::TargetChange => "sync.target_change",
            cloud::SyncError::KeyChange => "sync.key_change",
            cloud::SyncError::LegacyCollection => "sync.first_read_legacy_collection",
            cloud::SyncError::NewerDataset => "sync.newer_dataset",
            cloud::SyncError::CredentialTarget => "sync.credential_target",
            cloud::SyncError::Authorization => "sync.authorization",
            cloud::SyncError::Storage(_) => "sync.storage",
        });
    }
    if let Some(e) = error.downcast_ref::<webdav::TransportError>() {
        return Some(match e {
            webdav::TransportError::Configuration => "webdav.configuration",
            webdav::TransportError::Cancelled => "webdav.cancelled",
            webdav::TransportError::Network => "webdav.network",
            webdav::TransportError::Denied => "webdav.denied",
            webdav::TransportError::Response => "webdav.response",
            webdav::TransportError::Directory => "webdav.directory",
            webdav::TransportError::Capacity => "webdav.capacity",
            webdav::TransportError::WriteUnknown => "webdav.write_unknown",
        });
    }
    None
}

/// Stage names of the four checks around one verified read, for the failure
/// detail: the same function serves the prepare read and the re-read after a
/// lost conditional publication.
type Stages = [&'static str; 4];
const PREPARE_READ: Stages = [
    "prepare.ensure_source",
    "prepare.read",
    "prepare.accept",
    "prepare.recheck_source",
];
const CONFIRM_REREAD: Stages = [
    "confirm.reread.ensure_source",
    "confirm.reread.read",
    "confirm.reread.accept",
    "confirm.reread.recheck_source",
];
async fn read_step(
    root: &Arc<Owner>,
    op: &Arc<Operation>,
    lease: &Arc<OwnedSemaphorePermit>,
    stages: &'static Stages,
    flow: Workflow,
) -> Result<Workflow> {
    let (r, o) = (root.clone(), op.clone());
    let flow = blocking(op, lease, move || {
        ensure_source(&r, &o, &flow)?;
        Ok(flow)
    })
    .await?;
    op.at(stages[1]);
    let read = flow.transport.read(&op.cancel).await;
    let response = match read {
        Ok(response) => response,
        Err(error) => {
            let http = flow.transport.diagnostic();
            op.progress(|progress| progress.http = http);
            return Err(anyhow::Error::new(error));
        }
    };
    // First contact with an existing remote object whose decryption under the
    // expected collection fails: the plaintext header separates a genuinely
    // different password from a dataset still addressed by a LEGACY
    // (pre-derivation, manual/random) collection identifier. Only a device
    // that previously synchronized that identifier (archived or active local
    // baseline) may ADOPT the object, migrating it in place under the derived
    // identifier via the next conditional publication; every other device is
    // told to re-save the target on the ORIGINAL device instead of a
    // misleading "password does not match".
    let legacy_collection = match &response {
        cloud::RemoteRead::Present { ciphertext, .. } => {
            cloud::Document::header_collection(ciphertext)
                .filter(|c| *c != flow.target.target().collection)
        }
        _ => None,
    };
    let first_contact =
        flow.baseline.etag().is_none() && matches!(response, cloud::RemoteRead::Present { .. });
    let (r, o) = (root.clone(), op.clone());
    let flow = blocking(op, lease, move || {
        let mut flow = flow;
        r.check(&o)?;
        o.at(stages[2]);
        let adopt_legacy = match legacy_collection {
            Some(collection) => {
                crate::api::with_vault(|v| Ok(cloud::archives::known_collection(v, &collection)))?
            }
            None => false,
        };
        o.at(stages[2]);
        let step = match flow.exchange.accept_read(
            response,
            flow.target.password(),
            cloud::journal::now_millis()?,
            adopt_legacy,
        ) {
            Ok(step) => step,
            Err(cloud::SyncError::LegacyCollection) => {
                return Err(anyhow::Error::new(LegacyCollectionDataset));
            }
            Err(cloud::SyncError::Invalid) if first_contact => {
                return Err(anyhow::Error::new(FirstReadMismatch));
            }
            Err(error) => return Err(anyhow::Error::new(error)),
        };
        // The user already answered this question for exactly this local
        // source and dataset: replay the whole-direction choice instead of
        // reporting the same both-modified units (and re-opening the dialog)
        // on every attempt after a failed publication or apply.
        let step = if !step.summary().diverged.is_empty()
            && let Some(direction) = flow.remembered
        {
            flow.exchange.resolve_divergence(
                direction,
                flow.target.password(),
                cloud::journal::now_millis()?,
            )?
        } else {
            step
        };
        flow.step = Some(step);
        o.at(stages[3]);
        ensure_source(&r, &o, &flow)?;
        Ok(flow)
    })
    .await?;
    op.progress(|progress| {
        progress.reads = Some(flow.exchange.reads());
        progress.folds = Some(flow.exchange.folds());
    });
    root.emit(|s| s.snapshots = flow.exchange.snapshots());
    Ok(flow)
}
fn publish_review(root: &Owner, op: &Operation, mut flow: Workflow) -> Result<()> {
    root.check(op)?;
    let step = flow.step.as_ref().context("同步合并结果缺失")?;
    let token = format!("sync-review-{:032x}", rand::random::<u128>());
    let review = Review {
        token: token.clone(),
        endpoint: flow.target.target().endpoint.clone(),
        collection: flow.target.target().collection.clone(),
        summary: step.summary(),
        uploads: step.uploads(),
        references: matches!(step, ExchangeStep::References(_)),
    };
    let references = review.references;
    flow.review = Some(token);
    *op.pending.lock() = Some(flow);
    root.emit(|state| {
        state.phase = if references { "references" } else { "review" };
        state.error = None;
        state.detail = None;
        state.review = Some(review);
    });
    Ok(())
}
async fn prepare_target(
    root: &Arc<Owner>,
    op: &Arc<Operation>,
    lease: &Arc<OwnedSemaphorePermit>,
) -> Result<(settings::ActiveTarget, Transport)> {
    let (r, o) = (root.clone(), op.clone());
    op.at("prepare.target");
    let target = blocking(op, lease, move || {
        crate::api::with_vault(|v| {
            r.check(&o)?;
            ensure!(
                v.instance_id() == r.status.lock().vault_scope,
                "原配置库已改变"
            );
            let source = settings::load(v)?;
            Ok(settings::capture(v, &source.vault_scope, &source.revision)?)
        })
    })
    .await?;
    op.progress(|progress| {
        progress.derivation = Some(settings::derivation(target.target(), target.password()));
    });
    if target.target().drive.is_none() {
        return blocking(op, lease, move || {
            let transport = Transport::WebDav(target.webdav()?);
            Ok((target, transport))
        })
        .await;
    }
    // The same one-account gate covers browser authorization, object discovery
    // and sync refresh. Never race two rotations of the same stored token.
    let credential = crate::drive_authorization::credential_lease()?;
    let (r, o) = (root.clone(), op.clone());
    let kept = credential.clone();
    let mut target = blocking(op, lease, move || {
        let _credential = kept;
        crate::api::with_vault(|v| {
            r.check(&o)?;
            target.ensure_current(v)?;
            Ok(target)
        })
    })
    .await?;
    // Only an actual operation reaches refresh. No Vault, registry or UI lock
    // spans this HTTPS request, and SSH/proxy credentials are never substituted.
    let account = target.take_drive_account()?;
    let client = account.client();
    op.authorization_unknown.store(true, Ordering::Release);
    let refreshed = drive_oauth::refresh(
        &client,
        account.refresh_token(),
        target.proxy(),
        target.target().timeout_seconds,
        &op.cancel,
    )
    .await?;
    drop(client);
    let (r, o) = (root.clone(), op.clone());
    let kept = credential.clone();
    let (target, access) = blocking(op, lease, move || {
        let _credential = kept;
        crate::api::with_vault(|v| {
            r.check(&o)?;
            target.ensure_current(v)?;
            let source = settings::load(v)?;
            // Cancellation and the local rotation ACK have an explicit ordering.
            // Rotation never acknowledges an uploaded configuration document.
            let state = r.status.lock();
            let current = r.operation.lock();
            ensure!(
                !r.stop.is_cancelled()
                    && !o.cancel.is_cancelled()
                    && state.operation.as_deref() == Some(o.id.as_str())
                    && current.as_ref().is_some_and(|p| p.id == o.id),
                "原同步操作已取消"
            );
            let (account, access) =
                account.accept_refresh(v, refreshed, &target.target_preconditions())?;
            o.authorization_unknown.store(false, Ordering::Release);
            let updated = settings::capture(v, &source.vault_scope, &source.revision)?;
            updated.ensure_account(&account)?;
            account.ensure_current(v)?;
            Ok((updated, access))
        })
    })
    .await?;
    blocking(op, lease, move || {
        let binding = target
            .target()
            .drive
            .as_ref()
            .context("原Drive对象绑定已改变")?;
        let transport = Transport::Drive {
            files: drive_files::DriveFiles::new(
                access,
                target.proxy(),
                target.target().timeout_seconds,
            )?,
            id: binding.file_id.clone(),
            collection: target.target().collection.clone(),
        };
        Ok((target, transport))
    })
    .await
}
pub(crate) async fn prepare(id: String, operation: String) -> Result<String> {
    prepare_impl(id, operation, None).await
}
pub(crate) async fn prepare_snapshot(
    id: String,
    operation: String,
    snapshot: String,
) -> Result<String> {
    prepare_impl(id, operation, Some(snapshot)).await
}
async fn prepare_impl(id: String, operation: String, snapshot: Option<String>) -> Result<String> {
    let root = owner(&id)?;
    let op = root.operation(&operation)?;
    let lease = acquire(&root, &op)?;
    ensure!(
        !op.started.swap(true, Ordering::AcqRel),
        "同步准备已执行，不重复请求"
    );
    let mut abort = AbortGuard {
        op: op.clone(),
        completed: false,
    };
    root.emit(|s| s.phase = "reading");
    let result = async {
        op.at("prepare.snapshot");
        if let Some(id) = &snapshot {
            ensure!(
                id.len() == 64 && id.bytes().all(|b| b.is_ascii_hexdigit()),
                "历史快照标识无效"
            );
            if !root.status.lock().snapshots.iter().any(|s| s.id == *id) {
                // Outside a blocking step: the reason is attached directly.
                *op.notes.lock() = Some(cloud::diag::Notes {
                    reason: Some("snapshot.not_listed"),
                    ..Default::default()
                });
                return Err(cloud::SyncError::Changed.into());
            }
        }

        let (target, transport) = prepare_target(&root, &op, &lease).await?;
        let (r, o) = (root.clone(), op.clone());
        op.at("prepare.baseline");
        let ((flow, info), restamped) = blocking(&op, &lease, move || {
            let (baseline, proposal, remembered, restamped, info) = crate::api::with_vault(|v| {
                r.check(&o)?;
                target.ensure_current(v)?;
                o.at("prepare.baseline");
                let baseline = Baseline::load(
                    v,
                    &target.target().collection,
                    cloud::journal::now_millis()?,
                )?;
                o.at("prepare.recover");
                // A device left with an unjournaled divergence (an older
                // apply, a restored backup) can never pass the next capture.
                // Record it as the pending local mutation it is, so this
                // exchange publishes it instead of failing forever.
                let restamped = baseline.restamp_unjournaled(v, cloud::journal::now_millis()?)?;
                o.at("prepare.capture");
                let proposal = baseline.capture_local(v, cloud::journal::now_millis()?)?;
                target.ensure_proposal(&proposal)?;
                let remembered = cloud::journal::remembered_direction(
                    v,
                    &target.target().collection,
                    proposal.source_revision(),
                )?;
                let info = baseline.diagnostics();
                Ok((baseline, proposal, remembered, restamped, info))
            })?;
            let exchange = Exchange::new(&proposal, baseline.document());
            let flow = Workflow {
                target,
                baseline,
                proposal,
                transport,
                exchange,
                step: None,
                review: None,
                restore: false,
                remembered,
            };
            Ok(((flow, info), restamped))
        })
        .await?;
        op.progress(|progress| progress.baseline = Some(info));
        recovered(&op, &restamped);
        // The ONLY directory write in the protocol: one explicit MKCOL of the
        // object's parent collection before this device's FIRST verified
        // exchange with a WebDAV target (no stored baseline ETag yet). A
        // stored ETag means a previous round already confirmed the collection.
        if let (Transport::WebDav(client), None) = (&flow.transport, flow.baseline.etag()) {
            op.at("prepare.ensure_collection");
            let ensured = client.ensure_collection(&op.cancel).await;
            if ensured.is_err() {
                let http = flow.transport.diagnostic();
                op.progress(|progress| progress.http = http);
            }
            ensured?;
        }
        let mut flow = read_step(&root, &op, &lease, &PREPARE_READ, flow).await?;
        if let Some(snapshot) = snapshot {
            let (r, o) = (root.clone(), op.clone());
            op.at("prepare.restore_snapshot");
            flow = blocking(&op, &lease, move || {
                ensure_source(&r, &o, &flow)?;
                flow.step = Some(flow.exchange.restore_snapshot(
                    &snapshot,
                    flow.target.password(),
                    cloud::journal::now_millis()?,
                )?);
                flow.restore = true;
                Ok(flow)
            })
            .await?;
        }
        publish_review(&root, &op, flow)?;
        status(&id)
    }
    .await;
    abort.completed = true;
    if let Err(error) = &result {
        // The status code, the structured detail, the status panel, the run
        // log and (below) the public summary all carry the same cause.
        fail(&root, &op, error);
    }
    // Keep the typed cause in the returned public summary as well; the old
    // blanket message hid password/collection mismatches, MKCOL failures and
    // authentication errors that the status panel already knew about. The
    // structured reason of the failing check picks the `Invalid` wording.
    result.map_err(|error| public_failure(error, op.detail().reason))
}
/// The public summary of a failed prepare: a NEW source-less error carrying
/// one static literal, so the typed cause survives the FRB boundary without
/// any inner payload. A newer dataset is named as such — never folded into
/// the password/data-version mismatch the user cannot fix by re-entering a
/// correct password. The plain `Invalid` is split by the structured reason
/// of the check that rejected (`reason` of the operation's detail): a wrong
/// password or derivation, an unreadable local baseline, or damaged data —
/// so the user is sent to the right setting instead of re-entering a correct
/// password for a corrupt object.
fn public_failure(error: anyhow::Error, reason: Option<&'static str>) -> anyhow::Error {
    if error.is::<FirstReadMismatch>() {
        // A first contact that cannot open the object: the same reason-based
        // wording as an acknowledged device, never the blanket.
        return anyhow::anyhow!(invalid_summary(reason));
    }
    if error.is::<LegacyCollectionDataset>() {
        return anyhow::anyhow!(
            "云端数据集由旧版本标识创建：请先在原设备重新保存同步目标（迁移为新派生标识），未应用任何配置"
        );
    }
    match error.downcast_ref::<cloud::SyncError>() {
        Some(cloud::SyncError::Invalid) => anyhow::anyhow!(invalid_summary(reason)),
        Some(cloud::SyncError::NewerDataset) => {
            anyhow::anyhow!("云端数据由更新版本的 HSPTerm 写入；请升级本机后再同步")
        }
        Some(cloud::SyncError::RemoteMoved) => {
            anyhow::anyhow!("云端正被另一台设备更新；本机修改已保留，请稍后重试")
        }
        _ => match error.downcast_ref::<webdav::TransportError>() {
            Some(webdav::TransportError::Directory) => {
                anyhow::anyhow!("同步目录未就绪：请在服务器确认 <根>/hspterm 目录与根地址")
            }
            Some(webdav::TransportError::Denied) => {
                anyhow::anyhow!("WebDAV 认证被拒绝")
            }
            _ => anyhow::anyhow!("同步准备未完成；请查看同步状态后明确重试"),
        },
    }
}
/// Which form of `Invalid` the user can act on, by the reason word the
/// rejecting check recorded (see `cloud_sync::diag`). A reason this bridge
/// does not know keeps the general summary.
fn invalid_summary(reason: Option<&'static str>) -> &'static str {
    const PASSWORD: &str = "无法读取云端配置：同步密码或派生标识与该数据集不一致，未修改本机配置；请核对两端同步密码与地址路径，或用本机配置覆盖云端";
    const LOCAL_PASSWORD: &str =
        "本机保存的同步密码无效（为空或过长），未修改本机配置；请重新保存同步目标";
    const BASELINE: &str = "本机同步基线或变更记录无法读取，未修改本机配置；请导出运行日志后排查";
    const DAMAGED: &str = "无法读取云端配置：数据格式损坏或版本不受支持，未修改本机配置";
    const INCOMPLETE: &str = "云端同步对象为空或不完整（未完成的写入、被截断或服务器返回了错误页），未修改本机配置；可用本机配置覆盖云端";
    const NOT_AN_OBJECT: &str = "云端地址上的内容不是 HSPTerm 同步对象（已损坏或被其他内容替换），未修改本机配置；可用本机配置覆盖云端";
    const GENERAL: &str = "无法读取云端配置：同步密码不匹配、版本不支持或数据损坏，未修改本机配置";
    match reason {
        Some("envelope.aead" | "envelope.legacy_aead") => PASSWORD,
        Some("envelope.password") => LOCAL_PASSWORD,
        Some("envelope.short") => INCOMPLETE,
        Some("envelope.shape" | "envelope.header") => NOT_AN_OBJECT,
        Some(r)
            if r.starts_with("ledger.") || r.starts_with("journal.") || r.starts_with("etag.") =>
        {
            BASELINE
        }
        Some(r) if r.starts_with("envelope.") => DAMAGED,
        Some(_) => DAMAGED,
        None => GENERAL,
    }
}

async fn commit(
    root: Arc<Owner>,
    op: Arc<Operation>,
    lease: &Arc<OwnedSemaphorePermit>,
    flow: Workflow,
    acknowledged: Acknowledged,
) -> Result<()> {
    let agents = crate::agents::gate().write_owned().await;
    let task = op.clone();
    blocking(&op, lease, move || {
        let op = task;
        let _agents = agents;
        crate::transfers::restore_configuration(|| {
            crate::api::with_vault(|v| {
                root.check(&op)?;
                let source_scope = root.status.lock().vault_scope.clone();
                let snapshots = acknowledged.snapshots();
                op.at("apply.prepare");
                let plan = flow.baseline.prepare_acknowledged(
                    v,
                    &flow.proposal,
                    &acknowledged,
                    cloud::journal::now_millis()?,
                )?;
                let next_scope = plan.next_scope().to_owned();
                let display_sources = crate::api::display_sources();
                let changed = plan.changed_units().to_vec();
                let changed_hosts = plan.changed_hosts().to_vec();
                op.at("apply.inspect_candidate");
                let (settings, updates, preferences) = plan.inspect_candidate(|candidate| {
                    let settings =
                        hspterm_storage_sync::transfer_settings::TransferSettings::load(candidate)?;
                    let updates = display_sources
                        .into_iter()
                        .filter(|(_, s)| {
                            s.vault_scope == source_scope
                                && (changed
                                    .iter()
                                    .any(|id| id == "config-terminal-decorations-v1")
                                    || s.host.as_ref().is_some_and(|h| changed.contains(h)))
                        })
                        .map(|(id, old)| {
                            let decorator = crate::display::capture(candidate, old.host.as_deref())
                                .map_err(|_| backup::BackupError::Invalid)?
                                .decorator;
                            Ok((id, old.host, decorator))
                        })
                        .collect::<backup::Result<Vec<_>>>()?;
                    let preferences = if changed
                        .iter()
                        .any(|id| id == hspterm_storage_sync::terminal_preferences::RECORD)
                    {
                        Some(
                            hspterm_storage_sync::terminal_preferences::load(candidate)
                                .map_err(|_| backup::BackupError::Invalid)?
                                .value
                                .validated()
                                .map_err(|_| backup::BackupError::Invalid)?,
                        )
                    } else {
                        None
                    };
                    Ok((settings, updates, preferences))
                })?;
                // Vault -> owner is the only nested order. Cancel takes this owner
                // lock and linearizes before the commit, or sees its committed ACK.
                let mut state = root.status.lock();
                let mut current = root.operation.lock();
                ensure!(
                    !op.cancel.is_cancelled()
                        && !root.stop.is_cancelled()
                        && current.as_ref().is_some_and(|p| p.id == op.id),
                    "同步已取消，未应用本机配置"
                );
                op.at("apply.commit");
                crate::api::invalidate_synchronized_agents(&changed_hosts)?;
                plan.commit(v)?;
                crate::api::configuration_synchronized(
                    &source_scope,
                    updates,
                    preferences.as_ref(),
                );
                state.vault_scope = next_scope;
                state.phase = "committed";
                state.snapshots = snapshots;
                state.error = None;
                state.detail = None;
                state.review = None;
                state.commits = state.commits.saturating_add(1);
                state.remote_published = op.remote_published.load(Ordering::Acquire);
                state.write_unknown = false;
                state.authorization_unknown = false;
                if !changed.is_empty() {
                    state.configuration_updates = state.configuration_updates.saturating_add(1);
                }
                current.take();
                state.sequence = state.sequence.wrapping_add(1);
                root.changes.send_replace(state.sequence);
                op.cancel.cancel();
                Ok(((), settings))
            })
        })
    })
    .await
}
pub(crate) async fn confirm(id: String, operation: String, review: String) -> Result<String> {
    let root = owner(&id)?;
    let op = root.operation(&operation)?;
    let lease = acquire(&root, &op)?;
    let mut flow = {
        let state = root.status.lock();
        ensure!(
            state.phase == "review" && state.review.as_ref().is_some_and(|r| r.token == review),
            "原同步审阅已失效"
        );
        op.pending
            .lock()
            .take()
            .filter(|f| f.review.as_deref() == Some(review.as_str()))
            .context("原同步候选已释放")?
    };
    let mut abort = AbortGuard {
        op: op.clone(),
        completed: false,
    };
    root.emit(|s| {
        s.phase = "publishing";
        s.review = None;
    });
    let result = async {
        let (r, o) = (root.clone(), op.clone());
        op.at("confirm.ensure_source");
        flow = blocking(&op, &lease, move || {
            ensure_source(&r, &o, &flow)?;
            Ok(flow)
        })
        .await?;
        op.at("confirm.candidate");
        let step = flow.step.take().context("同步候选缺失")?;
        let acknowledged = match step {
            ExchangeStep::References(_) => {
                anyhow::bail!("先明确解决原引用冲突，不能直接发布无效配置")
            }
            ExchangeStep::AlreadyCurrent(ack) => {
                if !ack.summary().diverged.is_empty() {
                    anyhow::bail!("两端同时修改的单位未选择整体方向，不能应用")
                }
                ack
            }
            ExchangeStep::Upload(upload) => {
                if !upload.summary().diverged.is_empty() {
                    anyhow::bail!("两端同时修改的单位未选择整体方向，不能发布")
                }
                op.at("confirm.publish");
                op.attempting_put.store(true, Ordering::Release);
                // The transport keeps the outcome of its last request; it is
                // read before the error leaves this scope, so a failed
                // publication reports its method, status and ETag state.
                let published = flow.transport.publish(upload, &op.cancel).await;
                match published {
                    Err(error) => {
                        let http = flow.transport.diagnostic();
                        op.progress(|progress| progress.http = http);
                        return Err(anyhow::Error::new(error));
                    }
                    Ok(webdav::PutResponse::PreconditionFailed) => {
                        op.attempting_put.store(false, Ordering::Release);
                        if flow.restore {
                            // Another writer moved the cloud object between the
                            // rollback decision and its conditional PUT. The
                            // rollback is never silently replayed over that
                            // writer, but this is a REMOTE race — not a local
                            // source change — so it must not surface as
                            // source_changed.
                            return Err(cloud::SyncError::RemoteMoved.into());
                        }
                        let flow = read_step(&root, &op, &lease, &CONFIRM_REREAD, flow).await?;
                        publish_review(&root, &op, flow)?;
                        return status(&id);
                    }
                    Ok(webdav::PutResponse::Confirmed(ack)) => {
                        op.attempting_put.store(false, Ordering::Release);
                        op.remote_published.store(true, Ordering::Release);
                        ack
                    }
                }
            }
        };
        root.emit(|s| s.phase = "applying");
        commit(root.clone(), op.clone(), &lease, flow, acknowledged).await?;
        status(&id)
    }
    .await;
    abort.completed = true;
    if let Err(error) = &result {
        fail(&root, &op, error);
    }
    result.map_err(|_| anyhow::anyhow!("同步未完成；保留本机修改，请查看同步状态"))
}
/// The explicit recovery for a cloud object this device cannot open (see
/// [`cloud::Exchange::accept_replace`]): the user, told that the cloud's
/// current content will be replaced by THIS device's configuration and that
/// other devices merge their pending changes against it afterwards, asked
/// for it from the settings page. The ordinary prepare is not blocked by its
/// own `Invalid` — this operation reads the same object, replaces it only if
/// it still does not open, and publishes under the validator of the bytes
/// that were read. A readable object takes the ordinary review instead (the
/// user confirms a merge, never a replacement); a legacy identifier keeps its
/// adoption path and a newer dataset its upgrade, both refused here.
pub(crate) async fn replace_cloud(id: String, operation: String) -> Result<String> {
    let root = owner(&id)?;
    let op = root.operation(&operation)?;
    let lease = acquire(&root, &op)?;
    ensure!(
        !op.started.swap(true, Ordering::AcqRel),
        "同步准备已执行，不重复请求"
    );
    let mut abort = AbortGuard {
        op: op.clone(),
        completed: false,
    };
    root.emit(|s| s.phase = "reading");
    let result = async {
        let (target, transport) = prepare_target(&root, &op, &lease).await?;
        let (r, o) = (root.clone(), op.clone());
        op.at("replace.baseline");
        let ((flow, info), restamped) = blocking(&op, &lease, move || {
            let (baseline, proposal, info, restamped) = crate::api::with_vault(|v| {
                r.check(&o)?;
                target.ensure_current(v)?;
                o.at("replace.baseline");
                let baseline = cloud::Baseline::load(
                    v,
                    &target.target().collection,
                    cloud::journal::now_millis()?,
                )?;
                o.at("replace.recover");
                let restamped = baseline.restamp_unjournaled(v, cloud::journal::now_millis()?)?;
                o.at("replace.capture");
                let proposal = baseline.capture_local(v, cloud::journal::now_millis()?)?;
                target.ensure_proposal(&proposal)?;
                let info = baseline.diagnostics();
                Ok((baseline, proposal, info, restamped))
            })?;
            let exchange = cloud::Exchange::new(&proposal, baseline.document());
            let flow = Workflow {
                target,
                baseline,
                proposal,
                transport,
                exchange,
                step: None,
                review: None,
                restore: false,
                remembered: None,
            };
            Ok(((flow, info), restamped))
        })
        .await?;
        op.progress(|progress| progress.baseline = Some(info));
        recovered(&op, &restamped);
        // One verified read: the object's validator guards the publication.
        let (r, o) = (root.clone(), op.clone());
        let flow = blocking(&op, &lease, move || {
            let checked = ensure_source(&r, &o, &flow);
            checked.map(|_| flow)
        })
        .await?;
        op.at("replace.read");
        let read = flow.transport.read(&op.cancel).await;
        let read = match read {
            Ok(read) => read,
            Err(error) => {
                let http = flow.transport.diagnostic();
                op.progress(|progress| progress.http = http);
                return Err(anyhow::Error::new(error));
            }
        };
        // The object as read — size and byte-shape class — for the record;
        // `accept_replace` consumes the bytes.
        let object = match &read {
            cloud::RemoteRead::Present { ciphertext, .. } => {
                Some((ciphertext.len(), cloud::diag::object_kind(ciphertext)))
            }
            cloud::RemoteRead::Missing => None,
        };
        op.progress(|progress| progress.object = object);
        op.at("replace.accept");
        let (r, o) = (root.clone(), op.clone());
        let mut flow = blocking(&op, &lease, move || {
            let mut flow = flow;
            r.check(&o)?;
            let step = flow.exchange.accept_replace(
                read,
                flow.target.password(),
                cloud::journal::now_millis()?,
            )?;
            flow.step = Some(step);
            ensure_source(&r, &o, &flow)?;
            Ok(flow)
        })
        .await?;
        op.progress(|progress| {
            progress.reads = Some(flow.exchange.reads());
            progress.folds = Some(flow.exchange.folds());
        });
        root.emit(|s| s.snapshots = flow.exchange.snapshots());
        let step = flow.step.take().context("同步候选缺失")?;
        let upload = match step {
            ExchangeStep::Upload(upload) if upload.replaces_unreadable() => upload,
            // Anything readable is the ordinary exchange: the user reviews a
            // merge; nothing is replaced.
            other => {
                flow.step = Some(other);
                publish_review(&root, &op, flow)?;
                return status(&id);
            }
        };
        let (bytes, kind) = op.progress.lock().object.unwrap_or((0, "missing"));
        crate::run_log::sync_replace(bytes, kind, flow.proposal.document().items());
        root.emit(|s| s.phase = "publishing");
        op.at("replace.publish");
        op.attempting_put.store(true, Ordering::Release);
        let published = flow.transport.publish(upload, &op.cancel).await;
        let acknowledged = match published {
            Err(error) => {
                let http = flow.transport.diagnostic();
                op.progress(|progress| progress.http = http);
                return Err(anyhow::Error::new(error));
            }
            // Another device replaced the object between this operation's
            // verified read and its conditional PUT: never overwritten blind.
            Ok(webdav::PutResponse::PreconditionFailed) => {
                return Err(cloud::SyncError::RemoteMoved.into());
            }
            Ok(webdav::PutResponse::Confirmed(acknowledged)) => {
                op.attempting_put.store(false, Ordering::Release);
                op.remote_published.store(true, Ordering::Release);
                acknowledged
            }
        };
        root.emit(|s| s.phase = "applying");
        commit(root.clone(), op.clone(), &lease, flow, acknowledged).await?;
        status(&id)
    }
    .await;
    abort.completed = true;
    if let Err(error) = &result {
        fail(&root, &op, error);
    }
    result.map_err(|error| public_failure(error, op.detail().reason))
}

/// Non-secret unit/dependency metadata only; no credentials, history body or
/// decrypted document is returned. A separate RPC avoids cloning a large
/// choice list into every ordinary monitor notification.
pub(crate) async fn reference_choices(
    id: String,
    operation: String,
    review: String,
) -> Result<String> {
    let root = owner(&id)?;
    let op = root.operation(&operation)?;
    let lease = acquire(&root, &op)?;
    let task = op.clone();
    blocking(&op, &lease, move || {
        let op = task;
        {
            let state = root.status.lock();
            ensure!(
                state.phase == "references"
                    && state.review.as_ref().is_some_and(|r| r.token == review),
                "原引用审阅已失效"
            );
        }
        let pending = op.pending.lock();
        let flow = pending
            .as_ref()
            .filter(|f| f.review.as_deref() == Some(review.as_str()))
            .context("原引用候选已释放")?;
        ensure_source(&root, &op, flow)?;
        let choices = flow
            .exchange
            .reference_choices(flow.step.as_ref().context("原引用候选缺失")?)?;
        Ok(serde_json::to_string(&choices)?)
    })
    .await
}
pub(crate) async fn resolve_references(
    id: String,
    operation: String,
    review: String,
    choices: String,
) -> Result<String> {
    ensure!(choices.len() <= 4 * 1024 * 1024, "引用选择超过安全容量");
    let root = owner(&id)?;
    let op = root.operation(&operation)?;
    let lease = acquire(&root, &op)?;
    let mut abort = AbortGuard {
        op: op.clone(),
        completed: false,
    };
    let flow = {
        let state = root.status.lock();
        ensure!(
            state.phase == "references" && state.review.as_ref().is_some_and(|r| r.token == review),
            "原引用审阅已失效"
        );
        op.pending
            .lock()
            .take()
            .filter(|f| f.review.as_deref() == Some(review.as_str()))
            .context("原引用候选已释放")?
    };
    let (r, o) = (root.clone(), op.clone());
    let result = blocking(&op, &lease, move || {
        let mut flow = flow;
        ensure_source(&r, &o, &flow)?;
        let choices: Vec<cloud::ReferenceSelection> =
            serde_json::from_str(&choices).map_err(|_| cloud::SyncError::Invalid)?;
        let Some(ExchangeStep::References(pending)) = flow.step.as_ref() else {
            anyhow::bail!("原引用候选类型已改变");
        };
        let resolved = match flow.exchange.resolve_references(
            pending,
            &choices,
            flow.target.password(),
            cloud::journal::now_millis()?,
        ) {
            Ok(step) => {
                flow.step = Some(step);
                true
            }
            Err(cloud::SyncError::References) => false,
            Err(error) => return Err(error.into()),
        };
        ensure_source(&r, &o, &flow)?;
        Ok((flow, resolved))
    })
    .await;
    abort.completed = true;
    match result {
        Ok((flow, true)) => publish_review(&root, &op, flow)?,
        Ok((flow, false)) => {
            *op.pending.lock() = Some(flow);
            root.emit(|s| s.error = Some("references"));
        }
        Err(error) => {
            fail(&root, &op, &error);
        }
    }
    status(&id)
}
/// Whole-direction choice for units modified on both sides since the
/// baseline. The direction applies to ALL diverged units together; a fresh
/// review token is issued and the old one can no longer be confirmed.
pub(crate) async fn resolve_direction(
    id: String,
    operation: String,
    review: String,
    direction: String,
) -> Result<String> {
    let root = owner(&id)?;
    let op = root.operation(&operation)?;
    let lease = acquire(&root, &op)?;
    let mut abort = AbortGuard {
        op: op.clone(),
        completed: false,
    };
    let flow = {
        let state = root.status.lock();
        ensure!(
            matches!(state.phase, "review" | "references")
                && state.review.as_ref().is_some_and(|r| r.token == review),
            "原同步审阅已失效"
        );
        op.pending
            .lock()
            .take()
            .filter(|f| f.review.as_deref() == Some(review.as_str()))
            .context("原同步候选已释放")?
    };
    let (r, o) = (root.clone(), op.clone());
    let result = blocking(&op, &lease, move || {
        let mut flow = flow;
        ensure_source(&r, &o, &flow)?;
        let direction = match direction.as_str() {
            "local" => cloud::Divergence::PreferLocal,
            "remote" => cloud::Divergence::PreferRemote,
            _ => return Err(anyhow::anyhow!("整体方向选择无效；未改变候选")),
        };
        let step = flow.exchange.resolve_divergence(
            direction,
            flow.target.password(),
            cloud::journal::now_millis()?,
        )?;
        flow.step = Some(step);
        // The answer outlives this exchange: a failed publication or apply
        // must not ask the same question again for the same local source.
        crate::api::with_vault(|v| {
            Ok(cloud::journal::remember_direction(
                v,
                &flow.target.target().collection,
                direction,
                flow.proposal.source_revision(),
            )?)
        })?;
        flow.remembered = Some(direction);
        ensure_source(&r, &o, &flow)?;
        Ok(flow)
    })
    .await;
    abort.completed = true;
    match result {
        Ok(flow) => publish_review(&root, &op, flow)?,
        Err(error) => {
            fail(&root, &op, &error);
        }
    }
    status(&id)
}
pub(crate) async fn cancel(id: String, operation: String) -> Result<()> {
    let root = match owner(&id) {
        Ok(root) => root,
        Err(_) => return Ok(()),
    };
    let op = {
        let _state = root.status.lock();
        let op = root.operation(&operation).ok();
        if let Some(op) = &op {
            op.cancel.cancel();
        }
        op
    };
    let Some(op) = op else {
        return Ok(());
    };
    let _lease = op.gate.clone().acquire_owned().await?;
    op.pending.lock().take();
    finish(&root, &op, "cancelled");
    Ok(())
}
pub(crate) async fn close(id: String) -> Result<()> {
    let root = match owner(&id) {
        Ok(root) => root,
        Err(_) => return Ok(()),
    };
    let operation = {
        let _state = root.status.lock();
        root.stop.cancel();
        root.operation.lock().clone()
    };
    if let Some(op) = operation {
        op.cancel.cancel();
        let _lease = op.gate.clone().acquire_owned().await?;
        op.pending.lock().take();
        finish(&root, &op, "cancelled");
    }
    let mut global = registry().lock();
    if global.as_ref().is_some_and(|o| Arc::ptr_eq(o, &root)) {
        global.take();
    }
    drop(global);
    retiring().lock().remove(&id);
    Ok(())
}
