//! Local SSH key operations; no subprocess, connection or secret diagnostics.
use crate::SshError;
use russh::keys::{Algorithm, HashAlg, PrivateKey, ssh_key::LineEnding};
use zeroize::Zeroizing;

pub struct KeyMaterial {
    pub private: Zeroizing<String>,
    pub public: String,
    pub fingerprint: String,
    pub algorithm: String,
}
pub struct PublicIdentity {
    pub public: String,
    pub fingerprint: String,
    pub algorithm: String,
}

/// A public key is one line. The OpenSSH comment travels with the private key
/// (ssh-keygen writes `user@host`); line breaks inside it would inject extra
/// authorized_keys entries, so they are folded to spaces. Blank means none.
fn single_line(comment: &str) -> Option<String> {
    let folded = comment.replace(['\r', '\n'], " ").trim().to_owned();
    (!folded.is_empty()).then_some(folded)
}

/// The whole public-key line, comment included, exactly as `host_public_key`
/// and the export both hand it out; the fingerprint ignores the comment.
fn describe(key: &PrivateKey) -> Result<PublicIdentity, SshError> {
    let mut public = key.public_key().clone();
    let original = public.comment().as_str_lossy();
    let folded = single_line(original);
    if folded.as_deref() != Some(original) {
        public.set_comment(folded.unwrap_or_default());
    }
    Ok(PublicIdentity {
        public: public.to_openssh().map_err(|_| SshError::PrivateKey)?,
        fingerprint: public.fingerprint(HashAlg::Sha256).to_string(),
        algorithm: public.algorithm().as_str().to_owned(),
    })
}
pub fn public_identity(
    private: &str,
    passphrase: Option<&str>,
) -> Result<PublicIdentity, SshError> {
    let key =
        russh::keys::decode_secret_key(private, passphrase).map_err(|_| SshError::PrivateKey)?;
    describe(&key)
}
/// Run on a blocking worker. Private text is zeroized once the vault holds
/// it (the bridge hands one copy to the form right after generation).
/// `comment` becomes the trailing public-key comment; blank means none.
pub fn generate_ed25519(
    passphrase: Option<&str>,
    comment: Option<&str>,
) -> Result<KeyMaterial, SshError> {
    let mut random = rand::rng();
    let mut key =
        PrivateKey::random(&mut random, Algorithm::Ed25519).map_err(|_| SshError::PrivateKey)?;
    if let Some(comment) = comment.and_then(single_line) {
        key.set_comment(comment);
    }
    let identity = describe(&key)?;
    let key = match passphrase.filter(|p| !p.is_empty()) {
        Some(password) => key
            .encrypt(&mut random, password)
            .map_err(|_| SshError::PrivateKey)?,
        None => key,
    };
    Ok(KeyMaterial {
        private: key
            .to_openssh(LineEnding::LF)
            .map_err(|_| SshError::PrivateKey)?,
        public: identity.public,
        fingerprint: identity.fingerprint,
        algorithm: identity.algorithm,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generated_keys_are_independent_and_the_encrypted_key_requires_its_password() {
        let first = generate_ed25519(Some("test-only-key-password"), None).unwrap();
        let second = generate_ed25519(None, None).unwrap();
        assert_ne!(first.fingerprint, second.fingerprint);
        assert_eq!(first.algorithm, "ssh-ed25519");
        assert!(public_identity(&first.private, None).is_err());
        assert!(public_identity(&first.private, Some("wrong")).is_err());
        let recovered = public_identity(&first.private, Some("test-only-key-password")).unwrap();
        assert_eq!(recovered.public, first.public);
        assert_eq!(recovered.fingerprint, first.fingerprint);
        assert_eq!(
            public_identity(&second.private, None).unwrap().public,
            second.public
        );
    }

    #[test]
    fn generated_comment_ends_the_public_line_and_survives_the_stored_private_key() {
        for (passphrase, comment, expected) in [
            (None, Some("alice@example"), "alice@example"),
            (
                Some("test-only-key-password"),
                Some(" bob@host "),
                "bob@host",
            ),
            (None, Some("  "), ""),
            (None, Some("carol\nMALLORY\r@host"), "carol MALLORY @host"),
            (None, None, ""),
        ] {
            let key = generate_ed25519(passphrase, comment).unwrap();
            // type, base64 body, then the whole comment (spaces allowed).
            let mut parts = key.public.splitn(3, ' ');
            assert_eq!(parts.next(), Some("ssh-ed25519"));
            assert!(
                parts
                    .next()
                    .is_some_and(|body| body.starts_with("AAAAC3NzaC1lZDI1NTE5")),
                "{}",
                key.public
            );
            let written = parts.next();
            assert_eq!(written, (!expected.is_empty()).then_some(expected));
            assert!(written.is_none_or(|c| !c.contains(['\r', '\n'])));
            assert_eq!(key.algorithm, "ssh-ed25519");
            assert!(
                key.private
                    .starts_with("-----BEGIN OPENSSH PRIVATE KEY-----")
            );
            // The stored private text carries the comment: reading the public
            // key back later (host_public_key / export) returns the same line.
            let again = public_identity(&key.private, passphrase).unwrap();
            assert_eq!(again.public, key.public);
            assert_eq!(again.fingerprint, key.fingerprint);
        }
    }

    #[test]
    fn imported_key_keeps_the_ssh_keygen_comment_on_the_public_line() {
        // Generated at run time: no key material belongs in the repository.
        let dir = std::env::temp_dir().join(format!("hspterm-keygen-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let key = dir.join("id");
        let ok = std::process::Command::new("ssh-keygen")
            .args([
                "-q",
                "-t",
                "ed25519",
                "-N",
                "",
                "-C",
                "fixture@imported-host",
                "-f",
            ])
            .arg(&key)
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if !ok {
            eprintln!("ssh-keygen unavailable; import comment test skipped");
            let _ = std::fs::remove_dir_all(&dir);
            return;
        }
        let private = std::fs::read_to_string(&key).unwrap();
        let public = std::fs::read_to_string(dir.join("id.pub")).unwrap();
        let _ = std::fs::remove_dir_all(&dir);
        let identity = public_identity(&private, None).unwrap();
        assert_eq!(identity.algorithm, "ssh-ed25519");
        // The very line ssh-keygen wrote to the .pub file, comment included,
        // so copying from the dialog never drops the trailing user@host.
        assert_eq!(identity.public, public.trim());
    }
}
