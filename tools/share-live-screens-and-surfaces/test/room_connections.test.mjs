import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { setImmediate } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';
import { runInNewContext } from 'node:vm';
import { offerConnectionAction, overlayWireAccepted, SdpOfferLedger } from '../do-work/e2ee_crypto.mjs';

export const settle = () => setImmediate();
export function deferred() {
  let resolve, reject;
  const promise = new Promise((done, fail) => { resolve = done; reject = fail; });
  return { promise, resolve, reject };
}
export const peer = (actor_id, session_id = 'visit-1', acl_mode = 'draw') => ({ actor_id, session_id, acl_mode });
export const snapshot = (...peers) => ({ host_actor: 'remote', peers, surfaces: [] });
export const event = (name, data) => 'event: ' + name + '\ndata: ' + JSON.stringify(data) + '\n\n';
export const offer = (from, conn_id = from.session_id) => ({
  from_actor: from.actor_id, from_session: from.session_id, conn_id, sdp_sig: conn_id, sdp: { type: 'offer', sdp: 'fixture' },
});
const answer = (from, conn_id = 'local-1', offer_sig = 'answer-proof', sdp_sig = 'remote-answer-proof') => ({
  from_actor: from.actor_id, from_session: from.session_id, conn_id, offer_sig, sdp_sig,
  sdp: { type: 'answer', sdp: 'fixture' },
});
const ice = (from, candidate) => ({
  from_actor: from.actor_id, from_session: from.session_id, candidate: { candidate },
});
const reply = (data) => ({ ok: true, json: async () => data });

class Element extends EventTarget {
  dataset = {};
  style = { setProperty() {} };
  classList = { toggle() {}, add() {}, remove() {} };
  children = [];
  hidden = true;
  srcObject = null;

  constructor(tagName) {
    super();
    this.tagName = tagName;
  }
  set innerHTML(value) { if (value === '') this.children = []; }
  setAttribute() {}
  removeAttribute() {}
  replaceChildren(...children) { this.innerHTML = ''; this.append(...children); }
  append(...children) { children.forEach((child) => this.appendChild(child)); }
  appendChild(child) { child.parent = this; this.children.push(child); }
  querySelector(tag) { return this.children.find((child) => child.tagName === tag); }
  remove() { this.parent.children = this.parent.children.filter((child) => child !== this); }
  async play() {}
}

class MediaStream extends EventTarget {
  constructor(tracks) { super(); this.tracks = tracks; }
  getTracks() { return this.tracks; }
  getAudioTracks() { return this.tracks.filter((track) => track.kind === 'audio'); }
  getVideoTracks() { return this.tracks.filter((track) => track.kind === 'video'); }
}

export class DataChannel extends EventTarget {
  readyState = 'open';
  sent = [];

  constructor(label) {
    super();
    this.label = label;
  }
  send(value) { this.sent.push(value); }
  close() { this.readyState = 'closed'; this.onclose?.(); }
}

// Only browser primitives, network replies and crypto are faked. Boot, the SSE
// reader, room event dispatch, and their WebRTC and media handlers all run as served.
export function viewer({
  self = peer('viewer'), peers = [peer('remote')], surfaces = [], AudioContext,
  keyed = false, verify = async () => ({ kind: 'p2p' }),
  sign = async () => ({ sdp_sig: 'answer-proof' }),
  proof = async () => ({}),
  checkProof = async () => null,
  decrypt = async ({ envelope }) => envelope,
  onIceAdd, onRemoteDesc, onLocalDesc, onPost, describe, omitSelf = false,
} = {}) {
  const fixture = process.env.XDIVE_TEST_VIEWER;
  const source = readFileSync(fixture || new URL('../show/viewer.js', import.meta.url), 'utf8')
    .replace(/^import (?:\{[\s\S]*?\}|[^\n]+) from '[^']+';$/gm, '')
    .replace(/^export /gm, '');
  const document = new EventTarget();
  const elements = new Map();
  document.body = new Element('body');
  document.documentElement = new Element('html');
  document.createElement = (tag) => new Element(tag);
  document.getElementById = (id) => {
    if (!elements.has(id)) elements.set(id, new Element(id));
    return elements.get(id);
  };
  for (const id of ['btnControlDesktop', 'btnControlMobile']) {
    document.getElementById(id).appendChild(document.createElement('span'));
  }
  const window = Object.assign(new EventTarget(), {
    location: { origin: 'https://room.test', pathname: '/r/room', search: '' },
    history: { replaceState() {} }, matchMedia: () => new EventTarget(), AudioContext,
  });
  const pcs = [], streams = [], requests = [], warnings = [];
  const timers = new Map();
  let now = 1_000_000, timer = 0;
  let credentials = () => reply({ ice_servers: [{ urls: 'turn:initial.test' }], ttl_seconds: 2 });
  let nextId = 0;

  class RTCPeerConnection {
    connectionState = 'new';
    signalingState = 'stable';
    receivers = [];
    channels = [];
    operations = [];
    restarts = 0;

    constructor(options) { this.options = options; pcs.push(this); }
    getReceivers() { return this.receivers; }
    senders = [];
    getSenders() { return this.senders; }
    getTransceivers() {
      return this.senders.filter((s) => s.track).map((sender) => ({
        sender, stopped: false, currentDirection: this.described?.has(sender.track) ? 'sendrecv' : null,
      }));
    }
    addTrack(track) {
      const sender = { track, getParameters: () => ({ encodings: [] }) };
      this.senders.push(sender);
      this.needed = true;
      return sender;
    }
    removeTrack(sender) { sender.track = null; }
    transmitting() {
      return this.connectionState === 'closed' ? [] : this.senders.filter((s) => s.track).map((s) => s.track.id);
    }
    createDataChannel(label) {
      const channel = new DataChannel(label);
      channel.readyState = 'connecting';
      this.channels.push(channel);
      this.needed = true;
      return channel;
    }
    addTransceiver() {}
    setConfiguration(options) { this.options = options; }
    restartIce() { this.restarts += 1; }
    // WebRTC chains description changes on a connection. A pause must not
    // let the next write overtake it and then overwrite the newer result.
    descriptionTail = Promise.resolve();
    changeDescription(change) {
      const result = this.descriptionTail.then(change);
      this.descriptionTail = result.catch(() => {});
      return result;
    }
    setRemoteDescription(desc) {
      return this.changeDescription(async () => {
        assert.notEqual(this.connectionState, 'closed');
        if (onRemoteDesc) await onRemoteDesc(desc, this);
        if (this.connectionState === 'closed') throw new Error('connection closed');
        this.operations.push(desc.type);
        this.remoteDescription = desc;
        if (desc.type === 'offer') this.signalingState = 'have-remote-offer';
        else if (desc.type === 'answer') {
          this.described = this.offered;
          this.signalingState = 'stable';
        }
      });
    }
    setLocalDescription() {
      return this.changeDescription(async () => {
        if (onLocalDesc) await onLocalDesc(this);
        if (this.connectionState === 'closed') throw new Error('connection closed');
        this.needed = false;
        const answering = this.signalingState === 'have-remote-offer';
        // The fixture offers no spare receive lanes. An answer can keep an
        // agreed sender, but adding another track requires our own offer.
        const tracks = this.senders.map(s => s.track).filter(t => t && (!answering || this.described?.has(t)));
        const sdp = describe?.(this, tracks.map(t => t.id)) ?? 'fixture';
        if (answering) {
          this.described = new Set(tracks);
          this.localDescription = { type: 'answer', sdp };
          this.signalingState = 'stable';
        } else {
          this.offered = new Set(tracks);
          this.localDescription = { type: 'offer', sdp };
          this.signalingState = 'have-local-offer';
        }
      });
    }
    async addIceCandidate(candidate) {
      if (onIceAdd) await onIceAdd(candidate, this);
      this.operations.push(candidate.candidate);
    }
    close() { this.connectionState = 'closed'; }
    receiveTrack(kind, id) {
      const track = Object.assign(new EventTarget(), { kind, readyState: 'live' });
      const receiver = { track };
      this.receivers.push(receiver);
      this.ontrack({ track, receiver, streams: [Object.assign(new MediaStream([track]), { id })] });
      return track;
    }
    receiveChannel(label) {
      const channel = new DataChannel(label);
      this.ondatachannel({ channel });
      return channel;
    }
  }

  const fetch = async (url, options) => {
    const route = new URL(url).pathname.split('/').slice(3).join('/');
    requests.push({ route, signal: options.signal, body: options?.body && JSON.parse(options.body) });
    if (route === 'join') {
      return reply({ peer: self, snapshot: { ...snapshot(...(omitSelf ? peers : [self, ...peers])), surfaces } });
    }
    if (route === 'ice-credentials') return credentials();
    if (route === 'surfaces') return reply({ surface: { ...JSON.parse(options.body), owner_actor: self.actor_id } });
    if (route === 'events') {
      let controller;
      const body = new ReadableStream({ start(value) { controller = value; } });
      const fail = () => controller.error(new Error('event stream lost'));
      options.signal.addEventListener('abort', fail, { once: true });
      streams.push({
        send: (...blocks) => controller.enqueue(new TextEncoder().encode(blocks.join(''))),
        eof: () => controller.close(),
        fail,
      });
      return { ok: true, body };
    }
    if (route.startsWith('frames/')) return { ok: false, status: 404 };
    if (onPost) {
      const custom = await onPost(route, options?.body && JSON.parse(options.body));
      if (custom) return custom;
    }
    return reply({ delivered: 1 });
  };
  const token = 'x.' + Buffer.from(JSON.stringify({ actor_id: self.actor_id })).toString('base64url') + '.x';
  const fakeTrack = (kind, id) => Object.assign(new EventTarget(), {
    kind, id, getSettings: () => ({ displaySurface: 'browser' }), readyState: 'live',
  });
  const mediaDevices = {
    getUserMedia: async () => new MediaStream([fakeTrack('audio', 'microphone')]),
    getDisplayMedia: async () => new MediaStream([fakeTrack('video', 'picture'), fakeTrack('audio', 'tab')]),
  };
  runInNewContext(source, {
    window, document, navigator: { mediaDevices }, innerWidth: 1280, innerHeight: 720, matchMedia: window.matchMedia, fetch, atob, ArrayBuffer, DataView,
    AbortController, AbortSignal, TextEncoder, TextDecoder, MediaStream, RTCPeerConnection,
    RTCSessionDescription: class { constructor(data) { Object.assign(this, data); } },
    RTCIceCandidate: class { constructor(data) { Object.assign(this, data); } },
    ResizeObserver: class { observe() {} },
    Date: class extends Date { static now() { return now; } },
    performance: { now: () => now },
    setTimeout: (fn, ms) => { timers.set(++timer, { fn, ms }); return timer; },
    clearTimeout: (id) => timers.delete(id),
    parseJoinFragment: () => ({ token, e2ee_key: keyed ? 'room-key' : '' }),
    SdpOfferLedger, offerConnectionAction, overlayWireAccepted, newConnectionId: () => (describe ? self.session_id : 'local') + '-' + ++nextId,
    myKeyFor: async () => null, connectionProof: proof, checkConnectionProof: checkProof,
    E2EE_SUITE: 'fixture', deriveRoomKeys: async () => ({}), sframeNeeded: () => false,
    verifySdpMessage: verify, signSdpMessage: sign,
    encryptDataEnvelope: async ({ plaintext }) => plaintext,
    decryptDataEnvelope: decrypt,
    console: { warn: (...args) => warnings.push(args) },
  }, { filename: 'viewer.js' });
  return {
    self, pcs, streams, requests, warnings, document, window, element: document.getElementById,
    expireCredentials: () => { now += 360_000; },
    setCredentials: (load) => { credentials = load; },
    hasTimer: (ms) => [...timers.values()].some((item) => item.ms === ms),
    runTimer: (ms) => {
      const next = [...timers].find(([, item]) => item.ms === ms);
      assert.ok(next, 'expected a ' + ms + ' ms timer');
      const [id, { fn }] = next;
      timers.delete(id);
      fn();
    },
  };
}

async function ready(page, ...peers) {
  await settle();
  assert.equal(page.streams.length, 1, page.element('emptyTitle').textContent);
  const line = page.streams[0];
  line.send(event('room.snapshot', snapshot(page.self, ...peers)));
  await settle();
  return line;
}

// The sound suite imports the browser fixture without registering the room suite again.
if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  test('a rejoin without an offer closes all three outgoing tracks and ignores an older announcement', async () => {
    const remote = { ...peer('remote'), joined_at: 1 }, next = { ...peer('remote', 'visit-2'), joined_at: 2 };
    const page = viewer({ peers: [remote], keyed: true });
    const line = await ready(page, remote);
    line.send(event('webrtc.offer', offer(remote)));
    await settle();
    const pc = page.pcs[0];
    pc.connectionState = 'connected';
    await page.element('btnShareSurface').onclick();
    await page.element('btnVoiceDesktop').onclick();
    assert.deepEqual(pc.transmitting().sort(), ['microphone', 'picture', 'tab']);
    line.send(event('peer.joined', { peer: remote }));
    await settle();
    assert.equal(pc.connectionState, 'connected');
    line.send(event('peer.joined', { peer: next }));
    await settle();
    assert.equal(pc.connectionState, 'closed');
    assert.deepEqual(pc.transmitting(), []);
    assert.equal(page.pcs.length, 1, 'no replacement offer arrived');
    line.send(event('webrtc.offer', offer(next)));
    await settle();
    const live = page.pcs[1];
    live.connectionState = 'connected';
    line.send(event('peer.joined', { peer: remote }));
    await settle();
    assert.equal(live.connectionState, 'connected');
    assert.deepEqual(live.transmitting().sort(), ['microphone', 'picture', 'tab']);
  });

  for (const announcement of ['peer.joined', 'room.snapshot']) {
    test(announcement + ' immediately retires the noninitiator’s old microphone and picture', async () => {
      const remote = peer('remote');
      const next = peer('remote', 'visit-2');
      const screen = { owner_actor: remote.actor_id, surface_id: 'screen', kind: 'display' };
      const page = viewer({ peers: [remote], surfaces: [screen] });
      const line = await ready(page, remote);
      line.send(
        event('surface.published', { surface: screen }),
        event('webrtc.offer', offer(remote)),
      );
      await settle();
      assert.equal(page.pcs.length, 1);
      const pc = page.pcs[0];
      pc.connectionState = 'connected';
      pc.receiveTrack('audio', 'voice');
      const track = pc.receiveTrack('video', 'screen');
      assert.ok(page.document.body.querySelector('audio')?.srcObject);
      assert.equal(page.element('remoteVideo').srcObject?.getVideoTracks()[0], track);
      const data = announcement === 'peer.joined' ? { peer: next } : { ...snapshot(page.self, next), surfaces: [screen] };
      line.send(event(announcement, data));
      await settle();
      assert.equal(pc.connectionState, 'closed');
      assert.equal(page.document.body.querySelector('audio'), undefined);
      assert.equal(page.element('remoteVideo').srcObject, null);
      pc.ontrack?.({ track: Object.assign(new EventTarget(), { kind: 'audio' }) });
      assert.equal(page.document.body.querySelector('audio'), undefined, 'a delayed old track is discarded');
      line.send(
        event('webrtc.ice', ice(remote, 'stale-ice')),
        event('webrtc.offer', offer(remote, 'stale-offer')),
        event('webrtc.ice', ice(next, 'fresh-ice')),
        event('webrtc.offer', offer(next)),
        event('webrtc.ice', ice(next, 'later-ice')),
      );
      await settle();
      assert.equal(page.pcs.length, 2);
      assert.deepEqual(page.pcs[1].operations, ['offer', 'fresh-ice', 'later-ice']);
    });
  }

  for (const phase of ['during post', 'waiting for answer']) {
    test('the answering side retries its lost microphone offer on return ' + phase, async () => {
      const remote = peer('remote');
      const posted = deferred();
      const page = viewer({ peers: [remote], onPost: route => route === 'offer' ? posted.promise : undefined });
      const line = await ready(page, remote);
      line.send(event('webrtc.offer', offer(remote)));
      await settle();
      const pc = page.pcs[0];
      pc.connectionState = 'connected';
      await page.element('btnVoiceDesktop').onclick();
      pc.onnegotiationneeded();
      await settle();
      const offers = () => page.requests.filter(r => r.route === 'offer');
      assert.equal(offers().length, 1);
      if (phase === 'waiting for answer') {
        posted.resolve(reply({ delivered: 1 }));
        await settle();
        assert.ok(page.hasTimer(6000));
      }
      line.send(event('peer.left', remote));
      await settle();
      posted.resolve(reply({ delivered: 1 }));
      await settle();
      assert.equal(page.hasTimer(6000), false);
      line.send(event('peer.joined', { peer: remote }));
      await settle();
      page.runTimer(300);
      await settle();
      assert.equal(offers().length, 2);
      line.send(event('webrtc.answer', answer(remote, remote.session_id)));
      await settle();
      line.send(event('peer.joined', { peer: remote }));
      await settle();
      assert.equal(page.hasTimer(300), false, 'the answer settled this change');
    });
  }

  test('two visits stamped in the same millisecond are resolved by the live roster', async () => {
    const remote = { ...peer('remote'), joined_at: 100 };
    const other = { ...peer('remote', 'other'), joined_at: 100 };
    let known = remote;
    const page = viewer({ peers: [remote], onPost: route => route === 'snapshot'
      ? reply({ snapshot: snapshot(page.self, known) }) : undefined });
    const line = await ready(page, remote);
    line.send(event('webrtc.offer', offer(remote)));
    await settle();
    const pc = page.pcs[0];
    pc.connectionState = 'connected';
    line.send(event('peer.joined', { peer: other }));
    await settle();
    assert.equal(pc.connectionState, 'connected');
    known = other;
    line.send(event('peer.joined', { peer: other }), event('webrtc.offer', offer(other)));
    await settle();
    assert.equal(pc.connectionState, 'closed');
    assert.equal(page.requests.findLast(r => r.route === 'answer').body.conn_id, 'other');
  });

  test('a fresh clock check cannot restore a visit after a newer one arrives', async () => {
    const original = { ...peer('remote'), joined_at: 100 };
    const earlier = { ...peer('remote', 'earlier'), joined_at: 50 };
    const newest = { ...peer('remote', 'newest'), joined_at: 200 };
    const checking = deferred();
    const page = viewer({ peers: [original], onPost: route => route === 'snapshot' ? checking.promise : undefined });
    const line = await ready(page, original);
    line.send(event('webrtc.offer', offer(original)));
    await settle();
    page.pcs[0].connectionState = 'connected';
    line.send(event('room.snapshot', snapshot(page.self, earlier)), event('webrtc.offer', offer(earlier)));
    await settle();
    assert.equal(page.pcs[0].connectionState, 'connected');
    assert.ok(page.requests.some(r => r.route === 'snapshot'));
    line.send(event('peer.joined', { peer: newest }), event('webrtc.offer', offer(newest)));
    await settle();
    checking.resolve(reply({ snapshot: snapshot(page.self, earlier) }));
    await settle();
    assert.deepEqual(page.requests.filter(r => r.route === 'answer').map(r => r.body.conn_id), ['visit-1', 'newest']);
    assert.equal(page.pcs[0].connectionState, 'closed');
  });

  test('closing a room aborts an outstanding relay request', async () => {
    const remote = peer('remote');
    const page = viewer({ peers: [remote] });
    const line = await ready(page, remote);
    page.expireCredentials();
    const refresh = deferred();
    page.setCredentials(() => refresh.promise);
    line.send(event('webrtc.offer', offer(remote)));
    await settle();
    const request = page.requests.findLast(r => r.route === 'ice-credentials');
    assert.equal(request.signal.aborted, false);
    line.send(event('room.revoked', {}));
    await settle();
    assert.equal(request.signal.aborted, true);
    refresh.resolve(reply({ ice_servers: [] }));
    await settle();
    assert.equal(page.pcs.length, 0);
  });

  for (const closingEvent of ['peer.left', 'acl.updated', 'room.revoked']) {
    test(closingEvent + ' is applied while an earlier offer waits for relay credentials', async () => {
      const remote = peer('remote');
      const page = viewer({ peers: [remote] });
      const line = await ready(page, remote);
      page.expireCredentials();
      const refresh = deferred();
      page.setCredentials(() => refresh.promise);
      const data = closingEvent === 'acl.updated'
        ? { actor_id: remote.actor_id, revoked: true } : remote;
      line.send(event('webrtc.offer', offer(remote)), event(closingEvent, data));
      await settle();
      assert.equal(page.pcs.length, 0);
      if (closingEvent === 'room.revoked') {
        assert.equal(page.element('statusBadge').textContent, 'Ended');
      } else {
        assert.ok(!page.element('peerPresenceStrip').children.some((child) => child.dataset.peerId === remote.actor_id));
      }
      refresh.resolve(reply({ ice_servers: [] }));
      await settle();
      assert.equal(page.pcs.length, 0, 'the old offer cannot create a connection');
    });
  }

  test('an ACL change reaches the local controls while an earlier offer is still waiting', async () => {
    const remote = peer('remote');
    const page = viewer({ peers: [remote] });
    const line = await ready(page, remote);
    page.expireCredentials();
    const refresh = deferred();
    page.setCredentials(() => refresh.promise);
    line.send(
      event('webrtc.offer', offer(remote)),
      event('acl.updated', { actor_id: page.self.actor_id, acl_mode: 'view' }),
      event('webrtc.ice', ice(remote, 'later-ice')),
    );
    await settle();
    assert.equal(page.element('btnDrawDesktop').disabled, true);
    assert.equal(page.pcs.length, 0);
    refresh.resolve(reply({ ice_servers: [{ urls: 'turn:fresh.test' }] }));
    await settle();
    assert.equal(page.pcs[0]?.options.iceServers[0]?.urls, 'turn:fresh.test');
    assert.deepEqual(page.pcs[0]?.operations, ['offer', 'later-ice']);
  });

  test('a new initiator waits for current relay credentials after expiry', async () => {
    const self = peer('first');
    const initial = peer('second');
    const page = viewer({ self, peers: [initial] });
    const line = await ready(page, initial);
    assert.equal(page.pcs.length, 1);
    page.expireCredentials();
    const refresh = deferred();
    page.setCredentials(() => refresh.promise);
    line.send(event('peer.joined', { peer: peer('third') }));
    await settle();
    assert.equal(page.pcs.length, 1);
    refresh.resolve(reply({ ice_servers: [{ urls: 'turn:new.test' }] }));
    await settle();
    assert.equal(page.pcs[1]?.options.iceServers[0]?.urls, 'turn:new.test');
  });

  test('a replacement offer gets through while proof for the old session is outstanding', async () => {
    const remote = peer('remote');
    const next = peer('remote', 'visit-2');
    const oldProof = deferred();
    const verified = [];
    const page = viewer({ keyed: true, verify: ({ connId }) => {
      verified.push(connId);
      return connId === remote.session_id ? oldProof.promise : { kind: 'p2p' };
    } });
    const line = await ready(page, remote);
    line.send(event('webrtc.offer', offer(remote)));
    await settle();
    assert.deepEqual(verified, ['visit-1']);
    line.send(event('peer.joined', { peer: next }), event('webrtc.offer', offer(next)));
    await settle();
    assert.deepEqual(verified, ['visit-1', 'visit-2']);
    assert.equal(page.pcs.length, 1);
    oldProof.resolve({ kind: 'p2p' });
    await settle();
    assert.equal(page.pcs.length, 1);
    assert.deepEqual(page.requests.filter(({ route }) => route === 'answer').map(({ body }) => body.conn_id), ['visit-2']);
  });

  test('a stale connection closes any late incoming data channel', async () => {
    const remote = { ...peer('remote'), joined_at: 1 }, next = { ...peer('remote', 'visit-2'), joined_at: 2 };
    const page = viewer({ peers: [remote] });
    const line = await ready(page, remote);
    line.send(event('webrtc.offer', offer(remote)));
    await settle();
    const oldPc = page.pcs[0];
    line.send(event('peer.joined', { peer: next }));
    await settle();
    const staleChannel = oldPc.receiveChannel('xdive-control');
    assert.equal(staleChannel.readyState, 'closed');
  });

  for (const reason of ['left-room', 'replaced']) {
    test('a ' + reason + ' connection drops outgoing ICE candidates', async () => {
      const remote = peer('remote');
      const page = viewer({ peers: [remote] });
      const line = await ready(page, remote);
      line.send(event('webrtc.offer', offer(remote)));
      await settle();
      const pc = page.pcs[0];
      if (reason === 'left-room') {
        pc.connectionState = 'connected';
        line.send(event('peer.left', remote));
      } else {
        line.send(event('peer.joined', { peer: peer('remote', 'visit-2') }));
      }
      await settle();
      pc.onicecandidate({ candidate: { candidate: 'late-local-ice' } });
      await settle();
      assert.deepEqual(page.requests.filter(({ route }) => route === 'ice'), []);
    });
  }

  test('a replaced connection does not send control setup on a late channel open', async () => {
    const self = peer('first'), remote = peer('second');
    const page = viewer({ self, peers: [remote], keyed: true });
    const line = await ready(page, remote);
    const oldControl = page.pcs[0].channels.find((ch) => ch.label === 'xdive-control');
    assert.ok(oldControl);
    line.send(event('peer.joined', { peer: peer('second', 'visit-2') }));
    await settle();
    oldControl.readyState = 'open';
    oldControl.dispatchEvent(new Event('open'));
    await settle();
    assert.deepEqual(oldControl.sent, []);
  });

  test('an in-flight data-channel message from a replaced connection is discarded after decryption', async () => {
    const remote = { ...peer('remote'), joined_at: 1 }, next = { ...peer('remote', 'visit-2'), joined_at: 2 };
    const pendingDecrypt = deferred();
    const page = viewer({ peers: [remote], keyed: true, decrypt: () => pendingDecrypt.promise });
    const line = await ready(page, remote);
    line.send(event('webrtc.offer', offer(remote)));
    await settle();
    const oldControl = page.pcs[0].receiveChannel('xdive-control');
    oldControl.onmessage({ data: JSON.stringify({ encrypted: true, envelope: { type: 'cursor_handoff', handoff: { label: 'stale' } } }) });
    await settle();
    line.send(event('peer.joined', { peer: next }));
    await settle();
    pendingDecrypt.resolve({ type: 'cursor_handoff', handoff: { label: 'stale' } });
    await settle();
    assert.notEqual(page.element('handoffCursorLabel').textContent, 'stale');
  });

  for (const reason of ['left-room', 'replaced']) {
    test('negotiate does not send an offer when the connection becomes ' + reason + ' during async proof', async () => {
      const self = peer('first'), remote = peer('second');
      const offerProof = deferred();
      const page = viewer({ self, peers: [remote], keyed: true, proof: () => offerProof.promise });
      const line = await ready(page, remote);
      const pc = page.pcs[0];
      if (reason === 'left-room') {
        pc.connectionState = 'connected';
        pc.onconnectionstatechange();
      }
      pc.onnegotiationneeded();
      await settle();
      if (reason === 'left-room') line.send(event('peer.left', remote));
      else line.send(event('peer.joined', { peer: peer('second', 'visit-2') }));
      await settle();
      offerProof.resolve({});
      await settle();
      assert.deepEqual(page.requests.filter(({ route }) => route === 'offer'), []);
    });
  }

  test('onRemoteOffer stops after flushIce when the peer leaves mid-flush', async () => {
    const remote = peer('remote');
    const iceGate = deferred();
    let signed = 0;
    const page = viewer({
      peers: [remote],
      keyed: true,
      onIceAdd: () => iceGate.promise,
      sign: async () => { signed += 1; return { sdp_sig: 'answer-proof' }; },
    });
    const line = await ready(page, remote);
    line.send(event('webrtc.ice', ice(remote, 'early-ice')), event('webrtc.offer', offer(remote)));
    await settle();
    assert.equal(page.pcs.length, 1);
    line.send(event('peer.left', remote));
    await settle();
    iceGate.resolve();
    await settle();
    assert.equal(page.pcs[0].localDescription, undefined);
    assert.equal(signed, 0);
  });

  test('onRemoteOffer does not record or send an answer when the peer leaves during answer proof', async () => {
    const remote = peer('remote');
    const answerProof = deferred();
    const page = viewer({ peers: [remote], keyed: true, proof: () => answerProof.promise });
    const line = await ready(page, remote);
    line.send(event('webrtc.offer', offer(remote)));
    await settle();
    assert.equal(page.pcs.length, 1);
    assert.equal(page.pcs[0].localDescription?.type, 'answer');
    line.send(event('peer.left', remote));
    await settle();
    answerProof.resolve({});
    await settle();
    assert.deepEqual(page.requests.filter(({ route }) => route === 'answer'), []);
  });

  test('checkWhoSigned ignores HOST_NOT_PROVED from a superseded session after await', async () => {
    const remote = { ...peer('remote'), joined_at: 1 }, next = { ...peer('remote', 'visit-2'), joined_at: 2 };
    const hostCheck = deferred();
    const page = viewer({
      peers: [remote],
      keyed: true,
      checkProof: ({ message }) => (message.conn_id === remote.session_id ? hostCheck.promise : null),
    });
    const line = await ready(page, remote);
    line.send(event('webrtc.offer', offer(remote)));
    await settle();
    line.send(event('peer.joined', { peer: next }));
    await settle();
    hostCheck.reject(Object.assign(new Error('wrong host'), { code: 'HOST_NOT_PROVED' }));
    await settle();
    assert.notEqual(page.element('emptyTitle').textContent, "This isn't the person your link came from");
  });

  test('onRemoteAnswer stops after verification when the peer leaves the room', async () => {
    const self = peer('first'), remote = peer('second');
    const answerVerify = deferred();
    const page = viewer({ self, peers: [remote], keyed: true, verify: () => answerVerify.promise });
    const line = await ready(page, remote);
    const pc = page.pcs[0];
    pc.connectionState = 'connected';
    pc.onconnectionstatechange();
    pc.onnegotiationneeded();
    await settle();
    line.send(event('webrtc.answer', answer(remote)));
    await settle();
    line.send(event('peer.left', remote));
    await settle();
    answerVerify.resolve({ kind: 'p2p' });
    await settle();
    assert.deepEqual(pc.operations, []);
  });

  test('onRemoteAnswer stops after verification when the connection was replaced in the same session', async () => {
    const self = peer('first'), remote = peer('second');
    const answerVerify = deferred();
    const page = viewer({ self, peers: [remote], keyed: true, verify: () => answerVerify.promise });
    const line = await ready(page, remote);
    const pc = page.pcs[0];
    pc.connectionState = 'connected';
    pc.onconnectionstatechange();
    pc.onnegotiationneeded();
    await settle();
    pc.connectionState = 'disconnected';
    line.send(event('webrtc.answer', answer(remote)));
    await settle();
    page.runTimer(6000);
    answerVerify.resolve({ kind: 'p2p' });
    await settle();
    await settle();
    assert.deepEqual(pc.operations, []);
    assert.deepEqual(page.warnings, []);
  });

  test('a retained connection finishes attaching tracks after a departure during the initial answer', async () => {
    const self = peer('first'), remote = peer('second');
    const remoteDescGate = deferred();
    const page = viewer({ self, peers: [remote], keyed: true, onRemoteDesc: () => remoteDescGate.promise });
    const line = await ready(page, remote);
    const pc = page.pcs[0];
    await page.element('btnVoiceDesktop').onclick();
    assert.deepEqual(pc.transmitting(), []);
    pc.connectionState = 'connected';
    pc.onconnectionstatechange();
    pc.onnegotiationneeded();
    await settle();
    line.send(event('webrtc.answer', answer(remote)));
    await settle();
    line.send(event('peer.left', remote));
    await settle();
    remoteDescGate.resolve();
    await settle();
    line.send(event('peer.joined', { peer: remote }));
    await settle();
    assert.deepEqual(pc.transmitting(), ['microphone']);
  });

  test('a connected peer that left the room cannot queue new signaling', async () => {
    const remote = peer('remote');
    const page = viewer({ peers: [remote] });
    const line = await ready(page, remote);
    line.send(event('webrtc.offer', offer(remote)));
    await settle();
    const pc = page.pcs[0];
    pc.connectionState = 'connected';
    line.send(event('peer.left', remote), event('webrtc.ice', ice(remote, 'after-left-ice')));
    await settle();
    assert.deepEqual(pc.operations, ['offer']);
  });

  test('a self announcement and snapshot keep active and temporarily absent peers connected', async () => {
    const remote = peer('second'), away = peer('third');
    const page = viewer({ self: peer('first'), peers: [remote, away] });
    const line = await ready(page, remote, away);
    const original = [...page.pcs];
    assert.equal(original.length, 2);
    for (const pc of original) pc.connectionState = 'connected';
    const me = peer('first', 'new', 'view');
    line.send(event('peer.left', away), event('peer.joined', { peer: me }));
    await settle();
    for (const pc of original) assert.equal(pc.connectionState, 'connected');
    line.send(event('room.snapshot', snapshot(me, remote)));
    await settle();
    assert.equal(page.element('btnDrawDesktop').disabled, true);
    assert.equal(page.pcs.length, 2);
    for (const pc of original) assert.equal(pc.connectionState, 'connected');
  });

  test('a microphone absent from the incoming offer needs an offer of its own', async () => {
    const remote = peer('remote');
    const page = viewer({ peers: [remote], keyed: true, describe: (_, tracks) => JSON.stringify(tracks) });
    const line = await ready(page, remote);
    await page.element('btnVoiceDesktop').onclick();
    line.send(event('webrtc.offer', offer(remote)));
    await settle();
    const pc = page.pcs[0];
    const sent = page.requests.filter(r => ['offer', 'answer'].includes(r.route));
    assert.deepEqual(sent.map(r => [r.route, JSON.parse(r.body.sdp.sdp)]),
      [['answer', []], ['offer', ['microphone']]]);
    assert.equal(pc.getTransceivers()[0].currentDirection, null);
    line.send(event('webrtc.answer', answer(remote, remote.session_id)));
    await settle();
    assert.equal(pc.getTransceivers()[0].currentDirection, 'sendrecv');
  });

  test('a join without a self row still receives its own permission changes', async () => {
    const page = viewer({ omitSelf: true });
    await settle();
    assert.equal(page.streams.length, 1, page.element('emptyTitle').textContent);
    assert.equal(page.element('btnDrawDesktop').disabled, false);
    page.streams[0].send(event('room.snapshot', snapshot(peer('remote'))),
      event('acl.updated', { actor_id: page.self.actor_id, acl_mode: 'view' }));
    await settle();
    assert.equal(page.element('btnDrawDesktop').disabled, true);
  });

  test('a polite peer invalidates its outstanding proof when a competing offer wins', async () => {
    const remote = peer('remote');
    const localProof = deferred(), applying = deferred();
    let hold = false, paused = false;
    const page = viewer({
      peers: [remote], keyed: true,
      proof: () => hold ? localProof.promise : {},
      onRemoteDesc: () => { if (hold) { paused = true; return applying.promise; } },
    });
    const line = await ready(page, remote);
    line.send(event('webrtc.offer', offer(remote)));
    await settle();
    const pc = page.pcs[0];
    pc.connectionState = 'connected';
    hold = true;
    pc.onnegotiationneeded();
    await settle();
    line.send(event('webrtc.offer', { ...offer(remote), sdp_sig: 'crossing' }));
    await settle();
    assert.ok(paused);
    localProof.resolve({});
    await settle();
    assert.ok(!page.requests.some(r => r.route === 'offer'));
    hold = false;
    applying.resolve();
    await settle();
    assert.equal(page.requests.findLast(r => r.route === 'answer').body.offer_sig, 'crossing');
  });

  test('a failed local description does not make a later remote offer collide', async () => {
    const remote = peer('second');
    let fail = true;
    const page = viewer({ self: peer('first'), peers: [remote], keyed: true,
      onLocalDesc() { if (fail) { fail = false; throw new Error('temporary failure'); } },
    });
    const line = await ready(page, remote);
    page.pcs[0].onnegotiationneeded();
    await settle();
    assert.ok(page.hasTimer(1500));
    line.send(event('webrtc.offer', offer(remote, 'local-1')));
    await settle();
    assert.ok(page.requests.some(r => r.route === 'answer'));
  });

  test('a silent peer has bounded retries and can return later', async () => {
    const remote = peer('second');
    const page = viewer({ self: peer('first'), peers: [remote] });
    const line = await ready(page, remote);
    page.pcs[0].onnegotiationneeded();
    await settle();
    for (let n = 0; n < 10; n++) {
      page.runTimer(6000);
      await settle();
    }
    assert.ok(!page.hasTimer(6000));
    line.send(event('peer.joined', { peer: remote }));
    await settle();
    page.runTimer(300);
    await settle();
    assert.ok(page.hasTimer(6000));
  });

  test('restartIce does not duplicate the offer it just triggered', async () => {
    const remote = peer('second');
    const proof = deferred();
    const page = viewer({ self: peer('first'), peers: [remote], proof: () => proof.promise });
    const line = await ready(page, remote);
    const pc = page.pcs[0];
    let offers = 0;
    pc.restartIce = () => pc.onnegotiationneeded();
    const create = pc.setLocalDescription.bind(pc);
    pc.setLocalDescription = () => { offers++; return create(); };
    pc.connectionState = 'disconnected';
    line.send(event('peer.joined', { peer: remote }));
    await settle();
    if (page.hasTimer(0)) page.runTimer(0);
    await settle();
    proof.resolve({});
    await settle();
    assert.equal(offers, 1);
    assert.equal(page.requests.filter(r => r.route === 'offer').length, 1);
  });

  test('the opener still ignores a competing offer while making or awaiting its own', async () => {
    const remote = peer('second');
    const gate = deferred();
    const page = viewer({
      self: peer('first'), peers: [remote], keyed: true, onLocalDesc: () => gate.promise,
    });
    const line = await ready(page, remote);
    const pc = page.pcs[0];
    const compete = async sig => {
      line.send(event('webrtc.offer', { ...offer(remote, 'local-1'), sdp_sig: sig }));
      await settle();
      assert.deepEqual(pc.operations, []);
    };
    pc.onnegotiationneeded();
    await compete('during-creation');
    gate.resolve();
    await settle();
    assert.equal(pc.signalingState, 'have-local-offer');
    await compete('awaiting-answer');
    line.send(event('webrtc.answer', answer(remote)));
    await settle();
    assert.deepEqual(pc.operations, ['answer']);
    assert.equal(pc.signalingState, 'stable');
  });

  for (const stage of ['remote offer', 'local answer']) {
    test('the opener answers later offers after a departure during the ' + stage, async () => {
      const remote = peer('second');
      const gate = deferred();
      let hold = false, paused = false;
      const pause = () => {
        if (!hold) return;
        hold = false;
        paused = true;
        return gate.promise;
      };
      const page = viewer({
        self: peer('first'), peers: [remote], keyed: true,
        onRemoteDesc: stage === 'remote offer' ? pause : undefined,
        onLocalDesc: stage === 'local answer' ? pause : undefined,
      });
      const line = await ready(page, remote);
      const pc = page.pcs[0];
      pc.onnegotiationneeded();
      await settle();
      line.send(event('webrtc.answer', answer(remote)));
      await settle();
      pc.connectionState = 'connected';
      const propose = n => line.send(event('webrtc.offer', { ...offer(remote, 'local-1'), sdp_sig: 'change-' + n }));
      const answered = () => page.requests.filter(r => r.route === 'answer').map(r => r.body.offer_sig);
      propose(1);
      await settle();
      assert.deepEqual(answered(), ['change-1']);
      hold = true;
      propose(2);
      await settle();
      assert.ok(paused);
      line.send(event('peer.left', remote));
      await settle();
      gate.resolve();
      await settle();
      assert.equal(pc.signalingState, 'stable', 'finish the local description on the retained connection');
      line.send(event('peer.joined', { peer: remote }));
      await settle();
      for (const n of [3, 4]) {
        propose(n);
        await settle();
      }
      assert.deepEqual(answered().slice(-2), ['change-3', 'change-4'], 'both later changes received answers');
      assert.equal(pc.signalingState, 'stable');
      assert.equal(pc.connectionState, 'connected');
      assert.equal(page.pcs.length, 1);
      assert.deepEqual(answered(), ['change-1', 'change-3', 'change-4'], 'no answer goes to the departed visit');
    });
  }

  test('personLeft cancels queued signaling even when the same session re-announces', async () => {
    const remote = peer('remote');
    const renegoProof = deferred();
    const page = viewer({
      peers: [remote],
      keyed: true,
      verify: ({ sdpSig }) => (sdpSig === 'renego-1' ? renegoProof.promise : { kind: 'p2p' }),
    });
    const line = await ready(page, remote);
    line.send(event('webrtc.offer', offer(remote)));
    await settle();
    page.pcs[0].connectionState = 'connected';
    line.send(event('webrtc.offer', { ...offer(remote), sdp_sig: 'renego-1' }));
    await settle();
    line.send(event('peer.left', remote), event('peer.joined', { peer: remote }));
    await settle();
    renegoProof.resolve({ kind: 'p2p' });
    await settle();
    assert.deepEqual(page.requests.filter(({ route }) => route === 'answer').map(({ body }) => body.offer_sig), ['visit-1']);
  });

  test('armOfferWatch does not arm a timer when the offer finishes after the peer leaves', async () => {
    const self = peer('first'), remote = peer('second');
    const offerPost = deferred();
    const page = viewer({ self, peers: [remote], onPost: (route) => (route === 'offer' ? offerPost.promise : undefined) });
    const line = await ready(page, remote);
    page.pcs[0].onnegotiationneeded();
    await settle();
    line.send(event('peer.left', remote));
    await settle();
    offerPost.resolve(reply({ delivered: 1 }));
    await settle();
    assert.equal(page.hasTimer(6000), false);
  });

  test('armOfferWatch queues its restart behind fresh credentials and cancels if the peer leaves', async () => {
    const self = peer('first'), remote = peer('second');
    const page = viewer({ self, peers: [remote] });
    const line = await ready(page, remote);
    const pc = page.pcs[0];
    pc.connectionState = 'connected';
    pc.onconnectionstatechange();
    pc.onnegotiationneeded();
    await settle();
    pc.connectionState = 'disconnected';
    page.expireCredentials();
    const refresh = deferred();
    page.setCredentials(() => refresh.promise);
    page.runTimer(6000);
    await settle();
    assert.equal(page.pcs.length, 1);
    line.send(event('peer.left', remote));
    await settle();
    refresh.resolve(reply({ ice_servers: [{ urls: 'turn:fresh.test' }] }));
    await settle();
    assert.equal(page.pcs.length, 1);
  });

  test('armOfferWatch restart skips cannotReach when an incoming replacement offer already opened a connection', async () => {
    const self = peer('first'), remote = peer('second');
    const screen = { owner_actor: remote.actor_id, surface_id: 'screen', kind: 'display' };
    const offerProof = deferred();
    const page = viewer({ self, peers: [remote], surfaces: [screen], keyed: true, verify: () => offerProof.promise });
    const line = await ready(page, remote);
    line.send(event('surface.published', { surface: screen }));
    await settle();
    const pc = page.pcs[0];
    pc.connectionState = 'connected';
    pc.onconnectionstatechange();
    pc.onnegotiationneeded();
    await settle();
    pc.connectionState = 'disconnected';
    line.send(event('webrtc.offer', offer(remote, 'remote-2')));
    await settle();
    page.runTimer(6000);
    offerProof.resolve({ kind: 'p2p' });
    await settle();
    await settle();
    assert.equal(page.pcs.length, 2);
    assert.notEqual(page.element('emptyTitle').textContent, "Can't reach second");
    assert.notEqual(page.element('toast').textContent, "Can't reach second");
  });

  for (const reason of ['replaced', 'left-room']) {
    test('restartConnection aborts after fresh credentials when the connection becomes ' + reason, async () => {
      const remote = peer('remote');
      const page = viewer({ peers: [remote] });
      const line = await ready(page, remote);
      line.send(event('webrtc.offer', offer(remote)));
      await settle();
      const pc = page.pcs[0];
      pc.connectionState = 'disconnected';
      pc.onconnectionstatechange();
      page.expireCredentials();
      const refresh = deferred();
      page.setCredentials(() => refresh.promise);
      page.runTimer(3000);
      await settle();
      if (reason === 'replaced') {
        line.send(event('peer.joined', { peer: peer('remote', 'visit-2') }));
      } else {
        pc.connectionState = 'connected';
        pc.onconnectionstatechange();
        line.send(event('peer.left', remote));
      }
      await settle();
      refresh.resolve(reply({ ice_servers: [{ urls: 'turn:fresh.test' }] }));
      await settle();
      assert.equal(pc.restarts, 0);
    });
  }

  test('onConnectionState ignores state changes on a replaced connection', async () => {
    const remote = { ...peer('remote'), joined_at: 1 }, next = { ...peer('remote', 'visit-2'), joined_at: 2 };
    const page = viewer({ peers: [remote] });
    const line = await ready(page, remote);
    line.send(event('webrtc.offer', offer(remote)));
    await settle();
    const oldPc = page.pcs[0];
    line.send(event('peer.joined', { peer: next }));
    await settle();
    const credCallsBefore = page.requests.filter(({ route }) => route === 'ice-credentials').length;
    oldPc.connectionState = 'failed';
    oldPc.onconnectionstatechange();
    await settle();
    assert.equal(page.element('statusBadge').textContent, 'Live');
    assert.equal(page.requests.filter(({ route }) => route === 'ice-credentials').length, credCallsBefore);
  });

  test('onConnectionState forgets a left-room peer when its connection drops', async () => {
    const remote = peer('remote');
    const page = viewer({ peers: [remote] });
    const line = await ready(page, remote);
    line.send(event('webrtc.offer', offer(remote)));
    await settle();
    const pc = page.pcs[0];
    pc.connectionState = 'connected';
    pc.onconnectionstatechange();
    line.send(event('peer.left', remote));
    await settle();
    assert.equal(pc.connectionState, 'connected');
    assert.ok(page.element('peerPresenceStrip').children.some((child) => child.dataset.peerId === remote.actor_id));
    pc.connectionState = 'disconnected';
    pc.onconnectionstatechange();
    await settle();
    assert.equal(pc.connectionState, 'closed');
    assert.ok(!page.element('peerPresenceStrip').children.some((child) => child.dataset.peerId === remote.actor_id));
    assert.equal(page.element('statusBadge').textContent, 'Live');
  });

  test('handleRoomEvent ignores subsequent events in the same stream chunk after room.revoked', async () => {
    const remote = peer('remote');
    const page = viewer({ peers: [remote] });
    const line = await ready(page, remote);
    line.send(
      event('room.revoked', {}),
      event('peer.joined', { peer: peer('after-end') }),
    );
    await settle();
    assert.equal(page.element('statusBadge').textContent, 'Ended');
    assert.deepEqual(page.element('peerPresenceStrip').children, []);
  });

  test('room.snapshot cancels queued offers and clears early ICE for a known peer without a connection', async () => {
    const remote = peer('remote');
    const page = viewer({ peers: [remote] });
    const line = await ready(page, remote);
    line.send(event('webrtc.ice', ice(remote, 'before-leave-ice')));
    await settle();
    page.expireCredentials();
    const refresh = deferred();
    page.setCredentials(() => refresh.promise);
    line.send(
      event('webrtc.offer', offer(remote, 'before-leave-offer')),
      event('room.snapshot', snapshot(page.self)),
      event('peer.joined', { peer: remote }),
    );
    await settle();
    refresh.resolve(reply({ ice_servers: [] }));
    await settle();
    assert.equal(page.pcs.length, 0, 'the queued offer from before the snapshot cannot resurrect');
    line.send(event('webrtc.offer', offer(remote, 'after-return-offer')));
    await settle();
    assert.equal(page.pcs.length, 1);
    assert.deepEqual(page.pcs[0].operations, ['offer']);
  });
}
