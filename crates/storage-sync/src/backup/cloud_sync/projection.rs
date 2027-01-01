use super::*;
use crate::repository::{Catalog, HostGroup, HostRecord, valid_id};
use std::collections::{BTreeMap, BTreeSet};

pub(super) struct Projection {
    pub units: BTreeMap<String, Bundle>,
}
pub(super) fn allowed_id(id: &str) -> bool {
    valid_id(id, "host")
        || valid_id(id, "group")
        || id == "group-default"
        || id == "catalog-order"
        || super::super::GLOBALS.contains(&id)
}
pub(super) fn sensitive(id: &str) -> bool {
    valid_id(id, "host") || id == super::super::HISTORY
}
fn record(bytes: &[u8]) -> Bytes {
    Arc::new(Zeroizing::new(bytes.to_vec()))
}
pub(super) fn history(item: &Item) -> Result<&[u8]> {
    item.value
        .as_ref()
        .and_then(|v| v.records.get(super::super::HISTORY))
        .map(Vec::as_slice)
        .ok_or_else(|| invalid("projection.history_record"))
}
/// `NewerDataset` with the fixed reason word of the failure detail: the run
/// log then tells an unknown unit from an unknown record key without naming
/// either (an unknown id may be anything, so it is never recorded).
pub(super) fn unknown_unit() -> SyncError {
    newer_dataset("validate.unknown_unit")
}
fn unknown_record() -> SyncError {
    newer_dataset("validate.unknown_record")
}

/// Shape of one unit. Every rejection names its check: `validate.order_*`,
/// `validate.group_*`, `validate.host_*`, `validate.global_*` for a genuine
/// format error this version knows the unit but cannot read;
/// `validate.unknown_*` for a unit or record key only a NEWER HSPTerm knows.
pub(super) fn validate_unit(id: &str, bundle: &Bundle) -> Result<()> {
    use super::super::{GLOBALS, host_keys, proxy_key};
    // A unit id or a record key this version has no entry for means a NEWER
    // HSPTerm wrote the dataset: the data is intact (authenticated), just not
    // readable here. Reported as `NewerDataset`, never as the generic
    // `Invalid` the driver presents as a password or data version mismatch.
    // Everything else below is a genuine format or reference error.
    if !allowed_id(id) {
        return Err(unknown_unit());
    }
    if bundle.records.len() > 5 {
        return Err(invalid("validate.unit_records"));
    }
    let keys: BTreeSet<_> = bundle.records.keys().map(String::as_str).collect();
    if id == "catalog-order" {
        if keys.contains(&"__order") && keys != BTreeSet::from(["__order"]) {
            return Err(unknown_record());
        }
        if keys != BTreeSet::from(["__order"]) {
            return Err(invalid("validate.order_keys"));
        }
        let (hosts, groups): (Vec<String>, Vec<String>) =
            serde_json::from_slice(&bundle.records["__order"])
                .map_err(|_| invalid("validate.order_shape"))?;
        if hosts.len() > 10000
            || groups.len() > 1000
            || hosts.iter().any(|h| !valid_id(h, "host"))
            || groups
                .iter()
                .any(|g| !valid_id(g, "group") && g != "group-default")
            || hosts.iter().collect::<BTreeSet<_>>().len() != hosts.len()
            || groups.iter().collect::<BTreeSet<_>>().len() != groups.len()
        {
            return Err(invalid("validate.order_entries"));
        }
    } else if id.starts_with("group-") {
        if keys.contains(&"__group") && keys != BTreeSet::from(["__group"]) {
            return Err(unknown_record());
        }
        if keys != BTreeSet::from(["__group"]) {
            return Err(invalid("validate.group_keys"));
        }
        let group: HostGroup = serde_json::from_slice(&bundle.records["__group"])
            .map_err(|_| invalid("validate.group_shape"))?;
        if group.id != id
            || group.name.trim().is_empty()
            || group.name.len() > 1024
            || group.name.chars().any(char::is_control)
        {
            return Err(invalid("validate.group_entries"));
        }
    } else if valid_id(id, "host") {
        let host: HostRecord = serde_json::from_slice(
            bundle
                .records
                .get(id)
                .ok_or_else(|| invalid("validate.host_record"))?,
        )
        .map_err(|_| invalid("validate.host_shape"))?;
        host.validate()
            .map_err(|_| invalid("validate.host_fields"))?;
        if host.id != id
            || host
                .credential_id
                .as_ref()
                .is_some_and(|c| c != &canonical_credential(id))
        {
            return Err(invalid("validate.host_identity"));
        }
        let allowed = host_keys(&host).into_iter().collect::<BTreeSet<_>>();
        if bundle.records.keys().any(|k| !allowed.contains(k)) {
            return Err(unknown_record());
        }
        if !bundle.records.contains_key(id)
            || host
                .credential_id
                .as_ref()
                .is_some_and(|c| !bundle.records.contains_key(c))
            || host.proxy.as_ref().is_some_and(|p| p.authenticate)
                != bundle.records.contains_key(&proxy_key(id))
        {
            return Err(invalid("validate.host_keys"));
        }
    } else if GLOBALS.contains(&id) {
        if keys.contains(&id) && keys != BTreeSet::from([id]) {
            return Err(unknown_record());
        }
        if keys != BTreeSet::from([id]) {
            return Err(invalid("validate.global_keys"));
        }
    } else {
        return Err(unknown_unit());
    }
    for (key, bytes) in &bundle.records {
        if bytes.len() > super::super::limit(key) {
            return Err(SyncError::Capacity);
        }
    }
    Ok(())
}
fn canonical_credential(host: &str) -> String {
    format!("credential-{}", &host[5..])
}
impl Projection {
    pub fn capture(vault: &Vault) -> Result<Self> {
        // Do NOT capture a complete backup then remove fonts afterward: that
        // would already have read device paths/font bodies into sync memory.
        let snapshot = Snapshot::capture_kind(vault, false).map_err(|error| {
            // A `config-*` record this version has no entry for was written by
            // a NEWER HSPTerm on this device: the same "please upgrade" as an
            // unknown cloud unit, not a reference conflict.
            match backup_error(error) {
                SyncError::References if unknown_config_record(vault).unwrap_or(false) => {
                    unknown_record()
                }
                other => other,
            }
        })?;
        let mut projection = Self::from_snapshot(&snapshot)?;
        projection.canonicalize(vault)?;
        Ok(projection)
    }
    pub fn from_snapshot(snapshot: &Snapshot) -> Result<Self> {
        let mut units = BTreeMap::new();
        for (id, unit) in restore::units(snapshot).map_err(backup_error)? {
            if !allowed_id(&id) {
                continue;
            }
            let mut bundle = Bundle {
                records: unit
                    .records
                    .iter()
                    .map(|(k, v)| (k.clone(), slice(v).to_vec()))
                    .collect(),
            };
            if valid_id(&id, "host") {
                let mut host: HostRecord = serde_json::from_slice(
                    bundle
                        .records
                        .get(&id)
                        .ok_or_else(|| invalid("projection.host_record"))?,
                )
                .map_err(|_| invalid("projection.host_shape"))?;
                if let Some(old) = &host.credential_id {
                    // Local restore deliberately allocates independent secret
                    // records. Normalize their opaque IDs on the wire so this
                    // safe remapping cannot cause endless false modifications.
                    let secret = bundle
                        .records
                        .remove(old)
                        .ok_or_else(|| invalid("projection.host_credential"))?;
                    let canonical = canonical_credential(&id);
                    bundle.records.insert(canonical.clone(), secret);
                    host.credential_id = Some(canonical);
                    let prior = bundle.records.insert(
                        id.clone(),
                        serde_json::to_vec(&host).map_err(|_| invalid("projection.host_encode"))?,
                    );
                    if let Some(mut bytes) = prior {
                        bytes.zeroize();
                    }
                }
            }
            validate_unit(&id, &bundle)?;
            units.insert(id, bundle);
        }
        Ok(Self { units })
    }
    pub fn snapshot(&self) -> Result<Snapshot> {
        use super::super::{CATALOG, GLOBALS, HISTORY};
        let mut groups = BTreeMap::<String, HostGroup>::new();
        let mut hosts = BTreeSet::new();
        let mut records = super::super::Records::new();
        let (mut preferred_hosts, mut preferred_groups) = (Vec::new(), Vec::new());
        for (id, unit) in &self.units {
            validate_unit(id, unit)?;
            if id == "catalog-order" {
                (preferred_hosts, preferred_groups) =
                    serde_json::from_slice(&unit.records["__order"])
                        .map_err(|_| invalid("projection.order"))?;
            } else if id.starts_with("group-") {
                let group: HostGroup = serde_json::from_slice(&unit.records["__group"])
                    .map_err(|_| invalid("projection.group"))?;
                groups.insert(id.clone(), group);
            } else {
                if valid_id(id, "host") {
                    hosts.insert(id.clone());
                }
                for (key, bytes) in &unit.records {
                    if records.insert(key.clone(), record(bytes)).is_some() {
                        // Two units carry one record key: a host's secret
                        // under another host's id, a global inside a host.
                        return Err(invalid("projection.record_collision"));
                    }
                }
            }
        }
        if !self.units.contains_key("catalog-order") || !groups.contains_key("group-default") {
            return Err(SyncError::References);
        }
        fn order(preferred: Vec<String>, all: &BTreeSet<String>) -> Vec<String> {
            let mut seen = BTreeSet::new();
            preferred
                .into_iter()
                .chain(all.iter().cloned())
                .filter(|id| all.contains(id) && seen.insert(id.clone()))
                .collect()
        }
        let catalog = Catalog {
            version: 1,
            hosts: order(preferred_hosts, &hosts),
            groups: order(preferred_groups, &groups.keys().cloned().collect())
                .into_iter()
                .filter_map(|id| groups.remove(&id))
                .collect(),
            drafts: vec![],
        };
        // A history unit is a structured CRDT including durable clear epochs,
        // never a generic missing-record deletion.
        if let Some(raw) = records.get(HISTORY) {
            crate::command_history::merge_sync_payload(slice(raw), slice(raw))
                .map_err(|_| invalid("projection.history"))?;
        }
        if records
            .keys()
            .any(|k| k.starts_with("config-") && !GLOBALS.contains(&k.as_str()))
        {
            // A configuration record this version has no entry for.
            return Err(unknown_record());
        }
        records.insert(CATALOG.into(), json(&catalog).map_err(backup_error)?);
        let snapshot = Snapshot {
            records,
            data_version: None,
        };
        // The full record validators (every preference loader, the bookmark,
        // quick-command and history parsers) run here; a unit whose CONTENT
        // this version cannot read surfaces as `References` with the inner
        // variant, so the reason names the step that ran. Set only on the
        // failure: a stale reason must never label a later, unrelated error.
        snapshot.validate().map_err(|error| {
            diag::set(|notes| notes.reason = Some("projection.snapshot"));
            backup_error(error)
        })?;
        Ok(snapshot)
    }
}
/// Whether the vault holds a `config-*` record outside this version's
/// allowlist (written by a NEWER HSPTerm). `Err` only when the vault cannot
/// be read, which the caller then reports as it is.
fn unknown_config_record(vault: &Vault) -> Result<bool> {
    let mut stmt = vault
        .db
        .prepare("SELECT id FROM records WHERE id GLOB 'config-*'")
        .map_err(crate::StorageError::from)?;
    let ids = stmt
        .query_map([], |row| row.get::<_, String>(0))
        .map_err(crate::StorageError::from)?;
    for id in ids {
        let id = id.map_err(crate::StorageError::from)?;
        if !super::super::GLOBALS.contains(&id.as_str()) {
            return Ok(true);
        }
    }
    Ok(false)
}
