use super::*;
use crate::{
    AuthMethod, Credential, HostRecord, RecordChange, Repository,
    command_history::HistoryRepository,
};

const COLLECTION: &str = "0123456789abcdef0123456789abcdef";
const ACTOR_A: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const ACTOR_B: &str = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const NOW: u64 = 1_800_000_000_000;
#[test]
fn sftp_view_defaults_are_allowlisted_for_backup_and_encrypted_configuration_units() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "sftp-defaults.vault");
    let source = crate::sftp_view_settings::load(&v).unwrap();
    crate::sftp_view_settings::save(
        &mut v,
        crate::sftp_view_settings::Proposal {
            vault_scope: source.vault_scope,
            revision: source.revision,
            settings: crate::sftp_view_settings::Settings {
                folders_first: false,
                show_hidden: true,
                compact: true,
                restore_last_directory: false,
            },
        },
    )
    .unwrap();
    let full = Snapshot::capture(&v).unwrap();
    assert!(full.records.contains_key(crate::sftp_view_settings::RECORD));
    let document = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    assert!(
        document
            .items
            .iter()
            .any(|item| item.id == crate::sftp_view_settings::RECORD)
    );
}
#[test]
fn typography_never_syncs_geometry_family_or_font_bytes() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "geometry-sync.vault");
    let original = crate::typography::load(&v).unwrap();
    let bytes = std::fs::read(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../ui_flutter/assets/fonts/JetBrainsMono-Regular.ttf"
    ))
    .unwrap();
    let imported = crate::typography::import(
        &mut v,
        &original.vault_scope,
        &original.revision,
        "Synthetic device-only family".into(),
        &bytes,
    )
    .unwrap();
    let id = imported.fonts[0].id.clone();
    crate::typography::save(
        &mut v,
        crate::typography::Proposal {
            vault_scope: imported.vault_scope,
            revision: imported.revision,
            settings: crate::typography::Settings {
                kind: "imported".into(),
                family: id.clone(),
                size: 19.,
                ..crate::typography::Settings::default()
            },
        },
    )
    .unwrap();
    let document = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    assert!(
        !document
            .items
            .iter()
            .any(|item| item.id == "local-terminal-typography-v1"
                || item.id.starts_with("device-terminal-font-")
                || item.id == crate::terminal_preferences::RECORD)
    );
    // Nothing font/size related is on the wire, not even inside another unit.
    let text = String::from_utf8(encoded(&document).to_vec()).unwrap();
    assert!(!text.contains("typography"), "{text}");
    assert!(!text.contains(&id));
    assert!(!text.contains("Synthetic device-only family"));
    // The complete encrypted backup still carries the device record and the
    // imported font body.
    let full = Snapshot::capture(&v).unwrap();
    assert!(full.records.contains_key("local-terminal-typography-v1"));
    assert!(
        full.records
            .contains_key(&format!("device-terminal-font-v1-{id}"))
    );
    assert!(
        !full
            .records
            .contains_key(crate::terminal_preferences::RECORD)
    );
}
#[test]
fn two_devices_keep_independent_typography_across_round_trips() {
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "font-a.vault");
    let mut b = vault(dir.path(), "font-b.vault");
    let first = crate::typography::load(&a).unwrap();
    crate::typography::save(
        &mut a,
        crate::typography::Proposal {
            vault_scope: first.vault_scope,
            revision: first.revision,
            settings: crate::typography::Settings {
                family: "JetBrainsMonoNerd".into(),
                size: 21.,
                ..crate::typography::Settings::default()
            },
        },
    )
    .unwrap();
    let sync = |from: &Vault, to: &mut Vault, now: u64| {
        let document = Document::empty(COLLECTION)
            .unwrap()
            .capture(from, ACTOR_A, now)
            .unwrap();
        let baseline = Baseline::load(to, COLLECTION, now + 1).unwrap();
        let proposal = baseline.capture_local(to, now + 2).unwrap();
        baseline
            .prepare_apply(to, &proposal, &document, None, now + 3)
            .unwrap()
            .commit(to)
            .unwrap();
    };
    // Desktop -> phone: the phone starts from the documented defaults.
    sync(&a, &mut b, NOW);
    assert_eq!(
        crate::typography::load(&b).unwrap().settings,
        crate::typography::Settings::default()
    );
    assert!(b.get("local-terminal-typography-v1").unwrap().is_none());
    assert!(
        b.get(crate::terminal_preferences::RECORD)
            .unwrap()
            .is_none()
    );
    // Phone -> desktop: the small phone font never shrinks the desktop.
    let second = crate::typography::load(&b).unwrap();
    crate::typography::save(
        &mut b,
        crate::typography::Proposal {
            vault_scope: second.vault_scope,
            revision: second.revision,
            settings: crate::typography::Settings {
                kind: "system".into(),
                family: "Synthetic phone mono".into(),
                size: 11.,
                ..crate::typography::Settings::default()
            },
        },
    )
    .unwrap();
    sync(&b, &mut a, NOW + 10);
    let desktop = crate::typography::load(&a).unwrap();
    assert_eq!(desktop.settings.size, 21.);
    assert_eq!(desktop.settings.family, "JetBrainsMonoNerd");
    sync(&a, &mut b, NOW + 20);
    let phone = crate::typography::load(&b).unwrap();
    assert_eq!(phone.settings.size, 11.);
    assert_eq!(phone.settings.family, "Synthetic phone mono");
    // Terminal preferences themselves still synchronize as before.
    let preferences = crate::terminal_preferences::load(&a).unwrap();
    let mut value = preferences.value.clone();
    value.cursor_shape = "beam".into();
    crate::terminal_preferences::save(
        &mut a,
        &preferences.vault_scope,
        &preferences.revision,
        value,
    )
    .unwrap();
    sync(&a, &mut b, NOW + 30);
    assert_eq!(
        crate::terminal_preferences::load(&b)
            .unwrap()
            .value
            .cursor_shape,
        "beam"
    );
    assert_eq!(crate::typography::load(&b).unwrap().settings.size, 11.);
    assert_eq!(crate::typography::load(&a).unwrap().settings.size, 21.);
    // A legacy record from an older install carries the old shared field; it
    // is applied like any preferences unit and never overlays a font.
    let mut legacy =
        serde_json::to_value(crate::terminal_preferences::load(&a).unwrap().value).unwrap();
    legacy.as_object_mut().unwrap().insert(
        "typography".into(),
        serde_json::json!({"size": 9.0, "line_height": 1.4, "padding": 8.0, "ligatures": false}),
    );
    a.put(
        crate::terminal_preferences::RECORD,
        &serde_json::to_vec(&legacy).unwrap(),
    )
    .unwrap();
    sync(&a, &mut b, NOW + 40);
    assert_eq!(crate::typography::load(&b).unwrap().settings.size, 11.);
    assert_eq!(crate::typography::load(&a).unwrap().settings.size, 21.);
    // The legacy field disappears from the wire after the owning desktop's
    // migration and the next phone save.
    assert!(crate::typography::migrate_on(&mut a, crate::typography::Platform::Desktop).unwrap());
    let fresh = crate::terminal_preferences::load(&b).unwrap();
    crate::terminal_preferences::save(&mut b, &fresh.vault_scope, &fresh.revision, fresh.value)
        .unwrap();
    let from_a = Document::empty(COLLECTION)
        .unwrap()
        .capture(&a, ACTOR_A, NOW + 50)
        .unwrap();
    let from_b = Document::empty(COLLECTION)
        .unwrap()
        .capture(&b, ACTOR_B, NOW + 50)
        .unwrap();
    for document in [&from_a, &from_b] {
        let text = String::from_utf8(encoded(document).to_vec()).unwrap();
        assert!(!text.contains("typography"), "{text}");
    }
    assert_eq!(crate::typography::load(&a).unwrap().settings.size, 21.);
    assert_eq!(crate::typography::load(&b).unwrap().settings.size, 11.);
}
#[test]
fn appearance_is_sync_and_backup_eligible_and_unknown_versions_fail_validation() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "appearance-sync.vault");
    let source = crate::appearance::load(&v).unwrap();
    crate::appearance::save(
        &mut v,
        &source.vault_scope,
        &source.revision,
        crate::appearance::Theme::Light,
    )
    .unwrap();
    let document = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    assert!(
        document
            .items
            .iter()
            .any(|item| item.id == crate::appearance::RECORD)
    );
    assert!(
        Snapshot::capture(&v)
            .unwrap()
            .records
            .contains_key(crate::appearance::RECORD)
    );
    v.put(
        crate::appearance::RECORD,
        br#"{"version":99,"theme":"light"}"#,
    )
    .unwrap();
    assert!(
        Document::empty(COLLECTION)
            .unwrap()
            .capture(&v, ACTOR_A, NOW)
            .is_err()
    );
    assert!(Snapshot::capture(&v).is_err());
}
fn vault(dir: &std::path::Path, name: &str) -> Vault {
    Vault::create(&dir.join(name), b"synthetic-cloud-fixture-master").unwrap()
}
fn host(v: &mut Vault, name: &str) -> HostRecord {
    Repository::new(v)
        .save(
            HostRecord::new(
                name.into(),
                "sync-fixture.invalid".into(),
                "fixture".into(),
                AuthMethod::Password,
            ),
            Some(Credential {
                secret: "synthetic-cloud-only-credential".into(),
                passphrase: None,
            }),
        )
        .unwrap()
}
fn encoded(doc: &Document) -> Zeroizing<Vec<u8>> {
    doc.encode(NOW + 1000).unwrap()
}
fn apply(v: &mut Vault, baseline: &Baseline, proposal: &LocalProposal, doc: &Document) {
    baseline
        .prepare_apply(
            v,
            proposal,
            doc,
            Some(EntityTag::parse("\"fixture-revision\"").unwrap()),
            NOW + 1000,
        )
        .unwrap()
        .commit(v)
        .unwrap();
}

#[test]
fn explicit_cloud_allowlist_never_reads_local_fonts_or_trust_and_canonicalizes_secret_ids() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "allowlist.vault");
    let h = host(&mut v, "Formal host");
    let draft = HostRecord::new(
        "Unsaved draft".into(),
        "draft.invalid".into(),
        "fixture".into(),
        AuthMethod::Password,
    );
    Repository::new(&mut v)
        .save_draft(&crate::HostDraft {
            host: draft,
            credential: Some(Credential {
                secret: "synthetic-excluded-draft".into(),
                passphrase: None,
            }),
            proxy_credential: None,
        })
        .unwrap();
    for id in [
        "local-task-sensitive",
        "device-command-history-writer-v1",
        "local-preview-sensitive",
        "local-terminal-typography-v1",
        "device-terminal-font-v1-private",
        "trust-not-a-valid-hash",
        crate::google_drive_account::RECORD,
    ] {
        v.put(id, b"synthetic-excluded-body").unwrap();
        // If synchronization tries to read any of these, GCM verification fails.
        v.db.execute("UPDATE records SET nonce=x'00' WHERE id=?1", [id])
            .unwrap();
    }
    let doc = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    let plain = encoded(&doc);
    let text = std::str::from_utf8(&plain).unwrap();
    for excluded in [
        "Unsaved draft",
        "synthetic-excluded-body",
        "local-task-",
        "local-preview-",
        "local-terminal-",
        "device-terminal-",
        "trust-",
    ] {
        assert!(!text.contains(excluded));
    }
    let item = doc.items.iter().find(|i| i.id == h.id).unwrap();
    let bytes = &item.value.as_ref().unwrap().records[&h.id];
    let wire_host: HostRecord = serde_json::from_slice(bytes).unwrap();
    assert_eq!(
        wire_host.credential_id.as_deref(),
        Some(format!("credential-{}", &h.id[5..]).as_str())
    );
    assert_ne!(wire_host.credential_id, h.credential_id);
}

#[test]
fn two_devices_merge_disjoint_hosts_then_apply_without_a_credential_or_order_resync_loop() {
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "a.vault");
    let mut b = vault(dir.path(), "b.vault");
    let x = host(&mut a, "Host A");
    let mut y = host(&mut b, "Host B");
    y.address = "different-endpoint.invalid".into();
    Repository::new(&mut b).save(y.clone(), None).unwrap();
    let ba = Baseline::load(&a, COLLECTION, NOW).unwrap();
    let bb = Baseline::load(&b, COLLECTION, NOW).unwrap();
    let pa = ba.capture_local(&a, NOW).unwrap();
    let pb = bb.capture_local(&b, NOW + 1).unwrap();
    let empty = Document::empty(COLLECTION).unwrap();
    // Each device added its own host, so each side's order preference changed
    // against the empty shared baseline. That one unit is "modified on both
    // sides": it is reported for an explicit direction, and until then each
    // device keeps its OWN order, so the unresolved merges are not identical.
    // No other unit diverges (the hosts are disjoint, the defaults are equal).
    let (_, summary) = pa.document().merge(&empty, pb.document(), NOW + 2).unwrap();
    let (_, reverse_summary) = pb.document().merge(&empty, pa.document(), NOW + 2).unwrap();
    assert_eq!(summary.diverged.as_slice(), ["catalog-order"]);
    assert_eq!(reverse_summary.diverged.as_slice(), ["catalog-order"]);
    assert_eq!(summary.conflicts, 1);
    assert_eq!(reverse_summary.conflicts, 1);
    // Once the direction is chosen, both devices compute the byte-identical
    // merged configuration: device A's order wins, whichever side merges.
    let (merged, merged_summary) = pa
        .document()
        .merge_candidate(&empty, pb.document(), NOW + 2, Divergence::PreferLocal)
        .unwrap();
    let (reverse, _) = pb
        .document()
        .merge_candidate(&empty, pa.document(), NOW + 2, Divergence::PreferRemote)
        .unwrap();
    assert!(merged_summary.diverged.is_empty());
    assert!(encoded(&merged).as_slice() == encoded(&reverse).as_slice());
    apply(&mut a, &ba, &pa, &merged);
    apply(&mut b, &bb, &pb, &merged);
    assert_eq!(Repository::new(&mut a).list().unwrap().len(), 2);
    assert_eq!(Repository::new(&mut b).list().unwrap().len(), 2);
    let imported = Repository::new(&mut b).host(&x.id).unwrap().unwrap();
    assert_ne!(imported.credential_id, x.credential_id);
    assert_eq!(
        Repository::new(&mut b)
            .host(&y.id)
            .unwrap()
            .unwrap()
            .credential_id,
        y.credential_id
    );
    let old_cred = imported.credential_id;
    let fresh = Baseline::load(&b, COLLECTION, NOW + 3).unwrap();
    let next = fresh.capture_local(&b, NOW + 4).unwrap();
    assert!(encoded(next.document()).as_slice() == encoded(&merged).as_slice());
    assert_eq!(
        Repository::new(&mut b)
            .host(&x.id)
            .unwrap()
            .unwrap()
            .credential_id,
        old_cred
    );
}

#[test]
fn lww_deletions_survive_an_offline_device_and_equal_timestamp_equivocation_is_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "delete.vault");
    let h = host(&mut v, "Delete fixture");
    let initial = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    Repository::new(&mut v)
        .delete(std::slice::from_ref(&h.id))
        .unwrap();
    let deleted = initial.capture(&v, ACTOR_A, NOW + 10).unwrap();
    // A device whose baseline is the pre-deletion document pulls the deletion:
    // its side is unchanged since the baseline, so the cloud tombstone wins.
    let (merged, summary) = initial.merge(&initial, &deleted, NOW + 20).unwrap();
    assert_eq!(summary.incoming_deletions, 1);
    assert_eq!(summary.conflicts, 0);
    assert!(
        merged
            .items
            .iter()
            .find(|i| i.id == h.id)
            .unwrap()
            .value
            .is_none()
    );
    // Re-applying the same merge from the same unchanged baseline is
    // idempotent: the old snapshot cannot revive the deleted host.
    let (again, summary) = initial.merge(&initial, &merged, NOW + 20).unwrap();
    assert_eq!(summary.incoming_deletions, 1);
    assert!(encoded(&again).as_slice() == encoded(&merged).as_slice());
    // A device that MODIFIED the host while another device deleted it has no
    // automatic winner: the unit is reported for an explicit direction choice.
    // The modification is a real content change: a unit whose value still
    // equals the baseline is "unchanged on this side" whatever its stamp says,
    // so the other side's deletion would simply be pulled.
    let mut modified = initial.clone();
    let item = modified.items.iter_mut().find(|i| i.id == h.id).unwrap();
    let mut offline_edit: HostRecord =
        serde_json::from_slice(item.value.as_ref().unwrap().records[&h.id].as_slice()).unwrap();
    offline_edit.name = "Edited while offline".into();
    item.value
        .as_mut()
        .unwrap()
        .records
        .insert(h.id.clone(), serde_json::to_vec(&offline_edit).unwrap());
    item.stamp = Stamp::next(Some(&item.stamp), ACTOR_B, NOW + 5).unwrap();
    let (divergent, diverged_summary) = modified.merge(&initial, &deleted, NOW + 20).unwrap();
    assert_eq!(diverged_summary.conflicts, 1);
    assert_eq!(diverged_summary.diverged.as_slice(), [h.id.as_str()]);
    assert!(
        divergent
            .items
            .iter()
            .find(|i| i.id == h.id)
            .unwrap()
            .value
            .is_some()
    );
    let (mut corrupted, _) = modified
        .merge_candidate(&initial, &deleted, NOW + 20, Divergence::PreferRemote)
        .unwrap();
    assert!(
        corrupted
            .items
            .iter()
            .find(|i| i.id == h.id)
            .unwrap()
            .value
            .is_none()
    );
    corrupted = initial.clone();
    corrupted
        .items
        .iter_mut()
        .find(|i| i.id == h.id)
        .unwrap()
        .value = None;
    assert!(matches!(
        initial.merge(&empty_base(), &corrupted, NOW + 20),
        Err(SyncError::Invalid)
    ));
    // Explicit later recreation is an actual new local operation, not an old
    // offline snapshot resurfacing after deletion-marker pruning.
}

fn empty_base() -> Document {
    Document::empty(COLLECTION).unwrap()
}

#[test]
fn synchronization_keeps_unrelated_proposal_scope_and_reports_only_actual_incoming_units() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "stable-scope.vault");
    let h = host(&mut v, "Stable scope fixture");
    let scope = v.instance_id().to_owned();
    let original = h.credential_id.clone();
    let baseline = Baseline::load(&v, COLLECTION, NOW).unwrap();
    let proposal = baseline.capture_local(&v, NOW).unwrap();
    let plan = baseline
        .prepare_apply(&v, &proposal, proposal.document(), None, NOW)
        .unwrap();
    assert!(plan.changed_units().is_empty());
    plan.commit(&mut v).unwrap();
    assert_eq!(v.instance_id(), scope);
    assert_eq!(
        Repository::new(&mut v)
            .host(&h.id)
            .unwrap()
            .unwrap()
            .credential_id,
        original
    );
    assert!(baseline.capture_local(&v, NOW + 1).is_err());
}

#[test]
fn history_merges_commands_and_clear_epochs_even_if_the_other_document_has_a_newer_lww_stamp() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "history.vault");
    let h = host(&mut v, "History fixture");
    HistoryRepository::new(&mut v)
        .record_qualified(&h.id, "git status")
        .unwrap();
    let initial = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    let old_payload = HistoryRepository::new(&mut v).export_payload().unwrap();
    HistoryRepository::new(&mut v).clear(None).unwrap();
    let cleared = initial.capture(&v, ACTOR_A, NOW + 10).unwrap();
    let mut stale = initial.clone();
    stale
        .items
        .iter_mut()
        .find(|i| i.id == super::super::HISTORY)
        .unwrap()
        .stamp = Stamp::next(None, ACTOR_B, NOW + 20).unwrap();
    let (merged, _) = cleared
        .merge(&Document::empty(COLLECTION).unwrap(), &stale, NOW + 30)
        .unwrap();
    let item = merged
        .items
        .iter()
        .find(|i| i.id == super::super::HISTORY)
        .unwrap();
    let payload = projection::history(item).unwrap();
    assert!(payload != old_payload.as_slice());
    let again = crate::command_history::merge_sync_payload(payload, &old_payload).unwrap();
    assert!(again.as_slice() == payload);
    assert!(!std::str::from_utf8(payload).unwrap().contains("git status"));
    let mut deletion = cleared.clone();
    deletion
        .items
        .iter_mut()
        .find(|i| i.id == super::super::HISTORY)
        .unwrap()
        .value = None;
    assert!(deletion.validate(NOW + 30).is_err());
}

#[test]
fn proposal_rejects_edits_during_network_io_and_failed_commit_preserves_config_and_ledger() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "atomic.vault");
    let h = host(&mut v, "Atomic fixture");
    let baseline = Baseline::load(&v, COLLECTION, NOW).unwrap();
    let proposal = baseline.capture_local(&v, NOW).unwrap();
    let saved = Repository::new(&mut v).host(&h.id).unwrap().unwrap();
    let mut edited = saved.clone();
    edited.name = "User edited during network IO".into();
    Repository::new(&mut v).save(edited, None).unwrap();
    assert!(matches!(
        baseline.prepare_apply(&v, &proposal, proposal.document(), None, NOW + 1),
        Err(SyncError::Changed)
    ));
    let fresh = baseline.capture_local(&v, NOW + 2).unwrap();
    let original_scope = v.instance_id().to_owned();
    let original = v.get(&h.id).unwrap().unwrap();
    let plan = baseline
        .prepare_apply(&v, &fresh, fresh.document(), None, NOW + 3)
        .unwrap();
    v.db.execute_batch(&format!("CREATE TRIGGER fail_cloud BEFORE INSERT ON records WHEN NEW.id='{LEDGER}' BEGIN SELECT RAISE(ABORT,'synthetic failure'); END;")).unwrap();
    assert!(plan.commit(&mut v).is_err());
    assert_eq!(v.instance_id(), original_scope);
    assert!(v.get(LEDGER).unwrap().is_none());
    assert!(v.get(&h.id).unwrap().unwrap().as_slice() == original.as_slice());
    v.db.execute_batch("DROP TRIGGER fail_cloud;").unwrap();
    apply(&mut v, &baseline, &fresh, fresh.document());
    assert!(v.get(LEDGER).unwrap().is_some());
    assert!(baseline.capture_local(&v, NOW + 4).is_err());
}

#[test]
fn record_and_external_sqlite_changes_cannot_race_atomic_publication() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "external.vault");
    host(&mut v, "External fixture");
    let b = Baseline::load(&v, COLLECTION, NOW).unwrap();
    let p = b.capture_local(&v, NOW).unwrap();
    let plan = b
        .prepare_apply(&v, &p, p.document(), None, NOW + 1)
        .unwrap();
    let mut other = Vault::open(
        &dir.path().join("external.vault"),
        b"synthetic-cloud-fixture-master",
    )
    .unwrap();
    other
        .put("local-independent-phantom", b"synthetic-phantom")
        .unwrap();
    assert!(plan.commit(&mut v).is_err());
    assert!(v.get(LEDGER).unwrap().is_none());
}

#[test]
fn bounded_format_future_clock_unknown_records_and_weak_tags_fail_closed() {
    for value in [
        "W/\"weak\"",
        "*",
        "unquoted",
        "\"bad\r\nheader\"",
        "\"inner\"quote\"",
    ] {
        assert!(EntityTag::parse(value).is_err());
    }
    for value in ["\"\"", "\"strong-opaque\""] {
        assert!(EntityTag::parse(value).is_ok());
    }
    let bad = Bundle {
        records: BTreeMap::from([("local-task-v1".into(), b"synthetic".to_vec())]),
    };
    assert!(projection::validate_unit("local-task-v1", &bad).is_err());
    let duplicate = br#"{"records":{"x":[],"x":[]}}"#;
    assert!(serde_json::from_slice::<Bundle>(duplicate).is_err());
    let mut doc = Document::empty(COLLECTION).unwrap();
    doc.version = 99;
    assert!(doc.validate(NOW).is_err());
    assert!(matches!(
        Stamp::next(None, ACTOR_A, NOW + MAX_SKEW_MS + 1)
            .unwrap()
            .validate(NOW),
        Err(SyncError::Clock)
    ));
    let stamp = Stamp::next(None, ACTOR_A, NOW).unwrap();
    let next = Stamp::next(Some(&stamp), ACTOR_B, NOW - 100).unwrap();
    assert!(next > stamp);
    assert!(Document::decode(&vec![b' '; MAX_PLAIN + 1], COLLECTION, NOW).is_err());
}

#[test]
fn authenticated_wire_domain_never_exposes_plaintext_and_rejects_tampering_truncation_and_wrong_collection()
 {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "crypto.vault");
    host(&mut v, "Crypto fixture");
    let doc = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    let encrypted = doc
        .encrypt(b"synthetic-independent-sync-passphrase", NOW)
        .unwrap();
    assert!(
        !encrypted
            .windows(b"synthetic-cloud-only-credential".len())
            .any(|w| w == b"synthetic-cloud-only-credential")
    );
    let decoded = Document::decrypt(
        &encrypted,
        b"synthetic-independent-sync-passphrase",
        COLLECTION,
        NOW,
    )
    .unwrap();
    assert!(encoded(&doc).as_slice() == encoded(&decoded).as_slice());
    assert!(Document::decrypt(&encrypted, b"synthetic-wrong-password", COLLECTION, NOW).is_err());
    assert!(
        Document::decrypt(
            &encrypted,
            b"synthetic-independent-sync-passphrase",
            ACTOR_A,
            NOW
        )
        .is_err()
    );
    for mode in 0..4 {
        let mut bytes = encrypted.clone();
        match mode {
            0 => bytes[76] ^= 1,
            1 => bytes.truncate(bytes.len() - 1),
            2 => bytes.push(0),
            _ => bytes[..8].copy_from_slice(b"HSPBKP01"),
        }
        assert!(
            Document::decrypt(
                &bytes,
                b"synthetic-independent-sync-passphrase",
                COLLECTION,
                NOW
            )
            .is_err()
        );
    }
    // Atomic local publication stores the secret-bearing ledger encrypted too.
    let baseline = Baseline::load(&v, COLLECTION, NOW).unwrap();
    let proposal = baseline.capture_local(&v, NOW).unwrap();
    apply(&mut v, &baseline, &proposal, proposal.document());
    drop(v);
    let disk = std::fs::read(dir.path().join("crypto.vault")).unwrap();
    assert!(
        !disk
            .windows(b"synthetic-cloud-only-credential".len())
            .any(|w| w == b"synthetic-cloud-only-credential")
    );
}

#[test]
fn plaintext_local_rows_unchanged_by_failed_reference_merge_and_unknown_future_config() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "invalid.vault");
    let h = host(&mut v, "References fixture");
    let original = v.get(&h.id).unwrap().unwrap();
    let doc = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    let mut broken = doc.clone();
    let unit = broken
        .items
        .iter_mut()
        .find(|i| i.id == h.id)
        .unwrap()
        .value
        .as_mut()
        .unwrap();
    let mut host: HostRecord = serde_json::from_slice(&unit.records[&h.id]).unwrap();
    host.jump_host_id = Some("host-11111111111111111111111111111111".into());
    let mut old = unit
        .records
        .insert(h.id.clone(), serde_json::to_vec(&host).unwrap())
        .unwrap();
    old.zeroize();
    assert!(broken.validate(NOW).is_err());
    assert!(
        broken
            .merge(&Document::empty(COLLECTION).unwrap(), &doc, NOW)
            .is_err()
    );
    assert!(v.get(&h.id).unwrap().unwrap().as_slice() == original.as_slice());
    v.apply(&[RecordChange::Put(
        "config-unknown-future",
        b"synthetic-version",
    )])
    .unwrap();
    assert!(doc.capture(&v, ACTOR_A, NOW + 1).is_err());
}

#[test]
fn conditional_exchange_uses_frozen_local_changes_and_never_acknowledges_conflict_or_unknown_write()
{
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "exchange.vault");
    host(&mut v, "Exchange fixture");
    let baseline = Baseline::load(&v, COLLECTION, NOW).unwrap();
    let proposal = baseline.capture_local(&v, NOW).unwrap();
    let mut exchange = Exchange::new(&proposal, baseline.document());
    let ExchangeStep::Upload(pending) = exchange
        .accept_read(RemoteRead::Missing, b"synthetic-sync-key", NOW, false)
        .unwrap()
    else {
        panic!("new target requires create-only upload")
    };
    assert!(matches!(
        pending.condition(),
        PublicationCondition::CreateOnly
    ));
    let body = pending.ciphertext().to_vec();
    // A simulated 412 drops the pending write. No local ACK or ledger change.
    drop(pending);
    assert!(v.get(LEDGER).unwrap().is_none());
    let ExchangeStep::AlreadyCurrent(ack) = exchange
        .accept_read(
            RemoteRead::Present {
                etag: EntityTag::parse("\"after-re-read\"").unwrap(),
                ciphertext: body,
            },
            b"synthetic-sync-key",
            NOW + 1,
            false,
        )
        .unwrap()
    else {
        panic!("verified identical GET must not reupload")
    };
    let another_operation = baseline.capture_local(&v, NOW + 1).unwrap();
    assert!(matches!(
        baseline.prepare_acknowledged(&v, &another_operation, &ack, NOW + 1),
        Err(SyncError::Changed)
    ));
    baseline
        .prepare_acknowledged(&v, &proposal, &ack, NOW + 1)
        .unwrap()
        .commit(&mut v)
        .unwrap();
    assert!(v.get(LEDGER).unwrap().is_some());
    // The original bounded operation can perform at most three GET rounds.
    let _third = exchange
        .accept_read(RemoteRead::Missing, b"synthetic-sync-key", NOW + 2, false)
        .unwrap();
    // A fourth read is a REMOTE race (the cloud kept moving between this
    // operation's verified reads and its conditional PUTs), never `Changed`:
    // the local source did not change, so nothing may blame it or block the
    // next interval/manual sync.
    assert!(matches!(
        exchange.accept_read(RemoteRead::Missing, b"synthetic-sync-key", NOW + 3, false),
        Err(SyncError::RemoteMoved)
    ));
}

#[test]
fn legacy_identifier_first_contact_is_distinguished_adopted_or_reported_by_ownership() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "legacy.vault");
    host(&mut v, "Legacy fixture");
    // A dataset the OLD (manual/random collection) era encrypted under a
    // different identifier with the SAME password, stored at this device's
    // endpoint.
    let legacy_collection = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    let legacy = Document::empty(legacy_collection)
        .unwrap()
        .capture(&v, ACTOR_B, NOW)
        .unwrap();
    let ciphertext = legacy
        .encrypt(b"synthetic-independent-sync-passphrase", NOW)
        .unwrap();
    assert_eq!(
        Document::header_collection(&ciphertext).as_deref(),
        Some(legacy_collection)
    );
    let read = || RemoteRead::Present {
        etag: EntityTag::parse("\"legacy-revision\"").unwrap(),
        ciphertext: ciphertext.clone(),
    };
    let proposal_exchange = |adopt: bool| {
        let baseline = Baseline::load(&v, COLLECTION, NOW).unwrap();
        let proposal = baseline.capture_local(&v, NOW).unwrap();
        (
            Exchange::new(&proposal, baseline.document()),
            b"synthetic-independent-sync-passphrase",
            adopt,
        )
    };
    // A device that never synchronized that identifier gets the dedicated
    // state instead of a misleading wrong-password Invalid...
    let (mut exchange, password, _) = proposal_exchange(false);
    assert!(matches!(
        exchange.accept_read(read(), password, NOW, false),
        Err(SyncError::LegacyCollection)
    ));
    // ...a genuinely different password still fails plainly under both
    // identifiers, adopted or not.
    for adopt in [false, true] {
        let (mut exchange, _, _) = proposal_exchange(adopt);
        assert!(matches!(
            exchange.accept_read(read(), b"synthetic-wrong-password", NOW, adopt),
            Err(SyncError::Invalid)
        ));
    }
    // The original device (post target-switch) ADOPTS the legacy dataset: the
    // merge is rebuilt under the derived identifier and the next publication
    // conditionally REPLACES the object in place, never deleting archives.
    let (mut exchange, password, _) = proposal_exchange(true);
    let ExchangeStep::Upload(pending) = exchange.accept_read(read(), password, NOW, true).unwrap()
    else {
        panic!("legacy adoption must publish under the derived identifier")
    };
    assert_eq!(pending.collection(), COLLECTION);
    assert!(matches!(
        pending.condition(),
        PublicationCondition::Match(_)
    ));
    let migrated = Document::decrypt(
        pending.ciphertext(),
        b"synthetic-independent-sync-passphrase",
        COLLECTION,
        NOW,
    )
    .unwrap();
    assert_eq!(migrated.items.len(), legacy.items.len());
}

/// A dataset written by a NEWER HSPTerm: the object decrypts under this
/// device's password and parses as a document, but holds a unit (or a record
/// key inside a unit this version knows) that has no allowlist entry here —
/// the shape of the 12-18 Android build reading a Windows dataset that
/// carried the quick-commands unit. It used to surface as the plain
/// `Invalid` the driver reports as a password or data-version mismatch. It
/// must be the dedicated `NewerDataset` through `Document::decrypt` AND the
/// exchange, on a first contact and after an acknowledged round, with the
/// legacy-adoption path closed to it, and nothing local may change. A wrong
/// password keeps its plain `Invalid` for the very same bytes.
#[test]
fn newer_dataset_with_an_unknown_unit_or_record_key_is_never_a_password_mismatch() {
    const PW: &[u8] = b"synthetic-newer-dataset-passphrase";
    const MESSAGE: &str = "云端数据由更新版本的 HSPTerm 写入；请升级本机后再同步";
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "newer.vault");
    let h = host(&mut v, "Newer fixture");
    let original = v.get(&h.id).unwrap().unwrap();
    let current = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    assert!(matches!(current.validate(NOW), Ok(())));
    // What a newer version publishes: the same units plus one this version
    // has no entry for, sealed exactly like `Document::encrypt` does. Sealed
    // directly because OUR validator rejects that unit — which is the point.
    let mut newer = current.clone();
    newer.items.push(Item {
        id: "config-newer-feature-v1".into(),
        stamp: Stamp::next(None, ACTOR_B, NOW).unwrap(),
        value: Some(Bundle {
            records: BTreeMap::from([(
                "config-newer-feature-v1".into(),
                b"synthetic-newer".to_vec(),
            )]),
        }),
    });
    newer.items.sort_by(|a, b| a.id.cmp(&b.id));
    let newer_ciphertext = envelope::seal(
        &serde_json::to_vec(&newer.serializable()).unwrap(),
        PW,
        COLLECTION,
    )
    .unwrap();
    assert_eq!(
        Document::header_collection(&newer_ciphertext).as_deref(),
        Some(COLLECTION)
    );
    assert_eq!(SyncError::NewerDataset.to_string(), MESSAGE);
    assert!(matches!(newer.validate(NOW), Err(SyncError::NewerDataset)));
    assert_eq!(diag::take().reason, Some("validate.unknown_unit"));
    assert!(matches!(
        Document::decrypt(&newer_ciphertext, PW, COLLECTION, NOW),
        Err(SyncError::NewerDataset)
    ));
    // The failure detail names the cause class, never the unknown id itself.
    let notes = diag::take();
    assert_eq!(notes.reason, Some("validate.unknown_unit"));
    assert!(notes.diverged.is_empty());
    // The password path is unchanged for the very same object.
    assert!(matches!(
        Document::decrypt(
            &newer_ciphertext,
            b"synthetic-wrong-password",
            COLLECTION,
            NOW
        ),
        Err(SyncError::Invalid)
    ));
    // Unknown record keys INSIDE units this version knows: a host entry and
    // a global unit. Missing required keys stay format errors.
    let mut extra_host_key = current.clone();
    extra_host_key
        .items
        .iter_mut()
        .find(|i| i.id == h.id)
        .unwrap()
        .value
        .as_mut()
        .unwrap()
        .records
        .insert("host-newer-record-v1".into(), b"synthetic-newer".to_vec());
    assert!(matches!(
        extra_host_key.validate(NOW),
        Err(SyncError::NewerDataset)
    ));
    assert_eq!(diag::take().reason, Some("validate.unknown_record"));
    let mut extra_order_key = current.clone();
    extra_order_key
        .items
        .iter_mut()
        .find(|i| i.id == "catalog-order")
        .unwrap()
        .value
        .as_mut()
        .unwrap()
        .records
        .insert("__pins".into(), b"[]".to_vec());
    assert!(matches!(
        extra_order_key.validate(NOW),
        Err(SyncError::NewerDataset)
    ));
    let mut empty_order = current.clone();
    empty_order
        .items
        .iter_mut()
        .find(|i| i.id == "catalog-order")
        .unwrap()
        .value = Some(Bundle {
        records: BTreeMap::new(),
    });
    assert!(matches!(empty_order.validate(NOW), Err(SyncError::Invalid)));
    let mut no_own_record = current.clone();
    no_own_record
        .items
        .iter_mut()
        .find(|i| i.id == h.id)
        .unwrap()
        .value
        .as_mut()
        .unwrap()
        .records
        .remove(&h.id);
    assert!(matches!(
        no_own_record.validate(NOW),
        Err(SyncError::Invalid)
    ));
    // Through the exchange on a first contact (no ledger): the newer object
    // is neither adopted under the legacy path nor published, whatever the
    // adoption flag; the wrong password keeps its plain `Invalid`.
    let read = |ciphertext: &[u8]| RemoteRead::Present {
        etag: EntityTag::parse("\"newer-revision\"").unwrap(),
        ciphertext: ciphertext.to_vec(),
    };
    let proposal_exchange = |v: &Vault| {
        let baseline = Baseline::load(v, COLLECTION, NOW).unwrap();
        let proposal = baseline.capture_local(v, NOW).unwrap();
        (
            Exchange::new(&proposal, baseline.document()),
            baseline,
            proposal,
        )
    };
    for adopt in [false, true] {
        let (mut exchange, _, _) = proposal_exchange(&v);
        assert!(matches!(
            exchange.accept_read(read(&newer_ciphertext), PW, NOW, adopt),
            Err(SyncError::NewerDataset)
        ));
        let (mut exchange, _, _) = proposal_exchange(&v);
        assert!(matches!(
            exchange.accept_read(
                read(&newer_ciphertext),
                b"synthetic-wrong-password",
                NOW,
                adopt
            ),
            Err(SyncError::Invalid)
        ));
    }
    assert!(v.get(LEDGER).unwrap().is_none());
    assert!(v.get(&h.id).unwrap().unwrap().as_slice() == original.as_slice());
    // After an acknowledged round THIS device published (a ledger with an
    // ETag: the Android that had synchronized before Windows upgraded), the
    // newer object is still `NewerDataset`; ledger and configuration stay
    // byte-identical and the device's own dataset still reads as current.
    let (mut exchange, baseline, proposal) = proposal_exchange(&v);
    let ExchangeStep::Upload(pending) = exchange
        .accept_read(RemoteRead::Missing, PW, NOW, false)
        .unwrap()
    else {
        panic!("a first publication uploads the local dataset");
    };
    let own_ciphertext = pending.ciphertext().to_vec();
    let acknowledged = pending.acknowledge(EntityTag::parse("\"own-revision\"").unwrap());
    baseline
        .prepare_acknowledged(&v, &proposal, &acknowledged, NOW + 10)
        .unwrap()
        .commit(&mut v)
        .unwrap();
    let ledger = v.get(LEDGER).unwrap();
    assert!(ledger.is_some(), "the acknowledged ledger is stored");
    let (mut exchange, _, _) = proposal_exchange(&v);
    assert!(matches!(
        exchange.accept_read(read(&own_ciphertext), PW, NOW + 20, false),
        Ok(ExchangeStep::AlreadyCurrent(_))
    ));
    let (mut exchange, _, _) = proposal_exchange(&v);
    assert!(matches!(
        exchange.accept_read(read(&newer_ciphertext), PW, NOW + 20, false),
        Err(SyncError::NewerDataset)
    ));
    assert!(
        v.get(LEDGER).unwrap().unwrap().as_slice() == ledger.unwrap().as_slice(),
        "the acknowledged ledger is byte-identical after the rejected read"
    );
    assert!(v.get(&h.id).unwrap().unwrap().as_slice() == original.as_slice());
    let (mut exchange, _, _) = proposal_exchange(&v);
    assert!(matches!(
        exchange.accept_read(read(&own_ciphertext), PW, NOW + 20, false),
        Ok(ExchangeStep::AlreadyCurrent(_))
    ));
    // A ledger a newer local version left behind (a downgrade) is classified
    // the same way instead of as a corrupt or password-mismatched ledger.
    let ledger = json(&LedgerRef {
        version: 1,
        actor: ACTOR_A,
        etag: None,
        document: newer.serializable(),
    })
    .unwrap();
    v.put(LEDGER, &ledger).unwrap();
    assert!(matches!(
        Baseline::load(&v, COLLECTION, NOW),
        Err(SyncError::NewerDataset)
    ));
}

/// The ledger shape a build WITHOUT quick commands leaves behind (the 12-18
/// Android stage18): every unit the current build knows except
/// `quick-commands-v1`, acknowledged with an ETag. The cloud dataset is what
/// a desktop wrote since 12-27: the same units plus quick commands, with the
/// previous revision retained (a version-2 document).
///
/// On the current build this must merge like any other one-sided addition:
/// the cloud unit is adopted, nothing is reported as a password or data
/// version mismatch (`Invalid`), nothing local is touched by the read, the
/// apply materializes the entries and the next round settles. Exercised for
/// the three device shapes in the field: a device without a journal, one
/// with a settled journal, and one whose current build already wrote an empty
/// quick-command document of its own (journaled like any other global).
///
/// (On the 12-18 build itself the SAME read is `Invalid`: that build has no
/// allowlist entry for the unit, `mod.rs` `Document::validate` at 304d82e —
/// the original "password or data version mismatch" report.)
#[test]
fn old_ledger_without_quick_commands_merges_a_cloud_dataset_that_carries_the_unit() {
    const PW: &[u8] = b"synthetic-stage19-passphrase";
    const ETAG: &str = "\"stage18-revision\"";
    let dir = tempfile::tempdir().unwrap();
    // The desktop: publishes the shared baseline the 12-18 Android
    // acknowledged, then adds quick commands and publishes again (the
    // previous revision is retained inside the object).
    let mut desktop = vault(dir.path(), "desktop.vault");
    let h = host(&mut desktop, "Shared fixture");
    let baseline = Document::empty(COLLECTION)
        .unwrap()
        .capture(&desktop, ACTOR_B, NOW)
        .unwrap();
    let first = (
        EntityTag::parse(ETAG).unwrap(),
        baseline.encrypt(PW, NOW).unwrap(),
    );
    assert!(
        !baseline
            .items
            .iter()
            .any(|i| i.id == crate::quick_commands::RECORD),
        "the 12-18 ledger has no quick-commands unit"
    );
    let quick = crate::quick_commands::QuickCommand {
        id: "cloud-x".into(),
        name: "git status".into(),
        command: "printf synthetic-quick-command-cloud-x".into(),
        group_name: "监控".into(),
        host_id: None,
        send_enter: true,
        sort_order: 0,
        updated_at: 0,
    };
    let quick = crate::quick_commands::QuickCommandRepository::new(&mut desktop)
        .upsert(quick)
        .unwrap();
    // A real publication through the exchange retains the prior revision.
    let cloud = {
        let b = Baseline::load(&desktop, COLLECTION, NOW + 1000).unwrap();
        let proposal = b.capture_local(&desktop, NOW + 1001).unwrap();
        let mut exchange = Exchange::new(&proposal, &Document::empty(COLLECTION).unwrap());
        let ExchangeStep::Upload(pending) = exchange
            .accept_read(
                RemoteRead::Present {
                    etag: EntityTag::parse(ETAG).unwrap(),
                    ciphertext: first.1,
                },
                PW,
                NOW + 1002,
                false,
            )
            .unwrap()
        else {
            panic!("the desktop publishes its quick commands");
        };
        let sealed = pending.ciphertext().to_vec();
        let published = Document::decrypt(&sealed, PW, COLLECTION, NOW + 1002).unwrap();
        assert_eq!(published.version, 2);
        assert_eq!(
            published.snapshots.len(),
            1,
            "the prior revision is retained"
        );
        (EntityTag::parse("\"desktop-revision\"").unwrap(), sealed)
    };
    let published = Document::decrypt(&cloud.1, PW, COLLECTION, NOW + 1002).unwrap();
    assert!(
        published
            .items
            .iter()
            .any(|i| i.id == crate::quick_commands::RECORD)
    );

    // The Android: the same host (same id, same secret so the acknowledged
    // unit is byte-identical) and the stage18 ledger with the 12-18 ETag.
    fn android(dir: &std::path::Path, name: &str, h: &HostRecord) -> Vault {
        let mut v = vault(dir, name);
        let mut own = h.clone();
        own.credential_id = None;
        Repository::new(&mut v)
            .save(
                own,
                Some(Credential {
                    secret: "synthetic-cloud-only-credential".into(),
                    passphrase: None,
                }),
            )
            .unwrap();
        v
    }
    fn stage18_ledger(v: &mut Vault, document: &Document) {
        let ledger = json(&LedgerRef {
            version: 1,
            actor: ACTOR_A,
            etag: Some(ETAG),
            document: document.serializable(),
        })
        .unwrap();
        v.put(LEDGER, &ledger).unwrap();
    }
    /// A settled journal: every stamp retired by the 12-18 acknowledgment.
    /// Its clock sits at the REAL now: a journaled write decodes the journal
    /// with the system clock, not with this fixture's time.
    fn settled_journal(v: &mut Vault) {
        let raw = serde_json::json!({
            "version": 1,
            "actor": ACTOR_A,
            "clock": Stamp::next(None, ACTOR_A, journal::now_millis().unwrap()).unwrap(),
            "pending": {},
        });
        v.put(journal::RECORD, &serde_json::to_vec(&raw).unwrap())
            .unwrap();
    }
    fn settled(v: &Vault) -> Vec<String> {
        let raw = v.get(journal::RECORD).unwrap();
        raw.map(|raw| {
            let journal: serde_json::Value = serde_json::from_slice(&raw).unwrap();
            journal["pending"]
                .as_object()
                .map(|p| p.keys().cloned().collect())
                .unwrap_or_default()
        })
        .unwrap_or_default()
    }

    for shape in [
        "no journal",
        "settled journal",
        "journaled empty quick document",
    ] {
        let mut device = android(
            dir.path(),
            &format!("{}.vault", shape.replace(' ', "-")),
            &h,
        );
        stage18_ledger(&mut device, &baseline);
        if shape != "no journal" {
            settled_journal(&mut device);
        }
        if shape == "journaled empty quick document" {
            device
                .put(
                    crate::quick_commands::RECORD,
                    br#"{"version":1,"items":[]}"#,
                )
                .unwrap();
            assert_eq!(
                settled(&device),
                vec![crate::quick_commands::RECORD.to_owned()],
                "the current build journals its own write"
            );
        }
        let ledger_before = device.get(LEDGER).unwrap().unwrap();
        let host_before = device.get(&h.id).unwrap().unwrap();

        diag::reset();
        let loaded = Baseline::load(&device, COLLECTION, NOW + 2000).unwrap();
        let info = loaded.diagnostics();
        assert!(
            info.ledger && !info.first_contact,
            "{shape}: acknowledged device"
        );
        assert_eq!(info.ledger_items, baseline.items.len());
        assert!(
            !loaded
                .document()
                .items
                .iter()
                .any(|i| i.id == crate::quick_commands::RECORD)
        );
        assert!(
            loaded
                .restamp_unjournaled(&mut device, NOW + 2000)
                .unwrap()
                .is_empty()
        );
        let proposal = loaded.capture_local(&device, NOW + 2001).unwrap();
        let mut exchange = Exchange::new(&proposal, loaded.document());
        let step = exchange
            .accept_read(
                RemoteRead::Present {
                    etag: cloud.0.clone(),
                    ciphertext: cloud.1.clone(),
                },
                PW,
                NOW + 2002,
                false,
            )
            .unwrap_or_else(|e| {
                panic!("{shape}: the read must merge, got {e:?} {:?}", diag::take())
            });
        let summary = step.summary();
        assert!(
            summary.diverged.is_empty() && summary.conflicts == 0,
            "{shape}: {:?}",
            summary.diverged
        );
        assert_eq!(
            summary.incoming_winners, 1,
            "{shape}: the one cloud addition"
        );
        // The read changed nothing on the device.
        assert!(device.get(LEDGER).unwrap().unwrap().as_slice() == ledger_before.as_slice());
        assert!(device.get(&h.id).unwrap().unwrap().as_slice() == host_before.as_slice());
        let local_quick = device.get(crate::quick_commands::RECORD).unwrap();
        if shape == "journaled empty quick document" {
            assert_eq!(
                local_quick.as_deref().map(Vec::as_slice),
                Some(br#"{"version":1,"items":[]}"#.as_slice()),
                "the device's own empty document is untouched by the read"
            );
        } else {
            assert!(local_quick.is_none());
        }
        // The acknowledged document carries the cloud's unit with its entries.
        let acknowledged = match step {
            ExchangeStep::AlreadyCurrent(a) => a,
            ExchangeStep::Upload(pending) => {
                let merged =
                    Document::decrypt(pending.ciphertext(), PW, COLLECTION, NOW + 2002).unwrap();
                assert_eq!(encoded(&merged).as_slice(), encoded(&published).as_slice());
                pending.acknowledge(cloud.0.clone())
            }
            ExchangeStep::References(_) => panic!("{shape}: no reference repair"),
        };
        assert!(acknowledged.snapshots().len() == 1);
        // Apply: the entries materialize, the ledger acknowledges the unit.
        loaded
            .prepare_acknowledged(&device, &proposal, &acknowledged, NOW + 2003)
            .unwrap()
            .commit(&mut device)
            .unwrap();
        let adopted = crate::quick_commands::QuickCommandRepository::new(&mut device)
            .list()
            .unwrap();
        assert_eq!(adopted.len(), 1, "{shape}");
        assert!(adopted[0] == quick, "{shape}: every field travels");
        let ledger: Ledger = serde_json::from_slice(&device.get(LEDGER).unwrap().unwrap()).unwrap();
        assert_eq!(ledger.etag.as_deref(), Some(cloud.0.encode().as_str()));
        assert!(
            ledger
                .document
                .items
                .iter()
                .any(|i| i.id == crate::quick_commands::RECORD),
            "{shape}: the new ledger acknowledges the unit"
        );
        // The next round settles: nothing to publish, no stamp left pending.
        let again = Baseline::load(&device, COLLECTION, NOW + 3000).unwrap();
        let proposal = again.capture_local(&device, NOW + 3001).unwrap();
        let mut exchange = Exchange::new(&proposal, again.document());
        assert!(matches!(
            exchange
                .accept_read(
                    RemoteRead::Present {
                        etag: cloud.0.clone(),
                        ciphertext: cloud.1.clone()
                    },
                    PW,
                    NOW + 3002,
                    false
                )
                .unwrap(),
            ExchangeStep::AlreadyCurrent(_)
        ));
        assert!(
            settled(&device).is_empty(),
            "{shape}: no pending stamp remains"
        );
    }
    // The very same object under a wrong password stays the plain `Invalid`
    // the driver reports as a password mismatch, and names the check.
    let mut device = android(dir.path(), "wrong-password.vault", &h);
    stage18_ledger(&mut device, &baseline);
    diag::reset();
    let loaded = Baseline::load(&device, COLLECTION, NOW + 2000).unwrap();
    let proposal = loaded.capture_local(&device, NOW + 2001).unwrap();
    let mut exchange = Exchange::new(&proposal, loaded.document());
    assert!(matches!(
        exchange.accept_read(
            RemoteRead::Present {
                etag: cloud.0.clone(),
                ciphertext: cloud.1.clone()
            },
            b"synthetic-wrong-password",
            NOW + 2002,
            true
        ),
        Err(SyncError::Invalid)
    ));
    let notes = diag::take();
    assert_eq!(notes.reason, Some("envelope.aead"));
}

/// The Windows shape from the field log (`status=data kind=sync.invalid
/// stage=prepare.accept ledger=present:25 journal_pending=2 first_contact=no
/// derivation=v2`): a device that acknowledged a full dataset earlier, holds
/// two journaled local edits, and reads a dataset another device (the
/// Android) has published since — with quick commands and a host of its own.
/// Every `Invalid` inside `accept_read` is walked for this shape: the
/// envelope (right password; the derivation is path-only, so http/https and
/// a trailing slash are the same dataset, another path or password is not),
/// the document validator, the projection of a ledger without the
/// quick-commands unit against a cloud that carries it, the legacy fallback
/// and the two pending stamps through capture and merge. The read must
/// merge: both sides' edits are kept, nothing local is touched by the read,
/// the apply materializes the cloud's additions and the next round settles.
/// Only a wrong password — for this collection or for another collection's
/// object at this address — is `Invalid`, and it says so.
#[test]
fn acknowledged_ledger_with_pending_edits_merges_a_dataset_another_device_published() {
    const PW: &[u8] = b"synthetic-windows-passphrase";
    const T0: u64 = NOW;
    let dir = tempfile::tempdir().unwrap();
    // A full desktop configuration: a group beyond the default, eighteen
    // hosts with secrets, command history and the preference records: the
    // 25-unit ledger of the field log.
    let mut windows = vault(dir.path(), "windows.vault");
    let (extra, hosts) = {
        let mut repo = Repository::new(&mut windows);
        let extra = repo.create_group("生产".into()).unwrap();
        let mut hosts = Vec::new();
        for index in 0..18 {
            let mut h = HostRecord::new(
                format!("Host {index}"),
                format!("10.0.{}.{}", index / 8, index % 8),
                "fixture".into(),
                AuthMethod::Password,
            );
            if index % 4 == 0 {
                h.group_id = extra.id.clone();
            }
            let saved = repo
                .save(
                    h,
                    Some(Credential {
                        secret: format!("synthetic-secret-{index}"),
                        passphrase: None,
                    }),
                )
                .unwrap();
            hosts.push(saved);
        }
        (extra, hosts)
    };
    HistoryRepository::new(&mut windows)
        .record_qualified(&hosts[0].id, "git status")
        .unwrap();
    let appearance = crate::appearance::load(&windows).unwrap();
    crate::appearance::save(
        &mut windows,
        &appearance.vault_scope,
        &appearance.revision,
        crate::appearance::Theme::Dark,
    )
    .unwrap();
    let preferences = crate::terminal_preferences::load(&windows).unwrap();
    crate::terminal_preferences::save(
        &mut windows,
        &preferences.vault_scope,
        &preferences.revision,
        preferences.value,
    )
    .unwrap();
    let view = crate::sftp_view_settings::load(&windows).unwrap();
    crate::sftp_view_settings::save(
        &mut windows,
        crate::sftp_view_settings::Proposal {
            vault_scope: view.vault_scope,
            revision: view.revision,
            settings: crate::sftp_view_settings::Settings {
                folders_first: true,
                show_hidden: true,
                compact: false,
                restore_last_directory: true,
            },
        },
    )
    .unwrap();
    // Round 1 (Windows): the first publication of the shared dataset.
    let publish = |v: &mut Vault, cloud: &mut Option<(EntityTag, Vec<u8>)>, now: u64| -> bool {
        let baseline = Baseline::load(v, COLLECTION, now).unwrap();
        let proposal = baseline.capture_local(v, now + 1).unwrap();
        let mut exchange = Exchange::new(&proposal, baseline.document());
        let read = match cloud {
            None => RemoteRead::Missing,
            Some((etag, ciphertext)) => RemoteRead::Present {
                etag: etag.clone(),
                ciphertext: ciphertext.clone(),
            },
        };
        let step = exchange.accept_read(read, PW, now + 2, false).unwrap();
        let summary = step.summary();
        assert!(summary.diverged.is_empty(), "{:?}", summary.diverged);
        match step {
            ExchangeStep::Upload(pending) => {
                let ciphertext = pending.ciphertext().to_vec();
                let etag = EntityTag::parse(&format!("\"revision-{now}\"")).unwrap();
                baseline
                    .prepare_acknowledged(v, &proposal, &pending.acknowledge(etag.clone()), now + 4)
                    .unwrap()
                    .commit(v)
                    .unwrap();
                *cloud = Some((etag, ciphertext));
                true
            }
            ExchangeStep::AlreadyCurrent(acknowledged) => {
                baseline
                    .prepare_acknowledged(v, &proposal, &acknowledged, now + 4)
                    .unwrap()
                    .commit(v)
                    .unwrap();
                false
            }
            ExchangeStep::References(_) => panic!("the fixture must not need reference repair"),
        }
    };
    let mut cloud: Option<(EntityTag, Vec<u8>)> = None;
    assert!(publish(&mut windows, &mut cloud, T0));
    let acknowledged = Baseline::load(&windows, COLLECTION, T0 + 10).unwrap();
    let ledger_items = acknowledged.items();
    assert!(
        ledger_items >= 25,
        "the field shape: a full ledger ({ledger_items})"
    );
    assert!(acknowledged.etag().is_some());
    let ledger_before = windows.get(LEDGER).unwrap().unwrap();
    // The Android: a fresh installation adopts the dataset whole, then adds
    // quick commands and a host of its own and publishes (a version-2 object
    // retaining the previous revision).
    let mut android = vault(dir.path(), "android.vault");
    assert!(!publish(&mut android, &mut cloud, T0 + 100));
    crate::quick_commands::QuickCommandRepository::new(&mut android)
        .upsert(crate::quick_commands::QuickCommand {
            id: "phone-x".into(),
            name: "df -h".into(),
            command: "df -h".into(),
            group_name: "监控".into(),
            host_id: None,
            send_enter: true,
            sort_order: 0,
            updated_at: 0,
        })
        .unwrap();
    let phone_host = Repository::new(&mut android)
        .save(
            HostRecord::new(
                "Phone only".into(),
                "phone-only.invalid".into(),
                "fixture".into(),
                AuthMethod::Password,
            ),
            Some(Credential {
                secret: "synthetic-phone-secret".into(),
                passphrase: None,
            }),
        )
        .unwrap();
    assert!(publish(&mut android, &mut cloud, T0 + 200));
    let (cloud_etag, cloud_ciphertext) = cloud.clone().unwrap();
    let published = Document::decrypt(&cloud_ciphertext, PW, COLLECTION, T0 + 300).unwrap();
    assert_eq!(published.version, 2);
    assert!(
        published
            .items
            .iter()
            .any(|i| i.id == crate::quick_commands::RECORD)
    );

    // Two local edits on the Windows, journaled like any configuration
    // write. The journal clock sits at the REAL now: the journaled writes
    // decode the journal with the system clock, not the fixture time.
    let mut journal = serde_json::json!({
        "version": 1,
        "actor": acknowledged.actor,
        "clock": Stamp::next(None, &acknowledged.actor, journal::now_millis().unwrap()).unwrap(),
        "pending": {},
    });
    windows
        .put(journal::RECORD, &serde_json::to_vec(&journal).unwrap())
        .unwrap();
    {
        let mut repo = Repository::new(&mut windows);
        let mut renamed = repo.host(&hosts[1].id).unwrap().unwrap();
        renamed.name = "Renamed on Windows".into();
        repo.save(renamed, None).unwrap();
        repo.rename_group(&extra.id, "生产环境".into()).unwrap();
    }
    journal = serde_json::from_slice(&windows.get(journal::RECORD).unwrap().unwrap()).unwrap();
    let pending: Vec<String> = journal["pending"]
        .as_object()
        .map(|p| p.keys().cloned().collect())
        .unwrap_or_default();
    assert_eq!(pending.len(), 2, "two journaled edits: {pending:?}");
    assert!(pending.contains(&hosts[1].id) && pending.contains(&extra.id));
    let host_before = windows.get(&hosts[1].id).unwrap().unwrap();

    // The read: the same shape as the field log.
    diag::reset();
    let baseline = Baseline::load(&windows, COLLECTION, T0 + 1_000).unwrap();
    let info = baseline.diagnostics();
    assert!(info.ledger && !info.first_contact);
    assert_eq!(info.ledger_items, ledger_items);
    assert_eq!(info.journal_pending, Some(2));
    assert!(
        baseline
            .restamp_unjournaled(&mut windows, T0 + 1_000)
            .unwrap()
            .is_empty()
    );
    let proposal = baseline.capture_local(&windows, T0 + 1_001).unwrap();
    let mut exchange = Exchange::new(&proposal, baseline.document());
    let step = exchange
        .accept_read(
            RemoteRead::Present {
                etag: cloud_etag.clone(),
                ciphertext: cloud_ciphertext.clone(),
            },
            PW,
            T0 + 1_002,
            false,
        )
        .unwrap_or_else(|e| panic!("the read must merge, got {e:?} {:?}", diag::take()));
    let ExchangeStep::Upload(pending_upload) = step else {
        panic!("both sides changed different units: the merged document is published");
    };
    let summary = pending_upload.summary();
    assert!(
        summary.diverged.is_empty() && summary.conflicts == 0,
        "{:?}",
        summary.diverged
    );
    let merged =
        Document::decrypt(pending_upload.ciphertext(), PW, COLLECTION, T0 + 1_002).unwrap();
    let item = |id: &str| merged.items.iter().find(|i| i.id == id);
    let renamed_wire: HostRecord = serde_json::from_slice(
        item(&hosts[1].id).unwrap().value.as_ref().unwrap().records[&hosts[1].id].as_slice(),
    )
    .unwrap();
    assert_eq!(
        renamed_wire.name, "Renamed on Windows",
        "the local edit is kept"
    );
    assert!(
        item(crate::quick_commands::RECORD).is_some(),
        "the cloud's quick commands are adopted"
    );
    let phone: HostRecord = serde_json::from_slice(
        item(&phone_host.id)
            .expect("the Android's host arrives")
            .value
            .as_ref()
            .unwrap()
            .records[&phone_host.id]
            .as_slice(),
    )
    .unwrap();
    assert_eq!(phone.name, "Phone only");
    // The read changed nothing on the device.
    assert!(windows.get(LEDGER).unwrap().unwrap().as_slice() == ledger_before.as_slice());
    assert!(windows.get(&hosts[1].id).unwrap().unwrap().as_slice() == host_before.as_slice());
    // Apply, then settle.
    let acknowledged = pending_upload.acknowledge(cloud_etag.clone());
    baseline
        .prepare_acknowledged(&windows, &proposal, &acknowledged, T0 + 1_003)
        .unwrap()
        .commit(&mut windows)
        .unwrap();
    assert_eq!(
        Repository::new(&mut windows).list().unwrap().len(),
        19,
        "the Android's host materialized"
    );
    assert_eq!(
        crate::quick_commands::QuickCommandRepository::new(&mut windows)
            .list()
            .unwrap()
            .len(),
        1
    );
    assert!(
        !publish(&mut windows, &mut cloud, T0 + 2_000),
        "the next round settles"
    );
    let journal: serde_json::Value =
        serde_json::from_slice(&windows.get(journal::RECORD).unwrap().unwrap()).unwrap();
    assert!(journal["pending"].as_object().unwrap().is_empty());

    // (a) The envelope for the very same object: the derivation is path-only,
    // so http/https, another host or port and a trailing slash are ONE
    // dataset; another path or another password is another collection.
    let derived = |root: &str, pw: &[u8]| settings::derived_collection(root, pw).unwrap();
    assert_eq!(
        derived("https://dav.invalid/hspterm/", PW),
        derived("http://10.0.0.1:8080/hspterm", PW)
    );
    assert_ne!(
        derived("https://dav.invalid/hspterm/", PW),
        derived("https://dav.invalid/other/", PW)
    );
    assert_ne!(
        derived("https://dav.invalid/hspterm/", PW),
        derived("https://dav.invalid/hspterm/", b"another-password")
    );
    let reason_of = |r: std::result::Result<ExchangeStep, SyncError>| {
        assert!(matches!(r, Err(SyncError::Invalid)));
        diag::take().reason
    };
    let baseline = Baseline::load(&windows, COLLECTION, T0 + 3_000).unwrap();
    let proposal = baseline.capture_local(&windows, T0 + 3_001).unwrap();
    let mut exchange = Exchange::new(&proposal, baseline.document());
    assert_eq!(
        reason_of(exchange.accept_read(
            RemoteRead::Present {
                etag: cloud_etag.clone(),
                ciphertext: cloud_ciphertext.clone()
            },
            b"synthetic-wrong-password",
            T0 + 3_002,
            true
        )),
        Some("envelope.aead"),
        "a wrong password for this dataset"
    );
    // Another dataset's object at this address (another path or password
    // made its collection): the legacy read opens it only with ITS password.
    let other =
        settings::derived_collection("https://dav.invalid/other/", b"other-password").unwrap();
    let foreign = envelope::seal(
        &serde_json::to_vec(&published.serializable()).unwrap(),
        b"other-password",
        &other,
    )
    .unwrap();
    let mut exchange = Exchange::new(&proposal, baseline.document());
    assert_eq!(
        reason_of(exchange.accept_read(
            RemoteRead::Present {
                etag: cloud_etag.clone(),
                ciphertext: foreign
            },
            PW,
            T0 + 3_002,
            true
        )),
        Some("envelope.legacy_aead"),
        "another collection's object, and this password does not open it either"
    );
    // The ledger and the configuration are untouched by every rejected read.
    let ledger: Ledger = serde_json::from_slice(&windows.get(LEDGER).unwrap().unwrap()).unwrap();
    assert!(
        ledger
            .document
            .items
            .iter()
            .any(|i| i.id == crate::quick_commands::RECORD)
    );
}

/// The cloud OBJECT is what both ends could not open (two devices with
/// independent ledgers and the same derivation failed at the same step).
/// Every way a stored object fails to open is classified with its reason and
/// the object's size and byte-shape class — never an address — and only a
/// wrong password is a password problem:
/// - empty / shorter than one sealed block: `envelope.short` (an unfinished
///   write, a truncation; it used to be reported as "over capacity");
/// - a length that no longer matches its header: `envelope.shape`;
/// - an HTML page, JSON or other text stored in place of the object:
///   `envelope.header` (not an HSPTerm object at all);
/// - sealed for THIS collection under another password: `envelope.aead`;
/// - sealed for ANOTHER collection (another path or password derived it)
///   that this password does not open either: `envelope.legacy_aead`.
///
/// The derivation itself is path-only: http/https, another host or port and
/// a trailing slash are ONE dataset; another path or another password is
/// another collection. The password is trimmed on save (ASCII and full-width
/// whitespace alike).
///
/// The recovery for an object this device cannot open is explicit: replace
/// the cloud with THIS device's configuration, guarded by the validator of
/// the bytes that were read. A readable object, a legacy identifier (its
/// adoption path) and a newer dataset (its upgrade) are never replaced.
/// After a replace the other device reads the new object and merges its own
/// pending changes against it.
#[test]
fn unreadable_cloud_objects_are_classified_and_an_explicit_replace_recovers() {
    const PW: &[u8] = b"synthetic-shared-passphrase";
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "a.vault");
    let h = host(&mut a, "Shared fixture");
    let local = Document::empty(COLLECTION)
        .unwrap()
        .capture(&a, ACTOR_A, NOW)
        .unwrap();
    let sealed = local.encrypt(PW, NOW).unwrap();
    // The derivation inputs.
    let derived = |root: &str, pw: &[u8]| settings::derived_collection(root, pw).unwrap();
    for (left, right) in [
        (
            "https://dav.invalid/hspterm/",
            "http://10.0.0.1:8080/hspterm",
        ),
        (
            "https://dav.invalid/hspterm",
            "https://other.invalid:443/hspterm/",
        ),
        ("http://dav.invalid/", "https://dav.invalid"),
    ] {
        assert_eq!(derived(left, PW), derived(right, PW), "{left} vs {right}");
    }
    assert_ne!(
        derived("https://dav.invalid/hspterm/", PW),
        derived("https://dav.invalid/other/", PW)
    );
    assert_ne!(
        derived("https://dav.invalid/hspterm/", PW),
        derived("https://dav.invalid/hspterm/", b"another")
    );
    assert_eq!(
        "  pw\u{3000}".trim(),
        "pw",
        "ASCII and full-width whitespace are trimmed alike"
    );
    // The objects.
    let mut truncated = sealed.clone();
    truncated.truncate(60);
    let mut cut = sealed.clone();
    cut.truncate(cut.len() - 1);
    let other_collection =
        settings::derived_collection("https://dav.invalid/other/", b"another").unwrap();
    let foreign = envelope::seal(
        &serde_json::to_vec(&local.serializable()).unwrap(),
        b"another",
        &other_collection,
    )
    .unwrap();
    let same_collection_other_password = {
        let mut bytes = sealed.clone();
        bytes[76] ^= 0x01; // the AEAD tag no longer verifies under the right key
        bytes
    };
    let html = b"<!DOCTYPE html><html><head><title>507 Insufficient Storage</title></head><body></body></html>".to_vec();
    // Bodies longer than one sealed block: a proxy's or server's error page
    // stored in place of the object is not "short", it is not an object.
    let json_body = br#"{"error":"proxy","message":"the upstream server closed the connection while reading the response header from the upstream"}"#.to_vec();
    let text = b"503 Service Temporarily Unavailable: the server is currently unable to handle the request due to maintenance or capacity problems".to_vec();
    let short_json = br#"{"error":"proxy"}"#.to_vec();
    assert!(json_body.len() > 92 && text.len() > 92 && short_json.len() < 92);
    let read = |ciphertext: Vec<u8>| RemoteRead::Present {
        etag: EntityTag::parse("\"object-revision\"").unwrap(),
        ciphertext,
    };
    let attempt = |ciphertext: Vec<u8>,
                   pw: &[u8]|
     -> (std::result::Result<ExchangeStep, SyncError>, diag::Notes) {
        let baseline = Baseline::load(&a, COLLECTION, NOW + 10).unwrap();
        let proposal = baseline.capture_local(&a, NOW + 11).unwrap();
        let mut exchange = Exchange::new(&proposal, baseline.document());
        diag::reset();
        let step = exchange.accept_read(read(ciphertext), pw, NOW + 12, false);
        (step, diag::take())
    };
    let ledger_before = a.get(LEDGER).unwrap();
    let host_before = a.get(&h.id).unwrap();
    for (label, bytes, pw, reason, kind) in [
        ("empty", Vec::new(), PW, "envelope.short", "empty"),
        (
            "truncated",
            truncated.clone(),
            PW,
            "envelope.short",
            "truncated",
        ),
        (
            "one byte cut",
            cut.clone(),
            PW,
            "envelope.shape",
            "hspsyn01",
        ),
        ("html page", html.clone(), PW, "envelope.header", "html"),
        (
            "json body",
            json_body.clone(),
            PW,
            "envelope.header",
            "json",
        ),
        ("text body", text.clone(), PW, "envelope.header", "text"),
        (
            "short json body",
            short_json.clone(),
            PW,
            "envelope.short",
            "json",
        ),
        (
            "another collection, this password",
            foreign.clone(),
            PW,
            "envelope.legacy_aead",
            "hspsyn01",
        ),
        (
            "this collection, another password",
            same_collection_other_password.clone(),
            PW,
            "envelope.aead",
            "hspsyn01",
        ),
        (
            "this collection, wrong password typed",
            sealed.clone(),
            b"typed-wrong",
            "envelope.aead",
            "hspsyn01",
        ),
    ] {
        let (step, notes) = attempt(bytes.clone(), pw);
        let Err(error) = step else {
            panic!("{label}: must be rejected")
        };
        assert!(matches!(error, SyncError::Invalid), "{label}: {error:?}");
        assert_eq!(notes.reason, Some(reason), "{label}");
        assert_eq!(notes.object_kind, Some(kind), "{label}");
        assert_eq!(notes.object_bytes, Some(bytes.len()), "{label}");
        assert_eq!(
            notes.ledger, None,
            "{label}: the ledger context comes from the driver's baseline"
        );
    }
    // Nothing local changed through every rejected read.
    assert_eq!(a.get(LEDGER).unwrap(), ledger_before);
    assert_eq!(a.get(&h.id).unwrap(), host_before);
    // Replace is explicit and guarded: a readable object takes the ordinary
    // exchange, never a replacement.
    let baseline = Baseline::load(&a, COLLECTION, NOW + 20).unwrap();
    let proposal = baseline.capture_local(&a, NOW + 21).unwrap();
    let mut exchange = Exchange::new(&proposal, baseline.document());
    let ordinary = exchange
        .accept_replace(read(sealed.clone()), PW, NOW + 22)
        .unwrap();
    assert!(
        matches!(
            ordinary,
            ExchangeStep::AlreadyCurrent(_) | ExchangeStep::Upload(_)
        ),
        "a readable object takes the ordinary exchange"
    );
    assert_ne!(diag::take().reason, Some("replace.unreadable_object"));
    // A newer dataset keeps its upgrade; a legacy identifier keeps its adoption.
    let mut newer = local.clone();
    newer.items.push(Item {
        id: "config-newer-feature-v1".into(),
        stamp: Stamp::next(None, ACTOR_B, NOW).unwrap(),
        value: Some(Bundle {
            records: BTreeMap::from([("config-newer-feature-v1".into(), b"synthetic".to_vec())]),
        }),
    });
    newer.items.sort_by(|x, y| x.id.cmp(&y.id));
    let newer_sealed = envelope::seal(
        &serde_json::to_vec(&newer.serializable()).unwrap(),
        PW,
        COLLECTION,
    )
    .unwrap();
    let mut exchange = Exchange::new(&proposal, baseline.document());
    assert!(matches!(
        exchange.accept_replace(read(newer_sealed), PW, NOW + 22),
        Err(SyncError::NewerDataset)
    ));
    // A dataset of the manual/random collection era, addressed under its
    // own identifier with the SAME password: the adoption path migrates it.
    let legacy_collection = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    let legacy_sealed = Document::empty(legacy_collection)
        .unwrap()
        .capture(&a, ACTOR_A, NOW)
        .unwrap()
        .encrypt(PW, NOW)
        .unwrap();
    let mut exchange = Exchange::new(&proposal, baseline.document());
    assert!(matches!(
        exchange.accept_replace(read(legacy_sealed), PW, NOW + 22),
        Err(SyncError::LegacyCollection)
    ));
    // The replace: the device's own configuration is published over the
    // unreadable object, under the validator of the bytes that were read.
    diag::reset();
    let mut exchange = Exchange::new(&proposal, baseline.document());
    let ExchangeStep::Upload(pending) = exchange
        .accept_replace(read(foreign.clone()), PW, NOW + 22)
        .unwrap()
    else {
        panic!("an unreadable object is replaced");
    };
    assert_eq!(diag::take().reason, Some("replace.unreadable_object"));
    assert!(
        matches!(pending.condition(), PublicationCondition::Match(tag) if tag.encode() == "\"object-revision\"")
    );
    let published = Document::decrypt(pending.ciphertext(), PW, COLLECTION, NOW + 22).unwrap();
    assert!(
        encoded(&published).as_slice() == encoded(proposal.document()).as_slice(),
        "this device's frozen configuration, verbatim"
    );
    assert_eq!(
        published
            .items
            .iter()
            .map(|i| i.id.clone())
            .collect::<Vec<_>>(),
        local.items.iter().map(|i| i.id.clone()).collect::<Vec<_>>(),
        "the same units as the device holds"
    );
    let replaced_ciphertext = pending.ciphertext().to_vec();
    let acknowledged = pending.acknowledge(EntityTag::parse("\"object-revision\"").unwrap());
    baseline
        .prepare_acknowledged(&a, &proposal, &acknowledged, NOW + 23)
        .unwrap()
        .commit(&mut a)
        .unwrap();
    let ledger: Ledger = serde_json::from_slice(&a.get(LEDGER).unwrap().unwrap()).unwrap();
    assert_eq!(ledger.etag.as_deref(), Some("\"object-revision\""));
    assert_eq!(
        Repository::new(&mut a).host(&h.id).unwrap().unwrap().name,
        "Shared fixture"
    );
    // The other device: the same derivation, its own ledger from before the
    // object was replaced, and a pending edit of its own. It reads the new
    // object and merges that edit against the replacement.
    let mut b = vault(dir.path(), "b.vault");
    let mut own = h.clone();
    own.credential_id = None;
    Repository::new(&mut b)
        .save(
            own,
            Some(Credential {
                secret: "synthetic-cloud-only-credential".into(),
                passphrase: None,
            }),
        )
        .unwrap();
    let ledger = json(&LedgerRef {
        version: 1,
        actor: ACTOR_B,
        etag: Some("\"before-replace\""),
        document: local.serializable(),
    })
    .unwrap();
    b.put(LEDGER, &ledger).unwrap();
    let baseline_b = Baseline::load(&b, COLLECTION, NOW + 30).unwrap();
    let proposal_b = baseline_b.capture_local(&b, NOW + 31).unwrap();
    let mut exchange = Exchange::new(&proposal_b, baseline_b.document());
    assert!(matches!(
        exchange.accept_read(read(foreign.clone()), PW, NOW + 32, false),
        Err(SyncError::Invalid)
    ));
    assert_eq!(diag::take().reason, Some("envelope.legacy_aead"));
    let mut renamed = Repository::new(&mut b).host(&h.id).unwrap().unwrap();
    renamed.name = "Edited on B".into();
    Repository::new(&mut b).save(renamed, None).unwrap();
    let baseline_b = Baseline::load(&b, COLLECTION, NOW + 40).unwrap();
    let proposal_b = baseline_b.capture_local(&b, NOW + 41).unwrap();
    let mut exchange = Exchange::new(&proposal_b, baseline_b.document());
    let ExchangeStep::Upload(merged) = exchange
        .accept_replace(read(replaced_ciphertext), PW, NOW + 42)
        .unwrap()
    else {
        panic!("B publishes its edit over the replacement");
    };
    let merged_doc = Document::decrypt(merged.ciphertext(), PW, COLLECTION, NOW + 42).unwrap();
    let item = merged_doc.items.iter().find(|i| i.id == h.id).unwrap();
    let wire: HostRecord =
        serde_json::from_slice(&item.value.as_ref().unwrap().records[&h.id]).unwrap();
    assert_eq!(
        wire.name, "Edited on B",
        "B's pending edit merged against the replaced object"
    );
}

/// What only a NEWER HSPTerm writes — a ledger, document or journal version
/// above this reader's, a field this version has no entry for, a journal
/// stamp for a unit it does not know, a local `config-*` record outside its
/// allowlist — is intact data this version cannot read. It is the dedicated
/// `NewerDataset` ("please upgrade"), never the `Invalid` the driver presents
/// as a password or data version mismatch. Each names its reason.
#[test]
fn newer_version_markers_read_as_newer_dataset_never_as_a_password_mismatch() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "newer-markers.vault");
    host(&mut v, "Marker fixture");
    let current = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    let plain = |d: &Document| serde_json::to_vec(&d.serializable()).unwrap();
    let reason_of = |r: std::result::Result<Document, SyncError>| {
        assert!(matches!(r, Err(SyncError::NewerDataset)));
        diag::take().reason
    };
    // Cloud document: a version above this reader's, and an unknown field.
    // (`serializable()` writes the version itself: 1 or 2 by snapshot
    // presence, so the future version is spelled through the JSON.)
    let mut version3: serde_json::Value = serde_json::from_slice(&plain(&current)).unwrap();
    version3["version"] = serde_json::json!(3);
    assert_eq!(
        reason_of(Document::decrypt(
            &envelope::seal(&serde_json::to_vec(&version3).unwrap(), b"pw", COLLECTION).unwrap(),
            b"pw",
            COLLECTION,
            NOW
        )),
        Some("validate.version")
    );
    let mut value: serde_json::Value = serde_json::from_slice(&plain(&current)).unwrap();
    value["items"][0]["future_field"] = serde_json::json!(1);
    assert_eq!(
        reason_of(Document::decrypt(
            &envelope::seal(&serde_json::to_vec(&value).unwrap(), b"pw", COLLECTION).unwrap(),
            b"pw",
            COLLECTION,
            NOW
        )),
        Some("decode.unknown_field")
    );
    // The ledger on this device: left by a newer build (a downgrade).
    let ledger: serde_json::Value = serde_json::from_slice(
        &json(&LedgerRef {
            version: 1,
            actor: ACTOR_A,
            etag: Some("\"r\""),
            document: current.serializable(),
        })
        .unwrap(),
    )
    .unwrap();
    for (edit, expected) in [
        (
            (|l: &mut serde_json::Value| l["version"] = serde_json::json!(2))
                as fn(&mut serde_json::Value),
            "ledger.version",
        ),
        (
            |l: &mut serde_json::Value| l["future_field"] = serde_json::json!(1),
            "ledger.unknown_field",
        ),
    ] {
        let mut l = ledger.clone();
        edit(&mut l);
        v.put(LEDGER, &serde_json::to_vec(&l).unwrap()).unwrap();
        diag::reset();
        assert!(matches!(
            Baseline::load(&v, COLLECTION, NOW + 1),
            Err(SyncError::NewerDataset)
        ));
        let notes = diag::take();
        assert_eq!(notes.reason, Some(expected));
        assert_eq!(notes.ledger, Some(true), "the ledger context is kept");
        assert_eq!(notes.first_contact, Some(false));
    }
    // The device's own journal: written by a newer build.
    v.put(
        LEDGER,
        &json(&LedgerRef {
            version: 1,
            actor: ACTOR_A,
            etag: Some("\"r\""),
            document: current.serializable(),
        })
        .unwrap(),
    )
    .unwrap();
    let stamp = Stamp::next(None, ACTOR_A, NOW).unwrap();
    let journal = |version: u32,
                   pending: serde_json::Value,
                   extra: Option<(&str, serde_json::Value)>| {
        let mut j = serde_json::json!({ "version": version, "actor": ACTOR_A, "clock": stamp, "pending": pending });
        if let Some((k, val)) = extra {
            j[k] = val;
        }
        serde_json::to_vec(&j).unwrap()
    };
    for (raw, expected) in [
        (
            journal(
                1,
                serde_json::json!({ "config-newer-feature-v1": stamp }),
                None,
            ),
            "journal.unknown_unit",
        ),
        (journal(2, serde_json::json!({}), None), "journal.version"),
        (
            journal(
                1,
                serde_json::json!({}),
                Some(("future_field", serde_json::json!(1))),
            ),
            "journal.unknown_field",
        ),
    ] {
        v.put(journal::RECORD, &raw).unwrap();
        diag::reset();
        assert!(matches!(
            Baseline::load(&v, COLLECTION, NOW + 1),
            Err(SyncError::NewerDataset)
        ));
        assert_eq!(diag::take().reason, Some(expected));
    }
    v.apply(&[RecordChange::Delete(journal::RECORD)]).unwrap();
    // A `config-*` record only a newer build writes, on this device.
    v.apply(&[RecordChange::Put(
        "config-unknown-future",
        b"synthetic-version",
    )])
    .unwrap();
    diag::reset();
    assert!(matches!(
        Document::empty(COLLECTION)
            .unwrap()
            .capture(&v, ACTOR_A, NOW + 1),
        Err(SyncError::NewerDataset)
    ));
    assert_eq!(diag::take().reason, Some("validate.unknown_record"));
}

/// Every `Invalid` names the check that rejected, so the run log of a
/// "password or data version mismatch" says which one: a wrong password is
/// `envelope.aead`, another dataset's header `envelope.header`, damage
/// `envelope.shape`/`decode.shape`, a ledger that belongs to another
/// collection `ledger.collection`, and so on. Genuine format errors stay
/// `Invalid`; only the reason is new.
#[test]
fn invalid_failures_name_the_check_that_rejected() {
    const PW: &[u8] = b"synthetic-reason-passphrase";
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "reasons.vault");
    let h = host(&mut v, "Reason fixture");
    let current = Document::empty(COLLECTION)
        .unwrap()
        .capture(&v, ACTOR_A, NOW)
        .unwrap();
    let sealed = current.encrypt(PW, NOW).unwrap();
    let plain = |d: &Document| serde_json::to_vec(&d.serializable()).unwrap();
    let seal = |bytes: &[u8]| envelope::seal(bytes, PW, COLLECTION).unwrap();
    let reason = |r: std::result::Result<(), SyncError>| {
        assert!(matches!(r, Err(SyncError::Invalid)), "{r:?}");
        diag::take().reason
    };
    let decrypt = |bytes: &[u8], pw: &[u8], collection: &str| {
        reason(Document::decrypt(bytes, pw, collection, NOW).map(|_| ()))
    };
    // Envelope.
    assert_eq!(
        decrypt(&sealed, b"synthetic-wrong-password", COLLECTION),
        Some("envelope.aead")
    );
    assert_eq!(decrypt(&sealed, PW, ACTOR_A), Some("envelope.header"));
    let mut bytes = sealed.clone();
    bytes[..8].copy_from_slice(b"HSPBKP01");
    assert_eq!(decrypt(&bytes, PW, COLLECTION), Some("envelope.header"));
    let mut bytes = sealed.clone();
    bytes.push(0);
    assert_eq!(decrypt(&bytes, PW, COLLECTION), Some("envelope.shape"));
    let mut bytes = sealed.clone();
    bytes[76] ^= 1;
    assert_eq!(decrypt(&bytes, PW, COLLECTION), Some("envelope.aead"));
    // Plaintext shape.
    assert_eq!(
        decrypt(&seal(b"not json"), PW, COLLECTION),
        Some("decode.shape")
    );
    let text = String::from_utf8(plain(&current)).unwrap();
    assert_eq!(
        decrypt(
            &seal(text.replace(COLLECTION, ACTOR_A).as_bytes()),
            PW,
            COLLECTION
        ),
        Some("decode.collection")
    );
    // Document validation.
    let validate = |d: &Document| reason(d.validate(NOW).map(|_| ()));
    let mut doc = current.clone();
    doc.version = 0;
    assert_eq!(validate(&doc), Some("validate.version"));
    let mut doc = current.clone();
    doc.items.reverse();
    assert_eq!(validate(&doc), Some("validate.order"));
    let mut doc = current.clone();
    doc.items
        .iter_mut()
        .find(|i| i.id == "catalog-order")
        .unwrap()
        .value = None;
    assert_eq!(validate(&doc), Some("validate.required_unit"));
    let mut doc = current.clone();
    doc.items
        .iter_mut()
        .find(|i| i.id == "catalog-order")
        .unwrap()
        .value
        .as_mut()
        .unwrap()
        .records
        .clear();
    assert_eq!(validate(&doc), Some("validate.order_keys"));
    let mut doc = current.clone();
    doc.items
        .iter_mut()
        .find(|i| i.id == h.id)
        .unwrap()
        .value
        .as_mut()
        .unwrap()
        .records
        .remove(&h.id);
    assert_eq!(validate(&doc), Some("validate.host_record"));
    let mut doc = current.clone();
    let stamp = Stamp::next(None, ACTOR_B, NOW).unwrap();
    doc.items.iter_mut().find(|i| i.id == h.id).unwrap().stamp = Stamp {
        unix_ms: stamp.unix_ms,
        logical: stamp.logical,
        actor: "not-opaque".into(),
    };
    assert_eq!(validate(&doc), Some("validate.stamp"));
    // A content this version cannot parse inside a unit it knows: the full
    // record validators run in the projection; the inner variant is named.
    let mut doc = current.clone();
    doc.items
        .iter_mut()
        .find(|i| i.id == h.id)
        .unwrap()
        .value
        .as_mut()
        .unwrap()
        .records
        .insert(
            "sftp-bookmarks-v1".into(),
            b"{\"version\":1,\"items\":[]}".to_vec(),
        );
    assert!(matches!(doc.validate(NOW), Err(SyncError::NewerDataset)));
    // Merge: equal stamps claiming two forms.
    let mut left = current.clone();
    let mut right = current.clone();
    let stamp = Stamp::next(None, ACTOR_B, NOW).unwrap();
    for (doc, name) in [(&mut left, "left"), (&mut right, "right")] {
        let item = doc.items.iter_mut().find(|i| i.id == h.id).unwrap();
        item.stamp = stamp.clone();
        let mut host: HostRecord =
            serde_json::from_slice(&item.value.as_ref().unwrap().records[&h.id]).unwrap();
        host.name = name.into();
        item.value
            .as_mut()
            .unwrap()
            .records
            .insert(h.id.clone(), serde_json::to_vec(&host).unwrap());
    }
    assert_eq!(
        reason(left.merge(&current, &right, NOW).map(|_| ())),
        Some("merge.equal_stamp")
    );
    // The ledger: another collection, garbage, a bad actor, a bad ETag.
    let ledger = |actor: &str, etag: Option<&str>, document: &Document| {
        json(&LedgerRef {
            version: 1,
            actor,
            etag,
            document: document.serializable(),
        })
        .unwrap_or_else(|_| unreachable!())
    };
    let mut doc = Document::empty(ACTOR_B).unwrap();
    doc.items = current.items.clone();
    v.put(LEDGER, &ledger(ACTOR_A, Some("\"r\""), &doc))
        .unwrap();
    assert_eq!(
        reason(Baseline::load(&v, COLLECTION, NOW + 1).map(|_| ())),
        Some("ledger.collection")
    );
    v.put(LEDGER, b"{not json").unwrap();
    assert_eq!(
        reason(Baseline::load(&v, COLLECTION, NOW + 1).map(|_| ())),
        Some("ledger.shape")
    );
    v.put(LEDGER, &ledger("not-opaque", Some("\"r\""), &current))
        .unwrap();
    assert_eq!(
        reason(Baseline::load(&v, COLLECTION, NOW + 1).map(|_| ())),
        Some("ledger.actor")
    );
    v.put(LEDGER, &ledger(ACTOR_A, Some("unquoted"), &current))
        .unwrap();
    // The journal: garbage, version 0, a stamp under another actor.
    v.put(LEDGER, &ledger(ACTOR_A, Some("\"r\""), &current))
        .unwrap();
    let stamp = Stamp::next(None, ACTOR_A, NOW).unwrap();
    for (raw, expected) in [
        (b"{not json".to_vec(), "journal.shape"),
        (
            serde_json::to_vec(&serde_json::json!({ "version": 0, "actor": ACTOR_A, "clock": stamp, "pending": {} })).unwrap(),
            "journal.version",
        ),
        (
            serde_json::to_vec(&serde_json::json!({ "version": 1, "actor": ACTOR_A, "clock": stamp, "pending": { "catalog-order": Stamp::next(None, ACTOR_B, NOW - 1).unwrap() } })).unwrap(),
            "journal.pending_actor",
        ),
    ] {
        v.put(journal::RECORD, &raw).unwrap();
        assert_eq!(reason(Baseline::load(&v, COLLECTION, NOW + 1).map(|_| ())), Some(expected));
    }
    // A retained revision that no longer hashes to its id.
    let mut value: serde_json::Value = serde_json::from_slice(&plain(&current)).unwrap();
    value["version"] = serde_json::json!(2);
    value["snapshots"] = serde_json::json!([{
        "id": "0".repeat(64),
        "unix_ms": NOW,
        "items": serde_json::from_slice::<serde_json::Value>(&serde_json::to_vec(&current.items).unwrap()).unwrap(),
    }]);
    assert_eq!(
        reason(Document::decode(&serde_json::to_vec(&value).unwrap(), COLLECTION, NOW).map(|_| ())),
        Some("validate.snapshot")
    );
}

#[path = "improvements_tests.rs"]
mod improvements;
