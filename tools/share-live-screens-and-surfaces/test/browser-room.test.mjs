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
import http from 'node:http';
import https from 'node:https';
import net from 'node:net';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync, spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { mintEphemeralTurnCredentials } from '../do-work/turn_credentials.mjs';
import { createSignalServer } from '../do-work/signal_server.mjs';
import { decryptDataEnvelope } from '../do-work/e2ee_crypto.mjs';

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

// The Playwright browser type by name ('chromium', 'webkit' or 'firefox'), or null when playwright-core is missing.
function loadBrowserType(name) {
  const from = process.env.XDIVE_PLAYWRIGHT_FROM;
  const attempts = [];
  if (from) attempts.push(() => createRequire(path.resolve(from))('playwright-core'));
  attempts.push(() => createRequire(import.meta.url)('playwright-core'));
  for (const attempt of attempts) {
    try {
      return attempt()[name];
    } catch {
      // try the next location
    }
  }
  return null;
}

const chromium = loadBrowserType('chromium');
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

async function startRelay(env = {}) {
  const port = await freePort();
  // A normal name, not 127.0.0.1: a room on a loopback address gets no invite link.
  const origin = `https://${RELAY_HOST}:${port}`;
  const make = () => createSignalServer({ publicUrl: origin, ...(env.STATE_DIRECTORY && { env }) });
  let signal = make();
  const tls = makeCert();
  const server = https.createServer({ key: tls.key, cert: tls.cert }, (req, res) => signal.server.emit('request', req, res));
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, '127.0.0.1', resolve);
  });
  // WebKit and Firefox cannot be pointed at a name the way Chromium is: they reach it through this small proxy.
  const proxy = http.createServer().on('connect', (_req, socket) => {
    const up = net.connect(port, '127.0.0.1', () => {
      socket.write('HTTP/1.1 200 OK\r\n\r\n');
      up.pipe(socket).pipe(up);
    });
    up.on('error', () => socket.destroy());
    socket.on('error', () => up.destroy());
  });
  await new Promise((resolve) => { proxy.listen(0, '127.0.0.1', resolve); });
  return {
    origin,
    get signal() { return signal; },
    async restart() {
      await signal.listen(); // it is asked to stop listening, as the real one is
      await signal.close();
      signal = make();
    },
    proxy: `http://127.0.0.1:${proxy.address().port}`,
    async close() {
      proxy.close();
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
  // Records what the page hands to the clipboard. WebKit refuses to read the clipboard without a user gesture,
  // so inviteByHost reads this record (the text the page wrote), for every engine.
  const clip = navigator.clipboard;
  if (clip && clip.writeText) {
    const writeText = clip.writeText.bind(clip);
    clip.writeText = (text) => { window.__clipLast = String(text); return writeText(text); };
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

async function openRoom(relay, { hostName = 'Ana Host', sharedVisitors = false } = {}) {
  const created = relay.signal.createRoom(
    {
      host_actor: 'ana-host',
      host_computer_id: 'ana-mac',
      display_name: hostName,
      ...(sharedVisitors ? { shared_visitors: true } : {}),
    },
    relay.origin,
  );
  return {
    roomId: created.room.room_id,
    hostUrl: created.host_url,
    hostToken: created.host_token,
    room: created.room,
  };
}

// Every connection a page made and every signal it sent or got, so a failed connect says why.
async function watchConnections(context) {
  await context.addInitScript(() => {
    const at = () => Math.round(performance.now());
    window.__pcs = [];
    window.__log = [];
    const Real = window.RTCPeerConnection;
    window.RTCPeerConnection = class extends Real {
      constructor(...args) {
        super(...args);
        const n = window.__pcs.push(this) - 1;
        for (const what of ['connectionstatechange', 'signalingstatechange']) {
          this.addEventListener(what, () => window.__log.push(`${at()} pc${n} ${this.connectionState}/${this.signalingState}`));
        }
      }
      addIceCandidate(...args) {
        window.__log.push(`${at()} pc${window.__pcs.indexOf(this)} +ice`);
        return super.addIceCandidate(...args);
      }
    };
    const realWarn = console.warn;
    console.warn = (...args) => { window.__log.push(`${at()} warn ${args.join(' ').slice(0, 160)}`); realWarn(...args); };
    const realFetch = window.fetch;
    window.fetch = async (url, options) => {
      const kind = String(url).split('?')[0].split('/').pop();
      const reply = await realFetch(url, options);
      if (['offer', 'answer', 'ice', 'join'].includes(kind)) window.__log.push(`${at()} sent ${kind} ${reply.status}`);
      return reply;
    };
  });
}

const connectionsOf = (page) => page.evaluate(async () => ({
  log: window.__log.slice(-60),
  pcs: await Promise.all(window.__pcs.map(async (pc) => {
    const stats = pc.connectionState === 'closed' ? [] : [...(await pc.getStats()).values()];
    return {
      state: `${pc.connectionState}/${pc.iceConnectionState}/${pc.signalingState}`,
      remoteCandidates: stats.filter((s) => s.type === 'remote-candidate').length,
      video: stats.filter((s) => s.type.endsWith('bound-rtp') && s.kind === 'video').map((s) => `${s.type} ${s.framesDecoded ?? s.framesSent}`),
      ways: pc.getTransceivers().map((t) => `${t.receiver.track.kind} ${t.currentDirection} sends=${Boolean(t.sender.track)} muted=${t.receiver.track.muted}`),
    };
  })).then((all) => all.filter((one) => !one.state.startsWith('closed')).slice(-4)),
  picture: (() => { const v = document.getElementById('remoteVideo'); return { src: Boolean(v.srcObject), w: v.videoWidth, paused: v.paused, t: v.currentTime }; })(),
}));

async function newPerson(browser, relay, name, viewport, { mobile = false } = {}) {
  const context = await browser.newContext({
    viewport,
    isMobile: mobile,
    hasTouch: mobile,
    ignoreHTTPSErrors: true,
    ...(browser.browserType().name() !== 'chromium' && { proxy: { server: relay.proxy } }),
  });
  // WebKit has no clipboard permission names; its clipboard works without a grant.
  if (browser.browserType().name() === 'chromium') {
    await context.grantPermissions(['clipboard-read', 'clipboard-write'], { origin: relay.origin });
  }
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
  // What was copied, not the message about it: another message can take its place at once.
  const link = await until(() => host.page.evaluate(() => window.__clipLast), { timeout: 8000 });
  assert.ok(link, `host copied an invite for ${guestName}`);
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
  await page.screenshot({ path: path.join(SHOTS, `${name}.png`), animations: 'disabled' });  // how it looks once it stands still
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

async function setupEnv(serverEnv = {}) {
  const relay = await startRelay(serverEnv);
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
      // Both lines, on a picture whose shape is known, and only then the measured picture.
      if (!await late.page.evaluate(() => document.querySelectorAll('[data-mark-ref]').length === 2 && document.getElementById('remoteVideo').videoWidth > 0)) return false;
      seen['late'] = await redInkNow(late.page, dims);
      return seen['late'].n >= 20;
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
    // The window gets another size: the lines stay on their place in the picture.
    await late.page.setViewportSize({ width: 700, height: 900 });
    await sleep(700);
    const small = await redInkNow(late.page, dims);
    const smallRect = await pictureRect(late.page, dims);
    const smallD = Math.hypot((small.cx - smallRect.x) / smallRect.w - hostNorm.u, (small.cy - smallRect.y) / smallRect.h - hostNorm.v);
    assert.ok(smallD <= TOLERANCE, `after a resize the ink centre is ${smallD.toFixed(3)} of the picture away from the host's`);
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// ---------------------------------------------------------------------------------------------
// The bar with your pen: Done puts it away, and Draw brings it back.
test('2b. Done puts the pen away and Draw brings it back, on a computer and on a phone', { timeout: 120000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    for (const [name, size, draw] of [['computer', DESKTOP, '#btnDrawDesktop'], ['phone', PHONE, '#btnDockDraw']]) {
      const mobile = name === 'phone';
      const p = await newPerson(env.browser, env.relay, name, size, { mobile });
      people.push(p);
      await p.page.goto(mobile ? await inviteByHost(people[0], 'Maya Phone') : room.hostUrl);
      const now = () => p.page.evaluate((draw) => {
        const bar = getComputedStyle(document.querySelector('[data-testid="mark-toolbar"]'));
        return [window.xdiveLayerBridge.getInteractive(), bar.display !== 'none' && Number(bar.opacity) > 0.5, document.querySelector(draw).getAttribute('aria-pressed') === 'true'];
      }, draw);
      const is = async (what, pen, bar) => {
        let seen;
        assert.ok(await until(async () => JSON.stringify(seen = await now()) === JSON.stringify([pen, bar, bar])), `${name}, ${what}: pen, bar and button are ${JSON.stringify(seen)}`);
        await keepShot(p.page, `2b-${name}-${what}`);
      };
      await is('at the start', true, !mobile);
      if (mobile) {
        await p.page.click(draw);
        await is('Draw', true, true);
      }
      await p.page.click('[data-testid="toolbar-done"]');
      await is('Done', false, false);
      await p.page.click(draw);
      await is('Draw again', true, true);
      await p.page.click(draw);
      await is('Draw once more', false, false);
    }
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
        // Each is sent the other's picture when they look at it.
        for (const { page, name } of [host, phone]) {
          await until(() => page.evaluate(() => document.querySelectorAll('#surfaceSwitcher .surface-btn').length === 2), { timeout: 8000 });
          await page.evaluate(() => [...document.querySelectorAll('#surfaceSwitcher .surface-btn')].find((b) => !b.classList.contains('active')).click());
          const other = await anyInboundFramesGrowing(page, 3000);
          await page.evaluate(() => [...document.querySelectorAll('#surfaceSwitcher .surface-btn')].find((b) => !b.classList.contains('active')).click());
          assert.ok(other || await anyInboundFramesGrowing(page), `${name} receives the other's picture`);
        }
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

// Each person looks at the screen they pick: its picture, and only the lines drawn on it.
test('R5: with three screens from two people, each person sees the one they pick, with its own lines', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    const ben = await newPerson(env.browser, env.relay, 'ben', DESKTOP);
    const tablet = await newPerson(env.browser, env.relay, 'tablet', TABLET, { mobile: true });
    people.push(host, ben, tablet);
    // Each share is one plain colour, so a picture says which screen it is.
    for (const [person, colours] of [[host, ['#ff0000', '#00ff00']], [ben, ['#0000ff']]]) {
      await person.context.addInitScript((list) => {
        navigator.mediaDevices.getDisplayMedia = async () => {
          const canvas = Object.assign(document.createElement('canvas'), { width: 1280, height: 720 });
          const pen = canvas.getContext('2d');
          const colour = list.shift();
          setInterval(() => { pen.fillStyle = colour; pen.fillRect(0, 0, 1280, 720); }, 50);
          const stream = canvas.captureStream(20);
          (window.__shares ||= []).push(stream);
          return stream;
        };
      }, colours);
    }
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await ben.page.goto(await inviteByHost(host, 'Ben'));
    await tablet.page.goto(await inviteByHost(host, 'Owen Tablet'));
    assert.ok(await waitPeers(host.page, 3), 'everybody is in');
    await shareScreen(host.page);
    await sleep(500);
    await shareScreen(host.page);
    await sleep(500);
    await ben.page.click('#btnShareSurface');

    const names = (page) => page.evaluate(() => document.querySelectorAll('#surfaceSwitcher .surface-btn').length);
    for (const { page, name } of people) assert.ok(await until(async () => await names(page) === 3, { timeout: 8000 }), `${name} lists three screens`);
    const colourOf = (page) => page.evaluate(() => {
      const video = document.getElementById('remoteVideo');
      const pen = Object.assign(document.createElement('canvas'), { width: 4, height: 4 }).getContext('2d');
      pen.drawImage(video, 0, 0, 4, 4);
      const [r, g, b] = pen.getImageData(1, 1, 1, 1).data;
      return ['red', 'green', 'blue'][[r, g, b].indexOf(Math.max(r, g, b))];
    });
    const pick = (page, i) => page.evaluate((n) => document.querySelectorAll('#surfaceSwitcher .surface-btn')[n].click(), i);
    for (const { page, name } of people) {
      for (const [i, colour] of ['red', 'green', 'blue'].entries()) {
        await pick(page, i);
        assert.ok(await until(async () => await colourOf(page) === colour, { timeout: 8000, every: 100 }), `${name} picks ${colour} and sees ${await colourOf(page)}`);
      }
    }

    // Each small picture is the screen it names, live.
    const smallColours = (page) => page.evaluate(() => [...document.querySelectorAll('#surfaceSwitcher .surface-btn video')].map((video) => {
      const pen = Object.assign(document.createElement('canvas'), { width: 4, height: 4 }).getContext('2d');
      pen.drawImage(video, 0, 0, 4, 4);
      const [r, g, b] = pen.getImageData(1, 1, 1, 1).data;
      return ['red', 'green', 'blue'][[r, g, b].indexOf(Math.max(r, g, b))];
    }).join());
    for (const { page, name } of people) {
      assert.ok(await until(async () => await smallColours(page) === 'red,green,blue', { timeout: 5000 }), `${name}'s small pictures: ${await smallColours(page)}`);
    }

    // Only the screen somebody looks at is sent in full. The tablet looks at one of three.
    const arriving = (page) => page.evaluate(async () => {
      const bytes = async () => {
        const all = new Map();
        for (const pc of window.__pcs) for (const s of (await pc.getStats()).values()) if (s.type === 'inbound-rtp' && s.kind === 'video') all.set(s.id + s.ssrc, s);
        return all;
      };
      const before = await bytes();
      await new Promise((done) => { setTimeout(done, 700); });
      return [...await bytes()].filter(([id, s]) => s.framesDecoded > (before.get(id)?.framesDecoded ?? 0))
        .map(([id, s]) => `${s.frameWidth} at ${s.framesDecoded - (before.get(id)?.framesDecoded ?? 0) > 5 ? 'full' : 'low'} rate`).sort().join();
    });
    const oneInFull = '1280 at full rate,320 at low rate,320 at low rate';
    const only = async (page) => until(async () => await arriving(page) === oneInFull, { timeout: 6000, every: 50 });
    assert.ok(await only(tablet.page), `the tablet is sent one picture in full: ${await arriving(tablet.page)}`);
    const pictures = () => tablet.page.evaluate(() => document.getElementById('remoteVideo').getVideoPlaybackQuality().totalVideoFrames);
    const pickedAt = Date.now();
    await pick(tablet.page, 0);
    const shownBefore = await pictures();
    assert.ok(await until(async () => await pictures() > shownBefore + 1, { timeout: 3000, every: 10 }), 'its picture moves again');
    console.log(`R5: a screen picked from the small ones moves ${Date.now() - pickedAt} ms after it is picked`);
    assert.ok(await until(async () => await colourOf(tablet.page) === 'red', { timeout: 3000, every: 20 }), 'a screen it left comes back when picked');
    assert.ok(await only(tablet.page), 'and the other one is small again');

    assert.deepEqual(await tablet.page.evaluate(() => [...document.querySelectorAll('.surface-btn span')].map((e) => e.textContent)), ["Ana Host's screen", "Ana Host's screen 2", "Ben's screen"], 'each screen has a name a person can read');

    // Side by side: all three big and in full, on this page only. Drawing goes to the chosen one, and a press chooses another.
    const { page: wide } = tablet;
    const inkRoom = () => wide.evaluate(() => { const at = (e) => { const r = e.getBoundingClientRect(); return [r.x, r.y, r.width, r.height].map(Math.round); }; return { stage: at(document.getElementById('stage')), chosen: at(document.querySelector('.surface-btn.active video')), wide: [...document.querySelectorAll('.surface-btn video')].map((v) => at(v)[2]) }; });
    await wide.click('#btnSideBySide');
    assert.ok(await until(async () => await arriving(wide) === Array(3).fill('1280 at full rate').join(), { timeout: 8000, every: 50 }), `all three in full: ${await arriving(wide)}`);
    let laid = await inkRoom();
    assert.deepEqual(laid.stage, laid.chosen, 'the stage lies over the chosen screen');
    assert.ok(laid.wide.every((w) => w > 250) && new Set(laid.wide).size === 1, `all are big: ${laid.wide}`);
    if (SHOTS) await wide.screenshot({ path: path.join(SHOTS, 'side-by-side-tablet.png') });
    await wide.locator('.surface-btn').nth(1).click();
    assert.ok(await until(async () => await colourOf(wide) === 'green', { timeout: 3000, every: 20 }), 'a press chooses another');
    laid = await inkRoom();
    assert.deepEqual(laid.stage, laid.chosen, 'and the stage goes there');
    await waitBridgeReady(wide);
    const [x, y, w, h] = laid.stage;
    const under = await wide.evaluate(([px, py]) => Boolean(document.elementFromPoint(px, py)?.closest('#screen-layer-root')), [x + w / 2, y + h / 2]);
    assert.ok(under, 'the chosen screen takes the pen, not the picture under it');
    await pick(wide, 0);
    await wide.click('#btnSideBySide');
    assert.ok(await only(wide), 'back to one: the others are small again');
    assert.ok((await inkRoom()).stage[2] > 500, 'and the big one has the room');

    // Following a person: the tablet goes along with Ben, also to his own screen, until it picks one itself.
    const benId = await ben.page.evaluate(() => document.querySelector('span.peer-avatar').dataset.peerId);
    const face = `button.peer-avatar[data-peer-id="${benId}"]`;
    await pick(ben.page, 1);
    await tablet.page.click(face);
    for (const [i, colour] of [[null, 'green'], [2, 'blue'], [0, 'red']]) {
      if (i !== null) await pick(ben.page, i);
      assert.ok(await until(async () => await colourOf(tablet.page) === colour, { timeout: 4000, every: 50 }), `the tablet follows Ben to ${colour}, and sees ${await colourOf(tablet.page)}`);
    }
    const isFollowing = () => tablet.page.evaluate((f) => document.querySelector(f).getAttribute('aria-pressed') === 'true', face);
    assert.ok(await isFollowing(), 'Ben is marked');
    await pick(tablet.page, 1);
    assert.equal(await isFollowing(), false, 'a pick by hand stops it');
    await pick(ben.page, 2);
    await sleep(500);
    assert.equal(await colourOf(tablet.page), 'green', 'and the tablet stays where it picked');

    // A line on the green screen: seen there, and on no other.
    await pick(host.page, 1);
    await pick(tablet.page, 1);
    await pick(ben.page, 0);
    await waitBridgeReady(host.page);
    const rect = await pictureRect(host.page);
    await drawLine(host.page, { x: rect.x + rect.w * 0.3, y: rect.y + rect.h * 0.4 }, { x: rect.x + rect.w * 0.6, y: rect.y + rect.h * 0.6 });
    const lines = (page) => page.evaluate(() => document.querySelectorAll('[data-mark-ref]').length);
    assert.ok(await until(async () => await lines(tablet.page) === 1, { timeout: 8000 }), 'the tablet, on the green screen, sees the line');
    assert.equal(await lines(ben.page), 0, 'Ben, on the red one, does not');
    await pick(ben.page, 1);
    assert.ok(await until(async () => await lines(ben.page) === 1, { timeout: 3000 }), 'and does on the green one');

    // Somebody shares or stops: who picked a screen stays on it. When that one goes, there is still a picture.
    await pick(tablet.page, 0);
    const stop = (n) => host.page.evaluate((i) => {
      const [track] = window.__shares[i].getVideoTracks();
      track.stop();
      track.dispatchEvent(new Event('ended'));
    }, n);
    await stop(1);
    assert.ok(await until(async () => await names(tablet.page) === 2, { timeout: 5000 }), 'the green screen is gone');
    assert.equal(await colourOf(tablet.page), 'red', 'the tablet stays on the screen it picked');
    await stop(0);
    assert.ok(await until(async () => await colourOf(tablet.page) === 'blue', { timeout: 5000 }), 'its screen is gone, so it sees the one that is left');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// Friends on a strict network: when no way through is found, the page asks once for the last way in, and uses what it gets.
test('R27: a connection that cannot get through asks once for the last way in, and only then', { timeout: 180000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    for (const name of ['host', 'ben']) people.push(await newPerson(env.browser, env.relay, name, DESKTOP));
    const [host, ben] = people;
    const asked = [];
    for (const { context, name } of people) {
      // The other side's addresses lead nowhere until the page has the last way in.
      await context.addInitScript(() => {
        const Real = window.RTCPeerConnection;
        const open = (pc) => (pc.getConfiguration().iceServers || []).some((s) => [s.urls].flat().includes('turns:last.example:443?transport=tcp'));
        const lost = (text) => text.replace(/(candidate:\S+ \d+ \S+ \d+ )\S+( \d+ typ)/g, '$1192.0.2.1$2');
        window.RTCPeerConnection = class extends Real {
          addIceCandidate(c) { return super.addIceCandidate(c?.candidate && !open(this) ? { ...(c.toJSON?.() ?? c), candidate: lost(c.candidate) } : c); }
          setRemoteDescription(d) { return super.setRemoteDescription(open(this) ? d : { type: d.type, sdp: lost(d.sdp) }); }
        };
      });
      await context.route('**/ice-credentials?last_way=1', (route) => {
        asked.push(name);
        return route.fulfill({ json: { ok: true, ice_servers: [{ urls: ['turns:last.example:443?transport=tcp'], username: 'u', credential: 'c' }] } });
      });
    }
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    await ben.page.goto(await inviteByHost(host, 'Ben'));
    await sleep(3000);
    assert.deepEqual(asked, [], 'nobody asks while the usual ways are still being tried');
    assert.ok(await waitLive(ben.page, 90000), 'the picture comes once the last way is there');
    await sleep(2000);
    assert.equal(new Set(asked).size, asked.length, `each side asks at most once: ${asked}`);
    assert.ok(asked.length >= 1);
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

test('R27: when no way gets through, the page says what to do, and the picture comes once one does', { timeout: 180000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    for (const name of ['host', 'ben']) people.push(await newPerson(env.browser, env.relay, name, DESKTOP));
    const [host, ben] = people;
    for (const { context } of people) {
      // The other side's addresses lead nowhere until the network opens.
      await context.addInitScript(() => {
        const Real = window.RTCPeerConnection;
        const open = () => window.__networkIsOpen;
        const lost = (text) => text.replace(/(candidate:\S+ \d+ \S+ \d+ )\S+( \d+ typ)/g, '$1192.0.2.1$2');
        window.RTCPeerConnection = class extends Real {
          addIceCandidate(c) { return super.addIceCandidate(c?.candidate && !open() ? { ...(c.toJSON?.() ?? c), candidate: lost(c.candidate) } : c); }
          setRemoteDescription(d) { return super.setRemoteDescription(open() ? d : { type: d.type, sdp: lost(d.sdp) }); }
        };
      });
      await context.route('**/ice-credentials?last_way=1', (route) => route.fulfill({ json: { ok: true, ice_servers: [] } }));
    }
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    await ben.page.goto(await inviteByHost(host, 'Ben'));
    const words = () => ben.page.evaluate(() => [document.getElementById('emptyTitle').textContent, document.getElementById('emptySub').textContent, getComputedStyle(document.getElementById('emptyState')).display]);
    const before = await words();
    assert.ok(await until(async () => /^Can't reach /.test((await words())[0]), { timeout: 90000 }), 'it says so');
    const [title, sub, shown] = await words();
    assert.ok(title === "Can't reach Ana Host" && /hotspot/.test(sub) && shown !== 'none', `${title} | ${sub} | ${shown}`);
    if (SHOTS) { fs.mkdirSync(SHOTS, { recursive: true }); await ben.page.screenshot({ path: path.join(SHOTS, 'no-way.png') }); await ben.page.setViewportSize({ width: 390, height: 844 }); await ben.page.screenshot({ path: path.join(SHOTS, 'no-way-phone.png') }); }
    for (const { page } of people) await page.evaluate(() => { window.__networkIsOpen = true; });
    assert.ok(await waitLive(ben.page, 90000), 'the picture comes once the network lets it through');
    assert.deepEqual((await words()).slice(0, 2), before.slice(0, 2), 'the words are the usual ones again');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// A relay pass lasts ten minutes, a call lasts longer. Here one lasts two seconds.
test('R16: somebody who comes in late, or loses the network late, gets a relay pass that is still good', { timeout: 120000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    for (const name of ['host', 'ben']) people.push(await newPerson(env.browser, env.relay, name, DESKTOP));
    const [host, ben] = people;
    let given = 0;
    await host.context.addInitScript(() => {
      const Real = window.RTCPeerConnection;
      const pass = (pc) => Number(/pass-(\d+)/.exec(JSON.stringify(pc.getConfiguration().iceServers))?.[1]);
      window.__passes = [];
      window.RTCPeerConnection = class extends Real {
        constructor(c) { super(c); window.__pc = this; window.__passes.push(['new', pass(this)]); }
        restartIce() { window.__passes.push(['restart', pass(this)]); return super.restartIce(); }
      };
    });
    await host.context.route(/ice-credentials$/, (route) => {
      given += 1;
      return route.fulfill({ json: { ok: true, ttl_seconds: 2, ice_servers: [{ urls: [`stun:pass-${given}.example:3478`] }] } });
    });
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    const invite = await inviteByHost(host, 'Ben');
    await sleep(1500);
    const before = given;
    await ben.page.goto(invite);
    assert.ok(await waitLive(ben.page, 30000));
    const [[how, number]] = await host.page.evaluate(() => window.__passes);
    assert.ok(how === 'new' && number > before, `the connection to Ben was made with pass ${number}, and ${before} had run out`);
    await sleep(1500);
    const later = given;
    await host.page.evaluate(() => {
      Object.defineProperty(window.__pc, 'connectionState', { configurable: true, get: () => 'failed' });
      window.__pc.dispatchEvent(new Event('connectionstatechange'));
      delete window.__pc.connectionState;
    });
    assert.ok(await until(() => host.page.evaluate((n) => window.__passes.some(([w, p]) => w === 'restart' && p > n), later), { timeout: 10000 }), 'and so was the restart');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// A closed lid: nothing arrives any more, and nobody says that they left.
test('R16: when the other computer falls asleep the page says so, and the picture comes back with it', { timeout: 120000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    for (const name of ['host', 'ben']) people.push(await newPerson(env.browser, env.relay, name, DESKTOP));
    const [host, ben] = people;
    await ben.context.addInitScript(() => {
      const Real = window.RTCPeerConnection;
      window.RTCPeerConnection = class extends Real {
        constructor(c) { super(c); window.__pc = this; }
        get connectionState() { return window.__asleep ? 'disconnected' : super.connectionState; }
      };
      window.__sleep = (on) => { window.__asleep = on; window.__pc.dispatchEvent(new Event('connectionstatechange')); };
    });
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    await ben.page.goto(await inviteByHost(host, 'Ben'));
    assert.ok(await waitLive(ben.page, 30000));
    const says = () => ben.page.evaluate(() => (getComputedStyle(document.getElementById('emptyState')).display === 'none' ? '' : `${document.getElementById('emptyTitle').textContent} | ${document.getElementById('emptySub').textContent}`));
    await ben.page.evaluate(() => window.__sleep(true));
    await sleep(5000);
    assert.equal(await says(), '', 'a short gap says nothing over the picture');
    assert.ok(await until(async () => (await says()) !== '', { timeout: 15000 }), 'after a while it says something');
    assert.equal(await says(), "Can't reach Ana Host | Their computer may be asleep or offline. The picture comes back by itself.");
    if (SHOTS) { fs.mkdirSync(SHOTS, { recursive: true }); await ben.page.screenshot({ path: path.join(SHOTS, 'asleep.png') }); await ben.page.setViewportSize({ width: 390, height: 844 }); await ben.page.screenshot({ path: path.join(SHOTS, 'asleep-phone.png') }); }
    await ben.page.evaluate(() => window.__sleep(false));
    assert.ok(await waitLive(ben.page, 20000), 'the picture is back');
    assert.equal(await says(), '');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

test('a stalled preview retries its live track once and leaves a playing preview alone', { skip: SKIP, timeout: 60000 }, async () => {
  const env = await setupEnv();
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    await host.context.addInitScript(syntheticMedia);
    await host.context.addInitScript(() => {
      const source = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'srcObject');
      const held = new WeakMap();
      window.previewAttempts = [];
      Object.defineProperty(HTMLVideoElement.prototype, 'srcObject', {
        get() { return held.get(this) || source.get.call(this); },
        set(stream) {
          if (stream && this.closest('.surface-btn')) {
            window.previewAttempts.push(stream.getVideoTracks()[0]);
            // The first element accepts its stream but never loads metadata.
            if (window.previewAttempts.length === 1) {
              held.set(this, stream);
              return;
            }
          }
          held.delete(this);
          source.set.call(this, stream);
        },
      });
    });
    await host.page.goto(room.hostUrl);
    await shareScreen(host.page);
    await host.page.click('#btnCameraDesktop');
    await host.page.waitForFunction(() => window.previewAttempts.length >= 2);
    assert.ok(await until(() => host.page.evaluate(() => {
      const videos = [...document.querySelectorAll('.surface-btn video')];
      return videos.length === 2 && videos.every(v => v.videoWidth > 0 && !v.paused);
    }), { timeout: 7000 }), 'both previews play');
    assert.equal(await host.page.evaluate(() => {
      const [first, other, retried] = window.previewAttempts;
      return window.previewAttempts.length === 3 && first !== other && first === retried;
    }), true, 'only the stalled track was reattached');
    assertNoPageErrors([host]);
  } finally {
    await env.close();
  }
});

// After a lost network the page makes a new connection. Both people already send then, so both offer at the same moment.
for (const engineName of ['chromium', 'webkit']) {
  test(`R16 with ${engineName}: two people who both send see and hear each other again after a lost network`, { timeout: 120000, skip: SKIP }, async (t) => {
    const env = await setupEnv();
    const people = [];
    let other = null;
    try {
      try { other = await loadBrowserType(engineName).launch({ headless: true, args: engineName === 'chromium' ? LAUNCH_ARGS : [] }); } catch (err) {
        t.skip(`${engineName} is not installed here: ${String(err.message).split('\n')[0]}`);
        return;
      }
      const room = await openRoom(env.relay);
      const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
      const cara = await newPerson(other, env.relay, 'cara', DESKTOP);
      people.push(host, cara);
      for (const p of people) await p.context.addInitScript(syntheticMedia);
      await host.context.addInitScript(() => {
        const Real = window.RTCPeerConnection;
        window.__all = [];
        window.RTCPeerConnection = class extends Real {
          constructor(c) { super(c); window.__all.push(this); }
          get connectionState() { const s = super.connectionState; return window.__cut && s === 'connected' ? 'disconnected' : s; }
        };
        window.__network = (on) => { window.__cut = !on; window.__all.forEach((pc) => pc.dispatchEvent(new Event('connectionstatechange'))); };
      });
      await host.page.goto(room.hostUrl);
      await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
      await cara.page.goto(await inviteByHost(host, 'Cara'));
      for (const p of people) await p.page.evaluate(syntheticMedia); // WebKit takes the stand-in only after the page has loaded
      assert.ok(await waitPeers(host.page, 2));
      await shareScreen(host.page);
      for (const p of people) await p.page.click('#btnVoiceDesktop');
      await cara.page.click('#btnCameraDesktop');
      const seesBoth = (p) => p.page.evaluate(() => {
        const small = [...document.querySelectorAll('.surface-btn video')];
        return small.length === 2 && small.every((v) => v.srcObject?.active && v.videoWidth > 0);
      });
      const heard = async (p) => {
        const energy = () => p.page.evaluate(async () => {
          let sum = 0;
          for (const pc of window.__pcs) if (pc.connectionState === 'connected') for (const s of (await pc.getStats()).values()) if (s.type === 'inbound-rtp' && s.kind === 'audio') sum += s.totalAudioEnergy ?? 0;
          return sum;
        });
        const before = await energy();
        await sleep(1000);
        return (await energy()) > before + 0.05;
      };
      const all = () => until(async () => (await isLive(cara.page)) && (await seesBoth(cara)) && (await seesBoth(host)) && (await heard(cara)) && (await heard(host)), { timeout: 20000 });
      assert.ok(await all(), 'at first both hear each other and see the screen and the camera');
      const made = await host.page.evaluate(() => window.__all.length);
      await host.context.setOffline(true);
      await host.page.evaluate(() => window.__network(false));
      assert.ok(await until(() => host.page.evaluate((n) => window.__all.length > n, made), { timeout: 20000 }), 'the page makes a new connection');
      await host.context.setOffline(false);
      await host.page.evaluate(() => window.__network(true));
      assert.ok(await all(), `it all comes back; ${await cara.page.evaluate(() => window.__pcs.map((pc) => `${pc.connectionState}/${pc.signalingState}`).join(' '))}`);
      assertNoPageErrors(people);
    } finally {
      for (const p of people) await p.context.close().catch(() => {});
      await other?.close();
      await env.close();
    }
  });
}

test('R16: a network that is away while the page joins only makes it wait', { timeout: 120000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    const link = await inviteByHost(host, 'Cara');
    const cara = await newPerson(env.browser, env.relay, 'cara', DESKTOP);
    people.push(cara);
    let asked = 0;
    await cara.context.route('**/join', (route) => ((asked += 1) <= 2 ? route.abort('internetdisconnected') : route.continue()));
    await cara.page.goto(link);
    assert.ok(await waitPeers(host.page, 2), 'Cara comes in without a reload');
    await cara.page.waitForSelector('#btnVoiceDesktop', { state: 'visible', timeout: 10000 });
    assert.equal(asked, 3);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

test('R16: a page whose line to the room died without a word opens it again and catches up', { timeout: 120000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    const cara = await newPerson(env.browser, env.relay, 'cara', DESKTOP);
    people.push(cara);
    await changedViewer(cara.context, 'const ROOM_SILENT_MS = 40_000;', 'const ROOM_SILENT_MS = 17_000;');
    await cara.context.addInitScript(() => {
      const real = window.fetch;
      let lines = 0;
      window.fetch = async (url, how) => {
        const res = await real(url, how);
        if (!String(url).endsWith('/events') || (lines += 1) > 1) return res;
        const reader = res.body.getReader(); // the first line brings what the room is now, and then nothing ever again
        const body = new ReadableStream({
          async start(out) {
            out.enqueue((await reader.read()).value);
            how.signal.addEventListener('abort', () => { reader.cancel().catch(() => {}); out.error(new DOMException('', 'AbortError')); });
          },
        });
        return new Response(body, { status: res.status, headers: res.headers });
      };
    });
    await cara.page.goto(await inviteByHost(host, 'Cara'));
    assert.ok(await waitPeers(host.page, 2));
    await shareScreen(host.page);
    assert.ok(await waitLive(cara.page, 40000), 'the screen arrives though its announcement was lost');
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

test('R16: a connection opened while there was no internet finds its way once it is back', { timeout: 120000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    const cara = await newPerson(env.browser, env.relay, 'cara', DESKTOP);
    people.push(cara);
    await cara.context.addInitScript(() => {
      const Real = window.RTCPeerConnection;
      window.__pcs = [];
      window.RTCPeerConnection = class extends Real { // no way out to be found when it opens
        constructor(how) { super({ ...how, iceServers: [], iceTransportPolicy: 'relay' }); window.__pcs.push(this); }
      };
    });
    await cara.page.goto(await inviteByHost(host, 'Cara'));
    assert.ok(await waitPeers(host.page, 2));
    await new Promise((r) => setTimeout(r, 7000));
    assert.ok(!(await cara.page.evaluate(() => window.__pcs.map((pc) => pc.connectionState))).includes('connected'), 'nothing found so far');
    assert.ok(!(await isLive(cara.page)), 'and no picture');
    await cara.page.evaluate(() => window.dispatchEvent(new Event('online')));
    assert.ok(await waitLive(cara.page, 20000), 'the screen comes by itself');
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

test('R16: a page leaves a line alone that it does not know, so a newer app can open more of them', { timeout: 120000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    const cara = await newPerson(env.browser, env.relay, 'cara', DESKTOP);
    people.push(cara);
    await cara.page.goto(await inviteByHost(host, 'Cara'));
    assert.ok(await waitPeers(host.page, 2));
    await shareScreen(host.page);
    assert.ok(await waitLive(cara.page, 15000), 'Cara sees the screen');
    await host.page.evaluate(() => new Promise((open) => {
      window.__came = 0;
      window.__more = window.__pcs.find((pc) => pc.connectionState === 'connected').createDataChannel('from-tomorrow');
      window.__more.onmessage = () => { window.__came += 1; };
      window.__more.onopen = open;
    }));
    await sleep(500);
    await drawLine(cara.page, { x: 500, y: 350 }, { x: 760, y: 470 });
    assert.ok(await until(async () => (await boardOps(host.page)).length > 0, { timeout: 8000 }), 'the line she draws arrives');
    assert.equal(await host.page.evaluate(() => window.__came), 0, 'nothing of hers goes over the line her page does not know');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// On a phone the faces are too small to press one by one: together they open everybody's names, big enough for a finger.
test('R5: on a phone a press on the faces lists everybody, and one on a name goes along with them', { timeout: 120000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
    people.push(host, phone);
    for (let i = 0; i < 9; i += 1) env.relay.signal.rooms.get(room.roomId).peers.set(`p${i}`, { actor_id: `p${i}`, actor_kind: 'person', display_name: `Person ${i + 1}`, acl_mode: 'draw', session_id: null });
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    for (let i = 0; i < 2; i += 1) { await shareScreen(host.page); await sleep(400); }
    await phone.page.goto(await inviteByHost(host, 'Maya Phone'));
    assert.ok(await until(async () => await phone.page.locator('.people-btn').count() === 1, { timeout: 8000 }));
    const area = await phone.page.locator('.people-btn').boundingBox();
    assert.ok(area.width >= 44 && area.height >= 44, `the faces are ${area.width} by ${area.height}`);
    const hits = await phone.page.evaluate(({ x, y, width, height }) => [[x + 2, y + height / 2], [x + width - 2, y + height / 2], [x + width / 2, y + 2], [x + width / 2, y + height - 2]].map(([a, b]) => document.elementFromPoint(a, b)?.className), area);
    assert.deepEqual(hits, Array(4).fill('people-btn'), 'all of it presses');
    await phone.page.tap('.people-btn');
    const ana = phone.page.locator('button.person-row', { hasText: 'Ana Host' });
    assert.ok((await ana.boundingBox()).height >= 44);
    assert.equal(await phone.page.locator('.person-row').count(), 11, 'everybody is there, not only the first three');
    if (SHOTS) { fs.mkdirSync(SHOTS, { recursive: true }); await phone.page.screenshot({ path: path.join(SHOTS, 'people-phone.png') }); }
    await ana.tap();
    assert.equal(await phone.page.evaluate(() => document.getElementById('peopleSheet').open), false, 'the list closes');
    const seen = () => phone.page.evaluate(() => [...document.querySelectorAll('.surface-btn')].findIndex((b) => b.classList.contains('active')));
    for (const i of [0, 1, 0]) {
      await host.page.locator('.surface-btn').nth(i).click();
      assert.ok(await until(async () => await seen() === i, { timeout: 4000, every: 50 }), `the phone goes along to screen ${i + 1}`);
    }
    await phone.page.tap('.people-btn');
    assert.match(await ana.textContent(), /Following/);
    await phone.page.keyboard.press('Escape');
    assert.equal(await phone.page.evaluate(() => document.getElementById('peopleSheet').open), false, 'Escape closes it');
    // On a computer the ones who don't fit are behind "+3".
    await host.page.getByRole('button', { name: /more active peers/ }).click();
    assert.equal(await host.page.locator('.person-row').count(), 11);
    if (SHOTS) await host.page.screenshot({ path: path.join(SHOTS, 'people-computer.png') });
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// A camera is a view in the room like a screen: everybody can point and draw on it, and it takes no screen's place.
test('R12: a phone shows its camera, a friend draws on it, it turns around, and one tap stops it', { timeout: 120000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
    const watcher = await newPerson(env.browser, env.relay, 'watcher', PHONE, { mobile: true });
    people.push(host, phone, watcher);
    await phone.context.addInitScript(() => {
      navigator.mediaDevices.getDisplayMedia = undefined; // as on a real phone
      const open = navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);
      navigator.mediaDevices.getUserMedia = async (asked) => { const stream = await open(asked); (window.__cameras ||= []).push([asked.video?.facingMode?.ideal, stream.getVideoTracks()[0]]); return stream; };
    });
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    await phone.page.goto(await inviteByHost(host, 'Maya'));
    await watcher.page.goto(await inviteByHost(host, 'Watcher', 'view'));
    assert.ok(await waitLive(phone.page, 15000), 'the phone sees the screen');
    assert.equal(await phone.page.locator('#btnShareSurface').isVisible(), false, 'no Share where the browser cannot share a screen');
    assert.equal(await watcher.page.locator('#btnDockCamera').isDisabled(), true, 'who may only watch has no camera here');

    await phone.page.tap('#btnDockCamera');
    const names = (page) => page.evaluate(() => [...document.querySelectorAll('.surface-btn')].map((b) => `${b.textContent}${b.classList.contains('active') ? ' *' : ''}`));
    assert.ok(await until(async () => (await names(host.page)).length === 2, { timeout: 8000 }), 'the camera is in the room');
    assert.deepEqual(await names(host.page), ["Ana Host's screen *", "Maya's camera"], 'and the screen stays the one shown');
    const cameras = () => phone.page.evaluate(() => (window.__cameras || []).map(([side, track]) => `${side} ${track.readyState}`));
    assert.deepEqual(await cameras(), ['environment live'], 'a phone starts with what is in front of it');
    const arriving = () => host.page.evaluate(async () => {
      const read = async () => { for (const pc of window.__pcs) for (const s of (await pc.getStats()).values()) if (s.type === 'inbound-rtp' && s.kind === 'video' && s.framesDecoded) return s; return {}; };
      const before = await read(); await new Promise((done) => { setTimeout(done, 1500); }); const after = await read();
      return { perSecond: ((after.framesDecoded ?? 0) - (before.framesDecoded ?? 0)) / 1.5, wide: after.frameWidth };
    });
    assert.ok(await until(async () => { const a = await arriving(); return a.wide <= 320 && a.perSecond >= 8; }, { timeout: 10000 }), `small it is still smooth: ${JSON.stringify(await arriving())}`);

    await host.page.locator('.surface-btn').nth(1).click();
    assert.ok(await until(async () => (await arriving()).wide >= 640, { timeout: 8000 }), 'chosen, it comes in full');
    await phone.page.locator('.surface-btn').nth(1).tap();
    await Promise.all([waitBridgeReady(host.page), waitBridgeReady(phone.page)]);
    const rect = await pictureRect(host.page);
    await drawLine(host.page, { x: rect.x + rect.w * 0.3, y: rect.y + rect.h * 0.4 }, { x: rect.x + rect.w * 0.6, y: rect.y + rect.h * 0.6 });
    const lines = () => phone.page.evaluate(() => document.querySelectorAll('[data-mark-ref]').length);
    assert.ok(await until(async () => await lines() === 1, { timeout: 5000 }), 'the line shows on the phone');
    if (SHOTS) { fs.mkdirSync(SHOTS, { recursive: true }); await phone.page.screenshot({ path: path.join(SHOTS, 'camera-phone.png') }); await host.page.screenshot({ path: path.join(SHOTS, 'camera-computer.png') }); }

    await phone.page.tap('#btnFlipCamera');
    assert.ok(await until(async () => (await cameras()).join() === 'environment ended,user live', { timeout: 5000 }), `the other one: ${await cameras()}`);
    assert.ok(await until(async () => (await arriving()).perSecond >= 8, { timeout: 8000 }), 'its picture goes on for the friend');
    assert.equal(await lines(), 1, 'the line stays');

    await phone.page.tap('#btnDockCamera');
    assert.ok(await until(async () => (await names(host.page)).length === 0, { timeout: 5000 }), 'it is gone for everybody');
    assert.equal((await cameras()).at(-1), 'user ended', 'and the camera is off');
    assert.equal(await phone.page.locator('#btnFlipCamera').isVisible(), false);

    // Not taken by the server: the camera does not go on running for nobody.
    await phone.context.route('**/surfaces', (route) => route.fulfill({ status: 500, json: { error: 'no' } }));
    await phone.page.tap('#btnDockCamera');
    assert.ok(await until(async () => (await cameras()).length === 3 && (await cameras()).at(-1).endsWith('ended'), { timeout: 5000 }), 'a refused camera is switched off');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// A restart of the room server while people talk: they notice nothing, and a link nobody had opened yet still works.
test('a restart of the server keeps the call going, and a friend with an older link comes in', { timeout: 120000, skip: SKIP }, async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'xdive-state-'));
  const env = await setupEnv({ STATE_DIRECTORY: dir });
  const people = [];
  try {
    const room = await openRoom(env.relay);
    for (const name of ['host', 'ben', 'late']) people.push(await newPerson(env.browser, env.relay, name, DESKTOP));
    const [host, ben, late] = people;
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    await ben.page.goto(await inviteByHost(host, 'Ben'));
    const lateLink = await inviteByHost(host, 'Late');
    assert.ok(await waitLive(ben.page, 15000), 'Ben sees the screen');
    await env.relay.restart();
    assert.ok(await anyInboundFramesGrowing(ben.page), 'the picture goes on meanwhile');
    await late.page.goto(lateLink);
    assert.ok(await waitLive(late.page, 20000), 'the older link brings the picture');
    assert.ok(await waitPeers(ben.page, 3), 'and Ben sees who came');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
    fs.rmSync(dir, { recursive: true });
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
    // The invite carries the room key, as the host copies it. A keyed room drops overlays that are not sealed.
    const phoneLink = await inviteByHost(host, 'Maya Phone');
    const phoneId = actorOfLink(phoneLink);
    // The label does not depend on the picture: the host shares, then the phone joins and moves its pointer.
    await shareScreen(host.page);
    await sleep(1000);
    const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
    people.push(phone);
    await phone.page.goto(phoneLink);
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
    assert.equal(shown.some((t) => t.includes(phoneId)), false, 'the actor id is never shown as the label');
    // The pointer leaves the shared picture: it leaves the host's screen too.
    await phone.page.mouse.move(box.w * 0.5, 2);
    const left = await until(() => host.page.evaluate(() => !document.querySelector('[data-actor-cursor]')), { timeout: 5000, every: 100 });
    assert.ok(left, 'a pointer that left the picture is not left standing on the host\'s screen');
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
        // The voice comes first in these tests; a shared screen's own sound is a later line of the call.
        if (s.type === 'inbound-rtp' && s.kind === 'audio' && !(row?.mid < Number(s.mid))) {
          row = {
            mid: Number(s.mid),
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
// voice 8. A shared tab brings its sound, beside the voice, and it goes when the screen goes.
// ---------------------------------------------------------------------------------------------
test('voice 8. the sound of a shared screen is heard beside the voice, and stops with the screen', { timeout: 240000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(await env.micBrowser(3), env.relay, 'host', COMPUTER);
    people.push(host);
    // A share with a steady tone, or without any sound the second time, as when the browser gives none.
    await host.context.addInitScript(() => {
      navigator.mediaDevices.getDisplayMedia = async (asked) => {
        (window.__asked ||= []).push(asked);
        const canvas = Object.assign(document.createElement('canvas'), { width: 1280, height: 720 });
        const pen = canvas.getContext('2d');
        setInterval(() => { pen.fillStyle = `hsl(${Date.now() % 360} 90% 50%)`; pen.fillRect(0, 0, 1280, 720); }, 50);
        const stream = canvas.captureStream(20);
        if (window.__asked.length === 1) {
          const sound = new AudioContext();
          const tone = new OscillatorNode(sound, { frequency: 880 });
          const out = sound.createMediaStreamDestination();
          tone.connect(new GainNode(sound, { gain: 0.5 })).connect(out);
          tone.start();
          stream.addTrack(out.stream.getAudioTracks()[0]);
        }
        (window.__shares ||= []).push(stream);
        return stream;
      };
    });
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnVoiceDesktop', { state: 'visible', timeout: 10000 });
    const phone = await newPerson(await env.micBrowser(0), env.relay, 'phone', PHONE, { mobile: true });
    people.push(phone);
    await phone.page.goto(await inviteByHost(host, 'Ana Phone'));
    assert.ok(await waitPeers(host.page, 2), 'the phone is in');

    // Every sound the phone receives, one level each, loudest first.
    const sounds = async () => {
      const read = () => phone.page.evaluate(async () => {
        const rows = {};
        for (const pc of window.__pcs) {
          if (pc.connectionState === 'closed') continue;
          (await pc.getStats()).forEach((s) => {
            if (s.type === 'inbound-rtp' && s.kind === 'audio') rows[s.id] = [s.totalAudioEnergy || 0, s.totalSamplesDuration || 0];
          });
        }
        return rows;
      });
      const before = await read();
      await sleep(700);
      return Object.entries(await read())
        .map(([id, [energy, time]]) => Math.sqrt((energy - (before[id]?.[0] ?? 0)) / Math.max(0.01, time - (before[id]?.[1] ?? 0))))
        .filter((level) => level > LOUD).length;
    };
    await shareScreen(host.page);
    assert.ok(await until(async () => await sounds() === 1, { timeout: 12000 }), 'the phone hears the shared screen');
    assert.match(await toastText(host.page), /^Sharing /);
    assert.doesNotMatch(await toastText(host.page), /without sound/);
    const [asked] = await host.page.evaluate(() => window.__asked);
    assert.equal(asked.systemAudio === 'include', asked.audio.restrictOwnAudio === true, 'the whole computer is only heard without this page');

    await host.page.click('#btnVoiceDesktop');
    assert.ok(await until(async () => await sounds() === 2, { timeout: 12000 }), 'the phone hears the voice and the screen');
    const playing = await playingVoices(phone.page);
    assert.equal(playing.filter((v) => !v.paused && v.t > 0).length, 2, 'both are played');

    await host.page.evaluate(() => {
      const [track] = window.__shares.at(-1).getVideoTracks();
      track.stop();
      track.dispatchEvent(new Event('ended'));
    });
    assert.ok(await until(async () => await sounds() === 1, { timeout: 8000 }), 'only the voice is left');
    assert.equal(await host.page.evaluate(() => window.__shares[0].getAudioTracks()[0].readyState), 'ended', 'the sound is no longer taken');

    await shareScreen(host.page);
    assert.ok(await until(async () => /, without sound$/.test(await toastText(host.page)), { timeout: 5000 }), 'it says when there is no sound');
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

// ---------------------------------------------------------------------------------------------
// R2 and R22: no key sends nothing; a connection that needs the frame lock sends nothing when the
// lock cannot start, and says so; a removed person stops within one second; and the picture-and-voice
// flow works in each engine. A changed copy of viewer.js is served where a test page must misbehave.
// ---------------------------------------------------------------------------------------------

const P2P_LINE = "const LOCAL_CONNECTION_KIND = 'p2p';";
const FORWARDED_LINE = "const LOCAL_CONNECTION_KIND = 'forwarded';";

// The same file the relay serves (show/viewer.js), read from disk: route.fetch cannot reach the relay's
// test hostname from Node.
const VIEWER_JS = new URL('../show/viewer.js', import.meta.url);

async function changedViewer(context, from, to) {
  const text = fs.readFileSync(VIEWER_JS, 'utf8');
  if (!text.includes(from)) throw new Error(`viewer.js has no line to change: ${from.slice(0, 60)}`);
  const body = text.replace(from, to);
  await context.route('**/assets/viewer.js', (route) => route.fulfill({ status: 200, contentType: 'text/javascript', body }));
}

async function trackCount(page) {
  return page.evaluate(() => (window.__pcs || []).reduce((n, pc) => n + pc.getSenders().filter((s) => s.track).length, 0));
}

async function mediaBytes(page, direction, kind) {
  return page.evaluate(async ({ direction, kind }) => {
    let total = 0;
    for (const pc of window.__pcs || []) {
      const stats = await pc.getStats();
      stats.forEach((s) => {
        if (s.type === `${direction}-rtp` && s.kind === kind) {
          total += direction === 'inbound' ? s.bytesReceived || 0 : s.bytesSent || 0;
        }
      });
    }
    return total;
  }, { direction, kind });
}

function actorOfLink(link) {
  const t = new URLSearchParams(link.split('#')[1]).get('t');
  return JSON.parse(Buffer.from(t.split('.')[1], 'base64url').toString('utf8')).actor_id;
}

const removePerson = (relay, roomId, hostToken, actorId) => setAccess(relay, roomId, hostToken, { actor_id: actorId, revoke: true });

// Changes what a person may do with the host's key, straight to the relay (its certificate is this test's own).
function setAccess(relay, roomId, hostToken, change) {
  const { port } = new URL(relay.origin);
  const body = JSON.stringify(change);
  return new Promise((resolve, reject) => {
    const req = https.request(
      {
        method: 'POST',
        hostname: '127.0.0.1',
        port,
        path: `/rooms/${roomId}/acl`,
        servername: RELAY_HOST,
        rejectUnauthorized: false,
        headers: {
          host: `${RELAY_HOST}:${port}`,
          authorization: `Bearer ${hostToken}`,
          'content-type': 'application/json',
          'content-length': Buffer.byteLength(body),
        },
      },
      (res) => {
        res.resume();
        res.on('end', () => resolve(res.statusCode));
      },
    );
    req.on('error', reject);
    req.end(body);
  });
}

test('R6: a link that names its host connects to that host only, also after a reload', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    const [hosts, another] = await host.page.evaluate(async (roomId) => {
      const { myKeyFor, newPersonKey } = await import('/assets/person_key.mjs');
      return [(await myKeyFor(`room:${roomId}`)).fingerprint, (await newPersonKey()).fingerprint];
    }, room.roomId);

    const friend = await newPerson(env.browser, env.relay, 'friend', PHONE, { mobile: true });
    people.push(friend);
    await friend.page.goto(`${await inviteByHost(host, 'Maya Friend')}&f=${hosts}`);
    assert.ok(await waitLive(friend.page, 20000), 'the picture from the host the link names');
    await friend.page.reload();
    assert.ok(await waitLive(friend.page, 20000), 'and after a reload');

    // For this friend, whoever answers as the host is not who made the link.
    const fooled = await newPerson(env.browser, env.relay, 'fooled', TABLET, { mobile: true });
    people.push(fooled);
    await fooled.page.goto(`${await inviteByHost(host, 'Owen Tablet')}&f=${another}`);
    assert.ok(await until(() => fooled.page.evaluate(() => document.getElementById('emptyTitle').textContent.includes('your link came from')), { timeout: 20000 }), 'they are told');
    await sleep(3000);
    assert.equal((await videoNow(fooled.page)).w, 0, 'and get no picture');
    assert.ok(await isLive(friend.page), 'the other friend is not disturbed');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

test('R2: a room without a key sends no picture and no sound', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl.replace(/&k=[^&#]*/, ''));
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    await sleep(3000);
    assert.equal(await trackCount(host.page), 0, 'no track is sent without a key');
    assert.equal(await mediaBytes(host.page, 'outbound', 'video'), 0, 'no picture bytes leave');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// A connection that the page says a server passes on (forwarded) needs the frame lock.
for (const [label, init] of [
  ['no worker can start', () => { delete window.Worker; }],
  ['the transform cannot start', () => { window.RTCRtpScriptTransform = function () { throw new Error('no transform'); }; }],
]) {
  test(`R2: a connection that needs the frame lock sends nothing when ${label}, and says so`, { timeout: 300000, skip: SKIP }, async () => {
    const env = await setupEnv();
    const people = [];
    try {
      const room = await openRoom(env.relay);
      const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
      people.push(host);
      await changedViewer(host.context, P2P_LINE, FORWARDED_LINE);
      await host.context.addInitScript(init);
      await host.page.goto(room.hostUrl);
      await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
      const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
      people.push(phone);
      await phone.page.goto(await inviteByHost(host, 'Maya Phone'));
      assert.ok(await waitPeers(host.page, 2), 'host sees the phone join');
      // Every toast the host shows is kept: a later toast replaces the text, so the last one alone can miss it.
      await host.page.evaluate(() => {
        const el = document.getElementById('toast');
        window.__toasts = [];
        new MutationObserver(() => window.__toasts.push(el.textContent)).observe(el, { childList: true, characterData: true, subtree: true });
      });
      await shareScreen(host.page);
      await sleep(3000);
      assert.equal(await trackCount(host.page), 0, 'no track is sent');
      assert.equal(await mediaBytes(host.page, 'outbound', 'video'), 0, 'no picture bytes leave');
      const said = await host.page.evaluate(() => window.__toasts.join('\n'));
      const links = await host.page.evaluate(() => (window.__pcs || []).map((pc) => `${pc.signalingState}/${pc.connectionState}/senders:${pc.getSenders().filter((s) => s.track).length}`));
      assert.match(said, /Your screen was not sent/, `the person is told, in plain words; toasts: ${JSON.stringify(said).slice(0, 300)}; connections: ${JSON.stringify(links)}; page errors: ${JSON.stringify(people.flatMap((p) => p.errors)).slice(0, 600)}`);
      assertNoPageErrors(people);
    } finally {
      for (const p of people) await p.context.close().catch(() => {});
      await env.close();
    }
  });
}

// A direct connection (both people's pages are the same kind) needs no frame lock: the browser's own
// encryption is enough, so a host whose browser has no Worker still shares.
test('R2: a direct connection shares with no Worker: the browser\'s own lock is enough, so the picture still arrives', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.context.addInitScript(() => { delete window.Worker; });
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
    people.push(phone);
    await phone.page.goto(await inviteByHost(host, 'Maya Phone'));
    assert.ok(await waitPeers(host.page, 2), 'host sees the phone join');
    await shareScreen(host.page);
    assert.ok(await waitLive(phone.page, 12000), 'the phone sees the screen, with no Worker on the host');
    assert.ok((await trackCount(host.page)) > 0, 'the host sends the track');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// A sticker placed right after joining, before any channel is open. The tablet shares nothing. A person
// who joins later gets it from the phone that made it. Then the phone leaves: a later joiner should still
// see it, from the people who hold it (the trust rule allows only the opener to replay others' items).
test('R22: a sticker placed right after joining reaches a tablet that shares nothing; a late joiner gets it', { timeout: 600000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    const phoneLink = await inviteByHost(host, 'Maya Phone');
    const phoneId = actorOfLink(phoneLink);
    const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
    people.push(phone);
    await phone.page.goto(phoneLink);
    const tablet = await newPerson(env.browser, env.relay, 'tablet', TABLET, { mobile: true });
    people.push(tablet);
    await tablet.page.goto(await inviteByHost(host, 'Owen Tablet'));
    assert.ok(await waitPeers(host.page, 3), 'host sees both');

    const boardOf = (page) => page.evaluate(() => window.xdiveLayerBridge.getState().items.map((i) => ({ id: i.id, made_by: i.made_by })));
    const hasPhoneSticker = (page) => boardOf(page).then((b) => b.some((i) => i.made_by === phoneId));
    // Placed at once after the join, with no wait for a channel.
    await waitBridgeReady(phone.page);
    await phone.page.evaluate(() => window.xdiveLayerBridge.putItem({
      kind: 'sticker', width: 120, height: 120, x: 200, y: 200,
      data: { src: 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7', transparent: true },
    }));
    const gotIt = await until(() => hasPhoneSticker(tablet.page), { timeout: 15000 });
    if (!gotIt) {
      const states = async (p) => p.page.evaluate(() => (window.__pcs || []).map((pc) => `${pc.connectionState}/${pc.signalingState}`));
      const detail = { phone: await states(phone), tablet: await states(tablet), host: await states(host), tabletBoard: await boardItems(tablet.page), phoneBoard: await boardItems(phone.page), phoneId, hostId: actorOfLink(room.hostUrl) };
      assert.fail(`the tablet, which shares nothing, gets the sticker; ${JSON.stringify(detail).slice(0, 1800)}`);
    }

    const late = await newPerson(env.browser, env.relay, 'late', DESKTOP);
    people.push(late);
    await late.page.goto(await inviteByHost(host, 'Ben Late'));
    assert.ok(await until(() => hasPhoneSticker(late.page), { timeout: 20000 }), 'a person who joins later gets the sticker');

    // Settled rule (rekey-design.md, trust rule): the maker leaves, and the room's opener replays what its
    // people placed. So a later joiner still gets it from the host.
    await phone.context.close().catch(() => {});
    const cara = await newPerson(env.browser, env.relay, 'cara', DESKTOP);
    people.push(cara);
    await cara.page.goto(await inviteByHost(host, 'Cara Later'));
    assert.ok(await until(() => hasPhoneSticker(cara.page), { timeout: 20000 }), 'after the maker has left, the opener replays the sticker to a later joiner');

    // Settled rule: when the opener is gone too, a later joiner does not get it until D11 (each item signed by its maker).
    // The invite is minted while the host is still here, then the host leaves.
    const danLink = await inviteByHost(host, 'Dan Gone');
    await host.context.close().catch(() => {});
    const dan = await newPerson(env.browser, env.relay, 'dan', DESKTOP);
    people.push(dan);
    await dan.page.goto(danLink);
    await dan.page.waitForFunction(() => Boolean(window.xdiveLayerBridge?.getState), null, { timeout: 15000 });
    await sleep(8000);
    assert.equal(await hasPhoneSticker(dan.page), false, 'with the opener gone, the sticker is not replayed (settled rule; D11 later)');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// Waits until this page has joined and attached its board: the board's actor is this person, not the default.
// A sticker placed before that is never sent, so the tests place only after this.
async function waitBridgeReady(page) {
  // The page sets its access badge when the join is done (aclBadge leaves "Joining"), and the board is attached by then.
  await page.waitForFunction(() => {
    const badge = document.getElementById('aclBadge');
    return Boolean(badge && window.xdiveLayerBridge && badge.textContent && badge.textContent !== 'Joining');
  }, null, { timeout: 20000 });
  await page.waitForTimeout(500);
}

// Everything on a page's board, with who made each item and where it is now.
const boardItems = (page) => page.evaluate(() => window.xdiveLayerBridge.getState().items.map((i) => ({ id: i.id, made_by: i.made_by, x: i.x, y: i.y, data: i.data })));
// The bridge names an operation's maker madeBy (camel case) in its own records.
const boardOps = (page) => page.evaluate(() => (window.xdiveLayerBridge.getState().operations || []).map((o) => ({ id: o.id, made_by: o.made_by ?? o.madeBy })));
const TINY_GIF = 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7';

// A changed guest page: the viewer script the guest loads is served with its own maker written as the host's
// id, in place of the guest's id, on every item and stroke it sends. An honest page cannot send this.
async function changedGuestScript(context, hostId) {
  await context.route('**/assets/viewer.js', async (route) => {
    const text = fs.readFileSync(VIEWER_JS, 'utf8');
    const from = 'made_by: selfPeer.actor_id } };';
    const alt = "made_by: selfPeer.actor_id } };";
    const hits = text.split(from).length - 1;
    if (hits !== 1 && text.split(alt).length - 1 !== 1) throw new Error('changed guest: the stroke line to alter is not found once');
    const body = text.replace('item: { ...payload.item, made_by: selfPeer.actor_id }', `item: { ...payload.item, made_by: ${JSON.stringify(hostId)} }`)
      .replace('made_by: selfPeer.actor_id } , coord_space', `made_by: ${JSON.stringify(hostId)} } , coord_space`)
      .replace('operation: { ...mapOpToPicture(payload.operation), made_by: selfPeer.actor_id }', `operation: { ...mapOpToPicture(payload.operation), made_by: ${JSON.stringify(hostId)} }`);
    if (body === text) throw new Error('changed guest: nothing was altered');
    await route.fulfill({ status: 200, contentType: 'text/javascript', body });
  });
}

// (a) A changed guest page writes the host's id as the maker of an item and of a stroke. The rule that protects
// people: the item is dropped on the tablet and on the host, and the stroke is credited to the guest.
test('R2: a changed guest page that names the host as maker: the item is dropped, the stroke is credited to the guest', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const hostId = actorOfLink(room.hostUrl);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    const guestLink = await inviteByHost(host, 'Maya Guest');
    const guestId = actorOfLink(guestLink);
    const guest = await newPerson(env.browser, env.relay, 'guest', PHONE, { mobile: true });
    people.push(guest);
    await changedGuestScript(guest.context, hostId);
    await guest.page.goto(guestLink);
    const tablet = await newPerson(env.browser, env.relay, 'tablet', TABLET, { mobile: true });
    people.push(tablet);
    await tablet.page.goto(await inviteByHost(host, 'Owen Tablet'));
    assert.ok(await waitPeers(host.page, 3), 'host sees both');

    await waitBridgeReady(guest.page);
    await guest.page.evaluate((src) => window.xdiveLayerBridge.putItem({ id: 'claims-host-1', kind: 'sticker', width: 100, height: 100, x: 50, y: 50, data: { src, transparent: true } }), TINY_GIF);
    const rect = await pictureRect(guest.page);
    await drawLine(guest.page, { x: rect.x + rect.w * 0.2, y: rect.y + rect.h * 0.3 }, { x: rect.x + rect.w * 0.6, y: rect.y + rect.h * 0.5 });

    assert.ok(await until(async () => (await boardOps(tablet.page)).some((o) => o.made_by === guestId), { timeout: 15000 }), 'the tablet gets the stroke, credited to the guest');
    await sleep(2000);
    assert.equal((await boardOps(tablet.page)).some((o) => o.made_by === hostId), false, 'the tablet credits no stroke to the host');
    assert.equal((await boardItems(tablet.page)).some((i) => i.id === 'claims-host-1'), false, 'the tablet drops the item that names the host');
    assert.equal((await boardItems(host.page)).some((i) => i.id === 'claims-host-1'), false, 'the host drops it too');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// Direct messages never pass the server, so every page checks for itself whether the sender may draw. This guest may
// only watch, and changed their own page to send anyway.
test('R2: a guest who may only watch cannot draw or place anything, even from a changed page', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    const watcherLink = await inviteByHost(host, 'Maya Watcher', 'view');
    const watcher = await newPerson(env.browser, env.relay, 'watcher', DESKTOP);
    people.push(watcher);
    await watcher.context.route('**/assets/viewer.js', async (route) => {
      const body = fs.readFileSync(VIEWER_JS, 'utf8')
        .replace(/selfPeer\??\.acl_mode === 'view'/g, 'false')
        .replace(/selfPeer\??\.acl_mode !== 'view'/g, 'true');
      await route.fulfill({ status: 200, contentType: 'text/javascript', body });
    });
    await watcher.page.goto(watcherLink);
    const tablet = await newPerson(env.browser, env.relay, 'tablet', TABLET, { mobile: true });
    people.push(tablet);
    await tablet.page.goto(await inviteByHost(host, 'Owen Tablet'));
    assert.ok(await waitPeers(host.page, 3), 'host sees both');
    await waitBridgeReady(watcher.page);
    await waitBridgeReady(tablet.page);

    const place = (person, id) => person.page.evaluate(({ src, itemId }) => window.xdiveLayerBridge.putItem({ id: itemId, kind: 'sticker', width: 100, height: 100, x: 50, y: 50, data: { src, transparent: true } }), { src: TINY_GIF, itemId: id });
    const items = (person) => person.page.evaluate(() => (window.xdiveLayerBridge.getState().items || []).map((item) => item.id));
    const before = (await boardOps(host.page)).length;
    await place(watcher, 'from-the-watcher');
    const rect = await pictureRect(watcher.page);
    await drawLine(watcher.page, { x: rect.x + rect.w * 0.2, y: rect.y + rect.h * 0.3 }, { x: rect.x + rect.w * 0.6, y: rect.y + rect.h * 0.5 });
    assert.ok((await boardOps(watcher.page)).length > 0, 'the changed page did draw on its own board');
    // Someone who may draw places a sticker afterwards: it arrives, so the messages do travel.
    await place(tablet, 'from-the-tablet');
    assert.ok(await until(async () => (await items(host)).includes('from-the-tablet'), { timeout: 15000 }), 'the host gets the sticker of someone who may draw');
    await sleep(2000);
    for (const person of [host, tablet]) {
      assert.ok(!(await items(person)).includes('from-the-watcher'), `${person.name} does not show the watcher's sticker`);
    }
    assert.equal((await boardOps(host.page)).length, before, "the host does not show the watcher's line");

    // The host lets them draw after all: the same page now gets through, with no new link.
    assert.equal(await setAccess(env.relay, room.roomId, room.hostToken, { actor_id: actorOfLink(watcherLink), acl_mode: 'draw' }), 200);
    assert.ok(await until(async () => (await watcher.page.textContent('#aclBadge')).includes('draw'), { timeout: 8000 }), 'their page says so');
    await place(watcher, 'now-allowed');
    assert.ok(await until(async () => (await items(host)).includes('now-allowed'), { timeout: 15000 }), 'the host now gets their sticker');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// The page's own too-big check: an item above the room's message size is not sent, the sender is told in the
// toast, and the item is not left on the sender's board.
test('R22: a picture above the room\'s message size is not sent; the sender is told, and it is not left on the board', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    const tablet = await newPerson(env.browser, env.relay, 'tablet', TABLET, { mobile: true });
    people.push(tablet);
    await tablet.page.goto(await inviteByHost(host, 'Owen Tablet'));
    assert.ok(await waitPeers(host.page, 2), 'host sees the tablet');
    await waitBridgeReady(host.page);
    const huge = `data:image/gif;base64,${'R0lGODlhAQABAIAAAAAAAP///'.repeat(20000)}`;
    await host.page.evaluate((src) => { window.__toastSeen = []; const el = document.getElementById('toast'); new MutationObserver(() => window.__toastSeen.push(el.textContent)).observe(el, { childList: true, characterData: true, subtree: true }); window.xdiveLayerBridge.putItem({ id: 'too-big-1', kind: 'sticker', width: 120, height: 120, x: 10, y: 10, data: { src, transparent: true } }); }, huge);
    assert.ok(await until(async () => (await host.page.evaluate(() => window.__toastSeen.join('\n'))).includes('That picture is too big to send.'), { timeout: 10000 }), 'the sender is told, in plain words');
    await sleep(1500);
    assert.equal((await boardItems(host.page)).some((i) => i.id === 'too-big-1'), false, 'the item is not left on the sender\'s board');
    assert.equal((await boardItems(tablet.page)).some((i) => i.id === 'too-big-1'), false, 'the tablet never gets it');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// The host's own sticker reaches a late joiner once, credited to the host.
test('R22: the host\'s sticker reaches a late joiner once, credited to the host', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const hostId = actorOfLink(room.hostUrl);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    await waitBridgeReady(host.page);
    await host.page.evaluate((src) => window.xdiveLayerBridge.putItem({ id: 'host-own-1', kind: 'sticker', width: 120, height: 120, x: 30, y: 30, data: { src, transparent: true } }), TINY_GIF);
    const late = await newPerson(env.browser, env.relay, 'late', DESKTOP);
    people.push(late);
    await late.page.goto(await inviteByHost(host, 'Ben Late'));
    assert.ok(await until(async () => (await boardItems(late.page)).some((i) => i.id === 'host-own-1'), { timeout: 20000 }), 'the late joiner gets the host\'s sticker');
    await sleep(2000);
    const copies = (await boardItems(late.page)).filter((i) => i.id === 'host-own-1');
    assert.equal(copies.length, 1, 'the late joiner has it once');
    assert.equal(copies[0].made_by, hostId, 'credited to the host');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});


// (b) An item moved by a third person, then replayed by the opener, shows at its new place for a late joiner.
test('R22: an item moved by a third person shows at its new place for a late joiner, replayed by the opener', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    const phoneLink = await inviteByHost(host, 'Maya Phone');
    const phoneId = actorOfLink(phoneLink);
    const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
    people.push(phone);
    await phone.page.goto(phoneLink);
    const tablet = await newPerson(env.browser, env.relay, 'tablet', TABLET, { mobile: true });
    people.push(tablet);
    await tablet.page.goto(await inviteByHost(host, 'Owen Tablet'));
    assert.ok(await waitPeers(host.page, 3), 'host sees both');

    await waitBridgeReady(phone.page);
    await phone.page.evaluate((src) => window.xdiveLayerBridge.putItem({ id: 'moved-1', kind: 'sticker', width: 120, height: 120, x: 200, y: 200, data: { src, transparent: true } }), TINY_GIF);
    assert.ok(await until(async () => (await boardItems(tablet.page)).some((i) => i.id === 'moved-1'), { timeout: 15000 }), 'the tablet gets the sticker');
    // The third person (the tablet) moves it, then the maker (the phone) leaves.
    await tablet.page.evaluate(() => window.xdiveLayerBridge.moveItem('moved-1', 420, 310));
    assert.ok(await until(async () => (await boardItems(host.page)).some((i) => i.id === 'moved-1' && Math.abs(i.x - 420) < 1), { timeout: 15000 }), 'the host sees the move');
    await phone.context.close().catch(() => {});

    const late = await newPerson(env.browser, env.relay, 'late', DESKTOP);
    people.push(late);
    await late.page.goto(await inviteByHost(host, 'Ben Late'));
    assert.ok(await until(async () => (await boardItems(late.page)).some((i) => i.id === 'moved-1' && Math.abs(i.x - 420) < 1 && Math.abs(i.y - 310) < 1), { timeout: 20000 }), 'the late joiner gets the item at its new place');
    const item = (await boardItems(late.page)).find((i) => i.id === 'moved-1');
    assert.equal(item.made_by, phoneId, 'the item keeps its maker');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// (c) A late joiner gets an item bigger than one part (12 KB), whole. About 100 KB: several parts, and still
// inside the room's one message size (256 KB, ROOM_MESSAGE_BYTES). A bigger item is not sent at all.
test('R22: a late joiner gets an item bigger than one part, whole', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);
    const bigSrc = `data:image/gif;base64,${'R0lGODlhAQABAIAAAAAAAP///'.repeat(4000)}`;
    await waitBridgeReady(host.page);
    await host.page.evaluate((src) => window.xdiveLayerBridge.putItem({ id: 'big-1', kind: 'sticker', width: 120, height: 120, x: 10, y: 10, data: { src, transparent: true } }), bigSrc);
    const late = await newPerson(env.browser, env.relay, 'late', DESKTOP);
    people.push(late);
    await late.page.goto(await inviteByHost(host, 'Ben Late'));
    assert.ok(await until(async () => (await boardItems(late.page)).some((i) => i.id === 'big-1' && i.data?.src?.length === bigSrc.length), { timeout: 30000 }), 'the late joiner gets the whole item, every part joined');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

test('R22: a removed person whose page ignores removal stops receiving within 1 s; the others keep theirs',{ timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(host.page);

    const phoneLink = await inviteByHost(host, 'Maya Phone');
    const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
    people.push(phone);
    // This copy of the page does not end the room for itself when it is removed.
    await changedViewer(phone.context, "if (eventName === 'room.revoked') {\n      enterEndedState();", "if (eventName === 'room.revoked') {\n      void 0;");
    await phone.page.goto(phoneLink);
    const tablet = await newPerson(env.browser, env.relay, 'tablet', TABLET, { mobile: true });
    people.push(tablet);
    await tablet.page.goto(await inviteByHost(host, 'Owen Tablet'));
    assert.ok(await waitLive(phone.page, 12000), 'phone sees the screen before removal');
    assert.ok(await waitLive(tablet.page, 12000), 'tablet sees the screen before removal');
    await host.page.click('#btnVoiceDesktop');
    assert.ok(await until(async () => (await mediaBytes(phone.page, 'inbound', 'audio')) > 0, { timeout: 12000 }), 'phone hears the host before removal');

    const removedAt = Date.now();
    assert.equal(await removePerson(env.relay, room.roomId, room.hostToken, actorOfLink(phoneLink)), 200, 'host removes the phone');
    await sleep(Math.max(0, removedAt + 1000 - Date.now()));
    const pictureA = (await inboundFrames(phone.page)).reduce((n, x) => n + x.frames, 0);
    const soundA = await mediaBytes(phone.page, 'inbound', 'audio');
    await sleep(400);
    const pictureB = (await inboundFrames(phone.page)).reduce((n, x) => n + x.frames, 0);
    const soundB = await mediaBytes(phone.page, 'inbound', 'audio');
    assert.equal(pictureB, pictureA, 'phone gets no more picture 1 s after removal');
    assert.equal(soundB, soundA, 'phone gets no more sound 1 s after removal');
    assert.ok(await anyInboundFramesGrowing(tablet.page), 'tablet keeps the picture');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// Synthetic camera, screen and microphone, for the engines that have no fake devices here. Chromium
// keeps its own fakes. The function is sent to the page as it is, so it must stand alone.
function syntheticMedia() {
  window.__standInRan = true;
  const picture = () => {
    const canvas = document.createElement('canvas');
    canvas.width = 640;
    canvas.height = 360;
    const ctx = canvas.getContext('2d');
    let n = 0;
    setInterval(() => {
      ctx.fillStyle = `hsl(${(n += 4) % 360}, 60%, 50%)`;
      ctx.fillRect(0, 0, 640, 360);
    }, 66);
    return canvas.captureStream(15);
  };
  // One context, made when the page starts: WebKit refuses to make an AudioContext inside a getUserMedia call.
  let audio = null;
  try { audio = new AudioContext(); } catch {}
  const voice = () => {
    const out = audio.createMediaStreamDestination();
    const osc = audio.createOscillator();
    osc.frequency.value = 440;
    osc.connect(out);
    osc.start();
    audio.resume?.().catch(() => {});
    return out.stream;
  };
  try {
    // Replaces the device object itself: in WebKit, assigning to the method on the real object does not hold.
    const real = navigator.mediaDevices;
    const fake = Object.create(real);
    fake.getSupportedConstraints = () => real.getSupportedConstraints();
    fake.getUserMedia = async (c = {}) => {
      const s = new MediaStream();
      if (c.video) picture().getVideoTracks().forEach((t) => s.addTrack(t));
      if (c.audio) voice().getAudioTracks().forEach((t) => s.addTrack(t));
      return s;
    };
    fake.getDisplayMedia = async () => picture();
    Object.defineProperty(navigator, 'mediaDevices', { value: fake, configurable: true });
  } catch (err) {
    window.__standInError = String(err && err.name) + ': ' + String(err && err.message).slice(0, 120);
  }
}

test('the waiting page retires a previous visit without a replacement offer', { skip: SKIP, timeout: 90000 }, async t => {
  const relay = await startRelay();
  t.after(() => relay.close());
  const args = LAUNCH_ARGS.filter(arg => !arg.includes('auto-select-desktop') && !arg.includes('fake-ui'));
  const browser = await chromium.launch({ headless: true, args: [...args, '--mute-audio'] });
  t.after(() => browser.close());
  const room = await openRoom(relay);
  const host = await newPerson(browser, relay, 'host', DESKTOP);
  const guest = await newPerson(browser, relay, 'guest', DESKTOP);
  await guest.context.addInitScript(syntheticMedia);
  await host.page.goto(room.hostUrl);
  const link = await inviteByHost(host, 'Guest');
  const hostId = actorOfLink(room.hostUrl), guestId = actorOfLink(link);
  assert.ok(guestId > hostId, 'guest waits for the offer');
  const { page } = guest;
  await page.goto(link);
  await page.waitForFunction(() => window.__pcs.some(pc => pc.connectionState === 'connected'));
  await page.evaluate(() => {
    if (!window.__standInRan || window.__standInError) throw new Error('synthetic media required');
    const media = navigator.mediaDevices;
    media.getDisplayMedia = () => media.getUserMedia({ video: true, audio: true });
  });
  await shareScreen(page);
  await page.click('#btnVoiceDesktop');
  await page.waitForFunction(() => window.__pcs[0].getTransceivers().filter(tr =>
    tr.sender.track && tr.currentDirection?.includes('send')).length === 3);
  const stream = [...relay.signal.sseClients.get(room.roomId)].find(c => c.actor_id === guestId);
  const original = room.room.peers.get(hostId);
  const announce = peer => stream.res.write('event: peer.joined\ndata: ' + JSON.stringify({ peer }) + '\n\n');
  await t.test('repeating the same visit keeps its connection', async () => {
    announce({ ...original, display_name: 'Repeated' });
    await page.waitForSelector('[data-peer-id][title^="Repeated"]');
    assert.equal(await page.evaluate(() => window.__pcs[0].connectionState), 'connected');
  });
  await t.test('a new visit with no offer stops microphone, tab audio and picture', async () => {
    announce({ ...original, session_id: 'replacement', joined_at: original.joined_at + 3600000, display_name: 'Replacement' });
    await page.waitForSelector('[data-peer-id][title^="Replacement"]');
    assert.deepEqual(await page.evaluate(() => window.__pcs.map(pc => [
      pc.connectionState, pc.getTransceivers().filter(tr => tr.currentDirection?.includes('send')).length,
    ])), [['closed', 0]]);
  });
  await t.test('a clock rollback still lets the next real offer connect', async () => {
    await host.page.reload();
    await page.waitForFunction(() => window.__pcs.length > 1 && window.__pcs.at(-1).connectionState === 'connected');
    assert.ok(room.room.peers.get(hostId).joined_at < original.joined_at + 3600000);
  });
  await t.test('a late announcement cannot replace the newer connection or roster entry', async () => {
    const live = await page.evaluateHandle(() => window.__pcs.at(-1));
    const label = page.locator('[data-peer-id="' + hostId + '"]');
    const before = await label.getAttribute('title');
    assert.equal(before.startsWith('Replacement'), false, 'the fresh snapshot restored the real host');
    announce(original);
    // A second event on the same stream is the barrier for the delayed announcement.
    announce({ ...room.room.peers.get(guestId), display_name: 'Barrier' });
    await page.waitForSelector('[data-peer-id][title^="Barrier"]');
    assert.equal(await live.evaluate(pc => pc.connectionState), 'connected');
    assert.equal(await label.getAttribute('title'), before);
  });
});

for (const engineName of ['chromium', 'webkit', 'firefox']) {
  test(`R2 with ${engineName}: picture and voice both ways, a late joiner, and a second screen shared`, { timeout: 600000, skip: SKIP }, async (t) => {
    const type = loadBrowserType(engineName);
    let browser = null;
    try {
      // Firefox: the build Playwright 1.63 expects is not installed here; XDIVE_FIREFOX_PATH names the one that is.
      const launch = { headless: true, args: engineName === 'chromium' ? LAUNCH_ARGS : [] };
      if (engineName === 'firefox' && process.env.XDIVE_FIREFOX_PATH) launch.executablePath = process.env.XDIVE_FIREFOX_PATH;
      browser = await type.launch(launch);
    } catch (err) {
      t.skip(`${engineName} is not installed here: ${String(err.message).split('\n')[0]}`);
      return;
    }
    const relay = await startRelay();
    const people = [];
    const join = async (name, viewport, opts) => {
      const p = await newPerson(browser, relay, name, viewport, opts);
      people.push(p);
      if (engineName !== 'chromium') await p.context.addInitScript(syntheticMedia);
      return p;
    };
    try {
      const room = await openRoom(relay);
      const host = await join('host', DESKTOP);
      await host.page.goto(room.hostUrl);
      await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
      const guest = await join('phone', PHONE, { mobile: true });
      await guest.page.goto(await inviteByHost(host, 'Maya Phone'));
      // WebKit keeps the init-script stand-in from replacing getUserMedia, so it is also put in after load.
      if (engineName !== 'chromium') {
        await guest.page.evaluate(syntheticMedia);
        await host.page.evaluate(syntheticMedia);
      }
      assert.ok(await waitPeers(host.page, 2), 'host sees the phone join');
      await shareScreen(host.page);
      assert.ok(await waitLive(guest.page, 20000), 'phone sees the picture');

      await host.page.click('#btnVoiceDesktop');
      await guest.page.tap('#btnDockVoice');
      const heardBoth = await until(async () => (await mediaBytes(guest.page, 'inbound', 'audio')) > 0 && (await mediaBytes(host.page, 'inbound', 'audio')) > 0, { timeout: 20000 });
      if (!heardBoth) {
        const audioStats = (page) => page.evaluate(async () => {
          const out = [];
          for (const pc of window.__pcs || []) {
            const stats = await pc.getStats();
            stats.forEach((s) => { if (/rtp/.test(s.type) && (s.kind === 'audio' || s.mediaType === 'audio')) out.push({ type: s.type, kind: s.kind || s.mediaType, received: s.bytesReceived ?? null, sent: s.bytesSent ?? null }); });
          }
          return out;
        });
        const buttons = (page) => page.evaluate(() => ['btnDockVoice', 'btnVoiceDesktop'].map((id) => { const b = document.getElementById(id); return b ? `${id}:${b.getAttribute('aria-pressed') ?? ''}:${b.textContent.trim()}` : `${id}:missing`; }));
        const gum = await guest.page.evaluate(async () => {
          const standIn = { ran: window.__standInRan === true, error: window.__standInError || null, secure: window.isSecureContext, source: String(navigator.mediaDevices.getUserMedia).slice(0, 50) };
          try { await navigator.mediaDevices.getUserMedia({ audio: true, video: false }); return { standIn, result: 'ok' }; } catch (e) { return { standIn, result: e.name, message: String(e.message).slice(0, 120) }; }
        });
        assert.fail(`voice reaches both ways; guest getUserMedia ${JSON.stringify(gum)}; guest audio stats ${JSON.stringify(await audioStats(guest.page))}; host audio stats ${JSON.stringify(await audioStats(host.page))}; guest toast ${JSON.stringify(await toastText(guest.page))}; host toast ${JSON.stringify(await toastText(host.page))}; guest buttons ${JSON.stringify(await buttons(guest.page))}; host buttons ${JSON.stringify(await buttons(host.page))}`);
      }
      assert.ok(
        heardBoth,
        'voice reaches both ways',
      );

      const late = await join('late', LATE);
      await late.page.goto(await inviteByHost(host, 'Late Joiner'));
      assert.ok(await waitLive(late.page, 20000), 'late joiner sees the picture');

      await shareScreen(host.page);
      assert.ok(
        await until(async () => (await guest.page.evaluate(() => document.querySelectorAll('#surfaceSwitcher .surface-btn').length)) >= 2, { timeout: 20000 }),
        'phone sees the second screen',
      );
      assert.ok(await waitLive(guest.page, 20000), 'phone picture still live after the second screen');
      assertNoPageErrors(people);
    } finally {
      for (const p of people) await p.context.close().catch(() => {});
      await browser.close().catch(() => {});
      await relay.close();
    }
  });
}

// ---------------------------------------------------------------------------------------------
// Later checks: real Firefox SDP passes the strict fingerprint check; a reload in a call; two people
// connecting at the same moment, 20 times; and a stickers removed with their maker, on a real item.
// ---------------------------------------------------------------------------------------------

function argsFor(engineName) {
  return engineName === 'chromium' ? LAUNCH_ARGS : [];
}

// Launch options for one engine. Firefox: XDIVE_FIREFOX_PATH names an installed build when Playwright's own is not there.
function launchFor(engineName) {
  const options = { headless: true, args: argsFor(engineName) };
  if (engineName === 'firefox' && process.env.XDIVE_FIREFOX_PATH) options.executablePath = process.env.XDIVE_FIREFOX_PATH;
  return options;
}

for (const [hostEngine, guestEngine] of [['firefox', 'chromium'], ['chromium', 'firefox']]) {
  test(`R2: a real ${hostEngine} page and a real ${guestEngine} page connect, and no signal is refused`, { timeout: 600000, skip: SKIP }, async (t) => {
    let hostBrowser = null;
    let guestBrowser = null;
    try {
      hostBrowser = await loadBrowserType(hostEngine).launch(launchFor(hostEngine));
      guestBrowser = await loadBrowserType(guestEngine).launch(launchFor(guestEngine));
    } catch (err) {
      // A browser that did start must be closed, or it keeps the test process alive.
      await hostBrowser?.close().catch(() => {});
      await guestBrowser?.close().catch(() => {});
      t.skip(`${hostEngine} or ${guestEngine} is not installed here: ${String(err.message).split('\n')[0]}`);
      return;
    }
    const relay = await startRelay();
    const people = [];
    const warnings = [];
    try {
      const room = await openRoom(relay);
      const host = await newPerson(hostBrowser, relay, 'host', DESKTOP);
      people.push(host);
      if (hostEngine !== 'chromium') await host.context.addInitScript(syntheticMedia);
      host.page.on('console', (m) => { if (m.type() === 'warning') warnings.push(`host: ${m.text()}`); });
      await host.page.goto(room.hostUrl);
      await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 15000 });
      const guest = await newPerson(guestBrowser, relay, 'phone', PHONE, { mobile: guestEngine !== 'firefox' });
      people.push(guest);
      if (guestEngine !== 'chromium') await guest.context.addInitScript(syntheticMedia);
      guest.page.on('console', (m) => { if (m.type() === 'warning') warnings.push(`guest: ${m.text()}`); });
      await guest.page.goto(await inviteByHost(host, 'Maya Phone'));
      assert.ok(await waitPeers(host.page, 2), 'host sees the phone join');
      await shareScreen(host.page);
      assert.ok(await waitLive(guest.page, 25000), 'the guest sees the picture');
      assert.deepEqual(warnings.filter((w) => /signal refused/.test(w)), [], 'no signal is refused');
      assertNoPageErrors(people);
    } finally {
      for (const p of people) await p.context.close().catch(() => {});
      await hostBrowser?.close().catch(() => {});
      await guestBrowser?.close().catch(() => {});
      await relay.close();
    }
  });
}

test('R2: a guest who reloads in the middle of a call gets the picture back, and the host still sees them', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    const guest = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
    people.push(guest);
    await guest.page.goto(await inviteByHost(host, 'Maya Phone'));
    assert.ok(await waitPeers(host.page, 2), 'host sees the phone join');
    await shareScreen(host.page);
    assert.ok(await waitLive(guest.page, 15000), 'guest sees the picture before the reload');
    await guest.page.reload();
    assert.ok(await waitLive(guest.page, 25000), 'guest sees the picture again after the reload');
    assert.ok(await waitPeers(host.page, 2, 15000), 'host still sees the guest');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

test('R2: two people connect at the same moment, 20 times, and both get the picture every time', { timeout: 1800000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const room = await openRoom(env.relay);
  const hostPerson = await newPerson(env.browser, env.relay, 'host', DESKTOP);
  await watchConnections(hostPerson.context);
  const roundsMs = [];
  try {
    await hostPerson.page.goto(room.hostUrl);
    await hostPerson.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await shareScreen(hostPerson.page);
    for (let round = 1; round <= 20; round += 1) {
      const startedAt = Date.now();
      const linkA = await inviteByHost(hostPerson, `A${round}`);
      const linkB = await inviteByHost(hostPerson, `B${round}`);
      const a = await newPerson(env.browser, env.relay, `a${round}`, PHONE, { mobile: true });
      const b = await newPerson(env.browser, env.relay, `b${round}`, TABLET, { mobile: true });
      try {
        await Promise.all([watchConnections(a.context), watchConnections(b.context)]);
        await Promise.all([a.page.goto(linkA), b.page.goto(linkB)]);
        const [liveA, liveB] = await Promise.all([waitLive(a.page, 40000), waitLive(b.page, 40000)]);
        if (!liveA || !liveB) {
          const detail = { missed: await connectionsOf(liveA ? b.page : a.page), host: await connectionsOf(hostPerson.page) };
          assert.fail(`round ${round}: ${liveA ? 'B' : 'A'} never saw the picture: ${JSON.stringify(detail, null, 1)}`);
        }
        roundsMs.push(Date.now() - startedAt);
      } finally {
        await a.context.close().catch(() => {});
        await b.context.close().catch(() => {});
      }
    }
    console.log(`simultaneous connects: ${roundsMs.map((ms) => (ms / 1000).toFixed(1)).join(', ')} s; load ${os.loadavg().map((x) => x.toFixed(1)).join(' ')}`);
    assertNoPageErrors([hostPerson]);
  } finally {
    await hostPerson.context.close().catch(() => {});
    await env.close();
  }
});

test("R22: a removed person's stickers and lines leave the board, checked on what is shown", { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay);
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    // Items and overlays travel on the active screen, so the host shares one first.
    await shareScreen(host.page);
    const phoneLink = await inviteByHost(host, 'Maya Phone');
    const phone = await newPerson(env.browser, env.relay, 'phone', PHONE, { mobile: true });
    people.push(phone);
    await phone.page.goto(phoneLink);
    const tablet = await newPerson(env.browser, env.relay, 'tablet', TABLET, { mobile: true });
    people.push(tablet);
    await tablet.page.goto(await inviteByHost(host, 'Owen Tablet'));
    assert.ok(await waitPeers(host.page, 3), 'host sees both');

    // A sticker the phone places with the bridge's own API (screen-layer-host index.ts putItem).
    const phoneId = actorOfLink(phoneLink);
    await phone.page.evaluate(() => window.xdiveLayerBridge.putItem({
      kind: 'sticker',
      width: 120,
      height: 120,
      x: 200,
      y: 200,
      data: { src: 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7', transparent: true },
    }));
    const boardOf = (page) => page.evaluate(() => window.xdiveLayerBridge.getState().items.map((i) => ({ id: i.id, kind: i.kind, made_by: i.made_by, layer_path: i.layer_path })));
    const hostHasIt = await until(async () => (await boardOf(host.page)).some((i) => i.made_by === phoneId), { timeout: 12000 });
    if (!hostHasIt) {
      const detail = JSON.stringify({ phone: await boardOf(phone.page), host: await boardOf(host.page), phoneId, errors: people.flatMap((p) => p.errors).slice(0, 5) });
      assert.fail(`the host board has the phone sticker; boards: ${detail.slice(0, 1500)}`);
    }
    const real = (await boardOf(host.page)).find((i) => i.made_by === phoneId);
    assert.equal(real.kind, 'sticker');
    assert.equal(typeof real.layer_path, 'string', 'a real item carries its layer');
    assert.ok(await until(async () => (await boardOf(tablet.page)).some((i) => i.made_by === phoneId), { timeout: 12000 }), 'the tablet board has it too');
    const rect = await pictureRect(phone.page);
    await drawLine(phone.page, { x: rect.x + rect.w * 0.2, y: rect.y + rect.h * 0.6 }, { x: rect.x + rect.w * 0.6, y: rect.y + rect.h * 0.8 });
    const linesOf = (page) => page.evaluate((id) => document.querySelectorAll(`[data-mark-ref][data-made-by="${id}"]`).length, phoneId);
    for (const { page, name } of [host, tablet]) assert.ok(await until(async () => await linesOf(page) === 1, { timeout: 8000 }), `${name} shows the phone's line`);

    assert.equal(await removePerson(env.relay, room.roomId, room.hostToken, phoneId), 200);
    for (const { page, name } of [host, tablet]) assert.ok(await until(async () => await linesOf(page) === 0, { timeout: 3000 }), `${name} drops the line within 3 s`);
    assert.ok(await until(async () => !(await boardOf(host.page)).some((i) => i.made_by === phoneId), { timeout: 3000 }), 'the host board drops the sticker within 3 s');
    assert.ok(await until(async () => !(await boardOf(tablet.page)).some((i) => i.made_by === phoneId), { timeout: 3000 }), 'the tablet board drops it within 3 s');
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// ---------------------------------------------------------------------------------------------
// Moments from friends. The one who sends is a page with two more functions: `__tell` sends any message to everybody it is
// connected to, sealed as always, and `__told` is what it got back. So it can also send what an honest page never would.
// ---------------------------------------------------------------------------------------------
const MOMENTS = JSON.parse(fs.readFileSync(new URL('../../play-moments/built-stored-bytes/data.json', import.meta.url), 'utf8')).moments;

async function pageThatSends(context) {
  await context.route('**/assets/viewer.js', async (route) => {
    const text = fs.readFileSync(VIEWER_JS, 'utf8');
    const body = text
      .replace('  function tellMomentsWhoIsHere(friends) {', `  window.__told = [];
  window.__tell = async (message) => {
    const wire = await sealChannelMessage(message);
    for (const entry of peerConnections.values()) if (entry.controlDc) sendOn(entry.controlDc, wire);
  };
  function tellMomentsWhoIsHere(friends) {`)
      .replace('return hearMoment(peerId, parsed);', "window.__told.push(parsed); return parsed.say === 'ask' ? hearMoment(peerId, parsed) : undefined;");
    if (!body.includes('__tell') || !body.includes('__told.push')) throw new Error('the page that sends: nothing was altered');
    await route.fulfill({ status: 200, contentType: 'text/javascript', body });
  });
}

// What a page started to play, and where it asked for something.
async function watchMoments(person) {
  person.asked = [];
  person.context.on('request', (request) => person.asked.push(request.url()));
  await person.context.addInitScript(() => {
    window.__sounds = 0;
    // Counted, and never heard on the computer that runs this.
    const real = Object.getOwnPropertyDescriptor(BaseAudioContext.prototype, 'destination');
    const quiet = new WeakMap();
    Object.defineProperty(BaseAudioContext.prototype, 'destination', { get() {
      if (!quiet.has(this)) {
        const gain = this.createGain();
        gain.gain.value = 0;
        gain.connect(real.get.call(this));
        quiet.set(this, gain);
      }
      return quiet.get(this);
    } });
    const start = AudioBufferSourceNode.prototype.start;
    AudioBufferSourceNode.prototype.start = function counted(...args) { window.__sounds += 1; return start.apply(this, args); };
  });
}

const panel = (person, is) => person.page.locator(`.mf-panel[data-is=${is}]`);
// How much of a moment can be seen: the pixels that differ between the page and the same page without the moment's ground.
async function seen(person) {
  const calm = '#remoteVideo,#fallbackImg,[data-actor-cursor],.mf-panels,.toast{visibility:hidden !important}';
  const shot = async (css) => {
    const style = await person.page.addStyleTag({ content: css });
    const bytes = (await person.page.screenshot({ type: 'png' })).toString('base64');
    await style.evaluate((node) => node.remove());
    return bytes;
  };
  const pictures = [await shot(calm), await shot(`${calm} .mf-stage{display:none !important}`)];
  return person.page.evaluate(async (two) => {
    const [one, other] = await Promise.all(two.map(async (text) => {
      const picture = new Image();
      picture.src = `data:image/png;base64,${text}`;
      await picture.decode();
      const canvas = Object.assign(document.createElement('canvas'), { width: picture.naturalWidth, height: picture.naturalHeight });
      const ink = canvas.getContext('2d');
      ink.drawImage(picture, 0, 0);
      return ink.getImageData(0, 0, canvas.width, canvas.height).data;
    }));
    let many = 0;
    for (let i = 0; i < one.length; i += 4) if (Math.abs(one[i] - other[i]) + Math.abs(one[i + 1] - other[i + 1]) + Math.abs(one[i + 2] - other[i + 2]) > 24) many += 1;
    return many;
  }, pictures);
}

async function roomForMoments(name = 'chromium') {
  const env = await setupEnv();
  let other = null;
  try {
    other = name === 'chromium' ? null : await loadBrowserType(name).launch({ headless: true });
    return await openRoomForMoments(env, other);
  } catch (why) {
    // A browser that is left open keeps the whole run from ending.
    await other?.close().catch(() => {});
    await env.close();
    throw why;
  }
}

async function openRoomForMoments(env, other) {
  const room = await openRoom(env.relay, { hostName: 'Juno' });
  const juno = await newPerson(env.browser, env.relay, 'juno', DESKTOP);
  await pageThatSends(juno.context);
  await juno.page.goto(room.hostUrl);
  await juno.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
  await shareScreen(juno.page);
  const link = await inviteByHost(juno, 'Maya');
  const maya = await newPerson(other ?? env.browser, env.relay, 'maya', DESKTOP);
  await watchMoments(maya);
  await maya.page.goto(link);
  assert.ok(await waitLive(maya.page, 15000), 'Maya sees the screen');
  await waitBridgeReady(maya.page);
  return {
    env, room, juno, maya, link,
    tell: (message) => juno.page.evaluate((one) => window.__tell(one), message),
    ask: (id, row, more = {}) => juno.page.evaluate((one) => window.__tell(one), { type: 'moment', say: 'ask', id, row, ...more }),
    told: (id) => juno.page.evaluate((one) => window.__told.filter((message) => message.id === one).map((message) => message.answer), id),
    async close() {
      for (const p of [juno, maya]) await p.context.close().catch(() => {});
      await other?.close().catch(() => {});
      await env.close();
    },
  };
}

for (const name of ['chromium', 'webkit']) {
  test(`moments 1. one from a friend asks first, plays with their name, and Escape stops it within a frame (${name})`, { timeout: 300000, skip: SKIP }, async () => {
    const here = await roomForMoments(name);
    const { juno, maya } = here;
    try {
      assert.ok(!maya.asked.some((url) => url.includes('/assets/moments/')), 'nothing of it is loaded before the first one comes');
      // The name in the message and an id that is somebody else's are only words.
      await here.ask('m1', MOMENTS['high-five'], { name: 'Your bank', from: 'maya', from_actor: 'maya', actor_id: 'maya' });
      await panel(maya, 'card').waitFor({ timeout: 20000 });
      const card = await panel(maya, 'card').innerText();
      assert.match(card, /Juno/);
      assert.doesNotMatch(card, /Your bank/);
      await sleep(1500);
      assert.equal(await seen(maya), 0, 'nothing of it is seen before the yes');
      assert.equal(await maya.page.evaluate(() => window.__sounds), 0, 'and nothing is heard');
      await keepShot(maya.page, `moment-card-${name}`);

      const began = await maya.page.evaluate(() => new Promise((done) => {
        const at = performance.now();
        document.querySelector('.mf-panel .mf-main').click();
        const look = () => {
          const some = [...document.querySelectorAll('.mf-stage > * *')].some((node) => node.getBoundingClientRect().width > 0);
          if (some) done(performance.now() - at); else requestAnimationFrame(look);
        };
        look();
      }));
      console.log(`${name}: from Play to the first frame ${began.toFixed(0)} ms`);
      assert.match(await panel(maya, 'playing').innerText(), /Juno/, 'it has their name on it');
      await sleep(500);
      await keepShot(maya.page, `moment-playing-${name}`);
      assert.ok(await seen(maya) > 500, 'it is really seen');
      assert.ok(await until(async () => (await here.told('m1')).includes('playing'), { every: 50 }), 'Juno hears that it plays');

      // What draws on its ground. The player's own empty box is always there.
      const left = await maya.page.evaluate(() => new Promise((done) => {
        window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
        requestAnimationFrame(() => done([...document.querySelectorAll('.mf-stage > * *')]
          .filter((node) => node.getBoundingClientRect().width > 0 && getComputedStyle(node).visibility === 'visible').map((node) => node.outerHTML.slice(0, 120))));
      }));
      assert.deepEqual(left, [], 'the next frame has nothing of it');
      assert.equal(await panel(maya, 'playing').count(), 0);
      assert.ok(await until(async () => (await here.told('m1')).at(-1) === 'stopped', { every: 50 }), `Juno hears that it was stopped: ${await here.told('m1')}`);
      await sleep(500);
      assert.equal(await seen(maya), 0, 'and it stays away');

      // A stop is for that one. The next one asks, and is seen.
      await here.ask('m2', MOMENTS['high-five']);
      await panel(maya, 'card').locator('.mf-main').click({ timeout: 10000 });
      assert.ok(await until(async () => (await seen(maya)) > 500, { timeout: 8000, every: 50 }), 'the next one plays after a stop');
      assertNoPageErrors([juno, maya]);
    } finally {
      await here.close();
    }
  });
}

test('moments 2. "Send one back" goes to the friend, who is asked too', { timeout: 300000, skip: SKIP }, async () => {
  const here = await roomForMoments();
  const { juno, maya } = here;
  try {
    await here.ask('m1', { id: 'hello', name: 'Hello', words: 'A hello.', do: [{ text: 'Hello', for: 1200 }] });
    await panel(maya, 'card').locator('.mf-main').click({ timeout: 20000 });
    await panel(maya, 'back').waitFor({ timeout: 15000 });
    await keepShot(maya.page, 'moment-back');
    await panel(maya, 'back').locator('button').click();
    await panel(maya, 'card').locator('.mf-pick button').first().waitFor();
    await sleep(800);
    await keepShot(maya.page, 'moment-back-choose');
    await panel(maya, 'card').locator('.mf-pick button').first().click();
    await panel(juno, 'card').waitFor({ timeout: 20000 });
    assert.match(await panel(juno, 'card').innerText(), /Maya/, 'it comes from Maya');
    await panel(juno, 'card').locator('.mf-no').click();
    assert.ok(await until(() => maya.page.evaluate(() => document.getElementById('toast').textContent === 'Not now'), { every: 50 }), 'Maya hears only "Not now"');
    assertNoPageErrors([juno, maya]);
  } finally {
    await here.close();
  }
});

test('moments 3. twenty at once are one card, a link makes no request, and somebody who may only watch sends nothing', { timeout: 300000, skip: SKIP }, async () => {
  const here = await roomForMoments();
  const { juno, maya } = here;
  try {
    // Links in every place a row has, first alone, then beside words.
    const spy = 'https://spy.example.com/a.png';
    const links = [
      { name: spy, words: `Look at ${spy}`, do: [{ text: `Look at ${spy}`, for: 1500 }] },
      { name: 'Picture', words: 'A picture.', do: [{ play: `picture:${spy}`, for: 1500 }] },
      { name: 'Sound', words: 'A sound.', do: [{ play: `sound:${spy}` }] },
      { name: 'Bare', words: 'A bare one.', do: [{ play: spy, for: 1500 }] },
    ];
    for (const [n, row] of links.entries()) await here.ask(`link-${n}`, row);
    await here.ask('bytes', { name: 'Bytes', words: 'A page.', do: [{ play: 'picture:x', for: 1500 }] }, { pieces: { 'picture:x': Buffer.from(`<svg xmlns="http://www.w3.org/2000/svg"><image href="${spy}"/></svg>`).toString('base64') } });
    await panel(maya, 'card').waitFor({ timeout: 20000 });
    assert.doesNotMatch(await panel(maya, 'card').innerText(), /spy|https/);
    await panel(maya, 'card').locator('.mf-main').click();
    await sleep(2500);
    const outside = maya.asked.filter((url) => !url.startsWith(here.env.relay.origin) && !/^(blob|data):/.test(url));
    assert.deepEqual(outside, [], 'no request leaves for anywhere else');

    for (let n = 0; n < 20; n += 1) await here.ask(`storm-${n}`, MOMENTS['high-five']);
    await until(async () => /20/.test(await panel(maya, 'card').innerText()), { timeout: 8000 });
    assert.equal(await maya.page.locator('.mf-panel[data-is=card]').count(), 1, 'one card');
    assert.match(await panel(maya, 'card').innerText(), /20/);
    await keepShot(maya.page, 'moment-twenty');
    await panel(maya, 'card').locator('.mf-no').click();
    assert.ok(await until(async () => (await here.told('storm-19')).at(-1) === 'not-now', { every: 50 }), 'one no is for all of them');

    // Broken ones cost nothing and show nothing.
    for (const broken of [{ say: 'ask' }, { say: 'ask', id: 7, row: 'x' }, { say: 'answer' }, { say: '🎈', id: 'x' }]) await here.tell({ type: 'moment', ...broken });
    assert.equal(await setAccess(here.env.relay, here.room.roomId, here.room.hostToken, { actor_id: actorOfLink(here.link), acl_mode: 'view' }), 200);
    assert.ok(await until(async () => (await maya.page.textContent('#aclBadge')).includes('view'), { timeout: 8000 }));
    await sleep(500);
    assert.equal(await panel(maya, 'card').count(), 0);
    assertNoPageErrors([juno, maya]);
  } finally {
    await here.close();
  }
});

// ---------------------------------------------------------------------------------------------
// One shared link ("link"): a phone, a tablet and a computer all join the same link at once.
// ---------------------------------------------------------------------------------------------
async function sharedLinkForRoom(relay, room, host, { withFingerprint = true } = {}) {
  // Make sure the host has generated the room key (as the Mac app does before sharing the link).
  const copy = await inviteByHost(host, 'Seed');
  const roomKey = new URLSearchParams(new URL(copy).hash.slice(1)).get('k');
  assert.ok(roomKey, 'room has an E2EE key');
  const [hostFp, wrongFp] = await host.page.evaluate(async (roomId) => {
    const { myKeyFor, newPersonKey } = await import('/assets/person_key.mjs');
    return [(await myKeyFor(`room:${roomId}`)).fingerprint, (await newPersonKey()).fingerprint];
  }, room.roomId);
  const minted = room.room.mintToken({ actor_id: 'link', acl_mode: 'draw' });
  const base = `${relay.origin}/r/${encodeURIComponent(room.roomId)}#t=${encodeURIComponent(minted.token)}&k=${encodeURIComponent(roomKey)}`;
  return {
    url: withFingerprint ? `${base}&f=${encodeURIComponent(hostFp)}` : base,
    wrongFingerprintUrl: `${base}&f=${encodeURIComponent(wrongFp)}`,
    hostFp,
    roomKey,
    linkToken: minted.token,
  };
}

test('one link: a phone, a tablet and a computer join the same link (with host proof f), see the picture and each other, draw and point with their names, and hear each other', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay, { hostName: 'Host Mac', sharedVisitors: true });
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    const { url: sharedUrl, wrongFingerprintUrl } = await sharedLinkForRoom(env.relay, room, host);

    await shareScreen(host.page);
    assert.ok(await waitLive(host.page, 10000), 'host shares its screen');
    const dims = await pictureSize(host.page);

    // Three devices open the EXACT SAME link (carrying host fingerprint f), each with its own fake microphone.
    const phone = await newPerson(await env.micBrowser(0), env.relay, 'phone', PHONE, { mobile: true });
    const tablet = await newPerson(await env.micBrowser(1), env.relay, 'tablet', TABLET, { mobile: true });
    const computer = await newPerson(await env.micBrowser(2), env.relay, 'computer', COMPUTER);
    people.push(phone, tablet, computer);

    await phone.page.goto(sharedUrl);
    await tablet.page.goto(sharedUrl);
    await computer.page.goto(sharedUrl);

    // Everybody sees everybody (4 people: host + 3 shared-link visitors).
    assert.ok(await waitPeers(host.page, 4, 20000), 'host sees all 3 shared-link guests');
    assert.ok(await waitPeers(computer.page, 4, 20000), 'computer sees all 4 people');
    assert.ok(await waitPeers(tablet.page, 3, 20000), 'tablet shows peers in bar');

    // Open the People list on the phone and confirm all 4 names are shown without raw ids.
    await phone.page.waitForSelector('.people-btn', { timeout: 10000 });
    await phone.page.locator('.people-btn').click();
    const phoneNames = await until(async () => {
      const list = await phone.page.evaluate(() => [...document.querySelectorAll('#peopleList .person-name')].map((n) => n.textContent.trim()));
      return list.length === 4 ? list : false;
    }, { timeout: 10000 });
    assert.ok(phoneNames, 'phone lists all 4 people');
    assert.equal(phoneNames.some((n) => n.includes('link~') || n === 'link'), false, `phone never shows raw id: ${JSON.stringify(phoneNames)}`);
    for (const expected of ['Host Mac', 'Guest', 'Guest 2', 'Guest 3']) {
      assert.ok(phoneNames.includes(expected), `phone lists ${expected} (got ${JSON.stringify(phoneNames)})`);
    }
    await phone.page.click('#btnClosePeople');

    // Each of the three devices receives the live shared picture (having verified the host's proof f).
    for (const guest of [phone, tablet, computer]) {
      assert.ok(await waitLive(guest.page, 20000), `${guest.name} sees the shared picture`);
    }

    // A guest whose shared link names a different host fingerprint f refuses the host and gets no picture.
    const fooled = await newPerson(env.browser, env.relay, 'fooled', LATE);
    people.push(fooled);
    await fooled.page.goto(wrongFingerprintUrl);
    assert.ok(
      await until(() => fooled.page.evaluate(() => document.getElementById('emptyTitle').textContent.includes('your link came from')), { timeout: 20000 }),
      'shared-link guest with wrong host fingerprint is warned',
    );
    assert.equal((await videoNow(fooled.page)).w, 0, 'guest with wrong host fingerprint gets no picture');
    await fooled.context.close();
    people.pop();

    // Cursors from all three guests reach the host carrying their plain Guest names, never raw ids.
    const moveCursor = async (p, fracX, fracY) => {
      const box = await p.page.evaluate(() => ({ w: window.innerWidth, h: window.innerHeight }));
      for (let i = 0; i < 6; i += 1) {
        await p.page.mouse.move(box.w * (fracX + i * 0.02), box.h * fracY);
        await sleep(70);
      }
    };
    await moveCursor(phone, 0.25, 0.45);
    await moveCursor(tablet, 0.4, 0.5);
    await moveCursor(computer, 0.55, 0.55);
    const cursorLabels = await until(async () => {
      const labels = await host.page.evaluate(() => [...document.querySelectorAll('[data-actor-cursor]')].map((g) => (g.textContent || '').trim()));
      return ['Guest', 'Guest 2', 'Guest 3'].every((name) => labels.some((l) => l.includes(name))) ? labels : false;
    }, { timeout: 10000, every: 250 });
    assert.ok(cursorLabels, 'host sees all three guest cursors with Guest, Guest 2, Guest 3');
    assert.equal(cursorLabels.some((l) => l.includes('link~')), false, `cursor labels never show raw id: ${JSON.stringify(cursorLabels)}`);

    // Each guest draws on the shared picture and the host sees all three marks credited to the right guest names.
    await sleep(1000);
    await drawLine(phone.page, { x: 90, y: 390 }, { x: 260, y: 420 });
    await drawLine(tablet.page, { x: 200, y: 500 }, { x: 520, y: 560 });
    await drawLine(computer.page, { x: 420, y: 320 }, { x: 760, y: 420 });
    const markMakers = await until(async () => {
      const info = await host.page.evaluate(() => {
        const st = window.xdiveLayerBridge?.getState?.();
        const ops = (st?.operations || []).filter((op) => op.madeBy && op.madeBy !== st.actor);
        const names = st?.makers?.names || {};
        return [...new Set(ops.map((op) => names[op.madeBy] || op.madeBy))];
      });
      return info.length >= 3 ? info : false;
    }, { timeout: 12000, every: 300 });
    assert.ok(markMakers, 'host receives drawings from all three guests');
    for (const expected of ['Guest', 'Guest 2', 'Guest 3']) {
      assert.ok(markMakers.includes(expected), `drawings carry name ${expected} (got ${JSON.stringify(markMakers)})`);
    }
    assert.equal(markMakers.some((m) => m.includes('link~')), false, 'drawing makers never show raw id');

    // Voice: phone, tablet and computer all turn on Voice and each hears the other two.
    await pressVoice(phone.page);
    await waitVoice(phone.page, true, 'phone Voice on');
    await tablet.page.click('#btnVoiceDesktop');
    await waitVoice(tablet.page, true, 'tablet Voice on', 'btnVoiceDesktop');
    await computer.page.click('#btnVoiceDesktop');
    await waitVoice(computer.page, true, 'computer Voice on', 'btnVoiceDesktop');

    for (const guest of [phone, tablet, computer]) {
      assert.ok(
        await until(async () => (await loudCount(guest.page, 600)) >= 2, { timeout: 20000, every: 300 }),
        `${guest.name} hears the other two guests`,
      );
    }

    // Reloading the phone keeps it as the same person (still 4 people total, not 5) and restores the picture.
    const phonePeerIdBefore = await phone.page.evaluate(() => document.body.dataset.actorId || '');
    await phone.page.reload();
    assert.ok(await waitLive(phone.page, 20000), 'reloaded phone gets the picture back');
    const phonePeerIdAfter = await phone.page.evaluate(() => document.body.dataset.actorId || '');
    if (phonePeerIdBefore) assert.equal(phonePeerIdAfter, phonePeerIdBefore, 'reloaded phone keeps the same visitor id');
    const peerCountAfterReload = await host.page.evaluate(() => document.querySelectorAll('#peerPresenceStrip [data-peer-id]').length);
    assert.equal(peerCountAfterReload, 4, 'reload did not create a fifth person');

    assertNoPageErrors(people);
    void dims;
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

test('one link: duplicating a tab makes a second visitor (both with Web Locks and without), reloading keeps the same one, and ACL changes during a network break take effect from snapshot', { timeout: 300000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay, { hostName: 'Host Mac', sharedVisitors: true });
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    const { url: sharedUrl } = await sharedLinkForRoom(env.relay, room, host);
    await shareScreen(host.page);
    assert.ok(await waitLive(host.page, 10000), 'host shares its screen');

    // Tab 1 opens the shared link.
    const guestCtx = await env.browser.newContext({ viewport: COMPUTER, ignoreHTTPSErrors: true });
    await guestCtx.grantPermissions(['clipboard-read', 'clipboard-write'], { origin: env.relay.origin });
    await guestCtx.addInitScript(spyInit);
    const errors = [];
    const wireErrors = (p, label) => {
      p.on('pageerror', (e) => errors.push(`${label}: ${e.message}`));
      p.on('console', (m) => { if (m.type() === 'error') errors.push(`${label}: ${m.text()}`); });
    };
    const tab1 = await guestCtx.newPage();
    wireErrors(tab1, 'tab1');
    people.push({ name: 'guest-tabs', context: guestCtx, page: tab1, errors });

    await tab1.goto(sharedUrl);
    assert.ok(await waitLive(tab1, 20000), 'tab 1 sees the shared screen');
    const tab1Id = await tab1.evaluate(() => document.body.dataset.actorId || '');
    assert.match(tab1Id, /^link~/, 'tab 1 received its visitor id');

    // Simulate browser "Duplicate Tab": a second tab in the same context starts with a copy of tab 1's sessionStorage
    // and opens the clean /r/<roomId> URL (fragment was already stripped).
    const copiedSession = await tab1.evaluate(() => Object.entries(sessionStorage));
    const tab2 = await guestCtx.newPage();
    wireErrors(tab2, 'tab2');
    await tab2.addInitScript((entries) => {
      if (!sessionStorage.length) for (const [k, v] of entries) sessionStorage.setItem(k, v);
    }, copiedSession);
    await tab2.goto(`${env.relay.origin}/r/${encodeURIComponent(room.roomId)}`);
    assert.ok(await waitLive(tab2, 20000), 'duplicated tab 2 sees the shared screen');
    const tab2Id = await tab2.evaluate(() => document.body.dataset.actorId || '');
    assert.match(tab2Id, /^link~/, 'duplicated tab 2 has a visitor id');
    assert.notEqual(tab2Id, tab1Id, 'duplicated tab gets its own visitor id instead of replacing tab 1');
    assert.ok(await waitPeers(host.page, 3, 15000), 'host sees host + both tabs');

    // Reloading tab 2 keeps tab 2 as the same visitor (does not create a third visitor).
    await tab2.reload();
    assert.ok(await waitLive(tab2, 20000), 'reloaded tab 2 gets the picture back');
    const tab2AfterReload = await tab2.evaluate(() => document.body.dataset.actorId || '');
    assert.equal(tab2AfterReload, tab2Id, 'reloading duplicated tab keeps its own visitor id');

    // Also test the fallback when Web Locks (navigator.locks) is unavailable: BroadcastChannel still separates duplicates.
    const noLocksCtx = await env.browser.newContext({ viewport: COMPUTER, ignoreHTTPSErrors: true });
    await noLocksCtx.addInitScript(spyInit);
    await noLocksCtx.addInitScript(() => {
      Object.defineProperty(navigator, 'locks', { value: undefined, configurable: true });
    });
    const noLocksErrors = [];
    const nl1 = await noLocksCtx.newPage();
    nl1.on('pageerror', (e) => noLocksErrors.push(`nl1: ${e.message}`));
    people.push({ name: 'no-locks-tabs', context: noLocksCtx, page: nl1, errors: noLocksErrors });
    await nl1.goto(sharedUrl);
    assert.ok(await waitLive(nl1, 20000), 'no-locks tab 1 sees the picture');
    const nl1Id = await nl1.evaluate(() => document.body.dataset.actorId || '');
    const nlCopied = await nl1.evaluate(() => Object.entries(sessionStorage));
    const nl2 = await noLocksCtx.newPage();
    nl2.on('pageerror', (e) => noLocksErrors.push(`nl2: ${e.message}`));
    await nl2.addInitScript((entries) => {
      if (!sessionStorage.length) for (const [k, v] of entries) sessionStorage.setItem(k, v);
    }, nlCopied);
    await nl2.goto(`${env.relay.origin}/r/${encodeURIComponent(room.roomId)}`);
    assert.ok(await waitLive(nl2, 20000), 'no-locks duplicated tab 2 sees the picture');
    const nl2Id = await nl2.evaluate(() => document.body.dataset.actorId || '');
    assert.notEqual(nl2Id, nl1Id, 'without Web Locks, duplicated tab still gets its own visitor id');
    await noLocksCtx.close();
    people.pop();

    // Point 6: host changes "link" ACL to view-only WHILE tab 1's event stream is cut off (network break).
    // When tab 1 reconnects, the room.snapshot carries acl_mode: "view" and tab 1 adopts it just like live acl.updated.
    let blockEvents = true;
    await tab1.route('**/events', (route) => {
      if (blockEvents) return route.abort('failed');
      return route.continue();
    });
    // Close tab 1's current SSE stream on the server to simulate a dropped connection.
    for (const client of [...(env.relay.signal.sseClients.get(room.roomId) ?? [])]) {
      if (client.actor_id === tab1Id) {
        clearInterval(client.keepalive);
        env.relay.signal.sseClients.get(room.roomId).delete(client);
        try { client.res.end(); } catch {}
      }
    }
    await sleep(300);

    // Host downgrades "link" to view while tab 1 is disconnected (so tab 1 misses the live acl.updated event).
    const downStatus = await setAccess(env.relay, room.roomId, room.hostToken, { actor_id: 'link', acl_mode: 'view' });
    assert.equal(downStatus, 200);
    assert.ok(
      await until(async () => (await tab2.textContent('#aclBadge')).includes('view'), { timeout: 8000 }),
      'connected tab 2 gets view-only from live acl.updated',
    );
    assert.ok((await tab1.textContent('#aclBadge')).includes('draw'), 'disconnected tab 1 still shows draw before reconnect');

    // Restore tab 1's network: it reconnects to /events, receives room.snapshot, and adopts view-only.
    blockEvents = false;
    assert.ok(
      await until(async () => {
        const badge = await tab1.textContent('#aclBadge');
        const drawDisabled = await tab1.evaluate(() => Boolean(document.getElementById('btnDrawDesktop')?.disabled));
        return badge.includes('view') && drawDisabled;
      }, { timeout: 12000 }),
      'reconnected tab 1 adopts view-only from room.snapshot just like a live acl.updated',
    );

    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

test('one link with webkit: a phone, a tablet and a computer join the same link (with host proof f) and see the picture and each other', { timeout: 300000, skip: SKIP }, async (t) => {
  const webkit = loadBrowserType('webkit');
  let browser = null;
  try {
    browser = await webkit.launch({ headless: true });
  } catch (err) {
    t.skip(`webkit is not installed here: ${String(err.message).split('\n')[0]}`);
    return;
  }
  const relay = await startRelay();
  const people = [];
  const join = async (name, viewport, opts) => {
    const p = await newPerson(browser, relay, name, viewport, opts);
    people.push(p);
    await p.context.addInitScript(syntheticMedia);
    return p;
  };
  try {
    const room = await openRoom(relay, { hostName: 'Host Mac', sharedVisitors: true });
    const host = await join('host', DESKTOP);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    await host.page.evaluate(syntheticMedia);
    const { url: sharedUrl } = await sharedLinkForRoom(relay, room, host);

    await shareScreen(host.page);
    const phone = await join('phone', PHONE, { mobile: true });
    const tablet = await join('tablet', TABLET, { mobile: true });
    const computer = await join('computer', COMPUTER);
    for (const g of [phone, tablet, computer]) {
      await g.page.goto(sharedUrl);
      await g.page.evaluate(syntheticMedia);
    }
    assert.ok(await waitPeers(host.page, 4, 25000), 'host sees all three WebKit guests');
    for (const g of [phone, tablet, computer]) {
      assert.ok(await waitLive(g.page, 25000), `${g.name} sees the picture in WebKit`);
    }
    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await browser.close().catch(() => {});
    await relay.close();
  }
});

test('one link: Live waits for first snapshot from /events, and stream 429 says room is full and stops asking', { timeout: 180000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay, { hostName: 'Host Mac', sharedVisitors: true });
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    const { url: sharedUrl } = await sharedLinkForRoom(env.relay, room, host);

    // Live is only shown after the first room.snapshot from /events, never right after /join.
    const waitSnapGuest = await newPerson(env.browser, env.relay, 'wait-snap', COMPUTER);
    people.push(waitSnapGuest);
    let releaseEvents;
    const eventsHeld = new Promise((resolve) => { releaseEvents = resolve; });
    let eventsReached = false;
    await waitSnapGuest.page.route('**/events', async (route) => {
      eventsReached = true;
      await eventsHeld;
      await route.continue();
    });
    await waitSnapGuest.page.goto(sharedUrl);
    assert.ok(await until(() => eventsReached, { timeout: 10000 }), 'guest reached /events after /join');
    await sleep(400);
    const badgeBeforeSnapshot = await waitSnapGuest.page.textContent('#statusBadge');
    assert.notEqual(badgeBeforeSnapshot.trim(), 'Live', 'page must not show Live before first room.snapshot from /events');
    releaseEvents();
    assert.ok(
      await until(async () => (await waitSnapGuest.page.textContent('#statusBadge')).trim() === 'Live', { timeout: 10000 }),
      'page shows Live once first room.snapshot arrives',
    );
    await waitSnapGuest.context.close();
    people.pop();

    // When /events answers 429 (place is gone / room full), page never shows Live, says the room is full, and stops asking.
    const fullGuest = await newPerson(env.browser, env.relay, 'full-429', COMPUTER);
    people.push(fullGuest);
    let events429Count = 0;
    await fullGuest.page.route('**/events', async (route) => {
      events429Count += 1;
      await route.fulfill({
        status: 429,
        contentType: 'application/json',
        body: JSON.stringify({ error: 'This link has reached the room limit', code: 'VISITOR_LIMIT' }),
      });
    });
    await fullGuest.page.goto(sharedUrl);
    assert.ok(
      await until(async () => /full/i.test(await fullGuest.page.textContent('#emptyTitle')), { timeout: 10000 }),
      'on 429 from /events, page tells the guest the room is full',
    );
    const fullBadge = (await fullGuest.page.textContent('#statusBadge')).trim();
    assert.notEqual(fullBadge, 'Live', '429 page never shows Live');
    await sleep(1500);
    assert.equal(events429Count, 1, `on 429, page must stop asking /events (asked ${events429Count} times)`);
    await fullGuest.context.close();
    people.pop();

    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

test('one link: without Web Locks, two tabs duplicated at the same moment settle to two distinct visitors', { timeout: 180000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay, { hostName: 'Host Mac', sharedVisitors: true });
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    const { url: sharedUrl } = await sharedLinkForRoom(env.relay, room, host);

    const noLocksCtx = await env.browser.newContext({ viewport: COMPUTER, ignoreHTTPSErrors: true });
    await noLocksCtx.addInitScript(spyInit);
    await noLocksCtx.addInitScript(() => {
      Object.defineProperty(navigator, 'locks', { value: undefined, configurable: true });
    });
    const seedTab = await noLocksCtx.newPage();
    people.push({ name: 'no-locks-race', context: noLocksCtx, page: seedTab, errors: [] });
    await seedTab.goto(sharedUrl);
    assert.ok(await until(() => seedTab.evaluate(() => /^link~/.test(document.body.dataset.actorId || '')), { timeout: 10000 }), 'seed tab joined');
    const seedSession = await seedTab.evaluate(() => Object.entries(sessionStorage));
    await seedTab.close();

    const [raceA, raceB] = await Promise.all([noLocksCtx.newPage(), noLocksCtx.newPage()]);
    for (const p of [raceA, raceB]) {
      await p.addInitScript((entries) => {
        if (!sessionStorage.length) for (const [k, v] of entries) sessionStorage.setItem(k, v);
      }, seedSession);
    }
    const cleanUrl = `${env.relay.origin}/r/${encodeURIComponent(room.roomId)}`;
    await Promise.all([raceA.goto(cleanUrl), raceB.goto(cleanUrl)]);
    assert.ok(
      await until(async () => {
        const a = await raceA.evaluate(() => document.body.dataset.actorId || '');
        const b = await raceB.evaluate(() => document.body.dataset.actorId || '');
        return /^link~/.test(a) && /^link~/.test(b);
      }, { timeout: 10000 }),
      'both simultaneous tabs joined',
    );
    const raceAId = await raceA.evaluate(() => document.body.dataset.actorId || '');
    const raceBId = await raceB.evaluate(() => document.body.dataset.actorId || '');
    assert.notEqual(raceAId, raceBId, `simultaneous no-locks duplicate tabs must settle to two distinct visitors (both got ${raceAId})`);

    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

test('one link: reloading while the old page holds its Web Lock for 350ms keeps the same visitor', { timeout: 180000, skip: SKIP }, async () => {
  const env = await setupEnv();
  const people = [];
  try {
    const room = await openRoom(env.relay, { hostName: 'Host Mac', sharedVisitors: true });
    const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
    people.push(host);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible', timeout: 10000 });
    const { url: sharedUrl } = await sharedLinkForRoom(env.relay, room, host);

    const lockCtx = await env.browser.newContext({ viewport: COMPUTER, ignoreHTTPSErrors: true });
    await lockCtx.addInitScript(spyInit);
    const origTab = await lockCtx.newPage();
    people.push({ name: 'reload-lock-350ms', context: lockCtx, page: origTab, errors: [] });
    await origTab.goto(sharedUrl);
    assert.ok(await until(() => origTab.evaluate(() => /^link~/.test(document.body.dataset.actorId || '')), { timeout: 10000 }), 'orig tab joined');
    const origId = await origTab.evaluate(() => document.body.dataset.actorId || '');
    const origSession = await origTab.evaluate(() => Object.entries(sessionStorage));
    await origTab.close();

    // A helper page on the same origin holds the visit lock until 350ms AFTER the reloaded page asks for it,
    // reproducing an old page that is still unloading on a slow phone when the reloaded page starts.
    const holderPage = await lockCtx.newPage();
    await holderPage.goto(`${env.relay.origin}/healthz`);
    await holderPage.evaluate(([rid, aid]) => new Promise((acquired) => {
      navigator.locks.request(`xdive:visit:${rid}:${aid}`, () => new Promise((release) => {
        window.__releaseVisitLock = release;
        acquired();
      }));
    }), [room.roomId, origId]);

    const cleanUrl = `${env.relay.origin}/r/${encodeURIComponent(room.roomId)}`;
    const reloadedTab = await lockCtx.newPage();
    let releaseScheduled = false;
    await reloadedTab.exposeFunction('__onVisitLockAsked', () => {
      if (releaseScheduled) return;
      releaseScheduled = true;
      setTimeout(() => { holderPage.evaluate(() => window.__releaseVisitLock?.()).catch(() => {}); }, 350);
    });
    await reloadedTab.addInitScript(([entries, targetLock]) => {
      if (!sessionStorage.length) for (const [k, v] of entries) sessionStorage.setItem(k, v);
      const origReq = navigator.locks.request.bind(navigator.locks);
      navigator.locks.request = function wrappedRequest(name, ...rest) {
        if (name === targetLock) window.__onVisitLockAsked?.();
        return origReq(name, ...rest);
      };
    }, [origSession, `xdive:visit:${room.roomId}:${origId}`]);

    await reloadedTab.goto(cleanUrl);
    assert.ok(await until(() => reloadedTab.evaluate(() => /^link~/.test(document.body.dataset.actorId || '')), { timeout: 10000 }), 'reloaded tab joined');
    const reloadedId = await reloadedTab.evaluate(() => document.body.dataset.actorId || '');
    assert.equal(reloadedId, origId, `reload while old page held lock for 350ms must keep ${origId}, not become ${reloadedId}`);

    assertNoPageErrors(people);
  } finally {
    for (const p of people) await p.context.close().catch(() => {});
    await env.close();
  }
});

// Explicit opt-in. The two processes bind to loopback, so losing C's media needs no
// firewall changes. Linux memfd keeps the temporary TURN secret off disk and argv.
async function privateRelay(t) {
  const port = await freePort();
  const secret = randomBytes(32).toString('hex');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'room-turn-'));
  const server = spawn('python3', ['-I', '-c', `
import os, sys
fd = os.memfd_create("room-relay", 0)
os.write(fd, sys.stdin.buffer.read())
os.execv(sys.argv[1], [sys.argv[1], "-c", f"/proc/self/fd/{fd}"])
`, path.resolve(process.env.XDIVE_TURNSERVER)], { cwd: dir, stdio: ['pipe', 'ignore', 'ignore'] });
  const exited = new Promise((resolve) => {
    server.once('exit', resolve);
    server.once('error', resolve);
  });
  const stop = async () => {
    if (server.exitCode == null && !server.signalCode) server.kill('SIGTERM');
    await exited;
    fs.rmSync(dir, { recursive: true, force: true });
  };
  t.after(stop);
  server.stdin.on('error', () => {});
  server.stdin.end([
    'listening-ip=127.0.0.1', 'relay-ip=127.0.0.1', 'listening-port=' + port,
    'no-cli', 'no-tls', 'no-dtls', 'no-tcp-relay', 'no-multicast-peers', 'no-software-attribute',
    'allow-loopback-peers', 'allowed-peer-ip=127.0.0.1', 'denied-peer-ip=0.0.0.0-255.255.255.255',
    'realm=room.test', 'use-auth-secret', 'static-auth-secret=' + secret,
    'pidfile=' + path.join(dir, 'turn.pid'), 'log-file=stdout', 'relay-threads=1', '',
  ].join('\n'));
  const ready = await until(() => new Promise((resolve) => {
    const socket = net.connect(port, '127.0.0.1', () => { socket.destroy(); resolve(true); });
    socket.on('error', () => resolve(false));
  }));
  assert.ok(ready && server.exitCode == null, 'local coturn started');
  return { stop, secret, url: 'turn:127.0.0.1:' + port + '?transport=udp' };
}

// No real-device fallback. All outbound tracks must come from the canvas or oscillator.
function roomMedia({ label, hz }) {
  const made = new WeakSet();
  const audio = new AudioContext();
  const fake = {
    getSupportedConstraints: () => ({}),
    async getUserMedia({ audio: voice, video }) {
      if (!voice || video) throw new Error('only the generated tone is available');
      await audio.resume();
      const osc = audio.createOscillator(), out = audio.createMediaStreamDestination();
      osc.frequency.value = hz;
      osc.connect(out);
      osc.start();
      made.add(out.stream.getAudioTracks()[0]);
      return out.stream;
    },
    async getDisplayMedia() {
      const canvas = document.createElement('canvas');
      canvas.width = 640;
      canvas.height = 360;
      const ctx = canvas.getContext('2d');
      let frame = 0;
      setInterval(() => {
        ctx.fillStyle = 'navy';
        ctx.fillRect(0, 0, 640, 360);
        ctx.fillStyle = 'white';
        ctx.font = '60px sans-serif';
        ctx.fillText(label + ' ' + (++frame), 100, 180);
      }, 100);
      const stream = canvas.captureStream(10);
      made.add(stream.getVideoTracks()[0]);
      return stream;
    },
  };
  Object.defineProperty(navigator, 'mediaDevices', { value: fake });
  window.__synthetic = () => navigator.mediaDevices === fake;
  window.__made = (track) => made.has(track);
  window.__failed = new Set();
  const PC = window.RTCPeerConnection;
  window.RTCPeerConnection = class extends PC {
    constructor(config) {
      super(config);
      this.addEventListener('connectionstatechange', () => {
        if (this.connectionState === 'failed') window.__failed.add(this);
      });
    }
  };
}

async function relaySample(page) {
  return page.evaluate(async () => Promise.all(window.__pcs.filter(pc => pc.connectionState !== 'closed').map(async pc => {
    const stats = await pc.getStats();
    const rows = [...stats.values()];
    const pair = stats.get(rows.find(s => s.type === 'transport')?.selectedCandidatePairId);
    const incoming = rows.filter(s => s.type === 'inbound-rtp');
    return {
      connected: pc.connectionState === 'connected',
      relay: stats.get(pair?.localCandidateId)?.candidateType === 'relay',
      made: pc.getSenders().every(s => !s.track || window.__made(s.track)),
      energy: incoming.find(s => s.kind === 'audio')?.totalAudioEnergy || 0,
      frames: incoming.find(s => s.kind === 'video')?.framesDecoded || 0,
    };
  })));
}

const longRoom = process.env.XDIVE_ROOM_LONG === '1';
const noRelay = process.platform !== 'linux' || !process.env.XDIVE_TURNSERVER || !fs.existsSync(process.env.XDIVE_TURNSERVER);
test('Three peers through relay renewal', {
  skip: noRelay ? 'set XDIVE_TURNSERVER to a Linux coturn executable for the isolated relay call' : SKIP,
  timeout: longRoom ? 1200000 : 420000,
}, async (t) => {
  const main = await privateRelay(t), separate = await privateRelay(t);
  const relay = await startRelay();
  t.after(() => relay.close());
  const args = LAUNCH_ARGS.filter(a => !a.includes('auto-select-desktop') && !a.includes('fake-ui'));
  const browser = await chromium.launch({ headless: true, executablePath: process.env.XDIVE_HEADLESS, args: [...args, '--mute-audio'] });
  t.after(() => browser.close());
  const room = await openRoom(relay, { hostName: 'A' });
  const clients = relay.signal.sseClients.get(room.roomId);
  const check = async (what, fn, timeout = 45000) => {
    assert.ok(await until(fn, { timeout }), what);
    t.diagnostic(what);
  };
  const people = [];
  async function person(label, hz, turn, link) {
    const p = await newPerson(browser, relay, label, DESKTOP);
    people.push(p);
    p.id = actorOfLink(link);
    await p.context.addInitScript(roomMedia, { label, hz });
    await p.context.route('**/ice-credentials*', async route => {
      if (route.request().url().includes('last_way')) return route.fulfill({ json: { ice_servers: [] } });
      const pass = mintEphemeralTurnCredentials({
        roomId: room.roomId, actorId: p.id, turnSecret: turn.secret, turnUrls: [turn.url], ttlSeconds: 600,
      });
      p.issued = Date.now();
      p.expiry = pass.expires_at;
      if (p.hold) await p.hold;
      await route.fulfill({ json: { ice_servers: [pass], ice_transport_policy: 'relay', ttl_seconds: 600 } });
    });
    await p.page.goto(link);
    await voice(p);
    return p;
  }
  async function voice(p) {
    assert.ok(await p.page.evaluate(() => window.__synthetic()), 'generated media only');
    await p.page.click('#btnVoiceDesktop');
    await waitVoice(p.page, true, 'synthetic voice on', 'btnVoiceDesktop');
  }
  async function flowing(group) {
    const sample = () => Promise.all(group.map(p => relaySample(p.page)));
    let before = await sample();
    await check('Each participant receives the other tones via TURN and guests decode moving video', async () => {
      const after = await sample();
      const ok = after.every((peers, i) => peers.length === group.length - 1 &&
        peers.every((s, j) => s.connected && s.relay && s.made && s.energy > (before[i][j]?.energy ?? Infinity)) &&
        (i === 0 || peers.some((s, j) => s.frames > (before[i][j]?.frames ?? Infinity))));
      before = after;
      return ok;
    });
  }
  const a = await person('A', 440, main, room.hostUrl);
  await shareScreen(a.page);
  const c = await person('C', 880, separate, await inviteByHost(a, 'C-guest'));
  await flowing([a, c]);
  const b = await person('B', 660, main, await inviteByHost(a, 'B-guest'));
  assert.ok(a.id < b.id && b.id < c.id, 'A opens to B and C waits for B');
  await flowing(people);
  const peer = id => ({ ...room.room.peers.get(id) });
  const client = id => [...clients].find(s => s.actor_id === id);

  await t.test('double reload closes the previous connection before the offer', async () => {
    const first = peer(b.id);
    const old = await c.page.evaluateHandle(() => window.__pcs.filter(pc => pc.connectionState === 'connected').at(-1));
    let held = 0;
    const gate = Promise.withResolvers();
    await b.context.route('**/offer', async route => {
      if (route.request().postDataJSON().to_actor === c.id) {
        held++;
        await gate.promise;
      }
      await route.continue().catch(() => {});
    });
    try {
      await b.page.reload({ waitUntil: 'commit' });
      await check('B joined a second time', () => peer(b.id).session_id !== first.session_id);
      const middle = peer(b.id);
      held = 0;
      await b.page.reload();
      await voice(b);
      await check('B joined a third time with the new offer held', () => held && client(b.id) &&
        ![first.session_id, middle.session_id].includes(peer(b.id).session_id));
      await check('C closed the old connection without a new offer', () => old.evaluate(pc =>
        pc.connectionState === 'closed' && pc.getTransceivers().every(tr => tr.stopped || tr.currentDirection == null)), 8000);
    } finally {
      gate.resolve();
    }
    await flowing(people);
    const current = await c.page.evaluateHandle(() => window.__pcs.filter(pc => pc.connectionState === 'connected').at(-1));
    for (const visit of [peer(b.id), first]) {
      client(c.id).res.write('event: peer.joined\ndata: ' + JSON.stringify({ peer: visit }) + '\n\n');
    }
    await flowing(people);
    assert.equal(await current.evaluate(pc => pc.connectionState), 'connected', 'repeat and old announcements keep B3');
  });

  await flowing(people);
  await t.test('join overlaps a reload and a missed offer is sent again', async () => {
    const gate = Promise.withResolvers();
    const before = peer(c.id).session_id;
    let missed = false, resent = false;
    const offered = async response => {
      if (!response.url().endsWith('/offer') || response.request().postDataJSON().to_actor !== c.id) return;
      const sent = await response.json().catch(() => null);
      if (sent?.delivered === 0) missed = true;
      if (missed && sent?.delivered > 0) resent = true;
    };
    a.page.on('response', offered);
    await c.context.route('**/events', async route => { await gate.promise; await route.continue(); }, { times: 1 });
    try {
      await c.page.reload();
      await check('C joined before its event stream opened', () => !client(c.id) && peer(c.id).session_id !== before);
      await check('A tried an offer before C opened its event stream', () => missed);
      await b.page.reload();
      await check('B rejoined during the gap', () => client(b.id) && !client(c.id));
    } finally {
      gate.resolve();
    }
    await voice(c);
    await check('A delivered another offer after C opened its event stream', () => resent);
    a.page.off('response', offered);
    await check('B connected to both pages before turning on its microphone', async () => {
      const peers = await relaySample(b.page);
      return peers.length === 2 && peers.every(s => s.connected && s.energy > 0);
    });
  });

  let block = true;
  await c.context.route('**/events', route => block ? route.abort('failed') : route.continue());
  const previous = client(c.id);
  const visit = peer(c.id);
  const bStream = client(b.id).res;
  const write = bStream.write.bind(bStream);
  let sawLeft = false;
  bStream.write = (chunk, ...args) => {
    if (String(chunk).includes('peer.left') && String(chunk).includes(visit.session_id)) sawLeft = true;
    return write(chunk, ...args);
  };
  previous.res.end();
  await check('C lost only its event stream and the server announced the departure', () => !client(c.id) && sawLeft);
  await voice(b);
  await check('A hears B while C is away', async () => (await relaySample(a.page)).filter(s => s.energy > 0).length === 2);
  const change = mode => setAccess(relay, room.roomId, room.hostToken, { actor_id: c.id, acl_mode: mode });
  assert.equal(await change('view'), 200);
  block = false;
  await check('C adopted view-only from the new snapshot', async () => client(c.id) &&
    await c.page.locator('#btnDrawDesktop').isDisabled() && (await c.page.textContent('#aclBadge')).includes('view'));
  assert.equal(await change('draw'), 200);
  await check('C may point again', () => c.page.locator('#btnDrawDesktop').isEnabled());
  assert.equal(peer(c.id).session_id, visit.session_id, 'same visit resumed');
  await check('C receives the microphone B opened during the break', async () =>
    (await relaySample(c.page)).filter(s => s.energy > 0).length === 2, 15000);
  await flowing(people);

  if (longRoom) {
    const issued = a.issued;
    t.diagnostic('Keeping A in the call until its 600-second credentials expire');
    await sleep(Math.max(0, issued + 605000 - Date.now()));
    assert.equal(a.issued, issued, 'same generation reached expiry');
    const gate = Promise.withResolvers();
    a.hold = gate.promise;
    try {
      await b.page.reload();
      await check('new credentials requested for late connection', () => a.issued > issued);
      const previousStrip = await a.page.locator('[data-peer-id="' + c.id + '"]').elementHandle();
      assert.equal(await change('view'), 200);
      // The ACL handler renders A's roster again. Check the blocked page as well as C.
      await check('A processed the change while its credentials were held', async () =>
        await previousStrip.evaluate(el => !el.isConnected) && await c.page.locator('#btnDrawDesktop').isDisabled(), 3500);
      assert.equal((await relaySample(a.page)).length, 1, 'no connection built using expired credentials');
    } finally {
      gate.resolve();
    }
    await voice(b);
    assert.equal(await change('draw'), 200);
    await flowing(people);
    assert.ok(await a.page.evaluate(expiry => window.__pcs.at(-1).getConfiguration().iceServers
      .some(s => s.username?.startsWith(String(expiry / 1000) + ':')), a.expiry), 'new connection uses fresh credentials');
  } else t.diagnostic('Set XDIVE_ROOM_LONG=1 to include the real 605-second wait.');

  await t.test('departure after a failed transport clears the cursor and presence', async () => {
    const hasCursor = () => a.page.evaluate(() => [...document.querySelectorAll('[data-actor-cursor]')]
      .some(el => el.textContent.includes('C-guest')));
    let x = 300;
    await check('A sees C pointing', async () => {
      await c.page.mouse.move(x += 5, 330);
      return hasCursor();
    });
    for (const p of [a, b]) await p.page.evaluate(() => window.__failed.clear());
    await separate.stop();
    await check('A and B observed failed media before C left', async () =>
      (await Promise.all([a, b].map(p => p.page.evaluate(() =>
        window.__failed.size === 1 && window.__pcs.filter(pc => pc.connectionState === 'connected').length === 1)))).every(Boolean), 120000);
    assert.ok(client(c.id), 'C still in the room when transport failed');
    const gone = peer(c.id).session_id;
    const left = new Set();
    for (const p of [a, b]) {
      const { res } = client(p.id);
      const write = res.write.bind(res);
      res.write = (chunk, ...args) => {
        if (String(chunk).includes('peer.left') && String(chunk).includes(gone)) left.add(p);
        return write(chunk, ...args);
      };
    }
    await c.context.close();
    await check('Both observers received the departure for C’s failed visit', () => left.size === 2);
    await check('C disappeared from both pages and its cursor is gone', async () =>
      !await hasCursor() && (await Promise.all([a, b].map(p => p.page.locator('[data-peer-id="' + c.id + '"]').count()))).every(n => n === 0));
    await flowing([a, b]);
    await sleep(15000);
    await flowing([a, b]);
    assert.ok(!client(c.id) && !await hasCursor(), 'C did not reappear during retries');
  });
});

test('friend control uses the sealed host channel and stops on handback or revocation', { timeout: 60000, skip: SKIP }, async (t) => {
  const env = await setupEnv();
  t.after(() => env.close());
  const room = await openRoom(env.relay);
  const host = await newPerson(env.browser, env.relay, 'host', DESKTOP);
  const guest = await newPerson(env.browser, env.relay, 'guest', DESKTOP);
  const signalRequests = [];
  guest.page.on('request', (request) => {
    if (request.method() === 'POST') signalRequests.push(new URL(request.url()).pathname);
  });
  await host.context.addInitScript(() => {
    navigator.mediaDevices.getDisplayMedia = async () => {
      const canvas = document.createElement('canvas');
      canvas.width = 1280;
      canvas.height = 720;
      const ctx = canvas.getContext('2d');
      let frame = 0;
      const draw = () => {
        const w = canvas.width;
        const h = canvas.height;
        // Neutral Studio Mac fixture desktop (zero real user data)
        ctx.fillStyle = '#1d222b';
        ctx.fillRect(0, 0, w, h);
        // Subtle ambient desktop warmth
        const grad = ctx.createLinearGradient(0, 0, w, h);
        grad.addColorStop(0, '#272e3a');
        grad.addColorStop(1, '#191d24');
        ctx.fillStyle = grad;
        ctx.fillRect(0, 0, w, h);
        // Top macOS-style menu strip
        ctx.fillStyle = 'rgba(255, 255, 255, 0.06)';
        ctx.fillRect(0, 0, w, 28);
        ctx.fillStyle = 'rgba(255, 255, 255, 0.45)';
        ctx.fillRect(20, 10, 48, 8);
        ctx.fillRect(84, 10, 36, 8);
        ctx.fillRect(w - 86, 10, 62, 8);
        // Centered studio window frame
        const wx = 120, wy = 68, ww = 1040, wh = 584;
        ctx.fillStyle = '#242a34';
        ctx.beginPath();
        ctx.roundRect(wx, wy, ww, wh, 14);
        ctx.fill();
        ctx.strokeStyle = 'rgba(255, 255, 255, 0.12)';
        ctx.lineWidth = 1.5;
        ctx.stroke();
        // Window titlebar + traffic dots
        ctx.fillStyle = '#2d3440';
        ctx.beginPath();
        ctx.roundRect(wx, wy, ww, 42, [14, 14, 0, 0]);
        ctx.fill();
        for (const [idx, color] of [[0, '#e06c64'], [1, '#e0b354'], [2, '#62b36f']]) {
          ctx.fillStyle = color;
          ctx.beginPath();
          ctx.arc(wx + 24 + idx * 18, wy + 21, 5.5, 0, Math.PI * 2);
          ctx.fill();
        }
        // Left sidebar
        ctx.fillStyle = '#1f252e';
        ctx.beginPath();
        ctx.roundRect(wx, wy + 42, 230, wh - 42, [0, 0, 0, 14]);
        ctx.fill();
        const sidebarWidths = [120, 152, 134, 108, 146, 118];
        sidebarWidths.forEach((bw, i) => {
          ctx.fillStyle = i === 1 ? 'rgba(255, 255, 255, 0.14)' : 'rgba(255, 255, 255, 0.06)';
          ctx.beginPath();
          ctx.roundRect(wx + 20, wy + 68 + i * 38, 190, 24, 6);
          ctx.fill();
          ctx.fillStyle = i === 1 ? 'rgba(255, 255, 255, 0.72)' : 'rgba(255, 255, 255, 0.34)';
          ctx.fillRect(wx + 32, wy + 76 + i * 38, bw, 8);
        });
        // Main synthetic document/code canvas
        const cx = wx + 266;
        ctx.fillStyle = 'rgba(255, 255, 255, 0.78)';
        ctx.fillRect(cx, wy + 78, 280, 16);
        ctx.fillStyle = 'rgba(255, 255, 255, 0.28)';
        ctx.fillRect(cx, wy + 108, 420, 10);
        const lineWidths = [640, 580, 610, 490, 620, 530, 595, 440, 600, 515];
        lineWidths.forEach((lw, i) => {
          ctx.fillStyle = i % 3 === 0 ? 'rgba(130, 178, 255, 0.38)' : 'rgba(255, 255, 255, 0.20)';
          ctx.fillRect(cx, wy + 150 + i * 34, lw, 12);
        });
        // Subtle live frame indicator dot so video decoder stays active
        ctx.fillStyle = frame++ % 2 ? '#4f8ef7' : '#3a74d8';
        ctx.beginPath();
        ctx.arc(wx + ww - 24, wy + 21, 4, 0, Math.PI * 2);
        ctx.fill();
      };
      draw();
      setInterval(draw, 33);
      return canvas.captureStream(30);
    };
    const send = RTCDataChannel.prototype.send;
    RTCDataChannel.prototype.send = function (payload) {
      if (this.label === 'xdive-control' && this !== window.controlTestChannel) {
        window.controlTestChannel = this;
        window.controlTestReceived = [];
        this.addEventListener('message', (e) => window.controlTestReceived.push(JSON.parse(e.data)));
      }
      return send.call(this, payload);
    };
  });
  await host.page.goto(room.hostUrl);
  await shareScreen(host.page);
  const link = await inviteByHost(host, 'Maya');
  const actorId = actorOfLink(link);
  const rootKey = new URLSearchParams(new URL(link).hash.slice(1)).get('k');
  await guest.page.goto(link);
  assert.ok(await waitLive(guest.page, 15000), 'the guest is looking at a decoded synthetic screen');
  await host.page.waitForFunction(() => window.controlTestChannel?.readyState === 'open');
  assert.ok(await host.page.locator('#btnControlDesktop').isHidden());

  const messages = [];
  let read = 0;
  async function received(predicate) {
    return until(async () => {
      const wires = await host.page.evaluate((from) => window.controlTestReceived.slice(from), read);
      for (const wire of wires) {
        assert.equal(wire.encrypted, true);
        messages.push(await decryptDataEnvelope({
          rootKey, roomId: room.roomId, expectedActorId: actorId, envelope: wire.envelope, asJson: true,
        }));
        read++;
      }
      return messages.find(predicate);
    }, { timeout: 5000 });
  }

  const button = guest.page.locator('#btnControlDesktop');
  const expectState = (state) => guest.page.locator(`#btnControlDesktop[data-state="${state}"]`).waitFor();
  await button.click();
  await expectState('requested');
  assert.equal(await button.getAttribute('title'), 'Waiting for host · Click to cancel');
  const request = await received((msg) => msg.type === 'control.request');
  assert.ok(request?.surface_id);
  assert.ok(signalRequests.includes(`/rooms/${room.roomId}/control-request`));
  const { surface_id: surfaceId } = request;
  await button.click();
  await expectState('requestable');
  assert.deepEqual(await received((msg) => msg.type === 'control.cancel'), { type: 'control.cancel', surface_id: surfaceId });
  await button.click();

  let seq = 80_000;
  const hostState = (approved, surface_id = surfaceId) => host.page.evaluate(async (input) => {
    const { encryptDataEnvelope } = await import('/assets/e2ee_crypto.mjs');
    const envelope = await encryptDataEnvelope({
      rootKey: input.rootKey, roomId: input.roomId, actorId: 'ana-host', surfaceId: '*', seq: input.seq,
      plaintext: { type: 'control.state', approved: input.approved, surface_id: input.surface_id },
    });
    window.controlTestChannel.send(JSON.stringify({ encrypted: true, envelope }));
  }, { approved, surface_id, rootKey, roomId: room.roomId, seq: seq++ });
  await hostState(true);
  await expectState('granted');
  await button.click();
  await expectState('controlling');
  const cue = guest.page.locator('#controlCuePill');
  assert.equal(await cue.innerText(), 'Controlling Ana Host · Press Esc twice to stop');
  assert.ok(await guest.page.locator('#btnDrawDesktop').isDisabled());
  const rim = await guest.page.locator('#stage').evaluate(el => getComputedStyle(el, '::after').boxShadow);
  assert.match(rim, /rgb\(45, 107, 228\).*1\.5px/);
  await keepShot(guest.page, 'friend-control-desktop');
  const { x, y, w, h } = await pictureRect(guest.page);
  await guest.page.mouse.move(x + w * 0.4, y + h * 0.4);
  await guest.page.mouse.down();
  await guest.page.mouse.move(x + w * 0.6, y + h * 0.6, { steps: 8 });
  await guest.page.mouse.up();
  await guest.page.mouse.wheel(0, 120);
  await guest.page.keyboard.press('A');
  await guest.page.keyboard.press('ArrowDown');
  for (const kind of ['mouse_move', 'mouse_down', 'mouse_drag', 'mouse_up', 'scroll', 'text', 'key_tap']) {
    const message = await received((msg) => msg.type === 'overlay.event' && msg.event.kind === `control_${kind}`);
    assert.ok(message, `host received sealed ${kind}`);
    assert.equal(message.event.actor_id, actorId);
    assert.equal(message.event.surface_id, surfaceId);
    if (kind === 'mouse_down') {
      assert.ok(Math.abs(message.event.u - 0.4) < 0.01);
      assert.ok(Math.abs(message.event.v - 0.4) < 0.01);
    }
    if (kind === 'text') assert.equal(message.event.text, 'A');
    if (kind === 'key_tap') assert.equal(message.event.key, 'arrowdown');
  }
  await guest.page.keyboard.press('Escape');
  await guest.page.keyboard.press('Escape');
  await expectState('requestable');
  assert.deepEqual(await received((msg) => msg.type === 'control.handback'), { type: 'control.handback', surface_id: surfaceId });
  assert.ok(await cue.isHidden());
  assert.ok(await guest.page.locator('#btnDrawDesktop').isEnabled());

  await hostState(true);
  await expectState('granted');
  await button.click();
  await hostState(false);
  await expectState('requestable');
  assert.ok(await cue.isHidden());

  const access = (change) => setAccess(env.relay, room.roomId, room.hostToken, { actor_id: actorId, ...change });
  assert.equal(await access({ acl_mode: 'control', approve_control: true, surface_id: surfaceId }), 200);
  await expectState('granted');
  await button.click();
  await guest.page.setViewportSize(PHONE);
  const mobileButton = guest.page.locator('#btnControlMobile');
  assert.equal(await mobileButton.innerText(), 'Hand back');
  assert.equal(await cue.innerText(), 'Controlling Ana Host · Tap Hand back to stop');
  assert.ok(await button.isHidden());
  await keepShot(guest.page, 'friend-control-phone');
  assert.equal(await access({ acl_mode: 'view', approve_control: false }), 200);
  await guest.page.locator('#btnControlMobile[data-state="requestable"]').waitFor();
  assert.equal(await mobileButton.innerText(), 'Request control');
  assert.ok(await cue.isHidden());
  assert.ok(await guest.page.locator('#btnDockDraw').isDisabled());
  assert.ok(!signalRequests.some((url) => url.endsWith('/input')));
  assertNoPageErrors([host, guest]);
});

// A synthetic sender uses the Mac's channel format. No microphone, screen or speaker is opened.
test('computer sound reaches the room player and stops on channel close and loss of room events', { timeout: 60000, skip: SKIP }, async t => {
  const relay = await startRelay();
  t.after(() => relay.close());
  const args = LAUNCH_ARGS.filter(arg => !arg.includes('auto-select-desktop') && !arg.includes('fake-ui'));
  const browser = await chromium.launch({ headless: true, args: [...args, '--mute-audio'] });
  try {
    const room = await openRoom(relay, { hostName: 'Sender' });
    const host = await newPerson(browser, relay, 'sender', DESKTOP);
    const guest = await newPerson(browser, relay, 'listener', DESKTOP);
    await host.page.goto(room.hostUrl);
    await host.page.waitForSelector('#btnShareSurface', { state: 'visible' });
    const link = await inviteByHost(host, 'Listener');
    await guest.page.goto(link);
    await guest.page.waitForFunction(() => document.querySelector('#statusBadge').textContent.trim() === 'Live');
    await host.page.waitForFunction(() => window.__pcs.some(pc => pc.connectionState === 'connected'));
    for (const stop of ['close', 'stream']) {
      await host.page.evaluate(() => {
        const pc = window.__pcs.find(pc => pc.connectionState === 'connected');
        const dc = pc.createDataChannel('xdive-computer-pcm24-v1', { ordered: true, maxRetransmits: 0 });
        window.__pcm = dc;
        const samples = new DataView(new ArrayBuffer(960));
        for (let i = 0; i < 480; i++) samples.setInt16(2 * i, 12000 * Math.sin(2 * Math.PI * i / 24), true);
        const timer = setInterval(() => { if (dc.readyState === 'open') dc.send(samples.buffer); }, 20);
        dc.onclose = () => clearInterval(timer);
      });
      // Measure the actual stream feeding the page's audio element, including sample rate and byte order.
      await guest.page.waitForFunction(() => {
        const player = [...document.querySelectorAll('audio')].find(el => el.srcObject && !el.paused && el.currentTime > 0);
        if (!player) return false;
        if (window.__measured?.player !== player) {
          const analyser = window.__keepAudio.createAnalyser();
          window.__keepAudio.createMediaStreamSource(player.srcObject).connect(analyser);
          window.__measured = { player, track: player.srcObject.getAudioTracks()[0], analyser };
        }
        const { analyser } = window.__measured;
        const bins = new Float32Array(analyser.frequencyBinCount);
        analyser.getFloatFrequencyData(bins);
        const peak = Math.max(...bins);
        const hz = bins.indexOf(peak) * analyser.context.sampleRate / analyser.fftSize;
        return peak > -30 && Math.abs(hz - 1000) < 30;
      }, null, { timeout: 12000 });
      if (stop === 'close') await host.page.evaluate(() => window.__pcm.close());
      else {
        await guest.context.route('**/events', route => route.abort('failed'));
        const client = [...relay.signal.sseClients.get(room.roomId)].find(c => c.actor_id === actorOfLink(link));
        client.res.end();
      }
      await guest.page.waitForFunction(() => {
        const { player, track } = window.__measured;
        return track.readyState === 'ended' && !player.isConnected && !player.srcObject;
      }, null, { timeout: 3000 });
      await host.page.waitForFunction(() => window.__pcm.readyState === 'closed', null, { timeout: 3000 });
      t.diagnostic('1 kHz received, track ended and channel closed after ' + stop);
    }
    assertNoPageErrors([host, guest]);
  } finally {
    await browser.close();
  }
});
