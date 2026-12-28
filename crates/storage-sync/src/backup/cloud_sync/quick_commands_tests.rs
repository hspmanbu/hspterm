//! Quick commands through the real exchange: capture, entry-level three-way
//! merge with tombstones, apply on every device. None of these may report a
//! divergence: a quick-command document cannot carry a conflict copy.
use super::*;
use crate::quick_commands::{
    Entry, QuickCommand, QuickCommandRepository, RECORD as QUICK, TOMBSTONE_RETENTION_MS,
};

const COLLECTION: &str = "0123456789abcdef0123456789abcdef";
const PW: &[u8] = b"synthetic-quick-sync";
const DAY: u64 = 24 * 60 * 60 * 1000;
const MINUTE: u64 = 60_000;

fn vault(dir: &std::path::Path, name: &str) -> Vault {
    Vault::create(&dir.join(name), b"synthetic-quick-fixture-master").unwrap()
}
fn entry(id: &str, host: Option<String>, sort_order: u32) -> QuickCommand {
    QuickCommand {
        id: id.into(),
        name: format!("按钮 {id}"),
        command: format!("printf private-quick-command-{id}"),
        group_name: "监控".into(),
        host_id: host,
        send_enter: true,
        sort_order,
        updated_at: 0,
    }
}
fn ids(v: &mut Vault) -> Vec<String> {
    QuickCommandRepository::new(v)
        .list()
        .unwrap()
        .into_iter()
        .map(|q| q.id)
        .collect()
}
fn stored_document(v: &Vault) -> crate::quick_commands::Document {
    crate::quick_commands::parse(&v.get(QUICK).unwrap().unwrap()).unwrap()
}
/// Rewrites the stored document through `edit` and journals it like any other
/// configuration write, so a fixture can pin exact entry times.
fn rewrite(v: &mut Vault, edit: impl FnOnce(&mut [Entry])) {
    let mut document = stored_document(v);
    edit(document.items_mut());
    let raw = crate::quick_commands::encode(&document).unwrap();
    v.put(QUICK, &raw).unwrap();
}
fn set_updated_at(v: &mut Vault, id: &str, updated_at: u64) {
    rewrite(v, |items| {
        for item in items {
            if let Entry::Live(item) = item
                && item.id == id
            {
                item.updated_at = updated_at;
            }
        }
    });
}
/// One full exchange on `v` against the shared `cloud`. Returns whether the
/// round published a new document. Panics on a divergence.
fn exchange_round(v: &mut Vault, cloud: &mut Option<(EntityTag, Vec<u8>)>, now: u64) -> bool {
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
    assert!(
        summary.diverged.is_empty(),
        "quick commands never diverge: {:?}",
        summary.diverged
    );
    assert_eq!(summary.conflicts, 0);
    match step {
        ExchangeStep::Upload(upload) => {
            let ciphertext = upload.ciphertext().to_vec();
            let etag = EntityTag::parse(&format!("\"revision-{now}\"")).unwrap();
            let acknowledged = upload.acknowledge(etag.clone());
            baseline
                .prepare_acknowledged(v, &proposal, &acknowledged, now + 4)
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
}
fn cloud_quick(
    cloud: &Option<(EntityTag, Vec<u8>)>,
    now: u64,
) -> Option<crate::quick_commands::Document> {
    let document = Document::decrypt(&cloud.as_ref().unwrap().1, PW, COLLECTION, now).unwrap();
    document
        .items
        .iter()
        .find(|i| i.id == QUICK)
        .and_then(|i| i.value.as_ref())
        .and_then(|b| b.records.get(QUICK))
        .map(|r| crate::quick_commands::parse(r).unwrap())
}
fn tombstone(document: &crate::quick_commands::Document, id: &str) -> Option<u64> {
    match document.get(id)? {
        Entry::Deleted(t) => Some(t.deleted_at),
        Entry::Live(_) => None,
    }
}
/// Shared history: A publishes `entries`, B adopts them, both devices then
/// run with a mutation journal. Returns the time base the test continues at.
fn shared_baseline(
    a: &mut Vault,
    b: &mut Vault,
    cloud: &mut Option<(EntityTag, Vec<u8>)>,
    entries: &[&str],
) -> u64 {
    let t0 = journal::now_millis().unwrap();
    let mut repo = QuickCommandRepository::new(a);
    for (index, id) in entries.iter().enumerate() {
        repo.upsert(entry(id, None, index as u32)).unwrap();
    }
    assert!(exchange_round(a, cloud, t0));
    assert!(!exchange_round(b, cloud, t0 + 10));
    assert_eq!(ids(b), entries);
    journal::enable(a).unwrap();
    journal::enable(b).unwrap();
    assert!(!exchange_round(a, cloud, t0 + 20));
    assert!(!exchange_round(b, cloud, t0 + 30));
    t0
}

#[test]
fn two_devices_adding_entries_keep_both_after_the_merge() {
    let t0 = journal::now_millis().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "a.vault");
    let mut b = vault(dir.path(), "b.vault");
    let mut cloud = None;
    // Each device starts alone with one entry of its own; neither is pristine.
    QuickCommandRepository::new(&mut a)
        .upsert(entry("from-a", None, 0))
        .unwrap();
    QuickCommandRepository::new(&mut b)
        .upsert(entry("from-b", None, 1))
        .unwrap();
    assert!(exchange_round(&mut a, &mut cloud, t0));
    // First contact for B against A's dataset: a three-way merge with an
    // empty ancestor keeps both additions.
    assert!(exchange_round(&mut b, &mut cloud, t0 + 10));
    let merged = cloud_quick(&cloud, t0 + 10).unwrap();
    assert_eq!(merged.live_count(), 2);
    assert_eq!(ids(&mut b), ["from-a", "from-b"]);
    assert_eq!(ids(&mut a), ["from-a"]);
    // A reads the merged document back and materializes it unchanged.
    assert!(!exchange_round(&mut a, &mut cloud, t0 + 20));
    assert_eq!(ids(&mut a), ["from-a", "from-b"]);
    assert_eq!(
        a.get(QUICK).unwrap().unwrap().as_slice(),
        b.get(QUICK).unwrap().unwrap().as_slice()
    );
    assert!(!exchange_round(&mut b, &mut cloud, t0 + 30));
    // The wire carries the unit as one record under its own ID.
    let document = Document::decrypt(&cloud.as_ref().unwrap().1, PW, COLLECTION, t0 + 30).unwrap();
    let item = document.items.iter().find(|i| i.id == QUICK).unwrap();
    assert_eq!(item.value.as_ref().unwrap().records.len(), 1);
    assert!(item.value.as_ref().unwrap().records.contains_key(QUICK));
}

#[test]
fn a_device_without_quick_commands_adopts_the_cloud_entries() {
    let t0 = journal::now_millis().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "a.vault");
    let mut b = vault(dir.path(), "b.vault");
    let mut cloud = None;
    let saved = QuickCommandRepository::new(&mut a)
        .upsert(entry("cloud-x", None, 0))
        .unwrap();
    assert!(exchange_round(&mut a, &mut cloud, t0));
    // A fresh installation is pristine: the cloud document is adopted whole.
    assert!(!exchange_round(&mut b, &mut cloud, t0 + 10));
    let adopted = QuickCommandRepository::new(&mut b).list().unwrap();
    assert_eq!(adopted.len(), 1);
    assert!(adopted[0] == saved, "every field travels");
    assert_eq!(
        a.get(QUICK).unwrap().unwrap().as_slice(),
        b.get(QUICK).unwrap().unwrap().as_slice()
    );
    assert!(!exchange_round(&mut b, &mut cloud, t0 + 20));
    // The journal sees the record as an ordinary sync-visible global.
    journal::enable(&mut b).unwrap();
    let journal: serde_json::Value =
        serde_json::from_slice(&b.get(journal::RECORD).unwrap().unwrap()).unwrap();
    assert!(journal["pending"].get(QUICK).is_some());
    assert!(!journal.to_string().contains("private-quick-command"));
}

#[test]
fn one_sided_edits_and_deletions_propagate_without_reviving_the_entry() {
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "a.vault");
    let mut b = vault(dir.path(), "b.vault");
    let mut cloud = None;
    let t0 = shared_baseline(&mut a, &mut b, &mut cloud, &["x", "y"]);
    // A renames x; B did not touch it: the newer form is taken.
    let mut renamed = entry("x", None, 0);
    renamed.name = "重命名".into();
    QuickCommandRepository::new(&mut a).upsert(renamed).unwrap();
    assert!(exchange_round(&mut a, &mut cloud, t0 + 100));
    // B only pulls the rename: nothing to publish.
    assert!(!exchange_round(&mut b, &mut cloud, t0 + 200));
    let renamed = QuickCommandRepository::new(&mut b).list().unwrap()[0].clone();
    assert_eq!(renamed.id, "x");
    assert_eq!(renamed.name, "重命名");
    // A deletes x; B still holds it unchanged: the deletion wins and B's
    // record keeps the tombstone, so B cannot publish x again later.
    assert!(!exchange_round(&mut b, &mut cloud, t0 + 300));
    QuickCommandRepository::new(&mut a).delete("x").unwrap();
    let deleted_at = tombstone(&stored_document(&a), "x").unwrap();
    assert!(exchange_round(&mut a, &mut cloud, t0 + 400));
    assert!(!exchange_round(&mut b, &mut cloud, t0 + 500));
    assert_eq!(ids(&mut b), ["y"]);
    assert_eq!(tombstone(&stored_document(&b), "x"), Some(deleted_at));
    let cloud_doc = cloud_quick(&cloud, t0 + 500).unwrap();
    assert_eq!(cloud_doc.live_count(), 1);
    assert_eq!(tombstone(&cloud_doc, "x"), Some(deleted_at));
    assert!(!exchange_round(&mut b, &mut cloud, t0 + 600));
    assert_eq!(cloud_quick(&cloud, t0 + 600).unwrap().live_count(), 1);
    // Re-creating the ID on B revives it on every device.
    let revived = QuickCommandRepository::new(&mut b)
        .upsert(entry("x", None, 7))
        .unwrap();
    assert!(revived.updated_at >= deleted_at);
    assert!(tombstone(&stored_document(&b), "x").is_none());
    assert!(exchange_round(&mut b, &mut cloud, t0 + 700));
    assert!(!exchange_round(&mut a, &mut cloud, t0 + 800));
    assert_eq!(ids(&mut a), ["y", "x"]);
    assert_eq!(ids(&mut b), ["y", "x"]);
}

#[test]
fn both_sided_edits_take_the_later_updated_at_and_never_diverge() {
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "a.vault");
    let mut b = vault(dir.path(), "b.vault");
    let mut cloud = None;
    let t0 = shared_baseline(&mut a, &mut b, &mut cloud, &["x"]);
    // Both edit the same entry: no conflict copy is possible inside the
    // document, so the later `updated_at` wins whichever device wrote it.
    let mut later = entry("x", None, 0);
    later.name = "B 稍后".into();
    QuickCommandRepository::new(&mut b).upsert(later).unwrap();
    set_updated_at(&mut b, "x", t0 + 5 * MINUTE);
    let mut earlier = entry("x", None, 0);
    earlier.name = "A 较早".into();
    QuickCommandRepository::new(&mut a).upsert(earlier).unwrap();
    set_updated_at(&mut a, "x", t0 + 4 * MINUTE);
    assert!(exchange_round(&mut a, &mut cloud, t0 + 1_000));
    assert!(exchange_round(&mut b, &mut cloud, t0 + 2_000));
    let merged = cloud_quick(&cloud, t0 + 2_000).unwrap();
    let Entry::Live(winner) = merged.get("x").unwrap() else {
        panic!("x stays live");
    };
    assert_eq!(winner.name, "B 稍后");
    assert_eq!(winner.updated_at, t0 + 5 * MINUTE);
    // A converges to the same form without publishing anything.
    assert!(!exchange_round(&mut a, &mut cloud, t0 + 3_000));
    assert_eq!(
        QuickCommandRepository::new(&mut a).list().unwrap()[0].name,
        "B 稍后"
    );
    // The other way round: A's edit is the later one.
    let mut later = entry("x", None, 0);
    later.name = "A 稍后".into();
    QuickCommandRepository::new(&mut a).upsert(later).unwrap();
    set_updated_at(&mut a, "x", t0 + 20 * MINUTE);
    let mut earlier = entry("x", None, 0);
    earlier.name = "B 较早".into();
    QuickCommandRepository::new(&mut b).upsert(earlier).unwrap();
    set_updated_at(&mut b, "x", t0 + 19 * MINUTE);
    assert!(exchange_round(&mut a, &mut cloud, t0 + 10_000));
    assert!(exchange_round(&mut b, &mut cloud, t0 + 11_000));
    assert_eq!(
        QuickCommandRepository::new(&mut b).list().unwrap()[0].name,
        "A 稍后"
    );
    assert_eq!(cloud_quick(&cloud, t0 + 11_000).unwrap().live_count(), 1);
}

#[test]
fn deletion_against_an_edit_follows_the_later_time() {
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "a.vault");
    let mut b = vault(dir.path(), "b.vault");
    let mut cloud = None;
    let t0 = shared_baseline(&mut a, &mut b, &mut cloud, &["x", "y"]);
    // A deletes x and y; B edits x afterwards (the edit wins and revives the
    // entry deliberately) and y before that (the deletion wins).
    QuickCommandRepository::new(&mut a).delete("x").unwrap();
    QuickCommandRepository::new(&mut a).delete("y").unwrap();
    let deleted_at = tombstone(&stored_document(&a), "x").unwrap();
    let mut edit = entry("x", None, 0);
    edit.name = "B 删除之后修改".into();
    QuickCommandRepository::new(&mut b).upsert(edit).unwrap();
    set_updated_at(&mut b, "x", deleted_at + MINUTE);
    let mut stale = entry("y", None, 1);
    stale.name = "B 删除之前修改".into();
    QuickCommandRepository::new(&mut b).upsert(stale).unwrap();
    set_updated_at(&mut b, "y", deleted_at - MINUTE);
    assert!(exchange_round(&mut a, &mut cloud, t0 + 1_000));
    assert!(exchange_round(&mut b, &mut cloud, t0 + 2_000));
    let merged = cloud_quick(&cloud, t0 + 2_000).unwrap();
    let Entry::Live(x) = merged.get("x").unwrap() else {
        panic!("the edit made after the deletion revives x");
    };
    assert_eq!(x.name, "B 删除之后修改");
    assert!(
        matches!(merged.get("y"), Some(Entry::Deleted(_))),
        "the earlier edit loses to the deletion"
    );
    assert_eq!(merged.live_count(), 1);
    assert_eq!(ids(&mut b), ["x"]);
    assert!(!exchange_round(&mut a, &mut cloud, t0 + 3_000));
    assert_eq!(ids(&mut a), ["x"]);
    assert_eq!(
        QuickCommandRepository::new(&mut a).list().unwrap()[0].name,
        "B 删除之后修改"
    );
}

#[test]
fn tombstones_are_dropped_by_the_merge_once_their_retention_passed() {
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "a.vault");
    let mut b = vault(dir.path(), "b.vault");
    let mut cloud = None;
    let t0 = shared_baseline(&mut a, &mut b, &mut cloud, &["x", "fresh"]);
    // A deleted both entries; x's tombstone is pinned past its retention at
    // the merge time below, the fresh one stays inside it.
    let merged_at = t0 + 1_002;
    QuickCommandRepository::new(&mut a).delete("x").unwrap();
    QuickCommandRepository::new(&mut a).delete("fresh").unwrap();
    rewrite(&mut a, |items| {
        for item in items {
            if let Entry::Deleted(t) = item {
                t.deleted_at = if t.id == "x" {
                    merged_at - TOMBSTONE_RETENTION_MS
                } else {
                    merged_at - TOMBSTONE_RETENTION_MS + DAY
                };
            }
        }
    });
    assert!(exchange_round(&mut a, &mut cloud, t0 + 1_000));
    let merged = cloud_quick(&cloud, t0 + 1_000).unwrap();
    assert!(
        merged.get("x").is_none(),
        "retention passed: the tombstone is cleaned up"
    );
    assert!(merged.get("fresh").is_some(), "inside retention");
    assert_eq!(merged.live_count(), 0);
    assert_eq!(merged.tombstone_count(), 1);
    // B's unchanged x does not come back: B's form equals the baseline, so
    // the merged (cleaned) form wins and B materializes it without publishing.
    assert!(!exchange_round(&mut b, &mut cloud, t0 + 2_000));
    assert!(stored_document(&b).get("x").is_none());
    assert!(ids(&mut b).is_empty());
    assert!(!exchange_round(&mut a, &mut cloud, t0 + 3_000));
    assert!(!exchange_round(&mut b, &mut cloud, t0 + 4_000));
}

#[test]
fn scoped_entries_follow_a_folded_host_identity_like_bookmarks() {
    use crate::{AuthMethod, Credential, HostRecord, Repository};
    let t0 = journal::now_millis().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let mut a = vault(dir.path(), "a.vault");
    let mut b = vault(dir.path(), "b.vault");
    let mut cloud = None;
    let host = |v: &mut Vault, name: &str| {
        Repository::new(v)
            .save(
                HostRecord::new(
                    name.into(),
                    "10.0.0.42".into(),
                    "fixture".into(),
                    AuthMethod::Password,
                ),
                Some(Credential {
                    secret: format!("synthetic-{name}-credential"),
                    passphrase: None,
                }),
            )
            .unwrap()
            .id
    };
    let cloud_host = host(&mut a, "Cloud entry");
    let local_host = host(&mut b, "Local entry");
    QuickCommandRepository::new(&mut a)
        .upsert(entry("scoped", Some(cloud_host.clone()), 0))
        .unwrap();
    assert!(exchange_round(&mut a, &mut cloud, t0));
    // B holds the same endpoint under its own ID: the fold keeps B's local
    // ID and the scoped entry follows it, exactly like a bookmark.
    assert!(exchange_round(&mut b, &mut cloud, t0 + 10));
    assert_ne!(cloud_host, local_host);
    let scoped = QuickCommandRepository::new(&mut b).list().unwrap()[0].clone();
    assert_eq!(scoped.host_id.as_deref(), Some(local_host.as_str()));
    let wire = cloud_quick(&cloud, t0 + 10).unwrap();
    let Entry::Live(wire_scoped) = wire.get("scoped").unwrap() else {
        panic!("scoped stays live");
    };
    assert_eq!(wire_scoped.host_id.as_deref(), Some(cloud_host.as_str()));
    assert_eq!(
        Repository::new(&mut b).list().unwrap().len(),
        1,
        "the duplicate entry folded"
    );
    assert!(
        !exchange_round(&mut b, &mut cloud, t0 + 20),
        "no resync loop"
    );
    assert!(!exchange_round(&mut a, &mut cloud, t0 + 30));
    assert_eq!(
        QuickCommandRepository::new(&mut a).list().unwrap()[0]
            .host_id
            .as_deref(),
        Some(cloud_host.as_str())
    );
}

#[test]
fn large_documents_use_their_own_budget_through_capture_projection_and_journal() {
    let t0 = journal::now_millis().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let mut v = vault(dir.path(), "large.vault");
    journal::enable(&mut v).unwrap();
    // 3 MiB of command bodies: over the 2 MiB generic record budget, inside
    // the quick-command document's own 4 MiB budget.
    let document = crate::quick_commands::Document::new(
        (0..768)
            .map(|i| {
                Entry::Live(QuickCommand {
                    command: "c".repeat(4096),
                    updated_at: 1,
                    ..entry(&format!("i{i}"), None, i)
                })
            })
            .collect(),
    );
    let raw = crate::quick_commands::encode(&document).unwrap();
    assert!(raw.len() > 2 * 1024 * 1024 && raw.len() < 4 * 1024 * 1024);
    // Journaled inside the same transaction like any other global: the
    // journal reads the prior row under the record's own budget.
    v.put(QUICK, &raw).unwrap();
    let journal: serde_json::Value =
        serde_json::from_slice(&v.get(journal::RECORD).unwrap().unwrap()).unwrap();
    assert!(journal["pending"].get(QUICK).is_some());
    assert!(Snapshot::capture(&v).unwrap().records.contains_key(QUICK));
    let baseline = Baseline::load(&v, COLLECTION, t0).unwrap();
    let proposal = baseline.capture_local(&v, t0 + 1).unwrap();
    let item = proposal
        .document()
        .items
        .iter()
        .find(|i| i.id == QUICK)
        .unwrap();
    assert_eq!(
        item.value.as_ref().unwrap().records[QUICK].as_slice(),
        raw.as_slice()
    );
    let mut exchange = Exchange::new(&proposal, baseline.document());
    let ExchangeStep::Upload(upload) = exchange
        .accept_read(RemoteRead::Missing, PW, t0 + 2, false)
        .unwrap()
    else {
        panic!("first publication");
    };
    assert!(Document::decrypt(upload.ciphertext(), PW, COLLECTION, t0 + 2).is_ok());
    // Beyond its own budget the record is refused before any allocation
    // follows its length; a malformed body fails validation.
    let mut oversized = Snapshot::capture(&v).unwrap();
    oversized.records.insert(
        QUICK.into(),
        Arc::new(Zeroizing::new(vec![
            b' ';
            crate::quick_commands::MAX_BYTES + 1
        ])),
    );
    assert!(oversized.validate().is_err());
    v.put(
        QUICK,
        br#"{"version":1,"items":[{"id":"x","deleted_at":1,"name":"n"}]}"#,
    )
    .unwrap();
    assert!(matches!(Snapshot::capture(&v), Err(BackupError::Invalid)));
}
