import assert from 'node:assert/strict';
import { test } from 'node:test';
import { event, offer, peer, settle, snapshot, viewer } from './room_connections.test.mjs';

const label = 'xdive-computer-pcm24-v1';
const sample = new ArrayBuffer(960);
new DataView(sample).setInt16(0, -16384, true);

function soundFixture({ suspended = false } = {}) {
  const contexts = [];
  class AudioContext {
    state = suspended ? 'suspended' : 'running';
    currentTime = 1;
    starts = [];
    track = Object.assign(new EventTarget(), { kind: 'audio', stop() { this.stopped = true; } });

    constructor() { contexts.push(this); }
    createMediaStreamDestination() { return { stream: { getAudioTracks: () => [this.track] } }; }
    createBuffer(channels, count, rate) {
      assert.deepEqual([channels, count, rate], [1, 480, 24000]);
      this.samples = new Float32Array(count);
      return { getChannelData: () => this.samples };
    }
    createBufferSource() { return { connect() {}, start: (at) => this.starts.push(at) }; }
    async resume() { this.resumed = true; }
    async close() { this.state = 'closed'; }
  }
  const remote = peer('remote', 'sender-visit');
  const page = viewer({ peers: [remote], keyed: true, AudioContext });
  return { contexts, remote, page };
}

const optIns = (control) => control.sent.map(JSON.parse).filter(({ envelope }) => envelope?.type === label);

async function openSender(page, remote, me = page.self) {
  await settle();
  const line = page.streams[0];
  line.send(event('room.snapshot', snapshot(me, remote)), event('webrtc.offer', offer(remote)));
  await settle();
  assert.equal(page.pcs.length, 1);
  const pc = page.pcs[0];
  pc.connectionState = 'connected';
  const control = pc.receiveChannel('xdive-control');
  await settle();
  return { line, pc, control };
}

test('a verified speaker’s PCM plays in order without building a backlog', async () => {
  const { contexts, remote, page } = soundFixture();
  const { pc, control } = await openSender(page, remote);
  assert.equal(optIns(control).length, 1);
  const channel = pc.receiveChannel(label);
  channel.onmessage({ data: sample.slice(1) });
  assert.equal(contexts.length, 0);
  for (let n = 0; n < 100; n++) channel.onmessage({ data: sample });
  assert.equal(contexts.length, 1);
  const [context] = contexts;
  assert.equal(context.samples[0], -0.5);
  assert.deepEqual(context.starts.slice(0, 2), [1.04, 1.06]);
  assert.ok(context.starts.length <= 5);
});

for (const how of ['eof', 'fail', 'online']) {
  test('event stream ' + how + ' stops stale sound and the next verified snapshot sends a new opt-in', async () => {
    const { contexts, remote, page } = soundFixture();
    const { line, pc, control } = await openSender(page, remote);
    const oldChannel = pc.receiveChannel(label);
    const stalePacket = oldChannel.onmessage;
    stalePacket({ data: sample });
    assert.equal(contexts.length, 1);
    assert.equal(optIns(control).length, 1);

    if (how === 'online') page.window.dispatchEvent(new Event('online'));
    else line[how]();
    await settle();
    assert.equal(contexts[0].state, 'closed');
    assert.equal(contexts[0].track.stopped, true);
    assert.equal(oldChannel.readyState, 'closed');
    stalePacket({ data: sample });
    assert.equal(contexts.length, 1);

    page.runTimer(250);
    await settle();
    const next = page.streams[1];
    assert.equal(optIns(control).length, 1);
    const premature = pc.receiveChannel(label);
    premature.onmessage?.({ data: sample });
    assert.equal(contexts.length, 1);

    next.send(event('room.snapshot', snapshot(page.self, remote)));
    await settle();
    assert.equal(page.pcs.length, 1, 'the live peer connection can be reused');
    assert.equal(optIns(control).length, 2);
    stalePacket({ data: sample });
    assert.equal(contexts.length, 1);
    const resumed = pc.receiveChannel(label);
    resumed.onmessage({ data: sample });
    assert.equal(contexts[1].starts.length, 1);
  });
}

test('a queued packet from a channel closed before its first sample stays silent after reconnect', async () => {
  const { contexts, remote, page } = soundFixture();
  const { line, pc } = await openSender(page, remote);
  const stalePacket = pc.receiveChannel(label).onmessage;
  line.eof();
  await settle();
  page.runTimer(250);
  await settle();
  page.streams[1].send(event('room.snapshot', snapshot(page.self, remote)));
  await settle();
  stalePacket({ data: sample });
  assert.equal(contexts.length, 0);
});

for (const staleSelf of [peer('viewer', 'old-session'), { actor_id: 'viewer', acl_mode: 'draw' }, null]) {
  test('computer sound needs the joined browser session in the event snapshot (' + (staleSelf?.session_id || (staleSelf ? 'no session' : 'no self')) + ')', async () => {
    const { contexts, remote, page } = soundFixture();
    const { line, pc, control } = await openSender(page, remote, staleSelf);
    assert.equal(optIns(control).length, 0);
    const denied = pc.receiveChannel(label);
    denied.onmessage?.({ data: sample });
    assert.equal(contexts.length, 0);

    line.send(event('room.snapshot', snapshot(staleSelf, remote)));
    await settle();
    assert.equal(optIns(control).length, 0, 'repeated snapshots cannot change the session that joined');
    line.send(event('peer.joined', { peer: page.self }));
    await settle();
    assert.equal(optIns(control).length, 0, 'a peer announcement is not a fresh snapshot');
    line.send(event('room.snapshot', snapshot(page.self, remote)));
    await settle();
    assert.equal(optIns(control).length, 1);
    const accepted = pc.receiveChannel(label);
    accepted.onmessage({ data: sample });
    assert.equal(contexts.length, 1);
  });
}

for (const change of ['leave', 'downgrade', 'replace']) {
  test('a room ' + change + ' event prevents suspended computer sound from resuming', async () => {
    const { contexts, remote, page } = soundFixture({ suspended: true });
    const { line, pc } = await openSender(page, remote);
    const channel = pc.receiveChannel(label);
    channel.onmessage({ data: sample });
    assert.equal(contexts.length, 1);
    if (change === 'leave') line.send(event('peer.left', remote));
    else if (change === 'downgrade') line.send(event('acl.updated', { actor_id: remote.actor_id, acl_mode: 'view' }));
    else line.send(event('peer.joined', { peer: peer(remote.actor_id, 'new-visit') }));
    await settle();
    page.document.dispatchEvent(new Event('pointerdown'));
    assert.equal(contexts[0].resumed, undefined);
    assert.equal(contexts[0].state, 'closed');
    assert.equal(channel.readyState, 'closed');
  });
}
