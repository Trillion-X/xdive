//! Room data encryption, the same bytes as `do-work/e2ee_crypto.mjs`: `k_data` is HKDF-SHA256
//! of the room key (salt = room id, info `xdive-data-aead-v1`), and each item is an AES-256-GCM
//! envelope whose AAD is `room_id|surface_id|actor_id|seq`. Pure: no network, no clock except
//! the random IV prefix.

use crate::errors::{SurfaceBridgeError, SurfaceBridgeErrorCode};
use ring::aead::{self, LessSafeKey, UnboundKey, AES_256_GCM};
use ring::hkdf;
use ring::rand::{SecureRandom, SystemRandom};
use serde_json::{json, Value};

const INFO_DATA: &[u8] = b"xdive-data-aead-v1";
const B64URL: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

/// Largest JSON an item may carry once sealed. Bigger items are refused, never cut short.
/// The one size for a room message, read from the shared starting rows (`limits.message_bytes`).
/// The protocol's payload caps and the page's constant are checked against it by a test.
pub fn message_bytes() -> usize {
    static N: std::sync::OnceLock<usize> = std::sync::OnceLock::new();
    *N.get_or_init(|| {
        let rows: Value = serde_json::from_str(include_str!("../../../../../crates/xdive-room/read-data/starting-rows.json"))
            .expect("starting-rows.json parses");
        rows["limits"]["message_bytes"].as_u64().expect("limits.message_bytes is a number") as usize
    })
}

/// Room around a sealed envelope: the JSON fields, the IV and the wrapper (`{"encrypted":true,...}`).
pub const ENVELOPE_OVERHEAD_BYTES: usize = 1024;

/// The longest sealed wire string a message of `message_bytes()` can make: base64 of the plaintext plus
/// its 16-byte tag, plus the envelope. This is the protocol's payload cap.
pub fn max_wire_bytes() -> usize {
    4 * (message_bytes() + 16).div_ceil(3) + ENVELOPE_OVERHEAD_BYTES
}

fn refuse(code: SurfaceBridgeErrorCode, acl_code: &str, message: impl Into<String>) -> SurfaceBridgeError {
    SurfaceBridgeError::new(code, acl_code, message)
}

pub fn b64url_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity((bytes.len() * 4).div_ceil(3));
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = *chunk.get(1).unwrap_or(&0) as u32;
        let b2 = *chunk.get(2).unwrap_or(&0) as u32;
        let n = (b0 << 16) | (b1 << 8) | b2;
        for i in 0..=chunk.len() {
            out.push(B64URL[((n >> (18 - 6 * i)) & 63) as usize] as char);
        }
    }
    out
}

/// Accepts the unpadded form the browser writes, and a padded one too.
pub fn b64url_decode(text: &str) -> Result<Vec<u8>, SurfaceBridgeError> {
    let trimmed = text.trim_end_matches('=');
    if trimmed.len() % 4 == 1 {
        return Err(refuse(SurfaceBridgeErrorCode::SerializationError, "ROOM_BASE64_INVALID", "not base64url"));
    }
    let mut out = Vec::with_capacity(trimmed.len() * 3 / 4);
    let mut acc: u32 = 0;
    let mut bits: u32 = 0;
    for ch in trimmed.bytes() {
        let v = match ch {
            b'A'..=b'Z' => ch - b'A',
            b'a'..=b'z' => ch - b'a' + 26,
            b'0'..=b'9' => ch - b'0' + 52,
            b'-' => 62,
            b'_' => 63,
            _ => {
                return Err(refuse(SurfaceBridgeErrorCode::SerializationError, "ROOM_BASE64_INVALID", "not base64url"))
            }
        };
        acc = (acc << 6) | v as u32;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
            acc &= (1 << bits) - 1;
        }
    }
    Ok(out)
}

struct DataKeyLen;

impl hkdf::KeyType for DataKeyLen {
    fn len(&self) -> usize {
        32
    }
}

/// The AEAD key for one room, derived from the room's E2EE root key.
#[derive(Clone)]
pub struct RoomDataKey {
    room_id: String,
    key: [u8; 32],
}

impl RoomDataKey {
    pub fn derive(e2ee_root_b64url: &str, room_id: &str) -> Result<Self, SurfaceBridgeError> {
        let room = room_id.trim();
        if room.is_empty() {
            return Err(refuse(SurfaceBridgeErrorCode::MissingField, "ROOM_ID_REQUIRED", "room id is required"));
        }
        let root = b64url_decode(e2ee_root_b64url)?;
        if root.len() != 32 {
            return Err(refuse(
                SurfaceBridgeErrorCode::InvalidConfig,
                "E2EE_KEY_INVALID_LENGTH",
                format!("E2EE root key must be 32 bytes (got {})", root.len()),
            ));
        }
        let prk = hkdf::Salt::new(hkdf::HKDF_SHA256, room.as_bytes()).extract(&root);
        let info = [INFO_DATA];
        let okm = prk
            .expand(&info, DataKeyLen)
            .map_err(|_| refuse(SurfaceBridgeErrorCode::InvalidConfig, "E2EE_KDF_FAILED", "room key derivation failed"))?;
        let mut key = [0u8; 32];
        okm.fill(&mut key)
            .map_err(|_| refuse(SurfaceBridgeErrorCode::InvalidConfig, "E2EE_KDF_FAILED", "room key derivation failed"))?;
        Ok(Self { room_id: room.to_string(), key })
    }

    pub fn room_id(&self) -> &str {
        &self.room_id
    }

    fn aead(&self) -> Result<LessSafeKey, SurfaceBridgeError> {
        let unbound = UnboundKey::new(&AES_256_GCM, &self.key)
            .map_err(|_| refuse(SurfaceBridgeErrorCode::InvalidConfig, "E2EE_KEY_INVALID", "room key rejected"))?;
        Ok(LessSafeKey::new(unbound))
    }
}

/// Seals items for one room. The sequence number makes every IV unique under the room key.
pub struct EnvelopeSealer {
    key: RoomDataKey,
    seq: u64,
    rng: SystemRandom,
}

impl EnvelopeSealer {
    pub fn new(key: RoomDataKey) -> Self {
        Self { key, seq: 0, rng: SystemRandom::new() }
    }

    /// The same envelope `encryptDataEnvelope` writes. `plaintext` is sent as JSON text.
    pub fn seal(&mut self, surface_id: &str, actor_id: &str, plaintext: &Value) -> Result<Value, SurfaceBridgeError> {
        let sid = if surface_id.is_empty() { "*" } else { surface_id };
        let aid = actor_id.trim();
        if aid.is_empty() {
            return Err(refuse(SurfaceBridgeErrorCode::MissingField, "ROOM_ACTOR_REQUIRED", "a room item needs an actor"));
        }
        let mut body = serde_json::to_vec(plaintext)
            .map_err(|e| refuse(SurfaceBridgeErrorCode::SerializationError, "SERIALIZE_ERROR", e.to_string()))?;
        if body.len() > message_bytes() {
            return Err(refuse(
                SurfaceBridgeErrorCode::RoomItemRefused,
                "ROOM_ITEM_TOO_LARGE",
                format!("room item is {} bytes; the limit is {}", body.len(), message_bytes()),
            ));
        }
        self.seq += 1;
        let seq = self.seq;
        let mut iv = [0u8; 12];
        self.rng
            .fill(&mut iv[..4])
            .map_err(|_| refuse(SurfaceBridgeErrorCode::InvalidConfig, "E2EE_RANDOM_FAILED", "no randomness for the item"))?;
        iv[4..].copy_from_slice(&seq.to_be_bytes());
        let aad = format!("{}|{sid}|{aid}|{seq}", self.key.room_id);
        self.key
            .aead()?
            .seal_in_place_append_tag(aead::Nonce::assume_unique_for_key(iv), aead::Aad::from(aad.as_bytes()), &mut body)
            .map_err(|_| refuse(SurfaceBridgeErrorCode::InvalidConfig, "E2EE_SEAL_FAILED", "the item could not be sealed"))?;
        Ok(json!({
            "v": 1,
            "alg": "A256GCM",
            "room_id": self.key.room_id,
            "surface_id": sid,
            "actor_id": aid,
            "seq": seq,
            "content_type": "application/json",
            "iv_b64": b64url_encode(&iv),
            "ct_b64": b64url_encode(&body),
        }))
    }
}

impl EnvelopeSealer {
    /// The text `sealChannelMessage()` returns in show/viewer.js: `{"encrypted":true,"envelope":...}`.
    pub fn seal_text(&mut self, surface_id: &str, actor_id: &str, plaintext: &Value) -> Result<String, SurfaceBridgeError> {
        let envelope = self.seal(surface_id, actor_id, plaintext)?;
        Ok(json!({ "encrypted": true, "envelope": envelope }).to_string())
    }
}

/// Opens an envelope from `encryptDataEnvelope` and returns the JSON inside. Every failure is
/// the same refusal, so nothing says which check failed.
pub fn open_envelope(key: &RoomDataKey, envelope: &Value) -> Result<Value, SurfaceBridgeError> {
    let fail = || refuse(SurfaceBridgeErrorCode::RoomDecryptFailed, "E2EE_DECRYPT_FAILED", "room item did not open");
    let env = envelope
        .as_object()
        .filter(|o| o.get("v").and_then(Value::as_u64) == Some(1) && o.get("alg").and_then(Value::as_str) == Some("A256GCM"))
        .ok_or_else(fail)?;
    let text = |name: &str| env.get(name).and_then(Value::as_str).ok_or_else(fail);
    let room_id = text("room_id")?;
    if room_id != key.room_id {
        return Err(fail());
    }
    let sid = text("surface_id")?;
    let aid = text("actor_id")?;
    let seq = env.get("seq").and_then(Value::as_u64).ok_or_else(fail)?;
    let iv = b64url_decode(text("iv_b64")?).map_err(|_| fail())?;
    let nonce = aead::Nonce::try_assume_unique_for_key(&iv).map_err(|_| fail())?;
    let mut buf = b64url_decode(text("ct_b64")?).map_err(|_| fail())?;
    // The tag adds 16 bytes; anything larger than a sealed item can be is refused before decrypting.
    if buf.len() > message_bytes() + 16 {
        return Err(refuse(SurfaceBridgeErrorCode::RoomItemRefused, "ROOM_ITEM_TOO_LARGE", "room item is too large"));
    }
    let aad = format!("{room_id}|{sid}|{aid}|{seq}");
    let open_len = key
        .aead()?
        .open_in_place(nonce, aead::Aad::from(aad.as_bytes()), &mut buf)
        .map_err(|_| fail())?
        .len();
    buf.truncate(open_len);
    serde_json::from_slice(&buf)
        .map_err(|_| refuse(SurfaceBridgeErrorCode::SerializationError, "E2EE_DECRYPT_FAILED", "room item is not JSON"))
}

#[cfg(test)]
mod tests {
    use super::*;

    const ROOT: &str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";

    #[test]
    fn b64url_round_trips_every_length() {
        for len in 0..40usize {
            let bytes: Vec<u8> = (0..len as u8).map(|b| b.wrapping_mul(37)).collect();
            assert_eq!(b64url_decode(&b64url_encode(&bytes)).unwrap(), bytes);
        }
        assert!(b64url_decode("ab+c").is_err());
    }

    #[test]
    fn seal_then_open_round_trips_and_binds_aad() {
        let key = RoomDataKey::derive(ROOT, " room-a ").unwrap();
        let mut sealer = EnvelopeSealer::new(key.clone());
        let plain = json!({ "type": "overlay.event", "event": { "kind": "cursor", "u": 0.25, "v": 0.5 } });
        let env = sealer.seal("surf-1", "ai:claude", &plain).unwrap();
        assert_eq!(env["seq"], 1);
        assert_eq!(env["room_id"], "room-a");
        assert_eq!(open_envelope(&key, &env).unwrap(), plain);

        let mut moved = env.clone();
        moved["actor_id"] = json!("someone-else");
        assert_eq!(open_envelope(&key, &moved).unwrap_err().acl_code, "E2EE_DECRYPT_FAILED");

        let other_room = RoomDataKey::derive(ROOT, "room-b").unwrap();
        assert!(open_envelope(&other_room, &env).is_err());
    }

    #[test]
    fn refuses_oversized_items_and_bad_keys() {
        let key = RoomDataKey::derive(ROOT, "room-a").unwrap();
        let mut sealer = EnvelopeSealer::new(key);
        let big = json!({ "text": "x".repeat(message_bytes()) });
        assert_eq!(sealer.seal("s", "a", &big).unwrap_err().acl_code, "ROOM_ITEM_TOO_LARGE");
        assert_eq!(RoomDataKey::derive("AAAA", "room-a").err().map(|e| e.acl_code), Some("E2EE_KEY_INVALID_LENGTH".to_string()));
    }

    /// One size everywhere: the service's limit, the protocol's payload caps and the page's constant
    /// all come from `starting-rows.json`'s message_bytes. A disagreement fails here.
    #[test]
    fn one_size_in_the_service_the_protocol_and_the_page() {
        let rows: Value = serde_json::from_str(include_str!("../../../../../crates/xdive-room/read-data/starting-rows.json")).unwrap();
        let from_rows = rows["limits"]["message_bytes"].as_u64().unwrap() as usize;
        assert_eq!(message_bytes(), from_rows, "the service reads a different size");
        let proto: Value = serde_json::from_str(include_str!("../../../../../protocol/xdive-protocol.v1.json")).unwrap();
        for def in ["RoomMessageIn", "RoomMessageOut"] {
            let cap = proto["$defs"][def]["properties"]["payload"]["maxLength"].as_u64().unwrap() as usize;
            assert_eq!(cap, max_wire_bytes(), "{def} payload cap is not worked out from message_bytes");
        }
        let page = include_str!("../../../../../tools/share-live-screens-and-surfaces/show/viewer.js");
        let line = page.lines().find(|l| l.contains("const ROOM_MESSAGE_BYTES")).expect("viewer.js names its size");
        let page_size: usize = line.split('=').nth(1).unwrap().trim().trim_end_matches(';').parse().unwrap();
        assert_eq!(page_size, from_rows, "the page reads a different size");
    }

    /// The biggest message the rows allow seals, and its wire string fits the protocol's cap.
    #[test]
    fn a_message_of_the_full_size_seals_and_fits_the_cap() {
        let key = || RoomDataKey::derive(ROOT, "room-a").unwrap();
        let mut sealer = EnvelopeSealer::new(key());
        let n = message_bytes();
        let mut pad = 0usize;
        let plain = loop {
            let v = json!({ "text": "x".repeat(pad) });
            let len = v.to_string().len();
            if len == n { break v; }
            assert!(len < n, "could not hit the exact size");
            pad += n - len;
        };
        let wire = sealer.seal_text("s", "a", &plain).unwrap();
        assert!(wire.len() <= max_wire_bytes(), "{} > {}", wire.len(), max_wire_bytes());
        let env: Value = serde_json::from_str::<Value>(&wire).unwrap()["envelope"].clone();
        assert_eq!(open_envelope(&key(), &env).unwrap(), plain);
    }
}
