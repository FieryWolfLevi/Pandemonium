//! Minisign verification for `release.json`.
//!
//! The public key is embedded at build time from
//! `api/release-pubkey.minisign`.  When that file is absent (forks, dry-run
//! trees) no key is embedded: updates are still *reported* in Notify mode but
//! are never downloaded or applied automatically.

use minisign_verify::{PublicKey, Signature};

use crate::error::{Error, Result};

mod embedded {
    include!(concat!(env!("OUT_DIR"), "/release_pubkey.rs"));
}

/// The minisign public key compiled into this build, if any.
pub fn embedded_key() -> Option<&'static str> {
    embedded::RELEASE_PUBKEY
}

/// True when a release may be staged for automatic apply.
///
/// Both a compiled-in key and a successful signature check are required.
pub fn can_auto_apply(key_present: bool, signature_ok: bool) -> bool {
    key_present && signature_ok
}

/// Verify `data` against a minisign public key and `.minisig` file text.
///
/// `allow_legacy` mirrors minisign itself: older releases use the unprehashed
/// `Ed` algorithm, newer ones use prehashed `ED`.  Both are accepted.
pub fn verify_with_key(key_text: &str, signature_text: &str, data: &[u8]) -> Result<()> {
    let key = PublicKey::decode(key_text)
        .map_err(|error| Error::new(format!("invalid minisign public key: {error}")))?;
    let signature = Signature::decode(signature_text)
        .map_err(|error| Error::new(format!("invalid minisign signature: {error}")))?;
    key.verify(data, &signature, true)
        .map_err(|error| Error::new(format!("release.json signature rejected: {error}")))
}

/// Verify against the key embedded in this build.
#[cfg_attr(not(test), allow(dead_code))]
pub fn verify_embedded(signature_text: &str, data: &[u8]) -> Result<()> {
    let key = embedded_key().ok_or_else(|| {
        Error::new("no release public key was embedded at build time (api/release-pubkey.minisign is missing)")
    })?;
    verify_with_key(key, signature_text, data)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use base64::engine::general_purpose::STANDARD as BASE64;
    use base64::Engine;
    use ed25519_dalek::{Signer, SigningKey};

    /// Build a minisign-format keypair and signature in the test.
    pub(crate) fn signed_blob(
        seed: u8,
        key_id: [u8; 8],
        message: &[u8],
    ) -> (String, String, SigningKey) {
        let seed_bytes = [seed; 32];
        let signing = SigningKey::from_bytes(&seed_bytes);
        let public = signing.verifying_key();

        let mut key_blob = Vec::with_capacity(42);
        key_blob.extend_from_slice(b"Ed");
        key_blob.extend_from_slice(&key_id);
        key_blob.extend_from_slice(public.as_bytes());
        let key_text = format!(
            "untrusted comment: minisign public key {}\n{}\n",
            hex(&key_id),
            BASE64.encode(key_blob)
        );

        let signature = signing.sign(message).to_bytes();
        let trusted_comment = "timestamp:1700000000\tfile:release.json";
        let mut sig_blob = Vec::with_capacity(74);
        sig_blob.extend_from_slice(b"Ed");
        sig_blob.extend_from_slice(&key_id);
        sig_blob.extend_from_slice(&signature);
        let global = signing.sign(&[signature.as_slice(), trusted_comment.as_bytes()].concat());
        let sig_text = format!(
            "untrusted comment: signature from test minisign key\n{}\ntrusted comment: {}\n{}\n",
            BASE64.encode(sig_blob),
            trusted_comment,
            BASE64.encode(global.to_bytes())
        );
        (key_text, sig_text, signing)
    }

    fn hex(bytes: &[u8]) -> String {
        bytes.iter().map(|byte| format!("{byte:02x}")).collect()
    }

    #[test]
    fn verifies_a_generated_minisign_keypair() {
        let message = br#"{"version":"1.2.3"}"#;
        let (key, signature, _) = signed_blob(7, [1, 2, 3, 4, 5, 6, 7, 8], message);
        verify_with_key(&key, &signature, message).expect("valid signature");
    }

    #[test]
    fn rejects_tampered_manifest_and_wrong_key() {
        let message = br#"{"version":"1.2.3"}"#;
        let (key, signature, _) = signed_blob(7, [1, 2, 3, 4, 5, 6, 7, 8], message);
        assert!(verify_with_key(&key, &signature, b"{\"version\":\"9.9.9\"}").is_err());

        let (other_key, _, _) = signed_blob(8, [1, 2, 3, 4, 5, 6, 7, 8], message);
        assert!(verify_with_key(&other_key, &signature, message).is_err());

        let (wrong_id_key, _, _) = signed_blob(7, [9, 9, 9, 9, 9, 9, 9, 9], message);
        assert!(verify_with_key(&wrong_id_key, &signature, message).is_err());
    }

    #[test]
    fn auto_apply_needs_both_key_and_signature() {
        assert!(can_auto_apply(true, true));
        assert!(!can_auto_apply(false, true));
        assert!(!can_auto_apply(true, false));
        assert!(!can_auto_apply(false, false));
    }

    #[test]
    fn embedded_key_refuses_when_absent() {
        // The repository may or may not have api/release-pubkey.minisign; the
        // build-time contract is the same either way.
        if embedded_key().is_none() {
            assert!(verify_embedded("anything", b"data").is_err());
        }
    }
}
