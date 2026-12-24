// The key a person proves who they are with. Runs the same in Node and in browsers.
//
// A link only shows that someone was invited: every guest holds it. So each person also signs with a key of their
// own, and a link carries the fingerprint of the host's key. A guest who answers as the host is then found out
// with no server to ask.
//
//   key          ECDSA P-256, made so that page code can sign with it and never read it
//   public key   the 65-byte uncompressed point (WebCrypto `raw`, CryptoKit `x963Representation`)
//   fingerprint  SHA-256 of those 65 bytes, base64url: 43 characters
//   signature    r || s, 64 bytes (CryptoKit `rawRepresentation`, ring `ECDSA_P256_SHA256_FIXED`)
//
// What is signed always says what it is for, so a signature made for one purpose is never good for another.

import { bytesToB64Url, b64UrlToBytes, constantTimeEqual, E2eeSecurityError } from './e2ee_crypto.mjs';

const CURVE = { name: 'ECDSA', namedCurve: 'P-256' };
const SIGN = { name: 'ECDSA', hash: 'SHA-256' };
const LABEL = 'xdive-person-v1';
const subtle = () => globalThis.crypto.subtle;

export async function newPersonKey() {
  const pair = await subtle().generateKey(CURVE, false, ['sign', 'verify']);
  const raw = new Uint8Array(await subtle().exportKey('raw', pair.publicKey));
  return { privateKey: pair.privateKey, publicKey: bytesToB64Url(raw), fingerprint: await fingerprintOf(bytesToB64Url(raw)) };
}

export async function fingerprintOf(publicKey) {
  return bytesToB64Url(new Uint8Array(await subtle().digest('SHA-256', pointOf(publicKey))));
}

function pointOf(publicKey) {
  const point = b64UrlToBytes(publicKey);
  if (point.length !== 65 || point[0] !== 4) throw new E2eeSecurityError('not a P-256 public key', 'PERSON_KEY_MALFORMED');
  return point;
}

// Each part is its length in bytes (4 bytes, big-endian) and then its UTF-8 text. Every language writes this the same
// way, which JSON does not promise. `about` is a list of texts; whoever checks builds the same list themselves.
function signedText(purpose, about) {
  if (!purpose || !Array.isArray(about) || ![purpose, ...about].every((part) => typeof part === 'string')) {
    throw new E2eeSecurityError('a signature needs a purpose and a list of texts', 'PERSON_STATEMENT_INVALID');
  }
  const parts = [LABEL, purpose, ...about].map((part) => new TextEncoder().encode(part));
  const out = new Uint8Array(parts.reduce((size, part) => size + 4 + part.length, 0));
  let at = 0;
  for (const part of parts) {
    new DataView(out.buffer).setUint32(at, part.length);
    out.set(part, at + 4);
    at += 4 + part.length;
  }
  return out;
}

export async function signAsPerson(key, purpose, about) {
  return bytesToB64Url(new Uint8Array(await subtle().sign(SIGN, key.privateKey, signedText(purpose, about))));
}

/** True only when the holder of `publicKey` signed exactly this, for this purpose. Bad input is a no, not an error. */
export async function personSigned(publicKey, purpose, about, signature) {
  const text = signedText(purpose, about);
  try {
    const key = await subtle().importKey('raw', pointOf(publicKey), CURVE, false, ['verify']);
    const bytes = b64UrlToBytes(signature);
    return bytes.length === 64 && (await subtle().verify(SIGN, key, bytes, text));
  } catch {
    return false;
  }
}

/** True when `publicKey` is the one a link was made for. */
export async function isPersonInLink(publicKey, fingerprint) {
  try {
    return constantTimeEqual(b64UrlToBytes(await fingerprintOf(publicKey)), b64UrlToBytes(fingerprint));
  } catch {
    return false;
  }
}

// An offer or answer is already signed with the link's key over the room, both people, the connection, the offer it
// answers and the exact connection details (`sdp_sig` in e2ee_crypto.mjs). Signing that signature covers all of it.
// Check `sdp_sig` first: on its own this says who signed, not what the details are.
export const signConnection = (key, roomId, sdpSig) => signAsPerson(key, 'connection', [roomId, sdpSig]);
export const connectionSignedBy = (publicKey, roomId, sdpSig, signature) => personSigned(publicKey, 'connection', [roomId, sdpSig], signature);

/** What goes beside `sdp_sig` in an offer or answer to say whose it is. Nothing where this person has no key. */
export async function connectionProof(key, roomId, sdpSig) {
  return key && sdpSig ? { person_key: key.publicKey, person_sig: await signConnection(key, roomId, sdpSig) } : {};
}

/**
 * Whose offer or answer this is, checked after its `sdp_sig`. The host must prove it when the link says who the host is.
 * Anyone else may leave it out (older apps and pages do), but what is given must be right.
 * Returns the fingerprint of the key that signed, or null. Throws an E2eeSecurityError.
 */
export async function checkConnectionProof({ roomId, message, hostId, hostFingerprint }) {
  const { from_actor: from, sdp_sig: sdpSig, person_key: key, person_sig: signature } = message;
  const isSigned = Boolean(key || signature);
  if (isSigned && !(await connectionSignedBy(key, roomId, sdpSig, signature))) {
    throw new E2eeSecurityError('the signature is not from the key beside it', 'PERSON_SIGNATURE_WRONG');
  }
  if (hostFingerprint && from === hostId && !(isSigned && await isPersonInLink(key, hostFingerprint))) {
    throw new E2eeSecurityError('this is not the host the link was made by', 'HOST_NOT_PROVED');
  }
  return isSigned ? fingerprintOf(key) : null;
}

/**
 * This person's key for one host: a different key for each, so two hosts cannot find out they know the same person.
 * `kept` is false when this browser keeps nothing (some private windows): the key then lasts for this visit only.
 */
export async function myKeyFor(hostFingerprint, store = browserKeyStore()) {
  const fresh = await newPersonKey();
  try {
    return { ...(await store.keepFirst(hostFingerprint, fresh)), kept: true };
  } catch {
    return { ...fresh, kept: false };
  }
}

/** Keys in the browser's own database, which holds a key without ever showing its bytes. */
export function browserKeyStore(name = 'xdive-person-keys') {
  const done = (request) => new Promise((resolve, reject) => {
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error);
    request.onblocked = () => reject(new Error('blocked'));
  });
  return {
    // One transaction, so two tabs opened together end up with the same key.
    async keepFirst(id, fresh) {
      const opening = globalThis.indexedDB.open(name, 1);
      opening.onupgradeneeded = () => opening.result.createObjectStore('keys');
      const db = await done(opening);
      try {
        const change = db.transaction('keys', 'readwrite');
        const finished = new Promise((resolve, reject) => {
          change.oncomplete = resolve;
          change.onabort = () => reject(change.error);
        });
        finished.catch(() => {});
        const keys = change.objectStore('keys');
        const had = await done(keys.get(id));
        if (!had) keys.put(fresh, id);
        await finished;
        return had || fresh;
      } finally {
        db.close();
      }
    },
  };
}
