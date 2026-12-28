use super::*;
use crate::{AuthMethod, Credential, HostRecord};
fn host(v: &mut Vault, name: &str) -> HostRecord {
    Repository::new(v)
        .save(
            HostRecord::new(
                name.into(),
                "fixture.example.test".into(),
                "fixture".into(),
                AuthMethod::Password,
            ),
            Some(Credential {
                secret: format!("synthetic-{name}-credential"),
                passphrase: None,
            }),
        )
        .unwrap()
}
fn selections(preview: &Preview) -> Vec<String> {
    preview
        .items
        .iter()
        .filter(|i| i.default_incoming)
        .map(|i| i.id.clone())
        .collect()
}
#[test]
fn allowlisted_snapshot_excludes_device_tasks_drafts_writer_and_secret_previews() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = Vault::create(&dir.path().join("config.vault"), b"synthetic-master").unwrap();
    let h = host(&mut v, "fixture");
    for key in [
        "local-task-private",
        "local-explorer-owner-v1-fixture",
        "device-command-history-writer-v1",
        "draft-orphan",
        "local-preview-private",
        crate::google_drive_account::RECORD,
    ] {
        v.put(key, b"synthetic-excluded-body").unwrap();
    }
    let snapshot = Snapshot::capture(&v).unwrap();
    assert!(!snapshot.records.keys().any(|key| key.starts_with("local-")
        || key.starts_with("draft-")
        || key == "device-command-history-writer-v1"));
    let preview = preview(&v, &snapshot, "merge").unwrap();
    let json = serde_json::to_string(&preview).unwrap();
    assert!(!json.contains("synthetic-fixture-credential"));
    assert!(preview.items.iter().any(|i| i.id == h.id));
    let mut oversized = Vec::new();
    oversized.extend_from_slice(&1u32.to_be_bytes());
    oversized.extend_from_slice(&1u32.to_be_bytes());
    oversized.extend_from_slice(&u32::MAX.to_be_bytes());
    assert!(Snapshot::read(&mut oversized.as_slice()).is_err());
}
#[test]
fn encrypted_file_roundtrip_never_overwrites_existing_or_leaks_secret() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = Vault::create(&dir.path().join("source.vault"), b"synthetic-master").unwrap();
    host(&mut v, "roundtrip");
    let source = Snapshot::capture(&v).unwrap();
    let path = dir.path().join("complete.hspbackup");
    source
        .write_encrypted(&path, b"synthetic-backup-password")
        .unwrap();
    let bytes = std::fs::read(&path).unwrap();
    assert!(
        !bytes
            .windows(b"synthetic-roundtrip-credential".len())
            .any(|w| w == b"synthetic-roundtrip-credential")
    );
    let loaded = Snapshot::read_encrypted(&path, b"synthetic-backup-password").unwrap();
    assert_eq!(source.revision(&v), loaded.revision(&v));
    assert!(
        source
            .write_encrypted(&path, b"synthetic-another-password")
            .is_err()
    );
    assert_eq!(std::fs::read(&path).unwrap(), bytes);
    assert!(Snapshot::read_encrypted(&path, b"synthetic-wrong-password").is_err());
}
#[test]
fn merge_defaults_keep_local_conflicts_and_import_new_host_with_independent_credentials() {
    let dir = tempfile::tempdir().unwrap();
    let mut local =
        Vault::create(&dir.path().join("local.vault"), b"synthetic-local-master").unwrap();
    let first = host(&mut local, "local-first");
    let second = host(&mut local, "local-only");
    let mut remote =
        Vault::create(&dir.path().join("remote.vault"), b"synthetic-remote-master").unwrap();
    let mut different = first.clone();
    different.name = "incoming-conflict".into();
    Repository::new(&mut remote)
        .save(
            different,
            Some(Credential {
                secret: "synthetic-incoming-conflict-secret".into(),
                passphrase: None,
            }),
        )
        .unwrap();
    let third = host(&mut remote, "incoming-new");
    local
        .put("local-task-preserved", b"synthetic-device-state")
        .unwrap();
    let incoming = Snapshot::capture(&remote).unwrap();
    let p = preview(&local, &incoming, "merge").unwrap();
    assert!(
        !p.items
            .iter()
            .find(|i| i.id == first.id)
            .unwrap()
            .default_incoming
    );
    assert!(
        !p.items
            .iter()
            .find(|i| i.id == second.id)
            .unwrap()
            .default_incoming
    );
    let plan = prepare_restore(
        &local,
        &incoming,
        &p.vault_scope,
        &p.revision,
        &selections(&p),
    )
    .unwrap();
    plan.commit(&mut local).unwrap();
    assert_ne!(local.instance_id(), p.vault_scope);
    let repo = Repository::new(&mut local);
    assert_eq!(repo.host(&first.id).unwrap().unwrap().name, "local-first");
    assert!(repo.host(&second.id).unwrap().is_some());
    assert_ne!(
        repo.host(&third.id).unwrap().unwrap().credential_id,
        third.credential_id
    );
    assert_eq!(
        repo.credential(&third.id).unwrap().unwrap().secret,
        "synthetic-incoming-new-credential"
    );
    assert_eq!(
        local
            .get("local-task-preserved")
            .unwrap()
            .unwrap()
            .as_slice(),
        b"synthetic-device-state"
    );
    assert!(
        prepare_restore(
            &local,
            &incoming,
            &p.vault_scope,
            &p.revision,
            &selections(&p)
        )
        .is_err()
    );
}
#[test]
fn replace_removes_only_selected_formal_units_and_keeps_local_drafts() {
    let dir = tempfile::tempdir().unwrap();
    let mut local = Vault::create(&dir.path().join("local.vault"), b"synthetic-master").unwrap();
    let old = host(&mut local, "old");
    let draft = HostRecord::new(
        "synthetic draft".into(),
        "draft.example.test".into(),
        "fixture".into(),
        AuthMethod::Password,
    );
    Repository::new(&mut local)
        .save_draft(&crate::HostDraft {
            host: draft.clone(),
            credential: None,
            proxy_credential: None,
        })
        .unwrap();
    let draft_key = format!("draft-{}", draft.id);
    let draft_before = local.get(&draft_key).unwrap().unwrap();
    let remote =
        Vault::create(&dir.path().join("remote.vault"), b"synthetic-remote-master").unwrap();
    let incoming = Snapshot::capture(&remote).unwrap();
    let p = preview(&local, &incoming, "replace").unwrap();
    prepare_restore(
        &local,
        &incoming,
        &p.vault_scope,
        &p.revision,
        &selections(&p),
    )
    .unwrap()
    .commit(&mut local)
    .unwrap();
    assert!(Repository::new(&mut local).list().unwrap().is_empty());
    assert!(local.get(&old.id).unwrap().is_none());
    assert!(
        local
            .get(old.credential_id.as_deref().unwrap())
            .unwrap()
            .is_none()
    );
    assert_eq!(
        local.get(&draft_key).unwrap().unwrap().as_slice(),
        draft_before.as_slice()
    );
    assert_eq!(
        Repository::new(&mut local).drafts().unwrap()[0].host.id,
        draft.id
    );
}
#[test]
fn phantom_external_record_is_rejected_and_sql_failure_keeps_all_source_rows() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("local.vault");
    let mut local = Vault::create(&path, b"synthetic-master").unwrap();
    let old = host(&mut local, "old");
    let mut remote =
        Vault::create(&dir.path().join("remote.vault"), b"synthetic-remote-master").unwrap();
    host(&mut remote, "new");
    let incoming = Snapshot::capture(&remote).unwrap();
    let p = preview(&local, &incoming, "replace").unwrap();
    let plan = prepare_restore(
        &local,
        &incoming,
        &p.vault_scope,
        &p.revision,
        &selections(&p),
    )
    .unwrap();
    let mut other = Vault::open(&path, b"synthetic-master").unwrap();
    other
        .put(
            &format!("trust-{}", "a".repeat(64)),
            format!("SHA256:{}", "A".repeat(43)).as_bytes(),
        )
        .unwrap();
    assert!(matches!(plan.commit(&mut local), Err(BackupError::Changed)));
    let p = preview(&local, &incoming, "replace").unwrap();
    let plan = prepare_restore(
        &local,
        &incoming,
        &p.vault_scope,
        &p.revision,
        &selections(&p),
    )
    .unwrap();
    local.db.execute_batch("CREATE TEMP TRIGGER reject_restore BEFORE INSERT ON records WHEN NEW.id GLOB 'credential-*' BEGIN SELECT RAISE(FAIL, 'synthetic restore failure'); END;").unwrap();
    assert!(plan.commit(&mut local).is_err());
    assert_eq!(local.instance_id(), p.vault_scope);
    assert_eq!(
        Repository::new(&mut local)
            .host(&old.id)
            .unwrap()
            .unwrap()
            .name,
        "old"
    );
}
#[test]
fn restore_history_merges_clear_epochs_instead_of_resurrecting_old_commands() {
    let dir = tempfile::tempdir().unwrap();
    let mut local = Vault::create(&dir.path().join("history.vault"), b"synthetic-master").unwrap();
    let h = host(&mut local, "history");
    crate::command_history::HistoryRepository::new(&mut local)
        .record_qualified(&h.id, "printf synthetic-history-before-clear")
        .unwrap();
    let incoming = Snapshot::capture(&local).unwrap();
    crate::command_history::HistoryRepository::new(&mut local)
        .clear(None)
        .unwrap();
    let p = preview(&local, &incoming, "merge").unwrap();
    prepare_restore(
        &local,
        &incoming,
        &p.vault_scope,
        &p.revision,
        &[HISTORY.into()],
    )
    .unwrap()
    .commit(&mut local)
    .unwrap();
    let payload = crate::command_history::HistoryRepository::new(&mut local)
        .export_payload()
        .unwrap();
    assert!(
        !std::str::from_utf8(&payload)
            .unwrap()
            .contains("synthetic-history-before-clear")
    );
}
#[test]
fn jump_route_trust_records_are_backed_up_validated_and_restored() {
    let dir = tempfile::tempdir().unwrap();
    let mut v = Vault::create(&dir.path().join("source.vault"), b"synthetic-master").unwrap();
    host(&mut v, "jump-user");
    // A vault that ever pinned a key through a jump host holds a
    // `trust-jump-*` route record next to its direct `trust-*` pins.
    let direct = format!("trust-{}", "1".repeat(64));
    let jump = format!("trust-jump-{}", "2".repeat(64));
    v.put(&direct, format!("SHA256:{}", "A".repeat(43)).as_bytes())
        .unwrap();
    v.put(&jump, format!("SHA256:{}", "B".repeat(43)).as_bytes())
        .unwrap();
    // Regression: capture used to reject the jump route shape outright with
    // BackupError::Capacity ("配置备份超过安全容量"), so every summary,
    // export and restore of such a vault failed permanently.
    let snapshot = Snapshot::capture(&v).unwrap();
    assert!(snapshot.records.contains_key(&direct));
    assert!(snapshot.records.contains_key(&jump));
    let path = dir.path().join("jump-route.hspbackup");
    snapshot
        .write_encrypted(&path, b"synthetic-backup-secret")
        .unwrap();
    let loaded = Snapshot::read_encrypted(&path, b"synthetic-backup-secret").unwrap();
    assert_eq!(snapshot.revision(&v), loaded.revision(&v));
    let p = preview(&v, &loaded, "merge").unwrap();
    let jump_item = p.items.iter().find(|i| i.id == jump).unwrap();
    assert_eq!(jump_item.category, "主机密钥信任");
    assert!(jump_item.label.starts_with("跳板链服务器信任"));
    assert!(
        p.items
            .iter()
            .find(|i| i.id == direct)
            .unwrap()
            .label
            .starts_with("服务器信任")
    );
    // Restoring the trust units into a fresh vault must preserve the pinned
    // fingerprints exactly; trust decisions are user data, not cache.
    let mut fresh = Vault::create(&dir.path().join("fresh.vault"), b"synthetic-fresh").unwrap();
    let p = preview(&fresh, &loaded, "merge").unwrap();
    let selection: Vec<String> = p
        .items
        .iter()
        .filter(|i| trust_key(&i.id))
        .map(|i| i.id.clone())
        .collect();
    assert_eq!(selection.len(), 2);
    prepare_restore(&fresh, &loaded, &p.vault_scope, &p.revision, &selection)
        .unwrap()
        .commit(&mut fresh)
        .unwrap();
    assert_eq!(
        fresh.get(&direct).unwrap().unwrap().as_slice(),
        format!("SHA256:{}", "A".repeat(43)).as_bytes()
    );
    assert_eq!(
        fresh.get(&jump).unwrap().unwrap().as_slice(),
        format!("SHA256:{}", "B".repeat(43)).as_bytes()
    );
    // Unknown trust-* shapes are still refused instead of silently dropped
    // from a purported complete backup.
    v.put("trust-unknown-shape", b"SHA256:opaque").unwrap();
    assert!(matches!(Snapshot::capture(&v), Err(BackupError::Capacity)));
}
#[test]
fn unknown_namespaces_and_broken_jump_references_are_rejected_without_writes() {
    let dir = tempfile::tempdir().unwrap();
    let mut local = Vault::create(&dir.path().join("local.vault"), b"synthetic-master").unwrap();
    let h = host(&mut local, "fixture");
    let before = Snapshot::capture(&local).unwrap();
    let mut invalid = before.clone();
    invalid.records.insert(
        "local-editor-private".into(),
        Arc::new(Zeroizing::new(b"synthetic-body".to_vec())),
    );
    assert!(invalid.validate().is_err());
    let mut invalid = before.clone();
    let mut bad = h.clone();
    bad.jump_host_id = Some(format!("host-{}", "f".repeat(32)));
    invalid.records.insert(h.id.clone(), json(&bad).unwrap());
    assert!(invalid.validate().is_err());
    assert_eq!(
        Snapshot::capture(&local).unwrap().revision(&local),
        before.revision(&local)
    );
}
/// Quick commands are a GLOBALS record: the encrypted backup carries it, the
/// restore preview labels it with the number of entries a caller would see
/// (tombstones excluded) and never with command text, and a restore into a
/// fresh vault keeps every field, the display order and the tombstones.
#[test]
fn quick_commands_round_trip_through_the_encrypted_backup_with_fields_and_order_intact() {
    use crate::quick_commands::{QuickCommand, QuickCommandRepository, RECORD};
    let dir = tempfile::tempdir().unwrap();
    let mut v = Vault::create(&dir.path().join("source.vault"), b"synthetic-master").unwrap();
    let h = host(&mut v, "quick");
    let entry = |id: &str, host: Option<String>, sort_order: u32| QuickCommand {
        id: id.into(),
        name: format!("按钮 {id}"),
        command: format!("private-command-{id} "),
        group_name: "查看".into(),
        host_id: host,
        send_enter: false,
        sort_order,
        updated_at: 0,
    };
    let mut repo = QuickCommandRepository::new(&mut v);
    let scoped = repo.upsert(entry("scoped", Some(h.id.clone()), 0)).unwrap();
    repo.upsert(entry("g-2", None, 2)).unwrap();
    let first = repo.upsert(entry("g-1", None, 1)).unwrap();
    repo.delete("g-2").unwrap();
    let expected = repo.list().unwrap();
    assert_eq!(expected.len(), 2);
    assert!(expected[0] == first, "display order: global by sort_order");
    assert!(expected[1] == scoped, "then the host-scoped entry");
    let snapshot = Snapshot::capture(&v).unwrap();
    assert!(snapshot.records.contains_key(RECORD));
    let path = dir.path().join("quick.hspbackup");
    snapshot
        .write_encrypted(&path, b"synthetic-backup-password")
        .unwrap();
    let loaded = Snapshot::read_encrypted(&path, b"synthetic-backup-password").unwrap();
    assert_eq!(snapshot.revision(&v), loaded.revision(&v));
    // The preview of the same source labels the unit and counts live entries.
    let p = preview(&v, &loaded, "merge").unwrap();
    let item = p.items.iter().find(|i| i.id == RECORD).unwrap();
    assert_eq!(item.label, "快捷命令");
    assert_eq!(item.category, "用户配置");
    assert_eq!(item.state, "same");
    assert!(!item.sensitive_change);
    let summary = item.local_summary.as_deref().unwrap();
    assert!(summary.starts_with("快捷命令 2 条"), "{summary}");
    assert!(
        !serde_json::to_string(&p)
            .unwrap()
            .contains("private-command")
    );
    // A fresh vault sees it as added, default-incoming, and restoring it
    // writes the record byte for byte: fields, order and tombstones intact.
    let mut fresh = Vault::create(&dir.path().join("fresh.vault"), b"synthetic-fresh").unwrap();
    assert!(
        QuickCommandRepository::new(&mut fresh)
            .list()
            .unwrap()
            .is_empty()
    );
    let p = preview(&fresh, &loaded, "merge").unwrap();
    let item = p.items.iter().find(|i| i.id == RECORD).unwrap();
    assert_eq!(item.state, "added");
    assert!(item.default_incoming && item.incoming_present && !item.local_present);
    assert!(
        item.incoming_summary
            .as_deref()
            .unwrap()
            .starts_with("快捷命令 2 条")
    );
    prepare_restore(
        &fresh,
        &loaded,
        &p.vault_scope,
        &p.revision,
        &[RECORD.into()],
    )
    .unwrap()
    .commit(&mut fresh)
    .unwrap();
    assert_eq!(
        fresh.get(RECORD).unwrap().unwrap().as_slice(),
        snapshot.records[RECORD].as_slice()
    );
    let restored = QuickCommandRepository::new(&mut fresh).list().unwrap();
    assert_eq!(restored.len(), 2);
    for (a, e) in restored.iter().zip(&expected) {
        assert_eq!(a.id, e.id);
        assert!(a == e, "entry {} differs", a.id);
    }
    assert_eq!(
        ids_of(
            &QuickCommandRepository::new(&mut fresh)
                .list_for_host(Some(&h.id))
                .unwrap()
        ),
        ["g-1", "scoped"]
    );
    // Keeping the local (empty) side leaves the device's own state alone.
    let mut kept = Vault::create(&dir.path().join("kept.vault"), b"synthetic-kept").unwrap();
    let p = preview(&kept, &loaded, "merge").unwrap();
    prepare_restore(
        &kept,
        &loaded,
        &p.vault_scope,
        &p.revision,
        std::slice::from_ref(&h.id),
    )
    .unwrap()
    .commit(&mut kept)
    .unwrap();
    assert!(kept.get(RECORD).unwrap().is_none());
    // An unreadable stored record fails capture loudly instead of vanishing
    // from a purported complete backup.
    v.put(RECORD, br#"{"version":2,"items":[]}"#).unwrap();
    assert!(matches!(Snapshot::capture(&v), Err(BackupError::Invalid)));
}
fn ids_of(items: &[crate::quick_commands::QuickCommand]) -> Vec<String> {
    items.iter().map(|i| i.id.clone()).collect()
}
/// A backup that carries quick commands keeps the ordinary defaults: replace
/// pre-selects the backup's record over the device's own entries, merge keeps
/// the local conflict, and a device without any imports them in both modes.
/// Only a backup without the record — the plaintext file — is exempt from the
/// replace-mode removal default (see plaintext.rs).
#[test]
fn encrypted_backup_with_quick_commands_keeps_the_replace_and_merge_defaults() {
    use crate::quick_commands::{QuickCommand, QuickCommandRepository, RECORD};
    let dir = tempfile::tempdir().unwrap();
    let entry = |id: &str, sort_order: u32| QuickCommand {
        id: id.into(),
        name: format!("按钮 {id}"),
        command: format!("printf {id}-body"),
        group_name: "查看".into(),
        host_id: None,
        send_enter: false,
        sort_order,
        updated_at: 0,
    };
    let mut local =
        Vault::create(&dir.path().join("local.vault"), b"synthetic-local-master").unwrap();
    host(&mut local, "local");
    QuickCommandRepository::new(&mut local)
        .upsert(entry("local-entry", 0))
        .unwrap();
    let mut remote =
        Vault::create(&dir.path().join("remote.vault"), b"synthetic-remote-master").unwrap();
    host(&mut remote, "remote");
    QuickCommandRepository::new(&mut remote)
        .upsert(entry("backup-a", 1))
        .unwrap();
    QuickCommandRepository::new(&mut remote)
        .upsert(entry("backup-b", 0))
        .unwrap();
    let incoming = Snapshot::capture(&remote).unwrap();
    let fresh = Vault::create(&dir.path().join("fresh.vault"), b"synthetic-fresh").unwrap();
    for mode in ["merge", "replace"] {
        let p = preview(&local, &incoming, mode).unwrap();
        let item = p.items.iter().find(|i| i.id == RECORD).unwrap();
        assert_eq!(item.state, "conflict", "{mode}");
        assert_eq!(item.default_incoming, mode == "replace", "{mode}");
        assert_eq!(
            selections(&p).contains(&RECORD.to_owned()),
            mode == "replace",
            "{mode}"
        );
        let p = preview(&fresh, &incoming, mode).unwrap();
        let item = p.items.iter().find(|i| i.id == RECORD).unwrap();
        assert_eq!(item.state, "added", "{mode}");
        assert!(item.default_incoming, "{mode}");
        assert!(selections(&p).contains(&RECORD.to_owned()), "{mode}");
    }
    // Replace with the default selection swaps the device's entries for the
    // backup's record byte for byte, display order included.
    let p = preview(&local, &incoming, "replace").unwrap();
    prepare_restore(
        &local,
        &incoming,
        &p.vault_scope,
        &p.revision,
        &selections(&p),
    )
    .unwrap()
    .commit(&mut local)
    .unwrap();
    assert_eq!(
        local.get(RECORD).unwrap().unwrap().as_slice(),
        incoming.records[RECORD].as_slice()
    );
    assert_eq!(
        ids_of(&QuickCommandRepository::new(&mut local).list().unwrap()),
        ["backup-b", "backup-a"]
    );
    // Merge with the default selection keeps the device's own entries.
    let mut other = Vault::create(&dir.path().join("merge.vault"), b"synthetic-merge").unwrap();
    host(&mut other, "merge");
    QuickCommandRepository::new(&mut other)
        .upsert(entry("other-entry", 0))
        .unwrap();
    let p = preview(&other, &incoming, "merge").unwrap();
    assert!(!selections(&p).contains(&RECORD.to_owned()));
    prepare_restore(
        &other,
        &incoming,
        &p.vault_scope,
        &p.revision,
        &selections(&p),
    )
    .unwrap()
    .commit(&mut other)
    .unwrap();
    assert_eq!(
        ids_of(&QuickCommandRepository::new(&mut other).list().unwrap()),
        ["other-entry"]
    );
}
