// Exercise the actual viewer's sender paths without opening any devices or a browser.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const viewer = readFileSync(new URL('../show/viewer.js', import.meta.url), 'utf8');
const block = (from, to) => viewer.slice(viewer.indexOf(from), viewer.indexOf(to, viewer.indexOf(from)));
const tracks = [
  { kind: 'audio', id: 'mic' }, { kind: 'audio', id: 'tab' }, { kind: 'video', id: 'picture' },
];

function page() {
  const peerConnections = new Map();
  function link(remoteId) {
    const active = new Set();
    const sent = [];
    const pc = {
      getSenders: () => [...active],
      addTrack(track) { sent.push(track.id); const sender = { track }; active.add(sender); return sender; },
      removeTrack(sender) { active.delete(sender); },
    };
    const entry = { remoteId, pc, sframe: false, sent, sending: () => [...active].map(s => s.track.id).sort() };
    peerConnections.set(remoteId, entry);
    return entry;
  }
  const context = vm.createContext({
    selfId: 'host', ended: false, roomKeys: {}, peerConnections, voiceSources: new Map(), sendWhatIsWatched() {},
    micTrack: () => null, closeEntry: e => { e.closed = true; },
    localStreams: new Map([['voice', { getTracks: () => tracks.slice(0, 1) }], ['share', { getTracks: () => tracks.slice(1) }]]),
  });
  const api = vm.runInContext([
    block('  function agreeKind(', '  // Sends this side'),
    block('  function giveRefusedTracksALane(', '\n  }\n') + '\n  }',
    '({syncTracksAll, syncTracks, giveRefusedTracksALane, update: v => applyVoice(v)})',
  ].join('\n'), context);
  const update = (revision, recipients, members = ['host', 'a', 'b']) =>
    api.update({ revision, recipients, members, allowed: ['host', 'a', 'b'] });
  return { ...api, link, update, lost: () => api.update(null) };
}

test('neither microphone nor shared sound reaches a link before a snapshot, even on the first addTrack', () => {
  const p = page();
  const a = p.link('a');
  p.syncTracksAll();
  assert.deepEqual(a.sent, ['picture']);
});

test('private audio changes on live senders, survives stale updates and fails closed on reconnect', () => {
  const p = page();
  const a = p.link('a'), b = p.link('b');
  p.update(1, ['a']);
  assert.deepEqual(a.sending(), ['mic', 'picture', 'tab']);
  assert.deepEqual(b.sent, ['picture']);
  p.update(2, ['b']);
  p.update(1, ['a']);
  assert.deepEqual(a.sending(), ['picture']);
  assert.deepEqual(b.sending(), ['mic', 'picture', 'tab']);
  p.lost();
  assert.deepEqual(b.sending(), ['picture']);
  const again = p.link('b');
  p.syncTracks(again);
  assert.deepEqual(again.sent, ['picture']);
  p.update(3, ['b'], ['host']);
  assert.deepEqual(again.sent, ['picture']);
  p.update(4, ['b']);
  assert.deepEqual(again.sending(), ['mic', 'picture', 'tab']);
  p.update(5, ['b'], ['b']);
  assert.deepEqual(again.sending(), ['picture']);
});

test('a refused WebRTC lane cannot put a private microphone on another transceiver', () => {
  const p = page();
  const b = p.link('b');
  const added = [];
  b.pc.currentLocalDescription = { sdp: 'm=audio\r\na=mid:1\r\na=sendrecv\r\n' };
  b.pc.getTransceivers = () => [{ mid: '1', currentDirection: 'recvonly', sender: { track: tracks[0], replaceTrack: async () => {} } }];
  b.pc.addTransceiver = track => added.push(track.id);
  p.giveRefusedTracksALane(b);
  assert.deepEqual(added, []);
});

test('a contradictory audience for the same revision or a gap closes pending senders', () => {
  for (const revision of [2, 4]) {
    const p = page();
    const a = p.link('a'), b = p.link('b');
    p.update(2, ['a']);
    p.update(revision, ['b']);
    assert.deepEqual(a.sending(), ['picture']);
    assert.deepEqual(b.sending(), ['picture']);
  }
});
