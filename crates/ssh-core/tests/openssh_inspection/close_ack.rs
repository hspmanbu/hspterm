//! Real OpenSSH: when does sshd acknowledge a client CHANNEL_CLOSE for a
//! session channel whose exec request is still running, and what that means
//! for a bounded inspection probe that hit its deadline.
use super::*;
use std::sync::Arc;

struct Probe;
impl russh::client::Handler for Probe {
    type Error = russh::Error;
    async fn check_server_key(
        &mut self,
        _: &russh::keys::PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        Ok(true)
    }
}

async fn raw(server: &Server) -> russh::client::Handle<Probe> {
    let key = russh::keys::load_secret_key(
        server.dir.path().join("client"),
        Some("test-only-key-passphrase"),
    )
    .unwrap();
    let key = russh::keys::PrivateKeyWithHashAlg::new(Arc::new(key), None);
    let mut session = russh::client::connect(
        Arc::new(russh::client::Config {
            inactivity_timeout: None,
            ..Default::default()
        }),
        (server.config.address.as_str(), server.config.port),
        Probe,
    )
    .await
    .unwrap();
    session
        .authenticate_publickey(server.config.username.clone(), key)
        .await
        .unwrap()
        .success();
    session
}

/// Sends CHANNEL_CLOSE for a session channel and reports whether, and how
/// long after, the peer acknowledged it (bounded wait).
async fn close_ack(
    handle: &russh::client::Handle<Probe>,
    command: &str,
    bound: Duration,
) -> (bool, Duration) {
    let mut channel = handle.channel_open_session().await.unwrap();
    channel.exec(true, command).await.unwrap();
    let mut accepted = false;
    while let Some(message) = channel.wait().await {
        if matches!(message, russh::ChannelMsg::Success) {
            accepted = true;
            break;
        }
    }
    assert!(accepted, "exec must be accepted by the disposable sshd");
    let started = std::time::Instant::now();
    channel.close().await.unwrap();
    let mut peer_closed = false;
    let _ = timeout(bound, async {
        while let Some(message) = channel.wait().await {
            if matches!(message, russh::ChannelMsg::Close) {
                peer_closed = true;
                break;
            }
        }
    })
    .await;
    (peer_closed, started.elapsed())
}

/// OpenSSH withholds the CHANNEL_CLOSE acknowledgement of a session channel
/// until its command has exited (the acknowledgement lands right at the
/// command's own exit). A client that stops listening after a short bound
/// therefore misreads "command still running" as "channel never released" —
/// the condition every probe-deadline hit produces.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn sshd_acknowledges_channel_close_only_after_the_command_exits() {
    let server = Server::start().await;
    let handle = raw(&server).await;
    let (closed, _) = close_ack(&handle, "sleep 30", Duration::from_secs(3)).await;
    assert!(
        !closed,
        "a running command must not be acknowledged as retired"
    );
    let (closed, took) = close_ack(&handle, "sleep 1", Duration::from_secs(5)).await;
    assert!(closed, "an exited command must be acknowledged");
    assert!(
        took >= Duration::from_millis(900) && took < Duration::from_secs(3),
        "the acknowledgement follows the command's exit, took {took:?}"
    );
    let (closed, _) = close_ack(
        &handle,
        "python3 -I -S -c 'import time; time.sleep(30)'",
        Duration::from_secs(3),
    )
    .await;
    assert!(!closed, "a running python probe is not retired either");
}

fn slow_python(dir: &Path, marker: &Path) {
    fs::write(
        dir.join("python3"),
        format!(
            "#!/bin/sh\nif [ -e '{}' ]; then rm -f '{}'; sleep 12; fi\nexec /usr/bin/python3 \"$@\"\n",
            marker.display(),
            marker.display()
        ),
    )
    .unwrap();
    let mut permissions = fs::metadata(dir.join("python3")).unwrap().permissions();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        permissions.set_mode(0o755);
    }
    fs::set_permissions(dir.join("python3"), permissions).unwrap();
    fs::write(marker, "").unwrap();
}

async fn until_degraded(inspector: &hspterm_ssh_core::inspection::Inspector, want: bool) -> bool {
    timeout(Duration::from_secs(30), async {
        while inspector.degraded() != want {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .is_ok()
}

/// A probe that overruns its deadline lands in exactly the state the real
/// server produces for a still-running command: our CHANNEL_CLOSE is sent,
/// its acknowledgement cannot arrive yet. The inspector must park (refuse
/// other probes instead of piling channels), then clear by itself once the
/// late acknowledgement retires the channel — without a reconnect and
/// without waiting for a recovery sample the UI may never send.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn deadline_hit_parks_until_the_late_close_acknowledge_retires_the_channel() {
    let wrapper = tempfile::tempdir().unwrap();
    let marker = wrapper.path().join("slow");
    slow_python(wrapper.path(), &marker);
    let extra = format!(
        "SetEnv PATH={}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        wrapper.path().display()
    );
    let server = Server::start_with_host_key(true, true, "ed25519", &extra).await;
    let mut connection = server.connect().await;
    let inspector = connection.inspector().unwrap();
    let started = std::time::Instant::now();
    let first = inspector.sample(CancellationToken::new()).await;
    assert!(
        matches!(
            first,
            Err(SshError::Inspection(
                hspterm_ssh_core::inspection::InspectionError::Unconfirmed
            ))
        ),
        "an overrun probe is unconfirmed, never published: {}",
        match &first {
            Ok(_) => "published".to_owned(),
            Err(error) => error.to_string(),
        }
    );
    let overrun = started.elapsed();
    assert!(overrun >= Duration::from_secs(8), "took {overrun:?}");
    assert!(
        overrun < Duration::from_secs(12),
        "the parked result is returned at the close bound, took {overrun:?}"
    );
    assert!(!marker.exists(), "the fixture's slow path must have run");
    // The worker parks right after its own close bound; the caller may learn
    // the unconfirmed result a few milliseconds before that.
    assert!(
        until_degraded(&inspector, true).await,
        "the channel is not retired while the command runs"
    );
    assert!(matches!(
        inspector.processes(CancellationToken::new()).await,
        Err(SshError::Inspection(
            hspterm_ssh_core::inspection::InspectionError::Degraded
        ))
    ));
    // No recovery sample is sent: the wrapper still sleeps for the command
    // started above, OpenSSH acknowledges our CLOSE right after it exits, and
    // that late acknowledgement alone retires the channel and unparks.
    assert!(
        until_degraded(&inspector, false).await,
        "the late acknowledgement must retire the channel and unpark"
    );
    let trace = inspector.trace();
    assert_eq!(trace.stage, "retired");
    assert!(
        trace.late_ack_ms.is_some_and(|ms| ms >= 2_000),
        "acknowledgement waited for the command's exit: {trace:?}"
    );
    assert!(!inspector.degraded());
    // The first non-sample probe after the retirement succeeds on the
    // original transport, and a fresh sample stays clean.
    let list = inspector.processes(CancellationToken::new()).await.unwrap();
    assert!(!list.processes.is_empty());
    let sample = inspector.sample(CancellationToken::new()).await.unwrap();
    assert!(sample.memory_total > 0);
    assert!(!inspector.degraded());
    assert_eq!(inspector.trace().stage, "ok");
    connection.close().await.unwrap();
}
