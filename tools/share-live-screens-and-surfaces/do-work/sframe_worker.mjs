// tools/share-live-screens-and-surfaces/do-work/sframe_worker.mjs
//
// Dedicated WebWorker implementing RFC 9605 SFrame (AES-128-GCM) over W3C
// `RTCRtpScriptTransform` for zero-knowledge E2EE WebRTC video/audio frames across
// direct P2P, TURN relays, and LiveKit SFUs.

import { deriveRoomKeys, sframeEncryptFrame, sframeDecryptFrame } from './e2ee_crypto.mjs';

let activeKeys = null;
let keyId = 0;
let frameCounter = 0;

async function configure({ room_id, root_key, key_id = 0 }) {
  if (!room_id || !root_key) {
    activeKeys = null;
    return;
  }
  activeKeys = await deriveRoomKeys(root_key, room_id);
  keyId = Number(key_id) || 0;
  frameCounter = 0;
}

function createTransformStream(operation) {
  return new TransformStream({
    async transform(encodedFrame, controller) {
      if (!activeKeys) {
        // Fail-closed: never emit unencrypted media when E2EE is expected
        return;
      }
      const raw = new Uint8Array(encodedFrame.data);
      if (raw.length === 0) return;

      if (operation === 'encrypt') {
        try {
          frameCounter += 1;
          const sealed = await sframeEncryptFrame({
            keys: activeKeys,
            keyId,
            counter: frameCounter,
            payload: raw,
          });
          encodedFrame.data = sealed.buffer.slice(sealed.byteOffset, sealed.byteOffset + sealed.byteLength);
          controller.enqueue(encodedFrame);
        } catch (err) {
          self.postMessage({ type: 'sframe.error', operation: 'encrypt', error: err?.message || 'encrypt failed' });
        }
      } else {
        try {
          const { plaintext } = await sframeDecryptFrame({
            keys: activeKeys,
            frameBytes: raw,
          });
          encodedFrame.data = plaintext.buffer.slice(plaintext.byteOffset, plaintext.byteOffset + plaintext.byteLength);
          controller.enqueue(encodedFrame);
        } catch (err) {
          // Drop frames that fail AEAD authentication (fail-closed)
          self.postMessage({ type: 'sframe.error', operation: 'decrypt', error: err?.message || 'decrypt failed' });
        }
      }
    },
  });
}

// Standard W3C RTCRtpScriptTransform entrypoint
self.onrtctransform = (event) => {
  const transformer = event.transformer;
  const opts = transformer.options || {};
  const operation = opts.operation === 'encrypt' ? 'encrypt' : 'decrypt';
  const ready = opts.room_id && opts.root_key
    ? configure({ room_id: opts.room_id, root_key: opts.root_key, key_id: opts.key_id || 0 })
    : Promise.resolve();

  ready
    .then(() => {
      const transform = createTransformStream(operation);
      return transformer.readable.pipeThrough(transform).pipeTo(transformer.writable);
    })
    .catch((err) => {
      self.postMessage({ type: 'sframe.error', operation, error: err?.message || 'transform failed' });
    });
};

// Control messages & legacy encoded streams fallback
self.onmessage = async (event) => {
  const msg = event.data || {};
  if (msg.type === 'configure') {
    try {
      await configure(msg);
      self.postMessage({ type: 'sframe.configured', ok: true, key_id: keyId });
    } catch (err) {
      self.postMessage({ type: 'sframe.configured', ok: false, error: err?.message || 'configure failed' });
    }
  } else if (msg.type === 'revoke') {
    activeKeys = null;
    frameCounter = 0;
  } else if (msg.type === 'pipe' && msg.readable && msg.writable) {
    const operation = msg.operation === 'encrypt' ? 'encrypt' : 'decrypt';
    const transform = createTransformStream(operation);
    msg.readable.pipeThrough(transform).pipeTo(msg.writable).catch(() => {});
  }
};
