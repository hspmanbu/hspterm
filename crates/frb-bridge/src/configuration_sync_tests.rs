use super::*;
fn fixture() -> (Arc<Owner>, Arc<Operation>) {
    let (changes, _) = watch::channel(0);
    let op = Arc::new(Operation {
        id: "fixture-operation".into(),
        cancel: CancellationToken::new(),
        gate: Arc::new(Semaphore::new(1)),
        pending: Mutex::new(None),
        started: AtomicBool::new(false),
        attempting_put: AtomicBool::new(false),
        remote_published: AtomicBool::new(false),
        authorization_unknown: AtomicBool::new(false),
        stage: Mutex::new("fixture"),
        error: Mutex::new(None),
        progress: Mutex::new(Progress::default()),
        notes: Mutex::new(None),
        _permit: Arc::new(Semaphore::new(1)).try_acquire_owned().unwrap(),
    });
    let owner = Arc::new(Owner {
        status: Mutex::new(Status {
            owner: "fixture-owner".into(),
            vault_scope: "fixture-scope".into(),
            sequence: 0,
            eligible: true,
            operation: Some(op.id.clone()),
            phase: "reading",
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
        operation: Mutex::new(Some(op.clone())),
        stop: CancellationToken::new(),
        changes,
        initial_versions: Default::default(),
    });
    (owner, op)
}
#[tokio::test]
async fn unresolved_reference_review_cannot_enter_confirm_or_publication() {
    let _serial = super::webdav_tests::serial_guard().await;
    let (root, op) = fixture();
    let id = root.status.lock().owner.clone();
    root.emit(|state| {
        state.phase = "references";
        state.review = Some(Review {
            token: "fixture-reference-review".into(),
            endpoint: "https://fixture.invalid/object".into(),
            collection: "a".repeat(32),
            summary: Default::default(),
            uploads: false,
            references: true,
        });
    });
    assert!(registry().lock().is_none());
    *registry().lock() = Some(root.clone());
    assert!(
        confirm(id.clone(), op.id.clone(), "fixture-reference-review".into())
            .await
            .is_err()
    );
    assert_eq!(root.status.lock().phase, "references");
    assert!(!op.attempting_put.load(Ordering::Acquire));
    assert!(!op.cancel.is_cancelled());
    close(id).await.unwrap();
}
#[tokio::test]
async fn abort_does_not_release_the_rpc_lease_until_a_blocking_worker_really_finishes() {
    let (root, op) = fixture();
    let lease = acquire(&root, &op).unwrap();
    let (release, held) = std::sync::mpsc::channel();
    let worker_lease = lease.clone();
    let worker = tokio::task::spawn_blocking(move || {
        let _lease = worker_lease;
        held.recv_timeout(Duration::from_secs(3)).unwrap();
    });
    drop(lease);
    assert!(op.gate.clone().try_acquire_owned().is_err());
    release.send(()).unwrap();
    worker.await.unwrap();
    assert!(op.gate.clone().try_acquire_owned().is_ok());
}
#[test]
fn late_cancel_after_commit_never_relabels_the_sql_ack_as_failure() {
    let (root, op) = fixture();
    root.operation.lock().take();
    root.emit(|s| {
        s.phase = "committed";
        s.commits = 1;
    });
    finish(&root, &op, "cancelled");
    assert_eq!(root.status.lock().phase, "committed");
    assert_eq!(root.status.lock().commits, 1);
}
#[test]
fn cancelled_put_is_explicitly_unknown_and_never_reports_success() {
    let (root, op) = fixture();
    op.attempting_put.store(true, Ordering::Release);
    op.cancel.cancel();
    finish(&root, &op, "cancelled");
    let state = root.status.lock();
    assert!(state.write_unknown);
    assert_eq!(state.phase, "cancelled");
    assert_eq!(state.commits, 0);
}
#[test]
fn uncertain_refresh_is_distinct_from_configuration_write_and_no_commit_is_fabricated() {
    let (root, op) = fixture();
    op.authorization_unknown.store(true, Ordering::Release);
    op.cancel.cancel();
    finish(&root, &op, "cancelled");
    let state = root.status.lock();
    assert!(state.authorization_unknown);
    assert!(!state.write_unknown);
    assert_eq!(state.commits, 0);
    assert_eq!(state.phase, "cancelled");
}
#[tokio::test]
async fn vault_replacement_keeps_original_worker_discoverable_until_close_drains_it() {
    let _serial = super::webdav_tests::serial_guard().await;
    let (root, op) = fixture();
    let id = root.status.lock().owner.clone();
    let lease = acquire(&root, &op).unwrap();
    assert!(registry().lock().is_none());
    *registry().lock() = Some(root.clone());
    vault_replaced();
    assert!(root.stop.is_cancelled());
    assert!(op.cancel.is_cancelled());
    assert!(owner(&id).is_ok());
    let closing = tokio::spawn(close(id.clone()));
    tokio::task::yield_now().await;
    assert!(!closing.is_finished());
    drop(lease);
    closing.await.unwrap().unwrap();
    assert!(owner(&id).is_err());
    assert!(retiring().lock().is_empty());
}

/// The failure detail is one bounded line of fixed words and counts: the
/// step, the check, the error's own variant, the transport outcome and the
/// diverged units by category (opaque host/group ids only as digests).
#[test]
fn failure_detail_line_names_step_cause_error_transport_and_units() {
    let mut detail = Detail {
        stage: Some("confirm.publish"),
        reason: Some("transport"),
        error: Some("TransportError::WriteUnknown"),
        inner: Some("BackupError::Selection"),
        ..Detail::default()
    };
    detail.diverged = vec![cloud::diag::DivergedUnit {
        kind: "host",
        unit: "h:1a2b3c4d".into(),
        state: cloud::diag::UnitState::LocalOnly,
    }];
    detail.diverged_total = 2;
    detail.diverged_by_kind = vec![("group", 1), ("host", 1)];
    detail.ledger = Some(true);
    detail.ledger_items = Some(12);
    detail.journal_pending = Some(0);
    detail.first_contact = Some(false);
    detail.derivation = Some("v2");
    detail.folds = Some(0);
    detail.reads = Some(1);
    detail.restamped = Some(2);
    detail.http = Some(webdav::RequestDiag {
        method: "PUT",
        status: Some(302),
        etag: webdav::EtagState::NotApplicable,
        failure: Some("status"),
        step: None,
    });
    let line = detail.line();
    for expected in [
        "stage=confirm.publish",
        "reason=transport",
        "error=TransportError::WriteUnknown",
        "inner=BackupError::Selection",
        "diverged=2[group:1,host:1]",
        "units=host:h:1a2b3c4d:local_only",
        "ledger=present:12",
        "journal_pending=0",
        "first_contact=no",
        "derivation=v2",
        "folds=0",
        "reads=1",
        "restamped=2",
        "http=PUT:status=302,etag=n/a,failure=status",
    ] {
        assert!(line.contains(expected), "{line} lacks {expected}");
    }
    assert!(!line.contains("step="), "{line}");
    // A publication without a server ETag names the GET that rejected it.
    let verified = Detail {
        http: Some(webdav::RequestDiag {
            method: "GET",
            status: Some(200),
            etag: webdav::EtagState::Missing,
            failure: Some("mismatch"),
            step: Some("readback"),
        }),
        ..Detail::default()
    };
    assert_eq!(
        verified.line(),
        "http=GET:status=200,etag=missing,failure=mismatch,step=readback"
    );
    // The status JSON carries the same detail under `detail`.
    let json = serde_json::to_value(&detail).unwrap();
    assert_eq!(json["http"]["method"], "PUT");
    assert_eq!(json["diverged"][0]["state"], "local_only");
    // Without a ledger the unit count is reported on its own, and nothing
    // is printed for what a step did not know.
    let bare = Detail {
        ledger: Some(false),
        ..Detail::default()
    };
    assert_eq!(bare.line(), "ledger=none");
    assert_eq!(Detail::default().line(), "");
    // A truncated list still carries the exact count.
    let truncated = Detail {
        diverged_total: 13,
        diverged_by_kind: vec![("host", 13)],
        ..Detail::default()
    };
    assert_eq!(truncated.line(), "diverged=13[host:13]");
}
/// The error name of a failure is a variant or this crate's own static
/// message, never a foreign error's text.
#[test]
fn variant_names_come_from_the_error_enum_or_our_static_messages() {
    let error = anyhow::Error::new(cloud::SyncError::Changed);
    assert_eq!(variant_name(&error), Some("SyncError::Changed"));
    let error = anyhow::Error::new(webdav::TransportError::WriteUnknown);
    assert_eq!(variant_name(&error), Some("TransportError::WriteUnknown"));
    let error = anyhow::Error::new(FirstReadMismatch);
    assert_eq!(variant_name(&error), Some("FirstReadMismatch"));
    let error = anyhow::anyhow!("原同步操作已取消");
    assert_eq!(variant_name(&error), Some("原同步操作已取消"));
    let error = anyhow::Error::new(std::io::Error::other("/private/path"));
    assert_eq!(variant_name(&error), Some("io::Error"));
    let wrapped = error.context("wrapper");
    assert_eq!(variant_name(&wrapped), Some("io::Error"));
}
/// A dataset a NEWER HSPTerm wrote (a unit or record key this version has no
/// entry for) is its own typed failure end to end: the status code, the
/// run-log kind, the variant name and the public summary all name the
/// upgrade — never the password/data-version mismatch that sent users to
/// re-enter a correct password. The plain `Invalid` (wrong password, bad
/// format) keeps its data/first-read classification and summary.
#[test]
fn newer_dataset_is_typed_named_and_summarized_as_an_upgrade_not_a_password_mismatch() {
    const UPGRADE: &str = "云端数据由更新版本的 HSPTerm 写入；请升级本机后再同步";
    const MISMATCH: &str = "无法读取云端配置：同步密码不匹配、版本不支持或数据损坏，未修改本机配置";
    let (root, op) = fixture();
    let newer = anyhow::Error::new(cloud::SyncError::NewerDataset);
    assert_eq!(typed_kind(&newer), Some("sync.newer_dataset"));
    assert_eq!(variant_name(&newer), Some("SyncError::NewerDataset"));
    assert_eq!(failure(&newer, &op), "newer_dataset");
    let public = public_failure(newer);
    assert_eq!(public.to_string(), UPGRADE);
    assert!(
        public.source().is_none(),
        "the public summary carries no inner error"
    );
    // The literal is allowlisted: the FRB boundary keeps it verbatim, both
    // as the prepare summary and as the bare error other RPCs surface.
    assert_eq!(
        crate::public_errors::summary(&public_failure(anyhow::Error::new(
            cloud::SyncError::NewerDataset
        ))),
        UPGRADE
    );
    assert_eq!(
        crate::public_errors::summary(&anyhow::Error::new(cloud::SyncError::NewerDataset)),
        UPGRADE
    );
    // The password path is unchanged: `Invalid` stays the data mismatch with
    // its own public summary, on a first read and after. (Checked before the
    // operation is ended below: `finish` cancels it, and a cancelled operation
    // reports nothing but "cancelled".)
    let invalid = anyhow::Error::new(cloud::SyncError::Invalid);
    assert_eq!(failure(&invalid, &op), "data");
    assert_eq!(typed_kind(&invalid), Some("sync.invalid"));
    assert_eq!(variant_name(&invalid), Some("SyncError::Invalid"));
    assert_eq!(public_failure(invalid).to_string(), MISMATCH);
    let first_read = anyhow::Error::new(FirstReadMismatch);
    assert_eq!(failure(&first_read, &op), "first_read_decrypt");
    assert_eq!(public_failure(first_read).to_string(), MISMATCH);
    // Ending the operation with it: failed, typed, no commit and no unknown
    // cloud write — the user is told to upgrade, not to retry or re-enter.
    fail(
        &root,
        &op,
        &anyhow::Error::new(cloud::SyncError::NewerDataset),
    );
    {
        let state = root.status.lock();
        assert_eq!(state.phase, "failed");
        assert_eq!(state.error, Some("newer_dataset"));
        assert_eq!(state.commits, 0);
        assert!(!state.write_unknown);
        assert!(!state.authorization_unknown);
        assert_eq!(
            state.detail.as_ref().and_then(|d| d.error),
            Some("SyncError::NewerDataset")
        );
    }
}
