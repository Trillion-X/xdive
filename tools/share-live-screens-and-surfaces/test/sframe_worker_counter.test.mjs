// tools/share-live-screens-and-surfaces/test/sframe_worker_counter.test.mjs
//
// The real do-work/sframe_worker.mjs, loaded as a Worker in headless Chromium and driven through its
// own messages (configure, revoke, pipe). No test hooks in the product file. Every encrypt stream in
// the page uses the one room key, so the SFrame counter (the nonce source) must never repeat.
//
// Needs playwright-core: set XDIVE_PLAYWRIGHT_FROM to a package.json that resolves it (the test skips
// with a reason when it cannot).

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  decodeSframeHeader,
  deriveRoomKeys,
  generateE2eeRootKey,
  sframeEncryptFrame,
} from '../do-work/e2ee_crypto.mjs';

const DO_WORK = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../do-work');
const ROOM = 'room-counter-test';
const FRAME = 30;

function loadChromium() {
  const from = process.env.XDIVE_PLAYWRIGHT_FROM;
  const attempts = [];
  if (from) attempts.push(() => createRequire(path.resolve(from))('playwright-core'));
  attempts.push(() => createRequire(import.meta.url)('playwright-core'));
  for (const attempt of attempts) {
    try {
      return attempt().chromium;
    } catch {
      // try the next location
    }
  }
  return null;
}
const chromium = loadChromium();
const SKIP = chromium ? false : 'playwright-core not found: set XDIVE_PLAYWRIGHT_FROM to a package.json that resolves it';

// Serves the page and the do-work files the worker imports (./e2ee_crypto.mjs) from one origin.
async function serveDoWork() {
  const server = http.createServer((req, res) => {
    const name = decodeURIComponent(new URL(req.url, 'http://local').pathname);
    if (name === '/') {
      res.writeHead(200, { 'content-type': 'text/html' });
      res.end('<!doctype html><meta charset="utf-8"><title>sframe worker</title>');
      return;
    }
    const file = path.join(DO_WORK, path.basename(name));
    if (!fs.existsSync(file)) {
      res.writeHead(404);
      res.end();
      return;
    }
    res.writeHead(200, { 'content-type': 'text/javascript' });
    res.end(fs.readFileSync(file));
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  return {
    url: `http://127.0.0.1:${server.address().port}`,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

// Page-side helpers. Frames cross the worker boundary as plain number arrays.
const PAGE_HELPERS = () => {
  // Every wait has its own limit, and says what it waited for. A worker error is kept for the message.
  const within = (promise, ms, what) => Promise.race([
    promise,
    new Promise((_, reject) => setTimeout(() => reject(new Error(`${what}: no answer in ${ms / 1000} s; worker errors: ${JSON.stringify(window.sf.errors)}`)), ms)),
  ]);
  window.sf = {
    errors: [],
    within,
    makeWorker() {
      const w = new Worker('/sframe_worker.mjs', { type: 'module' });
      w.addEventListener('error', (e) => window.sf.errors.push(String(e.message || e)));
      w.addEventListener('messageerror', () => window.sf.errors.push('messageerror'));
      return w;
    },
    configure(w, roomId, rootKey) {
      return within(new Promise((resolve, reject) => {
        const onMsg = (e) => {
          if (e.data?.type !== 'sframe.configured') return;
          w.removeEventListener('message', onMsg);
          if (e.data.ok) resolve();
          else reject(new Error(e.data.error || 'configure failed'));
        };
        w.addEventListener('message', onMsg);
        w.postMessage({ type: 'configure', room_id: roomId, root_key: rootKey, key_id: 0 });
      }), 15000, 'configure the worker');
    },
    revoke(w) {
      w.postMessage({ type: 'revoke' });
    },
    // Runs one pipe stream in the worker: `inputs` are frames (arrays of bytes); returns the frames
    // that came out, as arrays of bytes. A frame the worker drops is missing from the result.
    async run(w, operation, inputs) {
      const inp = new TransformStream();
      const out = new TransformStream();
      w.postMessage({ type: 'pipe', operation, readable: inp.readable, writable: out.writable }, [inp.readable, out.writable]);
      const writer = inp.writable.getWriter();
      const reader = out.readable.getReader();
      const got = [];
      const reading = (async () => {
        for (;;) {
          const { value, done } = await reader.read();
          if (done) return;
          got.push(Array.from(new Uint8Array(value.data)));
        }
      })();
      await window.sf.within((async () => {
        for (const arr of inputs) await writer.write({ data: new Uint8Array(arr).buffer });
        await writer.close();
      })(), 20000, `pipe ${operation}: the worker did not take every frame`);
      await window.sf.within(reading, 20000, `pipe ${operation}: the worker did not close its output`);
      return got;
    },
    plainFrames(n, size) {
      return Array.from({ length: n }, (_, i) => Array.from({ length: size }, (_, j) => (i * 7 + j) & 255));
    },
  };
};

async function withWorkerPage(fn) {
  const server = await serveDoWork();
  const browser = await chromium.launch({ headless: true });
  try {
    const page = await browser.newPage();
    await page.goto(`${server.url}/`);
    await page.evaluate(PAGE_HELPERS);
    return await fn(page, server.url);
  } finally {
    await browser.close().catch(() => {});
    await server.close();
  }
}

// The SFrame counter in a sealed frame (decoded the same way the receiving side decodes it).
function counterOf(bytes) {
  return decodeSframeHeader(Uint8Array.from(bytes)).counter;
}

test('a. encrypt, decrypt, then a new track on the same worker: no counter repeats', { timeout: 120000, skip: SKIP }, async () => {
  const rootKey = generateE2eeRootKey();
  await withWorkerPage(async (page) => {
    const plain = await page.evaluate(() => sf.plainFrames(200, 30));
    const sealed1 = await page.evaluate(async ({ rootKey, ROOM }) => {
      window.w = sf.makeWorker();
      await sf.configure(window.w, ROOM, rootKey);
      return sf.run(window.w, 'encrypt', sf.plainFrames(200, 30));
    }, { rootKey, ROOM });
    assert.equal(sealed1.length, 200, 'stream 1 sealed every frame');

    // Decrypt side on the same worker: the frames come back to the plain bytes.
    const opened = await page.evaluate(async (frames) => sf.run(window.w, 'decrypt', frames), sealed1);
    assert.equal(opened.length, 200, 'decrypt returned every frame');
    assert.deepEqual(opened, plain, 'decrypt gives back the original frames');

    // A new track: the page configures the worker again (what RTCRtpScriptTransform does per transform).
    await page.evaluate(async ({ rootKey, ROOM }) => sf.configure(window.w, ROOM, rootKey), { rootKey, ROOM });
    const sealed2 = await page.evaluate(() => sf.run(window.w, 'encrypt', sf.plainFrames(200, 30)));
    assert.equal(sealed2.length, 200, 'stream 2 sealed every frame');
    await page.evaluate(() => window.w.terminate());

    const counters = [...sealed1, ...sealed2].map(counterOf);
    const repeats = counters.length - new Set(counters).size;
    assert.equal(repeats, 0, `${repeats} counters repeated across the two streams`);
  });
});

test('b. two workers in one room do not start at the same counter', { timeout: 120000, skip: SKIP }, async () => {
  const rootKey = generateE2eeRootKey();
  await withWorkerPage(async (page) => {
    const { a, b } = await page.evaluate(async ({ rootKey, ROOM }) => {
      window.wa = sf.makeWorker();
      window.wb = sf.makeWorker();
      await sf.configure(window.wa, ROOM, rootKey);
      await sf.configure(window.wb, ROOM, rootKey);
      return {
        a: await sf.run(window.wa, 'encrypt', sf.plainFrames(100, 30)),
        b: await sf.run(window.wb, 'encrypt', sf.plainFrames(100, 30)),
      };
    }, { rootKey, ROOM });
    await page.evaluate(() => { window.wa.terminate(); window.wb.terminate(); });
    const ca = a.map(counterOf);
    const cb = b.map(counterOf);
    assert.notEqual(ca[0], cb[0], `both workers start at ${ca[0]}`);
    const overlap = ca.filter((c) => cb.includes(c)).length;
    assert.equal(overlap, 0, `${overlap} counters are shared by the two workers`);
  });
});

test('c. revoke, then configure: the counter does not go back', { timeout: 120000, skip: SKIP }, async () => {
  const rootKey = generateE2eeRootKey();
  await withWorkerPage(async (page) => {
    const { before, after } = await page.evaluate(async ({ rootKey, ROOM }) => {
      window.w = sf.makeWorker();
      await sf.configure(window.w, ROOM, rootKey);
      const before = await sf.run(window.w, 'encrypt', sf.plainFrames(50, 30));
      sf.revoke(window.w);
      await sf.configure(window.w, ROOM, rootKey);
      const after = await sf.run(window.w, 'encrypt', sf.plainFrames(1, 30));
      return { before, after };
    }, { rootKey, ROOM });
    await page.evaluate(() => window.w.terminate());
    assert.equal(before.length, 50);
    assert.equal(after.length, 1);
    const last = counterOf(before[before.length - 1]);
    const next = counterOf(after[0]);
    assert.ok(next > last, `after revoke and configure the counter is ${next}, not above ${last}`);
  });
});

test('d1. a frame with a counter above 2^32 decrypts in the real worker', { timeout: 120000, skip: SKIP }, async () => {
  const rootKey = generateE2eeRootKey();
  const keys = await deriveRoomKeys(rootKey, ROOM);
  const payload = Array.from({ length: FRAME }, (_, j) => (j * 11) & 255);
  const sealed = [];
  for (const counter of [2 ** 32 + 1, 2 ** 32 + 12345, 2 ** 40 + 7]) {
    const out = await sframeEncryptFrame({ keys, keyId: 0, counter, payload: Uint8Array.from(payload) });
    sealed.push(Array.from(out));
  }
  await withWorkerPage(async (page) => {
    const opened = await page.evaluate(async ({ rootKey, ROOM, sealed }) => {
      window.w = sf.makeWorker();
      await sf.configure(window.w, ROOM, rootKey);
      return sf.run(window.w, 'decrypt', sealed);
    }, { rootKey, ROOM, sealed });
    await page.evaluate(() => window.w.terminate());
    assert.equal(opened.length, sealed.length, 'every high-counter frame decrypted');
    for (const p of opened) assert.deepEqual(p, payload);
  });
});

test('d2. the worker itself counts above 2^32 (random start below 2^52)', { timeout: 120000, skip: SKIP }, async () => {
  const rootKey = generateE2eeRootKey();
  await withWorkerPage(async (page) => {
    const sealed = await page.evaluate(async ({ rootKey, ROOM }) => {
      window.w = sf.makeWorker();
      await sf.configure(window.w, ROOM, rootKey);
      return sf.run(window.w, 'encrypt', sf.plainFrames(20, 30));
    }, { rootKey, ROOM });
    await page.evaluate(() => window.w.terminate());
    const low = sealed.map(counterOf).filter((c) => c <= 2 ** 32);
    assert.deepEqual(low, [], `${low.length} of 20 counters were 2^32 or below`);
  });
});

test('e. every frame starts with an even byte, so a VP8 receiver can find a keyframe (100 workers)', { timeout: 120000, skip: SKIP }, async () => {
  // One start in 16 below 2^52 takes 6 bytes, so 100 workers catch a wrong range 998 times in 1000.
  const rootKey = generateE2eeRootKey();
  await withWorkerPage(async (page) => {
    const sealed = await page.evaluate(async ({ rootKey, ROOM }) => {
      const all = [];
      for (let i = 0; i < 100; i += 1) {
        const w = sf.makeWorker();
        await sf.configure(w, ROOM, rootKey);
        all.push(await sf.run(w, 'encrypt', sf.plainFrames(5, 30)));
        w.terminate();
      }
      return all;
    }, { rootKey, ROOM });
    assert.equal(sealed.flat().length, 500);
    const odd = sealed.filter((frames) => frames.some((f) => f[0] % 2 === 1)).length;
    assert.equal(odd, 0, `${odd} of 100 workers send frames that never read as a keyframe`);
    const small = sealed.map((frames) => counterOf(frames[0])).filter((c) => c < 2 ** 48 || c >= 2 ** 52);
    assert.deepEqual(small, [], 'every start is between 2^48 and 2^52');
  });
});
