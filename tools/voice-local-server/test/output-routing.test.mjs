import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { PassThrough } from 'node:stream';
import { setImmediate as tick } from 'node:timers/promises';
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';
import { createCoreAudioBridge, createPlaybackController, evaluateLocalAudibility, resolvePlaybackBackend, sayAloud } from '../serve.mjs';

const route = { alive: true, device_uid: 'headphones', route_kind: 'bluetooth', system_muted: false, is_virtual: false, output_latency_ms: 42 };
const complete = { output_route: route, expected_frames: 100, rendered_frames: 100, rendered_duration_ms: 50,
  rendered_ratio: 1, effective_volume: 0.5, stopped: false };
const local = (result, pinned) => evaluateLocalAudibility(result, 'coreaudio', pinned);

for (const [reason, patch] of [
  ['system_muted', { output_route: { ...route, system_muted: true } }],
  ['zero_volume', { effective_volume: 0 }],
  ['virtual_unpinned', { output_route: { ...route, is_virtual: true } }],
  ['system_muted', { silenced_frames: 11 }],
  ['partial_render', { rendered_ratio: 0.35, rendered_frames: 35 }],
  ['output_unavailable', { output_route: null }],
  ['output_unavailable', { output_route: { ...route, alive: false } }],
  ['user_stop', { stopped: true, interrupted_by: 'user_stop' }],
  ['device_disconnect', { interrupted_by: 'device_disconnect' }],
]) test('no audibility claim for ' + reason, () => {
  assert.deepEqual(local({ ...complete, ...patch }), { audible: false, audible_reason: reason });
});

test('explicit virtual selection and the inclusive 90% threshold', () => {
  assert.equal(local({ ...complete, rendered_ratio: 0.9, output_route: { ...route, is_virtual: true } }, true).audible, true);
  assert.equal(local({ ...complete, rendered_ratio: 0.899 }).audible, false);
  assert.equal(local({ ...complete, partial: true }).audible, false);
});

test('only the current virtual default carries ordinary unpinned replies', async t => {
  const virtual = { ...route, is_virtual: true, is_default: true };
  assert.equal(local({ ...complete, output_route: virtual }).audible, true);
  assert.equal(local({ ...complete, output_route: { ...virtual, is_default: false } }).audible, false);
  assert.equal(local({ ...complete, output_route: { ...virtual, system_muted: true } }).audible, false);

  const requests = [];
  const run = speech(t, async (...args) => {
    requests.push(args[5]);
    return { ...complete, output_route: virtual };
  });
  assert.equal((await run.say({ private_output: true })).audible, false);
  assert.equal((await run.say({
    private_output: true, user_pinned: true, target_uid: virtual.device_uid,
  })).audible, true);
  assert.equal(requests[0].privateOutput, true);
  assert.equal(requests.at(-1).userPinned, true);

  await run.playback.setRoute(virtual.device_uid);
  assert.equal((await run.say({})).audible, true);
  assert.equal(requests.at(-1).userPinned, true);
  assert.equal((await run.say({ private_output: true })).audible, false);
  assert.equal(requests.at(-1).userPinned, false);
});

function directory(t) {
  const dir = mkdtempSync(fileURLToPath(new URL('./routing-', import.meta.url)));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function speech(t, play, backend = 'coreaudio') {
  const dir = directory(t);
  let made = 0;
  let targetUid = null;
  const playback = createPlaybackController({ backend, coreAudio: {
    play, latencyMs: () => 123, outputRoute: () => route,
    snapshot: () => ({ target_uid: targetUid }), setRoute: uid => { targetUid = uid; },
  } });
  const make = async () => {
    const out = dir + '/' + ++made + '.wav';
    writeFileSync(out, '');
    return { out, voice: 'test', seconds: 0 };
  };
  return { playback, dir, count: () => made, say: input => sayAloud(playback, make,
    'The first sentence is long enough. The second sentence is also long enough. The final sentence.', 'test', 1, false, input) };
}

test('only a first synthesis failure proves playback never started', async t => {
  const { playback } = speech(t, () => assert.fail('no playback'));
  await assert.rejects(sayAloud(playback, async () => { throw new Error('synthesis failed'); },
    'A line', 'test', 1, false), { status: 500, receipt: {
      error: 'synthesis failed', error_code: 'synthesis_failed', rendered_frames: 0, partial: false, audible: false,
    } });
});

test('playFile error survives, null post-render route wins over cached speaker, prefetch is removed', async t => {
  const run = speech(t, async () => ({ stopped: false, error: 'engine failed', output_route: null }));
  const result = await run.say();
  assert.equal(result.error, 'engine failed');
  assert.equal(result.audible, false);
  assert.equal(result.output_route, null);
  assert.equal(run.count(), 2);
  assert.deepEqual(readdirSync(run.dir), []);
});

test('throwing player also cleans both WAVs and reports error', async t => {
  const run = speech(t, async () => { throw new Error('player exited'); });
  const receipt = await run.say();
  assert.equal(receipt.error, 'player exited');
  assert.equal(receipt.rendered_frames, 0);
  assert.deepEqual(readdirSync(run.dir), []);
});

test('disappearing pin cannot fall back or play the next sentence', async t => {
  const targets = [];
  const run = speech(t, async (...args) => {
    targets.push(args[4]);
    assert.equal(args[5].userPinned, true);
    return { error: 'missing', error_code: 'target_unavailable', interrupted_by: 'device_disconnect',
      expected_frames: 100, rendered_frames: 35, rendered_ratio: 0.35, output_route: null };
  });
  const result = await run.say({ target_uid: 'private', user_pinned: true });
  assert.deepEqual(targets, ['private']);
  assert.equal(result.error_code, 'target_unavailable');
  assert.equal(result.rendered_ratio, 0.35);
  assert.equal(result.partial, true);
  assert.equal(result.audible, false);
  assert.equal(result.output_route, null);
});

test('mid-sentence recovery preserves the new route and sums source frames once', async t => {
  let i = 0;
  const run = speech(t, async () => ({ ...complete, route_changed_mid_utterance: ++i === 2,
    output_route: i === 1 ? route : { ...route, device_uid: 'usb' } }));
  const result = await run.say();
  assert.equal(result.audible, true);
  assert.equal(result.route_changed_mid_utterance, true);
  assert.equal(result.output_route.device_uid, 'usb');
  assert.equal(result.rendered_frames, 300);
  assert.equal(result.expected_frames, 300);
  assert.equal(result.rendered_ratio, 1);
});

test('the next sentence of a line that began in an ear is told so, and the one of a line in the room is not', async t => {
  for (const [may_be_private, told] of [[true, 'headphones'], [false, null]]) {
    const asked = [];
    const run = speech(t, async (...args) => { asked.push(args[5].privateUid); return { ...complete, output_route: { ...route, may_be_private } }; });
    await run.say();
    assert.deepEqual(asked, [null, told, told]);
  }
});

test('a refused virtual output is not called a disconnect, and ends the line', async t => {
  let plays = 0;
  const run = speech(t, async () => { plays++; return { stopped: false, interrupted_by: null, error: 'virtual', error_code: 'virtual_unpinned', expected_frames: 100, rendered_frames: 0, output_route: null }; });
  const result = await run.say();
  assert.deepEqual([plays, result.audible, result.interrupted_by, result.error_code], [1, false, null, 'virtual_unpinned']);
});

test('both players describe a device and its privacy with the same words', () => {
  const text = (file, name) => {
    const source = readFileSync(new URL('../do-work/' + file, import.meta.url), 'utf8');
    const from = source.search(new RegExp('func ' + name + '(?:<[^>]+>)?[(]'));
    assert.notEqual(from, -1, file + ' must define ' + name);
    const body = source.slice(source.indexOf('{\n', from));
    const indent = source.slice(source.lastIndexOf('\n', from) + 1).match(/^ */)[0];
    return body.slice(0, body.indexOf('\n' + indent + '}')).split('\n').map(line => line.trim()).join('\n');
  };
  for (const name of ['deviceInfo', 'keepsPrivacy', 'translate', 'propertyBytes']) {
    const [bundled, standalone] = ['xdive-voice/Sources/xdive-voice/OutputDevice.swift', 'coreaudio_player.swift'].map(file => text(file, name));
    assert.ok(bundled.length > 60, name);
    assert.equal(standalone, bundled, name);
  }
});

test('a later successful sentence cannot hide a muted sentence', async t => {
  let i = 0;
  const run = speech(t, async () => ++i === 1 ? { ...complete, effective_volume: 0 } : complete);
  assert.equal((await run.say()).audible, false);
});

for (const backend of ['mute', 'stream']) test('--playback ' + backend + ' reports no local rendering', async t => {
  const chosen = resolvePlaybackBackend({ argv: ['node', 'serve.mjs', '--playback', backend], env: {} });
  const result = await speech(t, assert.fail, chosen).say();
  assert.equal(result.audible, false);
  assert.equal(result.audible_reason, backend === 'mute' ? 'backend_mute' : 'stream_only');
  assert.equal(result.rendered_frames, 0);
});

function fakeBridge() {
  const children = [];
  const bridge = createCoreAudioBridge(null, args => {
    const session = args[1];
    const proc = Object.assign(new EventEmitter(), { stdin: new PassThrough(), stdout: new PassThrough(),
      exitCode: null, killed: false, kill() { this.killed = true; }, commands: [], args });
    proc.stdin.on('data', data => proc.commands.push(JSON.parse(data)));
    let seq = 0;
    proc.reply = fields => proc.stdout.write(JSON.stringify({ v: 2, session, seq: ++seq, ...fields }) + '\n');
    children.push(proc);
    return proc;
  });
  return { bridge, children };
}

const ready = { event: 'ready', devices: [route], default_uid: route.device_uid, output_route: route, output_latency_ms: 42, revision: 1 };

test('explicit null clears latency and route, exit invalidates inventory', async () => {
  const { bridge, children } = fakeBridge();
  const query = bridge.listDevices({ fresh: true });
  await tick();
  const [proc] = children;
  proc.reply({ ...ready, event: 'ack', rid: proc.commands[0].rid });
  assert.equal((await query).bluetooth_output_present, true);
  assert.equal(bridge.latencyMs(), 42);
  proc.reply({ event: 'route_changed', output_route: null, output_latency_ms: null });
  assert.equal(bridge.outputRoute(), null);
  assert.equal(bridge.latencyMs(), null);
  proc.reply(ready);
  proc.emit('exit');
  assert.equal(bridge.snapshot().fresh, false);
  assert.equal(bridge.snapshot().devices, null);
  assert.equal(bridge.outputRoute(), null);
});

test('retiring child, foreign session and stale sequence cannot settle a new play or change its route', async () => {
  const { bridge, children } = fakeBridge();
  const old = bridge.play('a', false, 1, false);
  await tick();
  const [first] = children;
  first.kill();
  let settled = false;
  const pending = bridge.play('b', false, 1, false).then(result => { settled = true; return result; });
  await tick();
  assert.equal((await old).error_code, 'player_unavailable');
  assert.equal((await old).stopped, false, 'nobody stopped it');
  assert.equal((await old).rendered_frames, null);
  const second = children[1];
  const { id, rid } = second.commands[0];
  second.reply(ready);
  const bad = { id, rid, event: 'done', output_route: null, error: 'wrong player' };
  first.reply(bad);
  first.emit('exit');
  second.reply({ ...bad, session: 'foreign' });
  second.reply({ ...bad, seq: 1 });
  await tick();
  assert.equal(settled, false);
  assert.deepEqual(bridge.outputRoute(), route);
  second.reply({ ...complete, id, rid, event: 'done' });
  assert.equal((await pending).rendered_frames, 100);
  bridge.close();
});

test('a player that exits during playback leaves the whole line unverified', async t => {
  const { bridge, children } = fakeBridge();
  let count = 0;
  const run = speech(t, async (...args) => {
    const playing = bridge.play(...args);
    await tick();
    const [proc] = children;
    const { id, rid } = proc.commands.at(-1);
    if (++count === 1) proc.reply({ ...complete, id, rid, event: 'done' });
    else proc.emit('exit');
    return playing;
  });
  const receipt = await run.say({});
  assert.equal(count, 2);
  assert.equal(receipt.audible, false);
  assert.equal(receipt.error_code, 'player_unavailable');
  assert.equal(receipt.rendered_frames, null);
  assert.equal(receipt.rendered_ratio, null);
  assert.equal(receipt.partial, true, 'the first sentence played');
});

test('sticky route survives rejected pin, explicit null overrides for one play', async () => {
  const { bridge, children } = fakeBridge();
  const pin = bridge.setRoute('headphones');
  await tick();
  const [proc] = children;
  proc.reply({ ...ready, event: 'ack', rid: proc.commands.at(-1).rid });
  await pin;
  const invalid = bridge.setRoute('missing');
  proc.reply({ event: 'error', rid: proc.commands.at(-1).rid, error: 'gone', error_code: 'target_unavailable' });
  await assert.rejects(invalid, { status: 409 });
  for (const uid of [null, undefined]) {
    const play = bridge.play('a', false, 1, false, uid);
    const { id, rid, target_uid } = proc.commands.at(-1);
    assert.equal(target_uid, uid === null ? null : 'headphones');
    proc.reply({ ...complete, event: 'done', rid, id });
    await play;
  }
  bridge.close();
});

test('a new player knows the pinned output from its start, so it never reports the speakers for it', async () => {
  const { bridge, children } = fakeBridge();
  const pin = bridge.setRoute('headphones');
  await tick();
  assert.equal(children[0].args.includes('--target-uid'), false);
  children[0].reply({ ...ready, event: 'ack', rid: children[0].commands.at(-1).rid });
  await pin;
  children[0].emit('exit');
  const restarted = bridge.listDevices({ fresh: true });
  await tick();
  assert.deepEqual(children[1].args.slice(-2), ['--target-uid', 'headphones']);
  children[1].reply({ ...ready, event: 'ack', rid: children[1].commands.at(-1).rid });
  await restarted;
  bridge.close();
});

test('a player that says nothing is ended, but not for the time a line was on hold', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { bridge, children } = fakeBridge();
  let result = null;
  const play = async () => { result = null; bridge.play('a', false, 1, false, null, { seconds: 200 }).then(done => { result = done; }); await tick(); };
  await play();
  bridge.hold();
  t.mock.timers.tick(1_000_000);
  await tick();
  assert.equal(result, null, 'held');
  bridge.resume();
  t.mock.timers.tick(319_000);
  await tick();
  assert.equal(result, null, 'a line of 200 seconds has time to finish');
  t.mock.timers.tick(2_000);
  await tick();
  assert.equal(result.error_code, 'player_timeout');
  assert.equal(children[0].killed, true);
  await play();
  bridge.stop();
  t.mock.timers.tick(11_000);
  await tick();
  assert.equal(result.error_code, 'player_timeout', 'a stop that is not answered does not hold up the next line');
  bridge.close();
});

test('stop during child startup prevents a late play command', async () => {
  const { bridge, children } = fakeBridge();
  const pending = bridge.play('a', false, 1, false);
  bridge.stop();
  assert.equal((await pending).stopped, true);
  assert.equal(children[0].commands.some(c => c.op === 'play'), false);
  bridge.close();
});

// XDIVE_TEST_REAL_OUTPUT=1 also plays digital silence at volume 0 on this Mac's own output, which takes it (AirPods from a phone, too).
test('macOS HTTP inventory, sticky selection, missing UID, and silent follow-default playback', {
  skip: process.platform !== 'darwin', timeout: 90000,
}, async t => {
  const { spawn } = await import('node:child_process');
  const { createServer } = await import('node:net');
  const { once } = await import('node:events');
  const home = directory(t);
  // An isolated synthesis fixture emits only digital silence. The server and Swift child are real.
  writeFileSync(home + '/speak.mjs', `
    import { writeFileSync } from 'node:fs';
    export const engineFor = () => ({ id: 'test' });
    export const speakSettings = () => ({});
    export async function sayHere({ out }) {
      const wav = Buffer.alloc(12044);
      wav.write('RIFF'); wav.writeUInt32LE(12036, 4); wav.write('WAVEfmt ', 8);
      wav.writeUInt32LE(16, 16); wav.writeUInt16LE(1, 20); wav.writeUInt16LE(1, 22);
      wav.writeUInt32LE(24000, 24); wav.writeUInt32LE(48000, 28);
      wav.writeUInt16LE(2, 32); wav.writeUInt16LE(16, 34);
      wav.write('data', 36); wav.writeUInt32LE(12000, 40);
      writeFileSync(out, wav);
      return { voice: { id: 'test' }, seconds: 0.25 };
    }
  `);
  const socket = createServer().listen(0, '127.0.0.1');
  await once(socket, 'listening');
  const { port } = socket.address();
  await new Promise(resolve => socket.close(resolve));
  const proc = spawn(process.execPath, [fileURLToPath(new URL('../serve.mjs', import.meta.url)),
    '--speech', home, '--port', String(port), '--playback', 'coreaudio',
    '--rows', `echo '[{"id":"test","agents":"default"}]'`],
    { env: { ...process.env, HOME: home }, stdio: ['ignore', 'pipe', 'inherit'] });
  t.after(async () => {
    if (proc.exitCode === null && !proc.signalCode) { proc.kill(); await once(proc, 'exit'); }
  });
  await once(proc.stdout, 'data');
  async function call(path, body, status = 200) {
    const res = await fetch('http://127.0.0.1:' + port + '/v1/audio/' + path, {
      method: !body ? 'GET' : path === 'route' ? 'PUT' : 'POST', body: JSON.stringify(body),
    });
    const json = await res.json();
    assert.equal(res.status, status, JSON.stringify(json));
    return json;
  }
  const { get } = await import('node:http');
  for (const headers of [{ origin: 'https://example.com' }, { host: 'example.com:' + port }]) {
    const [page] = await once(get({ host: '127.0.0.1', port, path: '/v1/audio/devices', headers }), 'response');
    page.resume();
    assert.equal(page.statusCode, 403, 'a web page learns nothing about the devices');
  }
  const inventory = await call('devices?fresh=1');
  assert.equal(inventory.fresh, true);
  assert.equal((await call('playback')).devices_count, inventory.devices.length);
  await call('route', {}, 400);
  await call('say', { input: 'test', target_uid: 7 }, 400);
  const missing = { target_uid: 'test-not-a-mounted-output' };
  assert.equal((await call('route', missing, 409)).error_code, 'target_unavailable');
  const failed = await call('say', { input: 'test', ...missing, user_pinned: true, volume: 0 });
  assert.equal(failed.error_code, 'target_unavailable');
  assert.equal(failed.output_route, null);
  assert.equal(failed.rendered_frames, 0);
  assert.equal(failed.audible, false);
  if (!inventory.default_uid) return;
  const uid = inventory.default_uid;
  assert.equal((await call('route', { target_uid: uid })).target_uid, uid);
  assert.equal((await call('playback')).target_uid, uid);
  // While sticky pin is active, an unpinned automatic target must not override it.
  const conflict = await call('say', { input: 'test', target_uid: 'other-room-speaker', user_pinned: false, volume: 0 });
  assert.equal(conflict.audible, false);
  assert.equal(conflict.error_code, 'sticky_pin_conflict');
  await call('say', { input: 'test', user_pinned: true }, 400);
  if (process.env.XDIVE_TEST_REAL_OUTPUT !== '1') return;
  const pinnedResult = await call('say', { input: 'test', volume: 0 });
  assert.equal(pinnedResult.error, null, JSON.stringify(pinnedResult));
  assert.equal(pinnedResult.output_route.device_uid, uid);
  assert.equal(pinnedResult.rendered_frames, 6000);
  assert.equal(pinnedResult.audible_reason, 'zero_volume');
  assert.equal((await call('route', { target_uid: null })).target_uid, null);
  const followResult = await call('say', { input: 'test', target_uid: null, volume: 0 });
  assert.equal(followResult.error, null, JSON.stringify(followResult));
  assert.equal(followResult.output_route.device_uid, uid);
  assert.equal((await call('devices?fresh=1')).default_uid, uid);
});

test('Step 6 regressions: sticky pin conflict, incomplete pin, zero request volume, unknown mute/volume, partial synthesis failure, and stop during synthesis', async () => {
  // P1 #5: request_volume=0 cannot become audible even if effective_volume > 0.
  assert.deepEqual(evaluateLocalAudibility({ ...complete, request_volume: 0, effective_volume: 0.9 }, 'coreaudio'), {
    audible: false, audible_reason: 'zero_volume',
  });
  // P1 #6: unknown mute or volume state must withhold verified audibility.
  assert.deepEqual(evaluateLocalAudibility({ ...complete, output_route: { ...complete.output_route, system_muted: null } }, 'coreaudio'), {
    audible: false, audible_reason: 'mute_state_unknown',
  });
  assert.deepEqual(evaluateLocalAudibility({ ...complete, effective_volume: null }, 'coreaudio'), {
    audible: false, audible_reason: 'volume_state_unknown',
  });
  // P0 #1: user_pinned:true without a nonempty target_uid rejects 400.
  const playback = createPlaybackController({ backend: 'coreaudio', coreAudio: {
    play: () => complete,
    snapshot: () => ({ target_uid: 'headset-1', fresh: true, devices: [] }),
    latencyMs: () => 27,
    outputRoute: () => complete.output_route,
    stop() {},
  } });
  assert.throws(() => sayAloud(playback, async () => ({ out: '/tmp/unused', voice: { id: 'v' }, seconds: 0.1 }),
    'Hello.', null, 1, false, { user_pinned: true, target_uid: null }), err => err.status === 400);
  // P0 #1: stale automatic room target cannot override a sticky headset pin.
  const stale = await sayAloud(playback, async () => ({ out: '/tmp/unused', voice: { id: 'v' }, seconds: 0.1 }),
    'Hello.', null, 1, false, { target_uid: 'room-speaker', user_pinned: false });
  assert.equal(stale.audible, false);
  assert.equal(stale.error_code, 'sticky_pin_conflict');
  // P1 #7: later sentence synthesis failure preserves sentence 0's rendered frames and marks partial.
  const playbackFollow = createPlaybackController({ backend: 'coreaudio', coreAudio: {
    play: () => complete,
    snapshot: () => ({ target_uid: null, fresh: true, devices: [] }),
    latencyMs: () => 27,
    outputRoute: () => complete.output_route,
    stop() {},
  } });
  const dir = mkdtempSync(`${tmpdir()}/vls-step6-`);
  try {
    let calls = 0;
    const partialRes = await sayAloud(playbackFollow, async text => {
      calls++;
      if (calls === 2) throw new Error('model OOM on sentence 2');
      const out = `${dir}/s${calls}.wav`;
      writeFileSync(out, text);
      return { out, voice: { id: 'v' }, seconds: 1 };
    }, 'First long enough sentence here. Second long enough sentence here.', null, 1, false);
    assert.equal(partialRes.rendered_frames, 100);
    assert.equal(partialRes.partial, true);
    assert.equal(partialRes.error_code, 'synthesis_failed');
    assert.equal(partialRes.audible, false);
    // P1 #10: stop during slow synthesis unblocks the next generation immediately.
    let releaseSlow;
    const slowSynth = new Promise(resolve => { releaseSlow = resolve; });
    const firstTurn = sayAloud(playbackFollow, () => slowSynth, 'Blocked on synthesis.', null, 1, false);
    await tick();
    playbackFollow.stop();
    const fastOut = `${dir}/fast.wav`;
    writeFileSync(fastOut, 'fast');
    const secondTurn = sayAloud(playbackFollow, async () => ({ out: fastOut, voice: { id: 'v' }, seconds: 0.5 }),
      'Immediate next turn.', null, 1, false);
    const [r1, r2] = await Promise.all([firstTurn, secondTurn]);
    assert.equal(r1.stopped, true);
    assert.equal(r2.audible, true);
    const lateOut = `${dir}/late.wav`;
    writeFileSync(lateOut, 'late');
    releaseSlow({ out: lateOut, voice: { id: 'v' }, seconds: 0.5 });
    await tick();
    assert.equal(existsSync(lateOut), false);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('hold pauses sentence dispatch, stop drops queued work and the following generation can play', async () => {
  const calls = [];
  const playback = createPlaybackController({ backend: 'coreaudio', coreAudio: {
    play: file => { calls.push(file); return complete; }, hold() {}, resume() {}, stop() {},
  } });
  const submit = name => playback.enqueue(mine => playback.playFile(name, 1, mine));
  playback.hold();
  const first = submit('first');
  await tick();
  assert.deepEqual(calls, []);
  playback.resume();
  assert.equal((await first).rendered_frames, 100);
  playback.hold();
  const held = submit('held');
  const queued = submit('queued');
  await tick();
  playback.stop();
  assert.equal((await held).stopped, true);
  assert.equal((await queued).stopped, true);
  await submit('next');
  assert.deepEqual(calls, ['first', 'next']);
});
