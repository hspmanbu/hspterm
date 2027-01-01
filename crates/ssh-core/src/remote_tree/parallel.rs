//! Cooperative relay concurrency. One authoritative manifest and synchronous
//! persistence barriers, with one small owned node per admitted file. No spawned
//! file worker, detached checkpoint, or full plan copy for each file. With a
//! direct route, consecutive untouched files share one streamed exec.
use super::*;
use crate::direct_transfer::DIRECT_BATCH_MAX;
use file::FileWork;
use futures_util::{StreamExt, stream::FuturesUnordered};
use parking_lot::Mutex;
use std::sync::Arc;

/// Share of the fixed sender's argv payload left for entry metadata after the
/// pinned receiver code; keeps one batch well inside the single-argument limit.
const BATCH_PAYLOAD_BUDGET: usize = 48 * 1024;

struct Shared<'a, F> {
    plan: &'a mut RemoteTree,
    stats: Accumulator,
    changed: F,
    active: Vec<usize>,
    checkpoint_failed: bool,
    admission_error: Option<RemoteTreeError>,
}
impl<F: FnMut(&RemoteTree, TreeProgress, &[usize]) -> Result<()>> Shared<'_, F> {
    fn notify(&mut self, index: usize) -> Result<()> {
        if self.checkpoint_failed {
            return Err(RemoteTreeError::Checkpoint);
        }
        let result = (self.changed)(
            self.plan,
            TreeProgress {
                index,
                current: self.active.first().copied(),
                stats: self.stats.snapshot(),
            },
            &self.active,
        );
        if result.is_err() {
            self.checkpoint_failed = true;
            return Err(RemoteTreeError::Checkpoint);
        }
        Ok(())
    }
    fn apply(&mut self, index: usize, work: &FileWork) -> Result<()> {
        let before = Contribution::from(&self.plan.nodes[index]);
        work.apply(self.plan, index);
        self.stats
            .replace(before, Contribution::from(&self.plan.nodes[index]));
        self.notify(index)
    }
}
#[allow(clippy::too_many_arguments)]
async fn worker<F: FnMut(&RemoteTree, TreeProgress, &[usize]) -> Result<()>>(
    index: usize,
    mut work: FileWork,
    source: &SftpSession,
    target: &SftpSession,
    stop: &CancellationToken,
    upload: &BandwidthLimiter,
    download: &BandwidthLimiter,
    direct: Option<&crate::direct_transfer::DirectRoute>,
    shared: Arc<Mutex<Shared<'_, F>>>,
) -> (usize, FileWork, Result<()>) {
    let result = work
        .run_with_direct(
            source,
            target,
            stop,
            upload,
            download,
            direct,
            &mut |work| {
                // This lock never crosses await. The barrier is ACKed synchronously by
                // the owner before this worker can issue its next destructive request.
                let result = shared.lock().apply(index, work);
                if result.is_err() {
                    stop.cancel();
                }
                result
            },
        )
        .await;
    (index, work, result)
}
/// How the admitted cursor continues: one per-file worker, one batch worker
/// owning several files, or nothing left to run for that node.
enum Admission {
    Single((usize, FileWork)),
    Batch(Vec<usize>),
    Settled,
}
type Settled = Vec<(usize, FileWork, Result<()>)>;

/// The consecutive untouched files from `first` that share one batch exec.
/// The first must qualify for the route right now; the run stops at the first
/// ineligible node, the receiver's member cap or the argv payload budget, and
/// leaves the rest for a later admission.
fn batch_indices<F: FnMut(&RemoteTree, TreeProgress, &[usize]) -> Result<()>>(
    state: &mut Shared<'_, F>,
    cursor: &mut usize,
    first: usize,
    blocked: &HashSet<String>,
    route: &crate::direct_transfer::DirectRoute,
) -> Option<Vec<usize>> {
    let plan = &*state.plan;
    let cost = |index: usize| -> Option<usize> {
        Some(
            join(&plan.source, &plan.nodes.get(index)?.relative).len()
                + plan.staging_path(index).ok()?.len()
                + 96,
        )
    };
    if plan.stages[first] != StagingPhase::Absent
        || !route.can_stage(
            &join(&plan.source, &plan.nodes[first].relative),
            &plan.staging_path(first).ok()?,
        )
    {
        return None;
    }
    let mut indices = vec![first];
    let mut payload = cost(first)?;
    let mut look = first + 1;
    while look < plan.nodes.len() && indices.len() < DIRECT_BATCH_MAX {
        let node = &plan.nodes[look];
        if node.kind != NodeKind::File
            || node.state != NodeState::Pending
            || plan.stages[look] != StagingPhase::Absent
            || blocked_parent(&node.relative, blocked)
        {
            break;
        }
        let next = cost(look)?;
        if payload + next > BATCH_PAYLOAD_BUDGET {
            break;
        }
        payload += next;
        indices.push(look);
        look += 1;
    }
    *cursor = look;
    for &index in &indices[1..] {
        state.active.push(index);
        if state.notify(index).is_err() {
            return Some(indices);
        }
    }
    Some(indices)
}

/// One batch exec for several owned works: the shared Intent barrier and the
/// private marker per entry, one streamed transfer, then the per-entry
/// confirmation and publish exactly like the per-file path. Entries the route
/// cannot stream stay at Intent for the per-file fallback inside this worker.
#[allow(clippy::too_many_arguments)]
async fn batch_worker<F: FnMut(&RemoteTree, TreeProgress, &[usize]) -> Result<()>>(
    indices: Vec<usize>,
    source: &SftpSession,
    target: &SftpSession,
    stop: &CancellationToken,
    upload: &BandwidthLimiter,
    download: &BandwidthLimiter,
    route: &crate::direct_transfer::DirectRoute,
    shared: Arc<Mutex<Shared<'_, F>>>,
) -> Settled {
    use crate::direct_transfer::{BatchFileStatus, BatchProgress, BatchStatus, DirectBatchEntry};
    let count = indices.len();
    let mut works = Vec::with_capacity(count);
    for (built, &index) in indices.iter().enumerate() {
        match FileWork::new(shared.lock().plan, index) {
            Ok(work) => works.push(work),
            Err(error) => {
                // Untouched works stay Pending/Absent; the admission error ends
                // this run exactly like the single-worker path.
                shared
                    .lock()
                    .active
                    .retain(|i| !indices[built..].contains(i));
                shared.lock().admission_error = Some(error);
                stop.cancel();
                return works
                    .into_iter()
                    .zip(&indices)
                    .map(|(work, index)| (*index, work, Err(RemoteTreeError::Cancelled)))
                    .collect();
            }
        }
    }
    let mut results: Vec<Option<Result<()>>> = (0..count).map(|_| None).collect();
    let mut nonces: Vec<Option<[u8; 32]>> = vec![None; count];
    let mut relay = vec![false; count];
    for (ordinal, work) in works.iter_mut().enumerate() {
        if stop.is_cancelled() {
            results[ordinal] = Some(Err(RemoteTreeError::Cancelled));
            continue;
        }
        let index = indices[ordinal];
        let mut notify = |work: &FileWork| {
            let result = shared.lock().apply(index, work);
            if result.is_err() {
                stop.cancel();
            }
            result
        };
        match work
            .admit_batch(source, target, route, stop, &mut notify)
            .await
        {
            Ok(file::BatchAdmission::Marked { nonce }) => nonces[ordinal] = Some(nonce),
            Ok(file::BatchAdmission::Settled) => results[ordinal] = Some(Ok(())),
            Ok(file::BatchAdmission::Relay) => relay[ordinal] = true,
            Err(error) => results[ordinal] = Some(Err(error)),
        }
    }
    let ordinals: Vec<usize> = (0..count).filter(|o| nonces[*o].is_some()).collect();
    if !ordinals.is_empty() && !stop.is_cancelled() {
        let sources: Vec<String> = ordinals
            .iter()
            .map(|&o| works[o].source_path().to_owned())
            .collect();
        let staged: Vec<String> = ordinals
            .iter()
            .map(|&o| works[o].staged_path().to_owned())
            .collect();
        let entries: Vec<DirectBatchEntry<'_>> = ordinals
            .iter()
            .enumerate()
            .map(|(k, &o)| DirectBatchEntry {
                source: &sources[k],
                staged: &staged[k],
                bytes: works[o].node.size,
                nonce: nonces[o].as_ref().expect("marked"),
            })
            .collect();
        let mut failures: Vec<Option<RemoteTreeError>> = (0..count).map(|_| None).collect();
        let mut confirmed = vec![false; count];
        let outcome = {
            let progress = async |event: BatchProgress| {
                let BatchProgress::File { entry, .. } = event else {
                    return;
                };
                let Some(&o) = ordinals.get(entry) else {
                    return;
                };
                if results[o].is_some() || confirmed[o] {
                    return;
                }
                confirmed[o] = true;
                let index = indices[o];
                if let Err(error) = works[o].confirm_direct(target, stop).await {
                    failures[o] = Some(error);
                    return;
                }
                let notify = |work: &FileWork| {
                    let result = shared.lock().apply(index, work);
                    if result.is_err() {
                        stop.cancel();
                    }
                    result
                };
                if notify(&works[o]).is_err() {
                    stop.cancel();
                }
            };
            route.stage_batch(&entries, stop, progress).await
        };
        match outcome {
            Ok(reply) if reply.status == BatchStatus::Unsupported => {
                // Nothing left either server: every marker is released and the
                // entries take the unchanged per-file path below.
                for &o in &ordinals {
                    if confirmed[o] || failures[o].is_some() {
                        continue;
                    }
                    let index = indices[o];
                    let notify = |work: &FileWork| {
                        let result = shared.lock().apply(index, work);
                        if result.is_err() {
                            stop.cancel();
                        }
                        result
                    };
                    match works[o].release_marker(target, stop).await {
                        Ok(()) => {
                            relay[o] = true;
                            if notify(&works[o]).is_err() {
                                stop.cancel();
                            }
                        }
                        Err(error) => results[o] = Some(Err(error)),
                    }
                }
            }
            Ok(reply) => {
                for (k, &o) in ordinals.iter().enumerate() {
                    if results[o].is_some() || failures[o].is_some() || confirmed[o] {
                        continue;
                    }
                    let index = indices[o];
                    let mut notify = |work: &FileWork| {
                        let result = shared.lock().apply(index, work);
                        if result.is_err() {
                            stop.cancel();
                        }
                        result
                    };
                    results[o] = Some(
                        works[o]
                            .settle_batch(reply.files[k].status, target, stop, &mut notify)
                            .await,
                    );
                }
            }
            Err(_) => {
                // No final line: the entries without an acknowledgement keep
                // their Direct claim for the explicit inspect path.
                for &o in &ordinals {
                    if results[o].is_some() || failures[o].is_some() || confirmed[o] {
                        continue;
                    }
                    let index = indices[o];
                    let mut notify = |work: &FileWork| {
                        let result = shared.lock().apply(index, work);
                        if result.is_err() {
                            stop.cancel();
                        }
                        result
                    };
                    results[o] = Some(if stop.is_cancelled() {
                        Err(RemoteTreeError::Cancelled)
                    } else {
                        works[o]
                            .settle_batch(BatchFileStatus::Unconfirmed, target, stop, &mut notify)
                            .await
                    });
                }
            }
        }
        for (o, failure) in failures.into_iter().enumerate() {
            if let Some(error) = failure {
                results[o] = Some(Err(error));
            }
        }
    }
    // Everything that reached Ready publishes here; entries left at Intent by
    // the route take the per-file path (rsync or relay) unchanged.
    for (ordinal, work) in works.iter_mut().enumerate() {
        if results[ordinal].is_some() || (!relay[ordinal] && work.phase != StagingPhase::Ready) {
            continue;
        }
        let index = indices[ordinal];
        let mut notify = |work: &FileWork| {
            // This lock never crosses await. The barrier is ACKed synchronously by
            // the owner before this worker can issue its next destructive request.
            let result = shared.lock().apply(index, work);
            if result.is_err() {
                stop.cancel();
            }
            result
        };
        results[ordinal] = Some(
            work.run_with_direct(
                source,
                target,
                stop,
                upload,
                download,
                Some(route),
                &mut notify,
            )
            .await,
        );
    }
    works
        .into_iter()
        .zip(indices)
        .zip(results)
        .map(|((work, index), result)| {
            (
                index,
                work,
                result.unwrap_or(Err(RemoteTreeError::Cancelled)),
            )
        })
        .collect()
}

/// Apply one finished worker (single or batch entry) to the manifest with the
/// same classification as before batching. No file Future is dropped on a
/// sibling failure. Draining keeps CLOSE/last ACKs and the worker's exact
/// staging boundary intact.
fn settle<F: FnMut(&RemoteTree, TreeProgress, &[usize]) -> Result<()>>(
    index: usize,
    work: &mut FileWork,
    result: Result<()>,
    shared: &Arc<Mutex<Shared<'_, F>>>,
    run_stop: &CancellationToken,
    stop: &CancellationToken,
    channel_errors: &mut Vec<usize>,
) {
    match result {
        Ok(()) if work.node.state != NodeState::Skipped => {
            work.node.state = NodeState::Complete;
            work.node.error = None;
        }
        Ok(()) => {}
        Err(RemoteTreeError::Checkpoint) => {
            shared.lock().checkpoint_failed = true;
            run_stop.cancel();
        }
        Err(ref error)
            if matches!(error, RemoteTreeError::Cancelled)
                || (run_stop.is_cancelled()
                    && !stop.is_cancelled()
                    && recovery::cancelled_channel_cleanup(error)) =>
        {
            if !stop.is_cancelled()
                && matches!(
                    work.phase,
                    StagingPhase::Intent
                        | StagingPhase::Direct { .. }
                        | StagingPhase::Publishing
                        | StagingPhase::Published
                )
            {
                // Sibling channel/checkpoint failure may interrupt an
                // unacknowledged mutation. Do not auto-run it again.
                work.node.state = NodeState::Failed;
                work.node.error = Some("暂存创建或发布被中断，结果未确认；需明确检查后继续".into());
            }
        }
        Err(RemoteTreeError::Copy(RemoteCopyError::Transfer(TransferError::Conflict))) => {
            work.node.state = NodeState::Conflict;
            work.node.error = Some("目标已存在，等待覆盖、跳过或更名".into());
        }
        Err(error) => {
            if recovery::channel_fault(&error) {
                run_stop.cancel();
                if recovery::retryable(&error, NodeKind::File, work.phase) {
                    channel_errors.push(index);
                }
            }
            work.node.state = NodeState::Failed;
            work.node.error = Some(error.to_string());
        }
    }
    let mut state = shared.lock();
    state.active.retain(|i| *i != index);
    if state.apply(index, work).is_err() {
        run_stop.cancel();
    }
}
impl RemoteTree {
    #[allow(clippy::too_many_arguments)]
    pub async fn run_parallel_observed(
        &mut self,
        source: &SftpSession,
        target: &SftpSession,
        stop: &CancellationToken,
        upload: &BandwidthLimiter,
        download: &BandwidthLimiter,
        files: usize,
        changed: impl FnMut(&Self, TreeProgress, &[usize]) -> Result<()>,
    ) -> Result<TreeOutcome> {
        self.run_parallel_with_direct(source, target, stop, upload, download, files, None, changed)
            .await
    }
    #[allow(clippy::too_many_arguments)]
    pub async fn run_parallel_with_direct(
        &mut self,
        source: &SftpSession,
        target: &SftpSession,
        stop: &CancellationToken,
        upload: &BandwidthLimiter,
        download: &BandwidthLimiter,
        files: usize,
        direct: Option<&crate::direct_transfer::DirectRoute>,
        mut changed: impl FnMut(&Self, TreeProgress, &[usize]) -> Result<()>,
    ) -> Result<TreeOutcome> {
        self.validate()?;
        if !(1..=8).contains(&files) {
            return Err(RemoteTreeError::InvalidPlan);
        }
        changed(
            self,
            TreeProgress {
                index: 0,
                current: None,
                stats: self.stats(),
            },
            &[],
        )
        .map_err(|_| RemoteTreeError::Checkpoint)?;
        let mut stats = Accumulator::new(&self.nodes);
        let mut blocked: HashSet<String> = self
            .nodes
            .iter()
            .filter(|n| n.kind == NodeKind::Directory && n.state == NodeState::Failed)
            .map(|n| n.relative.clone())
            .collect();
        // All directory dependencies are checked before file admission. Keep
        // the sequential runner's revalidation of already-created directories.
        for index in 0..self.nodes.len() {
            if index.is_multiple_of(128) {
                tokio::task::yield_now().await;
            }
            if stop.is_cancelled() {
                return Ok(TreeOutcome::Paused);
            }
            let node = &self.nodes[index];
            if node.kind != NodeKind::Directory
                || !matches!(node.state, NodeState::Pending | NodeState::Complete)
            {
                continue;
            }
            let before = Contribution::from(node);
            let relative = node.relative.clone();
            let result = if blocked_parent(&relative, &blocked) {
                Err(RemoteTreeError::UnsafeParent)
            } else {
                let path = self.destination_path(index)?;
                cancellable(stop, async {
                    guard_parent(target, &path).await?;
                    ensure_directory(target, &path).await
                })
                .await
            };
            if matches!(&result, Err(RemoteTreeError::Cancelled)) {
                return Ok(TreeOutcome::Paused);
            }
            let transient = result
                .as_ref()
                .err()
                .is_some_and(|e| recovery::retryable(e, NodeKind::Directory, StagingPhase::Absent));
            let node = &mut self.nodes[index];
            match result {
                Ok(()) => {
                    node.state = NodeState::Complete;
                    node.error = None;
                }
                Err(error) => {
                    node.state = NodeState::Failed;
                    node.error = Some(error.to_string());
                    blocked.insert(relative);
                }
            }
            stats.replace(before, Contribution::from(&self.nodes[index]));
            changed(
                self,
                TreeProgress {
                    index,
                    current: None,
                    stats: stats.snapshot(),
                },
                &[],
            )
            .map_err(|_| RemoteTreeError::Checkpoint)?;
            if transient {
                return Err(RemoteTreeError::TransientChannel {
                    indices: vec![index],
                });
            }
        }
        let shared = Arc::new(Mutex::new(Shared {
            plan: self,
            stats,
            changed,
            active: Vec::with_capacity(files),
            checkpoint_failed: false,
            admission_error: None,
        }));
        let run_stop = stop.child_token();
        let mut running: FuturesUnordered<futures_util::future::LocalBoxFuture<'_, Settled>> =
            FuturesUnordered::new();
        let mut cursor: usize = 0;
        let mut channel_errors = Vec::new();
        loop {
            while !run_stop.is_cancelled() && running.len() < files {
                if cursor.is_multiple_of(128) {
                    tokio::task::yield_now().await;
                }
                if run_stop.is_cancelled() {
                    break;
                }
                let next = {
                    let mut state = shared.lock();
                    if cursor >= state.plan.nodes.len() {
                        None
                    } else {
                        let index = cursor;
                        cursor += 1;
                        let node = &state.plan.nodes[index];
                        if node.kind != NodeKind::File || node.state != NodeState::Pending {
                            Some(Admission::Settled)
                        } else {
                            let is_blocked = blocked_parent(&node.relative, &blocked);
                            match FileWork::new(state.plan, index) {
                                Err(error) => {
                                    state.admission_error = Some(error);
                                    run_stop.cancel();
                                    Some(Admission::Settled)
                                }
                                Ok(mut work) if is_blocked => {
                                    work.node.state = NodeState::Failed;
                                    work.node.error =
                                        Some("父目录未成功读取或创建，未跟随链接".into());
                                    if state.apply(index, &work).is_err() {
                                        run_stop.cancel();
                                    }
                                    Some(Admission::Settled)
                                }
                                Ok(work) => {
                                    state.active.push(index);
                                    if state.notify(index).is_err() {
                                        run_stop.cancel();
                                    }
                                    // Direct route: this untouched file and the
                                    // consecutive untouched files after it share
                                    // one exec (markers first, one stream).
                                    let batch = direct.and_then(|route| {
                                        batch_indices(
                                            &mut state,
                                            &mut cursor,
                                            index,
                                            &blocked,
                                            route,
                                        )
                                    });
                                    match batch {
                                        Some(indices) => Some(Admission::Batch(indices)),
                                        None => Some(Admission::Single((index, work))),
                                    }
                                }
                            }
                        }
                    }
                };
                match next {
                    None => break,
                    Some(Admission::Single((index, work))) => {
                        let single = worker(
                            index,
                            work,
                            source,
                            target,
                            &run_stop,
                            upload,
                            download,
                            direct,
                            shared.clone(),
                        );
                        running.push(Box::pin(async move { vec![single.await] }));
                    }
                    Some(Admission::Batch(indices)) => {
                        running.push(Box::pin(batch_worker(
                            indices,
                            source,
                            target,
                            &run_stop,
                            upload,
                            download,
                            direct.expect("batch requires a direct route"),
                            shared.clone(),
                        )));
                    }
                    Some(Admission::Settled) => {}
                }
            }
            let Some(list) = running.next().await else {
                break;
            };
            for (index, mut work, result) in list {
                settle(
                    index,
                    &mut work,
                    result,
                    &shared,
                    &run_stop,
                    stop,
                    &mut channel_errors,
                );
            }
        }
        let mut state = shared.lock();
        if state.checkpoint_failed {
            return Err(RemoteTreeError::Checkpoint);
        }
        if let Some(error) = state.admission_error.take() {
            return Err(error);
        }
        if stop.is_cancelled() {
            return Ok(TreeOutcome::Paused);
        }
        if !channel_errors.is_empty() {
            return Err(RemoteTreeError::TransientChannel {
                indices: channel_errors,
            });
        }
        let stats = state.stats.snapshot();
        Ok(if stats.failed != 0 || stats.conflicts != 0 {
            TreeOutcome::Partial
        } else if stats.skipped != 0 {
            TreeOutcome::CompleteWithSkips
        } else {
            TreeOutcome::Complete
        })
    }
}
