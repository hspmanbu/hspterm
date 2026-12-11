use super::*;
use crate::bookmarks::{Bookmark, BookmarkRepository};
use crate::ssh_proxy::{ProxyKind, ProxySettings};
fn bookmark(v: &mut Vault, host: &str, path: &str) -> Bookmark {
    BookmarkRepository::new(v)
        .save(Bookmark {
            id: String::new(),
            name: path.into(),
            path: path.into(),
            host_id: Some(host.into()),
        })
        .unwrap()
}
#[test]
fn independent_same_endpoint_adopts_cloud_settings_preserves_local_id_and_all_bookmarks() {
    let now = journal::now_millis().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "identity-a.vault");
    let mut b = vault(dir.path(), "identity-b.vault");
    let cloud = host(&mut a, "Cloud title");
    let local = host(&mut b, "Old local title");
    bookmark(&mut a, &cloud.id, "/cloud");
    bookmark(&mut b, &local.id, "/local");
    for (vault, path) in [(&mut a, "/global-cloud"), (&mut b, "/global-local")] {
        BookmarkRepository::new(vault)
            .save(Bookmark {
                id: String::new(),
                name: path.into(),
                path: path.into(),
                host_id: None,
            })
            .unwrap();
    }
    journal::enable(&mut b).unwrap();
    let ba = Baseline::load(&a, COLLECTION, now).unwrap();
    let bb = Baseline::load(&b, COLLECTION, now).unwrap();
    let pa = ba.capture_local(&a, now).unwrap();
    let pb = bb.capture_local(&b, now + 1).unwrap();
    let mut exchange = Exchange::new(&pb, bb.document());
    let step = exchange
        .accept_read(
            RemoteRead::Present {
                etag: EntityTag::parse("\"source\"").unwrap(),
                ciphertext: pa.document().encrypt(b"synthetic-sync", now).unwrap(),
            },
            b"synthetic-sync",
            now + 2,
            false,
        )
        .unwrap();
    assert!(step.summary().diverged.is_empty());
    let ExchangeStep::Upload(upload) = step else {
        panic!("new local bookmark must publish");
    };
    let ack = upload.acknowledge(EntityTag::parse("\"merged\"").unwrap());
    bb.prepare_acknowledged(&b, &pb, &ack, now + 3)
        .unwrap()
        .commit(&mut b)
        .unwrap();
    let hosts = Repository::new(&mut b).list().unwrap();
    assert_eq!(hosts.len(), 1);
    assert_eq!(
        hosts[0].id, local.id,
        "active local session identity must stay stable"
    );
    assert_eq!(hosts[0].name, "Cloud title");
    let bookmarks = BookmarkRepository::new(&mut b).list(&local.id).unwrap();
    assert_eq!(bookmarks.len(), 4);
    assert_eq!(bookmarks.iter().filter(|b| b.host_id.is_none()).count(), 2);
    assert!(
        bookmarks
            .iter()
            .all(|b| b.host_id.is_none() || b.host_id.as_ref() == Some(&local.id))
    );
    let baseline = Baseline::load(&b, COLLECTION, now + 4).unwrap();
    let proposal = baseline.capture_local(&b, now + 5).unwrap();
    assert!(
        encoded(proposal.document()).as_slice() == encoded(baseline.document()).as_slice(),
        "local aliases must not cause a perpetual resync"
    );
    let mut renamed = Repository::new(&mut b).host(&local.id).unwrap().unwrap();
    renamed.note = "later local edit".into();
    Repository::new(&mut b).save(renamed, None).unwrap();
    assert!(
        baseline.capture_local(&b, now + 6).is_ok(),
        "mutation journal must use canonical cloud IDs"
    );
}

#[test]
fn partially_overlapping_hosts_ignore_routes_but_distinguish_endpoint_ports() {
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "proxy-cloud.vault");
    let mut b = vault(dir.path(), "proxy-local.vault");
    let proxy = |address: &str, port| ProxySettings {
        enabled: true,
        kind: ProxyKind::Socks5,
        address: address.into(),
        port,
        authenticate: false,
    };
    let mut cloud = host(&mut a, "Cloud shared");
    cloud.proxy = Some(proxy("[2001:db8::42]", 1080));
    Repository::new(&mut a).save(cloud.clone(), None).unwrap();
    let mut cloud_only = host(&mut a, "Cloud only");
    cloud_only.address = "other-sync-fixture.invalid".into();
    Repository::new(&mut a).save(cloud_only, None).unwrap();

    let mut local = host(&mut b, "Local shared");
    let empty = Document::empty(COLLECTION).unwrap();
    let remote = empty.capture(&a, ACTOR_A, NOW).unwrap();
    for (port, same_endpoint) in [(22, true), (2222, false)] {
        local.port = port;
        local.proxy = Some(proxy("different-proxy.invalid", 1081));
        Repository::new(&mut b).save(local.clone(), None).unwrap();
        let mut proposal = empty.capture(&b, ACTOR_B, NOW + 1).unwrap();
        proposal
            .align_hosts(&mut empty.clone(), &mut remote.clone())
            .unwrap();
        let local_ids: Vec<_> = proposal
            .items
            .iter()
            .filter(|i| crate::repository::valid_id(&i.id, "host"))
            .map(|i| &i.id)
            .collect();
        assert_eq!(
            local_ids,
            [if same_endpoint { &cloud.id } else { &local.id }]
        );
    }
}

#[test]
fn bookmark_three_way_merge_keeps_independent_additions_and_propagates_removals() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "bookmarks.vault");
    let h = host(&mut v, "Bookmarks");
    let original = bookmark(&mut v, &h.id, "/old");
    let base = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    let original_raw = v.get("sftp-bookmarks-v1").unwrap().unwrap();
    BookmarkRepository::new(&mut v)
        .remove(&original.id)
        .unwrap();
    bookmark(&mut v, &h.id, "/left");
    let left = base.capture(&v, ACTOR_A, NOW + 1).unwrap();
    v.put("sftp-bookmarks-v1", &original_raw).unwrap();
    bookmark(&mut v, &h.id, "/right");
    let right = base.capture(&v, ACTOR_B, NOW + 2).unwrap();
    let (merged, summary) = left.merge(&base, &right, NOW + 3).unwrap();
    assert!(summary.diverged.is_empty());
    let item = merged
        .items
        .iter()
        .find(|i| i.id == "sftp-bookmarks-v1")
        .unwrap();
    let raw = &item.value.as_ref().unwrap().records["sftp-bookmarks-v1"];
    let data: serde_json::Value = serde_json::from_slice(raw).unwrap();
    let paths = data["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|b| b["path"].as_str().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(paths.len(), 2);
    assert!(paths.contains(&"/left") && paths.contains(&"/right"));
    assert!(!paths.contains(&"/old"));
}
#[test]
fn cloud_retains_exactly_three_prior_revisions_and_restoration_snapshots_the_head() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "snapshots.vault");
    let h = host(&mut v, "Snapshot fixture");
    let mut doc = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    for revision in 1..=5 {
        let mut host = Repository::new(&mut v).host(&h.id).unwrap().unwrap();
        host.note = format!("revision {revision}");
        Repository::new(&mut v).save(host, None).unwrap();
        let mut next = doc.capture(&v, ACTOR_A, NOW + revision).unwrap();
        next.retain_previous(&doc, NOW + revision).unwrap();
        doc = next;
    }
    assert_eq!(doc.snapshots().len(), 3);
    let snapshot = doc.snapshots()[0].id.clone();
    let b = Baseline::load(&v, COLLECTION, NOW + 10).unwrap();
    let p = b.capture_local(&v, NOW + 10).unwrap();
    let mut e = Exchange::new(&p, b.document());
    e.accept_read(
        RemoteRead::Present {
            etag: EntityTag::parse("\"head\"").unwrap(),
            ciphertext: doc.encrypt(b"synthetic-history", NOW + 10).unwrap(),
        },
        b"synthetic-history",
        NOW + 10,
        false,
    )
    .unwrap();
    let ExchangeStep::Upload(upload) = e
        .restore_snapshot(&snapshot, b"synthetic-history", NOW + 11)
        .unwrap()
    else {
        panic!("rollback requires a new conditional upload");
    };
    let restored = Document::decrypt(
        upload.ciphertext(),
        b"synthetic-history",
        COLLECTION,
        NOW + 11,
    )
    .unwrap();
    assert_eq!(restored.snapshots().len(), 3);
    let row = restored.items.iter().find(|i| i.id == h.id).unwrap();
    let host: HostRecord =
        serde_json::from_slice(&row.value.as_ref().unwrap().records[&h.id]).unwrap();
    assert_eq!(host.note, "revision 4");
    assert_ne!(
        restored.snapshots()[0].id,
        snapshot,
        "previous current version must be recoverable too"
    );
    let mut tampered: serde_json::Value = serde_json::from_slice(&encoded(&doc)).unwrap();
    tampered["snapshots"][0]["id"] = serde_json::Value::String("0".repeat(64));
    assert!(
        Document::decode(
            &serde_json::to_vec(&tampered).unwrap(),
            COLLECTION,
            NOW + 11
        )
        .is_err()
    );
}

#[test]
fn over_budget_revision_history_prunes_oldest_revisions_instead_of_failing() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "budget.vault");
    // ~4.5MiB of bundle payload. The wire form encodes record bytes as JSON
    // numbers (~4 chars per byte here), so the live catalog plus three prior
    // revisions exceeds the 64MiB plain budget even though the catalog alone
    // is far inside every per-record and MAX_BODY limit.
    let fat = "u".repeat(1_500_000);
    let mut hosts = Vec::new();
    for index in 0..3 {
        hosts.push(
            Repository::new(&mut v)
                .save(
                    HostRecord::new(
                        format!("Budget fixture {index}"),
                        "budget-fixture.invalid".into(),
                        "fixture".into(),
                        AuthMethod::Password,
                    ),
                    Some(Credential {
                        secret: fat.clone(),
                        passphrase: None,
                    }),
                )
                .unwrap(),
        );
    }
    let mut doc = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    for revision in 1..=3u64 {
        let mut edited = Repository::new(&mut v).host(&hosts[0].id).unwrap().unwrap();
        edited.note = format!("revision {revision}");
        Repository::new(&mut v).save(edited, None).unwrap();
        let mut next = doc.capture(&v, ACTOR_A, NOW + revision).unwrap();
        next.retain_previous(&doc, NOW + revision).unwrap();
        doc = next;
    }
    // Three retained revisions would quadruple the payload past MAX_PLAIN;
    // the oldest is dropped first so the live catalog still encodes.
    assert_eq!(doc.snapshots().len(), 2);
    assert_eq!(doc.snapshots()[0].unix_ms, NOW + 3);
    assert_eq!(doc.snapshots()[1].unix_ms, NOW + 2);
    assert!(doc.encode(NOW + 10).is_ok());
    // The recovered document still drives a full exchange: adopting it, then
    // merging a further local edit, publishes a trimmed revision set instead
    // of returning the permanent SyncError::Capacity of the old behavior.
    let baseline = Baseline::load(&v, COLLECTION, NOW + 10).unwrap();
    let proposal = baseline.capture_local(&v, NOW + 11).unwrap();
    apply(&mut v, &baseline, &proposal, &doc);
    let mut edited = Repository::new(&mut v).host(&hosts[0].id).unwrap().unwrap();
    edited.note = "revision 4".into();
    Repository::new(&mut v).save(edited, None).unwrap();
    let baseline = Baseline::load(&v, COLLECTION, NOW + 12).unwrap();
    let proposal = baseline.capture_local(&v, NOW + 13).unwrap();
    let mut exchange = Exchange::new(&proposal, baseline.document());
    let step = exchange
        .accept_read(
            RemoteRead::Present {
                etag: EntityTag::parse("\"budget-head\"").unwrap(),
                ciphertext: doc.encrypt(b"synthetic-sync", NOW + 3).unwrap(),
            },
            b"synthetic-sync",
            NOW + 14,
            false,
        )
        .unwrap();
    let ExchangeStep::Upload(upload) = step else {
        panic!("an over-budget revision set must still publish live data")
    };
    assert!(matches!(upload.condition(), PublicationCondition::Match(_)));
    let published =
        Document::decrypt(upload.ciphertext(), b"synthetic-sync", COLLECTION, NOW + 14).unwrap();
    assert_eq!(published.snapshots().len(), 2);
    let row = published
        .items
        .iter()
        .find(|i| i.id == hosts[0].id)
        .unwrap();
    let host: HostRecord =
        serde_json::from_slice(&row.value.as_ref().unwrap().records[&hosts[0].id]).unwrap();
    assert_eq!(host.note, "revision 4");
}

#[test]
fn revision_trim_drops_oldest_first_and_never_touches_live_items() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "trim.vault");
    let h = host(&mut v, "Trim fixture");
    let mut doc = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    for revision in 1..=3u64 {
        let mut edited = Repository::new(&mut v).host(&h.id).unwrap().unwrap();
        edited.note = format!("trim {revision}");
        Repository::new(&mut v).save(edited, None).unwrap();
        let mut next = doc.capture(&v, ACTOR_A, NOW + revision).unwrap();
        next.retain_previous(&doc, NOW + revision).unwrap();
        doc = next;
    }
    assert_eq!(doc.snapshots().len(), 3);
    let plain = serde_json::to_vec(&doc.serializable()).unwrap().len();
    let items_only = {
        let mut bare = doc.clone();
        bare.snapshots.clear();
        serde_json::to_vec(&bare.serializable()).unwrap().len()
    };
    // Comfortably within budget: nothing is trimmed.
    let mut kept = doc.clone();
    kept.trim_revisions_within(plain);
    assert_eq!(kept.snapshots().len(), 3);
    // One byte over budget: only the oldest revision is dropped, and the
    // newest is retained first.
    let mut partial = doc.clone();
    partial.trim_revisions_within(plain - 1);
    assert_eq!(partial.snapshots().len(), 2);
    assert_eq!(partial.snapshots()[0].unix_ms, NOW + 3);
    assert_eq!(partial.snapshots()[1].unix_ms, NOW + 2);
    // Items alone over budget: every revision is dropped, never live items.
    let mut floor = doc.clone();
    floor.trim_revisions_within(items_only - 1);
    assert!(floor.snapshots().is_empty());
    assert_eq!(floor.items.len(), doc.items.len());
    assert!(floor.encode(NOW + 100).is_ok());
}

#[test]
fn stale_identity_aliases_are_pruned_while_history_bound_aliases_survive() {
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "alias-cloud.vault");
    let mut b = vault(dir.path(), "alias-local.vault");
    let cloud = host(&mut a, "Cloud fixture");
    let local = host(&mut b, "Local duplicate");
    // A recorded command keeps the local host's history section alive.
    HistoryRepository::new(&mut b)
        .record_qualified(&local.id, "git status")
        .unwrap();
    let stored = format!("{{\"{}\":\"{}\"}}", local.id, cloud.id);
    b.put(super::reconciliation::IDENTITIES, stored.as_bytes())
        .unwrap();
    let localize = |vault: &Vault, cloud: &Vault| {
        let mut remote = projection::Projection::capture(cloud).unwrap();
        let local =
            projection::Projection::from_snapshot(&Snapshot::capture(vault).unwrap()).unwrap();
        let (_, aliases) = remote.localize(vault, &local).unwrap();
        serde_json::from_slice::<std::collections::BTreeMap<String, String>>(aliases.as_slice())
            .unwrap()
    };
    // The local host was removed, but its history section still exists: the
    // alias must survive so that section keeps remapping to the cloud ID.
    Repository::new(&mut b)
        .delete(std::slice::from_ref(&local.id))
        .unwrap();
    let map = localize(&b, &a);
    assert_eq!(
        map.get(&local.id).map(String::as_str),
        Some(cloud.id.as_str())
    );
    // Once the history section is gone the alias is stale and must be pruned,
    // so the reconciliation map cannot grow without bound.
    HistoryRepository::new(&mut b).clear(None).unwrap();
    assert!(localize(&b, &a).is_empty());
}

#[test]
fn fresh_installation_adopts_the_cloud_wholesale_without_a_direction_question() {
    let now = journal::now_millis().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "desktop.vault");
    let mut b = vault(dir.path(), "fresh-install.vault");
    let mut c = vault(dir.path(), "fresh-with-bookmark.vault");
    let cloud_host = host(&mut a, "Cloud title");
    Repository::new(&mut a)
        .rename_group("group-default", "生产环境".into())
        .unwrap();
    // A fresh installation still writes its default group, catalog order and
    // whatever preference the user touched before enabling sync.
    let appearance = crate::appearance::load(&b).unwrap();
    crate::appearance::save(
        &mut b,
        &appearance.vault_scope,
        &appearance.revision,
        crate::appearance::Theme::Light,
    )
    .unwrap();
    journal::enable(&mut b).unwrap();
    // ... and a bookmark is user content, so that device is not pristine.
    let local_host = host(&mut c, "Local title");
    bookmark(&mut c, &local_host.id, "/kept");
    journal::enable(&mut c).unwrap();
    let ba = Baseline::load(&a, COLLECTION, now).unwrap();
    let bb = Baseline::load(&b, COLLECTION, now).unwrap();
    let bc = Baseline::load(&c, COLLECTION, now).unwrap();
    let pa = ba.capture_local(&a, now).unwrap();
    let pb = bb.capture_local(&b, now).unwrap();
    let pc = bc.capture_local(&c, now).unwrap();
    let read = |document: &Document| RemoteRead::Present {
        etag: EntityTag::parse("\"cloud\"").unwrap(),
        ciphertext: document.encrypt(b"synthetic-sync", now).unwrap(),
    };
    let mut exchange = Exchange::new(&pb, bb.document());
    let step = exchange
        .accept_read(read(pa.document()), b"synthetic-sync", now + 1, false)
        .unwrap();
    // No "modified on both sides", nothing to publish, and the review still
    // reports the adopted units relative to the device's own prior state.
    assert!(step.summary().diverged.is_empty());
    assert!(matches!(step, ExchangeStep::AlreadyCurrent(_)));
    assert!(step.summary().incoming_winners >= 2);
    let ExchangeStep::AlreadyCurrent(ack) = step else {
        panic!("adoption publishes nothing");
    };
    bb.prepare_acknowledged(&b, &pb, &ack, now + 2)
        .unwrap()
        .commit(&mut b)
        .unwrap();
    let hosts = Repository::new(&mut b).list().unwrap();
    assert_eq!(hosts.len(), 1);
    assert_eq!(hosts[0].id, cloud_host.id);
    assert!(
        crate::appearance::load(&b).unwrap().theme == crate::appearance::Theme::Dark,
        "the cloud configuration is adopted as a whole"
    );
    // The device WITH a bookmark of its own is still asked.
    let mut exchange = Exchange::new(&pc, bc.document());
    let step = exchange
        .accept_read(read(pa.document()), b"synthetic-sync", now + 1, false)
        .unwrap();
    assert!(!step.summary().diverged.is_empty());
}

#[test]
fn remembered_direction_is_tied_to_its_dataset_and_source_and_retired_by_the_apply() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "direction.vault");
    let h = host(&mut v, "Direction fixture");
    journal::enable(&mut v).unwrap();
    let baseline = Baseline::load(&v, COLLECTION, NOW).unwrap();
    let proposal = baseline.capture_local(&v, NOW + 1).unwrap();
    assert!(!journal::direction_present(&v).unwrap());
    journal::remember_direction(
        &mut v,
        COLLECTION,
        Divergence::PreferRemote,
        proposal.source_revision(),
    )
    .unwrap();
    assert!(matches!(
        journal::remembered_direction(&v, COLLECTION, proposal.source_revision()).unwrap(),
        Some(Divergence::PreferRemote)
    ));
    // Another dataset, or another local source, has no remembered answer.
    assert!(
        journal::remembered_direction(&v, &"f".repeat(32), proposal.source_revision())
            .unwrap()
            .is_none()
    );
    assert!(
        journal::remembered_direction(&v, COLLECTION, "another-source")
            .unwrap()
            .is_none()
    );
    // Remembering the answer is sync-owned bookkeeping, not a local edit: the
    // frozen source of the running exchange stays valid.
    baseline.ensure_current(&v, &proposal, NOW + 2).unwrap();
    apply(&mut v, &baseline, &proposal, proposal.document());
    assert!(
        !journal::direction_present(&v).unwrap(),
        "the commit that applies the chosen configuration retires the choice"
    );
    assert!(Repository::new(&mut v).host(&h.id).unwrap().is_some());
}

#[test]
fn sync_owned_bookkeeping_churn_is_not_a_source_change() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "bookkeeping.vault");
    let h = host(&mut v, "Bookkeeping fixture");
    journal::enable(&mut v).unwrap();
    let baseline = Baseline::load(&v, COLLECTION, NOW).unwrap();
    let proposal = baseline.capture_local(&v, NOW + 1).unwrap();
    // The journal row is rewritten with a fresh clock and pending set for the
    // SAME actor, exactly like sync-owned bookkeeping churn landing between
    // the capture and the source re-check. No configuration record changed,
    // so the frozen source comparison must still accept the proposal.
    let restamped = journal::rebase_record(&v, None, NOW + 5).unwrap();
    v.put(journal::RECORD, &restamped).unwrap();
    baseline.ensure_current(&v, &proposal, NOW + 6).unwrap();
    // A real local edit still breaks the frozen source revision: relaxing the
    // journal comparison only removed self-excitation, not edit detection.
    let saved = Repository::new(&mut v).host(&h.id).unwrap().unwrap();
    let mut edited = saved.clone();
    edited.name = "Real user edit".into();
    Repository::new(&mut v).save(edited, None).unwrap();
    assert!(matches!(
        baseline.ensure_current(&v, &proposal, NOW + 7),
        Err(SyncError::Changed)
    ));
}

#[test]
fn drive_account_rotation_keeps_the_source_binding_replacement_breaks_it() {
    fn account(refresh: &str, authorization: &str) -> Bytes {
        Arc::new(Zeroizing::new(
            serde_json::to_vec(&serde_json::json!({
                "version": 1,
                "authorization_id": authorization,
                "client_id": "fixture.apps.googleusercontent.com",
                "client_secret": "synthetic-secret",
                "refresh_token": refresh,
            }))
            .unwrap(),
        ))
    }
    let base = settings::Checkpoint {
        config: None,
        secret: None,
        drive_account: Some(Some(account("token-1", ACTOR_A))),
    };
    // A refresh-token rotation rewrites the account row without changing the
    // bound authorization: that sync-managed write is not a source change.
    let rotated = settings::Checkpoint {
        config: None,
        secret: None,
        drive_account: Some(Some(account("token-2", ACTOR_A))),
    };
    assert!(base.same_binding(&rotated));
    assert!(rotated.same_binding(&base));
    // A different authorization, a missing account row, or a changed target
    // row is a real change and must still fail the source comparison.
    let replaced = settings::Checkpoint {
        config: None,
        secret: None,
        drive_account: Some(Some(account("token-1", ACTOR_B))),
    };
    assert!(!base.same_binding(&replaced));
    let removed = settings::Checkpoint {
        config: None,
        secret: None,
        drive_account: Some(None),
    };
    assert!(!base.same_binding(&removed));
    let retargeted = settings::Checkpoint {
        config: Some(Arc::new(Zeroizing::new(
            b"local-cloud-sync-target".to_vec(),
        ))),
        secret: None,
        drive_account: Some(Some(account("token-1", ACTOR_A))),
    };
    assert!(!base.same_binding(&retargeted));
}

#[test]
fn four_twelve_race_exhaustion_is_a_remote_race_not_a_local_source_change() {
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "race-peer.vault");
    let mut b = vault(dir.path(), "race-local.vault");
    journal::enable(&mut a).unwrap();
    journal::enable(&mut b).unwrap();
    // Distinct endpoints so the local host is NOT adopted into the peer's
    // identity: both hosts must survive the eventual merged publication.
    let own = |v: &mut Vault, name: &str, address: &str| {
        Repository::new(v)
            .save(
                HostRecord::new(
                    name.into(),
                    address.into(),
                    "fixture".into(),
                    AuthMethod::Password,
                ),
                Some(Credential {
                    secret: "synthetic".into(),
                    passphrase: None,
                }),
            )
            .unwrap()
    };
    let peer = own(&mut a, "Peer host", "peer-endpoint.invalid");
    own(&mut b, "Local host", "local-endpoint.invalid");
    let mut now = NOW;
    // The peer publishes first, then keeps editing and re-publishing between
    // every verified read and this device's conditional PUT.
    let peer_baseline = Baseline::load(&a, COLLECTION, now).unwrap();
    let peer_proposal = peer_baseline.capture_local(&a, now + 1).unwrap();
    let mut peer_exchange = Exchange::new(&peer_proposal, peer_baseline.document());
    let ExchangeStep::Upload(peer_upload) = peer_exchange
        .accept_read(RemoteRead::Missing, b"synthetic-sync", now + 1, false)
        .unwrap()
    else {
        panic!("peer first publish must upload");
    };
    let mut etag = EntityTag::parse("\"round-1\"").unwrap();
    let mut ciphertext = peer_upload.ciphertext().to_vec();
    let _ = peer_upload.acknowledge(etag.clone());
    let local_baseline = Baseline::load(&b, COLLECTION, now).unwrap();
    let local_proposal = local_baseline.capture_local(&b, now + 2).unwrap();
    let mut exchange = Exchange::new(&local_proposal, local_baseline.document());
    for round in 2..=5u64 {
        now += 1;
        let result = exchange.accept_read(
            RemoteRead::Present {
                etag: etag.clone(),
                ciphertext: ciphertext.clone(),
            },
            b"synthetic-sync",
            now,
            false,
        );
        if round < 5 {
            let ExchangeStep::Upload(upload) = result.unwrap() else {
                panic!("round {round} must publish the local edit");
            };
            assert!(
                matches!(upload.condition(), PublicationCondition::Match(_)),
                "every re-merged publication stays conditional on the fresh ETag"
            );
            // The conditional PUT lost the If-Match race: the peer edited and
            // published a fresh revision while this device held the old ETag.
            let mut edited = Repository::new(&mut a).host(&peer.id).unwrap().unwrap();
            edited.note = format!("peer revision {round}");
            Repository::new(&mut a).save(edited, None).unwrap();
            let peer_baseline = Baseline::load(&a, COLLECTION, now).unwrap();
            let peer_proposal = peer_baseline.capture_local(&a, now + 1).unwrap();
            let mut peer_exchange = Exchange::new(&peer_proposal, peer_baseline.document());
            let ExchangeStep::Upload(peer_upload) = peer_exchange
                .accept_read(
                    RemoteRead::Present {
                        etag: etag.clone(),
                        ciphertext: ciphertext.clone(),
                    },
                    b"synthetic-sync",
                    now + 1,
                    false,
                )
                .unwrap()
            else {
                panic!("peer must keep publishing")
            };
            etag = EntityTag::parse(&format!("\"round-{round}\"")).unwrap();
            ciphertext = peer_upload.ciphertext().to_vec();
            let _ = peer_upload.acknowledge(etag.clone());
        } else {
            // Three reads are the per-operation bound. Exhausting it against a
            // continuously moving remote must report the REMOTE race — never
            // `Changed`, which blames the local source, is excluded from
            // auto-retry, and leaves one device failing forever while its
            // faster peer wins every If-Match race.
            match result {
                Err(SyncError::RemoteMoved) => {}
                Err(other) => panic!("expected RemoteMoved, got {other:?}"),
                Ok(_) => panic!("an exhausted exchange must not succeed"),
            }
        }
    }
    // The exhausted operation applied and published nothing; the frozen local
    // proposal is intact. A FRESH exchange — the next manual or interval sync
    // once the peer's burst ends — publishes the same local edits and both
    // hosts survive, so no data is lost.
    assert!(
        b.get(LEDGER).unwrap().is_none(),
        "the exhausted operation must not have applied anything"
    );
    let baseline = Baseline::load(&b, COLLECTION, now + 10).unwrap();
    let proposal = baseline.capture_local(&b, now + 11).unwrap();
    let mut exchange = Exchange::new(&proposal, baseline.document());
    let step = exchange
        .accept_read(
            RemoteRead::Present {
                etag: etag.clone(),
                ciphertext: ciphertext.clone(),
            },
            b"synthetic-sync",
            now + 12,
            false,
        )
        .unwrap();
    let ExchangeStep::Upload(upload) = step else {
        panic!("a settled remote must still publish the local edit");
    };
    let ack = upload.acknowledge(EntityTag::parse("\"settled\"").unwrap());
    baseline
        .prepare_acknowledged(&b, &proposal, &ack, now + 13)
        .unwrap()
        .commit(&mut b)
        .unwrap();
    let hosts = Repository::new(&mut b).list().unwrap();
    assert_eq!(
        hosts.len(),
        2,
        "the local host and the peer host both survive"
    );
    assert!(
        hosts.iter().any(|h| h.name == "Local host"),
        "the exhausted operation must not lose the local edit"
    );
}

#[test]
fn rotated_snapshot_rollback_reports_the_remote_race_not_a_source_change() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "rotated-snapshot.vault");
    let h = host(&mut v, "Snapshot fixture");
    let mut doc = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    for revision in 1..=3 {
        let mut edited = Repository::new(&mut v).host(&h.id).unwrap().unwrap();
        edited.note = format!("revision {revision}");
        Repository::new(&mut v).save(edited, None).unwrap();
        let mut next = doc.capture(&v, ACTOR_A, NOW + revision).unwrap();
        next.retain_previous(&doc, NOW + revision).unwrap();
        doc = next;
    }
    let baseline = Baseline::load(&v, COLLECTION, NOW + 10).unwrap();
    let proposal = baseline.capture_local(&v, NOW + 10).unwrap();
    let mut exchange = Exchange::new(&proposal, baseline.document());
    exchange
        .accept_read(
            RemoteRead::Present {
                etag: EntityTag::parse("\"head\"").unwrap(),
                ciphertext: doc.encrypt(b"synthetic-history", NOW + 10).unwrap(),
            },
            b"synthetic-history",
            NOW + 10,
            false,
        )
        .unwrap();
    // The user picked a snapshot from the LAST verified read, but the cloud
    // rotated it out before this operation's fresh read: that is a remote
    // move, not a change of this device's source.
    match exchange.restore_snapshot(&"0".repeat(64), b"synthetic-history", NOW + 11) {
        Err(SyncError::RemoteMoved) => {}
        Err(other) => panic!("expected RemoteMoved, got {other:?}"),
        Ok(_) => panic!("an absent snapshot must not restore"),
    }
}
