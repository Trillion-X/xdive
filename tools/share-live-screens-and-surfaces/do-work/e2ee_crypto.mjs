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
//     * k_sdp_sign ("xdive-sdp-sign-v2",      256-bit HMAC-SHA256) signing every offer and answer
// - RFC 9605 SFrame frame encrypt/decrypt
// - Offer/answer signatures over the room, both actors, direction, connection kind, connection id,
//   the offer being answered and the exact SDP text; strict DTLS fingerprint lines; replay ledger
// - AES-256-GCM authenticated envelopes with room/surface/actor/seq AAD

const encoder = new TextEncoder();
const decoder = new TextDecoder();

export const E2EE_SUITE = 'sframe_aes_gcm_fragment_v1';
export const INFO_MEDIA = 'xdive-sframe-media-v1';
export const INFO_MEDIA_SALT = 'xdive-sframe-salt-v1';
export const INFO_DATA = 'xdive-data-aead-v1';
export const INFO_SDP_SIGN = 'xdive-sdp-sign-v2';

// How a connection reaches the other side. "p2p" is a direct link, a TURN relay included, where only
// the two ends hold the media keys. "forwarded" is a connection a server passes media on.
export const CONNECTION_KINDS = Object.freeze(['p2p', 'forwarded']);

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

/**
 * A random id for one connection (one RTCPeerConnection), shared by both of its ends.
 */
export function newConnectionId() {
  const raw = new Uint8Array(16);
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

  const [kMediaRaw, sframeSaltRaw, kDataRaw, kSdpSignRaw] = await Promise.all([
    hkdfBits(hkdfKey, saltBytes, INFO_MEDIA, 128),
    hkdfBits(hkdfKey, saltBytes, INFO_MEDIA_SALT, 96),
    hkdfBits(hkdfKey, saltBytes, INFO_DATA, 256),
    hkdfBits(hkdfKey, saltBytes, INFO_SDP_SIGN, 256),
  ]);

  const [kMediaKey, kDataKey, kSdpSignKey] = await Promise.all([
    globalThis.crypto.subtle.importKey('raw', kMediaRaw, { name: 'AES-GCM' }, false, ['encrypt', 'decrypt']),
    globalThis.crypto.subtle.importKey('raw', kDataRaw, { name: 'AES-GCM' }, false, ['encrypt', 'decrypt']),
    globalThis.crypto.subtle.importKey('raw', kSdpSignRaw, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign', 'verify']),
  ]);

  return {
    suite: E2EE_SUITE,
    room_id: roomId.trim(),
    k_media_raw: kMediaRaw,
    sframe_salt_raw: sframeSaltRaw,
    k_data_raw: kDataRaw,
    k_sdp_sign_raw: kSdpSignRaw,
    k_media_key: kMediaKey,
    k_data_key: kDataKey,
    k_sdp_sign_key: kSdpSignKey,
  };
}

// Any line that is a DTLS fingerprint attribute, in any letter case or spacing, must be in the one
// standard form. A browser can accept a line the signed text would not read the same way, so it is refused.
const FINGERPRINT_LINE = /^\s*a\s*=\s*fingerprint/i;
const FINGERPRINT_STANDARD = /^a=fingerprint:(sha-256|sha-384|sha-512) ([0-9A-F]{2}(?::[0-9A-F]{2})+)$/;

/**
 * The sorted DTLS fingerprints of an SDP string. Throws when a fingerprint line is not standard or none is there.
 */
export function extractSdpFingerprints(sdp) {
  const fps = [];
  for (const line of String(sdp || '').split(/\r?\n/)) {
    if (!FINGERPRINT_LINE.test(line)) continue;
    const m = line.match(FINGERPRINT_STANDARD);
    if (!m) {
      throw new E2eeSecurityError('SDP has a DTLS fingerprint line that is not in the standard form', 'SDP_FINGERPRINT_MALFORMED');
    }
    fps.push(`${m[1]} ${m[2]}`);
  }
  const unique = [...new Set(fps)].sort();
  if (unique.length === 0) {
    throw new E2eeSecurityError('SDP contains no DTLS a=fingerprint attribute', 'SDP_FINGERPRINT_MISSING');
  }
  return unique;
}

const nonEmpty = (value) => typeof value === 'string' && value.trim() !== '';

function checkSigningFields({ direction, fromActor, toActor, kind, connId, offerSig }) {
  if (direction !== 'offer' && direction !== 'answer') {
    throw new E2eeSecurityError('direction must be offer or answer', 'SDP_DIRECTION_INVALID');
  }
  checkKind(kind);
  if (!nonEmpty(fromActor) || !nonEmpty(toActor)) throw new E2eeSecurityError('both actors are required to sign SDP', 'SDP_INVALID_ACTOR');
  if (!nonEmpty(connId)) throw new E2eeSecurityError('a connection id is required to sign SDP', 'SDP_INVALID_CONNECTION');
  if (direction === 'answer' && !nonEmpty(offerSig)) {
    throw new E2eeSecurityError('an answer must name the offer it answers', 'SDP_ANSWER_WITHOUT_OFFER');
  }
}

function checkKind(kind) {
  if (!CONNECTION_KINDS.includes(kind)) {
    throw new E2eeSecurityError(`connection kind must be one of ${CONNECTION_KINDS.join(', ')}`, 'SDP_KIND_UNKNOWN');
  }
}

// The exact text that is signed. JSON keeps every field's edges unambiguous.
function signedTranscript({ roomId, fromActor, toActor, direction, kind, connId, offerSig, sdp }) {
  return JSON.stringify([roomId, fromActor, toActor, direction, kind, connId, offerSig, sdp]);
}

// The one signature of an offer or answer, used both to sign and to check.
async function sdpSignature(keys, { direction, fromActor, toActor, kind, connId, offerSig, sdp }) {
  const sdpText = String(sdp || '');
  extractSdpFingerprints(sdpText);
  const transcript = signedTranscript({
    roomId: keys.room_id,
    fromActor,
    toActor,
    direction,
    kind,
    connId,
    offerSig,
    sdp: sdpText,
  });
  const sigBuf = await globalThis.crypto.subtle.sign('HMAC', keys.k_sdp_sign_key, encoder.encode(transcript));
  return bytesToB64Url(new Uint8Array(sigBuf));
}

/**
 * Sign one offer or answer. An answer names the offer it answers by that offer's `sdp_sig`.
 * Returns `{ sdp_sig }` (base64url HMAC-SHA256).
 */
export async function signSdpMessage({ keys, direction, fromActor, toActor, kind, connId, offerSig = null, sdp }) {
  const sig = direction === 'answer' ? offerSig : null;
  checkSigningFields({ direction, fromActor, toActor, kind, connId, offerSig: sig });
  return { sdp_sig: await sdpSignature(keys, { direction, fromActor, toActor, kind, connId, offerSig: sig, sdp }) };
}

/**
 * Check an offer or answer BEFORE setRemoteDescription. `selfActor` is this page's actor id; `expectOfferSig`
 * is the `sdp_sig` of the offer this page sent and still waits on (answers only).
 * Throws an E2eeSecurityError with a code saying what was wrong. Returns `{ verified, kind, fingerprints }`.
 */
export async function verifySdpMessage({
  keys,
  direction,
  fromActor,
  toActor,
  selfActor,
  kind,
  connId,
  offerSig = null,
  expectOfferSig = null,
  sdp,
  sdpSig,
}) {
  if (!nonEmpty(sdpSig)) throw new E2eeSecurityError('missing SDP signature', 'SDP_SIGNATURE_MISSING');
  if (fromActor === selfActor) throw new E2eeSecurityError('an offer or answer came back to its sender', 'SDP_REFLECTED');
  if (toActor !== selfActor) throw new E2eeSecurityError('this offer or answer is for someone else', 'SDP_NOT_FOR_ME');
  checkKind(kind);
  const sig = direction === 'answer' ? offerSig : null;
  if (direction === 'answer' && sig !== expectOfferSig) {
    throw new E2eeSecurityError('this answer is for an offer this page did not send', 'SDP_ANSWER_TO_OTHER_OFFER');
  }
  const expected = await sdpSignature(keys, { direction, fromActor, toActor, kind, connId, offerSig: sig, sdp });
  let presentedBytes;
  let expectedBytes;
  try {
    presentedBytes = b64UrlToBytes(sdpSig.trim());
    expectedBytes = b64UrlToBytes(expected);
  } catch {
    throw new E2eeSecurityError('malformed SDP signature', 'SDP_SIGNATURE_MISMATCH');
  }
  if (!constantTimeEqual(presentedBytes, expectedBytes)) {
    throw new E2eeSecurityError('SDP signature mismatch: the offer or answer was changed or forged', 'SDP_SIGNATURE_MISMATCH');
  }
  return { verified: true, kind, fingerprints: extractSdpFingerprints(String(sdp || '')) };
}

/**
 * Whether the extra frame lock (SFrame) is needed on a connection. Only a direct connection that both
 * sides say is direct skips it. Either side claiming a forwarded connection turns the lock on.
 */
export function sframeNeeded(localKind, remoteKind) {
  return !(localKind === 'p2p' && remoteKind === 'p2p');
}

/**
 * What this page has taken from each connection's offers. An offer counts as used only once its answer
 * exists, so an offer that was ignored or failed can still be processed when it comes again.
 *   admitOffer -> 'process' (act on it now; the caller then calls finishOffer or abandonOffer),
 *                 'resend' (already answered: send answerFor() again), 'busy' (being answered now: ignore).
 *   Throws SDP_OFFER_REPLAYED for an offer superseded by a newer one, SDP_CONNECTION_CLOSED after close.
 */
export class SdpOfferLedger {
  constructor() {
    /** @type {Map<string, { current: string | null, answer: unknown, inFlight: boolean, earlier: Set<string>, closed: boolean }>} */
    this.connections = new Map();
  }

  #conn(connId) {
    let conn = this.connections.get(connId);
    if (!conn) {
      conn = { current: null, answer: null, inFlight: false, earlier: new Set(), closed: false };
      this.connections.set(connId, conn);
    }
    return conn;
  }

  admitOffer(connId, offerSig) {
    const conn = this.#conn(connId);
    if (conn.closed) throw new E2eeSecurityError('this connection has ended', 'SDP_CONNECTION_CLOSED');
    if (offerSig === conn.current) {
      if (conn.answer !== null) return 'resend';
      if (conn.inFlight) return 'busy';
      conn.inFlight = true;
      return 'process';
    }
    if (conn.earlier.has(offerSig)) throw new E2eeSecurityError('an offer that was already replaced came back', 'SDP_OFFER_REPLAYED');
    if (conn.current !== null) conn.earlier.add(conn.current);
    conn.current = offerSig;
    conn.answer = null;
    conn.inFlight = true;
    return 'process';
  }

  answerFor(connId, offerSig) {
    const conn = this.connections.get(connId);
    return conn && conn.current === offerSig ? conn.answer : null;
  }

  finishOffer(connId, offerSig, answer) {
    const conn = this.#conn(connId);
    if (conn.current !== offerSig) return;
    conn.answer = answer;
    conn.inFlight = false;
  }

  abandonOffer(connId, offerSig) {
    const conn = this.#conn(connId);
    if (conn.current === offerSig) conn.inFlight = false;
  }

  closeConnection(connId) {
    const conn = this.#conn(connId);
    conn.closed = true;
    conn.earlier.clear();
    conn.answer = null;
  }
}

/**
 * Which connection an incoming offer belongs to, given the connection this page has with that person.
 * An offer for another connection never ends a working one from the same page session. It replaces the
 * connection only when the person has a new session, or when ours is no longer connected.
 *   'open' (none yet), 'use' (the same connection), 'refuse' (a working connection stays), 'replace'.
 */
export function offerConnectionAction({ current, sessionId, connId, connected }) {
  if (!current) return 'open';
  if (current.connId === connId && current.session === sessionId) return 'use';
  if (current.session === sessionId && connected) return 'refuse';
  return 'replace';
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
  // RFC 9605 bit layout for the 1-byte config header:
  // bit 7: X (extended KID flag)
  // bits 6..4: K (3 bits: KID if X=0, else (KID_len - 1))
  // bit 3: Y (extended CTR flag)
  // bits 2..0: C (3 bits: CTR if Y=0, else (CTR_len - 1))
  const cfg = (x << 7) | (kBits << 4) | (y << 3) | cBits;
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
 * Parse fragment-only join secrets (`#t=<cap_token>&k=<e2ee_key>[&f=<fingerprint of the host's key>][&m=host]`).
 */
export function parseJoinFragment(hashStr) {
  const clean = String(hashStr || '').replace(/^#/, '');
  const params = new URLSearchParams(clean);
  return {
    token: params.get('t') || '',
    e2ee_key: params.get('k') || '',
    host_fingerprint: params.get('f') || '',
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

/**
 * Whether a room message may be used. In a room with a key, only a sealed message is.
 * Applies to the event stream, DataChannels and snapshots alike.
 */
export function overlayWireAccepted({ keyed, sealed }) {
  return !keyed || Boolean(sealed);
}

/**
 * The board items a person placed. `made_by` is the owner. `layer_path` is the active layer when the
 * item was placed (screen-layer-host index.ts putItem), so it does not say who made the item.
 */
export function itemsMadeBy(items, actorId) {
  return (items || []).filter((item) => item.made_by === actorId);
}
