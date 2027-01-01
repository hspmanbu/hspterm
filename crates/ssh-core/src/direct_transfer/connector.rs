//! Original-Root single-slot exec ownership, independent of the terminal PTY.
use super::*;
use crate::{AgentConnector, Client, SshError};
use futures_util::FutureExt;
use russh::{Channel, ChannelMsg, client};
use std::{
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};
use tokio::sync::{Semaphore, oneshot};
use tokio_util::sync::CancellationToken;
const DEADLINE: Duration = Duration::from_secs(18);
const OUTPUT_LIMIT: usize = 4096;
/// Streaming (batch) replies: many bounded progress lines then one final line.
const LINE_LIMIT: usize = 64 * 1024;
const STREAM_LIMIT: usize = 1024 * 1024;

#[derive(Clone)]
pub struct DirectConnector {
    handle: Arc<client::Handle<Client>>,
    root: CancellationToken,
    agent: AgentConnector,
    standard_agent: Option<bool>,
    slot: Arc<Semaphore>,
    authentication: Option<Arc<super::auth::Lease>>,
    execs: Arc<AtomicU64>,
}
impl DirectConnector {
    pub(crate) fn new(
        handle: Arc<client::Handle<Client>>,
        root: CancellationToken,
        agent: AgentConnector,
        standard_agent: Option<bool>,
    ) -> Self {
        Self {
            handle,
            root,
            agent,
            standard_agent,
            slot: Arc::new(Semaphore::new(1)),
            authentication: None,
            execs: Default::default(),
        }
    }
    /// Number of exec requests this original Root has dispatched on the direct
    /// slot. Diagnostics and tests only; never a remote fact.
    #[doc(hidden)]
    pub fn exec_count(&self) -> u64 {
        self.execs.load(Ordering::Acquire)
    }
    pub(crate) async fn wait_closed(&self) {
        if let Ok(permit) = self.slot.acquire().await {
            drop(permit);
        }
    }
    pub(super) fn agent_status(&self) -> AgentStatus {
        self.authentication
            .as_ref()
            .map_or_else(|| self.agent.status(), |a| a.status())
    }
    /// The caller has checked the source socket opt-in and captured the
    /// original destination credential. No general Agent grant is changed.
    pub async fn with_authentication(
        &self,
        authentication: crate::Authentication,
    ) -> Result<Self, SshError> {
        if self.root.is_cancelled() {
            return Err(SshError::Disconnected);
        }
        if self.standard_agent.is_none() {
            return Err(DirectPreparationError::SocketUnavailable.into());
        }
        let capability = self.agent.direct_authentication(authentication).await?;
        Ok(Self {
            authentication: Some(Arc::new(super::auth::Lease(capability))),
            ..self.clone()
        })
    }
    pub fn authentication_epoch(&self) -> u64 {
        self.agent_status().epoch
    }
    /// Only a fixed read-only probe; cannot accept arbitrary exec or paths.
    /// The target must be an actual peer identity captured by the calling task.
    pub async fn probe(
        &self,
        target: &HostKey,
        username: &str,
        expected_agent_epoch: u64,
        cancel: CancellationToken,
    ) -> Result<ProbeStatus, SshError> {
        let probe =
            DirectProbe::prepare(target, username, &self.agent_status(), expected_agent_epoch)?;
        let raw = self
            .execute(
                probe.command,
                probe.agent_epoch,
                Some(DEADLINE),
                cancel,
                None,
                true,
                None,
            )
            .await?;
        Ok(DirectProbe::parse_reply(&raw)?)
    }
    #[allow(clippy::too_many_arguments)]
    pub async fn stage(
        &self,
        target: &HostKey,
        username: &str,
        epoch: u64,
        source: &str,
        staged: &str,
        bytes: u64,
        nonce: &[u8],
        cancel: CancellationToken,
    ) -> Result<(), SshError> {
        self.stage_owned(
            target, username, epoch, source, staged, bytes, nonce, cancel, None,
        )
        .await
    }
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn stage_owned(
        &self,
        target: &HostKey,
        username: &str,
        epoch: u64,
        source: &str,
        staged: &str,
        bytes: u64,
        nonce: &[u8],
        cancel: CancellationToken,
        owner: Option<Arc<Operations>>,
    ) -> Result<(), SshError> {
        self.stage_attempt_owned(
            target, username, epoch, source, staged, bytes, nonce, 1, None, cancel, owner,
        )
        .await
    }
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn stage_attempt_owned(
        &self,
        target: &HostKey,
        username: &str,
        epoch: u64,
        source: &str,
        staged: &str,
        bytes: u64,
        nonce: &[u8],
        attempt: u64,
        previous: Option<u64>,
        cancel: CancellationToken,
        owner: Option<Arc<Operations>>,
    ) -> Result<(), SshError> {
        let write = DirectWrite::prepare_attempt(
            target,
            username,
            &self.agent_status(),
            epoch,
            source,
            staged,
            bytes,
            nonce,
            attempt,
            previous,
        )?;
        let raw = self
            .execute(
                write.command,
                write.agent_epoch,
                None,
                cancel,
                owner,
                false,
                None,
            )
            .await?;
        Ok(DirectWrite::parse_reply(&raw)?)
    }
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn inspect_owned(
        &self,
        target: &HostKey,
        username: &str,
        epoch: u64,
        staged: &str,
        bytes: u64,
        nonce: &[u8],
        cancel: CancellationToken,
        owner: Option<Arc<Operations>>,
    ) -> Result<ReceiptReply, SshError> {
        let query = DirectQuery::prepare(
            target,
            username,
            &self.agent_status(),
            epoch,
            staged,
            bytes,
            nonce,
        )?;
        let raw = self
            .execute(
                query.command,
                query.agent_epoch,
                Some(DEADLINE),
                cancel,
                owner,
                true,
                None,
            )
            .await?;
        Ok(DirectQuery::parse(&raw, bytes)?)
    }
    /// One fixed batch transfer: a single exec streams several already marked
    /// private staging files. Progress lines reach `progress` while the exec
    /// runs; the final line reports every entry. Only entries whose markers
    /// the owning task created on the target are accepted here.
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn stage_batch_owned(
        &self,
        target: &HostKey,
        username: &str,
        epoch: u64,
        entries: &[super::DirectBatchEntry<'_>],
        cancel: CancellationToken,
        owner: Option<Arc<Operations>>,
        mut progress: impl AsyncFnMut(super::BatchProgress),
    ) -> Result<super::DirectBatchReply, SshError> {
        let batch =
            super::DirectBatch::prepare(target, username, &self.agent_status(), epoch, entries)?;
        let (lines, mut received) = tokio::sync::mpsc::channel::<Vec<u8>>(64);
        let exec = self.execute(
            batch.command,
            batch.agent_epoch,
            None,
            cancel,
            owner,
            false,
            Some(lines),
        );
        tokio::pin!(exec);
        let reply = loop {
            tokio::select! {
                biased;
                result = &mut exec => break result,
                line = received.recv() => {
                    let Some(line) = line else { continue; };
                    if let Some(event) = super::DirectBatch::parse_progress(&line) {
                        progress(event).await;
                    }
                }
            }
        };
        // Acknowledgements that arrived with the final line still count, even
        // when the exec itself ended without a confirmed reply.
        while let Ok(line) = received.try_recv() {
            if let Some(event) = super::DirectBatch::parse_progress(&line) {
                progress(event).await;
            }
        }
        let reply = reply?;
        Ok(super::DirectBatch::parse_reply(&reply, entries.len())?)
    }
    #[allow(
        clippy::too_many_arguments,
        reason = "One fixed exec entry keeps command, grant, deadline, owner, read-only and streaming mode explicit."
    )]
    async fn execute(
        &self,
        command: String,
        expected_agent_epoch: u64,
        deadline: Option<Duration>,
        cancel: CancellationToken,
        owner: Option<Arc<Operations>>,
        read_only: bool,
        lines: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
    ) -> Result<Vec<u8>, SshError> {
        let standard = self
            .standard_agent
            .ok_or(DirectPreparationError::SocketUnavailable)?;
        if self.root.is_cancelled() || self.handle.is_closed() {
            return Err(SshError::Disconnected);
        }
        if cancel.is_cancelled() {
            return Err(DirectPreparationError::Unconfirmed.into());
        }
        let permit = if read_only {
            // Probe/inspect no longer fail immediately when a sibling holds the
            // single slot; that try-again race was the first-file Busy failure.
            // The wait is bounded by the same cap as the fixed command deadline
            // and stays cancellable through the caller's token.
            tokio::select! { biased;
                _ = self.root.cancelled() => return Err(SshError::Disconnected),
                _ = cancel.cancelled() => return Err(DirectPreparationError::Unconfirmed.into()),
                permit = tokio::time::timeout(DEADLINE, self.slot.clone().acquire_owned()) => permit
                    .map_err(|_| DirectPreparationError::Busy)?
                    .map_err(|_| DirectPreparationError::Unconfirmed)?,
            }
        } else {
            tokio::select! { biased;
                _ = self.root.cancelled() => return Err(SshError::Disconnected),
                _ = cancel.cancelled() => return Err(DirectPreparationError::Unconfirmed.into()),
                permit = self.slot.clone().acquire_owned() => permit.map_err(|_| DirectPreparationError::Unconfirmed)?,
            }
        };
        let finished = owner.map(|owner| owner.begin());
        let local = cancel.child_token();
        let _lifetime = crate::transport::Lifetime(local.clone());
        let root = self.root.clone();
        let handle = self.handle.clone();
        let agent = self.agent.clone();
        let authentication = self.authentication.clone();
        let worker_cancel = local.clone();
        let execs = self.execs.clone();
        let (send, receive) = oneshot::channel();
        tokio::spawn(async move {
            let _finished = finished;
            let _permit = permit;
            let result = async {
                // No local deadline abandons an unknown channel-open. The one
                // slot follows it through a late ACK or original Root close.
                let mut channel = tokio::select! {
                    biased;
                    _ = root.cancelled() => return Err(SshError::Disconnected),
                    result = handle.channel_open_session_flow_controlled() => result?,
                };
                let mut peer_closed = false;
                let operation = async {
                    let grant = authentication.as_ref().map_or_else(|| agent.status(), |a| a.status());
                    if grant.epoch != expected_agent_epoch || grant.phase != AgentPhase::Active {
                        return Err(DirectPreparationError::AgentUnavailable.into());
                    }
                    if standard { channel.agent_forward_standard(true).await?; }
                    else { channel.agent_forward(true).await?; }
                    // OpenSSH may reject a duplicate connection-wide request
                    // yet supply this already-authorized Root's socket. The
                    // fixed script also requires a real socket in this session.
                    match channel.wait().await {
                        Some(ChannelMsg::Success | ChannelMsg::Failure) => {},
                        _ => return Err(DirectPreparationError::InvalidReply.into()),
                    }
                    execs.fetch_add(1, Ordering::Release);
                    let raw = collect(&mut channel, &command, &mut peer_closed, authentication.as_ref().map(|lease| lease.0.as_ref()), lines).await?;
                    let grant = authentication.as_ref().map_or_else(|| agent.status(), |a| a.status());
                    if read_only && (grant.epoch != expected_agent_epoch || grant.phase != AgentPhase::Active) {
                        return Err(DirectPreparationError::AgentUnavailable.into());
                    }
                    Ok::<_, SshError>(raw)
                };
                let result = std::panic::AssertUnwindSafe(async {
                    tokio::select! {
                        biased;
                        _ = root.cancelled() => Err(SshError::Disconnected),
                        _ = worker_cancel.cancelled() => Err(DirectPreparationError::Unconfirmed.into()),
                        result = async { match deadline {
                            Some(limit) => tokio::time::timeout(limit, operation).await.unwrap_or_else(|_| Err(DirectPreparationError::Unconfirmed.into())),
                            None => operation.await,
                        } } => result,
                    }
                }).catch_unwind().await.unwrap_or_else(|_| Err(DirectPreparationError::Unconfirmed.into()));
                if !root.is_cancelled() {
                    let retired = tokio::select! {
                        _ = root.cancelled() => false,
                        result = tokio::time::timeout(Duration::from_secs(2), close(&mut channel, peer_closed)) => matches!(result, Ok(Ok(()))),
                    };
                    if !retired {
                        drop(channel.into_stream());
                        // Unknown close cannot accumulate unbounded retries.
                        root.cancelled().await;
                        return Err(DirectPreparationError::Unconfirmed.into());
                    }
                }
                result
            }.await;
            // The reply certifies local channel retirement. Release admission
            // before waking a caller that can immediately submit another action.
            drop(_permit);
            drop(send.send(result));
        });
        tokio::select! {
            biased;
            _ = self.root.cancelled() => Err(SshError::Disconnected),
            _ = local.cancelled() => Err(DirectPreparationError::Unconfirmed.into()),
            result = async { match deadline {
                Some(limit) => tokio::time::timeout(limit + Duration::from_secs(2), receive).await.map_err(|_| DirectPreparationError::Unconfirmed)?.map_err(|_| DirectPreparationError::Unconfirmed)?,
                None => receive.await.map_err(|_| DirectPreparationError::Unconfirmed)?,
            } } => result,
        }
    }
}
async fn close(channel: &mut Channel<client::Msg>, mut closed: bool) -> Result<(), ()> {
    channel.close().await.map_err(|_| ())?;
    let mut discarded = 0usize;
    let mut events = 0u32;
    while !closed {
        events = events.wrapping_add(1);
        if events.is_multiple_of(64) {
            tokio::task::yield_now().await;
        }
        match channel.wait().await {
            Some(ChannelMsg::Close) | None => closed = true,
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
    closed: &mut bool,
    authentication: Option<&super::auth::Capability>,
    lines: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
) -> Result<Vec<u8>, SshError> {
    channel.exec(true, command.as_bytes()).await?;
    if let Some(auth) = authentication {
        if !auth.active() {
            return Err(DirectPreparationError::AgentUnavailable.into());
        }
        channel.data(auth.input().as_slice()).await?;
    }
    channel.eof().await?;
    // Fixed replies are one bounded JSON line. Streaming mode forwards every
    // complete line while the command runs (bounded per line and in total) and
    // returns the last line as the reply; the bounded channel lets the caller
    // acknowledge progress without the worker running ahead of it.
    let total_limit = if lines.is_some() {
        STREAM_LIMIT
    } else {
        OUTPUT_LIMIT
    };
    let mut output = Vec::new();
    let mut pending: Vec<u8> = Vec::new();
    let mut consumed = 0usize;
    let mut accepted = false;
    let mut status = None;
    let mut events = 0u32;
    loop {
        events = events.wrapping_add(1);
        if events.is_multiple_of(64) {
            tokio::task::yield_now().await;
        }
        let data = match channel.wait().await {
            Some(ChannelMsg::Success) if !accepted => {
                accepted = true;
                continue;
            }
            Some(ChannelMsg::Data { data }) => data,
            Some(ChannelMsg::ExtendedData { data, .. }) => {
                consumed = consumed
                    .checked_add(data.len())
                    .ok_or(DirectPreparationError::InvalidReply)?;
                if consumed > total_limit {
                    return Err(DirectPreparationError::InvalidReply.into());
                }
                continue;
            }
            Some(ChannelMsg::ExitStatus { exit_status }) if status.is_none() => {
                status = Some(exit_status);
                continue;
            }
            Some(ChannelMsg::Eof | ChannelMsg::WindowAdjusted { .. }) => continue,
            Some(ChannelMsg::Close) | None => {
                *closed = true;
                if !accepted || status != Some(0) {
                    return Err(DirectPreparationError::InvalidReply.into());
                }
                if let Some(sender) = &lines
                    && !pending.is_empty()
                {
                    let line = std::mem::take(&mut pending);
                    if line.len() > LINE_LIMIT {
                        return Err(DirectPreparationError::InvalidReply.into());
                    }
                    output = line.clone();
                    let _ = sender.send(line).await;
                }
                return Ok(output);
            }
            _ => return Err(DirectPreparationError::InvalidReply.into()),
        };
        consumed = consumed
            .checked_add(data.len())
            .ok_or(DirectPreparationError::InvalidReply)?;
        if consumed > total_limit {
            return Err(DirectPreparationError::InvalidReply.into());
        }
        let Some(sender) = &lines else {
            output.extend_from_slice(&data);
            continue;
        };
        pending.extend_from_slice(&data);
        while let Some(position) = pending.iter().position(|&b| b == b'\n') {
            let mut line: Vec<u8> = pending.drain(..=position).collect();
            line.pop();
            if line.len() > LINE_LIMIT {
                return Err(DirectPreparationError::InvalidReply.into());
            }
            output = line.clone();
            let _ = sender.send(line).await;
        }
        if pending.len() > LINE_LIMIT {
            return Err(DirectPreparationError::InvalidReply.into());
        }
    }
}
