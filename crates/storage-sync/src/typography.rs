//! Device-local font bytes and terminal typography. No source paths, terminal
//! text or credentials are stored here. Font binaries must never enter sync.
//!
//! Typography (font family, size, line height, padding, ligatures) is remembered
//! per device as well: desktop and Android each keep their own record, so a
//! size chosen on a phone never shrinks the desktop terminal. The record is
//! not a cloud-sync unit (only the complete encrypted backup carries it, see
//! `backup`). Older versions also mirrored the geometry into the synced
//! `config-terminal-preferences-v1`; that field is legacy, ignored by every
//! loader and removed by [`migrate`] on the device that owns it.
use crate::{RecordChange, StorageError, Vault};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

const RECORD: &str = "local-terminal-typography-v1";
const DOCUMENT_LIMIT: usize = 2 * 1024 * 1024;
pub const FONT_LIMIT: usize = 32 * 1024 * 1024;
const TOTAL_LIMIT: u64 = 128 * 1024 * 1024;
const COUNT_LIMIT: usize = 8;

/// The device class that owns a typography record. Only the platform matters
/// for the one-time legacy migration; the record itself never leaves the device.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Platform {
    Desktop,
    Android,
}
impl Platform {
    pub fn current() -> Self {
        if cfg!(target_os = "android") {
            Self::Android
        } else {
            Self::Desktop
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum TypographyError {
    #[error(transparent)]
    Storage(#[from] StorageError),
    #[error("字体或排版配置无效、不支持或损坏；原数据未修改")]
    Format,
    #[error("原配置库或字体设置已改变，请重新载入")]
    Changed,
    #[error("字体超过容量：单份32MiB、最多8份、合计128MiB")]
    Capacity,
    #[error("所选导入字体不存在；请选择其他字体或重新导入")]
    Missing,
    #[error("本机排版元数据超过2MiB或10000个主机覆盖；原设置保留")]
    MetadataCapacity,
}
type Result<T> = std::result::Result<T, TypographyError>;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Settings {
    /// builtin, system or imported. Imported families are content hashes.
    pub kind: String,
    pub family: String,
    pub size: f64,
    pub line_height: f64,
    pub padding: f64,
    pub ligatures: bool,
}
impl Default for Settings {
    fn default() -> Self {
        Self {
            kind: "builtin".into(),
            family: "JetBrainsMono".into(),
            size: 15.0,
            line_height: 1.4,
            padding: 8.0,
            ligatures: false,
        }
    }
}
fn hash(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
fn valid_id(id: &str) -> bool {
    id.len() == 64
        && id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
fn label(value: &str) -> bool {
    !value.trim().is_empty()
        && value.len() <= 192
        && !value.chars().any(|c| {
            c.is_control() || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        })
}
impl Settings {
    pub fn validate(&self) -> Result<()> {
        if !self.size.is_finite()
            || !(9.0..=36.0).contains(&self.size)
            || !self.line_height.is_finite()
            || !(1.0..=2.0).contains(&self.line_height)
            || !self.padding.is_finite()
            || !(0.0..=32.0).contains(&self.padding)
        {
            return Err(TypographyError::Format);
        }
        let valid = match self.kind.as_str() {
            "builtin" => matches!(
                self.family.as_str(),
                "JetBrainsMono" | "JetBrainsMonoNerd" | "NotoSansCJK"
            ),
            "system" => label(&self.family) && !self.family.starts_with("HSPImported-"),
            "imported" => valid_id(&self.family),
            _ => false,
        };
        if !valid {
            return Err(TypographyError::Format);
        }
        Ok(())
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Font {
    pub id: String,
    pub label: String,
    pub bytes: u64,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Document {
    version: u32,
    settings: Settings,
    fonts: Vec<Font>,
    #[serde(
        default,
        deserialize_with = "host_settings",
        skip_serializing_if = "BTreeMap::is_empty"
    )]
    hosts: BTreeMap<String, Settings>,
}
fn host_settings<'de, D: serde::Deserializer<'de>>(
    d: D,
) -> std::result::Result<BTreeMap<String, Settings>, D::Error> {
    struct Unique;
    impl<'de> serde::de::Visitor<'de> for Unique {
        type Value = BTreeMap<String, Settings>;
        fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
            f.write_str("bounded unique host typography")
        }
        fn visit_map<A: serde::de::MapAccess<'de>>(
            self,
            mut m: A,
        ) -> std::result::Result<Self::Value, A::Error> {
            let mut values = BTreeMap::new();
            while let Some(id) = m.next_key::<String>()? {
                if values.len() >= 10000
                    || !crate::repository::valid_id(&id, "host")
                    || values.contains_key(&id)
                {
                    return Err(serde::de::Error::custom("invalid host typography key"));
                }
                values.insert(id, m.next_value()?);
            }
            Ok(values)
        }
    }
    d.deserialize_map(Unique)
}
type LoadedDocument = (Document, Option<zeroize::Zeroizing<Vec<u8>>>);
impl Default for Document {
    fn default() -> Self {
        Self {
            version: 1,
            settings: Settings::default(),
            fonts: Vec::new(),
            hosts: BTreeMap::new(),
        }
    }
}
impl Document {
    fn validate(&self) -> Result<()> {
        self.settings.validate()?;
        if self.hosts.len() > 10000 {
            return Err(TypographyError::MetadataCapacity);
        }
        for (id, settings) in &self.hosts {
            if !crate::repository::valid_id(id, "host") {
                return Err(TypographyError::Format);
            }
            settings.validate()?;
        }
        if self.version != 1 || self.fonts.len() > COUNT_LIMIT {
            return Err(TypographyError::Format);
        }
        let mut ids = std::collections::HashSet::new();
        let mut bytes = 0u64;
        for font in &self.fonts {
            if !valid_id(&font.id)
                || !ids.insert(font.id.as_str())
                || !label(&font.label)
                || font.bytes == 0
                || font.bytes > FONT_LIMIT as u64
            {
                return Err(TypographyError::Format);
            }
            bytes = bytes
                .checked_add(font.bytes)
                .ok_or(TypographyError::Capacity)?;
        }
        if bytes > TOTAL_LIMIT {
            return Err(TypographyError::Capacity);
        }
        if std::iter::once(&self.settings)
            .chain(self.hosts.values())
            .any(|s| s.kind == "imported" && !ids.contains(s.family.as_str()))
        {
            return Err(TypographyError::Missing);
        }
        Ok(())
    }
    fn encode(&self) -> Result<zeroize::Zeroizing<Vec<u8>>> {
        self.validate()?;
        let bytes =
            zeroize::Zeroizing::new(serde_json::to_vec(self).map_err(|_| TypographyError::Format)?);
        if bytes.len() > DOCUMENT_LIMIT {
            return Err(TypographyError::MetadataCapacity);
        }
        Ok(bytes)
    }
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct View {
    pub vault_scope: String,
    pub revision: String,
    pub settings: Settings,
    pub fonts: Vec<Font>,
    pub hosts: BTreeMap<String, Settings>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Proposal {
    pub vault_scope: String,
    pub revision: String,
    pub settings: Settings,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HostProposal {
    pub vault_scope: String,
    pub revision: String,
    pub host_id: String,
    /// None explicitly restores inheritance without deleting the saved host.
    pub settings: Option<Settings>,
}
/// The revision covers this device's record only. The synced terminal
/// preferences are not part of it: a cloud sync or another settings page can
/// no longer invalidate an open font form.
fn revision(vault: &Vault, raw: Option<&[u8]>) -> String {
    let mut token = vault.revision(b"device terminal typography v2");
    token.part(raw);
    token.finish()
}
/// This device's record only. A legacy geometry mirrored into the synced
/// preferences by an older version is never read here.
fn document(vault: &Vault) -> Result<LoadedDocument> {
    let raw = vault.get_bounded(RECORD, DOCUMENT_LIMIT)?;
    let doc: Document = match &raw {
        None => Document::default(),
        Some(v) => serde_json::from_slice(v).map_err(|_| TypographyError::Format)?,
    };
    doc.validate()?;
    Ok((doc, raw))
}
fn view(vault: &Vault, doc: Document, raw: Option<&[u8]>) -> View {
    View {
        vault_scope: vault.instance_id().into(),
        revision: revision(vault, raw),
        settings: doc.settings,
        fonts: doc.fonts,
        hosts: doc.hosts,
    }
}
pub fn load(vault: &Vault) -> Result<View> {
    let (doc, raw) = document(vault)?;
    Ok(view(vault, doc, raw.as_deref().map(Vec::as_slice)))
}
fn checked(vault: &Vault, scope: &str, expected: &str) -> Result<LoadedDocument> {
    if scope != vault.instance_id() {
        return Err(TypographyError::Changed);
    }
    let loaded = document(vault)?;
    if revision(vault, loaded.1.as_deref().map(Vec::as_slice)) != expected {
        return Err(TypographyError::Changed);
    }
    Ok(loaded)
}
fn publish(
    vault: &mut Vault,
    doc: Document,
    prior: Option<&[u8]>,
    extra: &[RecordChange<'_>],
    checks: &[(&str, Option<&[u8]>)],
) -> Result<View> {
    let bytes = doc.encode()?;
    let mut changes = vec![RecordChange::Put(RECORD, &bytes)];
    for change in extra {
        changes.push(match change {
            RecordChange::Put(id, data) => RecordChange::Put(id, data),
            RecordChange::Delete(id) => RecordChange::Delete(id),
        });
    }
    let mut expected = vec![(RECORD, prior)];
    expected.extend_from_slice(checks);
    if !vault.apply_checked(&expected, &changes)? {
        return Err(TypographyError::Changed);
    }
    Ok(view(vault, doc, Some(&bytes)))
}
pub fn save(vault: &mut Vault, proposal: Proposal) -> Result<View> {
    proposal.settings.validate()?;
    let (mut doc, raw) = checked(vault, &proposal.vault_scope, &proposal.revision)?;
    let body = if proposal.settings.kind == "imported" {
        // Verify the selected binary before committing its reference.
        Some((
            blob_id(&proposal.settings.family),
            font_bytes(
                vault,
                &proposal.vault_scope,
                &proposal.revision,
                &proposal.settings.family,
            )?,
        ))
    } else {
        None
    };
    let checks = body
        .as_ref()
        .map(|(id, bytes)| (id.as_str(), Some(bytes.as_slice())))
        .into_iter()
        .collect::<Vec<_>>();
    doc.settings = proposal.settings;
    publish(vault, doc, raw.as_deref().map(Vec::as_slice), &[], &checks)
}
pub fn save_host(vault: &mut Vault, proposal: HostProposal) -> Result<View> {
    if !crate::repository::valid_id(&proposal.host_id, "host") {
        return Err(TypographyError::Format);
    }
    let (mut doc, raw) = checked(vault, &proposal.vault_scope, &proposal.revision)?;
    let catalog_raw = vault
        .get_bounded("host-catalog-v1", 2 * 1024 * 1024)?
        .ok_or(TypographyError::Changed)?;
    let catalog: crate::repository::Catalog =
        serde_json::from_slice(&catalog_raw).map_err(|_| TypographyError::Format)?;
    if !catalog.within_limits() || !catalog.hosts.contains(&proposal.host_id) {
        return Err(TypographyError::Changed);
    }
    let host_raw = vault
        .get_bounded(&proposal.host_id, 2 * 1024 * 1024)?
        .ok_or(TypographyError::Changed)?;
    let host: crate::HostRecord =
        serde_json::from_slice(&host_raw).map_err(|_| TypographyError::Format)?;
    host.validate().map_err(|_| TypographyError::Format)?;
    if host.id != proposal.host_id {
        return Err(TypographyError::Changed);
    }
    let body = if let Some(value) = &proposal.settings {
        value.validate()?;
        if value.kind == "imported" {
            Some((
                blob_id(&value.family),
                font_bytes(
                    vault,
                    &proposal.vault_scope,
                    &proposal.revision,
                    &value.family,
                )?,
            ))
        } else {
            None
        }
    } else {
        None
    };
    match proposal.settings {
        Some(value) => {
            doc.hosts.insert(proposal.host_id.clone(), value);
        }
        None => {
            doc.hosts.remove(&proposal.host_id);
        }
    }
    let mut checks = vec![
        ("host-catalog-v1", Some(catalog_raw.as_slice())),
        (proposal.host_id.as_str(), Some(host_raw.as_slice())),
    ];
    if let Some((id, bytes)) = &body {
        checks.push((id.as_str(), Some(bytes.as_slice())));
    }
    publish(vault, doc, raw.as_deref().map(Vec::as_slice), &[], &checks)
}

/// One-time, idempotent handover of the legacy shared geometry.
///
/// Older versions mirrored size/line height/padding/ligatures (and the bundled
/// family preset) into the synced `config-terminal-preferences-v1`. That
/// record is treated as the desktop's: a desktop that has no typography of
/// its own yet adopts the legacy values as its device record, then the field
/// is removed from the synced preferences in the same transaction so it never
/// travels again. A desktop that already has its own record keeps it. Android
/// never adopts: its first use falls back to the documented defaults (or its
/// own existing record) and the stale field is simply ignored until its next
/// terminal-preferences save drops it. Returns whether anything was rewritten.
pub fn migrate(vault: &mut Vault) -> Result<bool> {
    migrate_on(vault, Platform::current())
}
pub fn migrate_on(vault: &mut Vault, platform: Platform) -> Result<bool> {
    // Android never adopts the shared values, so there is nothing to rewrite:
    // the stale field is ignored here and disappears with the next
    // terminal-preferences save or the owner's synchronized migration.
    if platform != Platform::Desktop {
        return Ok(false);
    }
    let Some(raw) = vault.get_bounded(crate::terminal_preferences::RECORD, 16384)? else {
        return Ok(false);
    };
    // A malformed or future preferences record is that module's concern; it
    // is left untouched and never blocks this device's typography.
    let Ok(mut preferences) = serde_json::from_slice::<crate::terminal_preferences::Settings>(&raw)
    else {
        return Ok(false);
    };
    let Some(legacy) = preferences.typography.take() else {
        return Ok(false);
    };
    if legacy.validate().is_err() {
        return Ok(false);
    }
    let local = vault.get_bounded(RECORD, DOCUMENT_LIMIT)?;
    let mut changes = Vec::new();
    let mut expected = vec![(crate::terminal_preferences::RECORD, Some(raw.as_slice()))];
    let adopted = if let Some(local_raw) = &local {
        // This desktop already remembers its own font/size: it keeps them.
        let doc: Document =
            serde_json::from_slice(local_raw).map_err(|_| TypographyError::Format)?;
        doc.validate()?;
        None
    } else {
        // No record of its own yet: the legacy geometry becomes this
        // desktop's record as it was last displayed. Only a bundled preset
        // can carry a family; a system/imported mapping was never shared.
        let mut doc = Document::default();
        if let Some(family) = legacy.builtin_family {
            doc.settings.family = family;
        }
        doc.settings.size = legacy.size;
        doc.settings.line_height = legacy.line_height;
        doc.settings.padding = legacy.padding;
        doc.settings.ligatures = legacy.ligatures;
        Some(doc.encode()?)
    };
    if let Some(bytes) = &adopted {
        changes.push(RecordChange::Put(RECORD, bytes));
        expected.push((RECORD, None));
    }
    preferences.typography = None;
    let bytes = zeroize::Zeroizing::new(
        serde_json::to_vec(&preferences).map_err(|_| TypographyError::Format)?,
    );
    if bytes.len() > 16384 {
        return Err(TypographyError::MetadataCapacity);
    }
    changes.push(RecordChange::Put(
        crate::terminal_preferences::RECORD,
        &bytes,
    ));
    if !vault.apply_checked(&expected, &changes)? {
        return Err(TypographyError::Changed);
    }
    Ok(true)
}

/// Structural SFNT bounds checking before storage/engine loading, not a claim
/// that arbitrary third-party outlines are safe or renderable. Flutter's font
/// engine remains responsible for parsing cmap/outlines/shaping.
pub fn validate_font(bytes: &[u8]) -> Result<()> {
    if bytes.len() > FONT_LIMIT {
        return Err(TypographyError::Capacity);
    }
    if bytes.len() < 12 || !(bytes[..4] == [0, 1, 0, 0] || &bytes[..4] == b"OTTO") {
        return Err(TypographyError::Format);
    }
    let n = u16::from_be_bytes([bytes[4], bytes[5]]) as usize;
    if n == 0 || n > 256 || bytes.len() < 12 + n * 16 {
        return Err(TypographyError::Format);
    }
    let mut tags = std::collections::HashSet::new();
    let mut ranges = Vec::new();
    for table in bytes[12..12 + n * 16].as_chunks::<16>().0 {
        let tag: [u8; 4] = table[..4].try_into().map_err(|_| TypographyError::Format)?;
        let offset = u32::from_be_bytes(
            table[8..12]
                .try_into()
                .map_err(|_| TypographyError::Format)?,
        ) as usize;
        let len = u32::from_be_bytes(
            table[12..16]
                .try_into()
                .map_err(|_| TypographyError::Format)?,
        ) as usize;
        let end = offset.checked_add(len).ok_or(TypographyError::Format)?;
        if !tags.insert(tag)
            || !tag.iter().all(|b| (0x20..=0x7e).contains(b))
            || !offset.is_multiple_of(4)
            || offset < 12 + n * 16
            || end > bytes.len()
        {
            return Err(TypographyError::Format);
        }
        if len != 0 {
            ranges.push((offset, end));
        }
    }
    ranges.sort_unstable();
    if ranges.windows(2).any(|w| w[0].1 > w[1].0)
        || [
            *b"head", *b"hhea", *b"maxp", *b"hmtx", *b"cmap", *b"name", *b"OS/2", *b"post",
        ]
        .iter()
        .any(|tag| !tags.contains(tag))
        || if &bytes[..4] == b"OTTO" {
            !tags.contains(b"CFF ") && !tags.contains(b"CFF2")
        } else {
            !tags.contains(b"glyf") || !tags.contains(b"loca")
        }
    {
        return Err(TypographyError::Format);
    }
    Ok(())
}
fn blob_id(id: &str) -> String {
    format!("device-terminal-font-v1-{id}")
}
pub fn import(
    vault: &mut Vault,
    scope: &str,
    expected: &str,
    name: String,
    bytes: &[u8],
) -> Result<View> {
    if !label(&name) {
        return Err(TypographyError::Format);
    }
    validate_font(bytes)?;
    let (mut doc, raw) = checked(vault, scope, expected)?;
    let id = hash(bytes);
    if doc.fonts.iter().any(|font| font.id == id) {
        font_bytes(vault, scope, expected, &id)?;
        return Ok(view(vault, doc, raw.as_deref().map(Vec::as_slice)));
    }
    if doc.fonts.len() >= COUNT_LIMIT
        || doc.fonts.iter().map(|f| f.bytes).sum::<u64>() + bytes.len() as u64 > TOTAL_LIMIT
    {
        return Err(TypographyError::Capacity);
    }
    doc.fonts.push(Font {
        id: id.clone(),
        label: name,
        bytes: bytes.len() as u64,
    });
    let key = blob_id(&id);
    // An orphan from a damaged index is never silently overwritten.
    publish(
        vault,
        doc,
        raw.as_deref().map(Vec::as_slice),
        &[RecordChange::Put(&key, bytes)],
        &[(&key, None)],
    )
}
pub fn font_bytes(vault: &Vault, scope: &str, expected: &str, id: &str) -> Result<Vec<u8>> {
    if !valid_id(id) {
        return Err(TypographyError::Format);
    }
    let (doc, _) = checked(vault, scope, expected)?;
    let font = doc
        .fonts
        .iter()
        .find(|font| font.id == id)
        .ok_or(TypographyError::Missing)?;
    let bytes = vault
        .get_bounded(&blob_id(id), FONT_LIMIT)?
        .ok_or(TypographyError::Missing)?;
    if bytes.len() as u64 != font.bytes || hash(&bytes) != id {
        return Err(TypographyError::Format);
    }
    validate_font(&bytes)?;
    Ok(bytes.to_vec())
}
pub fn remove(vault: &mut Vault, scope: &str, expected: &str, id: &str) -> Result<View> {
    if !valid_id(id) {
        return Err(TypographyError::Format);
    }
    let (mut doc, raw) = checked(vault, scope, expected)?;
    let position = doc
        .fonts
        .iter()
        .position(|font| font.id == id)
        .ok_or(TypographyError::Missing)?;
    doc.fonts.remove(position);
    if doc.settings.kind == "imported" && doc.settings.family == id {
        doc.settings.kind = "builtin".into();
        doc.settings.family = "JetBrainsMono".into();
    }
    for settings in doc.hosts.values_mut() {
        if settings.kind == "imported" && settings.family == id {
            settings.kind = "builtin".into();
            settings.family = "JetBrainsMono".into();
        }
    }
    // The font body, its index entry and every local reference retire in one
    // transaction; the acknowledged fallback equals what a reload shows.
    publish(
        vault,
        doc,
        raw.as_deref().map(Vec::as_slice),
        &[RecordChange::Delete(&blob_id(id))],
        &[],
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn global_font_removal_fallback_matches_reload_and_never_touches_shared_preferences() {
        let dir = tempfile::tempdir().unwrap();
        let mut v = Vault::create(&dir.path().join("fallback.vault"), b"synthetic-master").unwrap();
        let source = load(&v).unwrap();
        let preset = save(
            &mut v,
            Proposal {
                vault_scope: source.vault_scope,
                revision: source.revision,
                settings: Settings {
                    family: "JetBrainsMonoNerd".into(),
                    ..Settings::default()
                },
            },
        )
        .unwrap();
        let imported = import(
            &mut v,
            &preset.vault_scope,
            &preset.revision,
            "Synthetic imported".into(),
            &font(),
        )
        .unwrap();
        let id = imported.fonts[0].id.clone();
        let chosen = save(
            &mut v,
            Proposal {
                vault_scope: imported.vault_scope,
                revision: imported.revision,
                settings: Settings {
                    kind: "imported".into(),
                    family: id.clone(),
                    size: 20.,
                    ..Settings::default()
                },
            },
        )
        .unwrap();
        // Font/size operations never write the synced preferences record.
        assert!(
            v.get(crate::terminal_preferences::RECORD)
                .unwrap()
                .is_none()
        );
        v.db.execute_batch("CREATE TEMP TRIGGER reject_fallback BEFORE INSERT ON records WHEN NEW.id='config-terminal-preferences-v1' BEGIN SELECT RAISE(ABORT,'synthetic fallback failure'); END;").unwrap();
        v.db.execute_batch("CREATE TEMP TRIGGER reject_font_delete BEFORE DELETE ON records WHEN OLD.id LIKE 'device-terminal-font-v1-%' BEGIN SELECT RAISE(ABORT,'synthetic font failure'); END;").unwrap();
        let local = v.get(RECORD).unwrap().unwrap();
        assert!(remove(&mut v, &chosen.vault_scope, &chosen.revision, &id).is_err());
        assert_eq!(v.get(RECORD).unwrap().unwrap().as_slice(), local.as_slice());
        assert!(
            font_bytes(&v, &chosen.vault_scope, &chosen.revision, &id).unwrap() == font(),
            "a failed removal keeps the body, the index and every reference"
        );
        v.db.execute_batch("DROP TRIGGER reject_font_delete")
            .unwrap();
        let removed = remove(&mut v, &chosen.vault_scope, &chosen.revision, &id).unwrap();
        assert_eq!(removed.settings.family, "JetBrainsMono");
        assert_eq!(removed.settings.kind, "builtin");
        assert_eq!(removed.settings.size, 20.);
        let fresh = load(&v).unwrap();
        assert_eq!(removed.settings, fresh.settings);
        assert_eq!(removed.revision, fresh.revision);
        assert!(v.get(&blob_id(&id)).unwrap().is_none());
        assert!(
            v.get(crate::terminal_preferences::RECORD)
                .unwrap()
                .is_none()
        );

        // A font used only by a host never changes the global preset.
        let preset = save(
            &mut v,
            Proposal {
                vault_scope: fresh.vault_scope,
                revision: fresh.revision,
                settings: Settings {
                    family: "JetBrainsMonoNerd".into(),
                    ..Settings::default()
                },
            },
        )
        .unwrap();
        let imported = import(
            &mut v,
            &preset.vault_scope,
            &preset.revision,
            "Synthetic host font".into(),
            &font(),
        )
        .unwrap();
        let host = saved_host(&mut v);
        let proposal = host_proposal(
            &v,
            &host,
            Some(Settings {
                kind: "imported".into(),
                family: id.clone(),
                ..Settings::default()
            }),
        );
        let current = save_host(&mut v, proposal).unwrap();
        let removed = remove(
            &mut v,
            &current.vault_scope,
            &current.revision,
            &imported.fonts[0].id,
        )
        .unwrap();
        assert_eq!(removed.settings.family, "JetBrainsMonoNerd");
        assert_eq!(removed.hosts[&host].family, "JetBrainsMono");
        assert_eq!(removed.settings, load(&v).unwrap().settings);
        assert!(
            v.get(crate::terminal_preferences::RECORD)
                .unwrap()
                .is_none()
        );
    }
    #[test]
    fn shared_preferences_never_overlay_device_typography() {
        let dir = tempfile::tempdir().unwrap();
        let mut target =
            Vault::create(&dir.path().join("target.vault"), b"synthetic-master").unwrap();
        // A record written by a pre-per-device version still carries the old
        // shared field, as does a device that just synchronized with an older
        // install: it is received like any other preferences update and never
        // overlays this device's font settings.
        let legacy = legacy_record(9.0, "NotoSansCJK");
        target
            .put(crate::terminal_preferences::RECORD, &legacy)
            .unwrap();
        // First use on a device that never chose a font: documented defaults.
        let first = load(&target).unwrap();
        assert_eq!(first.settings, Settings::default());
        assert!(target.get(RECORD).unwrap().is_none());
        save(
            &mut target,
            Proposal {
                vault_scope: first.vault_scope,
                revision: first.revision,
                settings: Settings {
                    kind: "system".into(),
                    family: "Synthetic device mono".into(),
                    size: 11.,
                    ..Settings::default()
                },
            },
        )
        .unwrap();
        let current = load(&target).unwrap();
        assert_eq!(current.settings.size, 11.);
        assert_eq!(current.settings.family, "Synthetic device mono");
        save(
            &mut target,
            Proposal {
                vault_scope: current.vault_scope,
                revision: current.revision.clone(),
                settings: Settings {
                    size: 12.,
                    ..current.settings.clone()
                },
            },
        )
        .unwrap();
        assert_eq!(
            target
                .get(crate::terminal_preferences::RECORD)
                .unwrap()
                .unwrap()
                .as_slice(),
            legacy,
            "a font save never rewrites the synced preferences"
        );
        assert_eq!(load(&target).unwrap().settings.size, 12.);
        assert_eq!(current.settings.size, 11.);
    }
    #[test]
    fn shared_preferences_changes_do_not_invalidate_font_proposals() {
        let dir = tempfile::tempdir().unwrap();
        let mut v =
            Vault::create(&dir.path().join("portable.vault"), b"synthetic-password").unwrap();
        let first = load(&v).unwrap();
        let local = Settings {
            kind: "system".into(),
            family: "Synthetic local mono".into(),
            size: 18.5,
            line_height: 1.7,
            padding: 6.,
            ligatures: true,
        };
        let saved = save(
            &mut v,
            Proposal {
                vault_scope: first.vault_scope,
                revision: first.revision,
                settings: local.clone(),
            },
        )
        .unwrap();
        assert!(
            v.get(crate::terminal_preferences::RECORD)
                .unwrap()
                .is_none(),
            "the synced record is not written by a font save"
        );
        let before_local = v.get(RECORD).unwrap().unwrap();
        // Another page or a cloud sync changes the shared preferences.
        let source = crate::terminal_preferences::load(&v).unwrap();
        let mut updated = source.value.clone();
        updated.osc52 = false;
        crate::terminal_preferences::save(&mut v, &source.vault_scope, &source.revision, updated)
            .unwrap();
        let current = load(&v).unwrap();
        assert_eq!(current.revision, saved.revision);
        assert_eq!(current.settings.family, local.family);
        assert_eq!(current.settings.size, local.size);
        assert_eq!(
            v.get(RECORD).unwrap().unwrap().as_slice(),
            before_local.as_slice()
        );
        // The pre-change proposal is still valid: only this device's record
        // is part of the revision.
        let next = save(
            &mut v,
            Proposal {
                vault_scope: saved.vault_scope,
                revision: saved.revision.clone(),
                settings: Settings { size: 19., ..local },
            },
        )
        .unwrap();
        assert_eq!(load(&v).unwrap().settings.size, 19.);
        assert_ne!(next.revision, saved.revision);
        assert!(
            !String::from_utf8(
                v.get(crate::terminal_preferences::RECORD)
                    .unwrap()
                    .unwrap()
                    .to_vec()
            )
            .unwrap()
            .contains("typography")
        );
    }
    #[test]
    fn typography_save_writes_only_the_device_record() {
        let dir = tempfile::tempdir().unwrap();
        let mut v = Vault::create(
            &dir.path().join("atomic-geometry.vault"),
            b"synthetic-password",
        )
        .unwrap();
        let before = load(&v).unwrap();
        v.db.execute_batch("CREATE TEMP TRIGGER reject_portable BEFORE INSERT ON records WHEN NEW.id='config-terminal-preferences-v1' BEGIN SELECT RAISE(ABORT,'synthetic portable failure'); END;").unwrap();
        let saved = save(
            &mut v,
            Proposal {
                vault_scope: before.vault_scope,
                revision: before.revision.clone(),
                settings: Settings {
                    size: 19.,
                    ..Settings::default()
                },
            },
        )
        .unwrap();
        assert_eq!(saved.settings.size, 19.);
        assert_eq!(load(&v).unwrap().settings.size, 19.);
        assert!(
            v.get(crate::terminal_preferences::RECORD)
                .unwrap()
                .is_none()
        );
        v.db.execute_batch("DROP TRIGGER reject_portable").unwrap();
    }
    #[test]
    fn malformed_shared_preferences_never_block_device_typography() {
        let dir = tempfile::tempdir().unwrap();
        let mut v = Vault::create(
            &dir.path().join("bad-portable.vault"),
            b"synthetic-password",
        )
        .unwrap();
        let original = load(&v).unwrap();
        let malformed = br#"{"version":99,"typography":{"size":22}}"#;
        v.put(crate::terminal_preferences::RECORD, malformed)
            .unwrap();
        // The preferences module still fails closed on its own record...
        assert!(crate::terminal_preferences::load(&v).is_err());
        // ...but this device's font settings are independent of it.
        let saved = save(
            &mut v,
            Proposal {
                vault_scope: original.vault_scope,
                revision: original.revision,
                settings: Settings {
                    size: 16.,
                    ..Settings::default()
                },
            },
        )
        .unwrap();
        assert_eq!(saved.settings.size, 16.);
        assert_eq!(load(&v).unwrap().settings.size, 16.);
        assert_eq!(
            v.get(crate::terminal_preferences::RECORD)
                .unwrap()
                .unwrap()
                .as_slice(),
            malformed,
            "an unreadable foreign record is left exactly as it was"
        );
        assert!(!migrate(&mut v).unwrap());
    }
    #[test]
    fn legacy_shared_geometry_migrates_to_desktop_only_and_never_to_android() {
        let dir = tempfile::tempdir().unwrap();
        let legacy = legacy_record(22.0, "JetBrainsMonoNerd");
        // A desktop without its own record adopts the legacy values and the
        // field leaves the synced record in the same transaction.
        let mut desktop =
            Vault::create(&dir.path().join("desktop.vault"), b"synthetic-master").unwrap();
        desktop
            .put(crate::terminal_preferences::RECORD, &legacy)
            .unwrap();
        assert!(load(&desktop).unwrap().settings == Settings::default());
        assert!(migrate_on(&mut desktop, Platform::Desktop).unwrap());
        let adopted = load(&desktop).unwrap();
        assert_eq!(adopted.settings.kind, "builtin");
        assert_eq!(adopted.settings.family, "JetBrainsMonoNerd");
        assert_eq!(adopted.settings.size, 22.);
        assert_eq!(adopted.settings.line_height, 1.6);
        assert_eq!(adopted.settings.padding, 3.);
        assert!(adopted.settings.ligatures);
        let cleared = desktop
            .get(crate::terminal_preferences::RECORD)
            .unwrap()
            .unwrap();
        assert!(
            !String::from_utf8(cleared.to_vec())
                .unwrap()
                .contains("typography")
        );
        let preferences = crate::terminal_preferences::load(&desktop).unwrap();
        assert!(preferences.value.osc52);
        assert_eq!(preferences.value.cursor_shape, "block");
        // Idempotent: nothing left to migrate, nothing rewritten.
        let stamp = desktop
            .get(crate::terminal_preferences::RECORD)
            .unwrap()
            .unwrap();
        assert!(!migrate_on(&mut desktop, Platform::Desktop).unwrap());
        assert_eq!(
            desktop
                .get(crate::terminal_preferences::RECORD)
                .unwrap()
                .unwrap()
                .as_slice(),
            stamp.as_slice()
        );
        // A desktop that already remembers its own font keeps it; only the
        // legacy field is removed.
        let mut own = Vault::create(&dir.path().join("own.vault"), b"synthetic-master").unwrap();
        let first = load(&own).unwrap();
        save(
            &mut own,
            Proposal {
                vault_scope: first.vault_scope,
                revision: first.revision,
                settings: Settings {
                    size: 13.,
                    ..Settings::default()
                },
            },
        )
        .unwrap();
        let own_raw = own.get(RECORD).unwrap().unwrap();
        let own_revision = load(&own).unwrap().revision;
        own.put(crate::terminal_preferences::RECORD, &legacy)
            .unwrap();
        assert!(migrate_on(&mut own, Platform::Desktop).unwrap());
        let kept = load(&own).unwrap();
        assert_eq!(kept.settings.size, 13.);
        assert_eq!(kept.revision, own_revision);
        assert_eq!(
            own.get(RECORD).unwrap().unwrap().as_slice(),
            own_raw.as_slice()
        );
        assert!(
            !String::from_utf8(
                own.get(crate::terminal_preferences::RECORD)
                    .unwrap()
                    .unwrap()
                    .to_vec()
            )
            .unwrap()
            .contains("typography")
        );
        // Android never adopts: first use is the documented default, its own
        // record (if any) is untouched and the foreign record is not rewritten.
        let mut android =
            Vault::create(&dir.path().join("android.vault"), b"synthetic-master").unwrap();
        android
            .put(crate::terminal_preferences::RECORD, &legacy)
            .unwrap();
        assert!(!migrate_on(&mut android, Platform::Android).unwrap());
        assert_eq!(load(&android).unwrap().settings, Settings::default());
        assert!(android.get(RECORD).unwrap().is_none());
        assert_eq!(
            android
                .get(crate::terminal_preferences::RECORD)
                .unwrap()
                .unwrap()
                .as_slice(),
            legacy
        );
        let mut android_own =
            Vault::create(&dir.path().join("android-own.vault"), b"synthetic-master").unwrap();
        let first = load(&android_own).unwrap();
        save(
            &mut android_own,
            Proposal {
                vault_scope: first.vault_scope,
                revision: first.revision,
                settings: Settings {
                    size: 12.,
                    ..Settings::default()
                },
            },
        )
        .unwrap();
        android_own
            .put(crate::terminal_preferences::RECORD, &legacy)
            .unwrap();
        let own_raw = android_own.get(RECORD).unwrap().unwrap();
        assert!(!migrate_on(&mut android_own, Platform::Android).unwrap());
        assert_eq!(load(&android_own).unwrap().settings.size, 12.);
        assert_eq!(
            android_own.get(RECORD).unwrap().unwrap().as_slice(),
            own_raw.as_slice()
        );
        // The next terminal-preferences save on Android drops the stale field.
        let source = crate::terminal_preferences::load(&android_own).unwrap();
        crate::terminal_preferences::save(
            &mut android_own,
            &source.vault_scope,
            &source.revision,
            source.value,
        )
        .unwrap();
        assert!(
            !String::from_utf8(
                android_own
                    .get(crate::terminal_preferences::RECORD)
                    .unwrap()
                    .unwrap()
                    .to_vec()
            )
            .unwrap()
            .contains("typography")
        );
        assert_eq!(load(&android_own).unwrap().settings.size, 12.);
        // No legacy field, no preferences record at all: nothing happens.
        let mut fresh =
            Vault::create(&dir.path().join("fresh.vault"), b"synthetic-master").unwrap();
        assert!(!migrate_on(&mut fresh, Platform::Desktop).unwrap());
        assert!(fresh.get(RECORD).unwrap().is_none());
    }
    /// A `config-terminal-preferences-v1` record as an older version wrote
    /// it: the shared geometry still mirrored next to the other preferences.
    fn legacy_record(size: f64, family: &str) -> Vec<u8> {
        let mut raw =
            serde_json::to_value(crate::terminal_preferences::Settings::default()).unwrap();
        raw.as_object_mut().unwrap().insert(
            "typography".into(),
            serde_json::json!({
                "size": size,
                "line_height": 1.6,
                "padding": 3.0,
                "ligatures": true,
                "builtin_family": family
            }),
        );
        serde_json::to_vec(&raw).unwrap()
    }
    fn saved_host(v: &mut Vault) -> String {
        crate::Repository::new(v)
            .save(
                crate::HostRecord::new(
                    "Synthetic typography".into(),
                    "typography.example.test".into(),
                    "tester".into(),
                    crate::AuthMethod::Password,
                ),
                Some(crate::Credential {
                    secret: "synthetic-password".into(),
                    passphrase: None,
                }),
            )
            .unwrap()
            .id
    }
    fn host_proposal(v: &Vault, host_id: &str, settings: Option<Settings>) -> HostProposal {
        let source = load(v).unwrap();
        HostProposal {
            vault_scope: source.vault_scope,
            revision: source.revision,
            host_id: host_id.into(),
            settings,
        }
    }
    #[test]
    fn host_overrides_are_independent_inheritable_and_survive_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("host-font.vault");
        let mut v = Vault::create(&path, b"synthetic-password").unwrap();
        let a = saved_host(&mut v);
        let b = saved_host(&mut v);
        let settings = Settings {
            size: 23.,
            padding: 3.,
            ..Settings::default()
        };
        let proposal = host_proposal(&v, &a, Some(settings.clone()));
        let saved = save_host(&mut v, proposal).unwrap();
        assert_eq!(saved.settings, Settings::default());
        assert_eq!(saved.hosts[&a], settings);
        assert!(!saved.hosts.contains_key(&b));
        let stale = HostProposal {
            vault_scope: saved.vault_scope,
            revision: saved.revision,
            host_id: b.clone(),
            settings: Some(settings.clone()),
        };
        drop(v);
        let mut v = Vault::open(&path, b"synthetic-password").unwrap();
        assert!(save_host(&mut v, stale).is_err());
        assert_eq!(load(&v).unwrap().hosts[&a], settings);
        let proposal = host_proposal(&v, &a, None);
        let inherited = save_host(&mut v, proposal).unwrap();
        assert!(inherited.hosts.is_empty());
        assert!(crate::Repository::new(&mut v).host(&a).unwrap().is_some());
    }
    #[test]
    fn removing_imported_font_resets_all_references_but_preserves_host_geometry() {
        let dir = tempfile::tempdir().unwrap();
        let mut v = Vault::create(&dir.path().join("fonts.vault"), b"synthetic-password").unwrap();
        let a = saved_host(&mut v);
        let b = saved_host(&mut v);
        let original = load(&v).unwrap();
        let source = import(
            &mut v,
            &original.vault_scope,
            &original.revision,
            "synthetic".into(),
            &font(),
        )
        .unwrap();
        let id = source.fonts[0].id.clone();
        let style = Settings {
            kind: "imported".into(),
            family: id.clone(),
            size: 21.,
            line_height: 1.8,
            ligatures: true,
            ..Settings::default()
        };
        for host in [&a, &b] {
            let proposal = host_proposal(&v, host, Some(style.clone()));
            save_host(&mut v, proposal).unwrap();
        }
        let current = load(&v).unwrap();
        let removed = remove(&mut v, &current.vault_scope, &current.revision, &id).unwrap();
        for host in [&a, &b] {
            let s = &removed.hosts[host];
            assert_eq!(s.family, "JetBrainsMono");
            assert_eq!(s.kind, "builtin");
            assert_eq!(s.size, 21.);
            assert_eq!(s.line_height, 1.8);
            assert!(s.ligatures);
        }
        assert_eq!(removed.settings, Settings::default());
    }
    #[test]
    fn invalid_duplicate_or_deleted_host_overrides_never_replace_metadata() {
        let dir = tempfile::tempdir().unwrap();
        let mut v =
            Vault::create(&dir.path().join("invalid.vault"), b"synthetic-password").unwrap();
        let id = saved_host(&mut v);
        let proposal = host_proposal(&v, &id, Some(Settings::default()));
        crate::Repository::new(&mut v)
            .delete(std::slice::from_ref(&id))
            .unwrap();
        assert!(save_host(&mut v, proposal).is_err());
        assert!(v.get(RECORD).unwrap().is_none());
        // serde_json map decoding must not silently accept a duplicate key.
        let settings = serde_json::to_string(&Settings::default()).unwrap();
        let raw = format!(
            r#"{{"version":1,"settings":{settings},"fonts":[],"hosts":{{"{id}":{settings},"{id}":{settings}}}}}"#
        );
        v.put(RECORD, raw.as_bytes()).unwrap();
        assert!(load(&v).is_err());
        assert_eq!(v.get(RECORD).unwrap().unwrap().as_slice(), raw.as_bytes());
    }
    #[test]
    fn bundled_nerd_subset_has_a_valid_sfnt_and_an_explicit_non_default_candidate() {
        let bytes = std::fs::read(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../ui_flutter/assets/fonts/HSPNerdSymbols.ttf"
        ))
        .unwrap();
        validate_font(&bytes).unwrap();
        let manifest: serde_json::Value = serde_json::from_slice(include_bytes!(
            "../../../ui_flutter/assets/fonts/HSPNerdSymbols-MANIFEST.json"
        ))
        .unwrap();
        assert_eq!(hash(&bytes), manifest["subset_sha256"].as_str().unwrap());
        assert_eq!(
            bytes.len() as u64,
            manifest["subset_bytes"].as_u64().unwrap()
        );
        assert_eq!(manifest["glyphs"].as_u64(), Some(1111));
        let settings = Settings {
            family: "JetBrainsMonoNerd".into(),
            ..Settings::default()
        };
        settings.validate().unwrap();
        assert_eq!(Settings::default().family, "JetBrainsMono");
    }
    fn font() -> Vec<u8> {
        std::fs::read(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../ui_flutter/assets/fonts/JetBrainsMono-Regular.ttf"
        ))
        .unwrap()
    }
    #[test]
    fn strict_settings_and_structural_font_boundaries() {
        Settings::default().validate().unwrap();
        for bad in [f64::NAN, f64::INFINITY, 0.0, 37.0] {
            let s = Settings {
                size: bad,
                ..Settings::default()
            };
            assert!(s.validate().is_err());
        }
        let good = font();
        validate_font(&good).unwrap();
        for n in [0, 4, 11, 64, good.len() / 2] {
            assert!(validate_font(&good[..n]).is_err());
        }
        let mut bad = good.clone();
        bad[20..24].copy_from_slice(&u32::MAX.to_be_bytes());
        assert!(validate_font(&bad).is_err());
        let mut bad = good;
        let duplicate: [u8; 4] = bad[12..16].try_into().unwrap();
        bad[28..32].copy_from_slice(&duplicate);
        assert!(validate_font(&bad).is_err());
        assert!(validate_font(b"ttcf\0\0\0\0\0\0\0\0").is_err());
    }
    #[test]
    fn encrypted_import_selection_removal_and_stale_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("typography.vault");
        let mut vault = Vault::create(&path, b"synthetic-typography-password").unwrap();
        let initial = load(&vault).unwrap();
        let bytes = font();
        let imported = import(
            &mut vault,
            &initial.vault_scope,
            &initial.revision,
            "Synthetic mono".into(),
            &bytes,
        )
        .unwrap();
        assert_eq!(imported.settings, Settings::default());
        let id = imported.fonts[0].id.clone();
        assert_eq!(
            font_bytes(&vault, &imported.vault_scope, &imported.revision, &id).unwrap(),
            bytes
        );
        assert!(
            import(
                &mut vault,
                &initial.vault_scope,
                &initial.revision,
                "Stale".into(),
                &bytes
            )
            .is_err()
        );
        let duplicate = import(
            &mut vault,
            &imported.vault_scope,
            &imported.revision,
            "Duplicate".into(),
            &bytes,
        )
        .unwrap();
        assert_eq!(duplicate.fonts.len(), 1);
        assert_eq!(duplicate.revision, imported.revision);
        let mut settings = imported.settings.clone();
        settings.kind = "imported".into();
        settings.family = id.clone();
        settings.ligatures = true;
        let saved = save(
            &mut vault,
            Proposal {
                vault_scope: imported.vault_scope,
                revision: imported.revision,
                settings,
            },
        )
        .unwrap();
        drop(vault);
        let mut vault = Vault::open(&path, b"synthetic-typography-password").unwrap();
        let current = load(&vault).unwrap();
        assert!(current.settings.ligatures);
        assert!(remove(&mut vault, &saved.vault_scope, &saved.revision, &id).is_err());
        let deleted = remove(&mut vault, &current.vault_scope, &current.revision, &id).unwrap();
        assert_eq!(deleted.settings.family, "JetBrainsMono");
        assert!(deleted.settings.ligatures);
        assert!(vault.get(&blob_id(&id)).unwrap().is_none());
        let raw = std::fs::read(path).unwrap();
        assert!(!raw.windows(14).any(|w| w == b"Synthetic mono"));
    }
    #[test]
    fn future_document_and_dangling_family_cannot_be_overwritten() {
        let dir = tempfile::tempdir().unwrap();
        let mut vault =
            Vault::create(&dir.path().join("invalid.vault"), b"synthetic-password").unwrap();
        let source = load(&vault).unwrap();
        let mut settings = source.settings.clone();
        settings.kind = "imported".into();
        settings.family = "a".repeat(64);
        assert!(
            save(
                &mut vault,
                Proposal {
                    vault_scope: source.vault_scope,
                    revision: source.revision,
                    settings
                }
            )
            .is_err()
        );
        let future = br#"{"version":99,"settings":{},"fonts":[]}"#;
        vault.put(RECORD, future).unwrap();
        assert!(load(&vault).is_err());
        assert_eq!(vault.get(RECORD).unwrap().unwrap().as_slice(), future);
    }
    #[test]
    fn blob_failure_rolls_back_index_and_other_connection_rejects_old_proposal() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("atomic.vault");
        let mut vault = Vault::create(&path, b"synthetic-atomic-password").unwrap();
        let before = load(&vault).unwrap();
        let bytes = font();
        let id = hash(&bytes);
        vault.db.execute_batch("CREATE TEMP TRIGGER reject_font BEFORE INSERT ON records WHEN NEW.id LIKE 'device-terminal-font-v1-%' BEGIN SELECT RAISE(FAIL, 'synthetic font failure'); END;").unwrap();
        assert!(
            import(
                &mut vault,
                &before.vault_scope,
                &before.revision,
                "Synthetic".into(),
                &bytes
            )
            .is_err()
        );
        assert!(vault.get(RECORD).unwrap().is_none());
        assert!(vault.get(&blob_id(&id)).unwrap().is_none());
        vault.db.execute_batch("DROP TRIGGER reject_font;").unwrap();
        let mut other = Vault::open(&path, b"synthetic-atomic-password").unwrap();
        let other_source = load(&other).unwrap();
        save(
            &mut other,
            Proposal {
                vault_scope: other_source.vault_scope,
                revision: other_source.revision,
                settings: Settings {
                    size: 18.0,
                    ..Settings::default()
                },
            },
        )
        .unwrap();
        assert!(
            save(
                &mut vault,
                Proposal {
                    vault_scope: before.vault_scope,
                    revision: before.revision,
                    settings: Settings::default()
                }
            )
            .is_err()
        );
        assert_eq!(load(&vault).unwrap().settings.size, 18.0);
    }
}
