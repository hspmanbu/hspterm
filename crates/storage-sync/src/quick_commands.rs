//! Quick commands: button text the UI sends to the focused terminal as typed
//! input. This module only stores the configuration; nothing here runs,
//! resolves or sends a command.
//!
//! The record travels in the encrypted backup and in cloud configuration
//! sync, never in the plaintext export. A deletion writes a tombstone into the
//! document instead of dropping the entry, so a merge with a device that still
//! holds the entry cannot revive it; `list`, `list_for_host`, `reorder` and
//! `delete` hide tombstones from the caller and an `upsert` of the same ID
//! clears one. See [`Document::merge`] for the merge semantics and
//! [`TOMBSTONE_RETENTION_MS`] for how long a tombstone outlives its deletion.
use crate::{Repository, RepositoryError, StorageError, Vault};
use serde::{Deserialize, Serialize};
use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::time::{SystemTime, UNIX_EPOCH};
use zeroize::Zeroizing;

pub const RECORD: &str = "quick-commands-v1";
pub const MAX_BYTES: usize = 4 * 1024 * 1024;
const VERSION: u32 = 1;
const MAX_ITEMS: usize = 1_000;
const MAX_ID_BYTES: usize = 128;
const MAX_NAME_BYTES: usize = 1024;
const MAX_COMMAND_BYTES: usize = 4096;
const MAX_GROUP_BYTES: usize = 256;
const MAX_SORT_ORDER: u32 = 1_000_000;
/// Tombstones are bookkeeping, not content: they never count towards
/// `MAX_ITEMS`, but they are bounded too so a device that deletes far more
/// than it keeps cannot grow the record without limit. Once the bound is
/// exceeded the oldest are dropped first.
pub(crate) const MAX_TOMBSTONES: usize = 1_000;
/// How long a tombstone survives its deletion. It must outlive the last edit
/// any offline device still holds for the entry, otherwise that device's next
/// merge would read "deleted here, unchanged there" as a one-sided change and
/// revive the entry. Expired tombstones are dropped by the merge and by every
/// local write, never by a read.
pub(crate) const TOMBSTONE_RETENTION_MS: u64 = 90 * 24 * 60 * 60 * 1000;
#[derive(thiserror::Error, Debug)]
pub enum QuickCommandError {
    #[error(transparent)]
    Storage(#[from] StorageError),
    #[error(transparent)]
    Repository(#[from] RepositoryError),
    #[error("快捷命令无效或所属主机不存在；未保存")]
    Invalid,
    #[error("快捷命令已不存在，请刷新列表")]
    Missing,
    #[error("快捷命令格式无效或版本不受支持；未覆盖原数据")]
    Format,
    #[error("快捷命令超过安全容量；未修改原数据")]
    Capacity,
    #[error("系统时钟无效；未保存快捷命令")]
    Clock,
}
type Result<T> = std::result::Result<T, QuickCommandError>;
/// One entry of the quick-command area. `host_id` None means the command
/// applies to every host; Some means only that host's terminal. The ID is
/// chosen by the caller and unique within the document.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct QuickCommand {
    pub id: String,
    /// Button text (trimmed on save); the full command is shown as tooltip.
    pub name: String,
    /// Sent verbatim as typed input. Trailing whitespace can be deliberate
    /// (`tail -f ` with `send_enter` off), so it is never trimmed.
    pub command: String,
    /// Free-form tag; entries of one tag sit together. Empty = no group.
    pub group_name: String,
    pub host_id: Option<String>,
    /// Whether Enter follows the text.
    #[serde(default = "send_enter_default")]
    pub send_enter: bool,
    /// Display position within the scope (global, or that one host).
    pub sort_order: u32,
    /// Unix milliseconds of the last upsert; set by the repository.
    pub updated_at: u64,
}
fn send_enter_default() -> bool {
    true
}
impl QuickCommand {
    /// Shape only. Whether the host still exists is checked on save, so a
    /// deleted host's entries stay readable instead of vanishing.
    fn valid(&self) -> bool {
        plain(&self.id, MAX_ID_BYTES)
            && !self.id.trim().is_empty()
            && plain(&self.name, MAX_NAME_BYTES)
            && !self.name.trim().is_empty()
            && self.command.len() <= MAX_COMMAND_BYTES
            && !self.command.trim().is_empty()
            && !self.command.contains('\0')
            && plain(&self.group_name, MAX_GROUP_BYTES)
            && self
                .host_id
                .as_ref()
                .is_none_or(|id| crate::repository::valid_id(id, "host"))
            && self.sort_order <= MAX_SORT_ORDER
    }
}
/// The marker a deletion leaves behind. `deleted_at` competes with the
/// `updated_at` of live entries when two documents are merged.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Tombstone {
    pub id: String,
    pub deleted_at: u64,
}
/// One stored item: a live entry or the tombstone of a deleted one. Untagged
/// keeps the stored shape of a live entry exactly as it was before tombstones
/// existed; `deny_unknown_fields` on both variants makes an item carrying
/// both shapes unreadable rather than guessed.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub(crate) enum Entry {
    Live(QuickCommand),
    Deleted(Tombstone),
}
impl Entry {
    fn id(&self) -> &str {
        match self {
            Entry::Live(item) => &item.id,
            Entry::Deleted(tombstone) => &tombstone.id,
        }
    }
    /// When this form of the entry was written.
    fn stamp(&self) -> u64 {
        match self {
            Entry::Live(item) => item.updated_at,
            Entry::Deleted(tombstone) => tombstone.deleted_at,
        }
    }
    fn valid(&self) -> bool {
        match self {
            Entry::Live(item) => item.valid(),
            Entry::Deleted(tombstone) => {
                plain(&tombstone.id, MAX_ID_BYTES)
                    && !tombstone.id.trim().is_empty()
                    && tombstone.deleted_at > 0
            }
        }
    }
}
/// Bounded, control-character-free text (the command body is exempt: only
/// NUL is rejected there).
fn plain(value: &str, max: usize) -> bool {
    value.len() <= max && !value.chars().any(char::is_control)
}
fn now_millis() -> Result<u64> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| QuickCommandError::Clock)?
        .as_millis()
        .try_into()
        .map_err(|_| QuickCommandError::Clock)
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Document {
    version: u32,
    items: Vec<Entry>,
}
/// Parses and validates a stored record. A future version, a duplicate ID
/// (live or tombstone) or an ambiguous item makes the document unreadable;
/// nothing is then replaced by a default.
pub(crate) fn parse(raw: &[u8]) -> Result<Document> {
    if raw.len() > MAX_BYTES {
        return Err(QuickCommandError::Capacity);
    }
    let value: Document = serde_json::from_slice(raw).map_err(|_| QuickCommandError::Format)?;
    value.validate()?;
    if value.live_count() > MAX_ITEMS {
        return Err(QuickCommandError::Format);
    }
    Ok(value)
}
pub(crate) fn encode(document: &Document) -> Result<Zeroizing<Vec<u8>>> {
    document.validate()?;
    if document.live_count() > MAX_ITEMS {
        return Err(QuickCommandError::Capacity);
    }
    let raw = Zeroizing::new(serde_json::to_vec(document).map_err(|_| QuickCommandError::Format)?);
    if raw.len() > MAX_BYTES {
        return Err(QuickCommandError::Capacity);
    }
    Ok(raw)
}
/// Rewrites the `host_id` of live entries through the cloud identity aliases
/// (the sync folds two host entries with the same endpoint into one ID). The
/// bytes come back verbatim when nothing matches, so an unrelated
/// reconciliation never looks like an edit of this document.
pub(crate) fn remap_hosts(
    raw: &[u8],
    aliases: &BTreeMap<String, String>,
) -> Result<Zeroizing<Vec<u8>>> {
    let mut document = parse(raw)?;
    let mut changed = false;
    for entry in &mut document.items {
        if let Entry::Live(item) = entry
            && let Some(mapped) = item.host_id.as_ref().and_then(|host| aliases.get(host))
        {
            item.host_id = Some(mapped.clone());
            changed = true;
        }
    }
    if changed {
        encode(&document)
    } else {
        Ok(Zeroizing::new(raw.to_vec()))
    }
}
/// Whether two stored records carry the same entries regardless of their
/// stored order. The sync keeps a side's exact bytes whenever that side
/// already holds the merge result, so a re-encoding alone never counts as an
/// edit of the document.
pub(crate) fn same_entries(a: &[u8], b: &[u8]) -> Result<bool> {
    fn key(document: &Document) -> Vec<&Entry> {
        let mut items: Vec<&Entry> = document.items.iter().collect();
        items.sort_by(|x, y| x.id().cmp(y.id()));
        items
    }
    Ok(key(&parse(a)?) == key(&parse(b)?))
}
impl Document {
    fn empty() -> Self {
        Self {
            version: VERSION,
            items: Vec::new(),
        }
    }
    /// A version-1 document from the given items, for callers that build or
    /// merge documents outside the repository.
    #[cfg(test)]
    pub(crate) fn new(items: Vec<Entry>) -> Self {
        Self {
            version: VERSION,
            items,
        }
    }
    fn live(&self) -> impl Iterator<Item = &QuickCommand> {
        self.items.iter().filter_map(|entry| match entry {
            Entry::Live(item) => Some(item),
            Entry::Deleted(_) => None,
        })
    }
    pub(crate) fn live_mut(&mut self) -> impl Iterator<Item = &mut QuickCommand> {
        self.items.iter_mut().filter_map(|entry| match entry {
            Entry::Live(item) => Some(item),
            Entry::Deleted(_) => None,
        })
    }
    /// Every stored item, live entries and tombstones alike, in stored order.
    #[cfg(test)]
    pub(crate) fn items_mut(&mut self) -> &mut [Entry] {
        &mut self.items
    }
    /// Entries a caller can see; tombstones are not counted.
    pub(crate) fn live_count(&self) -> usize {
        self.live().count()
    }
    /// Deletion markers currently carried by the document.
    pub(crate) fn tombstone_count(&self) -> usize {
        self.items.len() - self.live_count()
    }
    /// The live entry or tombstone stored under `id`.
    pub(crate) fn get(&self, id: &str) -> Option<&Entry> {
        self.items.iter().find(|entry| entry.id() == id)
    }
    fn validate(&self) -> Result<()> {
        let mut seen = HashSet::new();
        if self.version != VERSION
            || self
                .items
                .iter()
                .any(|entry| !entry.valid() || !seen.insert(entry.id()))
        {
            return Err(QuickCommandError::Format);
        }
        Ok(())
    }
    /// Drops tombstones past their retention, then the oldest ones beyond
    /// [`MAX_TOMBSTONES`]. Live entries are never touched.
    fn pruned(mut self, now: u64) -> Self {
        self.items.retain(|entry| match entry {
            Entry::Live(_) => true,
            Entry::Deleted(tombstone) => {
                tombstone.deleted_at.saturating_add(TOMBSTONE_RETENTION_MS) > now
            }
        });
        let excess = self.tombstone_count().saturating_sub(MAX_TOMBSTONES);
        if excess > 0 {
            let mut times: Vec<u64> = self
                .items
                .iter()
                .filter_map(|entry| match entry {
                    Entry::Deleted(tombstone) => Some(tombstone.deleted_at),
                    Entry::Live(_) => None,
                })
                .collect();
            times.sort_unstable();
            let cutoff = times[excess - 1];
            self.items
                .retain(|entry| !matches!(entry, Entry::Deleted(t) if t.deleted_at <= cutoff));
        }
        self
    }
    /// Three-way merge by entry ID: `a` is the local document, `b` the cloud's
    /// and `base` the last form both sides had acknowledged. An entry changed
    /// on one side only is taken from that side, so two devices adding
    /// different entries keep both. An entry changed on both sides is decided
    /// by time: the later `updated_at`/`deleted_at` wins, so a deletion beats an
    /// earlier edit and an edit made after a deletion revives the entry. A
    /// document cannot carry a conflict copy of an entry, so equal times
    /// resolve deterministically: a live entry wins against a tombstone, then
    /// the lexicographically smaller encoding. An entry missing without a
    /// tombstone never deletes. Expired tombstones are dropped here.
    pub(crate) fn merge(
        a: Option<&Document>,
        b: Option<&Document>,
        base: Option<&Document>,
        now: u64,
    ) -> Result<Self> {
        let empty = Self::empty();
        let (a, b, base) = (
            a.unwrap_or(&empty),
            b.unwrap_or(&empty),
            base.unwrap_or(&empty),
        );
        let ids: BTreeSet<&str> = a
            .items
            .iter()
            .chain(&b.items)
            .chain(&base.items)
            .map(Entry::id)
            .collect();
        let mut items = Vec::with_capacity(ids.len());
        for id in ids {
            let (left, right, old) = (a.get(id), b.get(id), base.get(id));
            let chosen = if left == right {
                left
            } else if left == old {
                right
            } else if right == old {
                left
            } else {
                Some(newer(left, right))
            };
            if let Some(entry) = chosen {
                items.push(entry.clone());
            }
        }
        let merged = Self {
            version: VERSION,
            items,
        };
        merged.validate()?;
        Ok(merged.pruned(now))
    }
}
/// The side that changed an entry later. Both absent cannot happen (the
/// sides differ). A live entry outranks a tombstone written at the same
/// time; otherwise the lexicographically smaller encoding wins, so every
/// device merging the same two forms picks the same one.
fn newer<'a>(left: Option<&'a Entry>, right: Option<&'a Entry>) -> &'a Entry {
    let (Some(left), Some(right)) = (left, right) else {
        return left
            .or(right)
            .expect("differing sides cannot both be absent");
    };
    let rank = |entry: &Entry| (entry.stamp(), usize::from(matches!(entry, Entry::Live(_))));
    match rank(left).cmp(&rank(right)) {
        Ordering::Greater => left,
        Ordering::Less => right,
        Ordering::Equal => {
            let encode = |entry: &Entry| serde_json::to_vec(entry).unwrap_or_default();
            if encode(left) <= encode(right) {
                left
            } else {
                right
            }
        }
    }
}
/// Globals first, then by host ID, each scope by `sort_order`; the ID breaks
/// ties so the order is total and stable.
fn display_order(a: &QuickCommand, b: &QuickCommand) -> Ordering {
    (a.host_id.is_some(), a.host_id.as_deref())
        .cmp(&(b.host_id.is_some(), b.host_id.as_deref()))
        .then(a.sort_order.cmp(&b.sort_order))
        .then_with(|| a.id.cmp(&b.id))
}
pub struct QuickCommandRepository<'a> {
    vault: &'a mut Vault,
}
impl<'a> QuickCommandRepository<'a> {
    pub fn new(vault: &'a mut Vault) -> Self {
        Self { vault }
    }
    /// Backup validation: the record must parse. Nothing is written.
    pub(crate) fn validate_backup(&self) -> Result<()> {
        self.read().map(|_| ())
    }
    /// An absent record is an empty list; nothing is written until the first
    /// change, and an unreadable or future document is never replaced.
    fn read(&self) -> Result<Document> {
        match self.vault.get_bounded(RECORD, MAX_BYTES)? {
            Some(raw) => parse(&raw),
            None => Ok(Document::empty()),
        }
    }
    fn write(&mut self, document: Document, now: u64) -> Result<()> {
        let raw = encode(&document.pruned(now))?;
        self.vault.put(RECORD, &raw)?;
        Ok(())
    }
    /// Every entry in display order.
    pub fn list(&self) -> Result<Vec<QuickCommand>> {
        let mut items: Vec<_> = self.read()?.live().cloned().collect();
        items.sort_by(display_order);
        Ok(items)
    }
    /// The entries a terminal of `host_id` shows: the global ones plus that
    /// host's own, in display order. None lists the global ones alone.
    pub fn list_for_host(&self, host_id: Option<&str>) -> Result<Vec<QuickCommand>> {
        if host_id.is_some_and(|id| !crate::repository::valid_id(id, "host")) {
            return Err(QuickCommandError::Invalid);
        }
        Ok(self
            .list()?
            .into_iter()
            .filter(|item| item.host_id.is_none() || item.host_id.as_deref() == host_id)
            .collect())
    }
    /// Inserts a new entry or replaces every field of the existing one with
    /// the same ID; an ID that was deleted is revived and its tombstone
    /// cleared. A scoped entry needs its formally saved host. Returns the
    /// stored entry with `updated_at` set; the input's `updated_at` is ignored.
    pub fn upsert(&mut self, mut record: QuickCommand) -> Result<QuickCommand> {
        record.name = record.name.trim().to_owned();
        if !record.valid() {
            return Err(QuickCommandError::Invalid);
        }
        if let Some(host) = &record.host_id
            && Repository::new(self.vault).host(host)?.is_none()
        {
            return Err(QuickCommandError::Invalid);
        }
        let now = now_millis()?;
        record.updated_at = now;
        let mut document = self.read()?;
        document.items.retain(|entry| entry.id() != record.id);
        document.items.push(Entry::Live(record.clone()));
        self.write(document, now)?;
        Ok(record)
    }
    /// Removes the entry from every list. The document keeps a tombstone so
    /// another device merging this deletion cannot revive the entry.
    pub fn delete(&mut self, id: &str) -> Result<()> {
        let now = now_millis()?;
        let mut document = self.read()?;
        let entry = document
            .items
            .iter_mut()
            .find(|entry| matches!(entry, Entry::Live(item) if item.id == id))
            .ok_or(QuickCommandError::Missing)?;
        *entry = Entry::Deleted(Tombstone {
            id: id.into(),
            deleted_at: now,
        });
        self.write(document, now)
    }
    /// Stores a new display order: the Nth listed ID gets `sort_order = N`.
    /// Every ID must name an existing entry exactly once; entries not listed
    /// keep their position, so a caller may pass one host's visible list.
    /// Only entries whose position changed get a new `updated_at`.
    pub fn reorder(&mut self, ids: &[String]) -> Result<()> {
        let mut document = self.read()?;
        let mut seen = HashSet::new();
        let mut moved = HashSet::new();
        for (position, id) in ids.iter().enumerate() {
            if !seen.insert(id.as_str()) {
                return Err(QuickCommandError::Invalid);
            }
            let position = u32::try_from(position).map_err(|_| QuickCommandError::Capacity)?;
            let item = document
                .items
                .iter_mut()
                .find_map(|entry| match entry {
                    Entry::Live(item) if item.id == id.as_str() => Some(item),
                    _ => None,
                })
                .ok_or(QuickCommandError::Missing)?;
            if item.sort_order != position {
                item.sort_order = position;
                moved.insert(id.as_str());
            }
        }
        if moved.is_empty() {
            return Ok(());
        }
        let now = now_millis()?;
        for item in document.live_mut() {
            if moved.contains(item.id.as_str()) {
                item.updated_at = now;
            }
        }
        self.write(document, now)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{AuthMethod, Credential, HostRecord};
    fn host(vault: &mut Vault) -> String {
        Repository::new(vault)
            .save(
                HostRecord::new(
                    "Fixture".into(),
                    "fixture.invalid".into(),
                    "fixture".into(),
                    AuthMethod::Password,
                ),
                Some(Credential {
                    secret: "test-only-quick-command-credential".into(),
                    passphrase: None,
                }),
            )
            .unwrap()
            .id
    }
    fn item(id: &str, host: Option<String>, sort_order: u32) -> QuickCommand {
        QuickCommand {
            id: id.into(),
            name: format!(" 按钮 {id} "),
            command: format!("private-command-{id} "),
            group_name: "查看".into(),
            host_id: host,
            send_enter: false,
            sort_order,
            updated_at: 0,
        }
    }
    fn ids(items: &[QuickCommand]) -> Vec<String> {
        items.iter().map(|i| i.id.clone()).collect()
    }
    /// The entry carries no Debug on purpose (command text is never
    /// formatted), so compare field by field.
    fn same(actual: &[QuickCommand], expected: &[QuickCommand]) {
        assert_eq!(actual.len(), expected.len(), "{:?}", ids(actual));
        for (a, e) in actual.iter().zip(expected) {
            assert_eq!(a.id, e.id);
            assert!(a == e, "entry {} differs", a.id);
        }
    }
    fn stored(vault: &Vault) -> serde_json::Value {
        let raw = vault.get(RECORD).unwrap().unwrap();
        serde_json::from_slice(&raw).unwrap()
    }
    fn live_ids(value: &serde_json::Value) -> Vec<String> {
        value["items"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|e| e.get("deleted_at").is_none())
            .map(|e| e["id"].as_str().unwrap().to_owned())
            .collect()
    }
    fn tombstones(value: &serde_json::Value) -> Vec<(String, u64)> {
        value["items"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|e| e.get("deleted_at").is_some())
            .map(|e| {
                (
                    e["id"].as_str().unwrap().to_owned(),
                    e["deleted_at"].as_u64().unwrap(),
                )
            })
            .collect()
    }
    fn at(mut entry: QuickCommand, updated_at: u64) -> Entry {
        entry.updated_at = updated_at;
        Entry::Live(entry)
    }
    fn document(items: Vec<Entry>) -> Document {
        Document {
            version: VERSION,
            items,
        }
    }
    fn merge(a: &Document, b: &Document, base: Option<&Document>, now: u64) -> Document {
        Document::merge(Some(a), Some(b), base, now).unwrap()
    }
    const DAY: u64 = 24 * 60 * 60 * 1000;
    #[test]
    fn empty_vault_lists_nothing_and_entries_reopen_encrypted() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("quick.vault");
        let mut vault = Vault::create(&path, b"test-only-quick-master").unwrap();
        let repo = QuickCommandRepository::new(&mut vault);
        assert!(repo.list().unwrap().is_empty());
        assert!(repo.list_for_host(None).unwrap().is_empty());
        assert!(vault.get(RECORD).unwrap().is_none());
        let a = host(&mut vault);
        let mut repo = QuickCommandRepository::new(&mut vault);
        let global = repo.upsert(item("preset-ls", None, 0)).unwrap();
        assert_eq!(global.name, "按钮 preset-ls");
        // The command body is stored verbatim, trailing space included.
        assert_eq!(global.command, "private-command-preset-ls ");
        assert!(!global.send_enter);
        assert!(global.updated_at > 0);
        let scoped = repo.upsert(item("qc-a", Some(a.clone()), 0)).unwrap();
        drop(vault);
        let raw = std::fs::read(&path).unwrap();
        assert!(!raw.windows(8).any(|w| w == b"private-c"));
        let mut vault = Vault::open(&path, b"test-only-quick-master").unwrap();
        let restored = QuickCommandRepository::new(&mut vault).list().unwrap();
        same(&restored, &[global, scoped]);
    }
    #[test]
    fn upsert_delete_and_reorder_follow_display_order() {
        let temp = tempfile::tempdir().unwrap();
        let mut vault =
            Vault::create(&temp.path().join("quick.vault"), b"test-only-quick-master").unwrap();
        let a = host(&mut vault);
        let b = host(&mut vault);
        let mut repo = QuickCommandRepository::new(&mut vault);
        repo.upsert(item("g-2", None, 2)).unwrap();
        repo.upsert(item("g-1", None, 1)).unwrap();
        repo.upsert(item("g-3", None, 3)).unwrap();
        repo.upsert(item("a-1", Some(a.clone()), 1)).unwrap();
        repo.upsert(item("a-0", Some(a.clone()), 0)).unwrap();
        repo.upsert(item("b-1", Some(b.clone()), 1)).unwrap();
        repo.upsert(item("b-0", Some(b.clone()), 0)).unwrap();
        // Globals first by sort_order, then hosts by ID, each by sort_order.
        let scope = |h: &str| {
            if h == a {
                ["a-0", "a-1"]
            } else {
                ["b-0", "b-1"]
            }
        };
        let listed = repo.list().unwrap();
        let (first_host, second_host) = if a < b { (&a, &b) } else { (&b, &a) };
        assert_eq!(ids(&listed[..3]), ["g-1", "g-2", "g-3"]);
        assert_eq!(ids(&listed[3..5]), scope(first_host));
        assert_eq!(ids(&listed[5..]), scope(second_host));
        repo.reorder(&["g-3".into(), "g-1".into(), "g-2".into()])
            .unwrap();
        let listed = repo.list().unwrap();
        assert_eq!(ids(&listed[..3]), ["g-3", "g-1", "g-2"]);
        assert_eq!(ids(&listed[3..5]), scope(first_host));
        assert_eq!(ids(&listed[5..]), scope(second_host));
        // Updating replaces every field but keeps the entry's identity.
        let mut changed = item("g-1", None, 1);
        changed.name = " 重命名 ".into();
        changed.command = "df -h".into();
        changed.group_name = "服务".into();
        changed.send_enter = true;
        let saved = repo.upsert(changed).unwrap();
        assert_eq!(saved.name, "重命名");
        assert_eq!(saved.command, "df -h");
        assert_eq!(saved.group_name, "服务");
        assert!(saved.send_enter);
        let listed = repo.list().unwrap();
        assert_eq!(listed.len(), 7);
        assert_eq!(listed.iter().filter(|c| c.id == "g-1").count(), 1);
        repo.delete("g-2").unwrap();
        assert_eq!(repo.list().unwrap().len(), 6);
        assert!(matches!(
            repo.delete("g-2"),
            Err(QuickCommandError::Missing)
        ));
        // Reordering one host's visible list changes only that host's order.
        let visible = ids(&repo.list_for_host(Some(first_host)).unwrap());
        assert_eq!(visible.len(), 4);
        let other_before = repo.list_for_host(Some(second_host)).unwrap();
        let swapped = vec![
            visible[0].clone(),
            visible[1].clone(),
            visible[3].clone(),
            visible[2].clone(),
        ];
        repo.reorder(&swapped).unwrap();
        assert_eq!(ids(&repo.list_for_host(Some(first_host)).unwrap()), swapped);
        same(
            &repo.list_for_host(Some(second_host)).unwrap(),
            &other_before,
        );
        let listed = repo.list().unwrap();
        assert_eq!(ids(&listed[..2]), ["g-3", "g-1"]);
        assert_eq!(
            ids(&listed[2..4]),
            [scope(first_host)[1], scope(first_host)[0]]
        );
        assert_eq!(ids(&listed[4..]), scope(second_host));
        // A deleted ID is gone from every caller path: not listed, not
        // reorderable, and a second delete reports it missing.
        assert!(matches!(
            repo.reorder(&["g-2".into()]),
            Err(QuickCommandError::Missing)
        ));
    }
    #[test]
    fn deletion_keeps_a_tombstone_that_callers_never_see_and_upsert_clears() {
        let temp = tempfile::tempdir().unwrap();
        let mut vault =
            Vault::create(&temp.path().join("quick.vault"), b"test-only-quick-master").unwrap();
        let first = QuickCommandRepository::new(&mut vault)
            .upsert(item("a", None, 0))
            .unwrap();
        QuickCommandRepository::new(&mut vault)
            .upsert(item("b", None, 1))
            .unwrap();
        let before = now_millis().unwrap();
        QuickCommandRepository::new(&mut vault).delete("a").unwrap();
        let value = stored(&vault);
        assert_eq!(live_ids(&value), ["b"]);
        // The stored form carries exactly id and deletion time, no command.
        assert_eq!(tombstones(&value).len(), 1);
        let (id, deleted_at) = tombstones(&value)[0].clone();
        assert_eq!(id, "a");
        assert!(deleted_at >= before && deleted_at >= first.updated_at);
        assert!(!value.to_string().contains("private-command-a"));
        assert_eq!(
            ids(&QuickCommandRepository::new(&mut vault).list().unwrap()),
            ["b"]
        );
        assert_eq!(
            ids(&QuickCommandRepository::new(&mut vault)
                .list_for_host(None)
                .unwrap()),
            ["b"]
        );
        // Re-creating the same ID revives it and clears the tombstone.
        std::thread::sleep(std::time::Duration::from_millis(2));
        let revived = QuickCommandRepository::new(&mut vault)
            .upsert(item("a", None, 2))
            .unwrap();
        assert!(revived.updated_at > deleted_at);
        let value = stored(&vault);
        assert_eq!(live_ids(&value), ["b", "a"]);
        assert!(tombstones(&value).is_empty());
        assert_eq!(
            ids(&QuickCommandRepository::new(&mut vault).list().unwrap()),
            ["b", "a"]
        );
        // Deleting the last entry leaves the record in place, never empty
        // enough to forget the deletion.
        QuickCommandRepository::new(&mut vault).delete("a").unwrap();
        QuickCommandRepository::new(&mut vault).delete("b").unwrap();
        assert!(
            QuickCommandRepository::new(&mut vault)
                .list()
                .unwrap()
                .is_empty()
        );
        assert_eq!(tombstones(&stored(&vault)).len(), 2);
    }
    #[test]
    fn tombstones_do_not_count_towards_the_entry_limit_and_are_pruned_when_old() {
        let temp = tempfile::tempdir().unwrap();
        let mut vault =
            Vault::create(&temp.path().join("quick.vault"), b"test-only-quick-master").unwrap();
        {
            let mut repo = QuickCommandRepository::new(&mut vault);
            for index in 0..MAX_ITEMS {
                repo.upsert(item(&format!("i{index}"), None, index as u32))
                    .unwrap();
            }
            repo.delete("i0").unwrap();
            repo.upsert(item("fresh", None, 0)).unwrap();
            assert_eq!(repo.list().unwrap().len(), MAX_ITEMS);
        }
        assert_eq!(tombstones(&stored(&vault)).len(), 1);
        assert!(matches!(
            QuickCommandRepository::new(&mut vault).upsert(item("overflow", None, 0)),
            Err(QuickCommandError::Capacity)
        ));
        // A stored document with an unknown field is refused, not guessed.
        vault
            .put(RECORD, br#"{"version":1,"items":[],"extra":true}"#)
            .unwrap();
        assert!(matches!(
            QuickCommandRepository::new(&mut vault).list(),
            Err(QuickCommandError::Format)
        ));
        // One written before `send_enter` existed reads back with Enter on.
        vault
            .put(
                RECORD,
                br#"{"version":1,"items":[{"id":"legacy","name":"ls","command":"ls","group_name":"","host_id":null,"sort_order":0,"updated_at":0}]}"#,
            )
            .unwrap();
        let legacy = QuickCommandRepository::new(&mut vault).list().unwrap();
        assert_eq!(legacy.len(), 1);
        assert!(legacy[0].send_enter);
        // Tombstones past their retention disappear at the next write, not at
        // a read; a tombstone written by a document with no other entry
        // still reads as an empty list.
        let old = now_millis().unwrap() - TOMBSTONE_RETENTION_MS - DAY;
        vault
            .put(
                RECORD,
                &serde_json::to_vec(&document(vec![
                    Entry::Deleted(Tombstone {
                        id: "old".into(),
                        deleted_at: old,
                    }),
                    at(item("legacy", None, 0), 5),
                ]))
                .unwrap(),
            )
            .unwrap();
        assert_eq!(
            QuickCommandRepository::new(&mut vault)
                .list()
                .unwrap()
                .len(),
            1
        );
        QuickCommandRepository::new(&mut vault)
            .delete("legacy")
            .unwrap();
        let value = stored(&vault);
        assert_eq!(tombstones(&value).len(), 1);
        assert_eq!(tombstones(&value)[0].0, "legacy", "the expired one is gone");
        assert_eq!(live_ids(&value), Vec::<String>::new());
    }
    #[test]
    fn pruning_bounds_the_tombstone_count_by_age_and_never_touches_live_entries() {
        let mut entries: Vec<Entry> = (0..MAX_TOMBSTONES + 5)
            .map(|i| {
                Entry::Deleted(Tombstone {
                    id: format!("t{i}"),
                    deleted_at: i as u64 + 1,
                })
            })
            .collect();
        entries.push(at(item("live", None, 0), u64::MAX));
        let pruned = document(entries).pruned(10_000);
        assert_eq!(pruned.live_count(), 1);
        assert_eq!(pruned.tombstone_count(), MAX_TOMBSTONES);
        // The five oldest went first.
        assert!(pruned.get("t0").is_none() && pruned.get("t4").is_none());
        assert!(pruned.get("t5").is_some());
        let now = TOMBSTONE_RETENTION_MS + 10 * DAY;
        let within = document(vec![
            Entry::Deleted(Tombstone {
                id: "recent".into(),
                deleted_at: now - DAY,
            }),
            Entry::Deleted(Tombstone {
                id: "edge".into(),
                deleted_at: now - TOMBSTONE_RETENTION_MS + 1,
            }),
            Entry::Deleted(Tombstone {
                id: "expired".into(),
                deleted_at: now - TOMBSTONE_RETENTION_MS,
            }),
        ])
        .pruned(now);
        assert_eq!(within.tombstone_count(), 2);
        assert!(within.get("expired").is_none());
        assert!(within.get("edge").is_some(), "retention not yet over");
        assert!(within.get("recent").is_some());
    }
    #[test]
    fn merge_keeps_one_sided_changes_and_lets_the_later_time_decide_both_sided_ones() {
        let base = document(vec![
            at(item("same", None, 0), 10),
            at(item("x", None, 1), 10),
        ]);
        let a = document(vec![
            at(item("same", None, 0), 10),
            at(item("x", None, 1), 20),
            at(item("added-a", None, 2), 21),
        ]);
        let b = document(vec![
            at(item("same", None, 0), 10),
            at(item("x", None, 1), 10),
            at(item("added-b", None, 2), 22),
        ]);
        // Each side added one entry: both survive; x changed on A only.
        let merged = merge(&a, &b, Some(&base), 1_000);
        assert_eq!(merged.live_count(), 4);
        assert_eq!(merged.get("x").unwrap().stamp(), 20);
        // Both sides changed x: the later updated_at wins, whichever side it
        // is on. No conflict copy is possible inside the document.
        let mut edited = item("x", None, 1);
        edited.name = "edited on B".into();
        let b = document(vec![
            at(item("same", None, 0), 10),
            at(edited.clone(), 30),
            at(item("added-b", None, 2), 22),
        ]);
        let merged = merge(&a, &b, Some(&base), 1_000);
        assert_eq!(merged.live_count(), 4);
        let Entry::Live(winner) = merged.get("x").unwrap() else {
            panic!("x must stay live");
        };
        assert_eq!(winner.updated_at, 30);
        assert_eq!(winner.name, "edited on B");
        // The same two forms merge to the same result from either side.
        assert_eq!(
            encode(&merge(&b, &a, Some(&base), 1_000))
                .unwrap()
                .as_slice(),
            encode(&merged).unwrap().as_slice()
        );
        // Equal times resolve deterministically: the smaller encoding wins.
        let tie_a = document(vec![at(
            QuickCommand {
                name: "B".into(),
                ..item("x", None, 1)
            },
            30,
        )]);
        let tie_b = document(vec![at(
            QuickCommand {
                name: "A".into(),
                ..item("x", None, 1)
            },
            30,
        )]);
        let tied = merge(&tie_a, &tie_b, Some(&base), 1_000);
        let Entry::Live(tie) = tied.get("x").unwrap() else {
            panic!("a live/live tie stays live");
        };
        assert_eq!(tie.name, "A");
        assert_eq!(
            encode(&merge(&tie_b, &tie_a, Some(&base), 1_000))
                .unwrap()
                .as_slice(),
            encode(&merge(&tie_a, &tie_b, Some(&base), 1_000))
                .unwrap()
                .as_slice()
        );
    }
    #[test]
    fn merge_lets_a_deletion_win_over_an_unchanged_entry_and_time_decide_against_an_edit() {
        let base = document(vec![
            at(item("x", None, 0), 10),
            at(item("y", None, 1), 10),
            at(item("z", None, 2), 10),
        ]);
        let deleted = |id: &str, time: u64| {
            Entry::Deleted(Tombstone {
                id: id.into(),
                deleted_at: time,
            })
        };
        let a = document(vec![
            deleted("x", 20),
            at(item("y", None, 1), 10),
            deleted("z", 40),
        ]);
        let b = document(vec![
            at(item("x", None, 0), 10),
            at(
                QuickCommand {
                    name: "edited y".into(),
                    ..item("y", None, 1)
                },
                30,
            ),
            at(
                QuickCommand {
                    name: "edited z".into(),
                    ..item("z", None, 2)
                },
                30,
            ),
        ]);
        // Deleted on A, unchanged on B: the deletion wins.
        // Edited on B only: the edit wins.
        // Deleted on A at 40 after an edit on B at 30: the deletion wins.
        let merged = merge(&a, &b, Some(&base), 1_000);
        assert!(matches!(merged.get("x"), Some(Entry::Deleted(_))));
        assert_eq!(merged.live_count(), 1);
        let Entry::Live(y) = merged.get("y").unwrap() else {
            panic!("y must stay live");
        };
        assert_eq!(y.name, "edited y");
        assert!(matches!(merged.get("z"), Some(Entry::Deleted(_))));
        assert_eq!(merged.get("z").unwrap().stamp(), 40);
        // An edit newer than the deletion revives the entry.
        let b = document(vec![
            at(item("x", None, 0), 10),
            at(
                QuickCommand {
                    name: "edited z".into(),
                    ..item("z", None, 2)
                },
                50,
            ),
        ]);
        let merged = merge(&a, &b, Some(&base), 1_000);
        let Entry::Live(z) = merged.get("z").unwrap() else {
            panic!("the later edit revives z");
        };
        assert_eq!(z.name, "edited z");
        // Absence without a tombstone is not a deletion: B lacks x entirely,
        // yet A's tombstone and the base entry decide the outcome.
        let b = document(vec![at(item("y", None, 1), 10)]);
        let merged = merge(&a, &b, Some(&base), 1_000);
        assert!(matches!(merged.get("x"), Some(Entry::Deleted(_))));
        assert!(merged.get("z").is_some());
        let merged = merge(&b, &a, Some(&base), 1_000);
        assert!(matches!(merged.get("x"), Some(Entry::Deleted(_))));
    }
    #[test]
    fn merge_drops_tombstones_past_retention_and_keeps_fresh_ones() {
        let deleted = |id: &str, time: u64| {
            Entry::Deleted(Tombstone {
                id: id.into(),
                deleted_at: time,
            })
        };
        let now = TOMBSTONE_RETENTION_MS + 10 * DAY;
        let a = document(vec![
            deleted("old", now - TOMBSTONE_RETENTION_MS),
            deleted("edge", now - TOMBSTONE_RETENTION_MS + 1),
            deleted("fresh", now - DAY),
            at(item("live", None, 0), 1),
        ]);
        let b = document(vec![at(item("live", None, 0), 1)]);
        let merged = merge(&a, &b, Some(&b), now);
        assert!(merged.get("old").is_none(), "retention passed");
        assert!(merged.get("edge").is_some(), "still inside retention");
        assert!(merged.get("fresh").is_some());
        assert_eq!(merged.live_count(), 1);
        // An absent side is an empty document: a tombstone alone merges
        // against nothing and survives inside its retention.
        let merged = Document::merge(Some(&a), None, None, now).unwrap();
        assert_eq!(merged.tombstone_count(), 2);
        assert!(
            Document::merge(None, None, None, now)
                .unwrap()
                .items
                .is_empty()
        );
    }
    #[test]
    fn remapping_host_identities_rewrites_scoped_entries_and_keeps_other_bytes() {
        let (before, after) = (
            format!("host-{}", "a".repeat(32)),
            format!("host-{}", "c".repeat(32)),
        );
        let aliases = BTreeMap::from([(before.clone(), after.clone())]);
        let raw = encode(&document(vec![
            at(item("g", None, 0), 1),
            at(item("s", Some(before.clone()), 0), 1),
            Entry::Deleted(Tombstone {
                id: "d".into(),
                deleted_at: 1,
            }),
        ]))
        .unwrap();
        let remapped = remap_hosts(&raw, &aliases).unwrap();
        let parsed = parse(&remapped).unwrap();
        assert_eq!(parsed.get("g").unwrap().stamp(), 1);
        let Entry::Live(scoped) = parsed.get("s").unwrap() else {
            panic!("s stays live");
        };
        assert_eq!(scoped.host_id.as_deref(), Some(after.as_str()));
        assert!(parsed.get("d").is_some());
        assert!(same_entries(&raw, &raw).unwrap());
        assert!(
            !same_entries(&raw, &remapped).unwrap(),
            "the scoped entry moved"
        );
        assert!(!same_entries(&raw, &encode(&document(vec![])).unwrap()).unwrap());
        // No matching alias: the exact bytes come back.
        let others = BTreeMap::from([(
            format!("host-{}", "z".repeat(32)),
            format!("host-{}", "y".repeat(32)),
        )]);
        assert_eq!(
            remap_hosts(&raw, &others).unwrap().as_slice(),
            raw.as_slice()
        );
        assert!(remap_hosts(br#"{"version":1,"items":[]}"#, &aliases).is_ok());
        assert!(remap_hosts(br#"{"version":2,"items":[]}"#, &aliases).is_err());
    }
    #[test]
    fn host_scope_filters_without_reassigning_orphaned_entries() {
        let temp = tempfile::tempdir().unwrap();
        let mut vault =
            Vault::create(&temp.path().join("quick.vault"), b"test-only-quick-master").unwrap();
        let a = host(&mut vault);
        let b = host(&mut vault);
        let mut repo = QuickCommandRepository::new(&mut vault);
        repo.upsert(item("g", None, 0)).unwrap();
        repo.upsert(item("a", Some(a.clone()), 0)).unwrap();
        repo.upsert(item("b", Some(b.clone()), 0)).unwrap();
        assert_eq!(ids(&repo.list_for_host(None).unwrap()), ["g"]);
        let mut for_a = ids(&repo.list_for_host(Some(&a)).unwrap());
        for_a.sort();
        assert_eq!(for_a, ["a", "g"]);
        let mut for_b = ids(&repo.list_for_host(Some(&b)).unwrap());
        for_b.sort();
        assert_eq!(for_b, ["b", "g"]);
        assert!(matches!(
            repo.list_for_host(Some("not-a-host")),
            Err(QuickCommandError::Invalid)
        ));
        assert!(matches!(
            repo.upsert(item(
                "x",
                Some("host-00000000000000000000000000000000".into()),
                0
            )),
            Err(QuickCommandError::Invalid)
        ));
        // Deleting the host keeps its entries readable; new ones are refused.
        Repository::new(&mut vault)
            .delete(std::slice::from_ref(&a))
            .unwrap();
        let mut repo = QuickCommandRepository::new(&mut vault);
        assert_eq!(repo.list().unwrap().len(), 3);
        assert_eq!(ids(&repo.list_for_host(Some(&a)).unwrap()), ["g", "a"]);
        assert!(matches!(
            repo.upsert(item("y", Some(a.clone()), 0)),
            Err(QuickCommandError::Invalid)
        ));
        // Re-scoping an orphaned entry to global stays possible.
        let mut orphan = repo.list_for_host(Some(&a)).unwrap().remove(1);
        assert_eq!(orphan.id, "a");
        orphan.host_id = None;
        repo.upsert(orphan).unwrap();
        assert_eq!(ids(&repo.list_for_host(None).unwrap()), ["a", "g"]);
    }
    #[test]
    fn invalid_entries_future_versions_and_failed_writes_preserve_the_document() {
        let temp = tempfile::tempdir().unwrap();
        let mut vault =
            Vault::create(&temp.path().join("quick.vault"), b"test-only-quick-master").unwrap();
        let a = host(&mut vault);
        let mut repo = QuickCommandRepository::new(&mut vault);
        repo.upsert(item("keep", Some(a.clone()), 0)).unwrap();
        let original = vault.get(RECORD).unwrap().unwrap();
        let mut repo = QuickCommandRepository::new(&mut vault);
        for bad in [
            QuickCommand {
                name: "  ".into(),
                ..item("n", None, 0)
            },
            QuickCommand {
                name: "bad\nname".into(),
                ..item("n", None, 0)
            },
            QuickCommand {
                command: "   ".into(),
                ..item("n", None, 0)
            },
            QuickCommand {
                command: "echo \0".into(),
                ..item("n", None, 0)
            },
            QuickCommand {
                group_name: "bad\tgroup".into(),
                ..item("n", None, 0)
            },
            QuickCommand {
                id: " ".into(),
                ..item("n", None, 0)
            },
            QuickCommand {
                id: "x".repeat(MAX_ID_BYTES + 1),
                ..item("n", None, 0)
            },
            QuickCommand {
                name: "n".repeat(MAX_NAME_BYTES + 1),
                ..item("n", None, 0)
            },
            QuickCommand {
                command: "c".repeat(MAX_COMMAND_BYTES + 1),
                ..item("n", None, 0)
            },
            QuickCommand {
                host_id: Some("bad-host".into()),
                ..item("n", None, 0)
            },
            QuickCommand {
                sort_order: MAX_SORT_ORDER + 1,
                ..item("n", None, 0)
            },
        ] {
            let id = bad.id.clone();
            assert!(
                matches!(repo.upsert(bad), Err(QuickCommandError::Invalid)),
                "{id}"
            );
        }
        assert!(matches!(
            repo.reorder(&["keep".into(), "keep".into()]),
            Err(QuickCommandError::Invalid)
        ));
        assert!(matches!(
            repo.reorder(&["missing".into()]),
            Err(QuickCommandError::Missing)
        ));
        assert!(matches!(
            repo.delete("missing"),
            Err(QuickCommandError::Missing)
        ));
        assert_eq!(
            vault.get(RECORD).unwrap().unwrap().as_slice(),
            original.as_slice()
        );
        vault.db.execute_batch("CREATE TRIGGER deny_quick BEFORE INSERT ON records WHEN NEW.id='quick-commands-v1' BEGIN SELECT RAISE(ABORT,'fixture failure'); END;").unwrap();
        let mut repo = QuickCommandRepository::new(&mut vault);
        assert!(repo.upsert(item("g", None, 0)).is_err());
        assert!(repo.delete("keep").is_err());
        assert!(repo.reorder(&["keep".into()]).is_ok());
        assert_eq!(
            vault.get(RECORD).unwrap().unwrap().as_slice(),
            original.as_slice()
        );
        vault.db.execute_batch("DROP TRIGGER deny_quick").unwrap();
        let mut oversized = serde_json::to_value(document(
            (0..MAX_ITEMS as u32)
                .map(|i| at(item(&format!("i{i}"), None, i), 0))
                .collect(),
        ))
        .unwrap();
        for entry in oversized["items"].as_array_mut().unwrap() {
            entry["command"] = serde_json::Value::String("c".repeat(MAX_COMMAND_BYTES));
        }
        vault
            .put(RECORD, &serde_json::to_vec(&oversized).unwrap())
            .unwrap();
        assert!(matches!(
            QuickCommandRepository::new(&mut vault).list(),
            Err(QuickCommandError::Storage(StorageError::RecordTooLarge))
        ));
        vault.put(RECORD, br#"{"version":2,"items":[]}"#).unwrap();
        let mut repo = QuickCommandRepository::new(&mut vault);
        assert!(matches!(repo.list(), Err(QuickCommandError::Format)));
        assert!(matches!(
            repo.list_for_host(None),
            Err(QuickCommandError::Format)
        ));
        assert!(matches!(
            repo.upsert(item("g", None, 0)),
            Err(QuickCommandError::Format)
        ));
        assert!(matches!(
            repo.delete("keep"),
            Err(QuickCommandError::Format)
        ));
        assert!(matches!(
            repo.reorder(&["keep".into()]),
            Err(QuickCommandError::Format)
        ));
        assert_eq!(
            vault.get(RECORD).unwrap().unwrap().as_slice(),
            br#"{"version":2,"items":[]}"#
        );
        // Duplicate IDs or a control character inside a stored document
        // make it unreadable rather than silently dropping entries.
        let mut duplicated =
            serde_json::to_value(document(vec![at(item("dup", None, 0), 0)])).unwrap();
        let clone = duplicated["items"][0].clone();
        duplicated["items"].as_array_mut().unwrap().push(clone);
        vault
            .put(RECORD, &serde_json::to_vec(&duplicated).unwrap())
            .unwrap();
        assert!(matches!(
            QuickCommandRepository::new(&mut vault).list(),
            Err(QuickCommandError::Format)
        ));
        // Tombstone shapes: an ID that is both live and deleted, an item
        // mixing both shapes, a zero deletion time and a control character
        // are all refused, never guessed.
        for raw in [
            serde_json::to_vec(&document(vec![
                at(item("dup", None, 0), 0),
                Entry::Deleted(Tombstone {
                    id: "dup".into(),
                    deleted_at: 1,
                }),
            ]))
            .unwrap(),
            br#"{"version":1,"items":[{"id":"x","deleted_at":1,"name":"n"}]}"#.to_vec(),
            br#"{"version":1,"items":[{"id":"x","deleted_at":0}]}"#.to_vec(),
            br#"{"version":1,"items":[{"id":"x\n","deleted_at":1}]}"#.to_vec(),
            br#"{"version":1,"items":[{"deleted_at":1}]}"#.to_vec(),
            br#"{"version":1,"items":[{}]}"#.to_vec(),
        ] {
            vault.put(RECORD, &raw).unwrap();
            let mut repo = QuickCommandRepository::new(&mut vault);
            assert!(
                matches!(repo.list(), Err(QuickCommandError::Format)),
                "{raw:?}"
            );
            assert!(matches!(repo.delete("x"), Err(QuickCommandError::Format)));
            assert_eq!(vault.get(RECORD).unwrap().unwrap().as_slice(), raw);
        }
        // A well-formed tombstone next to a live entry reads back.
        vault
            .put(
                RECORD,
                &serde_json::to_vec(&document(vec![
                    at(item("x", None, 0), 0),
                    Entry::Deleted(Tombstone {
                        id: "gone".into(),
                        deleted_at: 1,
                    }),
                ]))
                .unwrap(),
            )
            .unwrap();
        let mut repo = QuickCommandRepository::new(&mut vault);
        assert_eq!(ids(&repo.list().unwrap()), ["x"]);
        assert!(matches!(
            repo.delete("gone"),
            Err(QuickCommandError::Missing)
        ));
        // A stored document with more live entries than the limit is
        // unreadable rather than truncated.
        vault
            .put(
                RECORD,
                &serde_json::to_vec(&document(
                    (0..=MAX_ITEMS as u32)
                        .map(|i| at(item(&format!("e{i}"), None, 0), 0))
                        .collect(),
                ))
                .unwrap(),
            )
            .unwrap();
        assert!(matches!(
            QuickCommandRepository::new(&mut vault).list(),
            Err(QuickCommandError::Format)
        ));
    }
    #[test]
    fn the_entry_count_is_bounded_and_no_op_reorders_keep_timestamps() {
        let temp = tempfile::tempdir().unwrap();
        let mut vault =
            Vault::create(&temp.path().join("quick.vault"), b"test-only-quick-master").unwrap();
        let mut repo = QuickCommandRepository::new(&mut vault);
        let first = repo.upsert(item("first", None, 0)).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(2));
        repo.reorder(&["first".into()]).unwrap();
        let unchanged = repo.list().unwrap().remove(0);
        assert_eq!(unchanged.updated_at, first.updated_at);
        repo.reorder(&["first".into(), "second".into()])
            .unwrap_err();
        repo.upsert(item("second", None, 1)).unwrap();
        repo.reorder(&["second".into(), "first".into()]).unwrap();
        let listed = repo.list().unwrap();
        assert_eq!(ids(&listed), ["second", "first"]);
        assert!(listed.iter().all(|c| c.updated_at > first.updated_at));
    }
}
