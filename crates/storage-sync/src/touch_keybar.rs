//! Device-local Android touch keybar preference: whether the auxiliary key
//! strip hides with the soft keyboard or stays at the bottom of the terminal
//! (the documented default). Versioned JSON with the same record CAS
//! discipline as the other device preferences; never synced, never in
//! backups, no network.
use crate::{RecordChange, StorageError, Vault};
use serde::{Deserialize, Serialize};

const RECORD: &str = "device-touch-keybar-v1";
const MAX_BYTES: usize = 4096;
/// Documented default: the strip stays at the bottom of the terminal. A
/// record stored by an earlier version keeps its own value untouched.
pub const DEFAULT_HIDE_WHEN_KEYBOARD_CLOSED: bool = false;

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error(transparent)]
    Storage(#[from] StorageError),
    #[error("快捷键条偏好版本或字段无效，原记录保留")]
    Format,
    #[error("原配置库记录已改变，未保存快捷键条偏好；请重试")]
    Changed,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Stored {
    version: u32,
    hide_when_keyboard_closed: bool,
}

fn parse(raw: Option<&[u8]>) -> Result<bool, Error> {
    match raw {
        None => Ok(DEFAULT_HIDE_WHEN_KEYBOARD_CLOSED),
        Some(raw) => {
            let value: Stored = serde_json::from_slice(raw).map_err(|_| Error::Format)?;
            if value.version != 1 {
                return Err(Error::Format);
            }
            Ok(value.hide_when_keyboard_closed)
        }
    }
}

/// Absence yields the documented default; a corrupt record is an explicit
/// error instead of a silent fallback.
pub fn load(v: &mut Vault) -> Result<bool, Error> {
    parse(
        v.get_bounded(RECORD, MAX_BYTES)?
            .as_deref()
            .map(Vec::as_slice),
    )
}

pub fn save(v: &mut Vault, hide_when_keyboard_closed: bool) -> Result<bool, Error> {
    let prior = v.get_bounded(RECORD, MAX_BYTES)?;
    parse(prior.as_deref().map(Vec::as_slice))?;
    let bytes = serde_json::to_vec(&Stored {
        version: 1,
        hide_when_keyboard_closed,
    })
    .map_err(|_| Error::Format)?;
    if bytes.len() > MAX_BYTES {
        return Err(Error::Format);
    }
    if !v.apply_checked(
        &[(RECORD, prior.as_deref().map(|b| b.as_slice()))],
        &[RecordChange::Put(RECORD, &bytes)],
    )? {
        return Err(Error::Changed);
    }
    Ok(hide_when_keyboard_closed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keybar_defaults_persists_and_rejects_corrupt_records() {
        let root = tempfile::tempdir().unwrap();
        let mut v = Vault::create(&root.path().join("keybar.vault"), b"synthetic-master").unwrap();
        // Documented default: the strip stays (the hiding is off). A record
        // stored by an earlier version keeps the value it has.
        assert!(!load(&mut v).unwrap(), "documented default");
        assert!(save(&mut v, true).unwrap());
        assert!(load(&mut v).unwrap());
        assert!(!save(&mut v, false).unwrap());
        assert!(!load(&mut v).unwrap());
        let raw = v.get_bounded(RECORD, MAX_BYTES).unwrap().unwrap();
        assert_eq!(
            std::str::from_utf8(raw.as_slice()).unwrap(),
            "{\"version\":1,\"hide_when_keyboard_closed\":false}"
        );
        for corrupt in [
            "{\"version\":2,\"hide_when_keyboard_closed\":false}",
            "{\"version\":1,\"hide_when_keyboard_closed\":1}",
            "{\"version\":1,\"hide_when_keyboard_closed\":true,\"extra\":1}",
            "not json",
        ] {
            v.put(RECORD, corrupt.as_bytes()).unwrap();
            assert!(matches!(load(&mut v), Err(Error::Format)), "{corrupt}");
            assert!(
                matches!(save(&mut v, false), Err(Error::Format)),
                "{corrupt}"
            );
        }
    }
}
