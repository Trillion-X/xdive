// tools/share-live-screens-and-surfaces/test/browser-room.test.mjs
//
// Real-browser proof for live share rooms. Chromium is driven through playwright-core
// (set XDIVE_PLAYWRIGHT_FROM to a package.json that can resolve it; the test skips with a
// clear reason when it cannot). The relay is this folder's signal server behind HTTPS on
// 127.0.0.1, reached as relay.xdive.test through Chromium's host resolver, so the origin is a
// normal public HTTPS origin and the invite flow behaves as it does in production.
//
// Four browser contexts per room: host 1280x800, guest phone 390x844 (touch), guest tablet
// 820x1180, late joiner 1024x768. Fake camera and fake screen capture are used, so every
// "picture" check reads real decoded frames: videoWidth > 0 and currentTime moving.
// Drawings are checked on screenshots: the ink is the pixels that changed in the picture
// rectangle and are red, and its centroid is compared as a fraction of the picture.
//
// Set XDIVE_TEST_SHOTS=/some/dir to keep the screenshots of every browser.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import https from 'node:https';
import net from 'node:net';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { createSignalServer } from '../do-work/signal_server.mjs';

const RELAY_HOST = 'relay.xdive.test';
const LAUNCH_ARGS = [
  '--use-fake-ui-for-media-stream',
  '--use-fake-device-for-media-stream',
  '--auto-select-desktop-capture-source=Entire screen',
  '--autoplay-policy=no-user-gesture-required',
  '--ignore-certificate-errors',
  `--host-resolver-rules=MAP ${RELAY_HOST} 127.0.0.1`,
  '--disable-features=WebRtcHideLocalIpsWithMdns',
];
const DESKTOP = { width: 1280, height: 800 };
const PHONE = { width: 390, height: 844 };
const TABLET = { width: 820, height: 1180 };
const LATE = { width: 1024, height: 768 };
const COMPUTER = { width: 1440, height: 900 };
const SHOTS = process.env.XDIVE_TEST_SHOTS || null;
const TOLERANCE = 0.03;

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

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function until(fn, { timeout = 10000, every = 250 } = {}) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    let ok = false;
    try {
      ok = await fn();
    } catch {
      ok = false;
    }
    if (ok) return ok;
    await sleep(every);
  }
  return false;
}

let tlsMaterial = null;
function makeCert() {
  if (tlsMaterial) return tlsMaterial;
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'xdive-relay-'));
  const key = path.join(dir, 'key.pem');
  const cert = path.join(dir, 'cert.pem');
  execFileSync(
    'openssl',
    ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', key, '-out', cert, '-days', '2',
      '-subj', `/CN=${RELAY_HOST}`, '-addext', `subjectAltName=DNS:${RELAY_HOST}`],
    { stdio: 'ignore' },
  );
  tlsMaterial = { key: fs.readFileSync(key), cert: fs.readFileSync(cert) };
  return tlsMaterial;
}

async function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.once('error', reject);
    s.listen(0, '127.0.0.1', () => {
      const { port } = s.address();
      s.close(() => resolve(port));
    });
  });
}

async function startRelay() {
  const port = await freePort();
  const origin = `https://${RELAY_HOST}:${port}`;
  const signal = createSignalServer({ publicUrl: origin });
  const tls = makeCert();
  const server = https.createServer({ key: tls.key, cert: tls.cert }, (req, res) => signal.server.emit('request', req, res));
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, '127.0.0.1', resolve);
  });
  return {
    origin,
    signal,
    async close() {
      for (const set of signal.sseClients.values()) {
        for (const client of set) {
          clearInterval(client.keepalive);
          try { client.res.end(); } catch {}
        }
      }
      server.closeAllConnections();
      server.close();
      await signal.close().catch(() => {});
    },
  };
}

// Runs inside every page before its own scripts: records each RTCPeerConnection and each
// display-capture stream so tests can read real inbound frame counts and simulate "Stop sharing".
function spyInit() {
  window.__pcs = [];
  // Test page only: one running AudioContext keeps headless Chromium's audio output pumped. Without it,
  // a received stream can stall for a second or two in playout while packets keep arriving (seen in
  // voice 3 as a receiver reading silence right after a mute). Real pages are not affected by this.
  try { window.__keepAudio = new AudioContext(); window.__keepAudio.resume?.(); } catch {}
  const RPC = window.RTCPeerConnection;
  if (RPC) {
    window.RTCPeerConnection = class extends RPC {
      constructor(...args) {
        super(...args);
        window.__pcs.push(this);
      }
    };
  }
  const md = navigator.mediaDevices;
  if (md && md.getDisplayMedia) {
    const original = md.getDisplayMedia.bind(md);
    md.getDisplayMedia = async (...args) => {
      const stream = await original(...args);
      (window.__shares = window.__shares || []).push(stream);
      return stream;
    };
  }
}

async function openRoom(relay, { hostName = 'Ana Host' } = {}) {
  const created = relay.signal.createRoom(
    { host_actor: 'ana-host', host_computer_id: 'ana-mac', display_name: hostName },
    relay.origin,
  );
  return {
    roomId: created.room.room_id,
    hostUrl: created.host_url,
    hostToken: created.host_token,
    room: created.room,
  };
}

async function newPerson(browser, relay, name, viewport, { mobile = false } = {}) {
  const context = await browser.newContext({
    viewport,
    isMobile: mobile,
    hasTouch: mobile,
    ignoreHTTPSErrors: true,
  });
  await context.grantPermissions(['clipboard-read', 'clipboard-write'], { origin: relay.origin });
  await context.addInitScript(spyInit);
  const page = await context.newPage();
  const errors = [];
  page.on('pageerror', (e) => errors.push(`${name}: ${e.message}`));
  page.on('console', (m) => {
    if (m.type() === 'error') errors.push(`${name}: ${m.text()}`);
  });
  return { name, context, page, errors };
}

async function inviteByHost(host, guestName, acl = 'draw') {
  await host.page.bringToFront();
  await host.page.evaluate(() => navigator.clipboard.writeText('').catch(() => {}));
  host.page.once('dialog', (d) => d.accept(guestName));
  await host.page.click(acl === 'view' ? '#btnCopyViewLink' : '#btnCopyDrawLink');
  const copied = await until(
    () => host.page.evaluate((name) => (document.getElementById('toast')?.textContent || '').includes(`Copied invite for ${name}`), guestName),
    { timeout: 8000 },
  );
  assert.ok(copied, `host copied an invite for ${guestName}`);
  const link = await host.page.evaluate(() => navigator.clipboard.readText());
  assert.match(link, /#t=.+&k=/, 'the copied invite carries the join token and the room key');
  return link;
}

async function waitPeers(page, count, timeout = 15000) {
  return until(
    () => page.evaluate((n) => document.querySelectorAll('#peerPresenceStrip [data-peer-id]').length >= n, count),
    { timeout, every: 300 },
  );
}

async function clickPlayIfNeeded(page) {
  await page.evaluate(() => {
    const b = document.getElementById('btnPlayVideo');
    if (b && !b.hidden) b.click();
  });
}

async function videoNow(page) {
  return page.evaluate(() => {
    const v = document.getElementById('remoteVideo');
    return { w: v.videoWidth, h: v.videoHeight, t: v.currentTime };
  });
}

async function isLive(page) {
  const a = await videoNow(page);
  if (!(a.w > 0 && a.h > 0)) return false;
  await sleep(700);
  const b = await videoNow(page);
  return b.w > 0 && b.t > a.t;
}

// Real pixels of the decoded remote picture: resolves true only when frames are decoding.
async function waitLive(page, timeout) {
  return until(async () => {
    await clickPlayIfNeeded(page);
    return isLive(page);
  }, { timeout, every: 200 });
}

async function shareScreen(page) {
  await page.bringToFront();
  await page.click('#btnShareSurface');
}

// The picture rectangle inside the stage (object-fit: contain). `dims` is the shared picture's
// pixel size; every page uses the host's size so the normalised positions are comparable.
async function pictureRect(page, dims = null) {
  return page.evaluate((d) => {
    const v = document.getElementById('remoteVideo');
    const stage = document.getElementById('stage').getBoundingClientRect();
    let w = d?.w || v.videoWidth;
    let h = d?.h || v.videoHeight;
    if (!(w > 0 && h > 0)) {
      w = 1920;
      h = 1080;
    }
    const s = Math.min(stage.width / w, stage.height / h);
    const rw = w * s;
    const rh = h * s;
    return { x: stage.left + (stage.width - rw) / 2, y: stage.top + (stage.height - rh) / 2, w: rw, h: rh };
  }, dims);
}

async function pictureSize(page) {
  return page.evaluate(() => {
    const v = document.getElementById('remoteVideo');
    return { w: v.videoWidth, h: v.videoHeight };
  });
}

async function shotB64(page, { hideVideo = true } = {}) {
  let style = null;
  if (hideVideo) {
    // Hide the picture and the pointers so only strokes are measured.
    style = await page.addStyleTag({ content: '#remoteVideo,#fallbackImg,[data-actor-cursor]{visibility:hidden !important}' });
  }
  const buf = await page.screenshot({ type: 'png' });
  if (style) await style.evaluate((n) => n.remove());
  return buf.toString('base64');
}

async function keepShot(page, name) {
  if (!SHOTS) return;
  fs.mkdirSync(SHOTS, { recursive: true });
  await page.screenshot({ path: path.join(SHOTS, `${name}.png`) });
}

// Ink = saturated pixels (any tool colour) inside the middle band of the picture that changed
// between two screenshots. The top and bottom 70-100 px are the toolbars and toasts, which are
// excluded. With colourOnly (a page with no earlier frame) the changed test is dropped.
function inkInPage({ a, b, rect, colourOnly = false }) {
  const load = (s) => new Promise((res, rej) => {
    const i = new Image();
    i.onload = () => res(i);
    i.onerror = () => rej(new Error('png decode failed'));
    i.src = `data:image/png;base64,${s}`;
  });
  return Promise.all([load(a), load(b)]).then(([ia, ib]) => {
    const w = ib.naturalWidth;
    const h = ib.naturalHeight;
    const cv = document.createElement('canvas');
    cv.width = w;
    cv.height = h;
    const g = cv.getContext('2d', { willReadFrequently: true });
    g.drawImage(ia, 0, 0);
    const da = g.getImageData(0, 0, w, h).data;
    g.drawImage(ib, 0, 0);
    const db = g.getImageData(0, 0, w, h).data;
    const x0 = Math.max(0, Math.floor(rect.x));
    const x1 = Math.min(w, Math.ceil(rect.x + rect.w));
    const y0 = Math.max(70, Math.floor(rect.y));
    const y1 = Math.min(h - 100, Math.ceil(rect.y + rect.h));
    let n = 0;
    let sx = 0;
    let sy = 0;
    for (let y = y0; y < y1; y += 1) {
      for (let x = x0; x < x1; x += 1) {
        const i = (y * w + x) * 4;
        const diff = Math.abs(da[i] - db[i]) + Math.abs(da[i + 1] - db[i + 1]) + Math.abs(da[i + 2] - db[i + 2]);
        const mx = Math.max(db[i], db[i + 1], db[i + 2]);
        const mn = Math.min(db[i], db[i + 1], db[i + 2]);
        if ((colourOnly || diff > 90) && mx - mn > 90) {
          n += 1;
          sx += x;
          sy += y;
        }
      }
    }
    return { n, cx: n ? sx / n : null, cy: n ? sy / n : null };
  });
}

// Red ink inside the picture on one frame (for a page with no earlier frame to diff against).
async function redInkNow(page, dims) {
  const rect = await pictureRect(page, dims);
  const shot = await shotB64(page);
  return page.evaluate(inkInPage, { a: shot, b: shot, rect, colourOnly: true });
}

async function inkNormalized(page, beforeB64, afterB64, dims) {
  const rect = await pictureRect(page, dims);
  const afterB = await shotB64(page);
  const ink = await page.evaluate(inkInPage, { a: beforeB64, b: afterB, rect });
  if (!ink.n || ink.n < 20) return { ok: false, n: ink.n, u: null, v: null };
  return { ok: true, n: ink.n, u: (ink.cx - rect.x) / rect.w, v: (ink.cy - rect.y) / rect.h };
}

async function drawLine(page, from, to) {
  await page.bringToFront();
  await page.mouse.move(from.x, from.y);
  await page.mouse.down();
  for (let i = 1; i <= 24; i += 1) {
    await page.mouse.move(from.x + ((to.x - from.x) * i) / 24, from.y + ((to.y - from.y) * i) / 24);
  }
  await page.mouse.up();
}

async function hostPictureSpot(host, from, to, dims) {
  const rect = await pictureRect(host.page, dims);
  const mid = { x: (from.x + to.x) / 2, y: (from.y + to.y) / 2 };
  return { u: (mid.x - rect.x) / rect.w, v: (mid.y - rect.y) / rect.h };
}

async function inboundFrames(page) {
  return page.evaluate(async () => {
    const out = [];
    for (const pc of window.__pcs || []) {
      const stats = await pc.getStats();
      stats.forEach((s) => {
        if (s.type === 'inbound-rtp' && s.kind === 'video') out.push({ frames: s.framesDecoded || 0, state: pc.connectionState });
      });
    }
    return out;
  });
}

async function anyInboundFramesGrowing(page, timeout = 12000) {
  return until(async () => {
    const a = await inboundFrames(page);
    await sleep(900);
    const b = await inboundFrames(page);
    return b.some((x, i) => x.frames > (a[i]?.frames ?? 0) && x.frames > 0);
  }, { timeout, every: 300 });
}

// Voice tests: each phone has its own browser, so its fake microphone plays its own steady tone (a
// browser process has one fake microphone). The tones differ, so the echo canceller does not take one
// phone's microphone for an echo of another phone's speaker. The host has no microphone.
const TONES = [440, 660, 880, 990];

async function setupEnv() {
  const relay = await startRelay();
  const browser = await chromium.launch({ headless: true, args: LAUNCH_ARGS });
  const micBrowsers = new Map();
  return {
    relay,
    browser,
    async micBrowser(i) {
      if (!micBrowsers.has(i)) {
        const hz = TONES[i % TONES.length];
        const args = [...LAUNCH_ARGS, `--use-file-for-fake-audio-capture=${fakeMicFile(hz)}`];
        micBrowsers.set(i, chromium.launch({ headless: true, args }));
      }
      return micBrowsers.get(i);
    },
    async close() {
      for (const p of micBrowsers.values()) await (await p).close().catch(() => {});
      await browser.close().catch(() => {});
      await relay.close();
    },
  };
}

function assertNoPageErrors(people) {
  const all = people.flatMap((p) => p.errors);
  assert.deepEqual(all.filter((e) => !/favicon|Failed to load resource/.test(e)), [], 'no page errors');
}

// ---------------------------------------------------------------------------------------------
// 1. Share before or after others join; everyone there and everyone who joins later sees it <= 5 s.
// ---------------------------------------------------------------------------------------------
test('1. a screen shared before or after others join reaches everyone within 5 s', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });

    // Order A: the guest joins first, then the host presses Share.
    const phoneUrl = await inviteByHost(host, 'Maya Phone');
    const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
    people.push(phone);
    await phone.page.goto(phoneUrl);
    assert.ok(await waitPeers(host.page, 2), 'host sees the phone join');

    const shareAt = Date.now();
    await shareScreen(host.page);
    assert.ok(await waitLive(host.page, 8000), 'host picture is decoding');
    const phoneLive = await waitLive(phone.page, 5000);
    const phoneSeconds = (Date.now() - shareAt) / 1000;
    assert.ok(phoneLive, `phone sees the shared screen within 5 s (waited ${phoneSeconds.toFixed(1)} s)`);
    assert.ok(phoneSeconds <= 5.5, `phone live in ${phoneSeconds.toFixed(1)} s`);

    // Order B: a tablet joins after the share is already running.
    const tabletUrl = await inviteByHost(host, 'Owen Tablet');
    const tablet = await newPerson(env.browser, env.relay, 'tablet', TABLET, { mobile: true });
    people.push(tablet);
    const tabletJoinAt = Date.now();
    await tablet.page.goto(tabletUrl);
    assert.ok(await waitLive(tablet.page, 5000), `tablet that joined after the share sees it within 5 s (${((Date.now() - tabletJoinAt) / 1000).toFixed(1)} s)`);

    // A late joiner after that.
    const lateUrl = await inviteByHost(host, 'Late Joiner', 'view');
    const late = await newPerson(env.browser, env.relay, 'late', LATE);
    people.push(late);
    const lateJoinAt = Date.now();
    await late.page.goto(lateUrl);
    assert.ok(await waitLive(late.page, 5000), `late joiner sees it within 5 s (${((Date.now() - lateJoinAt) / 1000).toFixed(1)} s)`);
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// ---------------------------------------------------------------------------------------------
// 2. A drawing by anyone allowed to draw shows for everyone at the same place on the picture.
// ---------------------------------------------------------------------------------------------
test('2. a drawing lands at the same place on the picture on a phone, a tablet and a computer, and for a late joiner', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
    people.push(phone);
    await phone.page.goto(await inviteByHost(host, 'Maya Phone'));
    const tablet = await newPerson(env.browser, env.relay, 'tablet', TABLET, { mobile: true });
    people.push(tablet);
    await tablet.page.goto(await inviteByHost(host, 'Owen Tablet'));
    assert.ok(await waitPeers(host.page, 3), 'host sees both guests');
    // Drawings are checked on the picture's own rectangle (the host's picture size), so this test
    // does not need the guests' video. Picture delivery is covered by test 1.
    await shareScreen(host.page);
    assert.ok(await waitLive(host.page, 8000), 'host shares its screen');
    const dims = await pictureSize(host.page);
    await sleep(3500); // let the "Sharing screen" toast fade so it is not counted as ink

    // Host draws a line. Its expected place is computed from the host's own picture rectangle.
    const from = { x: 300, y: 300 };
    const to = { x: 900, y: 460 };
    const expected = await hostPictureSpot(host, from, to, dims);
    const before = {};
    for (const p of [host, phone, tablet]) before[p.name] = await shotB64(p.page);
    await drawLine(host.page, from, to);
    const seen = {};
    for (const p of [host, phone, tablet]) {
      const ok = await until(async () => {
        const got = await inkNormalized(p.page, before[p.name], await shotB64(p.page), dims);
        if (got.ok) seen[p.name] = got;
        return got.ok;
      }, { timeout: 8000, every: 400 });
      assert.ok(ok, `${p.name} shows the host line`);
      await keepShot(p.page, `2-host-line-${p.name}`);
    }
    for (const name of ['host', 'phone', 'tablet']) {
      const d = Math.hypot(seen[name].u - expected.u, seen[name].v - expected.v);
      assert.ok(d <= TOLERANCE, `${name} line centre off by ${d.toFixed(3)} of the picture (expected u=${expected.u.toFixed(3)} v=${expected.v.toFixed(3)})`);
    }

    // The phone draws a line; the host and tablet must see it in the same place.
    // Kept inside the picture: on a phone the 16:9 picture leaves bars above and below it, and ink
    // in a bar is outside the picture rectangle the test measures.
    const phoneFrom = { x: 100, y: 380 };
    const phoneTo = { x: 300, y: 430 };
    const phoneExpected = await hostPictureSpot(phone, phoneFrom, phoneTo, dims);
    const beforePhone = {};
    for (const p of [host, phone, tablet]) beforePhone[p.name] = await shotB64(p.page);
    await drawLine(phone.page, phoneFrom, phoneTo);
    for (const p of [host, tablet]) {
      const ok = await until(async () => {
        const got = await inkNormalized(p.page, beforePhone[p.name], await shotB64(p.page), dims);
        if (got.ok) seen[`phone-line-${p.name}`] = got;
        return got.ok;
      }, { timeout: 8000, every: 400 });
      assert.ok(ok, `${p.name} shows the phone line`);
      const g = seen[`phone-line-${p.name}`];
      const d = Math.hypot(g.u - phoneExpected.u, g.v - phoneExpected.v);
      assert.ok(d <= TOLERANCE, `${p.name} sees the phone line ${d.toFixed(3)} of the picture away from where it was drawn`);
    }

    // A late joiner must see both lines from the room's stored drawings. Its page has no
    // earlier frame to diff against, so it counts red ink inside the picture and compares
    // the centre with the host's line.
    const late = await newPerson(env.browser, env.relay, 'late', LATE);
    people.push(late);
    await late.page.goto(await inviteByHost(host, 'Late Joiner'));
    const lateOk = await until(async () => {
      const got = await redInkNow(late.page, dims);
      if (got.n >= 20) seen['late'] = got;
      return got.n >= 20;
    }, { timeout: 8000, every: 400 });
    assert.ok(lateOk, 'late joiner sees drawings that were made before it joined');
    const lateRect = await pictureRect(late.page, dims);
    const lateNorm = { u: (seen['late'].cx - lateRect.x) / lateRect.w, v: (seen['late'].cy - lateRect.y) / lateRect.h };
    const hostAll = await redInkNow(host.page, dims);
    const hostRect = await pictureRect(host.page, dims);
    const hostNorm = { u: (hostAll.cx - hostRect.x) / hostRect.w, v: (hostAll.cy - hostRect.y) / hostRect.h };
    const lateD = Math.hypot(lateNorm.u - hostNorm.u, lateNorm.v - hostNorm.v);
    assert.ok(lateD <= TOLERANCE, `late joiner ink centre is ${lateD.toFixed(3)} of the picture away from the host's ink centre`);
    await keepShot(late.page, '2-late-joiner');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// ---------------------------------------------------------------------------------------------
// 3. Reload, a 20 s network loss, a host that is reconnecting, and simultaneous offers.
// ---------------------------------------------------------------------------------------------
test('3. a guest who reloads or loses the network for 20 s gets the picture back, and simultaneous offers do not break it', { timeout: 420000, skip: SKIP }, async (t) => {
  const env = await setupEnv();
  try {
    await t.test('3a a guest who reloads gets the picture back without anyone doing anything', async () => {
      const room = await openRoom(env.relay);
      const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
      const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
      try {
        await host.page.goto(room.hostUrl);
        await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
        const url = await inviteByHost(host, 'Maya Phone');
        await phone.page.goto(url);
        await shareScreen(host.page);
        assert.ok(await waitLive(phone.page, 8000), 'phone shows the picture before reload');
        await phone.page.reload();
        assert.ok(await waitLive(phone.page, 10000), 'phone shows the picture again after reload');
        assertNoPageErrors([host, phone]);
      } finally {
        await host.context.close();
        await phone.context.close();
      }
    });

    await t.test('3b a guest who loses the network for 20 s gets the picture and the drawing made meanwhile', async () => {
      const room = await openRoom(env.relay);
      const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
      const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
      try {
        await host.page.goto(room.hostUrl);
        await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
        await phone.page.goto(await inviteByHost(host, 'Maya Phone'));
        await shareScreen(host.page);
        assert.ok(await waitLive(phone.page, 8000), 'phone shows the picture');
        await phone.context.setOffline(true);
        await sleep(1000);
        const beforePhone = await shotB64(phone.page);
        const from = { x: 400, y: 250 };
        const to = { x: 800, y: 330 };
        await drawLine(host.page, from, to);
        await sleep(19000);
        await phone.context.setOffline(false);
        assert.ok(await waitLive(phone.page, 15000), 'phone picture comes back within 15 s of the network returning');
        const ok = await until(async () => {
          const got = await inkNormalized(phone.page, beforePhone, await shotB64(phone.page));
          return got.ok;
        }, { timeout: 15000, every: 500 });
        assert.ok(ok, 'phone has the line that was drawn while it was offline');
        assertNoPageErrors([host, phone]);
      } finally {
        await host.context.close();
        await phone.context.close();
      }
    });

    await t.test('3c a guest who arrives while the host is reconnecting gets the picture once the host is back', async () => {
      const room = await openRoom(env.relay);
      const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
      const tablet = await newPerson(env.browser, env.relay, 'tablet', TABLET, { mobile: true });
      try {
        await host.page.goto(room.hostUrl);
        await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
        const url = await inviteByHost(host, 'Owen Tablet');
        await shareScreen(host.page);
        assert.ok(await waitLive(host.page, 8000), 'host shares');
        await host.context.setOffline(true);
        await sleep(1000);
        await tablet.page.goto(url);
        await sleep(5000);
        await host.context.setOffline(false);
        assert.ok(await waitLive(tablet.page, 15000), 'tablet gets the picture within 15 s after the host returns');
        assertNoPageErrors([host, tablet]);
      } finally {
        await host.context.close();
        await tablet.context.close();
      }
    });

    await t.test('3d the host and a guest press Share at the same moment and both pictures decode', async () => {
      const room = await openRoom(env.relay);
      const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
      const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
      try {
        await host.page.goto(room.hostUrl);
        await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
        await phone.page.goto(await inviteByHost(host, 'Maya Phone'));
        assert.ok(await waitPeers(host.page, 2), 'host sees the phone');
        await Promise.all([shareScreen(host.page), phone.page.click('#btnShareSurface')]);
        assert.ok(await anyInboundFramesGrowing(host.page), 'host receives frames from the phone');
        assert.ok(await anyInboundFramesGrowing(phone.page), 'phone receives frames from the host');
        assertNoPageErrors([host, phone]);
      } finally {
        await host.context.close();
        await phone.context.close();
      }
    });
  } finally {
    await env.close();
  }
});

// ---------------------------------------------------------------------------------------------
// 4. Stop sharing, a second screen, and ending the room are seen by everyone at once.
// ---------------------------------------------------------------------------------------------
test('4. stopping a share, sharing a second screen and ending the room are seen by everyone at once', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
    people.push(phone);
    const tablet = await newPerson(env.browser, env.relay, 'tablet', TABLET, { mobile: true });
    people.push(tablet);
    await phone.page.goto(await inviteByHost(host, 'Maya Phone'));
    await tablet.page.goto(await inviteByHost(host, 'Owen Tablet'));
    assert.ok(await waitPeers(host.page, 3), 'host sees both guests');
    await shareScreen(host.page);
    assert.ok(await waitLive(phone.page, 8000), 'phone shows screen A');
    assert.ok(await waitLive(tablet.page, 8000), 'tablet shows screen A');

    // Sharing a second screen: both shares run together and the guests list both.
    await shareScreen(host.page);
    const twoSurfaces = (p) => until(() => p.page.evaluate(() => document.querySelectorAll('#surfaceSwitcher .surface-btn').length >= 2), { timeout: 6000 });
    assert.ok(await twoSurfaces(phone), 'phone lists both screens');
    assert.ok(await twoSurfaces(tablet), 'tablet lists both screens');

    // Stop screen A the way a browser's own "Stop sharing" does: the track stops and fires ended.
    await host.page.evaluate(() => {
      const track = window.__shares[0].getVideoTracks()[0];
      track.stop();
      track.dispatchEvent(new Event('ended'));
    });
    const oneLeft = (p) => until(() => p.page.evaluate(() => document.querySelectorAll('#surfaceSwitcher .surface-btn').length === 0), { timeout: 5000 });
    assert.ok(await oneLeft(phone), 'phone drops the stopped screen within 5 s');
    assert.ok(await oneLeft(tablet), 'tablet drops the stopped screen within 5 s');
    assert.ok(await waitLive(phone.page, 5000), 'phone keeps the screen that is still shared');

    // End the room: every guest sees the end state.
    await host.page.click('#btnStopShare');
    for (const p of [phone, tablet]) {
      const ended = await until(() => p.page.evaluate(() => /ended/i.test(document.getElementById('emptyTitle')?.textContent || '')), { timeout: 5000 });
      assert.ok(ended, `${p.name} sees the share ended within 5 s`);
    }
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// ---------------------------------------------------------------------------------------------
// 5. The name of the person is shown beside their cursor, never the actor id.
// ---------------------------------------------------------------------------------------------
test('5. the cursor label shows the person\'s display name, not the actor id', { timeout: 120000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    // Invite with an opaque actor id and a display name, as the room server issues them.
    const minted = room.room.mintToken({ actor_id: 'maya-phone-7c1e', acl_mode: 'draw', display_name: 'Maya Phone' });
    // The label does not depend on the picture: the host shares, then the phone joins and moves its pointer.
    await shareScreen(host.page);
    await sleep(1000);
    const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
    people.push(phone);
    await phone.page.goto(`${env.relay.origin}/r/${room.roomId}#t=${minted.token}`);
    assert.ok(await waitPeers(host.page, 2), 'host sees the phone join');
    await sleep(1000);
    const box = await phone.page.evaluate(() => ({ w: window.innerWidth, h: window.innerHeight }));
    for (let i = 0; i < 12; i += 1) {
      await phone.page.mouse.move(box.w * (0.2 + i * 0.04), box.h * 0.4 + (i % 3) * 20);
      await sleep(80);
    }
    const label = await until(async () => {
      const labels = await host.page.evaluate(() => [...document.querySelectorAll('[data-actor-cursor]')].map((g) => g.textContent || ''));
      return labels.some((t) => t.includes('Maya Phone'));
    }, { timeout: 8000, every: 300 });
    assert.ok(label, 'host shows the cursor label "Maya Phone"');
    const shown = await host.page.evaluate(() => [...document.querySelectorAll('[data-actor-cursor]')].map((g) => g.textContent || ''));
    assert.equal(shown.some((t) => t.includes('maya-phone-7c1e')), false, 'the actor id is never shown as the label');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// ---------------------------------------------------------------------------------------------
// Voice. The Voice button is in the phone dock, so every voice test presses it on a phone.
// Sound is measured on what the browser received: inbound-rtp audio totalAudioEnergy over
// totalSamplesDuration gives the mean square of the received samples (RMS = its square root).
// The fake microphone is a 440 Hz tone at about 0.35 RMS, so a live voice is far above LOUD and a
// muted one (silence is sent) is far below SILENT.
// ---------------------------------------------------------------------------------------------
const LOUD = 0.05;
const SILENT = 0.005;

function fakeMicFile(hz) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'xdive-mic-'));
  const file = path.join(dir, 'tone.wav');
  const rate = 48000;
  const n = rate * 4;
  const buf = Buffer.alloc(44 + n * 2);
  buf.write('RIFF', 0);
  buf.writeUInt32LE(36 + n * 2, 4);
  buf.write('WAVE', 8);
  buf.write('fmt ', 12);
  buf.writeUInt32LE(16, 16);
  buf.writeUInt16LE(1, 20);
  buf.writeUInt16LE(1, 22);
  buf.writeUInt32LE(rate, 24);
  buf.writeUInt32LE(rate * 2, 28);
  buf.writeUInt16LE(2, 32);
  buf.writeUInt16LE(16, 34);
  buf.write('data', 36);
  buf.writeUInt32LE(n * 2, 40);
  for (let i = 0; i < n; i += 1) {
    buf.writeInt16LE(Math.round(0.5 * 32767 * Math.sin((2 * Math.PI * hz * i) / rate)), 44 + i * 2);
  }
  fs.writeFileSync(file, buf);
  return file;
}

async function waitVoice(page, on, msg, id = 'btnDockVoice') {
  const ok = await until(async () => {
    const b = await voiceButton(page, id);
    return b.on === on && b.pressed === String(on);
  }, { timeout: 8000, every: 100 });
  assert.ok(ok, msg);
}

async function pressVoice(page) {
  await page.tap('#btnDockVoice');
}

async function voiceButton(page, id = 'btnDockVoice') {
  return page.evaluate((sel) => {
    const b = document.getElementById(sel);
    return { on: b.classList.contains('is-active'), pressed: b.getAttribute('aria-pressed') };
  }, id);
}

async function audioCounters(page) {
  return page.evaluate(async () => {
    const out = [];
    for (const pc of window.__pcs || []) {
      if (pc.connectionState === 'closed') continue;
      const stats = await pc.getStats();
      let row = null;
      stats.forEach((s) => {
        if (s.type === 'inbound-rtp' && s.kind === 'audio') {
          row = {
            energy: s.totalAudioEnergy || 0,
            dur: s.totalSamplesDuration || 0,
            lost: s.packetsLost || 0,
            received: s.packetsReceived || 0,
            state: pc.connectionState,
          };
        }
      });
      if (row) out.push(row);
    }
    return out;
  });
}

// RMS of the sound received on each connection during the next `ms`, one number per connection.
async function receivedLevels(page, ms = 1000) {
  const a = await audioCounters(page);
  await sleep(ms);
  const b = await audioCounters(page);
  return b.map((row, i) => {
    const dDur = row.dur - (a[i]?.dur ?? 0);
    const dEn = row.energy - (a[i]?.energy ?? 0);
    return dDur > 0 ? Math.sqrt(Math.max(0, dEn) / dDur) : 0;
  });
}

async function loudCount(page, ms = 1000) {
  return (await receivedLevels(page, ms)).filter((x) => x > LOUD).length;
}

async function playingVoices(page) {
  return page.evaluate(() => [...document.querySelectorAll('audio')].map((a) => ({ paused: a.paused, t: a.currentTime })));
}

async function toastText(page) {
  return page.evaluate(() => document.getElementById('toast')?.textContent || '');
}

// Opens a room with a host (desktop, invites only) and the given phones, each joined by invite.
async function phonesInRoom(env, people, names) {
  const room = await openRoom(env.relay);
  const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
  people.push(host);
  await host.page.goto(room.hostUrl);
  await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
  const phones = [];
  for (const name of names) {
    const p = await newPerson(await env.micBrowser(phones.length), env.relay, name, PHONE, { mobile: true });
    people.push(p);
    await p.page.goto(await inviteByHost(host, name));
    phones.push(p);
  }
  assert.ok(await waitPeers(host.page, Math.min(names.length + 1, 3)), 'host sees the phones join');
  return { room, host, phones };
}

// ---------------------------------------------------------------------------------------------
// voice 1. Two people hear each other.
// ---------------------------------------------------------------------------------------------
test('voice 1. two phones hear each other through the room', { timeout: 240000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const { phones: [ana, ben] } = await phonesInRoom(env, people, ['Ana Phone', 'Ben Phone']);

    const signals = [];
    ana.page.on('request', (r) => {
      if (r.method() === 'POST' && r.url().endsWith('/signal')) signals.push(r.postDataJSON());
    });
    await pressVoice(ana.page);
    await waitVoice(ana.page, true, 'Ana sees Voice on');
    assert.ok(await until(async () => (await loudCount(ben.page, 500)) >= 1, { timeout: 10000 }), 'Ben hears Ana');
    // The room is told the way the Mac app's voice_state presence is written: speaking, then silent.
    assert.ok(signals.some((x) => x.type === 'voice_state' && x.payload?.presence === 'speaking'), 'the room hears Ana speaking');
    // Echo cancellation, noise suppression and automatic level are on for the microphone.
    const settings = await ana.page.evaluate(() => {
      const snd = window.__pcs.flatMap((pc) => pc.getSenders()).find((s) => s.track && s.track.kind === 'audio');
      return snd ? snd.track.getSettings() : null;
    });
    assert.ok(settings && settings.echoCancellation === true && settings.noiseSuppression === true && settings.autoGainControl === true,
      `microphone processing on (got ${JSON.stringify(settings && { e: settings.echoCancellation, n: settings.noiseSuppression, a: settings.autoGainControl })})`);

    const benPressedAt = Date.now();
    await pressVoice(ben.page);
    await waitVoice(ben.page, true, 'Ben sees Voice on');
    assert.ok(await until(async () => (await loudCount(ana.page, 500)) >= 1, { timeout: 10000 }), 'Ana hears Ben');
    console.log(`voice 1: Ana hears Ben ${((Date.now() - benPressedAt) / 1000).toFixed(1)} s after Ben pressed Voice`);

    const levelsBen = await receivedLevels(ben.page, 1500);
    const levelsAna = await receivedLevels(ana.page, 1500);
    console.log(`voice 1: RMS received by Ben per connection ${levelsBen.map((x) => x.toFixed(3)).join(', ')}; by Ana ${levelsAna.map((x) => x.toFixed(3)).join(', ')}`);
    assert.ok(Math.max(...levelsBen) > LOUD, 'Ben receives Ana at speech level');
    assert.ok(Math.max(...levelsAna) > LOUD, 'Ana receives Ben at speech level');
    const playing = await playingVoices(ben.page);
    assert.ok(playing.some((v) => !v.paused && v.t > 0), 'Ben\'s page plays the remote voice');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// ---------------------------------------------------------------------------------------------
// voice 2. A third who joins late hears both, and both hear the third.
// ---------------------------------------------------------------------------------------------
test('voice 2. a late joiner hears both talkers, and both hear the late joiner', { timeout: 240000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const { host, phones: [ana, ben] } = await phonesInRoom(env, people, ['Ana Phone', 'Ben Phone']);
    await pressVoice(ana.page);
    await pressVoice(ben.page);
    assert.ok(await until(async () => (await loudCount(ana.page, 500)) >= 1, { timeout: 10000 }), 'Ana hears Ben before the late joiner');
    await sleep(1500);

    const lateUrl = await inviteByHost(host, 'Cara Phone');
    const cara = await newPerson(await env.micBrowser(2), env.relay, 'cara-phone', PHONE, { mobile: true });
    people.push(cara);
    await cara.page.goto(lateUrl);
    await pressVoice(cara.page);
    await waitVoice(cara.page, true, 'Cara sees Voice on');

    assert.ok(await until(async () => (await loudCount(cara.page, 500)) >= 2, { timeout: 12000 }), 'Cara hears both Ana and Ben');
    assert.ok(await until(async () => (await loudCount(ana.page, 500)) >= 2, { timeout: 12000 }), 'Ana hears Cara as well as Ben');
    assert.ok(await until(async () => (await loudCount(ben.page, 500)) >= 2, { timeout: 12000 }), 'Ben hears Cara as well as Ana');
    console.log(`voice 2: loud connections, Cara ${await loudCount(cara.page, 1000)}, Ana ${await loudCount(ana.page, 1000)}, Ben ${await loudCount(ben.page, 1000)}`);
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// ---------------------------------------------------------------------------------------------
// voice 3. Mute silences the others within 1 s; unmute brings the sound back.
// ---------------------------------------------------------------------------------------------
test('voice 3. mute makes the sound the others receive silent within 1 s, and unmute brings it back', { timeout: 240000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const { phones: [ana, ben, cara] } = await phonesInRoom(env, people, ['Ana Phone', 'Ben Phone', 'Cara Phone']);
    for (const p of [ana, ben, cara]) await pressVoice(p.page);
    assert.ok(await until(async () => (await loudCount(ben.page, 500)) >= 2, { timeout: 12000 }), 'Ben hears Ana and Cara first');
    assert.ok(await until(async () => (await loudCount(cara.page, 500)) >= 2, { timeout: 12000 }), 'Cara hears Ana and Ben first');

    // The connection that carries Ana's voice is the one that goes quiet when Ana mutes. The
    // host's connections are silent throughout (the host has no microphone), so only the loud
    // connections before the mute are compared.
    const beforeBen = await receivedLevels(ben.page, 1000);
    const beforeCara = await receivedLevels(cara.page, 1000);
    await pressVoice(ana.page);
    await waitVoice(ana.page, false, 'Ana sees Voice muted');
    await sleep(1000);
    const afterBen = await receivedLevels(ben.page, 1000);
    const afterCara = await receivedLevels(cara.page, 1000);
    const fallenBen = beforeBen.map((_, i) => i).filter((i) => beforeBen[i] > LOUD && afterBen[i] < SILENT);
    const fallenCara = beforeCara.map((_, i) => i).filter((i) => beforeCara[i] > LOUD && afterCara[i] < SILENT);
    console.log(`voice 3: 1 s after Ana mutes, RMS on Ben ${afterBen.map((x) => x.toFixed(4)).join(', ')}; on Cara ${afterCara.map((x) => x.toFixed(4)).join(', ')}`);
    assert.equal(fallenBen.length, 1, 'Ben: exactly the connection to Ana goes silent');
    assert.equal(fallenCara.length, 1, 'Cara: exactly the connection to Ana goes silent');
    assert.ok(afterBen.some((x, i) => !fallenBen.includes(i) && x > LOUD), 'Ben still hears Cara');
    assert.ok(afterCara.some((x, i) => !fallenCara.includes(i) && x > LOUD), 'Cara still hears Ben');

    await pressVoice(ana.page);
    await waitVoice(ana.page, true, 'Ana sees Voice on again');
    await sleep(1000);
    const backBen = await receivedLevels(ben.page, 1000);
    const backCara = await receivedLevels(cara.page, 1000);
    console.log(`voice 3: 1 s after Ana unmutes, RMS on Ben ${backBen.map((x) => x.toFixed(4)).join(', ')}; on Cara ${backCara.map((x) => x.toFixed(4)).join(', ')}`);
    assert.ok(backBen[fallenBen[0]] > LOUD, 'Ben hears Ana again within 1 s');
    assert.ok(backCara[fallenCara[0]] > LOUD, 'Cara hears Ana again within 1 s');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// ---------------------------------------------------------------------------------------------
// voice 4. Voice and a shared screen work at the same time; starting one does not break the other.
// ---------------------------------------------------------------------------------------------
test('voice 4. voice and a shared screen run together, and starting either one leaves the other working', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const { phones: [ana, ben] } = await phonesInRoom(env, people, ['Ana Phone', 'Ben Phone']);
    await pressVoice(ana.page);
    await pressVoice(ben.page);
    assert.ok(await until(async () => (await loudCount(ben.page, 500)) >= 1, { timeout: 10000 }), 'voice runs first');

    // Voice first, then Ana shares a screen: the voice keeps going and the picture arrives.
    await shareScreen(ana.page);
    assert.ok(await waitLive(ben.page, 10000), 'Ben sees Ana\'s screen while voice is on');
    assert.ok(await loudCount(ben.page, 1000) >= 1, 'Ben still hears Ana after the screen starts');
    await waitVoice(ana.page, true, 'Ana\'s Voice stays on');

    // Ana stops the screen the way the browser's Stop sharing does: voice keeps going.
    await ana.page.evaluate(() => {
      const track = window.__shares.at(-1).getVideoTracks()[0];
      track.stop();
      track.dispatchEvent(new Event('ended'));
    });
    await sleep(1500);
    assert.ok(await loudCount(ben.page, 1000) >= 1, 'Ben still hears Ana after the screen stops');

    // Screen first, then voice: Ana mutes, shares again, then unmutes. Ben hears voice again.
    await pressVoice(ana.page);
    assert.ok(await until(async () => (await loudCount(ben.page, 500)) === 0, { timeout: 4000 }), 'Ben hears silence while Ana is muted');
    await shareScreen(ana.page);
    assert.ok(await waitLive(ben.page, 10000), 'Ben sees the screen while Ana is muted');
    await pressVoice(ana.page);
    assert.ok(await until(async () => (await loudCount(ben.page, 500)) >= 1, { timeout: 4000 }), 'Ben hears Ana again once unmuted with the screen on');
    assert.ok(await anyInboundFramesGrowing(ben.page), 'Ben keeps receiving the screen frames with voice on');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// ---------------------------------------------------------------------------------------------
// voice 5. A refused or missing microphone says so in one sentence, and the button goes back.
// ---------------------------------------------------------------------------------------------
test('voice 5. a refused or missing microphone says so and the Voice button goes back to off', { timeout: 120000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    const cases = [
      { name: 'refused', error: 'NotAllowedError', text: 'Microphone is blocked. Allow it for this page to talk.' },
      { name: 'missing', error: 'NotFoundError', text: 'No microphone found to talk with.' },
    ];
    for (const c of cases) {
      const phone = await newPerson(env.browser, env.relay, `${c.name}-phone`, PHONE, { mobile: true });
      people.push(phone);
      // This page's microphone request fails the way the browser reports it.
      await phone.context.addInitScript((name) => {
        const md = navigator.mediaDevices;
        const original = md.getUserMedia.bind(md);
        md.getUserMedia = (constraints) => (constraints && constraints.audio
          ? Promise.reject(Object.assign(new Error('microphone unavailable'), { name }))
          : original(constraints));
      }, c.error);
      await phone.page.goto(await inviteByHost(host, `${c.name} Phone`));
      await pressVoice(phone.page);
      assert.ok(await until(async () => (await toastText(phone.page)) === c.text, { timeout: 3000, every: 100 }),
        `${c.name}: the room says "${c.text}" (got "${await toastText(phone.page)}")`);
      await waitVoice(phone.page, false, `${c.name}: the button goes back to off`);
      // Pressing again asks again and fails the same way; the page keeps working.
      await pressVoice(phone.page);
      await waitVoice(phone.page, false, `${c.name}: still off after a second press`);
    }
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// ---------------------------------------------------------------------------------------------
// voice 6. Run by hand: XDIVE_VOICE_SOAK=1 node --test --test-name-pattern "voice 6" test/browser-room.test.mjs
// Two phones talk for 5 minutes; every 30 s the sound each one receives is measured.
// ---------------------------------------------------------------------------------------------
test('voice 6. voice still works after 5 minutes', { timeout: 600000, skip: SKIP || !process.env.XDIVE_VOICE_SOAK }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const { phones: [ana, ben] } = await phonesInRoom(env, people, ['Ana Phone', 'Ben Phone']);
    await pressVoice(ana.page);
    await pressVoice(ben.page);
    assert.ok(await until(async () => (await loudCount(ben.page, 500)) >= 1, { timeout: 10000 }), 'voice runs at the start');
    const start = Date.now();
    const rows = [];
    while (Date.now() - start < 300000) {
      await sleep(30000);
      const benLevels = await receivedLevels(ben.page, 1000);
      const anaLevels = await receivedLevels(ana.page, 1000);
      const bc = (await audioCounters(ben.page)).map((r) => r.state);
      rows.push({
        t: Math.round((Date.now() - start) / 1000),
        benFromAna: benLevels.length ? Math.max(...benLevels) : 0,
        anaFromBen: anaLevels.length ? Math.max(...anaLevels) : 0,
        benPc: bc.join('/'),
        benPlaying: (await playingVoices(ben.page)).some((v) => !v.paused),
      });
    }
    console.table(rows);
    for (const r of rows) {
      assert.ok(r.benFromAna > LOUD, `at ${r.t} s Ben hears Ana (RMS ${r.benFromAna.toFixed(3)})`);
      assert.ok(r.anaFromBen > LOUD, `at ${r.t} s Ana hears Ben (RMS ${r.anaFromBen.toFixed(3)})`);
    }
    assert.ok(await voiceButton(ana.page).then((b) => b.on), 'Ana\'s Voice is still on after 5 minutes');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// ---------------------------------------------------------------------------------------------
// voice 7. A computer can talk too: its Voice button in the bar, the same state as the phone's.
// ---------------------------------------------------------------------------------------------

test('voice 7. a computer and a phone hear each other, and the computer Voice button shows the state', { timeout: 240000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const computer = await newPerson(await env.micBrowser(3), env.relay, 'computer', COMPUTER);
    people.push(computer);
    await computer.page.goto(room.hostUrl);
    await computer.page.waitForSelector('#btnVoiceDesktop', { state: 'visible', timeout: 10000 });
    assert.equal(await computer.page.evaluate(() => getComputedStyle(document.getElementById('mobileDock')).display), 'none',
      'the phone dock is hidden on a computer');

    const phone = await newPerson(await env.micBrowser(0), env.relay, 'phone', PHONE, { mobile: true });
    people.push(phone);
    await phone.page.goto(await inviteByHost(computer, 'Ana Phone'));
    assert.ok(await waitPeers(computer.page, 2), 'computer sees the phone join');
    assert.equal(await phone.page.evaluate(() => getComputedStyle(document.getElementById('btnVoiceDesktop')).display), 'none',
      'the computer Voice button is hidden on a phone');

    if (SHOTS) fs.mkdirSync(SHOTS, { recursive: true });
    if (SHOTS) await computer.page.locator('.room-bar').screenshot({ path: path.join(SHOTS, 'bar-voice-off.png') });
    assert.deepEqual(await voiceButton(computer.page, 'btnVoiceDesktop'), { on: false, pressed: 'false' }, 'bar Voice starts off');

    await computer.page.click('#btnVoiceDesktop');
    await waitVoice(computer.page, true, 'computer Voice button shows on (aria-pressed true)', 'btnVoiceDesktop');
    await waitVoice(computer.page, true, 'the phone dock button shows the same state', 'btnDockVoice');
    await pressVoice(phone.page);
    await waitVoice(phone.page, true, 'phone sees Voice on');

    assert.ok(await until(async () => (await loudCount(phone.page, 500)) >= 1, { timeout: 12000 }), 'phone hears the computer');
    assert.ok(await until(async () => (await loudCount(computer.page, 500)) >= 1, { timeout: 12000 }), 'computer hears the phone');
    const lv = await receivedLevels(phone.page, 1000);
    const lc = await receivedLevels(computer.page, 1000);
    console.log(`voice 7: RMS phone ${lv.map((x) => x.toFixed(3)).join(', ')}; computer ${lc.map((x) => x.toFixed(3)).join(', ')}`);
    if (SHOTS) await computer.page.locator('.room-bar').screenshot({ path: path.join(SHOTS, 'bar-voice-on.png') });

    await computer.page.click('#btnVoiceDesktop');
    await waitVoice(computer.page, false, 'computer Voice button shows muted', 'btnVoiceDesktop');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});
