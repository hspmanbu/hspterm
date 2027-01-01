//! Independent wire domain. A backup file cannot be submitted as cloud data.
//! All lengths/version/collection are checked before the fixed Argon2id cost.
//! Every rejection names its check (`envelope.aead` for a password the key
//! cannot verify, `envelope.header` for another dataset's identifier, ...):
//! the run log of a failed read then tells a wrong password from a wrong
//! target and from damage, instead of one blanket "password or data version".
use super::*;
use aes_gcm::{
    KeyInit, Nonce,
    aead::{Aead, Payload},
};
use rand::{RngCore, rngs::OsRng};

const MAGIC: &[u8; 8] = b"HSPSYN01";
const HEADER: usize = 76; // magic, random salt16, nonce12, collection32, length8
pub(super) fn seal(plain: &[u8], password: &[u8], collection: &str) -> Result<Vec<u8>> {
    if plain.len() > MAX_PLAIN {
        return Err(SyncError::Capacity);
    }
    if !opaque(collection) {
        return Err(invalid("envelope.seal_collection"));
    }
    if password.is_empty() || password.len() > 4096 {
        return Err(invalid("envelope.password"));
    }
    let mut header = [0; HEADER];
    header[..8].copy_from_slice(MAGIC);
    OsRng.fill_bytes(&mut header[8..36]);
    header[36..68].copy_from_slice(collection.as_bytes());
    header[68..].copy_from_slice(&(plain.len() as u64 + 16).to_be_bytes());
    let key = crate::derive(password, &header[8..24]).map_err(|_| invalid("envelope.derive"))?;
    let cipher =
        crate::VaultCipher::new_from_slice(key.as_ref()).map_err(|_| invalid("envelope.cipher"))?;
    let encrypted = cipher
        .encrypt(
            Nonce::from_slice(&header[24..36]),
            Payload {
                msg: plain,
                aad: &header,
            },
        )
        .map_err(|_| invalid("envelope.aead"))?;
    let mut output = Vec::with_capacity(HEADER + encrypted.len());
    output.extend_from_slice(&header);
    output.extend_from_slice(&encrypted);
    Ok(output)
}
/// Decrypt accepting the object's OWN header collection instead of a locally
/// expected one. A success proves the sync password (the only secret input to
/// the AEAD key, with the full header as AAD) matches the device that created
/// the dataset, and yields the header's collection identifier: the dataset was
/// written under a different (e.g. pre-derivation, manual) collection. A
/// failure keeps meaning the password itself is wrong.
pub(super) fn open_legacy(bytes: &[u8], password: &[u8]) -> Result<(Zeroizing<Vec<u8>>, String)> {
    if bytes.len() > HEADER + MAX_PLAIN + 16 {
        return Err(SyncError::Capacity);
    }
    if bytes.len() < HEADER + 16 {
        // Empty or shorter than one sealed block: an unfinished write, a
        // truncated object or a server's error page in place of the object.
        // Not "over capacity", and not a password problem.
        return Err(invalid("envelope.short"));
    }
    let header = &bytes[..HEADER];
    let stored = std::str::from_utf8(&header[36..68]).map_err(|_| invalid("envelope.header"))?;
    if !super::opaque(stored) {
        return Err(invalid("envelope.header"));
    }
    if password.is_empty() || password.len() > 4096 {
        return Err(invalid("envelope.password"));
    }
    let plain = decrypt_with_header(bytes, header, password)?;
    Ok((plain, stored.to_owned()))
}
fn decrypt_with_header(bytes: &[u8], header: &[u8], password: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    if &header[..8] != MAGIC
        || u64::from_be_bytes(
            header[68..76]
                .try_into()
                .map_err(|_| invalid("envelope.shape"))?,
        ) != (bytes.len() - HEADER) as u64
    {
        return Err(invalid("envelope.shape"));
    }
    let key = crate::derive(password, &header[8..24]).map_err(|_| invalid("envelope.derive"))?;
    let cipher =
        crate::VaultCipher::new_from_slice(key.as_ref()).map_err(|_| invalid("envelope.cipher"))?;
    cipher
        .decrypt(
            Nonce::from_slice(&header[24..36]),
            Payload {
                msg: &bytes[HEADER..],
                aad: header,
            },
        )
        .map(Zeroizing::new)
        .map_err(|_| invalid("envelope.aead"))
}
/// The plaintext collection identifier of a stored cloud object, without any
/// key derivation. Lets the driver distinguish a legacy-identifier dataset
/// (and prove prior ownership of that identifier) before the exchange runs.
pub fn header_collection(bytes: &[u8]) -> Option<String> {
    if bytes.len() < HEADER + 16 {
        return None;
    }
    let stored = std::str::from_utf8(&bytes[36..68]).ok()?;
    super::opaque(stored).then(|| stored.to_owned())
}
pub(super) fn open(bytes: &[u8], password: &[u8], collection: &str) -> Result<Zeroizing<Vec<u8>>> {
    if bytes.len() > HEADER + MAX_PLAIN + 16 {
        return Err(SyncError::Capacity);
    }
    if bytes.len() < HEADER + 16 {
        // Empty or shorter than one sealed block: an unfinished write, a
        // truncated object or a server's error page in place of the object.
        // Not "over capacity", and not a password problem.
        return Err(invalid("envelope.short"));
    }
    let header = &bytes[..HEADER];
    if !opaque(collection) {
        return Err(invalid("envelope.collection"));
    }
    if password.is_empty() || password.len() > 4096 {
        return Err(invalid("envelope.password"));
    }
    if &header[..8] != MAGIC || &header[36..68] != collection.as_bytes() {
        // Not this dataset's object (or not an object at all): the stored
        // header names another collection. The exchange's legacy read tells
        // a same-password legacy dataset apart right after this.
        return Err(invalid("envelope.header"));
    }
    decrypt_with_header(bytes, header, password)
}
