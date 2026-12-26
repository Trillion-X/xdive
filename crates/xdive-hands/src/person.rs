use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ring::digest::{Context, SHA256};
use ring::rand::{SecureRandom, SystemRandom};
use ring::signature::{UnparsedPublicKey, ECDSA_P256_SHA256_FIXED};

/// True only when the holder of `key` signed exactly this, for this purpose. Anything malformed is a no.
///
/// The same form as `person_key.mjs` and `RoomPersonKey.swift`, whose headers say why: the key is a P-256 point of 65
/// bytes, the signature `r || s` of 64, both as base64url. A key has one spelling here, because a guest is their key.
pub fn person_signed(key: &str, purpose: &str, about: &[&str], signature: &str) -> bool {
    let (Ok(key), Ok(signature)) = (URL_SAFE_NO_PAD.decode(key), URL_SAFE_NO_PAD.decode(signature)) else { return false };
    let point = key.len() == 65 && key[0] == 4;
    point && UnparsedPublicKey::new(&ECDSA_P256_SHA256_FIXED, key).verify(&signed_text(purpose, about), &signature).is_ok()
}

/// Every part as its length in four bytes, the biggest first, and then its text. So no part can grow into its neighbour.
pub(crate) fn signed_text(purpose: &str, about: &[&str]) -> Vec<u8> {
    let mut text = Vec::new();
    for part in ["xdive-person-v1", purpose].iter().chain(about) {
        text.extend((part.len() as u32).to_be_bytes());
        text.extend(part.as_bytes());
    }
    text
}

/// 128 bits from the system.
pub(crate) fn random_name() -> Result<String, String> {
    let mut bytes = [0; 16];
    SystemRandom::new().fill(&mut bytes).map_err(|_| "This computer gave no random numbers.")?;
    Ok(URL_SAFE_NO_PAD.encode(bytes))
}

/// The SHA-256 of something that comes in pieces.
pub(crate) struct Fingerprint(Context);

impl Fingerprint {
    pub fn new() -> Self {
        Self(Context::new(&SHA256))
    }

    pub fn add(&mut self, bytes: &[u8]) {
        self.0.update(bytes);
    }

    pub fn hex(self) -> String {
        self.0.finish().as_ref().iter().map(|byte| format!("{byte:02x}")).collect()
    }
}
