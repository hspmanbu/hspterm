//! Unprotected (plaintext) configuration export for the one case the
//! encrypted envelope cannot help: the master password is gone. The body is
//! the same allowlisted Records stream as the encrypted backup, without
//! Argon2/AEAD: a versioned header, the body, and a SHA-256 integrity
//! trailer. The trailer detects corruption and truncation, not tampering —
//! anyone who can edit the file can recompute it, and every credential in
//! the file is readable by anyone who holds it. Only an explicit user action
//! may write one; the UI must say exactly what that means.
//! Quick commands are never written here: their command bodies are part of
//! the encrypted backup only, so [`Snapshot::write_plaintext`] strips that
//! record and [`summary`] reports it as absent.
use super::*;
use sha2::{Digest, Sha256};

const MAGIC: &[u8; 8] = b"HSPPBK01";
const DIGEST: usize = 32;
/// Header plus trailer; the body keeps the shared MAX_PLAIN budget.
const OVERHEAD: u64 = MAGIC.len() as u64 + DIGEST as u64;

/// What a plaintext backup would restore. Counts only; never a host name,
/// address, credential or history body.
#[derive(serde::Serialize)]
pub struct PlaintextSummary {
    pub hosts: usize,
    pub groups: usize,
    /// Hosts authenticating with a saved private key.
    pub private_keys: usize,
    /// Hosts authenticating with a saved password.
    pub passwords: usize,
    pub trust: usize,
    pub bookmarks: bool,
    pub history: bool,
    pub fonts: usize,
    /// Cloud-sync targets are device-bound and are part of no backup format.
    pub sync_settings: bool,
    /// Quick commands are in the encrypted backup only: a plaintext export
    /// never carries them, so this is always false for a plaintext file (the
    /// UI states it next to `sync_settings`). False means "not in this
    /// file", not "none configured": the restore preview never pre-selects
    /// the unit for the backup side in either mode (also not in replace
    /// mode, which otherwise pre-selects every unit the file lacks for
    /// removal), so applying the default selection leaves the device's own
    /// entries exactly as they are. Only an explicit check of the unit
    /// removes them.
    pub quick_commands: bool,
}

pub fn summary(snapshot: &Snapshot) -> Result<PlaintextSummary> {
    let catalog: Catalog = decode(slice(
        snapshot.records.get(CATALOG).ok_or(BackupError::Invalid)?,
    ))?;
    let mut private_keys = 0usize;
    for id in &catalog.hosts {
        let host: HostRecord =
            decode(slice(snapshot.records.get(id).ok_or(BackupError::Invalid)?))?;
        if host.auth == crate::AuthMethod::PrivateKey {
            private_keys += 1;
        }
    }
    Ok(PlaintextSummary {
        hosts: catalog.hosts.len(),
        groups: catalog.groups.len(),
        passwords: catalog.hosts.len() - private_keys,
        private_keys,
        trust: snapshot.records.keys().filter(|id| trust_key(id)).count(),
        bookmarks: snapshot.records.contains_key("sftp-bookmarks-v1"),
        history: snapshot.records.contains_key(HISTORY),
        fonts: snapshot.records.keys().filter(|id| font_key(id)).count(),
        sync_settings: false,
        quick_commands: snapshot.records.contains_key(QUICK_COMMANDS),
    })
}

struct HashingWriter<W: Write> {
    inner: W,
    hasher: Sha256,
}
impl<W: Write> Write for HashingWriter<W> {
    fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
        let n = self.inner.write(data)?;
        self.hasher.update(&data[..n]);
        Ok(n)
    }
    fn flush(&mut self) -> std::io::Result<()> {
        self.inner.flush()
    }
}
struct HashingReader<R: Read> {
    inner: R,
    hasher: Sha256,
}
impl<R: Read> Read for HashingReader<R> {
    fn read(&mut self, out: &mut [u8]) -> std::io::Result<usize> {
        let n = self.inner.read(out)?;
        self.hasher.update(&out[..n]);
        Ok(n)
    }
}
fn digest(hasher: &Sha256) -> [u8; DIGEST] {
    hasher.clone().finalize().into()
}

impl Snapshot {
    /// Same staging/no-clobber publication discipline as the encrypted
    /// export, so a failed write never leaves a half file at the chosen path.
    /// Quick commands (button text and command bodies) are removed first:
    /// they travel in the encrypted backup only. The caller's revision check
    /// still covers the complete capture; the stripped body is validated
    /// again before anything reaches the file.
    pub fn write_plaintext(&self, path: &Path) -> Result<()> {
        let mut body = self.clone();
        body.records.remove(QUICK_COMMANDS);
        body.validate()?;
        let parent = path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        let mut staging = tempfile::Builder::new()
            .prefix(".hspterm-plain-backup-")
            .tempfile_in(parent)?;
        {
            let mut writer = HashingWriter {
                inner: staging.as_file_mut(),
                hasher: Sha256::new(),
            };
            writer.write_all(MAGIC)?;
            body.write(&mut writer)?;
            let digest = digest(&writer.hasher);
            writer.inner.write_all(&digest)?;
            writer.inner.flush()?;
        }
        staging.as_file().sync_all()?;
        let file = staging.persist_noclobber(path).map_err(|e| e.error)?;
        file.sync_all().map_err(|_| BackupError::Published)?;
        #[cfg(unix)]
        File::open(parent)
            .and_then(|f| f.sync_all())
            .map_err(|_| BackupError::Published)?;
        Ok(())
    }
    pub fn read_plaintext(path: &Path) -> Result<Self> {
        let mut options = std::fs::OpenOptions::new();
        options.read(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.custom_flags(
                (rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK).bits() as i32,
            );
        }
        let file = options.open(path)?;
        let metadata = file.metadata()?;
        if !metadata.is_file() {
            return Err(BackupError::Capacity);
        }
        let length = metadata.len();
        if length > crypto::MAX_PLAIN as u64 + OVERHEAD {
            return Err(BackupError::Capacity);
        }
        if length < OVERHEAD {
            return Err(BackupError::Invalid);
        }
        let body = length - OVERHEAD;
        let mut reader = HashingReader {
            inner: file.take(length),
            hasher: Sha256::new(),
        };
        let mut header = [0u8; 8];
        reader.read_exact(&mut header)?;
        if &header != MAGIC {
            return Err(BackupError::Invalid);
        }
        // The body reader ends exactly where the trailer begins, so the
        // shared parser's own trailing-byte check stays effective.
        let value = Self::read(&mut (&mut reader).take(body))?;
        let expected = digest(&reader.hasher);
        let mut stored = [0u8; DIGEST];
        reader.read_exact(&mut stored)?;
        if stored != expected {
            return Err(BackupError::Invalid);
        }
        let mut extra = [0u8; 1];
        if reader.read(&mut extra)? != 0 {
            return Err(BackupError::Invalid);
        }
        Ok(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{AuthMethod, Credential, HostRecord};

    fn fixture(name: &str) -> (tempfile::TempDir, Vault, Snapshot) {
        let dir = tempfile::tempdir().unwrap();
        let mut v = Vault::create(&dir.path().join("config.vault"), b"synthetic-master").unwrap();
        Repository::new(&mut v)
            .save(
                HostRecord::new(
                    name.into(),
                    "plain.example.test".into(),
                    "fixture".into(),
                    AuthMethod::PrivateKey,
                ),
                Some(Credential {
                    secret: format!("synthetic-{name}-private-key"),
                    passphrase: None,
                }),
            )
            .unwrap();
        v.put(
            "trust-0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            b"SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        )
        .unwrap();
        let snapshot = Snapshot::capture(&v).unwrap();
        (dir, v, snapshot)
    }

    #[test]
    fn plaintext_roundtrip_exposes_credentials_and_restores_into_a_new_vault() {
        let (dir, source, snapshot) = fixture("roundtrip");
        let path = dir.path().join("plain.hspplain");
        snapshot.write_plaintext(&path).unwrap();
        let bytes = std::fs::read(&path).unwrap();
        assert_eq!(&bytes[..8], b"HSPPBK01");
        // This is the point of the format: readable without any password.
        assert!(
            bytes
                .windows(b"synthetic-roundtrip-private-key".len())
                .any(|w| w == b"synthetic-roundtrip-private-key")
        );
        assert!(
            bytes
                .windows(b"plain.example.test".len())
                .any(|w| w == b"plain.example.test")
        );
        // Never overwrites an existing file.
        assert!(snapshot.write_plaintext(&path).is_err());
        assert_eq!(std::fs::read(&path).unwrap(), bytes);
        let loaded = Snapshot::read_plaintext(&path).unwrap();
        assert_eq!(loaded.revision(&source), snapshot.revision(&source));
        let info = summary(&loaded).unwrap();
        assert_eq!(info.hosts, 1);
        assert_eq!(info.private_keys, 1);
        assert_eq!(info.passwords, 0);
        assert_eq!(info.trust, 1);
        assert!(!info.sync_settings);
        // Restore everything into a fresh vault (the "after reset" scenario).
        let mut fresh =
            Vault::create(&dir.path().join("fresh.vault"), b"synthetic-new-master").unwrap();
        let current = Snapshot::capture(&fresh).unwrap();
        let scope = fresh.instance_id().to_owned();
        let revision = current.revision(&fresh);
        let selection: Vec<String> = preview(&fresh, &loaded, "replace")
            .unwrap()
            .items
            .into_iter()
            .filter(|i| i.default_incoming)
            .map(|i| i.id)
            .collect();
        let plan = prepare_restore(&fresh, &loaded, &scope, &revision, &selection).unwrap();
        assert_eq!(plan.changed_hosts.len(), 1);
        plan.commit(&mut fresh).unwrap();
        let after = Snapshot::capture(&fresh).unwrap();
        assert_eq!(after.records.len(), snapshot.records.len());
        let host_id = after
            .records
            .keys()
            .find(|k| valid_id(k, "host"))
            .cloned()
            .unwrap();
        let host: HostRecord = decode(slice(&after.records[&host_id])).unwrap();
        assert_eq!(host.address, "plain.example.test");
        // Credentials are re-encrypted under the new master password with a
        // fresh independent ID, not carried over verbatim from the file.
        let stored = Repository::new(&mut fresh).credential(&host_id).unwrap();
        assert_eq!(
            stored.as_ref().map(|c| c.secret.as_str()),
            Some("synthetic-roundtrip-private-key")
        );
        let persisted: Credential = decode(slice(
            &after.records[host.credential_id.as_deref().unwrap()],
        ))
        .unwrap();
        assert_eq!(persisted.secret, stored.unwrap().secret);
    }

    #[test]
    fn plaintext_tamper_truncation_and_foreign_files_fail_loud() {
        let (dir, _v, snapshot) = fixture("tamper");
        let path = dir.path().join("plain.hspplain");
        snapshot.write_plaintext(&path).unwrap();
        let good = std::fs::read(&path).unwrap();
        let variants: Vec<(&'static str, Vec<u8>)> = vec![
            ("bit flip in body", {
                let mut b = good.clone();
                let mid = b.len() / 2;
                b[mid] ^= 1;
                b
            }),
            ("bit flip in header", {
                let mut b = good.clone();
                b[4] ^= 1;
                b
            }),
            ("truncated body", good[..good.len() - 40].to_vec()),
            ("missing trailer", good[..good.len() - 32].to_vec()),
            ("truncated to a few bytes", good[..5].to_vec()),
            ("empty", Vec::new()),
            ("encrypted envelope offered as plaintext", {
                let mut b = good.clone();
                b[..8].copy_from_slice(b"HSPBKP01");
                b
            }),
            ("trailing garbage", {
                let mut b = good.clone();
                b.push(0);
                b
            }),
            ("trailer replaced", {
                let mut b = good.clone();
                let n = b.len();
                b[n - 1] ^= 0x80;
                b
            }),
        ];
        for (name, bytes) in variants {
            let bad = dir.path().join("bad.hspplain");
            std::fs::write(&bad, &bytes).unwrap();
            assert!(Snapshot::read_plaintext(&bad).is_err(), "{name} must fail");
        }
        let dir_only = dir.path().join("directory.hspplain");
        std::fs::create_dir(&dir_only).unwrap();
        assert!(matches!(
            Snapshot::read_plaintext(&dir_only),
            Err(BackupError::Capacity)
        ));
        // An oversized file is refused before any allocation follows its length.
        let big = dir.path().join("big.hspplain");
        let file = std::fs::File::create(&big).unwrap();
        file.set_len(crypto::MAX_PLAIN as u64 + OVERHEAD + 1)
            .unwrap();
        assert!(matches!(
            Snapshot::read_plaintext(&big),
            Err(BackupError::Capacity)
        ));
    }

    #[test]
    fn plaintext_summary_counts_keys_groups_and_never_sync_settings() {
        let (_dir, mut v, _s) = fixture("counts");
        Repository::new(&mut v)
            .save(
                HostRecord::new(
                    "password-host".into(),
                    "pw.example.test".into(),
                    "fixture".into(),
                    AuthMethod::Password,
                ),
                Some(Credential {
                    secret: "synthetic-password".into(),
                    passphrase: None,
                }),
            )
            .unwrap();
        let snapshot = Snapshot::capture(&v).unwrap();
        let info = summary(&snapshot).unwrap();
        assert_eq!(info.hosts, 2);
        assert_eq!(info.private_keys, 1);
        assert_eq!(info.passwords, 1);
        assert_eq!(info.groups, 1);
        assert!(!info.history);
        assert!(!info.bookmarks);
        assert!(!info.sync_settings);
        assert!(!info.quick_commands);
        let json = serde_json::to_string(&info).unwrap();
        assert!(!json.contains("example.test") && !json.contains("synthetic-"));
    }

    /// Quick commands are button text plus command bodies. They belong to the
    /// encrypted backup only: the plaintext file carries neither the record
    /// nor any of its text (not even a tombstone), its summary says so next
    /// to the sync-settings note, and restoring it never creates the record.
    #[test]
    fn plaintext_export_never_carries_quick_commands_while_the_encrypted_backup_does() {
        let (dir, mut v, _) = fixture("quick-commands");
        let entry = |id: &str, sort_order: u32| crate::quick_commands::QuickCommand {
            id: id.into(),
            name: format!("按钮 {id}"),
            command: "printf private-quick-command-body".into(),
            group_name: "监控".into(),
            host_id: None,
            send_enter: true,
            sort_order,
            updated_at: 0,
        };
        let mut repo = crate::quick_commands::QuickCommandRepository::new(&mut v);
        repo.upsert(entry("qc-keep", 1)).unwrap();
        repo.upsert(entry("qc-gone", 0)).unwrap();
        repo.delete("qc-gone").unwrap();
        let snapshot = Snapshot::capture(&v).unwrap();
        assert!(snapshot.records.contains_key(QUICK_COMMANDS));
        assert!(summary(&snapshot).unwrap().quick_commands);
        let plain = dir.path().join("plain.hspplain");
        snapshot.write_plaintext(&plain).unwrap();
        let bytes = std::fs::read(&plain).unwrap();
        for needle in [
            &b"private-quick-command-body"[..],
            b"quick-commands-v1",
            b"deleted_at",
            b"qc-keep",
            b"\xe7\x9b\x91\xe6\x8e\xa7",
        ] {
            assert!(
                !bytes.windows(needle.len()).any(|w| w == needle),
                "{needle:?} must not be in a plaintext backup"
            );
        }
        let loaded = Snapshot::read_plaintext(&plain).unwrap();
        assert!(!loaded.records.contains_key(QUICK_COMMANDS));
        let info = summary(&loaded).unwrap();
        assert!(!info.quick_commands);
        assert!(!info.sync_settings);
        let json = serde_json::to_string(&info).unwrap();
        assert!(json.contains("\"sync_settings\":false"));
        assert!(json.contains("\"quick_commands\":false"));
        assert!(!json.contains("private-quick-command-body"));
        // Restoring the plaintext file leaves the device's own entries alone
        // and creates none on a device without any.
        let mut fresh = Vault::create(
            &dir.path().join("fresh-plain.vault"),
            b"synthetic-new-master",
        )
        .unwrap();
        let current = Snapshot::capture(&fresh).unwrap();
        let selection: Vec<String> = preview(&fresh, &loaded, "replace")
            .unwrap()
            .items
            .into_iter()
            .filter(|i| i.default_incoming)
            .map(|i| i.id)
            .collect();
        assert!(!selection.contains(&QUICK_COMMANDS.to_owned()));
        prepare_restore(
            &fresh,
            &loaded,
            fresh.instance_id(),
            &current.revision(&fresh),
            &selection,
        )
        .unwrap()
        .commit(&mut fresh)
        .unwrap();
        assert!(fresh.get(QUICK_COMMANDS).unwrap().is_none());
        assert!(
            crate::quick_commands::QuickCommandRepository::new(&mut fresh)
                .list()
                .unwrap()
                .is_empty()
        );
        // The encrypted file carries the record byte for byte.
        let encrypted = dir.path().join("complete.hspbackup");
        snapshot
            .write_encrypted(&encrypted, b"synthetic-backup-password")
            .unwrap();
        let loaded = Snapshot::read_encrypted(&encrypted, b"synthetic-backup-password").unwrap();
        assert_eq!(snapshot.revision(&v), loaded.revision(&v));
        assert_eq!(
            loaded.records[QUICK_COMMANDS].as_slice(),
            snapshot.records[QUICK_COMMANDS].as_slice()
        );
        let bytes = std::fs::read(&encrypted).unwrap();
        assert!(!bytes.windows(19).any(|w| w == b"quick-commands-v1"));
    }

    /// A device that already has quick commands and previews a plaintext file
    /// sees the unit as local-only through the ordinary category rule: present
    /// locally, absent from the file, counted by live entries only. Neither
    /// mode pre-selects it (replace otherwise pre-selects every unit the file
    /// lacks for removal), and an apply that keeps the local side leaves the
    /// entries exactly as they were.
    #[test]
    fn plaintext_preview_lists_local_quick_commands_as_local_only() {
        let (dir, mut v, _) = fixture("local-only");
        crate::quick_commands::QuickCommandRepository::new(&mut v)
            .upsert(crate::quick_commands::QuickCommand {
                id: "qc-local".into(),
                name: "本机按钮".into(),
                command: "printf local-only-body".into(),
                group_name: "监控".into(),
                host_id: None,
                send_enter: true,
                sort_order: 0,
                updated_at: 0,
            })
            .unwrap();
        let snapshot = Snapshot::capture(&v).unwrap();
        let plain = dir.path().join("plain.hspplain");
        snapshot.write_plaintext(&plain).unwrap();
        let loaded = Snapshot::read_plaintext(&plain).unwrap();
        for mode in ["merge", "replace"] {
            let p = preview(&v, &loaded, mode).unwrap();
            let item = p.items.iter().find(|i| i.id == QUICK_COMMANDS).unwrap();
            assert_eq!(item.state, "local_only", "{mode}");
            assert!(item.local_present && !item.incoming_present);
            assert!(item.incoming_summary.is_none());
            assert!(
                !item.default_incoming,
                "{mode} must not pre-select the unit the file lacks"
            );
            let summary = item.local_summary.as_deref().unwrap();
            assert!(summary.starts_with("快捷命令 1 条"), "{summary}");
            assert!(
                !serde_json::to_string(&p)
                    .unwrap()
                    .contains("local-only-body")
            );
        }
        let merge = preview(&v, &loaded, "merge").unwrap();
        let item = merge.items.iter().find(|i| i.id == QUICK_COMMANDS).unwrap();
        assert!(!item.default_incoming, "merge keeps the local entries");
        let selection: Vec<String> = merge
            .items
            .iter()
            .filter(|i| i.default_incoming)
            .map(|i| i.id.clone())
            .collect();
        assert!(!selection.contains(&QUICK_COMMANDS.to_owned()));
        prepare_restore(&v, &loaded, &merge.vault_scope, &merge.revision, &selection)
            .unwrap()
            .commit(&mut v)
            .unwrap();
        let after = crate::quick_commands::QuickCommandRepository::new(&mut v)
            .list()
            .unwrap();
        assert_eq!(after.len(), 1);
        assert_eq!(after[0].id, "qc-local");
        assert_eq!(after[0].command, "printf local-only-body");
    }

    /// Replace mode pre-selects the backup side of every unit, which for a
    /// unit the file does not carry means "remove it from this device". Quick
    /// commands are the unit a plaintext file never has, so a device with its
    /// own entries must not find them checked for deletion by default: the
    /// default selection of either mode leaves the record byte for byte, and
    /// only an explicit check of the unit removes the local entries.
    #[test]
    fn plaintext_replace_never_preselects_local_quick_commands_for_removal() {
        let (dir, mut v, _) = fixture("replace-keeps");
        let entry = |id: &str, sort_order: u32| crate::quick_commands::QuickCommand {
            id: id.into(),
            name: format!("按钮 {id}"),
            command: format!("printf {id}-body"),
            group_name: "监控".into(),
            host_id: None,
            send_enter: true,
            sort_order,
            updated_at: 0,
        };
        crate::quick_commands::QuickCommandRepository::new(&mut v)
            .upsert(entry("qc-first", 0))
            .unwrap();
        crate::quick_commands::QuickCommandRepository::new(&mut v)
            .upsert(entry("qc-second", 1))
            .unwrap();
        let before = v.get(QUICK_COMMANDS).unwrap().unwrap();
        let snapshot = Snapshot::capture(&v).unwrap();
        let plain = dir.path().join("plain.hspplain");
        snapshot.write_plaintext(&plain).unwrap();
        let loaded = Snapshot::read_plaintext(&plain).unwrap();
        assert!(!loaded.records.contains_key(QUICK_COMMANDS));
        let defaults = |p: &Preview| -> Vec<String> {
            p.items
                .iter()
                .filter(|i| i.default_incoming)
                .map(|i| i.id.clone())
                .collect()
        };
        for mode in ["merge", "replace"] {
            let p = preview(&v, &loaded, mode).unwrap();
            let item = p.items.iter().find(|i| i.id == QUICK_COMMANDS).unwrap();
            assert_eq!(item.state, "local_only", "{mode}");
            assert!(
                !item.default_incoming,
                "{mode} must not pre-select the unit the file lacks"
            );
            assert!(!defaults(&p).contains(&QUICK_COMMANDS.to_owned()), "{mode}");
        }
        // Every other unit still follows replace: pre-selected for the backup
        // side, equal or not. Only the quick-command unit is left to the user.
        let p = preview(&v, &loaded, "replace").unwrap();
        for item in &p.items {
            assert_eq!(
                item.default_incoming,
                item.id != QUICK_COMMANDS,
                "{}",
                item.id
            );
        }
        prepare_restore(&v, &loaded, &p.vault_scope, &p.revision, &defaults(&p))
            .unwrap()
            .commit(&mut v)
            .unwrap();
        let after = v.get(QUICK_COMMANDS).unwrap().unwrap();
        assert_eq!(after.as_slice(), before.as_slice(), "record byte for byte");
        let list = crate::quick_commands::QuickCommandRepository::new(&mut v)
            .list()
            .unwrap();
        assert_eq!(
            list.iter().map(|e| e.id.as_str()).collect::<Vec<_>>(),
            ["qc-first", "qc-second"]
        );
        // Checking the unit is the explicit way to delete the local entries.
        let p = preview(&v, &loaded, "replace").unwrap();
        let mut selection = defaults(&p);
        assert!(!selection.contains(&QUICK_COMMANDS.to_owned()));
        selection.push(QUICK_COMMANDS.to_owned());
        prepare_restore(&v, &loaded, &p.vault_scope, &p.revision, &selection)
            .unwrap()
            .commit(&mut v)
            .unwrap();
        assert!(v.get(QUICK_COMMANDS).unwrap().is_none());
        assert!(
            crate::quick_commands::QuickCommandRepository::new(&mut v)
                .list()
                .unwrap()
                .is_empty()
        );
    }
}
