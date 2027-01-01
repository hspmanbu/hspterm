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
    let public = public_failure(newer, None);
    assert_eq!(public.to_string(), UPGRADE);
    assert!(
        public.source().is_none(),
        "the public summary carries no inner error"
    );
    // The literal is allowlisted: the FRB boundary keeps it verbatim, both
    // as the prepare summary and as the bare error other RPCs surface.
    assert_eq!(
        crate::public_errors::summary(&public_failure(
            anyhow::Error::new(cloud::SyncError::NewerDataset),
            None
        )),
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
    assert_eq!(public_failure(invalid, None).to_string(), MISMATCH);
    let first_read = anyhow::Error::new(FirstReadMismatch);
    assert_eq!(failure(&first_read, &op), "first_read_decrypt");
    assert_eq!(public_failure(first_read, None).to_string(), MISMATCH);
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

/// A plain `Invalid` at `prepare.accept` (the Windows shape in the field:
/// an acknowledged ledger, pending journal stamps, not a first contact) used
/// to be one unnamed "password or data version mismatch". The rejecting
/// check's reason word and the object as read (size, byte-shape class) now
/// reach the run-log line, and the public summary names the form the user
/// can act on: a wrong password or derivation, an invalid saved password, an
/// unreadable local baseline, an empty or truncated object, a replaced
/// object, or damaged data.
#[test]
fn invalid_reason_reaches_the_run_log_line_and_picks_the_public_summary() {
    let (root, op) = fixture();
    op.at("prepare.accept");
    *op.notes.lock() = Some(cloud::diag::Notes {
        reason: Some("envelope.aead"),
        ledger: Some(true),
        ledger_items: Some(25),
        journal_pending: Some(2),
        first_contact: Some(false),
        object_bytes: Some(3225),
        object_kind: Some("hspsyn01"),
        ..Default::default()
    });
    op.progress(|progress| {
        progress.baseline = Some(cloud::BaselineInfo {
            first_contact: false,
            ledger: true,
            ledger_items: 25,
            journal_pending: Some(2),
        });
        progress.derivation = Some("v2");
    });
    let code = fail(&root, &op, &anyhow::Error::new(cloud::SyncError::Invalid));
    assert_eq!(code, "data");
    let state = root.status.lock();
    let detail = state.detail.as_ref().expect("the failure kept its detail");
    assert_eq!(detail.reason, Some("envelope.aead"));
    let line = detail.line();
    for expected in [
        "stage=prepare.accept",
        "reason=envelope.aead",
        "error=SyncError::Invalid",
        "ledger=present:25",
        "journal_pending=2",
        "first_contact=no",
        "derivation=v2",
        "object=3225bytes/hspsyn01",
    ] {
        assert!(line.contains(expected), "{line} lacks {expected}");
    }
    drop(state);
    // The object class words: an HSPTerm object whole or truncated, nothing,
    // a server's error page, a JSON or text body.
    for (bytes, kind) in [
        (b"HSPSYN01\x00\x00".as_slice(), "truncated"),
        (b"HSPSYN01".as_slice(), "truncated"),
        (b"!".as_slice(), "text"),
        (b"".as_slice(), "empty"),
        (b"<!DOCTYPE html><html><head><title>507 Insufficient Storage</title></head><body></body></html>".as_slice(), "html"),
        (b"  <?xml version=\"1.0\"?><d:error xmlns:d=\"DAV:\">".as_slice(), "html"),
        (b"{\"error\":\"proxy\",\"message\":\"the upstream server closed the connection while reading the response\"}".as_slice(), "json"),
        (b"503 Service Temporarily Unavailable: the server is currently unable to handle the request".as_slice(), "text"),
        ([b"HSPSYN01".as_slice(), &[0u8; 88]].concat().as_slice(), "hspsyn01"),
        (vec![0xffu8; 96].as_slice(), "other"),
    ] {
        assert_eq!(cloud::diag::object_kind(bytes), kind, "{bytes:?}");
    }
    // The public summary by reason, each literal allowlisted verbatim.
    let summary = |reason: Option<&'static str>| {
        let public = public_failure(anyhow::Error::new(cloud::SyncError::Invalid), reason);
        assert!(public.source().is_none());
        let text = public.to_string();
        assert_eq!(crate::public_errors::summary(&public), text);
        text
    };
    for reason in ["envelope.aead", "envelope.legacy_aead"] {
        assert_eq!(
            summary(Some(reason)),
            "无法读取云端配置：同步密码或派生标识与该数据集不一致，未修改本机配置；请核对两端同步密码与地址路径，或用本机配置覆盖云端"
        );
    }
    assert_eq!(
        summary(Some("envelope.password")),
        "本机保存的同步密码无效（为空或过长），未修改本机配置；请重新保存同步目标"
    );
    for reason in ["ledger.collection", "journal.shape", "etag.parse"] {
        assert_eq!(
            summary(Some(reason)),
            "本机同步基线或变更记录无法读取，未修改本机配置；请导出运行日志后排查"
        );
    }
    assert_eq!(
        summary(Some("envelope.short")),
        "云端同步对象为空或不完整（未完成的写入、被截断或服务器返回了错误页），未修改本机配置；可用本机配置覆盖云端"
    );
    for reason in ["envelope.shape", "envelope.header"] {
        assert_eq!(
            summary(Some(reason)),
            "云端地址上的内容不是 HSPTerm 同步对象（已损坏或被其他内容替换），未修改本机配置；可用本机配置覆盖云端"
        );
    }
    for reason in [
        "decode.shape",
        "validate.order",
        "validate.required_unit",
        "merge.equal_stamp",
        "projection.host_keys",
    ] {
        assert_eq!(
            summary(Some(reason)),
            "无法读取云端配置：数据格式损坏或版本不受支持，未修改本机配置"
        );
    }
    assert_eq!(
        summary(None),
        "无法读取云端配置：同步密码不匹配、版本不支持或数据损坏，未修改本机配置"
    );
}
