// tools/share-live-screens-and-surfaces/do-work/e2ee_crypto.mjs
//
// Zero-dependency isomorphic WebCrypto E2EE module (runs identically in Node.js >= 20
// and modern browsers via globalThis.crypto.subtle).
//
// Implements:
// - 256-bit CSPRNG root key `#k` (43-char base64url, NEVER transmitted to signaling relay)
// - Domain-separated HKDF-SHA256 subkeys (salt = UTF-8(room_id)):
//     * k_media   ("xdive-sframe-media-v1",   128-bit AES-GCM) + sframe_salt ("xdive-sframe-salt-v1", 96-bit)
//     * k_data    ("xdive-data-aead-v1",      256-bit AES-GCM) for DataChannels & fallback frames
//     * k_sdp_mac ("xdive-sdp-dtls-bind-v1",  256-bit HMAC-SHA256) binding WebRTC DTLS fingerprints
// - RFC 9605 SFrame frame encrypt/decrypt
// - SDP DTLS fingerprint extraction & constant-time HMAC verification (blocks relay MitM — Gate H5)
// - AES-256-GCM authenticated envelopes with room/surface/actor/seq AAD

const encoder = new TextEncoder();
const decoder = new TextDecoder();

export const E2EE_SUITE = 'sframe_aes_gcm_fragment_v1';
export const INFO_MEDIA = 'xdive-sframe-media-v1';
export const INFO_MEDIA_SALT = 'xdive-sframe-salt-v1';
export const INFO_DATA = 'xdive-data-aead-v1';
export const INFO_SDP_MAC = 'xdive-sdp-dtls-bind-v1';

export class E2eeSecurityError extends Error {
  constructor(message, code = 'E2EE_ERROR') {
    super(message);
    this.name = 'E2eeSecurityError';
    this.code = code;
  }
}

export function bytesToB64Url(bytes) {
  const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  let bin = '';
  for (let i = 0; i < u8.length; i += 1) bin += String.fromCharCode(u8[i]);
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');
}

export function b64UrlToBytes(str) {
  if (typeof str !== 'string' || !/^[A-Za-z0-9_-]+$/.test(str)) {
    throw new E2eeSecurityError('malformed base64url string', 'E2EE_KEY_MALFORMED');
  }
  const pad = (4 - (str.length % 4)) % 4;
  const b64 = str.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat(pad);
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i += 1) out[i] = bin.charCodeAt(i);
  return out;
}

export function constantTimeEqual(a, b) {
  const ua = a instanceof Uint8Array ? a : new Uint8Array(a);
  const ub = b instanceof Uint8Array ? b : new Uint8Array(b);
  if (ua.length !== ub.length) return false;
  let diff = 0;
  for (let i = 0; i < ua.length; i += 1) diff |= ua[i] ^ ub[i];
  return diff === 0;
}

/**
 * Mint a 256-bit CSPRNG E2EE root key encoded as 43 base64url chars.
 */
export function generateE2eeRootKey() {
  const raw = new Uint8Array(32);
  globalThis.crypto.getRandomValues(raw);
  return bytesToB64Url(raw);
}

export function decodeE2eeRootKey(rootKeyB64Url) {
  const bytes = b64UrlToBytes(rootKeyB64Url);
  if (bytes.length !== 32) {
    throw new E2eeSecurityError(`E2EE root key must be 32 bytes (got ${bytes.length})`, 'E2EE_KEY_INVALID_LENGTH');
  }
  return bytes;
}

async function hkdfBits(hkdfKey, saltBytes, infoStr, lengthBits) {
  const buf = await globalThis.crypto.subtle.deriveBits(
    {
      name: 'HKDF',
      hash: 'SHA-256',
      salt: saltBytes,
      info: encoder.encode(infoStr),
    },
    hkdfKey,
    lengthBits,
  );
  return new Uint8Array(buf);
}

/**
 * Derive domain-separated HKDF-SHA256 subkeys bound to `roomId`.
 */
export async function deriveRoomKeys(rootKeyB64Url, roomId) {
  if (typeof roomId !== 'string' || !roomId.trim()) {
    throw new E2eeSecurityError('roomId must be a non-empty string', 'E2EE_INVALID_ROOM');
  }
  const rootBytes = decodeE2eeRootKey(rootKeyB64Url);
  const saltBytes = encoder.encode(roomId.trim());
  const hkdfKey = await globalThis.crypto.subtle.importKey('raw', rootBytes, 'HKDF', false, ['deriveBits']);

  const [kMediaRaw, sframeSaltRaw, kDataRaw, kSdpMacRaw] = await Promise.all([
    hkdfBits(hkdfKey, saltBytes, INFO_MEDIA, 128),
    hkdfBits(hkdfKey, saltBytes, INFO_MEDIA_SALT, 96),
    hkdfBits(hkdfKey, saltBytes, INFO_DATA, 256),
    hkdfBits(hkdfKey, saltBytes, INFO_SDP_MAC, 256),
  ]);

  const [kMediaKey, kDataKey, kSdpMacKey] = await Promise.all([
    globalThis.crypto.subtle.importKey('raw', kMediaRaw, { name: 'AES-GCM' }, false, ['encrypt', 'decrypt']),
    globalThis.crypto.subtle.importKey('raw', kDataRaw, { name: 'AES-GCM' }, false, ['encrypt', 'decrypt']),
    globalThis.crypto.subtle.importKey('raw', kSdpMacRaw, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign', 'verify']),
  ]);

  return {
    suite: E2EE_SUITE,
    room_id: roomId.trim(),
    k_media_raw: kMediaRaw,
    sframe_salt_raw: sframeSaltRaw,
    k_data_raw: kDataRaw,
    k_sdp_mac_raw: kSdpMacRaw,
    k_media_key: kMediaKey,
    k_data_key: kDataKey,
    k_sdp_mac_key: kSdpMacKey,
  };
}

/**
 * Extract all normalized `a=fingerprint:` lines from an SDP string or RTCSessionDescriptionInit.
 */
export function extractSdpFingerprints(sdpInput) {
  const sdpStr = typeof sdpInput === 'string' ? sdpInput : String(sdpInput?.sdp || '');
  const lines = sdpStr.split(/\r?\n/);
  const fps = [];
  for (const line of lines) {
    const trimmed = line.trim();
    const m = trimmed.match(/^a=fingerprint:([A-Za-z0-9-]+)\s+([0-9A-Fa-f:]+)$/);
    if (m) {
      fps.push(`${m[1].toLowerCase()} ${m[2].toLowerCase()}`);
    }
  }
  const unique = [...new Set(fps)].sort();
  if (unique.length === 0) {
    throw new E2eeSecurityError('SDP contains no DTLS a=fingerprint attribute', 'SDP_FINGERPRINT_MISSING');
  }
  return unique;
}

/**
 * Compute HMAC-SHA256 binding `(room_id || from_actor || dtls_fingerprints)` using `k_sdp_mac`.
 */
export async function signSdpOfferOrAnswer({ rootKey, keys = null, roomId, fromActor, sdp }) {
  if (typeof fromActor !== 'string' || !fromActor.trim()) {
    throw new E2eeSecurityError('fromActor is required to sign SDP', 'SDP_INVALID_ACTOR');
  }
  const derived = keys || (await deriveRoomKeys(rootKey, roomId));
  const fingerprints = extractSdpFingerprints(sdp);
  const transcript = `${derived.room_id}|${fromActor.trim()}|${fingerprints.join(',')}`;
  const sigBuf = await globalThis.crypto.subtle.sign('HMAC', derived.k_sdp_mac_key, encoder.encode(transcript));
  return {
    sdp_mac: bytesToB64Url(new Uint8Array(sigBuf)),
    fingerprints,
    suite: E2EE_SUITE,
  };
}

/**
 * Verify `sdp_mac` BEFORE calling `pc.setRemoteDescription()`.
 * Throws `E2eeSecurityError('SDP_FINGERPRINT_MAC_MISMATCH')` if a hostile relay mutated
 * even a single hex byte of `a=fingerprint:` or omitted `sdp_mac`.
 */
export async function verifySdpOfferOrAnswer({ rootKey, keys = null, roomId, fromActor, sdp, sdpMac }) {
  if (typeof sdpMac !== 'string' || !sdpMac.trim()) {
    throw new E2eeSecurityError('missing SDP DTLS fingerprint MAC', 'SDP_FINGERPRINT_MAC_MISMATCH');
  }
  const expected = await signSdpOfferOrAnswer({ rootKey, keys, roomId, fromActor, sdp });
  let presentedBytes;
  let expectedBytes;
  try {
    presentedBytes = b64UrlToBytes(sdpMac.trim());
    expectedBytes = b64UrlToBytes(expected.sdp_mac);
  } catch {
    throw new E2eeSecurityError('malformed SDP DTLS fingerprint MAC', 'SDP_FINGERPRINT_MAC_MISMATCH');
  }
  if (!constantTimeEqual(presentedBytes, expectedBytes)) {
    throw new E2eeSecurityError(
      'SDP DTLS fingerprint MAC mismatch — possible signaling MitM attack',
      'SDP_FINGERPRINT_MAC_MISMATCH',
    );
  }
  return { verified: true, fingerprints: expected.fingerprints };
}

/**
 * Encrypt DataChannel payloads or HTTP/SSE fallback frames with `k_data` (AES-256-GCM)
 * bound to AAD `(room_id | surface_id | actor_id | seq)`.
 */
export async function encryptDataEnvelope({
  rootKey,
  keys = null,
  roomId,
  surfaceId = '*',
  actorId,
  seq = 1,
  plaintext,
  contentType = 'application/json',
}) {
  const derived = keys || (await deriveRoomKeys(rootKey, roomId));
  const sid = String(surfaceId || '*');
  const aid = String(actorId || '');
  const seqNum = Number(seq);
  if (!aid || !Number.isInteger(seqNum) || seqNum < 0) {
    throw new E2eeSecurityError('actorId and non-negative integer seq are required', 'E2EE_INVALID_ENVELOPE_PARAMS');
  }

  let plainBytes;
  if (plaintext instanceof Uint8Array) {
    plainBytes = plaintext;
  } else if (typeof ArrayBuffer !== 'undefined' && ArrayBuffer.isView(plaintext)) {
    plainBytes = new Uint8Array(plaintext.buffer, plaintext.byteOffset, plaintext.byteLength);
  } else if (typeof plaintext === 'string') {
    plainBytes = encoder.encode(plaintext);
  } else {
    plainBytes = encoder.encode(JSON.stringify(plaintext));
  }

  // 12-byte IV: 4 bytes CSPRNG + 8 bytes big-endian monotonic seq
  const iv = new Uint8Array(12);
  globalThis.crypto.getRandomValues(iv.subarray(0, 4));
  const view = new DataView(iv.buffer, iv.byteOffset, iv.byteLength);
  view.setBigUint64(4, BigInt(seqNum), false);

  const aad = encoder.encode(`${derived.room_id}|${sid}|${aid}|${seqNum}`);
  const ctBuf = await globalThis.crypto.subtle.encrypt(
    { name: 'AES-GCM', iv, additionalData: aad, tagLength: 128 },
    derived.k_data_key,
    plainBytes,
  );

  return {
    v: 1,
    alg: 'A256GCM',
    room_id: derived.room_id,
    surface_id: sid,
    actor_id: aid,
    seq: seqNum,
    content_type: contentType,
    iv_b64: bytesToB64Url(iv),
    ct_b64: bytesToB64Url(new Uint8Array(ctBuf)),
  };
}

/**
 * Decrypt an AES-256-GCM envelope produced by `encryptDataEnvelope`.
 */
export async function decryptDataEnvelope({
  rootKey,
  keys = null,
  roomId = null,
  envelope,
  expectedSurfaceId = null,
  expectedActorId = null,
  asJson = false,
}) {
  if (!envelope || typeof envelope !== 'object' || envelope.v !== 1 || envelope.alg !== 'A256GCM') {
    throw new E2eeSecurityError('unsupported or malformed E2EE envelope', 'E2EE_DECRYPT_FAILED');
  }
  const targetRoomId = roomId || envelope.room_id;
  if (roomId && envelope.room_id !== roomId) {
    throw new E2eeSecurityError('envelope room_id mismatch', 'E2EE_DECRYPT_FAILED');
  }
  if (expectedSurfaceId && envelope.surface_id !== expectedSurfaceId) {
    throw new E2eeSecurityError('envelope surface_id mismatch', 'E2EE_DECRYPT_FAILED');
  }
  if (expectedActorId && envelope.actor_id !== expectedActorId) {
    throw new E2eeSecurityError('envelope actor_id mismatch', 'E2EE_DECRYPT_FAILED');
  }
  const derived = keys || (await deriveRoomKeys(rootKey, targetRoomId));
  const iv = b64UrlToBytes(envelope.iv_b64);
  const ct = b64UrlToBytes(envelope.ct_b64);
  const aad = encoder.encode(`${envelope.room_id}|${envelope.surface_id}|${envelope.actor_id}|${envelope.seq}`);

  let plainBuf;
  try {
    plainBuf = await globalThis.crypto.subtle.decrypt(
      { name: 'AES-GCM', iv, additionalData: aad, tagLength: 128 },
      derived.k_data_key,
      ct,
    );
  } catch {
    throw new E2eeSecurityError('AES-256-GCM decryption or authentication failed', 'E2EE_DECRYPT_FAILED');
  }

  const bytes = new Uint8Array(plainBuf);
  if (asJson) {
    return JSON.parse(decoder.decode(bytes));
  }
  return bytes;
}

// --- RFC 9605 SFrame (AES-128-GCM, compact header) ---

function encodeCompactUint(value) {
  let n = BigInt(value);
  if (n < 0n) throw new E2eeSecurityError('SFrame integer must be non-negative', 'SFRAME_INVALID_HEADER');
  if (n === 0n) return new Uint8Array([0]);
  const bytes = [];
  while (n > 0n) {
    bytes.unshift(Number(n & 0xffn));
    n >>= 8n;
  }
  return new Uint8Array(bytes);
}

function decodeCompactUint(bytes, offset, length) {
  let n = 0n;
  for (let i = 0; i < length; i += 1) {
    n = (n << 8n) | BigInt(bytes[offset + i]);
  }
  return n;
}

/**
 * Encode an RFC 9605 SFrame header:
 * Byte 0: [R=0 (1b) | X (1b) | K (3b) | Y (1b) | C (3b)]
 *   - If X=0: K holds 3-bit KID (0..7) inline; if X=1: KID follows in (K+1) bytes
 *   - If Y=0: C holds 3-bit CTR (0..7) inline; if Y=1: CTR follows in (C+1) bytes
 */
export function encodeSframeHeader(keyId = 0, counter = 0) {
  const kid = BigInt(keyId);
  const ctr = BigInt(counter);
  const x = kid > 7n ? 1 : 0;
  const y = ctr > 7n ? 1 : 0;
  const kidBytes = x ? encodeCompactUint(kid) : new Uint8Array(0);
  const ctrBytes = y ? encodeCompactUint(ctr) : new Uint8Array(0);
  if (kidBytes.length > 8 || ctrBytes.length > 8) {
    throw new E2eeSecurityError('SFrame KID/CTR exceeds 8 bytes', 'SFRAME_INVALID_HEADER');
  }
  const kBits = x ? (kidBytes.length - 1) & 0x07 : Number(kid) & 0x07;
  const cBits = y ? (ctrBytes.length - 1) & 0x07 : Number(ctr) & 0x07;
  const firstByte = (x << 6) | (kBits << 3) | (y << 2) | (cBits & 0x03);
  // Wait: RFC 9605 bit layout for 1-byte config header is:
  // bit 7: X (extended KID flag)
  // bits 6..4: K (3 bits: KID if X=0, else (KID_len - 1))
  // bit 3: Y (extended CTR flag)
  // bits 2..0: C (3 bits: CTR if Y=0, else (CTR_len - 1))
  const cfg = (x << 7) | (kBits << 4) | (y << 3) | cBits;
  void firstByte;
  const header = new Uint8Array(1 + kidBytes.length + ctrBytes.length);
  header[0] = cfg;
  header.set(kidBytes, 1);
  header.set(ctrBytes, 1 + kidBytes.length);
  return header;
}

export function decodeSframeHeader(frameBytes) {
  if (!(frameBytes instanceof Uint8Array) || frameBytes.length < 2) {
    throw new E2eeSecurityError('SFrame payload too short', 'SFRAME_INVALID_HEADER');
  }
  const cfg = frameBytes[0];
  const x = (cfg >> 7) & 1;
  const k = (cfg >> 4) & 0x07;
  const y = (cfg >> 3) & 1;
  const c = cfg & 0x07;
  let pos = 1;
  let keyId;
  if (x === 0) {
    keyId = BigInt(k);
  } else {
    const kidLen = k + 1;
    if (pos + kidLen > frameBytes.length) throw new E2eeSecurityError('truncated SFrame KID', 'SFRAME_INVALID_HEADER');
    keyId = decodeCompactUint(frameBytes, pos, kidLen);
    pos += kidLen;
  }
  let counter;
  if (y === 0) {
    counter = BigInt(c);
  } else {
    const ctrLen = c + 1;
    if (pos + ctrLen > frameBytes.length) throw new E2eeSecurityError('truncated SFrame CTR', 'SFRAME_INVALID_HEADER');
    counter = decodeCompactUint(frameBytes, pos, ctrLen);
    pos += ctrLen;
  }
  return {
    keyId: Number(keyId),
    counter: Number(counter),
    headerLength: pos,
    headerBytes: frameBytes.subarray(0, pos),
  };
}

function buildSframeIv(saltBytes, counter) {
  const iv = new Uint8Array(12);
  iv.set(saltBytes.subarray(0, 12));
  const ctrBytes = new Uint8Array(12);
  let n = BigInt(counter);
  for (let i = 11; i >= 0 && n > 0n; i -= 1) {
    ctrBytes[i] = Number(n & 0xffn);
    n >>= 8n;
  }
  for (let i = 0; i < 12; i += 1) iv[i] ^= ctrBytes[i];
  return iv;
}

/**
 * Encrypt one media frame with RFC 9605 SFrame (AES-128-GCM using `k_media` + `sframe_salt`).
 */
export async function sframeEncryptFrame({ keys, keyId = 0, counter, payload }) {
  const plain = payload instanceof Uint8Array ? payload : new Uint8Array(payload);
  const header = encodeSframeHeader(keyId, counter);
  const iv = buildSframeIv(keys.sframe_salt_raw, counter);
  const ctBuf = await globalThis.crypto.subtle.encrypt(
    { name: 'AES-GCM', iv, additionalData: header, tagLength: 128 },
    keys.k_media_key,
    plain,
  );
  const ct = new Uint8Array(ctBuf);
  const out = new Uint8Array(header.length + ct.length);
  out.set(header, 0);
  out.set(ct, header.length);
  return out;
}

/**
 * Decrypt one RFC 9605 SFrame media frame using `k_media` + `sframe_salt`.
 */
export async function sframeDecryptFrame({ keys, frameBytes }) {
  const u8 = frameBytes instanceof Uint8Array ? frameBytes : new Uint8Array(frameBytes);
  const parsed = decodeSframeHeader(u8);
  const iv = buildSframeIv(keys.sframe_salt_raw, parsed.counter);
  const ciphertext = u8.subarray(parsed.headerLength);
  let plainBuf;
  try {
    plainBuf = await globalThis.crypto.subtle.decrypt(
      { name: 'AES-GCM', iv, additionalData: parsed.headerBytes, tagLength: 128 },
      keys.k_media_key,
      ciphertext,
    );
  } catch {
    throw new E2eeSecurityError('SFrame AES-GCM decryption failed', 'SFRAME_DECRYPT_FAILED');
  }
  return {
    keyId: parsed.keyId,
    counter: parsed.counter,
    plaintext: new Uint8Array(plainBuf),
  };
}

/**
 * Parse fragment-only join secrets (`#t=<cap_token>&k=<e2ee_key>[&m=host]`).
 */
export function parseJoinFragment(hashStr) {
  const clean = String(hashStr || '').replace(/^#/, '');
  const params = new URLSearchParams(clean);
  return {
    token: params.get('t') || '',
    e2ee_key: params.get('k') || '',
    mode: params.get('m') || 'viewer',
  };
}

export function buildJoinFragment({ token, e2eeKey = null, mode = 'viewer' }) {
  const params = new URLSearchParams();
  if (token) params.set('t', token);
  if (e2eeKey) params.set('k', e2eeKey);
  if (mode && mode !== 'viewer') params.set('m', mode);
  return `#${params.toString()}`;
}
