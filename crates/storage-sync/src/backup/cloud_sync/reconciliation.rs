//! Match independently created hosts by endpoint, never by display name alone.
//! Rebind all sync-visible references before the three-way merge. No Vault writes.
use super::*;
use crate::HostRecord;
use crate::bookmarks::Bookmark;
use std::collections::{BTreeMap, BTreeSet};

/// `(document, removed-local-ids, folded local id -> kept cloud id)`.
type AlignHostsOutcome = (Option<Document>, Option<Document>, BTreeMap<String, String>);

fn host(item: &Item) -> Option<HostRecord> {
    if !crate::repository::valid_id(&item.id, "host") {
        return None;
    }
    serde_json::from_slice(item.value.as_ref()?.records.get(&item.id)?).ok()
}
fn normalized_ip(address: &str) -> Option<String> {
    address
        .trim_start_matches('[')
        .trim_end_matches(']')
        .parse::<std::net::IpAddr>()
        .ok()
        .map(|ip| ip.to_string())
}
fn endpoint(h: &HostRecord) -> (String, u16, String) {
    let address = h.address.trim();
    let address = normalized_ip(address).unwrap_or_else(|| {
        address
            .trim_start_matches('[')
            .trim_end_matches(']')
            .trim_end_matches('.')
            .to_ascii_lowercase()
    });
    (address, h.port, h.username.clone())
}
fn encode<T: Serialize>(value: &T) -> Result<Vec<u8>> {
    serde_json::to_vec(value).map_err(|_| invalid("reconcile.encode"))
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Bookmarks {
    version: u32,
    items: Vec<Bookmark>,
}
fn bookmarks(bundle: Option<&Bundle>) -> Result<Bookmarks> {
    match bundle {
        None => Ok(Bookmarks {
            version: 1,
            items: vec![],
        }),
        Some(b) => {
            let d: Bookmarks = serde_json::from_slice(
                b.records
                    .get("sftp-bookmarks-v1")
                    .ok_or_else(|| invalid("bookmarks.record"))?,
            )
            .map_err(|_| invalid("bookmarks.shape"))?;
            let mut ids = BTreeSet::new();
            if d.version != 1 {
                return Err(invalid("bookmarks.version"));
            }
            if d.items.len() > 10000 || d.items.iter().any(|b| !ids.insert(&b.id)) {
                return Err(invalid("bookmarks.items"));
            }
            Ok(d)
        }
    }
}
/// Whether a bookmarks unit carries no entry at all. User-created bookmarks
/// are content, so a device holding any is not a pristine first contact.
pub(super) fn bookmarks_empty(bundle: Option<&Bundle>) -> Result<bool> {
    Ok(bookmarks(bundle)?.items.is_empty())
}
fn bookmark_bundle(items: Vec<Bookmark>) -> Result<Bundle> {
    if items.len() > 10000 {
        return Err(SyncError::Capacity);
    }
    Ok(Bundle {
        records: BTreeMap::from([(
            "sftp-bookmarks-v1".into(),
            encode(&Bookmarks { version: 1, items })?,
        )]),
    })
}

pub(super) fn merge_bookmarks(
    a: Option<&Bundle>,
    b: Option<&Bundle>,
    base: Option<&Bundle>,
    direction: Divergence,
) -> Result<(Option<Bundle>, bool)> {
    let map = |d: Bookmarks| {
        d.items
            .into_iter()
            .map(|i| (i.id.clone(), i))
            .collect::<BTreeMap<_, _>>()
    };
    let (a, b, c) = (
        map(bookmarks(a)?),
        map(bookmarks(b)?),
        map(bookmarks(base)?),
    );
    let ids: BTreeSet<_> = a.keys().chain(b.keys()).chain(c.keys()).collect();
    let mut result = Vec::new();
    let mut conflict = false;
    for id in ids {
        let (left, right, old) = (a.get(id), b.get(id), c.get(id));
        let equal = |x: Option<&Bookmark>, y: Option<&Bookmark>| -> Result<bool> {
            Ok(encode(&x)? == encode(&y)?)
        };
        let chosen = if equal(left, right)? {
            left
        } else if equal(left, old)? {
            right
        } else if equal(right, old)? {
            left
        } else {
            conflict = true;
            if direction == Divergence::PreferRemote {
                right
            } else {
                left
            }
        };
        if let Some(chosen) = chosen {
            result.push(chosen.clone());
        }
    }
    // Different devices can independently bookmark the same host/path.
    // Keep a single usable entry, including after a host-ID reconciliation.
    let mut paths = BTreeSet::new();
    result.retain(|b| paths.insert((b.host_id.clone(), b.path.clone())));
    Ok((Some(bookmark_bundle(result)?), conflict))
}

/// The quick-command document carried by a unit, `None` when the unit is
/// absent. The stored record is validated on the way in, so a malformed
/// document never reaches the merge.
fn quick_commands(bundle: Option<&Bundle>) -> Result<Option<crate::quick_commands::Document>> {
    bundle
        .map(|b| {
            crate::quick_commands::parse(
                b.records
                    .get(super::super::QUICK_COMMANDS)
                    .map(Vec::as_slice)
                    .ok_or_else(|| invalid("quick_commands.record"))?,
            )
            .map_err(|_| invalid("quick_commands.shape"))
        })
        .transpose()
}
/// Whether a quick-command unit carries no entry a caller could see (only
/// tombstones, or nothing). User-created entries are content, so a device
/// holding any is not a pristine first contact.
pub(super) fn quick_commands_empty(bundle: &Bundle) -> Result<bool> {
    Ok(quick_commands(Some(bundle))?
        .expect("present bundle")
        .live_count()
        == 0)
}
/// Whether two quick-command units carry the same entries regardless of
/// their stored order.
pub(super) fn quick_commands_equal(a: &Bundle, b: &Bundle) -> Result<bool> {
    crate::quick_commands::same_entries(
        a.records
            .get(super::super::QUICK_COMMANDS)
            .map(Vec::as_slice)
            .ok_or_else(|| invalid("quick_commands.record"))?,
        b.records
            .get(super::super::QUICK_COMMANDS)
            .map(Vec::as_slice)
            .ok_or_else(|| invalid("quick_commands.record"))?,
    )
    .map_err(|_| invalid("quick_commands.shape"))
}
/// Entry-level three-way merge of the quick-command document, semantics in
/// `quick_commands::Document::merge`: a change on one side is taken, a change
/// on both sides is decided by the entries' own `updated_at`/`deleted_at`,
/// tombstones included, so a deletion propagates instead of reviving the
/// entry and a later edit revives it deliberately. The unit never reports a
/// divergence — a document cannot carry a conflict copy of an entry — and
/// expired tombstones are dropped here.
pub(super) fn merge_quick_commands(
    a: Option<&Bundle>,
    b: Option<&Bundle>,
    base: Option<&Bundle>,
    now: u64,
) -> Result<Bundle> {
    let (a, b, base) = (
        quick_commands(a)?,
        quick_commands(b)?,
        quick_commands(base)?,
    );
    let merged = crate::quick_commands::Document::merge(a.as_ref(), b.as_ref(), base.as_ref(), now)
        .map_err(|error| match error {
            crate::quick_commands::QuickCommandError::Capacity => SyncError::Capacity,
            _ => invalid("merge.quick_commands"),
        })?;
    let raw = crate::quick_commands::encode(&merged).map_err(|error| match error {
        crate::quick_commands::QuickCommandError::Capacity => SyncError::Capacity,
        _ => invalid("merge.quick_commands"),
    })?;
    Ok(Bundle {
        records: BTreeMap::from([(super::super::QUICK_COMMANDS.into(), raw.to_vec())]),
    })
}

/// The cloud ID that keeps representing an endpoint: the first cloud host with that
/// endpoint in ID order, or the jump a same-endpoint host collapses into.
fn canonical_hosts(
    remote_hosts: &BTreeMap<String, HostRecord>,
) -> BTreeMap<(String, u16, String), String> {
    let mut canonical = BTreeMap::new();
    for h in remote_hosts.values() {
        let key = endpoint(h);
        // A jump with the same endpoint can collapse into this group.
        // Use its cloud ID to avoid turning the route into a self-jump.
        let id = h
            .jump_host_id
            .as_ref()
            .and_then(|id| remote_hosts.get(id))
            .filter(|jump| endpoint(jump) == key)
            .map_or(&h.id, |jump| &jump.id);
        canonical.entry(key).or_insert_with(|| id.clone());
    }
    canonical
}

impl Document {
    pub(super) fn align_hosts(
        &mut self,
        base: &mut Document,
        remote: &mut Document,
    ) -> Result<AlignHostsOutcome> {
        let remote_hosts: BTreeMap<_, _> = remote
            .items
            .iter()
            .filter_map(host)
            .map(|h| (h.id.clone(), h))
            .collect();
        let local_hosts: BTreeMap<_, _> = self
            .items
            .iter()
            .filter_map(host)
            .map(|h| (h.id.clone(), h))
            .collect();
        let canonical = canonical_hosts(&remote_hosts);
        let mut aliases = BTreeMap::new();
        // The cloud ID remains stable when a new device already has the same endpoint.
        for h in remote_hosts.values() {
            if let Some(id) = canonical.get(&endpoint(h))
                && *id != h.id
            {
                aliases.insert(h.id.clone(), id.clone());
            }
        }
        let mut adopted = BTreeSet::new();
        for h in local_hosts.values() {
            if !remote_hosts.contains_key(&h.id)
                && let Some(id) = canonical.get(&endpoint(h))
                && *id != h.id
            {
                aliases.insert(h.id.clone(), id.clone());
                adopted.insert(id.clone());
            }
        }
        if aliases.is_empty() {
            return Ok((None, None, aliases));
        }
        let prior = remote.clone();
        remote.rebind_hosts(&aliases)?;
        self.rebind_hosts(&aliases)?;
        base.rebind_hosts(&aliases)?;
        let local_choice = (!adopted.is_empty()).then(|| self.clone());
        // A separately-created local duplicate is replaced by the cloud host,
        // as requested; existing shared IDs still follow the normal baseline.
        for item in &mut self.items {
            if adopted.contains(&item.id)
                && let Some(incoming) = remote.items.iter().find(|r| r.id == item.id)
            {
                *item = incoming.clone();
            }
        }
        Ok((
            (prior.items != remote.items).then_some(prior),
            local_choice,
            aliases,
        ))
    }
    fn rebind_hosts(&mut self, aliases: &BTreeMap<String, String>) -> Result<()> {
        let mut rewritten = BTreeMap::<String, Item>::new();
        // Canonical IDs first, so aliases cannot replace the canonical cloud payload.
        let mut originals = std::mem::take(&mut self.items);
        originals.sort_by_key(|i| aliases.contains_key(&i.id));
        for mut item in originals {
            let old_id = item.id.clone();
            let parsed_host = host(&item);
            if let Some(bundle) = &mut item.value {
                if let Some(mut h) = parsed_host {
                    h.id = aliases.get(&h.id).cloned().unwrap_or(h.id);
                    if let Some(jump) = &mut h.jump_host_id
                        && let Some(id) = aliases.get(jump)
                    {
                        *jump = id.clone();
                    }
                    let old_credential = h.credential_id.clone();
                    h.credential_id = old_credential
                        .as_ref()
                        .map(|_| format!("credential-{}", &h.id[5..]));
                    let mut records = Bundle {
                        records: BTreeMap::new(),
                    };
                    for (key, raw) in &bundle.records {
                        let mut value = Zeroizing::new(raw.clone());
                        let new_key = if key == &old_id {
                            h.id.clone()
                        } else if Some(key) == old_credential.as_ref() {
                            h.credential_id
                                .clone()
                                .ok_or_else(|| invalid("rebind.credential"))?
                        } else {
                            key.replace(&old_id, &h.id)
                        };
                        if key == &old_id {
                            value.zeroize();
                            value = Zeroizing::new(encode(&h)?);
                        } else if *key == crate::forwarding_rules::record_key(&old_id) {
                            let mut config: crate::forwarding_rules::ForwardingConfig =
                                serde_json::from_slice(&value)
                                    .map_err(|_| invalid("rebind.forwarding"))?;
                            config.host_id = h.id.clone();
                            value.zeroize();
                            value = Zeroizing::new(encode(&config)?);
                        }
                        records.records.insert(new_key, std::mem::take(&mut *value));
                    }
                    *bundle = records;
                    item.id = h.id;
                } else if item.id == "sftp-bookmarks-v1" {
                    let mut doc = bookmarks(Some(bundle))?;
                    for b in &mut doc.items {
                        if let Some(id) = b.host_id.as_ref().and_then(|h| aliases.get(h)) {
                            b.host_id = Some(id.clone());
                        }
                    }
                    *bundle = bookmark_bundle(doc.items)?;
                } else if item.id == super::super::QUICK_COMMANDS {
                    // Scoped quick commands follow their host's cloud/local
                    // identity exactly like bookmarks; the bytes stay verbatim
                    // when no scoped entry references a folded host.
                    let next = crate::quick_commands::remap_hosts(
                        bundle
                            .records
                            .get(super::super::QUICK_COMMANDS)
                            .map(Vec::as_slice)
                            .ok_or_else(|| invalid("rebind.quick_commands_record"))?,
                        aliases,
                    )
                    .map_err(|_| invalid("rebind.quick_commands"))?;
                    *bundle = Bundle {
                        records: BTreeMap::from([(
                            super::super::QUICK_COMMANDS.into(),
                            next.to_vec(),
                        )]),
                    };
                } else if item.id == super::super::HISTORY {
                    let raw = bundle
                        .records
                        .get_mut(super::super::HISTORY)
                        .ok_or_else(|| invalid("rebind.history_record"))?;
                    let next = crate::command_history::remap_sync_hosts(raw, aliases)
                        .map_err(|_| invalid("rebind.history"))?;
                    raw.zeroize();
                    *raw = next.to_vec();
                } else if item.id == "catalog-order" {
                    let raw = bundle
                        .records
                        .get_mut("__order")
                        .ok_or_else(|| invalid("rebind.order_record"))?;
                    let (ids, groups): (Vec<String>, Vec<String>) =
                        serde_json::from_slice(raw).map_err(|_| invalid("rebind.order"))?;
                    let mut seen = BTreeSet::new();
                    let ids: Vec<_> = ids
                        .into_iter()
                        .map(|id| aliases.get(&id).cloned().unwrap_or(id))
                        .filter(|id| seen.insert(id.clone()))
                        .collect();
                    *raw = encode(&(ids, groups))?;
                }
            } else if let Some(id) = aliases.get(&item.id) {
                item.id = id.clone();
            }
            rewritten.entry(item.id.clone()).or_insert(item);
        }
        self.items = rewritten.into_values().collect();
        Ok(())
    }
}

// Keep a device's saved host IDs stable (including live sessions) while the
// wire adopts cloud IDs. Alias metadata is encrypted, device-local and CASed
// atomically with the configuration/ledger; it is never part of cloud history.
pub(in crate::backup) const IDENTITIES: &str = "local-cloud-sync-host-identities-v1";
pub(super) fn identity_map(raw: Option<&[u8]>) -> Result<BTreeMap<String, String>> {
    let map: BTreeMap<String, String> = match raw {
        None => BTreeMap::new(),
        Some(raw) => serde_json::from_slice(raw).map_err(|_| invalid("identities.shape"))?,
    };
    if map.len() > 10000
        || map.iter().any(|(a, b)| {
            !crate::repository::valid_id(a, "host") || !crate::repository::valid_id(b, "host")
        })
    {
        return Err(SyncError::Capacity);
    }
    Ok(map)
}
impl projection::Projection {
    fn rebind(&mut self, aliases: &BTreeMap<String, String>) -> Result<()> {
        if aliases.is_empty() {
            return Ok(());
        }
        let mut doc = Document {
            version: 1,
            collection: "00000000000000000000000000000000".into(),
            items: std::mem::take(&mut self.units)
                .into_iter()
                .map(|(id, value)| Item {
                    id,
                    stamp: Stamp {
                        unix_ms: 1,
                        logical: 0,
                        actor: "00000000000000000000000000000000".into(),
                    },
                    value: Some(value),
                })
                .collect(),
            snapshots: vec![],
        };
        doc.rebind_hosts(aliases)?;
        self.units = doc
            .items
            .into_iter()
            .filter_map(|i| i.value.map(|v| (i.id, v)))
            .collect();
        Ok(())
    }
    pub(super) fn canonicalize(&mut self, vault: &Vault) -> Result<()> {
        let raw = vault.get_bounded(IDENTITIES, 2 * 1024 * 1024)?;
        self.rebind(&identity_map(raw.as_deref().map(Vec::as_slice))?)
    }
    /// `folds`: the entries the exchange merged into another cloud identity
    /// with the same endpoint (local ID -> surviving cloud ID). The apply
    /// removes such an entry; its command-history section and bookmarks stay
    /// in this device's own records, so the fold is remembered as an identity
    /// alias. Without it the next capture could not reproduce the acknowledged
    /// history unit and read it as an unjournaled edit — `Changed` on every
    /// later exchange of this device.
    pub(super) fn localize(
        &mut self,
        vault: &Vault,
        local: &projection::Projection,
        folds: &BTreeMap<String, String>,
    ) -> Result<(Option<Bytes>, Bytes)> {
        let raw = vault.get_bounded(IDENTITIES, 2 * 1024 * 1024)?;
        let mut aliases = identity_map(raw.as_deref().map(Vec::as_slice))?;
        let hosts = |p: &projection::Projection| {
            p.units
                .iter()
                .filter(|(id, _)| crate::repository::valid_id(id, "host"))
                .filter_map(|(id, value)| {
                    value
                        .records
                        .get(id)
                        .and_then(|raw| serde_json::from_slice::<HostRecord>(raw).ok())
                })
                .map(|h| (h.id.clone(), h))
                .collect::<BTreeMap<_, _>>()
        };
        let locals = hosts(local);
        let mut reverse = BTreeMap::new();
        let mut used = BTreeSet::new();
        let remotes = hosts(self);
        for remote in remotes.values() {
            let candidate = locals
                .values()
                .find(|l| {
                    !used.contains(&l.id)
                        && (l.id == remote.id
                            || (!remotes.contains_key(&l.id)
                                && aliases.get(&l.id) == Some(&remote.id)))
                })
                .or_else(|| {
                    let target = endpoint(remote);
                    locals.values().find(|l| {
                        endpoint(l) == target
                            && !used.contains(&l.id)
                            && (!remotes.contains_key(&l.id) || l.id == remote.id)
                    })
                });
            if let Some(l) = candidate {
                used.insert(l.id.clone());
                if remote.id != l.id {
                    reverse.insert(remote.id.clone(), l.id.clone());
                    aliases.insert(l.id.clone(), remote.id.clone());
                } else {
                    aliases.remove(&l.id);
                }
            }
        }
        for (folded, target) in folds {
            // An adopted duplicate keeps its local ID (paired above); only an
            // entry the apply really removes stays as history under the cloud ID.
            if !locals.contains_key(folded)
                || used.contains(folded)
                || remotes.contains_key(folded)
                || !remotes.contains_key(target)
            {
                continue;
            }
            aliases.insert(folded.clone(), target.clone());
        }
        // Stale entries can never be consulted again: host IDs are never
        // recycled, only live hosts generate journal mutations, and a host
        // whose command-history section is gone no longer needs its cloud
        // remap. Retain the rest so the reconciliation map tracks live pairs
        // instead of growing without bound.
        let history = local
            .units
            .get(super::super::HISTORY)
            .and_then(|bundle| bundle.records.get(super::super::HISTORY))
            .map(Vec::as_slice);
        let retained = crate::command_history::retained_host_ids(history)
            .map_err(|_| invalid("localize.history"))?;
        aliases.retain(|id, _| locals.contains_key(id) || retained.contains(id));
        if aliases.len() > 10000 {
            return Err(SyncError::Capacity);
        }
        self.rebind(&reverse)?;
        Ok((
            raw.map(Arc::new),
            Arc::new(Zeroizing::new(encode(&aliases)?)),
        ))
    }
}
/// Units of an acknowledged document whose form in the configuration this device is
/// about to materialize differs from the acknowledged bytes: identity folds, a
/// credential ID allocated on restore, a record re-serialized by the apply that the
/// publishing device stored verbatim (for example a record written by an older
/// version). `Document::capture` compares the next local capture with the acknowledged
/// unit byte-for-byte, so such a unit would read as a local edit that no journal entry
/// explains and fail every later exchange with `Changed`. The same rule as the capture
/// decides equality (a completed catalog order is not a change).
pub(super) fn materialized_drift(
    candidate: &super::PreparedRestore,
    identities: &[u8],
    acknowledged: &Document,
) -> Result<Vec<String>> {
    let snapshot = Snapshot {
        records: candidate.records().clone(),
        data_version: None,
    };
    let mut materialized = projection::Projection::from_snapshot(&snapshot)?;
    materialized.rebind(&identity_map(Some(identities))?)?;
    let effective = projection::Projection::from_snapshot(&acknowledged.projection().snapshot()?)?;
    Ok(acknowledged
        .items
        .iter()
        .filter(|item| item.value.is_some())
        .filter(|item| {
            let value = materialized.units.get(&item.id);
            !(item.value.as_ref() == value
                || item.id == "catalog-order" && effective.units.get(&item.id) == value)
        })
        .map(|item| item.id.clone())
        .collect())
}
