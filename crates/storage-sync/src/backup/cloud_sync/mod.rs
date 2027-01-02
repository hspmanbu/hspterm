//! Configuration synchronization protocol, separate from network scheduling.
//! Only allowlisted, canonical configuration units enter an E2E document.
//! No startup/background polling or credential-bearing Debug representations.
pub mod archives;
pub mod diag;
pub mod drive_files;
pub mod drive_oauth;
pub mod drive_setup;
mod envelope;
mod exchange;
pub mod journal;
mod projection;
pub(super) mod reconciliation;
mod snapshots;
pub use snapshots::SnapshotInfo;
mod references;
pub use references::{ReferenceChoice, ReferenceSelection, ReferenceSide};
#[cfg(test)]
mod quick_commands_tests;
pub mod settings;
#[cfg(test)]
mod tests;
pub mod webdav;

use super::{BackupError, Bytes, PreparedRestore, Snapshot, json, restore, slice};
use crate::{RecordChange, Vault};
pub use exchange::{Acknowledged, Exchange, ExchangeStep, PendingUpload, RemoteRead};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, sync::Arc};
use zeroize::{Zeroize, Zeroizing};

pub(super) const LEDGER: &str = "local-cloud-sync-ledger-v1";
const MAX_ITEMS: usize = 24_000;
const MAX_BODY: usize = 16 * 1024 * 1024;
const MAX_PLAIN: usize = 64 * 1024 * 1024;
/// The device-local ledger wraps the serialized document with actor and ETag
/// fields. Revision-history trimming must leave room for that wrapper so an
/// acknowledged document always fits both the envelope and its ledger copy.
const LEDGER_MARGIN: usize = 2048;
pub const MAX_ENCRYPTED_BYTES: usize = MAX_PLAIN + 92;
const MAX_SKEW_MS: u64 = 24 * 60 * 60 * 1000;
type Result<T> = std::result::Result<T, SyncError>;

#[derive(Debug, thiserror::Error)]
pub enum SyncError {
    #[error("同步格式、版本、集合标识或认证无效；没有应用云端配置")]
    Invalid,
    #[error("同步数据或永久删除标记超过安全容量；两端数据保留")]
    Capacity,
    #[error("原配置库、同步基线或配置已改变；需要重新合并")]
    Changed,
    /// The remote object moved WHILE this exchange was running: repeated
    /// conditional-publication losses against another actively publishing
    /// device, or a cloud history snapshot rotated out between the user's
    /// rollback decision and this operation's verified read. The frozen local
    /// proposal was re-merged after every fresh read, so nothing was applied,
    /// published or lost. Distinct from `Changed`: the local source never
    /// changed, so the status panel must not blame it and the driver may pace
    /// recovery with the ordinary bounded backoff.
    #[error("云端正被另一台设备并发更新；本机修改已保留，未应用任何配置")]
    RemoteMoved,
    #[error("同步数据的时间超出可接受范围；请校准设备时钟后重试")]
    Clock,
    #[error("两端修改导致主机分组、跳板或配置引用冲突；需显式解决，未应用或上传")]
    References,
    #[error("更换同步地址或集合需要明确确认；原目标及本机基线未修改")]
    TargetChange,
    #[error("该集合已完成同步，不能只修改本机同步密码；请保留原密码或明确改用新的集合")]
    KeyChange,
    #[error("云端数据集由旧版本标识创建；需在原设备重新保存同步目标迁移后再接入")]
    LegacyCollection,
    /// The cloud object decrypted under this device's password and parsed as
    /// a document, but carries a configuration unit or record key this
    /// application version has no allowlist entry for: a NEWER HSPTerm wrote
    /// it. Nothing is applied, published or deleted; the device must upgrade
    /// before it can synchronize that dataset. Reported apart from `Invalid`
    /// because the driver presents a plain `Invalid` as a password or data
    /// version mismatch, which sends the user to re-enter a correct password.
    #[error("云端数据由更新版本的 HSPTerm 写入；请升级本机后再同步")]
    NewerDataset,
    #[error("更换服务器或代理时不能把旧认证自动发往新地址，请明确填写新认证或关闭认证")]
    CredentialTarget,
    #[error("Google Drive本机授权缺失或已改变；请重新授权并明确绑定目标")]
    Authorization,
    #[error(transparent)]
    Storage(#[from] crate::StorageError),
}
fn opaque(value: &str) -> bool {
    opaque_hex(value, 32)
}
/// Variant name of a storage error, for the failure detail only. The payload
/// of a lower-level database/IO error is never formatted.
pub fn storage_variant(error: &crate::StorageError) -> &'static str {
    match error {
        crate::StorageError::Io(_) => "StorageError::Io",
        crate::StorageError::Database(_) => "StorageError::Database",
        crate::StorageError::Authentication => "StorageError::Authentication",
        crate::StorageError::Format => "StorageError::Format",
        crate::StorageError::InvalidId => "StorageError::InvalidId",
        crate::StorageError::RecordTooLarge => "StorageError::RecordTooLarge",
        crate::StorageError::Derivation => "StorageError::Derivation",
    }
}
/// Variant name of a backup/restore error, for the failure detail only.
/// `Selection` carries a host name, which must never reach a log.
pub fn backup_variant(error: &BackupError) -> &'static str {
    match error {
        BackupError::Storage(e) => storage_variant(e),
        BackupError::Io(_) => "BackupError::Io",
        BackupError::Invalid => "BackupError::Invalid",
        BackupError::Capacity => "BackupError::Capacity",
        BackupError::Changed => "BackupError::Changed",
        BackupError::Selection(_) => "BackupError::Selection",
        BackupError::Published => "BackupError::Published",
    }
}
fn backup_error(error: BackupError) -> SyncError {
    // The variant name is the only thing a diagnostic may keep: it tells a
    // reference conflict apart from a data, I/O or capacity failure, which all
    // used to surface under one misleading "references" code.
    let inner = backup_variant(&error);
    diag::set(|notes| notes.inner = Some(inner));
    match error {
        BackupError::Storage(e) => SyncError::Storage(e),
        BackupError::Capacity => SyncError::Capacity,
        BackupError::Changed => SyncError::Changed,
        _ => SyncError::References,
    }
}
/// `Invalid` with the fixed reason word of the failing check. Every site that
/// rejects data names its check, so the run log of a "password or data version
/// mismatch" says WHICH check rejected: a wrong password is `envelope.aead`,
/// a genuine format error is `validate.*`/`decode.*`, never an unnamed
/// blanket.
fn invalid(reason: &'static str) -> SyncError {
    diag::set(|notes| notes.reason = Some(reason));
    SyncError::Invalid
}
/// `NewerDataset` with its fixed reason word: the data is intact and this
/// version simply has no entry for something a NEWER HSPTerm wrote (see
/// [`SyncError::NewerDataset`]).
fn newer_dataset(reason: &'static str) -> SyncError {
    diag::set(|notes| notes.reason = Some(reason));
    SyncError::NewerDataset
}
/// Why a structured record failed to decode. A field this version has no
/// entry for means a newer HSPTerm wrote the record (`deny_unknown_fields`
/// makes that unreadable rather than guessed): `unknown` is reported, as
/// `NewerDataset`. Anything else is corruption: `shape`, as `Invalid`. The
/// plaintext was authenticated before it was parsed, so an unknown field is a
/// writer's shape, never random damage.
fn decode_reason(
    error: &serde_json::Error,
    unknown: &'static str,
    shape: &'static str,
) -> SyncError {
    // serde spells the rejected key: "unknown field `x`, expected one of ...".
    if error.to_string().contains("unknown field `") {
        newer_dataset(unknown)
    } else {
        invalid(shape)
    }
}

/// Physical time first; a logical tie-breaker survives a clock moving backward.
/// These are mutation times, not synchronization completion times. The caller
/// must capture allowed configuration changes when they occur.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Stamp {
    unix_ms: u64,
    logical: u64,
    actor: String,
}
impl Stamp {
    fn next(previous: Option<&Self>, actor: &str, now: u64) -> Result<Self> {
        if !opaque(actor) || now == 0 || now > u64::MAX - MAX_SKEW_MS {
            return Err(SyncError::Clock);
        }
        let (unix_ms, logical) = match previous {
            Some(old) if old.unix_ms >= now => (
                old.unix_ms,
                old.logical.checked_add(1).ok_or(SyncError::Capacity)?,
            ),
            _ => (now, 0),
        };
        Ok(Self {
            unix_ms,
            logical,
            actor: actor.into(),
        })
    }
    fn validate(&self, now: u64) -> Result<()> {
        if !opaque(&self.actor) || self.unix_ms == 0 || self.logical == u64::MAX {
            return Err(invalid("validate.stamp"));
        }
        if self.unix_ms > now.saturating_add(MAX_SKEW_MS) {
            return Err(SyncError::Clock);
        }
        Ok(())
    }
}

/// Owned plaintext is never logged or exposed through FRB. Shared copies of
/// already-zeroizing backup records are converted only at the envelope boundary.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Bundle {
    #[serde(deserialize_with = "unique_records")]
    records: BTreeMap<String, Vec<u8>>,
}
fn unique_records<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> std::result::Result<BTreeMap<String, Vec<u8>>, D::Error> {
    struct Unique;
    impl<'de> serde::de::Visitor<'de> for Unique {
        type Value = BTreeMap<String, Vec<u8>>;
        fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
            f.write_str("bounded unique configuration records")
        }
        fn visit_map<A: serde::de::MapAccess<'de>>(
            self,
            mut map: A,
        ) -> std::result::Result<Self::Value, A::Error> {
            // RAII clears all successfully read secrets even on a later decode
            // error. Duplicate keys cannot be silently replaced by serde maps.
            let mut bundle = Bundle {
                records: BTreeMap::new(),
            };
            while let Some(key) = map.next_key::<String>()? {
                if key.len() > 256 || bundle.records.len() >= 5 || bundle.records.contains_key(&key)
                {
                    return Err(serde::de::Error::custom("invalid configuration record key"));
                }
                let bytes = map.next_value::<Vec<u8>>()?;
                bundle.records.insert(key, bytes);
            }
            Ok(std::mem::take(&mut bundle.records))
        }
    }
    deserializer.deserialize_map(Unique)
}
impl Drop for Bundle {
    fn drop(&mut self) {
        for bytes in self.records.values_mut() {
            bytes.zeroize();
        }
    }
}
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Item {
    id: String,
    stamp: Stamp,
    value: Option<Bundle>,
}
/// No public plaintext serializer. The only wire representation is encrypt().
/// Deleted units keep their timestamps indefinitely; capacity is an error,
/// never an excuse to forget a deletion and revive an offline device's data.
#[derive(Clone)]
pub struct Document {
    version: u32,
    collection: String,
    items: Vec<Item>,
    snapshots: Vec<snapshots::HistoricalSnapshot>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct WireDocument {
    version: u32,
    collection: String,
    #[serde(deserialize_with = "bounded_items")]
    items: Vec<Item>,
    #[serde(default, deserialize_with = "snapshots::bounded_history")]
    snapshots: Vec<snapshots::HistoricalSnapshot>,
}
fn bounded_items<'de, D: serde::Deserializer<'de>>(
    d: D,
) -> std::result::Result<Vec<Item>, D::Error> {
    struct Bounded;
    impl<'de> serde::de::Visitor<'de> for Bounded {
        type Value = Vec<Item>;
        fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
            f.write_str("a bounded, ordered configuration unit list")
        }
        fn visit_seq<A: serde::de::SeqAccess<'de>>(
            self,
            mut seq: A,
        ) -> std::result::Result<Vec<Item>, A::Error> {
            let mut items = Vec::<Item>::new();
            while let Some(item) = seq.next_element::<Item>()? {
                if items.len() >= MAX_ITEMS || items.last().is_some_and(|p| p.id >= item.id) {
                    return Err(serde::de::Error::custom(
                        "duplicate, unordered or excessive configuration units",
                    ));
                }
                items.push(item);
            }
            Ok(items)
        }
    }
    d.deserialize_seq(Bounded)
}
impl WireDocument {
    fn into_document(self) -> Document {
        Document {
            version: self.version,
            collection: self.collection,
            items: self.items,
            snapshots: self.snapshots,
        }
    }
}
#[derive(Serialize)]
struct DocumentRef<'a> {
    version: u32,
    collection: &'a str,
    items: &'a [Item],
    #[serde(skip_serializing_if = "<[snapshots::HistoricalSnapshot]>::is_empty")]
    snapshots: &'a [snapshots::HistoricalSnapshot],
}
#[derive(Clone, Default, Serialize)]
pub struct MergeSummary {
    pub conflicts: u32,
    pub incoming_winners: u32,
    pub deleted: u32,
    pub sensitive_changes: u32,
    pub incoming_deletions: u32,
    pub credential_changes: u32,
    /// Units modified on BOTH sides since the shared baseline without an
    /// explicit whole-direction choice yet. Non-empty means publication is
    /// blocked until the user picks one direction for all of them.
    pub diverged: Vec<String>,
}
/// Whole-direction resolution for units changed on both sides since the shared
/// baseline. Unresolved keeps the local side tentatively and reports the unit
/// list; the application must obtain an explicit direction before publishing.
#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub enum Divergence {
    #[default]
    Unresolved,
    PreferLocal,
    PreferRemote,
}
/// How the acknowledged form of a unit relates to this device's local form.
enum Relation {
    /// Byte-for-byte the same unit (a completed catalog order counts as same).
    Same,
    /// Not the same unit. A pending journal stamp must explain it as a local
    /// edit or deletion.
    Diverged(diag::UnitState),
}
fn relation(
    id: &str,
    old: Option<&Item>,
    value: Option<&Bundle>,
    effective: Option<&projection::Projection>,
) -> Relation {
    if let Some(old) = old
        && (old.value.as_ref() == value
            || id == "catalog-order" && effective.and_then(|p| p.units.get(id)) == value)
    {
        return Relation::Same;
    }
    Relation::Diverged(match (old.is_some(), value.is_some()) {
        (true, false) => diag::UnitState::LedgerOnly,
        (false, true) => diag::UnitState::LocalOnly,
        _ => diag::UnitState::Different,
    })
}
impl Document {
    /// Every unit whose local form diverged from this acknowledged document
    /// and that the journal holds no stamp for, in id order.
    fn unstamped(
        &self,
        vault: &Vault,
        journal: &journal::Journal,
    ) -> Result<Vec<(String, diag::UnitState)>> {
        let local = projection::Projection::capture(vault)?;
        let before = self.by_id();
        let effective = if self.items.is_empty() {
            None
        } else {
            Some(projection::Projection::from_snapshot(
                &self.projection().snapshot()?,
            )?)
        };
        let ids: std::collections::BTreeSet<_> = before
            .keys()
            .copied()
            .chain(local.units.keys().map(String::as_str))
            .collect();
        let mut result = Vec::new();
        for id in ids {
            // Only what this device HOLDS is recorded as its own mutation. A
            // live acknowledged unit it lacks is restored by the exchange
            // (see `capture`), never re-stamped into a deletion.
            if let Relation::Diverged(
                state @ (diag::UnitState::LocalOnly | diag::UnitState::Different),
            ) = relation(
                id,
                before.get(id).copied(),
                local.units.get(id),
                effective.as_ref(),
            ) && !journal.is_pending(id)
            {
                result.push(((*id).to_owned(), state));
            }
        }
        Ok(result)
    }
    fn serializable(&self) -> DocumentRef<'_> {
        DocumentRef {
            version: if self.snapshots.is_empty() { 1 } else { 2 },
            collection: &self.collection,
            items: &self.items,
            snapshots: &self.snapshots,
        }
    }
    pub fn empty(collection: &str) -> Result<Self> {
        if !opaque(collection) {
            return Err(invalid("empty.collection"));
        }
        Ok(Self {
            version: 1,
            collection: collection.into(),
            items: vec![],
            snapshots: vec![],
        })
    }
    pub fn collection(&self) -> &str {
        &self.collection
    }
    /// Units of the document (live and tombstoned alike); diagnostics only.
    pub fn items(&self) -> usize {
        self.items.len()
    }
    fn by_id(&self) -> BTreeMap<&str, &Item> {
        self.items.iter().map(|i| (i.id.as_str(), i)).collect()
    }
    fn validate(&self, now: u64) -> Result<()> {
        // A document version above this reader's is a NEWER HSPTerm's shape
        // (the way an unknown unit is): intact, unreadable here, an upgrade
        // away — never a password or corruption report.
        if self.version > 2 {
            return Err(newer_dataset("validate.version"));
        }
        if self.version == 0 {
            return Err(invalid("validate.version"));
        }
        if !opaque(&self.collection) {
            return Err(invalid("validate.collection"));
        }
        self.validate_snapshots(now)?;
        if self.items.len() > MAX_ITEMS {
            return Err(SyncError::Capacity);
        }
        let mut total = 0usize;
        let mut prior: Option<&str> = None;
        for item in &self.items {
            if prior.is_some_and(|id| id >= item.id.as_str()) {
                return Err(invalid("validate.order"));
            }
            if !projection::allowed_id(&item.id) {
                // The authenticated plaintext parsed and the ids are ordered:
                // this unit id is simply not one THIS version knows (a newer
                // HSPTerm added it, the way quick commands once arrived).
                return Err(projection::unknown_unit());
            }
            prior = Some(&item.id);
            item.stamp.validate(now)?;
            if let Some(bundle) = &item.value {
                projection::validate_unit(&item.id, bundle)?;
                for (key, bytes) in &bundle.records {
                    total = total
                        .checked_add(key.len())
                        .and_then(|n| n.checked_add(bytes.len()))
                        .ok_or(SyncError::Capacity)?;
                    if total > MAX_BODY {
                        return Err(SyncError::Capacity);
                    }
                }
            } else if matches!(
                item.id.as_str(),
                super::HISTORY | "group-default" | "catalog-order"
            ) {
                return Err(invalid("validate.required_unit"));
            }
        }
        // An empty document is only an unpublished baseline. Any nonempty
        // cloud document must describe a complete, valid formal catalog.
        if !self.items.is_empty() {
            self.projection().snapshot()?;
        }
        Ok(())
    }
    fn projection(&self) -> projection::Projection {
        projection::Projection {
            units: self
                .items
                .iter()
                .filter_map(|i| i.value.as_ref().map(|v| (i.id.clone(), v.clone())))
                .collect(),
        }
    }
    fn encode(&self, now: u64) -> Result<Zeroizing<Vec<u8>>> {
        self.validate(now)?;
        let bytes = Zeroizing::new(
            serde_json::to_vec(&self.serializable()).map_err(|_| invalid("encode.document"))?,
        );
        if bytes.len() > MAX_PLAIN {
            return Err(SyncError::Capacity);
        }
        Ok(bytes)
    }
    fn decode(bytes: &[u8], collection: &str, now: u64) -> Result<Self> {
        if bytes.len() > MAX_PLAIN {
            return Err(SyncError::Capacity);
        }
        let document = serde_json::from_slice::<WireDocument>(bytes)
            .map_err(|e| decode_reason(&e, "decode.unknown_field", "decode.shape"))?
            .into_document();
        if document.collection != collection {
            return Err(invalid("decode.collection"));
        }
        document.validate(now)?;
        Ok(document)
    }
    /// Capture a local mutation against the LAST LOCALLY APPLIED baseline,
    /// never against a just-downloaded, unapplied document. Otherwise an offline
    /// device could mistake unseen remote additions for local deletions.
    pub fn capture(&self, vault: &Vault, actor: &str, now: u64) -> Result<Self> {
        self.validate(now)?;
        let (_, journal) = journal::load(vault, now)?;
        let context = |notes: &mut diag::Notes| {
            notes.ledger = Some(true);
            notes.ledger_items = Some(self.items.len());
            notes.journal_pending = journal.as_ref().map(|j| j.pending_len());
        };
        if journal.as_ref().is_some_and(|j| j.actor != actor) {
            diag::set(|notes| {
                notes.reason = Some("capture.journal_actor");
                context(notes);
            });
            return Err(SyncError::Changed);
        }
        let local = projection::Projection::capture(vault)?;
        let before = self.by_id();
        // A merged order preference may omit independently added hosts or
        // retain deleted IDs. Its effective order is completed deterministically
        // by the catalog builder. That normalization is not a fresh user edit.
        let effective = if self.items.is_empty() {
            None
        } else {
            Some(projection::Projection::from_snapshot(
                &self.projection().snapshot()?,
            )?)
        };
        let ids: std::collections::BTreeSet<_> = before
            .keys()
            .copied()
            .chain(local.units.keys().map(String::as_str))
            .collect();
        let latest = self.items.iter().map(|i| &i.stamp).max();
        let mut tick = None;
        let mut items = Vec::with_capacity(ids.len());
        // Diverged units the journal holds no stamp for. The whole list is
        // collected before failing, so the diagnostic names every unit.
        let mut unstamped: Vec<(String, diag::UnitState)> = Vec::new();
        for id in ids {
            let value = local.units.get(id);
            match relation(id, before.get(id).copied(), value, effective.as_ref()) {
                Relation::Same => {
                    items.push((*before[id]).clone());
                    continue;
                }
                Relation::Diverged(state) => {
                    if let Some(journal) = &journal
                        && !journal.is_pending(id)
                    {
                        if state == diag::UnitState::LedgerOnly {
                            // The ledger acknowledges a live unit this device
                            // holds no record for and no stamp explains the
                            // absence: it was lost, never materialized by an
                            // apply, or removed by an unjournaled writer (the
                            // application journals every deletion it does).
                            // Keep the acknowledged unit as it is: the
                            // exchange restores the ledger's/cloud's form
                            // here instead of publishing a deletion on every
                            // device or failing on every attempt.
                            items.push((*before[id]).clone());
                            continue;
                        }
                        unstamped.push((id.to_owned(), state));
                        continue;
                    }
                }
            }
            let stamp = if let Some(journal) = &journal {
                journal.stamp(id)?
            } else {
                if tick.is_none() {
                    tick = Some(Stamp::next(latest, actor, now)?);
                }
                tick.clone().expect("mutation allocated stamp")
            };
            items.push(Item {
                id: id.into(),
                stamp,
                value: value.cloned(),
            });
        }
        if !unstamped.is_empty() {
            diag::set(|notes| {
                notes.reason = Some("capture.unstamped");
                context(notes);
            });
            diag::diverged(&unstamped);
            return Err(SyncError::Changed);
        }
        let mut next = Self {
            version: 1,
            collection: self.collection.clone(),
            items,
            snapshots: self.snapshots.clone(),
        };
        // Local units may have grown since the baseline stored its revision
        // history, and a first publication (remote object absent) never runs
        // retain_previous: trim here so it still fits the envelope.
        next.trim_revisions_to_budget();
        next.validate(now)?;
        Ok(next)
    }
    /// A device that carries no user content of its own: no host, no SFTP
    /// bookmark and no quick command. The remaining units (default group,
    /// catalog order, preference records) are what any fresh installation
    /// writes before it ever synchronized, so they are not edits of a dataset
    /// it has never seen. Only meaningful for a first contact, i.e. an EMPTY
    /// baseline.
    fn pristine(&self) -> Result<bool> {
        for item in &self.items {
            let Some(bundle) = &item.value else {
                continue;
            };
            if crate::repository::valid_id(&item.id, "host")
                || (item.id == "sftp-bookmarks-v1"
                    && !reconciliation::bookmarks_empty(Some(bundle))?)
                || (item.id == super::QUICK_COMMANDS
                    && !reconciliation::quick_commands_empty(bundle)?)
            {
                return Ok(false);
            }
        }
        Ok(true)
    }
    /// First-contact adoption: the cloud document becomes this device's
    /// configuration as a whole. Only command history keeps its CRDT union,
    /// so a few commands typed before the first sync are not discarded; that
    /// union, when it differs from the cloud, carries a fresh stamp so the
    /// ordinary merge never sees two equal stamps with different values.
    fn adopted(&self, remote: &Document, actor: &str, now: u64) -> Result<Self> {
        let mut items = remote.items.clone();
        let local = self.items.iter().find(|i| i.id == super::HISTORY);
        if let Some(local) = local.and_then(|i| i.value.as_ref())
            && let Some(local) = local.records.get(super::HISTORY)
        {
            let cloud = items
                .iter()
                .find(|i| i.id == super::HISTORY)
                .and_then(|i| i.value.as_ref())
                .and_then(|v| v.records.get(super::HISTORY))
                .map(Vec::as_slice)
                .unwrap_or(&[]);
            let merged = crate::command_history::merge_sync_payload(local, cloud)
                .map_err(|_| invalid("adopt.history"))?;
            if merged.as_slice() != cloud {
                let stamp = Stamp::next(
                    self.items
                        .iter()
                        .chain(remote.items.iter())
                        .map(|i| &i.stamp)
                        .max(),
                    actor,
                    now,
                )?;
                let history = Bundle {
                    records: BTreeMap::from([(super::HISTORY.into(), merged.to_vec())]),
                };
                if let Some(item) = items.iter_mut().find(|i| i.id == super::HISTORY) {
                    item.value = Some(history);
                    item.stamp = stamp;
                } else {
                    items.push(Item {
                        id: super::HISTORY.into(),
                        stamp,
                        value: Some(history),
                    });
                    items.sort_by(|a, b| a.id.cmp(&b.id));
                }
            }
        }
        Ok(Self {
            version: remote.version,
            collection: remote.collection.clone(),
            items,
            snapshots: remote.snapshots.clone(),
        })
    }
    /// Three-way merge: `self` is the current local document (L), `base` is
    /// the last locally applied baseline, `remote` is the freshest cloud copy
    /// (R). Units changed on one side only still merge automatically (pull the
    /// cloud change or push the local change); units changed on BOTH sides
    /// are never auto-resolved by timestamp — they are reported through
    /// `summary.diverged` and keep the local side tentatively until the caller
    /// re-merges with an explicit `Divergence` direction. Command history
    /// keeps its clear-epoch CRDT union regardless of timestamps.
    pub fn merge(&self, base: &Self, remote: &Self, now: u64) -> Result<(Self, MergeSummary)> {
        let (merged, summary) = self.merge_candidate(base, remote, now, Divergence::Unresolved)?;
        merged.validate(now)?;
        Ok((merged, summary))
    }
    // Only the bounded original-source reference resolver may inspect this
    // intermediate state. It is never encrypted, published or applied before
    // full validation succeeds.
    fn merge_candidate(
        &self,
        base: &Self,
        remote: &Self,
        now: u64,
        divergence: Divergence,
    ) -> Result<(Self, MergeSummary)> {
        self.validate(now)?;
        remote.validate(now)?;
        base.validate(now)?;
        if self.collection != remote.collection || base.collection != self.collection {
            return Err(invalid("merge.collection"));
        }
        let a = self.by_id();
        let b = remote.by_id();
        let c = base.by_id();
        let ids: std::collections::BTreeSet<_> = a.keys().chain(b.keys()).copied().collect();
        let mut summary = MergeSummary::default();
        let mut items = Vec::with_capacity(ids.len());
        for id in ids {
            let left = a.get(id).copied();
            let right = b.get(id).copied();
            let common = c.get(id).copied();
            let chosen = if let (Some(a), Some(b)) = (left, right)
                && id == super::HISTORY
            {
                let x = projection::history(a)?;
                let y = projection::history(b)?;
                let merged = crate::command_history::merge_sync_payload(x, y)
                    .map_err(|_| invalid("merge.history"))?;
                let mut item = if a.stamp >= b.stamp {
                    a.clone()
                } else {
                    b.clone()
                };
                item.value = Some(Bundle {
                    records: BTreeMap::from([(super::HISTORY.into(), merged.to_vec())]),
                });
                item
            } else if id == "sftp-bookmarks-v1" {
                let (value, conflict) = reconciliation::merge_bookmarks(
                    left.and_then(|i| i.value.as_ref()),
                    right.and_then(|i| i.value.as_ref()),
                    common.and_then(|i| i.value.as_ref()),
                    divergence,
                )?;
                if conflict {
                    summary.conflicts += 1;
                    if divergence == Divergence::Unresolved {
                        summary.diverged.push(id.into());
                    }
                }
                let stamp = left
                    .into_iter()
                    .chain(right)
                    .map(|i| &i.stamp)
                    .max()
                    .ok_or_else(|| invalid("merge.bookmarks_stamp"))?
                    .clone();
                Item {
                    id: id.into(),
                    stamp,
                    value,
                }
            } else if id == super::QUICK_COMMANDS
                && left.and_then(|i| i.value.as_ref()).is_some()
                && right.and_then(|i| i.value.as_ref()).is_some()
            {
                // Entry-level three-way merge with tombstones: a change on one
                // side is taken, a change on both sides is decided by the
                // entries' own times, and tombstones past their retention are
                // dropped here. A document cannot carry a conflict copy, so
                // this unit never reports a divergence; a whole-unit absence
                // (one side holds no record at all) takes the generic path.
                let a = left.and_then(|i| i.value.as_ref());
                let b = right.and_then(|i| i.value.as_ref());
                let c = common.and_then(|i| i.value.as_ref());
                let merged = reconciliation::merge_quick_commands(a, b, c, now)?;
                // The side the merge keeps its content from also keeps its
                // exact bytes, so a mere re-encoding never looks like an edit.
                let preferred = match (a == b, b == c, a == c) {
                    (_, true, _) | (true, _, _) => a,
                    (_, _, true) => b,
                    _ => None,
                };
                let mut value = merged;
                if let Some(side) = preferred
                    && reconciliation::quick_commands_equal(side, &value)?
                {
                    value = side.clone();
                }
                let stamp = left
                    .into_iter()
                    .chain(right)
                    .map(|i| &i.stamp)
                    .max()
                    .ok_or_else(|| invalid("merge.quick_commands_stamp"))?
                    .clone();
                Item {
                    id: id.into(),
                    stamp,
                    value: Some(value),
                }
            } else {
                match (left, right) {
                    (Some(a), Some(b)) => {
                        if a.stamp == b.stamp && a.value != b.value {
                            // Equal stamps with different content: the same
                            // mutation time claims two forms. No reader can
                            // pick one, so it is rejected as the equivocation
                            // it is (never resolved by id order).
                            return Err(invalid("merge.equal_stamp"));
                        }
                        if a.value == b.value {
                            // Converged identical content keeps the later
                            // mutation stamp for future comparisons.
                            if b.stamp > a.stamp {
                                b.clone()
                            } else {
                                a.clone()
                            }
                        } else {
                            let base_value = common.and_then(|i| i.value.as_ref());
                            if a.value.as_ref() == base_value {
                                // L unchanged since the baseline: pull R.
                                b.clone()
                            } else if b.value.as_ref() == base_value {
                                // R unchanged since the baseline: push L.
                                a.clone()
                            } else {
                                // Both sides changed the same unit: no
                                // automatic timestamp winner. Report it and
                                // keep the chosen whole direction.
                                summary.conflicts += 1;
                                if divergence == Divergence::Unresolved {
                                    summary.diverged.push((*id).into());
                                }
                                match divergence {
                                    Divergence::PreferRemote => b.clone(),
                                    _ => a.clone(),
                                }
                            }
                        }
                    }
                    (Some(a), None) => a.clone(),
                    (None, Some(b)) => b.clone(),
                    (None, None) => unreachable!("union contains only present keys"),
                }
            };
            let left_value = left.and_then(|i| i.value.as_ref());
            if chosen.value.as_ref() != left_value {
                summary.incoming_winners += 1;
                if projection::sensitive(id) {
                    summary.sensitive_changes += 1;
                }
            }
            if chosen.value.is_none() {
                summary.deleted += 1;
                if left.is_some_and(|i| i.value.is_some()) {
                    summary.incoming_deletions += 1;
                }
            }
            if projection::sensitive(id)
                && id != super::HISTORY
                && chosen.value.as_ref() != left_value
                && (chosen.value.is_some() || left_value.is_some())
            {
                summary.credential_changes += 1;
            }
            items.push(chosen);
        }
        let merged = Self {
            version: 1,
            collection: self.collection.clone(),
            items,
            snapshots: remote.snapshots.clone(),
        };
        Ok((merged, summary))
    }
    pub fn encrypt(&self, password: &[u8], now: u64) -> Result<Vec<u8>> {
        envelope::seal(&self.encode(now)?, password, &self.collection)
    }
    pub fn decrypt(bytes: &[u8], password: &[u8], collection: &str, now: u64) -> Result<Self> {
        Self::decode(
            &envelope::open(bytes, password, collection)?,
            collection,
            now,
        )
    }
    /// Opaque dataset identifier in the stored object's plaintext header; no
    /// key derivation runs. `None` for absent/garbage headers.
    pub fn header_collection(bytes: &[u8]) -> Option<String> {
        envelope::header_collection(bytes)
    }
    /// Decrypt a first-contact object whose header carries a DIFFERENT
    /// collection than this device expects, using the header's own identifier.
    /// Success proves the password matches the dataset's creator while the
    /// identifier predates derivation (manual/random collection era); the
    /// document comes back still addressed under that legacy identifier.
    pub fn decrypt_legacy(bytes: &[u8], password: &[u8], now: u64) -> Result<Self> {
        let (plain, collection) = envelope::open_legacy(bytes, password)?;
        Self::decode(&plain, &collection, now)
    }
    /// Same items, addressed under this device's expected collection. Only a
    /// caller that just proved the password (decrypt_legacy) may adopt: the
    /// next conditional publication rewrites the object under the derived
    /// identifier, migrating the dataset without deleting any archive.
    fn rekey(&self, collection: &str) -> Result<Self> {
        if !opaque(collection) || !opaque(&self.collection) {
            return Err(invalid("rekey.collection"));
        }
        Ok(Self {
            version: 1,
            collection: collection.into(),
            items: self.items.clone(),
            snapshots: self.snapshots.clone(),
        })
    }
}

/// Validator of one stored cloud object: the server's strong ETag — the only
/// form that may travel back as an `If-Match` precondition — or, for a server
/// that returns no ETag, a validator derived from the verified content itself.
/// A weak ETag (`W/`) is neither: it cannot guard a publication.
///
/// Both spell in one string, which is also the device-local ledger spelling:
/// a server ETag exactly as sent (quotes included), or a content validator
/// under its reserved unquoted prefix. Provider HTTP implementations must
/// disable redirects and never log this opaque server value, credentials,
/// URLs or response bodies.
#[derive(Clone, PartialEq, Eq)]
pub struct EntityTag(String);
/// Spelling of a content validator: the SHA-256 of the exact ciphertext that
/// was read back, optionally followed by the server's Last-Modified. A server
/// ETag always starts with a quote, so the prefix can never collide with one.
const CONTENT_VALIDATOR: &str = "hspterm-sha256:";
impl EntityTag {
    /// A strong ETag exactly as the server sent it.
    pub fn parse(value: &str) -> Result<Self> {
        let bytes = value.as_bytes();
        if bytes.len() < 2
            || bytes.len() > 1024
            || bytes[0] != b'"'
            || bytes[bytes.len() - 1] != b'"'
            || !bytes[1..bytes.len() - 1]
                .iter()
                .all(|b| *b == 0x21 || (0x23..=0x7e).contains(b) || *b >= 0x80)
        {
            return Err(invalid("etag.parse"));
        }
        Ok(Self(value.into()))
    }
    /// The validator of content a server returned without a strong ETag (some
    /// reverse proxies and tunnels strip it from PUT, GET or both). It
    /// identifies the stored content for this device only: it is compared
    /// against a fresh GET before a publication and never sent to a server.
    pub(crate) fn content(digest: String, last_modified: Option<String>) -> Self {
        Self(match last_modified {
            Some(modified) => format!("{CONTENT_VALIDATOR}{digest};last-modified={modified}"),
            None => format!("{CONTENT_VALIDATOR}{digest}"),
        })
    }
    /// True when no strong server ETag backs this validator: a publication
    /// must not send `If-Match` for it.
    pub fn is_content(&self) -> bool {
        self.0.starts_with(CONTENT_VALIDATOR)
    }
    /// The `If-Match` value, for a strong server ETag only.
    pub fn header_value(&self) -> Option<&str> {
        (!self.is_content()).then_some(self.0.as_str())
    }
    /// Whether both validators identify the same stored content. Content
    /// validators match by digest alone (a server may touch Last-Modified
    /// without a write); anything else matches only itself.
    pub fn same_content(&self, other: &Self) -> bool {
        if self.is_content() && other.is_content() {
            self.digest() == other.digest()
        } else {
            self == other
        }
    }
    fn digest(&self) -> &str {
        self.0[CONTENT_VALIDATOR.len()..]
            .split(';')
            .next()
            .unwrap_or_default()
    }
    /// Device-local ledger spelling (the same string).
    pub(crate) fn encode(&self) -> String {
        self.0.clone()
    }
    /// The validator a ledger stored, in either spelling.
    pub(crate) fn decode(stored: &str) -> Result<Self> {
        if !stored.starts_with(CONTENT_VALIDATOR) {
            return Self::parse(stored);
        }
        let rest = &stored[CONTENT_VALIDATOR.len()..];
        let (digest, modified) = match rest.split_once(";last-modified=") {
            Some((digest, modified)) => (digest, Some(modified)),
            None => (rest, None),
        };
        if !opaque_hex(digest, 64) || modified.is_some_and(|value| !valid_last_modified(value)) {
            return Err(invalid("etag.content_validator"));
        }
        Ok(Self(stored.into()))
    }
}
/// A recorded Last-Modified is a printable ASCII HTTP-date of bounded length.
fn valid_last_modified(value: &str) -> bool {
    !value.is_empty() && value.len() <= 128 && value.bytes().all(|b| (0x20..=0x7e).contains(&b))
}
/// Lowercase hexadecimal of the given length: the 32-character collection and
/// actor identifiers, and the 64-character SHA-256 of a content validator.
fn opaque_hex(value: &str, len: usize) -> bool {
    value.len() == len
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Absence is only an authenticated successful 404, not a timeout, denied
/// request, missing ETag or decoding failure. A write is never blind: a strong
/// server ETag guards the MOVE that replaces the object atomically through
/// `If-Match` (a first creation may not overwrite at all); without one (a
/// content validator) the transport compares the stored content by GET
/// immediately before the staged upload, and every publication is verified
/// by the stored length after it.
#[derive(Clone)]
pub enum PublicationCondition {
    CreateOnly,
    Match(EntityTag),
}

/// Device-local encrypted baseline. It must be published atomically with the
/// matching configuration; it is excluded from complete backups and cloud data.
pub struct Baseline {
    prior: Option<Bytes>,
    scope: String,
    document: Document,
    actor: String,
    etag: Option<EntityTag>,
    /// Pending stamps in the journal at load time; `None` when this device
    /// keeps no journal. Diagnostic metadata only.
    pending: Option<usize>,
}
pub struct LocalProposal {
    operation: u128,
    scope: String,
    source_revision: String,
    document: Document,
    journal: Option<Bytes>,
    settings: settings::Checkpoint,
    actor: String,
}
impl LocalProposal {
    pub fn document(&self) -> &Document {
        &self.document
    }
    /// Device-local identity of the frozen sync-visible source. A remembered
    /// whole-direction choice is tied to it: the same local state keeps the
    /// answer, any real local edit asks again.
    pub fn source_revision(&self) -> &str {
        &self.source_revision
    }
}
/// Non-secret baseline metadata for failure diagnostics.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct BaselineInfo {
    /// No stored ETag: this device never completed an exchange with the target.
    pub first_contact: bool,
    /// This device holds an acknowledged ledger (false: an unpublished baseline).
    pub ledger: bool,
    pub ledger_items: usize,
    pub journal_pending: Option<usize>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Ledger {
    version: u32,
    actor: String,
    etag: Option<String>,
    document: WireDocument,
}
#[derive(Serialize)]
struct LedgerRef<'a> {
    version: u32,
    actor: &'a str,
    etag: Option<&'a str>,
    document: DocumentRef<'a>,
}
impl Baseline {
    /// Diagnostic metadata of the loaded baseline: whether this is a first
    /// contact (no stored ETag), the number of acknowledged ledger units and
    /// the number of pending journal stamps (`None`: no journal).
    pub fn diagnostics(&self) -> BaselineInfo {
        BaselineInfo {
            first_contact: self.etag.is_none(),
            ledger: self.prior.is_some(),
            ledger_items: self.items(),
            journal_pending: self.pending,
        }
    }
    pub fn items(&self) -> usize {
        self.document.items.len()
    }
    /// Recover a device whose configuration diverged from its acknowledged
    /// ledger WITHOUT any pending journal stamp. `Document::capture` reads
    /// such a unit as an edit no journal entry explains and fails every
    /// exchange with `Changed`, so nothing could ever repair it: the repair
    /// itself needs an exchange. The divergence is exactly what this device
    /// holds (a changed or added unit), so it is recorded as what it is — a
    /// pending local mutation — and the next exchange publishes it under the
    /// ordinary three-way merge. A unit the cloud changed as well still needs
    /// the explicit direction.
    ///
    /// This state is left behind when an apply materializes a unit in this
    /// device's own representation without reporting the difference (versions
    /// before the apply-time drift check did so for same-endpoint host folds
    /// and records re-serialized on restore), and by a configuration restored
    /// from a backup under a newer ledger. Nothing is dropped: the local form
    /// is published, never replaced.
    ///
    /// Returns the re-stamped unit ids (empty when nothing needed repair).
    pub fn restamp_unjournaled(&self, vault: &mut Vault, now: u64) -> Result<Vec<String>> {
        let (raw, journal) = journal::load(vault, now)?;
        // Without a journal the capture allocates its own stamps for every
        // changed unit, so there is nothing a stamp could explain.
        let Some(mut journal) = journal else {
            return Ok(Vec::new());
        };
        // `load` reports this as a source change; do not paper over it.
        if journal.actor != self.actor {
            return Ok(Vec::new());
        }
        // A failure below is about this device's records or a concurrent
        // writer, never about a source that moved during an exchange.
        diag::set(|notes| notes.reason = Some("recover.materialize"));
        let diverged = self.document.unstamped(vault, &journal)?;
        if diverged.is_empty() {
            diag::reset();
            return Ok(Vec::new());
        }
        let units: Vec<String> = diverged.iter().map(|(id, _)| id.clone()).collect();
        diag::diverged(&diverged);
        let encoded = journal.restamp(units.iter().cloned(), now)?;
        if !vault.apply_checked(
            &[(journal::RECORD, raw.as_ref().map(slice))],
            &[RecordChange::Put(journal::RECORD, &encoded)],
        )? {
            diag::set(|notes| notes.reason = Some("recover.journal_cas"));
            return Err(SyncError::Changed);
        }
        // The repair succeeded: nothing of it belongs to a later failure.
        diag::reset();
        Ok(units)
    }
    pub fn ensure_current(&self, vault: &Vault, proposal: &LocalProposal, now: u64) -> Result<()> {
        let reason = if vault.instance_id() != self.scope || proposal.scope != self.scope {
            Some("ensure.scope")
        } else if vault
            .get_bounded(LEDGER, MAX_PLAIN)?
            .as_deref()
            .map(Vec::as_slice)
            != self.prior.as_ref().map(slice)
        {
            Some("ensure.ledger_replaced")
        } else if !journal::same_source(vault, proposal.journal.as_ref().map(slice), now)? {
            Some("ensure.journal_actor")
        } else if !settings::checkpoint(vault)?.same_binding(&proposal.settings) {
            Some("ensure.settings_binding")
        } else if Snapshot::capture_kind(vault, false)
            .map_err(backup_error)?
            .revision(vault)
            != proposal.source_revision
        {
            Some("ensure.source_revision")
        } else {
            None
        };
        if let Some(reason) = reason {
            diag::set(|notes| notes.reason = Some(reason));
            return Err(SyncError::Changed);
        }
        Ok(())
    }
    pub fn prepare_acknowledged(
        &self,
        vault: &Vault,
        proposal: &LocalProposal,
        acknowledged: &Acknowledged,
        now: u64,
    ) -> Result<ApplyPlan> {
        if acknowledged.operation != proposal.operation {
            diag::set(|notes| notes.reason = Some("apply.operation"));
            return Err(SyncError::Changed);
        }
        self.prepare_apply_folded(
            vault,
            proposal,
            &acknowledged.document,
            Some(acknowledged.etag.clone()),
            &acknowledged.folds,
            now,
        )
    }
    pub fn document(&self) -> &Document {
        &self.document
    }
    pub fn etag(&self) -> Option<&EntityTag> {
        self.etag.as_ref()
    }
    pub fn capture_local(&self, vault: &Vault, now: u64) -> Result<LocalProposal> {
        if vault.instance_id() != self.scope
            || vault
                .get_bounded(LEDGER, MAX_PLAIN)?
                .as_deref()
                .map(Vec::as_slice)
                != self.prior.as_ref().map(slice)
        {
            diag::set(|notes| notes.reason = Some("capture.ledger_replaced"));
            return Err(SyncError::Changed);
        }
        let settings = settings::checkpoint(vault)?;
        let (journal, journal_state) = journal::load(vault, now)?;
        let before = Snapshot::capture_kind(vault, false).map_err(backup_error)?;
        let document = self.document.capture(vault, &self.actor, now)?;
        let after = Snapshot::capture_kind(vault, false).map_err(backup_error)?;
        let revision = before.revision(vault);
        // A write that landed while the proposal was captured would freeze a
        // state that no longer exists.
        let reason = if after.revision(vault) != revision {
            Some("capture.source_changed_during_capture")
        } else if !journal::same_source(vault, journal.as_ref().map(slice), now)? {
            Some("capture.journal_actor")
        } else if !settings::checkpoint(vault)?.same_binding(&settings) {
            Some("capture.settings_binding")
        } else {
            None
        };
        if let Some(reason) = reason {
            diag::set(|notes| {
                notes.reason = Some(reason);
                notes.ledger = Some(true);
                notes.ledger_items = Some(self.items());
                notes.journal_pending = journal_state.as_ref().map(|j| j.pending_len());
            });
            return Err(SyncError::Changed);
        }
        Ok(LocalProposal {
            actor: self.actor.clone(),
            operation: rand::random(),
            scope: self.scope.clone(),
            source_revision: revision,
            document,
            journal,
            settings,
        })
    }
    /// Reading the baseline never triggers a network operation. A new device
    /// starts with an EMPTY baseline, so local absence cannot delete cloud data.
    pub fn load(vault: &Vault, collection: &str, now: u64) -> Result<Self> {
        let prior = vault.get_bounded(LEDGER, MAX_PLAIN)?.map(Arc::new);
        let (_, journal) = journal::load(vault, now)?;
        let (actor, etag, document) = match &prior {
            Some(bytes) => {
                let ledger: Ledger = serde_json::from_slice(slice(bytes)).map_err(|e| {
                    let error = decode_reason(&e, "ledger.unknown_field", "ledger.shape");
                    diag::set(|notes| {
                        notes.ledger = Some(true);
                        notes.first_contact = Some(false);
                    });
                    error
                })?;
                // A ledger version above this reader's was left by a NEWER
                // HSPTerm (a downgrade): intact, unreadable here.
                let rejected = if ledger.version > 1 {
                    Some(newer_dataset("ledger.version"))
                } else if ledger.version == 0 {
                    Some(invalid("ledger.version"))
                } else if !opaque(&ledger.actor) {
                    Some(invalid("ledger.actor"))
                } else {
                    None
                };
                if let Some(error) = rejected {
                    diag::set(|notes| {
                        notes.ledger = Some(true);
                        notes.first_contact = Some(false);
                    });
                    return Err(error);
                }
                if ledger.document.collection != collection {
                    // The acknowledged dataset is another collection than the
                    // target's: a target switch that never completed, never a
                    // password problem.
                    diag::set(|notes| {
                        notes.ledger = Some(true);
                        notes.first_contact = Some(false);
                    });
                    return Err(invalid("ledger.collection"));
                }
                let document = ledger.document.into_document();
                if let Err(error) = document.validate(now) {
                    diag::set(|notes| {
                        notes.ledger = Some(true);
                        notes.ledger_items = Some(document.items.len());
                        notes.first_contact = Some(false);
                    });
                    return Err(error);
                }
                (ledger.actor, ledger.etag, document)
            }
            None => (
                journal
                    .as_ref()
                    .map(|j| j.actor.clone())
                    .unwrap_or_else(|| format!("{:032x}", rand::random::<u128>())),
                None,
                Document::empty(collection)?,
            ),
        };
        if journal.as_ref().is_some_and(|j| j.actor != actor) {
            // The device-local journal was rebased under another actor than
            // the ledger (an interrupted target switch), never a retry state.
            diag::set(|notes| {
                notes.reason = Some("baseline.journal_actor");
                notes.ledger = Some(prior.is_some());
                notes.first_contact = Some(etag.is_none());
                notes.ledger_items = Some(document.items.len());
                notes.journal_pending = journal.as_ref().map(|j| j.pending_len());
            });
            return Err(SyncError::Changed);
        }
        Ok(Self {
            scope: vault.instance_id().into(),
            prior,
            actor,
            etag: etag.as_deref().map(EntityTag::decode).transpose()?,
            document,
            pending: journal.as_ref().map(|j| j.pending_len()),
        })
    }
    /// The caller only prepares this after the provider has acknowledged a
    /// conditional publication, or after deciding that downloaded content needs
    /// no publication. Never acknowledge a rejected/unknown PUT as committed.
    /// Test seam for a publication that folded no host entry.
    #[cfg(test)]
    fn prepare_apply(
        &self,
        vault: &Vault,
        proposal: &LocalProposal,
        merged: &Document,
        etag: Option<EntityTag>,
        now: u64,
    ) -> Result<ApplyPlan> {
        self.prepare_apply_folded(vault, proposal, merged, etag, &BTreeMap::new(), now)
    }
    /// `folds` are the host entries the exchange merged into another cloud
    /// identity with the same endpoint; see [`projection::Projection::localize`].
    fn prepare_apply_folded(
        &self,
        vault: &Vault,
        proposal: &LocalProposal,
        merged: &Document,
        etag: Option<EntityTag>,
        folds: &BTreeMap<String, String>,
        now: u64,
    ) -> Result<ApplyPlan> {
        let source_changed = |reason: &'static str| {
            diag::set(|notes| notes.reason = Some(reason));
            Err(SyncError::Changed)
        };
        if vault.instance_id() != self.scope
            || proposal.scope != self.scope
            || merged.collection != self.document.collection
        {
            return source_changed("apply.scope_or_collection");
        }
        let actual = vault.get_bounded(LEDGER, MAX_PLAIN)?;
        if actual.as_deref().map(Vec::as_slice) != self.prior.as_ref().map(slice) {
            return source_changed("apply.ledger_replaced");
        }
        let (journal_raw, journal) = journal::load(vault, now)?;
        if !journal::same_source(vault, proposal.journal.as_ref().map(slice), now)? {
            return source_changed("apply.journal_actor");
        }
        if !settings::checkpoint(vault)?.same_binding(&proposal.settings) {
            return source_changed("apply.settings_binding");
        }
        if Snapshot::capture_kind(vault, false)
            .map_err(backup_error)?
            .revision(vault)
            != proposal.source_revision
        {
            return source_changed("apply.source_revision_before");
        }
        merged.validate(now)?;
        let current = Snapshot::capture(vault).map_err(backup_error)?;
        // The full restore capture and this projection check bracket external
        // SQLite writers. prepare_restore compares that full revision again;
        // its IMMEDIATE transaction later rejects rows/phantoms after staging.
        if Snapshot::capture_kind(vault, false)
            .map_err(backup_error)?
            .revision(vault)
            != proposal.source_revision
        {
            return source_changed("apply.source_revision_after");
        }
        // From here on the candidate is this device's materialization of the
        // acknowledged document: a failure is about the data or this device's
        // own records, never about a source that moved.
        diag::set(|notes| notes.reason = Some("apply.materialize"));
        let local = projection::Projection::from_snapshot(&current)?;
        let mut remote = merged.projection();
        let identities = remote.localize(vault, &local, folds)?;
        let incoming = remote.snapshot()?;
        // Only changed units get the restore path's independent credential IDs;
        // unchanged hosts retain their exact local records and active identity.
        let ids: std::collections::BTreeSet<_> = local
            .units
            .keys()
            .chain(remote.units.keys())
            .cloned()
            .collect();
        let selected: Vec<_> = ids
            .into_iter()
            .filter(|id| local.units.get(id) != remote.units.get(id))
            .collect();
        let prepared = restore::prepare_restore(
            vault,
            &incoming,
            &self.scope,
            &current.revision(vault),
            &selected,
        )
        .map_err(backup_error)?;
        // The ledger must equal what the next local capture produces. A unit the apply
        // materializes differently from the acknowledged bytes stays pending in the
        // journal, so the next exchange publishes that form instead of reporting an
        // unjournaled source change on every attempt.
        let drifted = match &journal {
            Some(_) => reconciliation::materialized_drift(&prepared, &identities.1, merged)?,
            None => Vec::new(),
        };
        let next = json(&LedgerRef {
            version: 1,
            actor: &self.actor,
            etag: etag.as_ref().map(EntityTag::encode).as_deref(),
            document: merged.serializable(),
        })
        .map_err(backup_error)?;
        if next.len() > MAX_PLAIN {
            return Err(SyncError::Capacity);
        }
        Ok(ApplyPlan {
            changed_units: selected,
            prepared: prepared.with_cloud_checkpoint(
                self.prior.clone(),
                next,
                journal
                    .map(|j| {
                        j.acknowledged(merged, &drifted, now)
                            .map(|raw| (journal_raw, Arc::new(raw)))
                    })
                    .transpose()?,
                proposal.settings.rows(),
                identities,
                journal::direction_row(vault)?,
            ),
        })
    }
}
pub struct ApplyPlan {
    prepared: PreparedRestore,
    changed_units: Vec<String>,
}
impl ApplyPlan {
    pub fn changed_units(&self) -> &[String] {
        &self.changed_units
    }
    pub fn changed_hosts(&self) -> &[String] {
        &self.prepared.changed_hosts
    }
    pub fn next_scope(&self) -> &str {
        self.prepared.next_scope()
    }
    pub fn inspect_candidate<T>(
        &self,
        f: impl FnOnce(&mut Vault) -> super::Result<T>,
    ) -> super::Result<T> {
        self.prepared.inspect_candidate(f)
    }
    /// Same Agent write gate/transfer-before-Vault lock ordering and precompiled
    /// runtime publication contract as backup restore. Does not reconnect SSH.
    pub fn commit(self, vault: &mut Vault) -> Result<()> {
        self.prepared.commit(vault).map_err(backup_error)
    }
}
