use super::*;
use hspterm_ssh_core::{JumpHost, ManagedSession, ProxyConfig, ProxyKind, SessionPhase, Stage};
use tokio::net::{TcpListener, TcpStream};

fn jump_host(server: &Server) -> JumpHost {
    JumpHost {
        address: server.config.address.clone(),
        port: server.config.port,
        username: server.config.username.clone(),
        authentication: server.auth(),
        host_key: server.pinned(),
    }
}

impl Server {
    /// A reinstalled server: stop sshd, generate a fresh host key and restart
    /// on the same port with the same authorized client key. Returns the
    /// fingerprint that was trusted before.
    async fn rotate_host_key(&mut self) -> String {
        let previous = self.fingerprint.clone();
        self.child.kill().unwrap();
        self.child.wait().unwrap();
        let host = self.dir.path().join("host");
        fs::remove_file(&host).unwrap();
        generate_key(&host, "");
        let output = Command::new("ssh-keygen")
            .args(["-l", "-E", "sha256", "-f"])
            .arg(&host)
            .output()
            .unwrap();
        assert!(output.status.success());
        self.fingerprint = String::from_utf8(output.stdout)
            .unwrap()
            .split_whitespace()
            .nth(1)
            .unwrap()
            .to_owned();
        assert_ne!(
            self.fingerprint, previous,
            "the host key must actually change"
        );
        let mut child = Command::new("/usr/sbin/sshd")
            .args(["-D", "-e", "-f"])
            .arg(self.dir.path().join("sshd_config"))
            .stdout(Stdio::null())
            .stderr(Stdio::from(
                fs::File::create(self.dir.path().join("sshd-errors-rotated.log")).unwrap(),
            ))
            .spawn()
            .expect("OpenSSH server required");
        let mut ready = false;
        for _ in 0..100 {
            if child.try_wait().unwrap().is_some() {
                panic!("restarted sshd failed to start; check prerequisites");
            }
            if tokio::net::TcpStream::connect(("127.0.0.1", self.config.port))
                .await
                .is_ok()
            {
                ready = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        if !ready {
            child.kill().unwrap();
            child.wait().unwrap();
            panic!("restarted sshd startup timed out");
        }
        self.child = child;
        previous
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn proxy_jump_and_target_handshake_share_one_total_timeout_and_release_sockets() {
    let jump = Server::start().await;
    let jump_port = jump.config.port;
    let target = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let proxy = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut config = ConnectConfig::new(
        "127.0.0.1".into(),
        target.local_addr().unwrap().port(),
        "not-authenticated".into(),
    );
    config.timeout = Duration::from_secs(3);
    config.jump = Some(jump_host(&jump));
    config.proxy = Some(ProxyConfig {
        kind: ProxyKind::HttpConnect,
        address: "127.0.0.1".into(),
        port: proxy.local_addr().unwrap().port(),
        authentication: None,
    });
    let relay = tokio::spawn(async move {
        let (mut client, _) = proxy.accept().await.unwrap();
        let mut header = Vec::new();
        while !header.ends_with(b"\r\n\r\n") {
            header.push(client.read_u8().await.unwrap());
            assert!(header.len() < 4096);
        }
        assert!(
            header.starts_with(format!("CONNECT 127.0.0.1:{jump_port} HTTP/1.1\r\n").as_bytes())
        );
        // A real elapsed delay at an earlier stage must consume the same budget.
        tokio::time::sleep(Duration::from_secs(1)).await;
        client.write_all(b"HTTP/1.1 200 OK\r\n\r\n").await.unwrap();
        let mut server = TcpStream::connect(("127.0.0.1", jump_port)).await.unwrap();
        let _ = tokio::io::copy_bidirectional(&mut client, &mut server).await;
    });
    let raw_target = tokio::spawn(async move {
        let (mut stream, _) = target.accept().await.unwrap();
        let mut bytes = Vec::new();
        stream.read_to_end(&mut bytes).await.unwrap();
        assert!(bytes.starts_with(b"SSH-"));
    });
    let result = timeout(
        Duration::from_millis(3600),
        SshConnection::test_connection(
            config,
            HostKeyPolicy::Pinned {
                sha256: "never-received-target-key".into(),
            },
            CancellationToken::new(),
        ),
    )
    .await
    .expect("later stages must not reset the three-second total budget");
    assert!(matches!(result, Err(SshError::Timeout(Stage::Handshake))));
    timeout(Duration::from_secs(3), relay)
        .await
        .unwrap()
        .unwrap();
    timeout(Duration::from_secs(3), raw_target)
        .await
        .unwrap()
        .unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn aborting_a_probe_during_nested_target_handshake_releases_jump_and_forwarded_socket() {
    let jump = Server::start().await;
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut config = ConnectConfig::new(
        "127.0.0.1".into(),
        listener.local_addr().unwrap().port(),
        "not-authenticated".into(),
    );
    config.jump = Some(jump_host(&jump));
    let (session, _events) = ManagedSession::new(Size::new(80, 24).unwrap(), 0).unwrap();
    let session = std::sync::Arc::new(session);
    let subject = session.clone();
    let attempt = tokio::spawn(async move {
        subject
            .test_connection(
                config,
                HostKeyPolicy::Pinned {
                    sha256: "never-received-target-key".into(),
                },
            )
            .await
    });
    let (mut socket, _) = timeout(Duration::from_secs(5), listener.accept())
        .await
        .unwrap()
        .unwrap();
    let mut banner = [0; 4];
    timeout(Duration::from_secs(3), socket.read_exact(&mut banner))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&banner, b"SSH-");
    attempt.abort();
    assert!(attempt.await.unwrap_err().is_cancelled());
    let mut rest = Vec::new();
    timeout(Duration::from_secs(3), socket.read_to_end(&mut rest))
        .await
        .unwrap()
        .unwrap();
    timeout(Duration::from_secs(3), async {
        let mut states = session.subscribe();
        while states.borrow_and_update().phase == SessionPhase::Connecting {
            states.changed().await.unwrap();
        }
    })
    .await
    .unwrap();
    assert_eq!(session.status().phase, SessionPhase::Failed);
    session.shutdown();
    timeout(Duration::from_secs(3), session.wait_closed())
        .await
        .unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn independent_jump_and_target_keys_authenticate_before_real_pty_resize_and_sftp() {
    let jump = Server::start().await;
    let target = Server::start().await;
    let (requests, mut receiver) = mpsc::channel(1);
    let mut hop = jump_host(&jump);
    hop.host_key = HostKeyPolicy::ConfirmTagged {
        requests: requests.clone(),
        context: 71,
    };
    let mut config = target.config.clone();
    config.jump = Some(hop);
    let auth = target.auth();
    let attempt = tokio::spawn(async move {
        SshConnection::connect(
            config,
            auth,
            HostKeyPolicy::ConfirmTagged {
                requests,
                context: 93,
            },
            CancellationToken::new(),
        )
        .await
    });
    for (server, context) in [(&jump, 71), (&target, 93)] {
        let request = timeout(Duration::from_secs(5), receiver.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(request.key.address, server.config.address);
        assert_eq!(request.context, Some(context));
        assert_eq!(request.key.port, server.config.port);
        assert_eq!(request.key.sha256, server.fingerprint);
        request.decision.send(true).unwrap();
    }
    let mut ssh = attempt.await.unwrap().unwrap();
    let mut term = Terminal::new(Size::new(80, 24).unwrap(), 100).unwrap();
    ssh.write(b"printf '%s%s\\n' JUMP_ READY\n").await.unwrap();
    until_text(&mut ssh, &mut term, "JUMP_READY").await;
    ssh.resize(110, 31).await.unwrap();
    term.resize(Size::new(110, 31).unwrap()).unwrap();
    ssh.write(b"stty size\n").await.unwrap();
    until_text(&mut ssh, &mut term, "31 110").await;
    let sftp = ssh.open_sftp().await.unwrap();
    let path = target
        .dir
        .path()
        .join("jump 中文.bin")
        .to_str()
        .unwrap()
        .to_owned();
    let payload = vec![193; 256 * 1024 + 29];
    let mut file = sftp.create(&path).await.unwrap();
    file.write_all(&payload).await.unwrap();
    file.close().await.unwrap();
    let mut file = sftp.open(&path).await.unwrap();
    let mut received = Vec::new();
    file.read_to_end(&mut received).await.unwrap();
    file.close().await.unwrap();
    assert_eq!(received, payload);
    sftp.remove_file(path).await.unwrap();
    sftp.close().await.unwrap();
    ssh.close().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn jump_or_target_key_and_authentication_failures_never_try_a_direct_fallback() {
    let jump = Server::start().await;
    let target = Server::start().await;
    for failure in 0..4 {
        let mut hop = jump_host(&jump);
        if failure == 0 {
            hop.host_key = HostKeyPolicy::Pinned {
                sha256: "SHA256:changed-jump".into(),
            };
        }
        if failure == 1 {
            hop.authentication =
                Authentication::Password(Zeroizing::new("synthetic-wrong-jump-password".into()));
        }
        let mut config = target.config.clone();
        config.jump = Some(hop);
        let policy = if failure == 2 {
            HostKeyPolicy::Pinned {
                sha256: "SHA256:changed-target".into(),
            }
        } else {
            target.pinned()
        };
        let auth = if failure == 3 {
            Authentication::Password(Zeroizing::new("synthetic-wrong-target-password".into()))
        } else {
            target.auth()
        };
        let result = SshConnection::connect(config, auth, policy, CancellationToken::new()).await;
        assert!(
            match (failure, &result) {
                (0, Err(SshError::Jump(e))) =>
                    matches!(e.as_ref(), SshError::HostKeyChanged { .. }),
                (1, Err(SshError::Jump(e))) => matches!(e.as_ref(), SshError::Authentication),
                (2, Err(SshError::HostKeyChanged { .. })) | (3, Err(SshError::Authentication)) =>
                    true,
                _ => false,
            },
            "the concrete failing hop must be preserved without fallback"
        );
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reinstalled_target_through_jump_blocks_until_explicit_reconfirmation_and_then_updates_the_route_pin()
 {
    let mut jump = Server::start().await;
    let mut target = Server::start().await;
    let (requests, mut rx) = mpsc::channel(1);
    let mut route = target.config.clone();
    route.jump = Some(jump_host(&jump));
    // 1. First trust through the jump, as a brand-new route is confirmed.
    let attempt = tokio::spawn({
        let route = route.clone();
        let auth = target.auth();
        let channel = requests.clone();
        async move {
            SshConnection::connect(
                route,
                auth,
                HostKeyPolicy::ConfirmTagged {
                    requests: channel,
                    context: 93,
                },
                CancellationToken::new(),
            )
            .await
        }
    });
    let request = timeout(Duration::from_secs(5), rx.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(request.previous, None);
    assert_eq!(request.key.sha256, target.fingerprint);
    assert_eq!(request.key.port, target.config.port);
    request.decision.send(true).unwrap();
    attempt.await.unwrap().unwrap().close().await.unwrap();
    // What the application stored for this route: the target's old key.
    let stored = target.fingerprint.clone();
    // 2. The target is reinstalled: same address, port and authorized client
    //    key, but a brand-new host key.
    let old = target.rotate_host_key().await;
    assert_eq!(old, stored);
    assert_ne!(target.fingerprint, stored);
    // 3. The same route with the stored pin is offered the change with both
    //    fingerprints. Declining keeps the block, and nothing is trusted on
    //    its own: the next attempt asks again exactly the same way.
    for context in [7u64, 8] {
        let attempt = tokio::spawn({
            let route = route.clone();
            let auth = target.auth();
            let channel = requests.clone();
            let pin = stored.clone();
            async move {
                SshConnection::connect(
                    route,
                    auth,
                    HostKeyPolicy::PinnedConfirm {
                        sha256: pin,
                        requests: channel,
                        context,
                    },
                    CancellationToken::new(),
                )
                .await
            }
        });
        let request = timeout(Duration::from_secs(5), rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(request.previous.as_deref(), Some(stored.as_str()));
        assert_eq!(request.key.sha256, target.fingerprint);
        assert_eq!(request.key.address, target.config.address);
        assert_eq!(request.key.port, target.config.port);
        assert_eq!(request.context, Some(context));
        request.decision.send(false).unwrap();
        assert!(
            matches!(
                attempt.await.unwrap(),
                Err(SshError::HostKeyChanged { expected, received })
                    if expected == stored && received == target.fingerprint
            ),
            "a declined change is the same blocked outcome as before"
        );
    }
    // 4. A hard pin can still never be confirmed: no request, immediate block.
    assert!(matches!(
        SshConnection::connect(
            route.clone(),
            target.auth(),
            HostKeyPolicy::Pinned {
                sha256: stored.clone()
            },
            CancellationToken::new()
        )
        .await,
        Err(SshError::HostKeyChanged { .. })
    ));
    assert!(rx.try_recv().is_err());
    // 5. Explicit confirmation continues this very connection; afterwards the
    //    updated pin connects silently and the old pin no longer matches.
    let attempt = tokio::spawn({
        let route = route.clone();
        let auth = target.auth();
        let channel = requests.clone();
        let pin = stored.clone();
        async move {
            SshConnection::connect(
                route,
                auth,
                HostKeyPolicy::PinnedConfirm {
                    sha256: pin,
                    requests: channel,
                    context: 9,
                },
                CancellationToken::new(),
            )
            .await
        }
    });
    let request = timeout(Duration::from_secs(5), rx.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(request.previous.as_deref(), Some(stored.as_str()));
    assert_eq!(request.key.sha256, target.fingerprint);
    request.decision.send(true).unwrap();
    let mut ssh = attempt.await.unwrap().unwrap();
    let mut term = Terminal::new(Size::new(80, 24).unwrap(), 100).unwrap();
    ssh.write(b"printf '%s%s\\\\n' REINSTALLED_ OK\n")
        .await
        .unwrap();
    until_text(&mut ssh, &mut term, "REINSTALLED_OK").await;
    ssh.close().await.unwrap();
    assert!(rx.try_recv().is_err(), "one prompt per connection");
    let mut ssh = SshConnection::connect(
        route.clone(),
        target.auth(),
        HostKeyPolicy::Pinned {
            sha256: target.fingerprint.clone(),
        },
        CancellationToken::new(),
    )
    .await
    .unwrap();
    ssh.close().await.unwrap();
    assert!(matches!(
        SshConnection::connect(
            route,
            target.auth(),
            HostKeyPolicy::Pinned { sha256: stored },
            CancellationToken::new()
        )
        .await,
        Err(SshError::HostKeyChanged { .. })
    ));
    // 6. A direct connection to the reinstalled target follows the same flow.
    let (direct, mut direct_rx) = mpsc::channel(1);
    let attempt = tokio::spawn({
        let config = target.config.clone();
        let auth = target.auth();
        let channel = direct.clone();
        let pin = old.clone();
        async move {
            SshConnection::connect(
                config,
                auth,
                HostKeyPolicy::PinnedConfirm {
                    sha256: pin,
                    requests: channel,
                    context: 11,
                },
                CancellationToken::new(),
            )
            .await
        }
    });
    let request = timeout(Duration::from_secs(5), direct_rx.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(request.previous.as_deref(), Some(old.as_str()));
    assert_eq!(request.key.sha256, target.fingerprint);
    request.decision.send(true).unwrap();
    attempt.await.unwrap().unwrap().close().await.unwrap();
    // 7. A reinstalled jump host is the jump's own changed key: declined it is
    //    reported as the jump failure, accepted the route continues.
    let jump_old = jump.rotate_host_key().await;
    let mut hop = jump_host(&jump);
    hop.host_key = HostKeyPolicy::PinnedConfirm {
        sha256: jump_old.clone(),
        requests: requests.clone(),
        context: 12,
    };
    let mut via = target.config.clone();
    via.jump = Some(hop);
    // The target's key is unchanged here: only the jump's key differs.
    let target_policy = target.pinned();
    let attempt = tokio::spawn({
        let via = via.clone();
        let auth = target.auth();
        let policy = target_policy.clone();
        async move { SshConnection::connect(via, auth, policy, CancellationToken::new()).await }
    });
    let request = timeout(Duration::from_secs(5), rx.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(request.previous.as_deref(), Some(jump_old.as_str()));
    assert_eq!(request.key.sha256, jump.fingerprint);
    assert_eq!(request.key.port, jump.config.port);
    request.decision.send(false).unwrap();
    assert!(matches!(
        attempt.await.unwrap(),
        Err(SshError::Jump(e)) if matches!(e.as_ref(), SshError::HostKeyChanged { .. })
    ));
    let attempt = tokio::spawn({
        let via = via.clone();
        let auth = target.auth();
        let policy = target_policy;
        async move { SshConnection::connect(via, auth, policy, CancellationToken::new()).await }
    });
    let request = timeout(Duration::from_secs(5), rx.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(request.previous.as_deref(), Some(jump_old.as_str()));
    request.decision.send(true).unwrap();
    attempt.await.unwrap().unwrap().close().await.unwrap();
    assert!(
        rx.try_recv().is_err(),
        "the unchanged target key needs no prompt"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn denied_direct_tcpip_does_not_execute_commands_or_bypass_jump() {
    let jump = Server::start_with_forwarding(false).await;
    let target = Server::start().await;
    let mut config = target.config.clone();
    config.jump = Some(jump_host(&jump));
    let result = SshConnection::connect(
        config,
        target.auth(),
        target.pinned(),
        CancellationToken::new(),
    )
    .await;
    assert!(
        matches!(result, Err(SshError::Jump(e)) if matches!(e.as_ref(), SshError::Protocol(_)))
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn one_outer_proxy_routes_to_jump_and_closes_both_transports_on_target_exit() {
    let jump = Server::start().await;
    let target = Server::start().await;
    for kind in [ProxyKind::HttpConnect, ProxyKind::Socks5] {
        // This fixture accepts only CONNECT/direct-to-jump, never the target.
        let virtual_jump = "jump-only-via-proxy.invalid";
        let (proxy, relay) =
            super::openssh_proxy::relay(kind, virtual_jump, jump.config.port).await;
        let mut config = target.config.clone();
        config.proxy = Some(proxy);
        let mut hop = jump_host(&jump);
        hop.address = virtual_jump.into();
        config.jump = Some(hop);
        let mut ssh = SshConnection::connect(
            config,
            target.auth(),
            target.pinned(),
            CancellationToken::new(),
        )
        .await
        .unwrap();
        let mut term = Terminal::new(Size::new(80, 24).unwrap(), 100).unwrap();
        ssh.write(b"printf '%s%s\\n' PROXIED_ JUMP\n")
            .await
            .unwrap();
        until_text(&mut ssh, &mut term, "PROXIED_JUMP").await;
        ssh.close().await.unwrap();
        timeout(Duration::from_secs(3), relay)
            .await
            .unwrap()
            .unwrap();
    }
}
