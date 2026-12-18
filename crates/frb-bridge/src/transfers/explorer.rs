//! Windows virtual-file drag-out. Each selected root is one task that offers
//! only a FILEDESCRIPTORW inventory to Explorer; after the drop the shell pulls
//! file contents on demand through bounded positional SFTP reads. No local
//! export copy exists, so nothing of the payload survives the delivery.
use super::*;
use crate::transfer_channels::Channels;
use hspterm_ssh_core::{
    SftpSession, explorer_manifest, task_scheduler::TaskPermit, tree_transfer::NodeKind,
};
use russh_sftp::client::fs::File;
use std::collections::HashMap;
use tokio::io::AsyncWriteExt;

/// Largest single native read. Every chunk crosses FRB and the platform
/// channel exactly once; a whole file is never held in memory.
pub(crate) const CHUNK: u32 = 64 * 1024;
const ACTIVE_LIMIT: usize = 128;

#[derive(Clone)]
pub struct ExportDescriptor {
    pub node: u32,
    pub name: String,
    pub directory: bool,
    pub bytes: u64,
}

pub(super) fn validate_inventory(name: &str, plan: &TreeTransfer) -> Result<()> {
    // Only relevant to checkpoints written by older builds; kept so those
    // journals still decode before their cached copies are retired.
    let mut projected = plan.clone();
    for node in &mut projected.nodes {
        if node.kind == NodeKind::File && node.state == NodeState::Failed {
            node.state = NodeState::Pending;
        }
    }
    explorer_manifest::descriptors(name, &projected)?;
    Ok(())
}

/// Older builds downloaded whole trees into a private cache before offering
/// them to Explorer. Such a task cannot continue here: its copy is retired
/// together with the journal entry that referenced it.
pub(super) fn retire_legacy_cache(path: &std::path::Path) -> Result<()> {
    match hspterm_storage_sync::export_cache::ExportSlot::lease(path) {
        Ok(mut slot) => slot.remove()?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error.into()),
    }
    Ok(())
}

/// Monotonic per-node byte accounting shared by every native stream of a drag.
#[derive(Default)]
pub(super) struct Delivered(Vec<u64>);
impl Delivered {
    fn new(nodes: usize) -> Self {
        Self(vec![0; nodes])
    }
    fn record(&mut self, node: usize, end: u64) {
        if let Some(current) = self.0.get_mut(node)
            && end > *current
        {
            *current = end;
        }
    }
    fn acknowledged(&self) -> u64 {
        self.0.iter().copied().fold(0u64, u64::saturating_add)
    }
    fn files_done(&self, plan: &TreeTransfer) -> (usize, bool) {
        let mut done = 0;
        let mut complete = self.0.len() == plan.nodes.len();
        for (index, node) in plan.nodes.iter().enumerate() {
            if node.kind != NodeKind::File {
                continue;
            }
            if self
                .0
                .get(index)
                .is_some_and(|delivered| *delivered >= node.size)
            {
                done += 1;
            } else {
                complete = false;
            }
        }
        (done, complete)
    }
}

/// The final state is derived from every observed fact, never from the shell's
/// drop effect alone: Explorer may stop reading at any time without an error.
#[derive(Clone, PartialEq, Eq, Debug)]
pub(super) struct Ending {
    pub outcome: &'static str,
    pub error: Option<String>,
    pub retirement_failure: Option<String>,
    pub cancel_requested: bool,
    pub interrupted: Option<String>,
    pub complete: bool,
    /// Streams the shell ever asked for (`open_stream` successes). Zero means
    /// it accepted the drop (or not) but never pulled a single byte.
    pub opened_streams: u32,
    /// Bytes the engine itself acknowledged (every node's highest offset).
    pub acknowledged: u64,
}
const OUTCOMES: [&str; 3] = ["complete", "cancelled", "failed"];
/// Why a not-fully-read delivery stopped, from the engine's own observations:
/// no stream request at all, streams but no bytes, or bytes then a stop.
pub(super) fn unread_reason(opened_streams: u32, acknowledged: u64) -> &'static str {
    if opened_streams == 0 {
        "资源管理器未请求数据流；目标文件由资源管理器管理"
    } else if acknowledged == 0 {
        "资源管理器打开数据流后未读取；目标文件由资源管理器管理"
    } else {
        "资源管理器未取完全部数据；目标文件由资源管理器管理"
    }
}
pub(super) fn finalize(ending: &Ending) -> Result<(State, Option<String>)> {
    if !OUTCOMES.contains(&ending.outcome) {
        bail!("未知的Explorer交付结果");
    }
    // The most specific cause wins: a dead session explains the shell's error.
    let failure = ending
        .interrupted
        .clone()
        .or(ending.error.clone())
        .or(ending.retirement_failure.clone());
    if let Some(message) = failure {
        return Ok((State::Failed, Some(message)));
    }
    if ending.cancel_requested {
        return Ok((
            State::Cancelled,
            Some("已在队列结束交付；目标文件由资源管理器管理".into()),
        ));
    }
    Ok(match (ending.outcome, ending.complete) {
        ("complete", true) => (State::Complete, None),
        ("complete", false) => (
            State::Cancelled,
            Some(unread_reason(ending.opened_streams, ending.acknowledged).into()),
        ),
        ("failed", _) => (
            State::Failed,
            Some("资源管理器未能读取全部数据；请在资源管理器窗口查看错误".into()),
        ),
        // Not dropped at all and nothing pulled: nothing was ever offered.
        ("cancelled", false) if ending.opened_streams == 0 => (
            State::Cancelled,
            Some("未放置到资源管理器或拖动已取消；未交付内容".into()),
        ),
        // Dropped-then-cancelled or aborted mid-way: name what was read.
        ("cancelled", false) => (
            State::Cancelled,
            Some(unread_reason(ending.opened_streams, ending.acknowledged).into()),
        ),
        // Every byte read although the shell's report said cancelled: the
        // state follows the report, the message says the data did arrive.
        ("cancelled", true) => (
            State::Cancelled,
            Some("拖动未放置或已取消；已读取数据的目标文件由资源管理器管理".into()),
        ),
        _ => bail!("未知的Explorer交付结果"),
    })
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Phase {
    Scanning,
    Waiting,
    Delivering,
    Ended(State),
}
impl Phase {
    fn ended(self) -> bool {
        matches!(self, Phase::Ended(_))
    }
}
struct DragData {
    phase: Phase,
    error: Option<String>,
    cancel_requested: bool,
    interrupted: Option<String>,
    discovered: u32,
    version: u64,
    started_delivery: bool,
    /// Streams the shell asked for so far; the end message distinguishes
    /// "never pulled" from "pulled but stopped".
    streams_opened: u32,
}
struct Stream {
    node: usize,
    file: Arc<tokio::sync::Mutex<File>>,
}

pub(super) struct Drag {
    id: String,
    connection: Connection,
    name: String,
    remote: String,
    folder: bool,
    stop: CancellationToken,
    data: Mutex<DragData>,
    inventory: Mutex<Option<Arc<TreeTransfer>>>,
    descriptors: Mutex<Option<Arc<Vec<ExportDescriptor>>>>,
    delivered: Mutex<Delivered>,
    streams: Mutex<HashMap<String, Stream>>,
    sftp: tokio::sync::Mutex<Option<Arc<SftpSession>>>,
    permit: Mutex<Option<TaskPermit>>,
    /// Serializes stream opens so one delivery holds at most one FIFO permit
    /// and one SFTP channel.
    opening: tokio::sync::Mutex<()>,
    channels: Channels,
    finished: watch::Sender<u64>,
}

/// The scan only reads metadata. This nominal root satisfies the tree plan's
/// absolute-root requirement; no path under it is ever created or written.
fn nominal_local_root() -> PathBuf {
    std::env::temp_dir().join("hspterm-explorer-virtual")
}
fn remote_path(root: &str, relative: &str) -> String {
    if relative.is_empty() {
        root.to_owned()
    } else {
        format!("{}/{}", root.trim_end_matches('/'), relative)
    }
}

fn view(job: &Drag) -> TransferTaskView {
    let data = job.data.lock();
    let plan = job.inventory.lock().clone();
    let (state, busy) = match data.phase {
        Phase::Scanning => ("Scanning".to_owned(), true),
        Phase::Waiting => ("Waiting".to_owned(), false),
        Phase::Delivering => ("Running".to_owned(), true),
        Phase::Ended(state) => (format!("{state:?}"), false),
    };
    let delivered = job.delivered.lock();
    let (files_done, _) = plan
        .as_ref()
        .map(|p| delivered.files_done(p))
        .unwrap_or_default();
    let stats = plan.as_ref().map(|p| p.stats()).unwrap_or_default();
    TransferTaskView {
        id: job.id.clone(),
        terminal_id: Some(job.connection.terminal_id),
        terminal_generation: Some(job.connection.generation),
        source_terminal_id: None,
        source_terminal_generation: None,
        source_deletions_confirmed: None,
        source_deletions_total: None,
        source_host_id: None,
        source_remote: None,
        remote_operation: None,
        remote_transport: Some("explorer_drag".into()),
        remote_move_phase: None,
        host_id: job.connection.target.host_id.clone(),
        name: job.name.clone(),
        // Virtual delivery has no local path; Explorer owns its destination.
        local: String::new(),
        remote: job.remote.clone(),
        upload: false,
        folder: plan
            .as_ref()
            .map_or(job.folder, |p| p.nodes[0].kind == NodeKind::Directory),
        state,
        busy,
        discovered: data.discovered,
        files: stats.files as u32,
        directories: stats.directories as u32,
        completed: files_done as u32,
        failed: 0,
        conflicts: 0,
        skipped: 0,
        acknowledged: delivered.acknowledged(),
        total: plan.as_ref().map(|p| p.stats().total),
        current: None,
        active_files: None,
        error: data.error.clone(),
        created_files: 0,
        discarded: 0,
        origin: None,
    }
}

fn active(job: &Drag) -> bool {
    !job.data.lock().phase.ended()
}
fn find(state: &Registry, id: &str) -> Result<Arc<Drag>> {
    state
        .drags
        .iter()
        .find(|j| j.id == id)
        .cloned()
        .context("Explorer拖出任务已不存在")
}

pub(crate) fn enqueue(
    connection: Connection,
    remote: String,
    name: String,
    folder: bool,
) -> Result<String> {
    explorer_manifest::validate_root_name(&name)?;
    check_connection(&connection)?;
    let mut state = registry().lock();
    restore(&mut state)?;
    check_connection(&connection)?;
    if state.drags.iter().filter(|j| active(j)).count() >= ACTIVE_LIMIT {
        bail!("活动Explorer拖出过多，请先结束现有拖出");
    }
    let (finished, _) = watch::channel(0u64);
    let job = Arc::new(Drag {
        id: format!("drag-{:032x}", rand::random::<u128>()),
        connection: connection.clone(),
        name,
        remote,
        folder,
        stop: CancellationToken::new(),
        data: Mutex::new(DragData {
            phase: Phase::Scanning,
            error: None,
            cancel_requested: false,
            interrupted: None,
            discovered: 0,
            version: 1,
            started_delivery: false,
            streams_opened: 0,
        }),
        inventory: Mutex::new(None),
        descriptors: Mutex::new(None),
        delivered: Mutex::new(Delivered::default()),
        streams: Mutex::new(HashMap::new()),
        sftp: tokio::sync::Mutex::new(None),
        permit: Mutex::new(None),
        opening: tokio::sync::Mutex::new(()),
        channels: Channels::default(),
        finished,
    });
    let id = job.id.clone();
    state.drags.push(job.clone());
    launch_scan(&state, job);
    Ok(id)
}

/// Enumerates descriptors under one FIFO permit; the permit is released as
/// soon as the metadata scan ends, long before the user releases the mouse.
fn launch_scan(state: &Registry, job: Arc<Drag>) {
    let admission = state.scheduler.enqueue();
    tokio::spawn(async move {
        let result: Result<()> = async {
            let _permit = admission
                .enter(&job.stop)
                .await
                .map_err(|_| anyhow::anyhow!("Explorer目录枚举已取消"))?;
            job.channels
                .supervise(async {
                    check_connection(&job.connection)?;
                    let sftp = job
                        .channels
                        .open(
                            &job.connection.session,
                            job.connection.generation,
                            &job.stop,
                        )
                        .await?;
                    let mut last = Instant::now();
                    let plan = TreeTransfer::scan_with_entry_limit(
                        Direction::Download,
                        nominal_local_root(),
                        job.remote.clone(),
                        &sftp,
                        &job.stop,
                        explorer_manifest::MAX_ENTRIES,
                        |count| {
                            if last.elapsed() >= Duration::from_millis(100) {
                                job.data.lock().discovered = count as u32;
                                last = Instant::now();
                            }
                        },
                    )
                    .await
                    .map_err(|error| match error {
                        hspterm_ssh_core::tree_transfer::TreeError::Cancelled => {
                            anyhow::anyhow!("Explorer目录枚举已取消")
                        }
                        other => other.into(),
                    })?;
                    explorer_manifest::descriptors(&job.name, &plan)?;
                    *job.delivered.lock() = Delivered::new(plan.nodes.len());
                    *job.inventory.lock() = Some(Arc::new(plan));
                    Ok(())
                })
                .await
        }
        .await;
        let discard = {
            let mut data = job.data.lock();
            data.version += 1;
            if let Err(error) = &result {
                data.error = Some(crate::public_errors::summary(error));
                data.phase = Phase::Ended(State::Failed);
            } else if job.stop.is_cancelled() {
                data.phase = Phase::Ended(State::Cancelled);
            } else if data.phase == Phase::Scanning {
                data.phase = Phase::Waiting;
            }
            data.phase.ended() && !data.started_delivery
        };
        job.finished.send_replace(job.data.lock().version);
        if discard {
            // A task that never reached the shell is not history.
            registry()
                .lock()
                .drags
                .retain(|other| !Arc::ptr_eq(other, &job));
        }
    });
}

async fn wait_scan(job: &Arc<Drag>) -> Result<Arc<TreeTransfer>> {
    let mut finished = job.finished.subscribe();
    loop {
        let version = job.data.lock().version;
        if *finished.borrow_and_update() >= version {
            break;
        }
        tokio::select! { biased;
            _ = job.stop.cancelled() => bail!("Explorer接收已取消"),
            changed = finished.changed() => { changed.context("目录枚举状态不可用")?; }
        }
    }
    let data = job.data.lock();
    match data.phase {
        Phase::Scanning => bail!("目录尚未枚举完成"),
        Phase::Ended(State::Failed) | Phase::Ended(State::Cancelled) => {
            bail!(
                data.error
                    .clone()
                    .unwrap_or_else(|| "目录枚举未完成，请检查源任务".into())
            )
        }
        _ => {}
    }
    drop(data);
    job.inventory
        .lock()
        .clone()
        .context("目录枚举未完成，请检查源任务")
}

pub(crate) async fn inventory(task: String) -> Result<Vec<ExportDescriptor>> {
    let job = find(&registry().lock(), &task)?;
    let plan = wait_scan(&job).await?;
    let mut cached = job.descriptors.lock();
    if cached.is_none() {
        *cached = Some(Arc::new(
            explorer_manifest::descriptors(&job.name, &plan)?
                .into_iter()
                .map(|d| ExportDescriptor {
                    node: d.node_index as u32,
                    name: d.name,
                    directory: d.directory,
                    bytes: d.bytes,
                })
                .collect(),
        ));
    }
    Ok(cached.as_ref().context("目录清单缺失")?.as_ref().clone())
}

/// The native drag is starting. From here Explorer controls pacing; the task
/// cannot be paused or resumed, only ended. Streams open lazily on the
/// shell's first Read, after the drop, so this only marks the phase.
pub(crate) fn begin_delivery(task: String) -> Result<()> {
    let state = registry().lock();
    let job = find(&state, &task)?;
    let mut data = job.data.lock();
    match data.phase {
        Phase::Waiting => {
            if job.inventory.lock().is_none() {
                bail!("目录尚未枚举完成，请稍后重新拖出");
            }
            data.phase = Phase::Delivering;
            data.started_delivery = true;
            drop(data);
            crate::run_log::decision(
                "explorer_export",
                "delivery_begun",
                job.connection.terminal_id,
                job.connection.generation,
            );
            Ok(())
        }
        Phase::Delivering => bail!("这次拖出已经在交付中"),
        Phase::Scanning => bail!("目录尚未枚举完成，请稍后重新拖出"),
        Phase::Ended(_) => bail!("这次拖出已结束，请重新拖出"),
    }
}

async fn open_sftp(job: &Arc<Drag>) -> Result<Arc<SftpSession>> {
    let mut slot = job.sftp.lock().await;
    if let Some(sftp) = slot.as_ref() {
        return Ok(sftp.clone());
    }
    check_connection(&job.connection)?;
    let sftp = job
        .channels
        .open(
            &job.connection.session,
            job.connection.generation,
            &job.stop,
        )
        .await?;
    *slot = Some(sftp.clone());
    Ok(sftp)
}

/// The shell asked for one file's contents. One drag consumes a single FIFO
/// slot and SFTP channel like any other task, but only while data is actually
/// being pulled; dragging around without dropping holds neither.
pub(crate) async fn open_stream(task: String, node: u32) -> Result<String> {
    let job = find(&registry().lock(), &task)?;
    {
        let data = job.data.lock();
        if data.phase != Phase::Delivering {
            bail!("这次拖出不在交付中；请重新拖出");
        }
        if data.cancel_requested {
            bail!("Explorer接收已结束");
        }
        if let Some(interrupted) = &data.interrupted {
            bail!(interrupted.clone());
        }
    }
    let _opening = job.opening.lock().await;
    if job.stop.is_cancelled() {
        bail!("Explorer接收已取消");
    }
    if job.permit.lock().is_none() {
        let admission = registry().lock().scheduler.enqueue();
        let permit = admission
            .enter(&job.stop)
            .await
            .map_err(|_| anyhow::anyhow!("Explorer接收已取消"))?;
        *job.permit.lock() = Some(permit);
    }
    let plan = job
        .inventory
        .lock()
        .clone()
        .context("目录尚未枚举完成，请检查源任务")?;
    let entry = plan
        .nodes
        .get(node as usize)
        .context("原导出节点已不存在")?;
    if entry.kind != NodeKind::File {
        bail!("只有普通文件提供数据流");
    }
    let sftp = open_sftp(&job).await?;
    let path = remote_path(&job.remote, &entry.relative);
    let mut file = sftp.open(&path).await?;
    let metadata = file.metadata().await?;
    if !metadata.file_type().is_file() || metadata.is_symlink() || metadata.size != Some(entry.size)
    {
        file.shutdown()
            .await
            .context("源文件已改变，且导出流关闭未确认")?;
        bail!("源文件在拖出后已改变，未交付内容");
    }
    let id = format!("stream-{:032x}", rand::random::<u128>());
    job.streams.lock().insert(
        id.clone(),
        Stream {
            node: node as usize,
            file: Arc::new(tokio::sync::Mutex::new(file)),
        },
    );
    {
        let mut data = job.data.lock();
        data.streams_opened = data.streams_opened.saturating_add(1);
    }
    Ok(id)
}

fn find_stream(stream: &str) -> Result<(Arc<Drag>, usize, Arc<tokio::sync::Mutex<File>>)> {
    let state = registry().lock();
    state
        .drags
        .iter()
        .find_map(|job| {
            job.streams
                .lock()
                .get(stream)
                .map(|entry| (job.clone(), entry.node, entry.file.clone()))
        })
        .context("导出流已结束")
}

pub(crate) async fn read_stream(stream: String, offset: u64, length: u32) -> Result<Vec<u8>> {
    if length == 0 || length > CHUNK {
        bail!("Explorer读取块大小无效");
    }
    let (job, node, file) = find_stream(&stream)?;
    {
        let data = job.data.lock();
        if data.phase != Phase::Delivering || data.cancel_requested || job.stop.is_cancelled() {
            bail!("Explorer接收已结束");
        }
        if let Some(interrupted) = &data.interrupted {
            bail!(interrupted.clone());
        }
    }
    check_connection(&job.connection)?;
    let plan = job
        .inventory
        .lock()
        .clone()
        .context("目录尚未枚举完成，请检查源任务")?;
    let size = plan
        .nodes
        .get(node)
        .filter(|entry| entry.kind == NodeKind::File)
        .map(|entry| entry.size)
        .context("原导出节点已不存在")?;
    if offset >= size {
        return Ok(Vec::new());
    }
    let length = (length as u64).min(size - offset) as usize;
    let limiter = registry().lock().download.clone();
    limiter
        .acquire(length, &job.stop)
        .await
        .ok_or_else(|| anyhow::anyhow!("Explorer接收已取消"))?;
    check_connection(&job.connection)?;
    let bytes = file.lock().await.read_exact_at(offset, length).await?;
    if bytes.len() != length {
        bail!("源文件读取长度不符，未交付不完整数据");
    }
    job.delivered.lock().record(node, offset + length as u64);
    Ok(bytes)
}

/// Closing is idempotent: the delivery end already retired every stream.
pub(crate) async fn close_stream(stream: String) -> Result<()> {
    let entry = {
        let state = registry().lock();
        state
            .drags
            .iter()
            .find_map(|job| job.streams.lock().remove(&stream))
    };
    match entry {
        Some(entry) => entry.file.lock().await.shutdown().await.map_err(Into::into),
        None => Ok(()),
    }
}

async fn retire(job: &Arc<Drag>) -> Result<()> {
    let streams: Vec<Stream> = job
        .streams
        .lock()
        .drain()
        .map(|(_, stream)| stream)
        .collect();
    let mut failure: Option<anyhow::Error> = None;
    for stream in streams {
        // An idle handle gets its CLOSE acknowledged. One owned by an in-flight
        // read cannot be acknowledged individually: the session close below is
        // what retires it, and that read then fails to the shell.
        if let Ok(mut file) = stream.file.try_lock()
            && let Err(error) = file.shutdown().await
        {
            failure.get_or_insert(error.into());
        }
    }
    if let Err(error) = job.channels.retire().await {
        failure.get_or_insert(error);
    }
    *job.sftp.lock().await = None;
    job.permit.lock().take();
    match failure {
        Some(_) => bail!("导出流或SFTP通道关闭未确认；请保留本次运行"),
        None => Ok(()),
    }
}

fn remove(job: &Arc<Drag>) {
    registry()
        .lock()
        .drags
        .retain(|other| !Arc::ptr_eq(other, job));
}

/// Explorer released the data object (or never took it). The task ends here
/// unless an explicit cancel already finalized it. `outcome` comes from the
/// shell's gesture/delivery report; the state still comes from the engine's
/// own byte accounting (every file read to EOF), never from the effect.
pub(crate) async fn finish(task: String, outcome: String, error: Option<String>) -> Result<()> {
    let job = find(&registry().lock(), &task)?;
    if job.data.lock().phase.ended() {
        return Ok(());
    }
    let retirement = retire(&job).await;
    let (state, message, terminal, generation) = {
        let data = job.data.lock();
        let acknowledged = job.delivered.lock().acknowledged();
        let complete = job
            .inventory
            .lock()
            .as_ref()
            .is_some_and(|plan| job.delivered.lock().files_done(plan).1);
        let ending = Ending {
            outcome: OUTCOMES
                .iter()
                .copied()
                .find(|allowed| *allowed == outcome)
                .context("未知的Explorer交付结果")?,
            error,
            retirement_failure: retirement.err().map(|e| crate::public_errors::summary(&e)),
            cancel_requested: data.cancel_requested,
            interrupted: data.interrupted.clone(),
            complete,
            opened_streams: data.streams_opened,
            acknowledged,
        };
        let (state, message) = finalize(&ending)?;
        (
            state,
            message,
            job.connection.terminal_id,
            job.connection.generation,
        )
    };
    // Fixed words only: outcome and resulting state, no paths or names.
    crate::run_log::decision(
        "explorer_export",
        match (outcome.as_str(), &state) {
            ("complete", State::Complete) => "finished_complete",
            ("complete", _) => "finished_unread",
            ("failed", _) => "finished_failed",
            _ => "finished_cancelled",
        },
        terminal,
        generation,
    );
    let discard = {
        let mut data = job.data.lock();
        data.phase = Phase::Ended(state);
        data.error = message;
        !data.started_delivery
    };
    if discard {
        remove(&job);
    }
    Ok(())
}

/// Explicit end from the queue or application exit. A delivery in progress is
/// finalized immediately; the shell's later reads fail and its own release
/// is ignored. A task that never reached the shell is discarded entirely.
pub(crate) async fn cancel(task: String) -> Result<()> {
    let job = find(&registry().lock(), &task)?;
    job.stop.cancel();
    let (phase, started) = {
        let mut data = job.data.lock();
        data.cancel_requested = true;
        (data.phase, data.started_delivery)
    };
    if phase.ended() {
        return Ok(());
    }
    if phase == Phase::Scanning {
        // The scan task observes the stop token and retires its channel.
        return Ok(());
    }
    let retirement = retire(&job).await;
    let (state, message) = match retirement {
        Ok(()) => (
            State::Cancelled,
            "已在队列结束交付；目标文件由资源管理器管理".to_owned(),
        ),
        Err(error) => (State::Failed, crate::public_errors::summary(&error)),
    };
    let mut data = job.data.lock();
    data.error = Some(message);
    data.phase = Phase::Ended(state);
    drop(data);
    if !started {
        remove(&job);
    }
    crate::run_log::decision(
        "explorer_export",
        "queue_cancelled",
        job.connection.terminal_id,
        job.connection.generation,
    );
    Ok(())
}

pub(super) fn is_drag(state: &Registry, id: &str) -> bool {
    state.drags.iter().any(|job| job.id == id)
}

/// Pause/resume have no meaning for a shell-paced delivery.
pub(super) async fn stop(id: &str, pause: bool) -> Result<()> {
    if pause {
        bail!(
            "Explorer拖出下载由资源管理器控制，不能在此暂停；要停止请取消任务，或在资源管理器窗口中取消"
        );
    }
    cancel(id.to_owned()).await
}

pub(super) async fn stop_terminal(terminal_id: u32) {
    let jobs: Vec<Arc<Drag>> = registry()
        .lock()
        .drags
        .iter()
        .filter(|job| job.connection.terminal_id == terminal_id && active(job))
        .cloned()
        .collect();
    for job in jobs {
        job.stop.cancel();
        // A scan observes the stop token and retires its own channel; every
        // other phase has nothing the shell can still use, so it ends here.
        // Later native reads fail and the shell's release becomes a no-op.
        let finalize = {
            let mut data = job.data.lock();
            data.interrupted = Some("关联SSH会话已断开，Explorer交付未完成".into());
            data.phase != Phase::Scanning
        };
        if !finalize {
            continue;
        }
        let _ = retire(&job).await;
        let mut data = job.data.lock();
        data.error = data.interrupted.clone();
        data.phase = Phase::Ended(State::Failed);
        let started = data.started_delivery;
        drop(data);
        if !started {
            remove(&job);
        }
        crate::run_log::decision(
            "explorer_export",
            "session_interrupted",
            job.connection.terminal_id,
            job.connection.generation,
        );
    }
}

pub(super) fn views(state: &Registry) -> impl Iterator<Item = TransferTaskView> + '_ {
    state.drags.iter().map(|job| view(job))
}
pub(super) fn has_active(state: &Registry) -> bool {
    state.drags.iter().any(|job| active(job))
}
pub(super) fn retain_active(state: &mut Registry) {
    state.drags.retain(|job| active(job))
}
/// Drops one ended drag record; a live delivery keeps its row.
pub(super) fn remove_ended(state: &mut Registry, id: &str) -> Result<()> {
    let job = find(state, id)?;
    if active(&job) {
        bail!("只能移除已结束的Explorer拖出记录");
    }
    state.drags.retain(|other| !Arc::ptr_eq(other, &job));
    Ok(())
}
pub(super) fn clear(state: &mut Registry) {
    state.drags.clear();
}

#[cfg(test)]
mod tests {
    use super::*;
    use hspterm_ssh_core::tree_transfer::TransferNode;

    #[test]
    fn delivery_accounting_is_monotonic_across_streams_and_nodes() {
        let mut nodes = Vec::new();
        for (relative, kind, size) in [
            ("", NodeKind::Directory, 0),
            ("a", NodeKind::File, 10),
            ("b", NodeKind::File, 0),
            ("c", NodeKind::File, 5),
        ] {
            nodes.push(TransferNode {
                relative: relative.into(),
                kind,
                size,
                acknowledged: 0,
                started: false,
                state: NodeState::Pending,
                decision: ConflictDecision::Ask,
                destination_name: None,
                error: None,
                default_policy_pending: false,
                created: false,
            });
        }
        let plan = TreeTransfer {
            version: 1,
            direction: Direction::Download,
            local: nominal_local_root(),
            remote: "/payload".into(),
            nodes,
        };
        let mut delivered = Delivered::new(plan.nodes.len());
        // The empty file counts as delivered without any read.
        assert_eq!(delivered.files_done(&plan), (1, false));
        delivered.record(1, 4);
        // A second stream for the same node re-reads from zero: no double count.
        delivered.record(1, 2);
        delivered.record(3, 5);
        assert_eq!(delivered.acknowledged(), 9);
        assert_eq!(delivered.files_done(&plan), (2, false));
        delivered.record(1, 10);
        assert_eq!(delivered.files_done(&plan), (3, true));
        assert_eq!(delivered.acknowledged(), 15);
    }

    #[test]
    fn final_state_never_trusts_the_drop_effect_alone() {
        let complete = Ending {
            outcome: "complete",
            error: None,
            retirement_failure: None,
            cancel_requested: false,
            interrupted: None,
            complete: true,
            opened_streams: 3,
            acknowledged: 15,
        };
        assert_eq!(finalize(&complete).unwrap(), (State::Complete, None));
        let mut partial = complete.clone();
        partial.complete = false;
        assert_eq!(
            finalize(&partial).unwrap().0,
            State::Cancelled,
            "Explorer stopped reading without an error"
        );
        let mut cancelled = partial.clone();
        cancelled.outcome = "cancelled";
        assert_eq!(finalize(&cancelled).unwrap().0, State::Cancelled);
        let mut failed = partial.clone();
        failed.outcome = "failed";
        assert_eq!(finalize(&failed).unwrap().0, State::Failed);
        let mut queue_cancel = complete.clone();
        queue_cancel.cancel_requested = true;
        assert_eq!(finalize(&queue_cancel).unwrap().0, State::Cancelled);
        let mut interrupted = complete.clone();
        interrupted.interrupted = Some("关联SSH会话已断开".into());
        assert_eq!(finalize(&interrupted).unwrap().0, State::Failed);
        let mut retirement = complete.clone();
        retirement.retirement_failure = Some("关闭未确认".into());
        assert_eq!(finalize(&retirement).unwrap().0, State::Failed);
        let mut unknown = complete.clone();
        unknown.outcome = "dropped";
        assert!(finalize(&unknown).is_err());
    }

    /// The shell's drop effect is not the end of the story: a drop Explorer
    /// accepted but never pulled from, one it opened streams for without
    /// reading, and one it abandoned mid-file all end Cancelled with a
    /// message that names what the engine itself observed. Only every file
    /// read to EOF (complete) is ever Complete, whatever the effect said.
    #[test]
    fn unread_deliveries_name_what_the_shell_actually_did() {
        let base = Ending {
            outcome: "complete",
            error: None,
            retirement_failure: None,
            cancel_requested: false,
            interrupted: None,
            complete: false,
            opened_streams: 0,
            acknowledged: 0,
        };
        // Dropped (effect COPY) but no stream was ever requested: the
        // gesture reply alone would have called this a copy.
        let (state, message) = finalize(&base).unwrap();
        assert_eq!(state, State::Cancelled);
        assert_eq!(
            message.as_deref(),
            Some("资源管理器未请求数据流；目标文件由资源管理器管理")
        );
        // Streams handed out, nothing read.
        let mut opened = base.clone();
        opened.opened_streams = 3;
        assert_eq!(
            finalize(&opened).unwrap().1.as_deref(),
            Some("资源管理器打开数据流后未读取；目标文件由资源管理器管理")
        );
        // Partial bytes, then the shell stopped.
        let mut partial = opened.clone();
        partial.acknowledged = 4096;
        assert_eq!(
            finalize(&partial).unwrap().1.as_deref(),
            Some("资源管理器未取完全部数据；目标文件由资源管理器管理")
        );
        // Not dropped at all keeps the plain "never placed" wording.
        let mut not_dropped = base.clone();
        not_dropped.outcome = "cancelled";
        assert_eq!(
            finalize(&not_dropped).unwrap().1.as_deref(),
            Some("未放置到资源管理器或拖动已取消；未交付内容")
        );
        // Every byte read although the report says cancelled: the state
        // follows the report, the message says the data did arrive.
        let mut read_out = not_dropped;
        read_out.complete = true;
        read_out.opened_streams = 1;
        read_out.acknowledged = 10;
        assert_eq!(
            finalize(&read_out).unwrap(),
            (
                State::Cancelled,
                Some("拖动未放置或已取消；已读取数据的目标文件由资源管理器管理".into())
            )
        );
        // Only the engine's "every file to EOF" plus the shell's COPY
        // ever yields Complete; a partial one is Cancelled whatever else.
        let mut dropped_complete = read_out;
        dropped_complete.outcome = "complete";
        assert_eq!(
            finalize(&dropped_complete).unwrap(),
            (State::Complete, None)
        );
        let mut read_out_failed = dropped_complete;
        read_out_failed.outcome = "failed";
        assert_eq!(finalize(&read_out_failed).unwrap().0, State::Failed);
    }
}
