//! Device-local last directory chosen for a terminal-history export.
//! Convenience only: never synced, never backed up, and never proof that the
//! directory still exists. The path is stored verbatim for the local platform;
//! no remote (POSIX) semantics are attached to it.
use crate::{RecordChange, StorageError, Vault};
use serde::{Deserialize, Serialize};

const RECORD: &str = "device-export-last-dir-v1";
const MAX_BYTES: usize = 4096;
const MAX_PATH_BYTES: usize = 4096;

#[derive(Debug, thiserror::Error)]
pub enum ExportLastDirError {
    #[error(transparent)]
    Storage(#[from] StorageError),
    #[error("导出目录记录版本不受支持或格式损坏，原记录保留")]
    Format,
    #[error("原配置库记录已改变，未保存导出目录；请重试")]
    Changed,
}
type Result<T> = std::result::Result<T, ExportLastDirError>;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Stored {
    version: u32,
    directory: Option<String>,
}

/// Local platform paths only: non-empty, no control characters (NUL, CRLF
/// injection into other tools), bounded length.
fn valid(directory: &str) -> bool {
    !directory.is_empty()
        && directory.len() <= MAX_PATH_BYTES
        && !directory.chars().any(char::is_control)
}

fn parse(raw: Option<&[u8]>) -> Result<Option<String>> {
    let Some(raw) = raw else {
        return Ok(None);
    };
    let value: Stored = serde_json::from_slice(raw).map_err(|_| ExportLastDirError::Format)?;
    if value.version != 1 {
        return Err(ExportLastDirError::Format);
    }
    match value.directory {
        None => Ok(None),
        Some(directory) if valid(&directory) => Ok(Some(directory)),
        // A foreign or corrupt entry is an explicit error instead of a silent
        // default that could quietly reset the remembered location.
        Some(_) => Err(ExportLastDirError::Format),
    }
}

/// Absence yields None; the caller falls back to the application directory.
/// Reading never touches the filesystem or proves the path still exists.
pub fn load(v: &mut Vault) -> Result<Option<String>> {
    parse(
        v.get_bounded(RECORD, MAX_BYTES)?
            .as_deref()
            .map(Vec::as_slice),
    )
}

/// Remember the directory of the last successful export pick. Atomic record
/// replacement with the same CAS discipline as the other device preferences;
/// an unreadable record is never silently overwritten.
pub fn save(v: &mut Vault, directory: &str) -> Result<()> {
    if !valid(directory) {
        return Err(ExportLastDirError::Format);
    }
    let prior = v.get_bounded(RECORD, MAX_BYTES)?;
    parse(prior.as_deref().map(Vec::as_slice))?;
    let bytes = serde_json::to_vec(&Stored {
        version: 1,
        directory: Some(directory.to_owned()),
    })
    .map_err(|_| ExportLastDirError::Format)?;
    if bytes.len() > MAX_BYTES {
        return Err(ExportLastDirError::Format);
    }
    if !v.apply_checked(
        &[(RECORD, prior.as_deref().map(Vec::as_slice))],
        &[RecordChange::Put(RECORD, &bytes)],
    )? {
        return Err(ExportLastDirError::Changed);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn vault(dir: &tempfile::TempDir) -> Vault {
        Vault::create(
            &dir.path().join("export-dir.vault"),
            b"synthetic-export-dir-master",
        )
        .unwrap()
    }

    #[test]
    fn absence_is_none_and_roundtrips_after_every_save() {
        let dir = tempfile::tempdir().unwrap();
        let mut v = vault(&dir);
        assert_eq!(load(&mut v).unwrap(), None);
        save(&mut v, "C:\\Users\\fixture\\Exports").unwrap();
        assert_eq!(
            load(&mut v).unwrap().as_deref(),
            Some("C:\\Users\\fixture\\Exports")
        );
        save(&mut v, "/home/fixture/exports").unwrap();
        assert_eq!(
            load(&mut v).unwrap().as_deref(),
            Some("/home/fixture/exports")
        );
    }

    #[test]
    fn invalid_directories_and_corrupt_records_are_rejected_without_overwrite() {
        let dir = tempfile::tempdir().unwrap();
        let mut v = vault(&dir);
        save(&mut v, "/tmp").unwrap();
        let original = v.get_bounded(RECORD, MAX_BYTES).unwrap().unwrap();
        for bad in [
            "",
            "/with\0nul",
            "/with\nnewline",
            &"x".repeat(MAX_PATH_BYTES + 1),
        ] {
            assert!(save(&mut v, bad).is_err(), "{bad:?}");
        }
        assert_eq!(
            v.get_bounded(RECORD, MAX_BYTES)
                .unwrap()
                .unwrap()
                .as_slice(),
            original.as_slice()
        );
        for raw in [
            br#"{"version":2,"directory":"/tmp"}"#.as_slice(),
            br#"{"version":1,"directory":"/with\nnewline"}"#,
            br#"{"version":1,"directory":"","extra":true}"#,
        ] {
            v.put(RECORD, raw).unwrap();
            assert!(matches!(load(&mut v), Err(ExportLastDirError::Format)));
            assert!(save(&mut v, "/tmp").is_err());
            assert_eq!(v.get(RECORD).unwrap().unwrap().as_slice(), raw);
        }
    }

    #[test]
    fn record_stays_encrypted_and_absent_field_is_not_rewritten_by_reads() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("encrypted.vault");
        let mut v = Vault::create(&path, b"synthetic-export-dir-master").unwrap();
        save(&mut v, "/private/fixture/export").unwrap();
        drop(v);
        let raw = std::fs::read(&path).unwrap();
        assert!(
            !raw.windows(b"/private/fixture/export".len())
                .any(|w| w == b"/private/fixture/export")
        );
        let mut reopened = Vault::open(&path, b"synthetic-export-dir-master").unwrap();
        assert_eq!(
            load(&mut reopened).unwrap().as_deref(),
            Some("/private/fixture/export")
        );
        let cleared = serde_json::to_vec(&Stored {
            version: 1,
            directory: None,
        })
        .unwrap();
        reopened.put(RECORD, &cleared).unwrap();
        assert_eq!(load(&mut reopened).unwrap(), None);
    }
}
