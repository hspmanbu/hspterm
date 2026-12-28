//! One pull cursor per terminal, generation/request scoped. Closing the dedicated
//! SFTP channel also cleans handles whose OPENDIR reply was never received.
use anyhow::{Context, Result, bail};
use hspterm_ssh_core::{
    ManagedSession, SessionPhase, SftpSession,
    directory::{DirectoryError, DirectoryPage, DirectoryReader, MAX_PAGE},
    search::{RecursiveSearch, SearchPage},
};
use parking_lot::Mutex;
use std::fmt;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use tokio::sync::{Mutex as AsyncMutex, OwnedMutexGuard};
use tokio_util::sync::CancellationToken;

/// A listing that stopped before producing a page because its request was
/// withdrawn, not because the server, the channel or the path failed. The UI
/// never shows either: a superseded request was replaced by a newer one and
/// returns no listing; a closed one belongs to a navigation away or a session
/// that ended. Both are routine and are recorded as such, never as failures.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum DirectoryCancelled {
    Superseded,
    Closed,
}
impl fmt::Display for DirectoryCancelled {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::Superseded => "目录请求已被更新请求替代",
            Self::Closed => "目录请求已取消",
        })
    }
}
impl std::error::Error for DirectoryCancelled {}
/// Which step of a listing request was in progress. Diagnostics only.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Step {
    Reserve,
    Retire,
    Gate,
    Channel,
    Reader,
    Publish,
    Page,
    Close,
}
impl Step {
    fn word(self) -> &'static str {
        match self {
            Self::Reserve => "reserve",
            Self::Retire => "retire",
            Self::Gate => "gate",
            Self::Channel => "channel",
            Self::Reader => "reader",
            Self::Publish => "publish",
            Self::Page => "page",
            Self::Close => "close",
        }
    }
}
/// Bounded, address-free record of a listing failure: fixed step/stage/class
/// words, the directory request count on this terminal and the hashed local
/// channel numbers of every SFTP channel its transport had open. Never a path,
/// an address, server text or a channel id.
pub(crate) struct DirectoryDiagnostic {
    pub step: &'static str,
    pub stage: &'static str,
    pub class: &'static str,
    pub detail: Option<&'static str>,
    pub status: Option<u32>,
    pub requests: usize,
    pub channels: Vec<u64>,
}
#[derive(Default)]
pub(crate) struct DirectoryListings {
    state: Mutex<State>,
    gate: Arc<AsyncMutex<()>>,
}
#[derive(Default)]
struct State {
    generation: u64,
    latest: u64,
    active: Option<Arc<Cursor>>,
    retired: Vec<Arc<Cursor>>,
}
struct Cursor {
    generation: u64,
    request: u64,
    stop: CancellationToken,
    channels: crate::transfer_channels::Channels,
    opening: AsyncMutex<()>,
    opened: AsyncMutex<Option<Opened>>,
    /// The transport every channel of this cursor belongs to; a diagnostic
    /// asks it how many SFTP channels were live when the request failed.
    session: Arc<ManagedSession>,
    /// Set by `reserve` on the cursor a newer request replaces, before its
    /// stop token fires, so the stopped request can tell why it stopped.
    superseded: AtomicBool,
    step: Mutex<Step>,
}
struct Opened {
    // Drop the directory handle before closing its channel.
    reader: ListingReader,
    lease: ChannelLease,
}
enum ListingReader {
    Directory(DirectoryReader),
    Search(Box<RecursiveSearch>),
}
impl ListingReader {
    fn path(&self) -> &str {
        match self {
            Self::Directory(r) => r.path(),
            Self::Search(r) => r.root(),
        }
    }
}
enum ListingPage {
    Directory(DirectoryPage),
    Search(SearchPage),
}
impl ListingPage {
    fn done(&self) -> bool {
        match self {
            Self::Directory(p) => p.done,
            Self::Search(p) => p.done,
        }
    }
}
struct ChannelLease {
    sftp: Arc<SftpSession>,
    // Held until the cursor's actual local IO retired successfully. Cancellation
    // never transfers it to an unobserved Drop task.
    _gate: OwnedMutexGuard<()>,
}
/// Bounded class of a listing error for the run log: a fixed class word, the
/// russh/russh-sftp variant name and a numeric status or reason code. Never
/// server text, a path, an address or a channel id.
fn classify(error: &anyhow::Error) -> (&'static str, Option<&'static str>, Option<u32>) {
    use hspterm_ssh_core::SshError;
    if let Some(directory) = error.downcast_ref::<DirectoryError>() {
        return match directory {
            DirectoryError::Realpath(remote) | DirectoryError::Opendir(remote) => {
                let (detail, status) = hspterm_ssh_core::sftp_class(remote);
                ("directory.remote", Some(detail), status)
            }
            DirectoryError::Remote(remote) => {
                let (detail, status) = hspterm_ssh_core::sftp_class(remote);
                ("directory.remote", Some(detail), status)
            }
            DirectoryError::InvalidPath => ("directory.invalid-path", None, None),
            DirectoryError::Capacity => ("directory.capacity", None, None),
            DirectoryError::Interrupted => ("directory.interrupted", None, None),
            DirectoryError::InvalidPage => ("directory.page-size", None, None),
        };
    }
    if let Some(ssh) = error.downcast_ref::<SshError>() {
        return match ssh {
            SshError::Protocol(russh) => {
                let (detail, status) = hspterm_ssh_core::protocol_class(russh);
                ("ssh.protocol", Some(detail), status)
            }
            SshError::Sftp(remote) => {
                let (detail, status) = hspterm_ssh_core::sftp_class(remote);
                ("ssh.sftp", Some(detail), status)
            }
            SshError::Timeout(stage) => ("ssh.timeout", Some(stage.word()), None),
            SshError::RequestDenied(stage) => ("ssh.denied", Some(stage.word()), None),
            SshError::Disconnected => ("ssh.disconnected", None, None),
            SshError::Cancelled => ("ssh.cancelled", None, None),
            SshError::SftpCapacity => ("ssh.sftp-capacity", None, None),
            SshError::Io(_) => ("ssh.io", None, None),
            _ => ("ssh.other", None, None),
        };
    }
    if let Some(remote) = error.downcast_ref::<russh_sftp::client::error::Error>() {
        let (detail, status) = hspterm_ssh_core::sftp_class(remote);
        return ("sftp", Some(detail), status);
    }
    ("operation", None, None)
}
impl DirectoryListings {
    fn reserve(
        &self,
        generation: u64,
        request: u64,
        session: Arc<ManagedSession>,
    ) -> Result<Arc<Cursor>> {
        let mut state = self.state.lock();
        if generation < state.generation || request == 0 {
            bail!("目录请求已过期");
        }
        if generation > state.generation {
            state.generation = generation;
            state.latest = 0;
        }
        if request <= state.latest {
            bail!("目录请求已被更新请求替代");
        }
        if let Some(old) = state.active.take() {
            // Why the old request stops is known only here: record it before
            // its token fires, so its own result can say "superseded" rather
            // than a bare cancellation.
            old.superseded.store(true, Ordering::Release);
            old.stop.cancel();
            state.retired.push(old);
        }
        Self::prune_retired(&mut state);
        state.latest = request;
        let cursor = Arc::new(Cursor {
            generation,
            request,
            stop: CancellationToken::new(),
            channels: Default::default(),
            opening: AsyncMutex::new(()),
            opened: AsyncMutex::new(None),
            session,
            superseded: AtomicBool::new(false),
            step: Mutex::new(Step::Reserve),
        });
        state.active = Some(cursor.clone());
        Ok(cursor)
    }
    /// How many listing requests this terminal has not yet retired: the
    /// active one plus every replaced/closed one whose channel IO still ends.
    fn request_count(&self) -> usize {
        let state = self.state.lock();
        usize::from(state.active.is_some()) + state.retired.len()
    }
    /// The bounded record of why [error] ended a listing on this cursor.
    async fn diagnostic(
        &self,
        cursor: &Cursor,
        step: &'static str,
        error: &anyhow::Error,
    ) -> DirectoryDiagnostic {
        let (class, detail, status) = classify(error);
        // Every lock guard is released before the only await below.
        let requests = self.request_count();
        // Bounded: the PTY actor answers from memory; a stuck actor must not
        // turn a diagnostic into another stalled request.
        let channels = tokio::time::timeout(
            std::time::Duration::from_millis(500),
            cursor.session.sftp_channels(cursor.generation),
        )
        .await
        .unwrap_or_default();
        DirectoryDiagnostic {
            step,
            stage: error
                .downcast_ref::<DirectoryError>()
                .map_or(class, DirectoryError::stage),
            class,
            detail,
            status,
            requests,
            channels,
        }
    }
    /// Records a real listing failure (fixed words and numbers only) and
    /// hands the error on unchanged. A withdrawn request is not a failure and
    /// is classified by `cancelled` instead.
    async fn failed(&self, cursor: &Cursor, step: &'static str, error: &anyhow::Error) {
        if error.is::<DirectoryCancelled>() {
            return;
        }
        let record = self.diagnostic(cursor, step, error).await;
        crate::run_log::directory_failure(cursor.generation, cursor.request, record);
    }
    /// The step a failing request was in, taken before its cleanup moves the
    /// cursor on to closing.
    fn failed_at(cursor: &Cursor) -> &'static str {
        cursor.step.lock().word()
    }
    /// Why a stopped listing stopped: a newer request replaced it, or the
    /// listing was closed (navigation away, panel shutdown, transport gone).
    fn cancelled(cursor: &Cursor) -> DirectoryCancelled {
        if cursor.superseded.load(Ordering::Acquire) {
            DirectoryCancelled::Superseded
        } else {
            DirectoryCancelled::Closed
        }
    }
    fn get(&self, generation: u64, request: u64) -> Result<Arc<Cursor>> {
        let state = self.state.lock();
        match state
            .active
            .as_ref()
            .filter(|c| c.generation == generation && c.request == request)
        {
            Some(cursor) => Ok(cursor.clone()),
            // A page for a request that is no longer current: a newer request
            // or generation replaced it, or its own close/transport ended it.
            // Either way the caller's reader discards the result; say why
            // instead of reporting a second, misleading failure.
            None if state.generation > generation || state.latest > request => {
                Err(anyhow::Error::new(DirectoryCancelled::Superseded))
            }
            None => Err(anyhow::Error::new(DirectoryCancelled::Closed)),
        }
    }
    fn remove(&self, generation: u64, request: u64) -> Option<Arc<Cursor>> {
        let mut state = self.state.lock();
        if state
            .active
            .as_ref()
            .is_some_and(|c| c.generation == generation && c.request == request)
        {
            let cursor = state.active.take().expect("matched active cursor");
            cursor.stop.cancel();
            state.retired.push(cursor.clone());
            Some(cursor)
        } else {
            None
        }
    }
    fn prune_retired(state: &mut State) {
        state.retired.retain(|cursor| {
            cursor.opening.try_lock().is_err()
                || !cursor.channels.is_empty()
                || cursor
                    .opened
                    .try_lock()
                    .map_or(true, |opened| opened.is_some())
        });
    }
    async fn release(cursor: &Cursor) -> Result<()> {
        *cursor.step.lock() = Step::Close;
        cursor.stop.cancel();
        // Same lock as page consumption. stop causes the page select to drop
        // READDIR before this lock is acquired; no stalled protocol CLOSE wait.
        // Opening owns this barrier until its future completes or is dropped.
        // A concurrent replacement cannot prune an as-yet-unadopted channel.
        let _opening = cursor.opening.lock().await;
        let mut opened = cursor.opened.lock().await;
        cursor
            .channels
            .retire()
            .await
            .context("释放目录读取子通道失败")?;
        // Failure leaves the reader/lease and gate in the registered cursor.
        opened.take();
        Ok(())
    }
    async fn retire_pending(&self) -> Result<()> {
        let retired = self.state.lock().retired.clone();
        let mut first = None;
        for cursor in retired {
            if let Err(error) = Self::release(&cursor).await {
                first.get_or_insert(error);
            }
        }
        Self::prune_retired(&mut self.state.lock());
        if let Some(error) = first {
            return Err(error);
        }
        Ok(())
    }
    pub async fn open(
        &self,
        session: Arc<ManagedSession>,
        closing: Arc<AtomicBool>,
        generation: u64,
        request: u64,
        path: String,
    ) -> Result<String> {
        self.open_listing(session, closing, generation, request, path, None)
            .await
    }
    #[allow(clippy::too_many_arguments)]
    pub async fn open_search(
        &self,
        session: Arc<ManagedSession>,
        closing: Arc<AtomicBool>,
        generation: u64,
        request: u64,
        path: String,
        query: String,
        case_sensitive: bool,
    ) -> Result<String> {
        self.open_listing(
            session,
            closing,
            generation,
            request,
            path,
            Some((query, case_sensitive)),
        )
        .await
    }
    #[allow(clippy::too_many_arguments)]
    async fn open_listing(
        &self,
        session: Arc<ManagedSession>,
        closing: Arc<AtomicBool>,
        generation: u64,
        request: u64,
        path: String,
        query: Option<(String, bool)>,
    ) -> Result<String> {
        let cursor = self.reserve(generation, request, session.clone())?;
        // Old idle/error cursors remain registered until actual IO has retired.
        // Do this before waiting for the gate held by any previous reader.
        *cursor.step.lock() = Step::Retire;
        if let Err(error) = self.retire_pending().await {
            self.remove(generation, request);
            Self::prune_retired(&mut self.state.lock());
            self.failed(&cursor, Step::Retire.word(), &error).await;
            return Err(error);
        }
        // Independent of Flutter event consumption: an idle cursor must release
        // its metadata/channel as soon as this transport disconnects.
        let weak = Arc::downgrade(&cursor);
        let stop = cursor.stop.clone();
        let mut states = session.subscribe();
        tokio::spawn(async move {
            loop {
                let status = states.borrow_and_update().clone();
                if status.phase != SessionPhase::Connected || status.generation != generation {
                    stop.cancel();
                    if let Some(cursor) = weak.upgrade() {
                        // The transport is already gone. Normal completion and
                        // explicit close report errors to their awaiting caller.
                        let _ = Self::release(&cursor).await;
                    }
                    break;
                }
                tokio::select! { biased;
                    _ = stop.cancelled() => break,
                    result = states.changed() => {
                        if result.is_err() {
                            stop.cancel();
                            if let Some(cursor) = weak.upgrade() { let _ = Self::release(&cursor).await; }
                            break;
                        }
                    }
                }
            }
        });
        let work = async {
            let _opening = cursor.opening.lock().await;
            if cursor.stop.is_cancelled() {
                bail!(Self::cancelled(&cursor));
            }
            *cursor.step.lock() = Step::Gate;
            let gate = self.gate.clone().lock_owned().await;
            if cursor.stop.is_cancelled() {
                bail!(Self::cancelled(&cursor));
            }
            *cursor.step.lock() = Step::Channel;
            let remote = cursor
                .channels
                .open(&session, generation, &cursor.stop)
                .await?;
            let lease = ChannelLease {
                sftp: remote,
                _gate: gate,
            };
            *cursor.step.lock() = Step::Reader;
            let reader = match query {
                None => ListingReader::Directory(DirectoryReader::open(&lease.sftp, path).await?),
                Some((text, case_sensitive)) => ListingReader::Search(Box::new(
                    RecursiveSearch::open(&lease.sftp, &path, &text, case_sensitive, &cursor.stop)
                        .await?,
                )),
            };
            let status = session.status();
            if status.phase != SessionPhase::Connected
                || status.generation != generation
                || closing.load(Ordering::Acquire)
            {
                bail!("关联SSH会话已改变或断开");
            }
            let path = reader.path().to_owned();
            *cursor.step.lock() = Step::Publish;
            let mut opened = cursor.opened.lock().await;
            if cursor.stop.is_cancelled() {
                bail!(Self::cancelled(&cursor));
            }
            *opened = Some(Opened { reader, lease });
            Ok(path)
        };
        let result = tokio::select! { biased;
            _ = cursor.stop.cancelled() => Err(anyhow::Error::new(Self::cancelled(&cursor))),
            result = work => result,
        };
        let mut cleanup = Ok(());
        if let Err(error) = &result {
            let failed_at = Self::failed_at(&cursor);
            self.remove(generation, request);
            cleanup = Self::release(&cursor).await;
            Self::prune_retired(&mut self.state.lock());
            self.failed(&cursor, failed_at, error).await;
        }
        match (result, cleanup) {
            (Err(error), Err(_)) => Err(error.context("目录打开失败；释放子通道也失败")),
            (result, _) => result,
        }
    }
    pub async fn page(&self, generation: u64, request: u64, limit: usize) -> Result<DirectoryPage> {
        match self.page_listing(generation, request, limit).await? {
            ListingPage::Directory(page) => Ok(page),
            ListingPage::Search(_) => bail!("请求类型不是目录列表"),
        }
    }
    pub async fn search_page(
        &self,
        generation: u64,
        request: u64,
        limit: usize,
    ) -> Result<SearchPage> {
        match self.page_listing(generation, request, limit).await? {
            ListingPage::Search(page) => Ok(page),
            ListingPage::Directory(_) => bail!("请求类型不是递归搜索"),
        }
    }
    async fn page_listing(
        &self,
        generation: u64,
        request: u64,
        limit: usize,
    ) -> Result<ListingPage> {
        if !(1..=MAX_PAGE).contains(&limit) {
            bail!("目录分页大小必须为1–256");
        }
        let cursor = self.get(generation, request)?;
        let work = async {
            *cursor.step.lock() = Step::Page;
            let mut opened = cursor.opened.lock().await;
            let opened = opened.as_mut().context("目录仍在打开")?;
            match &mut opened.reader {
                ListingReader::Directory(reader) => {
                    let mut page = reader.next_page(limit).await?;
                    // Listing attributes describe the link, not its target.
                    // Resolve type only for UI navigation/icons, never recurse
                    // into it or replace link permissions/size with the target.
                    use futures_util::{StreamExt, stream};
                    let links = page
                        .entries
                        .iter()
                        .enumerate()
                        .filter(|(_, f)| f.symlink)
                        .map(|(i, f)| (i, f.path.clone()))
                        .collect::<Vec<_>>();
                    let sftp = &opened.lease.sftp;
                    let probes = stream::iter(links)
                        .map(|(index, path)| async move { (index, sftp.metadata(path).await) })
                        .buffer_unordered(8);
                    tokio::pin!(probes);
                    // Best-effort classification must not let a broken link
                    // block a directory page. Explicit open resolves again.
                    let deadline = tokio::time::sleep(std::time::Duration::from_secs(2));
                    tokio::pin!(deadline);
                    loop {
                        tokio::select! { biased;
                            _ = cursor.stop.cancelled() => break,
                            _ = &mut deadline => break,
                            next = probes.next() => match next {
                                Some((index, Ok(attrs))) => page.entries[index].directory = attrs.is_dir(),
                                Some((_, Err(_))) => {}, // dangling/inaccessible: retain link metadata
                                None => break,
                            }
                        }
                    }
                    Ok(ListingPage::Directory(page))
                }
                ListingReader::Search(reader) => Ok(ListingPage::Search(
                    reader
                        .next_page(&opened.lease.sftp, limit, &cursor.stop)
                        .await?,
                )),
            }
        };
        let result: Result<ListingPage> = tokio::select! { biased;
            _ = cursor.stop.cancelled() => Err(anyhow::Error::new(Self::cancelled(&cursor))),
            result = work => result,
        };
        if let Err(error) = &result {
            self.failed(&cursor, Self::failed_at(&cursor), error).await;
        }
        if !result.as_ref().is_ok_and(|p| !p.done()) {
            self.remove(generation, request);
            let cleanup = Self::release(&cursor).await;
            // Concurrent close_all can prune while this release still holds
            // its barrier. The final releaser must retire the completed node.
            Self::prune_retired(&mut self.state.lock());
            if let Err(cleanup) = cleanup {
                return match result {
                    Ok(_) => Err(cleanup),
                    Err(error) => Err(error.context("目录读取失败；释放子通道也失败")),
                };
            }
        }
        result
    }
    pub async fn close(&self, generation: u64, request: u64) -> Result<()> {
        let cursor = self.remove(generation, request).or_else(|| {
            self.state
                .lock()
                .retired
                .iter()
                .find(|c| c.generation == generation && c.request == request)
                .cloned()
        });
        if let Some(cursor) = cursor {
            Self::release(&cursor).await?;
        }
        Self::prune_retired(&mut self.state.lock());
        Ok(())
    }
    pub async fn close_all(&self) -> Result<()> {
        {
            let mut state = self.state.lock();
            if let Some(cursor) = state.active.take() {
                cursor.stop.cancel();
                state.retired.push(cursor);
            }
        }
        self.retire_pending().await
    }
}
impl Drop for DirectoryListings {
    fn drop(&mut self) {
        let state = self.state.get_mut();
        if let Some(cursor) = state.active.take() {
            cursor.stop.cancel();
        }
        for cursor in &state.retired {
            cursor.stop.cancel();
        }
        // Normal Entry shutdown explicitly awaits close_all. Root SFTP lifetime
        // bounds remain the fallback for destruction of an entire runtime.
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn transport() -> Arc<ManagedSession> {
        let (session, _events) =
            ManagedSession::new(hspterm_term_core::Size::new(80, 24).unwrap(), 0).unwrap();
        Arc::new(session)
    }
    #[test]
    fn a_listing_error_is_classified_by_fixed_words_and_numeric_codes_only() {
        use hspterm_ssh_core::SshError;
        let realpath = anyhow::Error::from(DirectoryError::Realpath(
            russh_sftp::client::error::Error::Timeout,
        ));
        assert_eq!(
            classify(&realpath),
            ("directory.remote", Some("Timeout"), None)
        );
        assert_eq!(
            realpath.downcast_ref::<DirectoryError>().unwrap().stage(),
            "realpath"
        );
        let refused = anyhow::Error::from(DirectoryError::Opendir(
            russh_sftp::client::error::Error::Status(russh_sftp::protocol::Status {
                id: 7,
                status_code: russh_sftp::protocol::StatusCode::PermissionDenied,
                error_message: "synthetic-private-path".into(),
                language_tag: String::new(),
            }),
        ));
        assert_eq!(
            classify(&refused),
            ("directory.remote", Some("Status"), Some(3))
        );
        assert_eq!(
            refused.downcast_ref::<DirectoryError>().unwrap().stage(),
            "opendir"
        );
        let timeout = anyhow::Error::from(SshError::Timeout(hspterm_ssh_core::Stage::Sftp));
        assert_eq!(classify(&timeout), ("ssh.timeout", Some("sftp"), None));
        let denied = anyhow::Error::from(SshError::RequestDenied(hspterm_ssh_core::Stage::Sftp));
        assert_eq!(classify(&denied), ("ssh.denied", Some("sftp"), None));
        assert_eq!(
            classify(&anyhow::anyhow!("目录请求已过期")),
            ("operation", None, None)
        );
        let superseded = anyhow::Error::new(DirectoryCancelled::Superseded);
        assert!(superseded.is::<DirectoryCancelled>());
        assert_eq!(superseded.to_string(), "目录请求已被更新请求替代");
        assert_eq!(
            anyhow::Error::new(DirectoryCancelled::Closed).to_string(),
            "目录请求已取消"
        );
    }
    #[tokio::test]
    async fn cancelling_a_stalled_readdir_releases_the_channel_and_gate() {
        use russh_sftp::{
            protocol::{File, FileAttributes, Handle, Name, StatusCode},
            server::Handler,
        };
        use tokio::{
            sync::Notify,
            time::{Duration, timeout},
        };
        struct Peer {
            entered: Arc<Notify>,
            release: Arc<Notify>,
        }
        impl Handler for Peer {
            type Error = StatusCode;
            fn unimplemented(&self) -> Self::Error {
                StatusCode::OpUnsupported
            }
            async fn realpath(&mut self, id: u32, _: String) -> Result<Name, Self::Error> {
                Ok(Name {
                    id,
                    files: vec![File::new("/fixture", FileAttributes::default())],
                })
            }
            async fn opendir(&mut self, id: u32, _: String) -> Result<Handle, Self::Error> {
                Ok(Handle {
                    id,
                    handle: "directory".into(),
                })
            }
            async fn readdir(&mut self, _: u32, _: String) -> Result<Name, Self::Error> {
                self.entered.notify_one();
                self.release.notified().await;
                Err(StatusCode::Eof)
            }
        }
        for (recursive, abort_page) in [(false, false), (true, false), (false, true), (true, true)]
        {
            let entered = Arc::new(Notify::new());
            let release = Arc::new(Notify::new());
            let (client, server) = tokio::io::duplex(4096);
            let server = tokio::spawn(russh_sftp::server::run_owned(
                server,
                Peer {
                    entered: entered.clone(),
                    release: release.clone(),
                },
            ));
            let remote = Arc::new(SftpSession::new(client).await.unwrap());
            let registry = Arc::new(DirectoryListings::default());
            let cursor = registry.reserve(1, 1, transport()).unwrap();
            let reader = if recursive {
                ListingReader::Search(Box::new(
                    RecursiveSearch::open(
                        &remote,
                        "/fixture",
                        "match",
                        false,
                        &CancellationToken::new(),
                    )
                    .await
                    .unwrap(),
                ))
            } else {
                ListingReader::Directory(
                    DirectoryReader::open(&remote, "/fixture".into())
                        .await
                        .unwrap(),
                )
            };
            *cursor.opened.lock().await = Some(Opened {
                reader,
                lease: ChannelLease {
                    sftp: cursor.channels.adopt_arc(remote),
                    _gate: registry.gate.clone().lock_owned().await,
                },
            });
            let reading = {
                let registry = registry.clone();
                tokio::spawn(async move { registry.page_listing(1, 1, 256).await })
            };
            timeout(Duration::from_secs(2), entered.notified())
                .await
                .unwrap();
            if abort_page {
                // Simulate loss of a caller future, not remote server shutdown.
                // Cursor ownership survives and explicit close still joins IO.
                reading.abort();
            }
            timeout(Duration::from_secs(1), registry.close_all())
                .await
                .unwrap()
                .unwrap();
            // close_all withdrew the request; nothing replaced it.
            assert!(matches!(
                DirectoryListings::cancelled(&cursor),
                DirectoryCancelled::Closed
            ));
            let read_result = timeout(Duration::from_secs(1), reading).await.unwrap();
            if abort_page {
                assert!(matches!(read_result, Err(error) if error.is_cancelled()));
            } else {
                assert!(read_result.unwrap().is_err());
            }
            assert!(cursor.channels.is_empty());
            assert!(registry.state.lock().retired.is_empty());
            assert!(registry.gate.try_lock().is_ok());
            assert!(cursor.opened.lock().await.is_none());
            release.notify_one();
            timeout(Duration::from_secs(2), server)
                .await
                .unwrap()
                .unwrap();
        }
    }
    #[tokio::test]
    async fn replacement_retains_an_open_in_progress_until_its_actual_barrier_ends() {
        use tokio::time::{Duration, timeout};
        let listings = Arc::new(DirectoryListings::default());
        let old = listings.reserve(3, 1, transport()).unwrap();
        assert!(matches!(
            DirectoryListings::cancelled(&old),
            DirectoryCancelled::Closed
        ));
        let opening = old.opening.lock().await;
        let current = listings.reserve(3, 2, transport()).unwrap();
        assert!(old.stop.is_cancelled());
        assert!(matches!(
            DirectoryListings::cancelled(&old),
            DirectoryCancelled::Superseded
        ));
        assert!(matches!(
            DirectoryListings::cancelled(&current),
            DirectoryCancelled::Closed
        ));
        assert_eq!(listings.request_count(), 2);
        assert_eq!(listings.state.lock().retired.len(), 1);
        let mut retirement = {
            let listings = listings.clone();
            tokio::spawn(async move { listings.retire_pending().await })
        };
        assert!(
            timeout(Duration::from_millis(20), &mut retirement)
                .await
                .is_err()
        );
        assert!(!current.stop.is_cancelled());
        drop(opening);
        timeout(Duration::from_secs(2), retirement)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert!(listings.state.lock().retired.is_empty());
        assert!(Arc::ptr_eq(&listings.get(3, 2).unwrap(), &current));
        listings.close_all().await.unwrap();
    }
    #[tokio::test]
    async fn old_requests_cleanup_and_generations_cannot_close_a_newer_cursor() {
        let listings = DirectoryListings::default();
        let old = listings.reserve(7, 2, transport()).unwrap();
        let new = listings.reserve(7, 3, transport()).unwrap();
        assert!(old.stop.is_cancelled());
        assert!(old.superseded.load(Ordering::Acquire));
        assert!(!new.stop.is_cancelled());
        assert!(!new.superseded.load(Ordering::Acquire));
        assert!(listings.reserve(7, 2, transport()).is_err());
        assert!(listings.reserve(6, 100, transport()).is_err());
        listings.close(7, 2).await.unwrap();
        assert!(!new.stop.is_cancelled());
        let reconnected = listings.reserve(8, 1, transport()).unwrap();
        assert!(new.stop.is_cancelled());
        assert!(new.superseded.load(Ordering::Acquire));
        listings.close(7, 3).await.unwrap();
        assert!(!reconnected.stop.is_cancelled());
        assert!(listings.get(7, 3).is_err());
        assert_eq!(listings.request_count(), 1);
        listings.close_all().await.unwrap();
        assert!(reconnected.stop.is_cancelled());
        // An explicit close_all withdraws the request; nothing replaced it.
        assert!(!reconnected.superseded.load(Ordering::Acquire));
        assert!(matches!(
            DirectoryListings::cancelled(&reconnected),
            DirectoryCancelled::Closed
        ));
        assert!(listings.get(8, 1).is_err());
        assert_eq!(listings.request_count(), 0);
    }
}
