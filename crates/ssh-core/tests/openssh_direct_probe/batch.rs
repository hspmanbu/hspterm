//! Real two-server direct batches: one streamed exec per group of untouched
//! files, per-file progress, cancellation, refusal fallback, and the folder
//! first-attempt regression. Private source/target servers and disposable
//! app-owned keys only; requires system ssh, rsync and python3.
use super::*;
use hspterm_ssh_core::{
    bandwidth::BandwidthLimiter,
    direct_transfer::{BatchProgress, BatchStatus, DirectBatchEntry, DirectRoute},
    remote_tree::{RemoteBatchLeaf, RemoteTree, RemoteTreeError, StagingPhase},
    tree_transfer::{ConflictDecision, NodeKind, NodeState, TreeOutcome},
};
use std::os::unix::fs::PermissionsExt;

type Pair = (
    Server,
    Server,
    SshConnection,
    SshConnection,
    hspterm_ssh_core::direct_transfer::DirectConnector,
    DirectRoute,
);
/// Source with Agent forwarding opt-in, target, the source's exec counter and a
/// task-scoped route authenticated with the target's disposable credential.
async fn direct_pair() -> Pair {
    let first = Server::start().await;
    let second = Server::start().await;
    let mut source_config = first.config.clone();
    source_config.agent_forwarding = true;
    let source = SshConnection::connect(
        source_config,
        first.auth(),
        first.pinned(),
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let target = second.connect().await;
    let endpoint = target.verified_host_key().clone();
    let counter = source.direct_connector();
    let scoped = counter.with_authentication(second.auth()).await.unwrap();
    let route = DirectRoute::new(
        scoped.clone(),
        endpoint,
        second.config.username.clone(),
        scoped.authentication_epoch(),
        false,
    )
    .unwrap();
    (first, second, source, target, counter, route)
}
fn write(path: &Path, len: usize, seed: u8) -> Vec<u8> {
    let body: Vec<u8> = (0..len)
        .map(|i| ((i as u64 * 31 + seed as u64 * 7) % 251) as u8)
        .collect();
    fs::write(path, &body).unwrap();
    body
}
fn failures(plan: &RemoteTree) -> String {
    plan.nodes
        .iter()
        .enumerate()
        .filter(|(_, n)| matches!(n.state, NodeState::Failed | NodeState::Conflict))
        .map(|(i, n)| {
            format!(
                "{}:{:?}:{:?}:{:?}",
                n.relative, n.state, plan.stages[i], n.error
            )
        })
        .collect::<Vec<_>>()
        .join(" | ")
}
fn assert_published(plan: &RemoteTree, target: &Path) {
    for (index, node) in plan.nodes.iter().enumerate() {
        if node.kind == NodeKind::File {
            assert_eq!(node.state, NodeState::Complete, "{}", node.relative);
            assert_eq!(plan.stages[index], StagingPhase::Published);
            assert!(!Path::new(&plan.staging_path(index).unwrap()).exists());
            assert!(target.join(&node.relative).is_file(), "{}", node.relative);
        }
    }
}

/// Root cause of the "folder fails right after preparation, retry works"
/// report: a batch manifest used to reject directory leaves, and only the
/// explicit retry's rescan discovered the tree. The manifest now expands a
/// folder exactly like scan(), so the very first attempt completes.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn folder_in_a_batch_manifest_transfers_on_the_first_attempt() {
    let (first, second, mut source, mut target, _counter, route) = direct_pair().await;
    let source_dir = first.dir.path().join("folder batch source");
    let target_dir = second.dir.path().join("folder batch target");
    fs::create_dir_all(source_dir.join("folder/sub/deeper")).unwrap();
    let one = write(&source_dir.join("folder/one '$ 中文.txt"), 300 * 1024, 1);
    let two = write(&source_dir.join("folder/sub/two.bin"), 96 * 1024 + 7, 2);
    let three = write(&source_dir.join("folder/sub/deeper/three.bin"), 0, 3);
    let loose = write(&source_dir.join("loose.txt"), 19, 4);
    fs::create_dir(&target_dir).unwrap();
    let a = source.open_sftp().await.unwrap();
    let b = target.open_sftp().await.unwrap();
    let budget = BandwidthLimiter::default();
    let stop = CancellationToken::new();
    let leaves = vec![
        RemoteBatchLeaf {
            source_name: "folder".into(),
            destination_name: "folder".into(),
        },
        RemoteBatchLeaf {
            source_name: "loose.txt".into(),
            destination_name: "loose.txt".into(),
        },
    ];
    let mut plan = RemoteTree::manifest(
        &a,
        &b,
        source_dir.to_str().unwrap().into(),
        target_dir.to_str().unwrap().into(),
        leaves.clone(),
        false,
        "0123456789abcdef0123456789abcdef".into(),
        &stop,
        |_| {},
    )
    .await
    .unwrap();
    // Breadth-first directory + children rows in scan() shape, all pending.
    let shape: Vec<_> = plan
        .nodes
        .iter()
        .map(|n| (n.relative.clone(), n.kind, n.state))
        .collect();
    assert_eq!(
        shape,
        vec![
            ("".into(), NodeKind::Directory, NodeState::Pending),
            ("folder".into(), NodeKind::Directory, NodeState::Pending),
            ("loose.txt".into(), NodeKind::File, NodeState::Pending),
            (
                "folder/one '$ 中文.txt".into(),
                NodeKind::File,
                NodeState::Pending
            ),
            ("folder/sub".into(), NodeKind::Directory, NodeState::Pending),
            (
                "folder/sub/deeper".into(),
                NodeKind::Directory,
                NodeState::Pending
            ),
            (
                "folder/sub/two.bin".into(),
                NodeKind::File,
                NodeState::Pending
            ),
            (
                "folder/sub/deeper/three.bin".into(),
                NodeKind::File,
                NodeState::Pending
            ),
        ]
    );
    // The same directory scanned by the directory-task path must produce the
    // same relative/kind/size rows for the folder.
    let scanned = RemoteTree::scan(
        &a,
        &b,
        source_dir.join("folder").to_str().unwrap().into(),
        target_dir.join("folder").to_str().unwrap().into(),
        false,
        "1123456789abcdef0123456789abcdef".into(),
        &stop,
        |_| {},
    )
    .await
    .unwrap();
    let rows = |p: &RemoteTree, prefix: &str| -> Vec<_> {
        p.nodes
            .iter()
            .skip(1)
            .filter(|n| prefix.is_empty() || n.relative.starts_with(prefix))
            .map(|n| {
                (
                    if prefix.is_empty() {
                        n.relative.clone()
                    } else {
                        n.relative.strip_prefix(prefix).unwrap().to_owned()
                    },
                    n.kind,
                    n.size,
                )
            })
            .collect()
    };
    assert_eq!(rows(&scanned, ""), rows(&plan, "folder/"));
    let mut batches = 0;
    let outcome = plan
        .run_parallel_with_direct(
            &a,
            &b,
            &stop,
            &budget,
            &budget,
            3,
            Some(&route),
            |p, e, active| {
                assert_eq!(e.stats, p.stats());
                p.validate().unwrap();
                if active.len() > 1 {
                    batches += 1;
                }
                Ok(())
            },
        )
        .await
        .unwrap();
    assert_eq!(
        outcome,
        TreeOutcome::Complete,
        "first attempt must not need a retry: {}",
        failures(&plan)
    );
    assert!(
        batches > 0,
        "direct route streams several files in one exec"
    );
    assert_published(&plan, &target_dir);
    assert_eq!(
        fs::read(target_dir.join("folder/one '$ 中文.txt")).unwrap(),
        one
    );
    assert_eq!(
        fs::read(target_dir.join("folder/sub/two.bin")).unwrap(),
        two
    );
    assert_eq!(
        fs::read(target_dir.join("folder/sub/deeper/three.bin")).unwrap(),
        three
    );
    assert_eq!(fs::read(target_dir.join("loose.txt")).unwrap(), loose);
    // Relay-only copy of the same manifest (no direct route) also completes on
    // the first attempt: the fix is in the manifest, not the transport.
    let relay_dir = second.dir.path().join("folder batch relay");
    fs::create_dir(&relay_dir).unwrap();
    let mut relay = RemoteTree::manifest(
        &a,
        &b,
        source_dir.to_str().unwrap().into(),
        relay_dir.to_str().unwrap().into(),
        leaves,
        false,
        "2123456789abcdef0123456789abcdef".into(),
        &stop,
        |_| {},
    )
    .await
    .unwrap();
    assert_eq!(
        relay
            .run_parallel_observed(&a, &b, &stop, &budget, &budget, 3, |_, _, _| Ok(()))
            .await
            .unwrap(),
        TreeOutcome::Complete
    );
    assert_eq!(
        fs::read(relay_dir.join("folder/sub/deeper/three.bin")).unwrap(),
        three
    );
    a.close().await.unwrap();
    b.close().await.unwrap();
    source.close().await.unwrap();
    target.close().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn folder_batch_rejects_renamed_directories_links_and_shared_tree_containment() {
    let server = Server::start().await;
    let mut ssh = server.connect().await;
    let a = ssh.open_sftp().await.unwrap();
    let b = ssh.open_sftp().await.unwrap();
    let source = server.dir.path().join("folder rejection source");
    let target = server.dir.path().join("folder rejection target");
    fs::create_dir_all(source.join("folder")).unwrap();
    write(&source.join("folder/inner.txt"), 10, 1);
    std::os::unix::fs::symlink(source.join("folder"), source.join("link")).unwrap();
    fs::create_dir_all(&target).unwrap();
    let stop = CancellationToken::new();
    let manifest = |leaves: Vec<RemoteBatchLeaf>, same: bool, destination: &Path, id: &str| {
        RemoteTree::manifest(
            &a,
            &b,
            source.to_str().unwrap().into(),
            destination.to_str().unwrap().into(),
            leaves,
            same,
            id.into(),
            &stop,
            |_| {},
        )
    };
    let leaf = |s: &str, d: &str| RemoteBatchLeaf {
        source_name: s.into(),
        destination_name: d.into(),
    };
    // A renamed folder cannot map its children; it fails clearly, nothing else.
    let renamed = manifest(
        vec![leaf("folder", "renamed")],
        true,
        &target,
        "3123456789abcdef0123456789abcdef",
    )
    .await
    .unwrap();
    assert_eq!(renamed.nodes.len(), 2);
    assert_eq!(renamed.nodes[1].kind, NodeKind::Directory);
    assert_eq!(renamed.nodes[1].state, NodeState::Failed);
    assert!(
        renamed.nodes[1]
            .error
            .as_deref()
            .unwrap()
            .contains("只能以原名复制")
    );
    assert!(!target.join("renamed").exists());
    // A symlinked folder is never followed or expanded.
    let link = manifest(
        vec![leaf("link", "link")],
        true,
        &target,
        "4123456789abcdef0123456789abcdef",
    )
    .await
    .unwrap();
    assert_eq!(link.nodes.len(), 2);
    assert_eq!(link.nodes[1].state, NodeState::Failed);
    assert!(
        link.nodes[1]
            .error
            .as_deref()
            .unwrap()
            .contains("不跟随符号链接")
    );
    // Same server: a destination inside the expanded folder reads its own
    // output tree; rejected before any write, like scan().
    for destination in [source.join("folder"), source.join("folder/inner")] {
        assert!(matches!(
            manifest(
                vec![leaf("folder", "folder")],
                true,
                &destination,
                "5123456789abcdef0123456789abcdef"
            )
            .await,
            Err(RemoteTreeError::InvalidPlan)
        ));
        assert!(!destination.join("folder").exists());
    }
    // Different servers: no shared filesystem assumption, the folder copies.
    let mut remote = manifest(
        vec![leaf("folder", "folder")],
        false,
        &target,
        "6123456789abcdef0123456789abcdef",
    )
    .await
    .unwrap();
    assert_eq!(
        remote
            .run_parallel_observed(
                &a,
                &b,
                &stop,
                &BandwidthLimiter::default(),
                &BandwidthLimiter::default(),
                3,
                |_, _, _| Ok(())
            )
            .await
            .unwrap(),
        TreeOutcome::Complete
    );
    assert!(target.join("folder/inner.txt").is_file());
    a.close().await.unwrap();
    b.close().await.unwrap();
    ssh.close().await.unwrap();
}

/// Batch mode: one exec streams every untouched file of a group. The old
/// per-file path paid one exec, one SSH handshake and one rsync start per
/// file; the timings below are printed for the report, not asserted.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn direct_batch_streams_many_files_in_one_exec_and_reports_each_file() {
    let (first, second, mut source, mut target, counter, route) = direct_pair().await;
    let source_dir = first.dir.path().join("batch source");
    let target_dir = second.dir.path().join("batch target");
    fs::create_dir_all(&source_dir).unwrap();
    fs::create_dir_all(&target_dir).unwrap();
    let sizes = [
        0usize,
        1,
        17,
        4 * 1024,
        64 * 1024,
        100 * 1024 + 1,
        256 * 1024,
        300 * 1024,
        512 * 1024,
        700 * 1024,
        1024 * 1024,
        1536 * 1024 + 3,
    ];
    let mut bodies = Vec::new();
    for (i, size) in sizes.iter().enumerate() {
        bodies.push(write(
            &source_dir.join(format!("file-{i:02} 中文.bin")),
            *size,
            i as u8,
        ));
    }
    let a = source.open_sftp().await.unwrap();
    let b = target.open_sftp().await.unwrap();
    let budget = BandwidthLimiter::default();
    let stop = CancellationToken::new();
    let mut plan = RemoteTree::scan(
        &a,
        &b,
        source_dir.to_str().unwrap().into(),
        target_dir.to_str().unwrap().into(),
        false,
        "7123456789abcdef0123456789abcdef".into(),
        &stop,
        |_| {},
    )
    .await
    .unwrap();
    assert_eq!(
        plan.nodes
            .iter()
            .filter(|n| n.kind == NodeKind::File)
            .count(),
        sizes.len()
    );
    let mut ready_order = Vec::new();
    let mut active_max = 0;
    let started = std::time::Instant::now();
    let outcome = plan
        .run_parallel_with_direct(
            &a,
            &b,
            &stop,
            &budget,
            &budget,
            3,
            Some(&route),
            |p, e, active| {
                assert_eq!(e.stats, p.stats());
                p.validate().unwrap();
                active_max = active_max.max(active.len());
                if p.stages[e.index] == StagingPhase::Ready && e.index > 0 {
                    ready_order.push(p.nodes[e.index].relative.clone());
                }
                Ok(())
            },
        )
        .await
        .unwrap();
    let batched = started.elapsed();
    assert_eq!(outcome, TreeOutcome::Complete);
    assert_eq!(
        counter.exec_count(),
        1,
        "every file of the group shares one exec; no per-file exec remains"
    );
    assert!(
        active_max >= sizes.len(),
        "the whole group is active together"
    );
    assert_eq!(
        ready_order.len(),
        sizes.len(),
        "each file is acknowledged separately"
    );
    assert_published(&plan, &target_dir);
    for (i, body) in bodies.iter().enumerate() {
        assert_eq!(
            &fs::read(target_dir.join(format!("file-{i:02} 中文.bin"))).unwrap(),
            body
        );
    }
    route.wait_idle().await;
    assert!(route.is_idle());
    // Per-file reference (the previous behaviour) on the same servers: one
    // exec + SSH handshake + rsync per file through the single-file API.
    let per_file_dir = second.dir.path().join("batch per file target");
    fs::create_dir_all(&per_file_dir).unwrap();
    let before = counter.exec_count();
    let started = std::time::Instant::now();
    for (i, body) in bodies.iter().enumerate() {
        let staged = per_file_dir.join(format!(
            ".hspterm-copy-0723456789abcdef0123456789abcdef-{i}.part"
        ));
        let nonce = [i as u8; 32];
        route
            .stage(
                source_dir
                    .join(format!("file-{i:02} 中文.bin"))
                    .to_str()
                    .unwrap(),
                staged.to_str().unwrap(),
                body.len() as u64,
                &nonce,
                1,
                &b,
                &stop,
            )
            .await
            .unwrap();
        assert_eq!(fs::read(&staged).unwrap(), *body);
        fs::remove_file(&staged).unwrap();
    }
    let per_file = started.elapsed();
    assert_eq!(counter.exec_count() - before, sizes.len() as u64);
    eprintln!(
        "direct transfer of {} files ({} bytes): batch {} execs in {:?}; per-file {} execs in {:?}",
        sizes.len(),
        bodies.iter().map(|b| b.len()).sum::<usize>(),
        1,
        batched,
        sizes.len(),
        per_file
    );
    a.close().await.unwrap();
    b.close().await.unwrap();
    source.close().await.unwrap();
    target.close().await.unwrap();
}

/// Cancelling mid-batch ends the one exec; the acknowledged file is Ready, the
/// in-progress file keeps its receipt and the untouched ones their markers.
/// Explicit continuation goes through the existing inspect/resume path.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cancelled_batch_keeps_markers_and_resumes_through_inspect() {
    let (first, second, mut source, mut target, counter, route) = direct_pair().await;
    let source_dir = first.dir.path().join("cancel source");
    let target_dir = second.dir.path().join("cancel target");
    fs::create_dir_all(&source_dir).unwrap();
    fs::create_dir_all(&target_dir).unwrap();
    let mut bodies = Vec::new();
    for i in 0..3 {
        bodies.push(write(
            &source_dir.join(format!("big-{i}.bin")),
            6 * 1024 * 1024,
            i as u8,
        ));
    }
    let a = source.open_sftp().await.unwrap();
    let b = target.open_sftp().await.unwrap();
    let budget = BandwidthLimiter::default();
    let stop = CancellationToken::new();
    let mut plan = RemoteTree::scan(
        &a,
        &b,
        source_dir.to_str().unwrap().into(),
        target_dir.to_str().unwrap().into(),
        false,
        "8123456789abcdef0123456789abcdef".into(),
        &stop,
        |_| {},
    )
    .await
    .unwrap();
    let mut saw_direct = false;
    let outcome = plan
        .run_parallel_with_direct(
            &a,
            &b,
            &stop,
            &budget,
            &budget,
            3,
            Some(&route),
            |p, e, _| {
                p.validate().unwrap();
                if matches!(p.stages[e.index], StagingPhase::Direct { .. }) {
                    saw_direct = true;
                }
                // The receiver acknowledged the first file: stop the stream now.
                if p.stages[1] == StagingPhase::Ready {
                    stop.cancel();
                }
                Ok(())
            },
        )
        .await
        .unwrap();
    assert_eq!(outcome, TreeOutcome::Paused);
    assert!(saw_direct);
    assert_eq!(
        counter.exec_count(),
        1,
        "cancellation ends the single batch exec"
    );
    plan.validate().unwrap();
    assert_eq!(plan.stages[1], StagingPhase::Ready);
    for index in 2..=3 {
        assert_eq!(plan.nodes[index].state, NodeState::Pending);
        assert!(
            matches!(plan.stages[index], StagingPhase::Direct { attempt: 1, .. }),
            "unfinished entries keep their Direct claim: {:?}",
            plan.stages[index]
        );
        // Unclaimed markers hold the 32-byte capability; a claimed entry may
        // hold nothing yet. Either way the private file stays for the inspect.
        let staged = plan.staging_path(index).unwrap();
        let attrs = fs::metadata(&staged).unwrap();
        assert!(attrs.is_file());
        assert_eq!(attrs.permissions().mode() & 0o777, 0o600);
    }
    assert!(
        !target_dir.join("big-0.bin").exists(),
        "the acknowledged file publishes only on continuation"
    );
    // Let the killed stream's receiver exit, then continue explicitly.
    tokio::time::sleep(Duration::from_millis(1500)).await;
    let mut outcome = None;
    for _ in 0..3 {
        let resumed = plan
            .run_parallel_with_direct(
                &a,
                &b,
                &CancellationToken::new(),
                &budget,
                &budget,
                3,
                Some(&route),
                |p, _, _| {
                    p.validate().unwrap();
                    Ok(())
                },
            )
            .await
            .unwrap();
        if resumed == TreeOutcome::Complete {
            outcome = Some(resumed);
            break;
        }
        for index in 0..plan.nodes.len() {
            if plan.nodes[index].state == NodeState::Failed {
                plan.retry(index, ConflictDecision::Ask).unwrap();
            }
        }
    }
    assert_eq!(
        outcome,
        Some(TreeOutcome::Complete),
        "inspect/resume finishes the interrupted group"
    );
    assert_published(&plan, &target_dir);
    for (i, body) in bodies.iter().enumerate() {
        assert_eq!(
            &fs::read(target_dir.join(format!("big-{i}.bin"))).unwrap(),
            body
        );
    }
    route.wait_idle().await;
    a.close().await.unwrap();
    b.close().await.unwrap();
    source.close().await.unwrap();
    target.close().await.unwrap();
}

/// A source the sender refuses (changed since the plan) is never streamed: its
/// marker is released and the node fails with a typed reason while the rest of
/// the group completes in the same exec. An explicit retry takes the
/// per-file path once the source is readable again.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn refused_batch_entry_is_released_and_retried_per_file() {
    let (first, second, mut source, mut target, counter, route) = direct_pair().await;
    let source_dir = first.dir.path().join("refused source");
    let target_dir = second.dir.path().join("refused target");
    fs::create_dir_all(&source_dir).unwrap();
    fs::create_dir_all(&target_dir).unwrap();
    let mut bodies = Vec::new();
    for i in 0..4 {
        bodies.push(write(
            &source_dir.join(format!("refused-{i}.bin")),
            200 * 1024 + i,
            i as u8,
        ));
    }
    let a = source.open_sftp().await.unwrap();
    let b = target.open_sftp().await.unwrap();
    let budget = BandwidthLimiter::default();
    let stop = CancellationToken::new();
    let mut plan = RemoteTree::scan(
        &a,
        &b,
        source_dir.to_str().unwrap().into(),
        target_dir.to_str().unwrap().into(),
        false,
        "9123456789abcdef0123456789abcdef".into(),
        &stop,
        |_| {},
    )
    .await
    .unwrap();
    // Replace one source by a directory before the exec: the fixed sender
    // refuses it before any byte leaves; nothing else changes.
    let changed = source_dir.join("refused-1.bin");
    fs::remove_file(&changed).unwrap();
    fs::create_dir(&changed).unwrap();
    let outcome = plan
        .run_parallel_with_direct(
            &a,
            &b,
            &stop,
            &budget,
            &budget,
            3,
            Some(&route),
            |p, _, _| {
                p.validate().unwrap();
                Ok(())
            },
        )
        .await
        .unwrap();
    assert_eq!(outcome, TreeOutcome::Partial);
    assert_eq!(counter.exec_count(), 1, "one exec for the whole group");
    for index in [1, 3, 4] {
        assert_eq!(
            plan.nodes[index].state,
            NodeState::Complete,
            "{}",
            plan.nodes[index].relative
        );
        assert_eq!(plan.stages[index], StagingPhase::Published);
    }
    assert_eq!(plan.nodes[2].state, NodeState::Failed);
    assert_eq!(plan.stages[2], StagingPhase::Intent);
    assert!(
        plan.nodes[2]
            .error
            .as_deref()
            .unwrap()
            .contains("批量直传前已改变")
    );
    assert!(
        !Path::new(&plan.staging_path(2).unwrap()).exists(),
        "untouched marker released"
    );
    assert!(!target_dir.join("refused-1.bin").exists());
    for (i, body) in bodies.iter().enumerate() {
        if i != 1 {
            assert_eq!(
                &fs::read(target_dir.join(format!("refused-{i}.bin"))).unwrap(),
                body
            );
        }
    }
    // Restore the source: the retry streams that one file through the
    // unchanged single-file path.
    fs::remove_dir(&changed).unwrap();
    fs::write(&changed, &bodies[1]).unwrap();
    plan.retry(2, ConflictDecision::Ask).unwrap();
    assert_eq!(
        plan.run_parallel_with_direct(
            &a,
            &b,
            &stop,
            &budget,
            &budget,
            3,
            Some(&route),
            |p, _, _| {
                p.validate().unwrap();
                Ok(())
            }
        )
        .await
        .unwrap(),
        TreeOutcome::Complete
    );
    assert_eq!(
        counter.exec_count(),
        2,
        "one batch exec plus one single-file exec"
    );
    assert_eq!(
        fs::read(target_dir.join("refused-1.bin")).unwrap(),
        bodies[1]
    );
    a.close().await.unwrap();
    b.close().await.unwrap();
    source.close().await.unwrap();
    target.close().await.unwrap();
}

/// The fixed batch sender classifies an impossible request as unsupported
/// before opening SSH; nothing is sent, the markers stay unclaimed and the
/// receipt inspect path still sees them untouched.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unsupported_batch_sends_nothing_and_leaves_markers_unclaimed() {
    let (first, second, mut source, mut target, counter, route) = direct_pair().await;
    let target_dir = second.dir.path().join("unsupported target");
    fs::create_dir_all(&target_dir).unwrap();
    let source_dir = first.dir.path().join("unsupported source");
    fs::create_dir_all(&source_dir).unwrap();
    let body = write(&source_dir.join("entry.bin"), 4096, 9);
    let alias = first.dir.path().join("alias");
    std::os::unix::fs::symlink(&source_dir, &alias).unwrap();
    let a = source.open_sftp().await.unwrap();
    let b = target.open_sftp().await.unwrap();
    let nonce = [5u8; 32];
    let staged = target_dir.join(".hspterm-copy-a123456789abcdef0123456789abcdef-0.part");
    route
        .create_marker(
            staged.to_str().unwrap(),
            &nonce,
            &b,
            &CancellationToken::new(),
        )
        .await
        .unwrap();
    // The parent reached through a link is not canonical: refused locally.
    let linked = alias.join("entry.bin");
    let entry = DirectBatchEntry {
        source: linked.to_str().unwrap(),
        staged: staged.to_str().unwrap(),
        bytes: body.len() as u64,
        nonce: &nonce,
    };
    let mut events = 0;
    let reply = route
        .stage_batch(
            &[entry],
            &CancellationToken::new(),
            async |_event: BatchProgress| {
                events += 1;
            },
        )
        .await
        .unwrap();
    assert_eq!(reply.status, BatchStatus::Unsupported);
    assert_eq!(events, 0);
    assert_eq!(counter.exec_count(), 1);
    let attrs = fs::metadata(&staged).unwrap();
    assert_eq!(attrs.len(), 32);
    assert_eq!(fs::read(&staged).unwrap(), nonce);
    assert_eq!(
        route
            .inspect(
                staged.to_str().unwrap(),
                body.len() as u64,
                &nonce,
                &CancellationToken::new()
            )
            .await
            .unwrap()
            .status,
        hspterm_ssh_core::direct_transfer::ReceiptStatus::Unclaimed
    );
    // The slot and authentication stay usable: a single-file stage after the
    // refused batch still streams through the same route.
    let second_staged = target_dir.join(".hspterm-copy-a123456789abcdef0123456789abcdef-1.part");
    route
        .stage(
            source_dir.join("entry.bin").to_str().unwrap(),
            second_staged.to_str().unwrap(),
            body.len() as u64,
            &nonce,
            1,
            &b,
            &CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(fs::read(&second_staged).unwrap(), body);
    // refused batch exec, read-only inspect, single-file exec
    assert_eq!(counter.exec_count(), 3);
    a.close().await.unwrap();
    b.close().await.unwrap();
    source.close().await.unwrap();
    target.close().await.unwrap();
}
