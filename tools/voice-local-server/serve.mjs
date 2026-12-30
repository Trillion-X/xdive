// tools/voice-local-server/serve.mjs
//
// Purpose
//   Speaks the lines a caller asks for on this Mac in a voice the caller chose, with a speech model on this computer, and
//   answers OpenAI-compatible text-to-speech on 127.0.0.1 for any client that wants the sound itself:
//
//     node serve.mjs --speech <folder holding speak.mjs> --rows "<command printing the voice rows as JSON>" [--port 8179]
//       [--warm <engine ids kept loaded, default kokoro>] [--playback coreaudio|stream|mute] [--mute]
//
//   GET  /v1/audio/voices         -> { voices: [{ id, name, engine, paid, default, sex }] }
//   GET  /v1/audio/devices        -> live HAL inventory, ?fresh=1 forces a refresh
//   PUT  /v1/audio/route          { target_uid: string | null } -> sticky local selection for future lines
//   GET  /v1/audio/playback       -> { backend, held, generation, target_uid, output_route, output_latency_ms, hold_resume }
//   POST /v1/audio/speech         { input, voice?, response_format?: "wav"|"pcm", stream?: bool } -> audio/wav or audio/pcm
//   POST /v1/audio/speech/stream  { input, voice?, response_format?: "pcm"|"wav" } -> chunked non-blocking audio stream
//   POST /v1/audio/say            { input, voice?, volume?, while_listening?, target_uid?, user_pinned? } -> playback receipt
//   POST /v1/audio/ready          { input, voice? } -> makes a line that will be said soon, so its `say` begins at once; answers at once
//   POST /v1/audio/volume         { volume: 0..1 } -> changes the line playing now; `say` takes { volume } for its own line
//   POST /v1/audio/hold           pauses active playback at the current frame/sentence (PR #40 V4.1) -> { held: true }
//   POST /v1/audio/resume         resumes held playback from where it paused (PR #40 V4.1) -> { held: false }
//   POST /v1/audio/stop           stops active playback, clears hold, and drops queued lines -> { stopped: true }
//
// Non-negotiable invariants
//   1. Voices are rows, never a list here: `--rows` prints a JSON array of { id, label, engine, speaker?, reference?,
//      reference_text?, lang_code?, speed?, agents }, and only rows whose `agents` is "default" or "offered" are spoken
//      or listed; exactly one row is "default" and speaks when a request names no voice. A person's own voice is a row
//      with `agents` "asked": it's never listed, and speaks only for a request that says the person asked for it
//      (`asked: true`), so no AI can be given it and none that still holds its id speaks with it. Adding a voice is adding a row;
//      the rows are read at start and again in the background when older than ROWS_FRESH_MS, so a changed row speaks
//      within seconds and no request waits on the store.
//   2. The speaking itself is the speech tool's own code (`speak.mjs` of tool:generate-speech: sayHere, warmSpeaker and
//      its speak.json engines and loudness); this file only chooses the row and plays/streams the sound.
//   3. Nothing leaves this computer: it listens on 127.0.0.1 only, the model runs here, and each sound is written to
//      this server's own folder (SOUNDS) and removed once it is played or sent.
//   4. One speech program stays warm while lines come and is closed after IDLE_MS without a line, so a large model
//      (Ming Tiny holds ~18 GB and the one-model lock, speak-with-mlx.py invariant 5) never sits loaded while idle.
//      An engine named by --warm (default kokoro) stays loaded, and the default voice is loaded at start.
//   5. A voice that cannot be made is an error naming why; it is never swapped for another voice.
//   6. A line is said sentence by sentence: the first sentence plays as soon as it is made and the next is made
//      while it plays, so speaking starts after one sentence's making, not the whole line's.
//   7. Speed (V51): any positive speed, no ceiling or floor. The one rule is data (speedAt): a seat's own row,
//      its groups' rows, then everyone's row, then its voice row, then 1. Canonical config lives under ~/.config/xdive/
//      with read-only compat fallback to legacy ~/.config/freefall/.
//   8. Playback (PR #40 V4.1 + V8): native non-blocking CoreAudio / AVFoundation persistent service (`coreaudio_player.swift`)
//      or non-blocking PCM HTTP streaming (`/v1/audio/speech/stream`) by default — never hard-requires blocking `afplay`.
//   9. A line that has played on a device that may be in somebody's ear never goes on in the room: not when the device goes
//      away in the middle of a sentence (coreaudio_player.swift), and not with the next sentence (private_uid).
import { execFile, spawn } from 'node:child_process';
import { promisify } from 'node:util';
import { createHash, randomUUID } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import { fileURLToPath, pathToFileURL } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const SPEECH = JSON.parse(readFileSync(new URL('./read-data/speech-speed.json', import.meta.url), 'utf8'));
const PLAYBACK = JSON.parse(readFileSync(new URL('./read-data/playback.json', import.meta.url), 'utf8'));

const argument = (name, fallback = '', argv = process.argv) => {
  const at = argv.indexOf(name);
  return at > 0 ? argv[at + 1] : fallback;
};

const homeFile = file => String(file).replace(/^~(?=$|\/)/, os.homedir());
const readJson = (file, fallback) => {
  try {
    return JSON.parse(readFileSync(homeFile(file), 'utf8'));
  } catch {
    return fallback;
  }
};
const readJsonWithCompat = (primary, legacy, fallback) => {
  const p = homeFile(primary);
  if (existsSync(p)) return readJson(p, fallback);
  if (legacy) {
    const l = homeFile(legacy);
    if (existsSync(l)) return readJson(l, fallback);
  }
  return fallback;
};

const seatPath = name => `speech.seat.${name}`;
const readSpeedRows = () => readJsonWithCompat(SPEECH.rows_file, SPEECH.legacy_rows_file, {}).rows ?? {};
function writeRows(rows) {
  const file = homeFile(SPEECH.rows_file);
  mkdirSync(path.dirname(file), { recursive: true });
  writeFileSync(`${file}.tmp`, `${JSON.stringify({ rows }, null, 2)}\n`);
  renameSync(`${file}.tmp`, file);
}
const readSeats = () => readJsonWithCompat(SPEECH.seats_file, SPEECH.legacy_seats_file, {});
const seatOf = voiceId => Object.values(readSeats()).find(seat => seat?.voice === voiceId) ?? null;
const voiceOfSeat = name => Object.values(readSeats()).find(seat => seat?.name === name)?.voice ?? null;

// A group path and every group it sits in, nearest first: speech.group.a.b gives speech.group.a.b, then speech.group.a.
const groupPaths = group => {
  const parts = String(group).split('.');
  const out = [];
  for (let n = parts.length; n >= 3; n -= 1) out.push(parts.slice(0, n).join('.'));
  return out;
};

// The one speed rule: the nearest explicit row wins. A seat looks at its own row, then its groups (nearest first); a
// group looks at itself and the groups above it; then everyone (`speech`), then the voice's own row speed, then 1.
export function speedAt(p, voiceSpeed = null, rowsOverride = null) {
  const rows = rowsOverride ?? readSpeedRows();
  const explicit = key => {
    const s = Number(rows[key]?.speed);
    return rows[key] && Number.isFinite(s) && s > 0 ? s : null;
  };
  const chain = p.startsWith('speech.seat.') ? [p, ...groupPaths(rows[p]?.group ?? '')]
    : p.startsWith('speech.group.') ? groupPaths(p) : [p];
  for (const key of [...chain, 'speech']) {
    const s = explicit(key);
    if (s !== null) return s;
  }
  return voiceSpeed ?? 1;
}

// The made length at a native speed, as a ratio of its length at speed 1 (speech_speed.native.duration_ratio, measured;
// linear between the measured points).
export function durationRatioAt(native) {
  const points = SPEECH.native?.duration_ratio ?? [];
  if (native === null || points.length === 0) return 1;
  for (let i = 1; i < points.length; i += 1) {
    const [x0, y0] = points[i - 1], [x1, y1] = points[i];
    if (native <= x1) return y0 + (y1 - y0) * (native - x0) / (x1 - x0);
  }
  return points[points.length - 1][1];
}

// The model's own speed (Kokoro's speed argument) for a speed inside its natural range; outside it, the range's edge, and the
// pitch-kept stretch takes the rest. null when the model's own speed is not used (speed 1, or no native range).
export function nativeFor(speed, settingsObj = null) {
  const range = SPEECH.native;
  const activeSettings = settingsObj ?? runtimeSettings;
  if (!range || speed === 1 || activeSettings?.native_speed?.supported !== true) return null;
  const value = Math.min(range.max, Math.max(range.min, speed));
  return value === 1 ? null : value;
}

// ffmpeg atempo takes any stage from 0.5 to 100; each stage here is 0.5 to 2, the range that keeps speech clean, and
// stages are chained until the whole factor is reached, so any positive speed is one call.
export function tempoStages(factor) {
  const stages = [];
  let f = factor;
  while (f > 2) { stages.push(2); f /= 2; }
  while (f < 0.5) { stages.push(0.5); f /= 0.5; }
  stages.push(f);
  return stages;
}

// One sentence at a time (invariant 6); a piece under MIN_PIECE characters joins the next one.
const MIN_PIECE = 24;
export function sentences(text) {
  const pieces = text.split(/(?<=[.!?…])\s+/).filter(Boolean);
  const out = [];
  for (const piece of pieces) {
    if (out.length && out[out.length - 1].length < MIN_PIECE) out[out.length - 1] += ` ${piece}`;
    else out.push(piece);
  }
  return out.length ? out : [text];
}

// Resolve playback backend from CLI flags, env override, and read-data/playback.json.
// CoreAudio is the default; legacy `afplay` path has been deleted (V8.3).
export function resolvePlaybackBackend({ argv = process.argv, env = process.env, config = PLAYBACK } = {}) {
  if (argv.includes('--mute')) return 'mute';
  const fromArg = argument('--playback', '', argv).trim().toLowerCase();
  const fromEnv = String(env[config.backend_env] ?? '').trim().toLowerCase();
  const requested = fromArg || fromEnv || config.default_backend;
  const allowed = new Set(config.supported_backends ?? []);
  if (!allowed.has(requested)) {
    throw new Error(`unsupported playback backend "${requested}"; supported: ${[...allowed].join(', ')}`);
  }
  return requested;
}

// Extract raw PCM payload and audio metadata from a RIFF/WAV buffer by locating the `fmt ` and `data` chunks.
export function stripWavHeader(buffer) {
  if (!Buffer.isBuffer(buffer) || buffer.length < 44 || buffer.toString('ascii', 0, 4) !== 'RIFF' || buffer.toString('ascii', 8, 12) !== 'WAVE') {
    return {
      pcm: buffer,
      sampleRate: PLAYBACK.stream?.sample_rate ?? 24000,
      channels: PLAYBACK.stream?.channels ?? 1,
      bitsPerSample: PLAYBACK.stream?.bits_per_sample ?? 16,
    };
  }
  let sampleRate = PLAYBACK.stream?.sample_rate ?? 24000;
  let channels = PLAYBACK.stream?.channels ?? 1;
  let bitsPerSample = PLAYBACK.stream?.bits_per_sample ?? 16;
  let offset = 12;
  while (offset + 8 <= buffer.length) {
    const id = buffer.toString('ascii', offset, offset + 4);
    const size = buffer.readUInt32LE(offset + 4);
    const start = offset + 8;
    const end = Math.min(buffer.length, start + size);
    if (id === 'fmt ' && end - start >= 16) {
      channels = buffer.readUInt16LE(start + 2);
      sampleRate = buffer.readUInt32LE(start + 4);
      bitsPerSample = buffer.readUInt16LE(start + 14);
    } else if (id === 'data') {
      return { pcm: buffer.subarray(start, end), sampleRate, channels, bitsPerSample };
    }
    offset = start + size + (size % 2);
  }
  return { pcm: buffer.subarray(44), sampleRate, channels, bitsPerSample };
}

// Native persistent CoreAudio / AVFoundation player service (do-work/coreaudio_player.swift).
export function createCoreAudioBridge(cacheDir, launch = null) {
  const sourcePath = path.join(HERE, PLAYBACK.coreaudio.source);
  let child = null, starting = null, nextId = 1, epoch = 0, held = false;
  let targetUid = null, pendingVolume = null;
  const empty = () => ({ devices: null, default_uid: null, output_route: null, output_latency_ms: null, revision: 0, fresh: false });
  let cache = empty();

  async function ensureBinary() {
    if (!existsSync(sourcePath)) {
      throw new Error(`CoreAudio player source missing at ${sourcePath}`);
    }
    const hash = createHash('sha256').update(readFileSync(sourcePath)).digest('hex').slice(0, 12);
    const binName = `${PLAYBACK.coreaudio?.cache_binary ?? 'coreaudio-player'}-${hash}`;
    const binPath = path.join(cacheDir, binName);
    if (!existsSync(binPath)) {
      mkdirSync(cacheDir, { recursive: true, mode: 0o700 });
      const tmp = `${binPath}.${randomUUID()}.tmp`;
      try {
        await promisify(execFile)('/usr/bin/swiftc', ['-O', sourcePath, '-o', tmp], { timeout: 60_000 });
        renameSync(tmp, binPath);
      } finally { rmSync(tmp, { force: true }); }
    }
    return binPath;
  }

  function retire(state, error = 'CoreAudio player exited', errorCode = 'player_unavailable') {
    if (child === state) {
      child = null;
      cache = empty();
    }
    for (const { op, resolve, timer } of state.pending.values()) {
      if (timer) clearTimeout(timer);
      resolve({ stopped: false, interrupted_by: 'error', error, error_code: errorCode, rendered_frames: op === 'play' ? null : 0, output_route: null });
    }
    state.pending.clear();
    if (!state.proc.killed && state.proc.exitCode === null) state.proc.kill();
  }

  async function start() {
    const session = randomUUID();
    const args = ['--session', session, '--max-rebuilds', String(PLAYBACK.coreaudio.max_rebuilds_per_sentence),
      '--overlap-ms', String(PLAYBACK.coreaudio.resume_overlap_ms), ...(targetUid === null ? [] : ['--target-uid', targetUid])];
    const proc = launch ? launch(args) : spawn(await ensureBinary(), args, { stdio: ['pipe', 'pipe', 'ignore'] });
    const state = { proc, session, pending: new Map(), seq: 0 };
    child = state;
    readline.createInterface({ input: proc.stdout }).on('line', line => {
      if (child !== state) return;
      let msg;
      try { msg = JSON.parse(line); } catch { return; }
      if (msg?.session !== session || msg.v !== PLAYBACK.coreaudio.protocol || !(msg.seq > state.seq)) return;
      state.seq = msg.seq;
      for (const key of ['output_latency_ms', 'output_route', 'devices', 'default_uid', 'revision']) {
        if (Object.hasOwn(msg, key)) cache[key] = msg[key];
      }
      if (Object.hasOwn(msg, 'devices')) cache.fresh = Array.isArray(msg.devices);
      const job = state.pending.get(msg.rid);
      if (!job || (msg.event !== 'error' && (job.op === 'play'
        ? msg.event !== 'done' || msg.id !== msg.rid : msg.event !== 'ack'))) return;
      state.pending.delete(msg.rid);
      if (job.timer) clearTimeout(job.timer);
      job.resolve(msg);
    });
    proc.once('exit', () => retire(state));
    for (const stream of [proc, proc.stdin, proc.stdout]) stream.on('error', e => retire(state, e.message));
    return state;
  }

  function send(cmd, state = child) {
    if (!state || state !== child) return;
    if (!state.proc.stdin.writable) return retire(state);
    state.proc.stdin.write(JSON.stringify({ v: PLAYBACK.coreaudio.protocol, ...cmd }) + '\n');
  }

  // A player that says nothing is ended, so it cannot hold up the lines after it. Time spent on hold does not count.
  function arm(state, rid, ms = state.pending.get(rid).ms) {
    const job = state.pending.get(rid);
    clearTimeout(job.timer);
    job.timer = setTimeout(() => {
      if (job.op === 'play' && held) return;
      retire(state, `CoreAudio ${job.op} timed out`, 'player_timeout');
    }, ms);
    job.timer.unref?.();
  }
  function armPlays(ms) {
    for (const [rid, job] of child?.pending ?? []) if (job.op === 'play') arm(child, rid, ms);
  }

  async function request(op, { seconds = 0, ...fields } = {}) {
    const mine = epoch;
    if (child && (child.proc.killed || child.proc.exitCode !== null || !child.proc.stdin.writable)) retire(child);
    const state = child ?? await (starting ??= start().finally(() => { starting = null; }));
    if (op === 'play' && mine !== epoch) return { stopped: true, interrupted_by: 'user_stop' };
    if (state !== child) throw new Error('CoreAudio player retired');
    const rid = nextId++;
    return new Promise(resolve => {
      const { play_timeout_ms, command_timeout_ms } = PLAYBACK.coreaudio;
      state.pending.set(rid, { op, resolve, ms: op === 'play' ? play_timeout_ms + (seconds || 0) * 1000 : command_timeout_ms });
      arm(state, rid);
      if (op === 'play') {
        if (held) send({ op: 'hold' }, state);
        fields.volume = pendingVolume ?? fields.volume;
        pendingVolume = null;
      }
      send({ op, rid, ...fields, ...(op === 'play' ? { id: rid } : {}) }, state);
    });
  }

  function snapshot() {
    return { ...cache, target_uid: targetUid,
      bluetooth_output_present: cache.devices?.some(d => d.alive && ['bluetooth', 'bluetooth_le'].includes(d.route_kind)) ?? false };
  }

  return {
    snapshot,
    async listDevices({ fresh = false } = {}) {
      if (fresh || !cache.fresh) {
        const result = await request('devices');
        if (result.error) throw Object.assign(new Error(result.error), { status: 503, code: result.error_code });
      }
      return snapshot();
    },
    async setRoute(uid) {
      const result = await request('route', { target_uid: uid });
      if (result.error) throw Object.assign(new Error(result.error), {
        status: result.error_code === 'target_unavailable' ? 409 : 503, code: result.error_code });
      targetUid = uid;
      return snapshot();
    },
    play(file, isHeld, volume, whileListening, uid = targetUid, { privateUid = null, seconds = 0, userPinned = false, privateOutput = false } = {}) {
      held = isHeld;
      pendingVolume = null;
      return request('play', { file, volume, while_listening: whileListening, target_uid: uid, private_uid: privateUid, user_pinned: userPinned, private_output: privateOutput, seconds });
    },
    setVolume(volume) {
      if (starting && !child) pendingVolume = volume;
      send({ op: 'volume', volume });
    },
    hold() { held = true; send({ op: 'hold' }); },
    resume() { held = false; send({ op: 'resume' }); armPlays(); },
    stop() { epoch++; held = false; send({ op: 'stop' }); armPlays(PLAYBACK.coreaudio.command_timeout_ms); },
    close() {
      epoch++;
      send({ op: 'quit' });
      if (child) retire(child);
      else starting?.then(state => retire(state), () => {});
    },
    latencyMs() { return cache.output_latency_ms; },
    outputRoute() { return cache.output_route; },
  };
}

// How loud a line plays, from silent (0) to full (1, when not given).
export function volumeOf(value = 1) {
  const volume = value === null || value === '' ? NaN : Number(value);
  if (!Number.isFinite(volume)) throw Object.assign(new Error('volume must be a number from 0 to 1'), { status: 400 });
  return Math.min(1, Math.max(0, volume));
}

// Playback controller owning queue epoch (`generation`), PR #40 V4.1 `hold`/`resume`, and backend dispatch.
export function createPlaybackController({ backend = 'mute', cacheDir = os.tmpdir(), coreAudio = null } = {}) {
  let queue = Promise.resolve();
  let generation = 0;
  let held = false;
  let volume = 1;
  let whileListening = false;
  let activeTimer = null;
  const holdWaiters = new Set();
  const stopWaiters = new Set();
  const bridge = backend === 'coreaudio' ? (coreAudio ?? createCoreAudioBridge(cacheDir)) : null;

  function wakeHoldWaiters() {
    for (const wake of holdWaiters) wake();
    holdWaiters.clear();
  }

  function wakeStopWaiters() {
    for (const wake of stopWaiters) wake();
    stopWaiters.clear();
  }

  function waitForStop(mine) {
    if (mine !== generation) return Promise.resolve({ __stopped: true });
    let wake = null;
    const promise = new Promise(resolve => {
      wake = () => {
        stopWaiters.delete(wake);
        resolve({ __stopped: true });
      };
      stopWaiters.add(wake);
    });
    promise.cancel = () => { if (wake) stopWaiters.delete(wake); };
    return promise;
  }

  function waitWhileHeld(mine) {
    if (!held || mine !== generation) return Promise.resolve();
    return new Promise(resolve => {
      const wake = () => {
        holdWaiters.delete(wake);
        resolve();
      };
      holdWaiters.add(wake);
    });
  }

  function playSimulated(seconds, mine) {
    let remainingMs = Math.max(0, Math.round((seconds ?? 0) * 1000));
    return new Promise(resolve => {
      let timer = null;
      let startedAt = 0;
      let done = false;
      const finish = stopped => {
        if (done) return;
        done = true;
        if (timer) clearTimeout(timer);
        if (activeTimer === handle) activeTimer = null;
        resolve({ stopped });
      };
      const arm = () => {
        if (done) return;
        if (mine !== generation) return finish(true);
        if (held) return;
        if (remainingMs <= 0) return finish(false);
        startedAt = Date.now();
        timer = setTimeout(() => {
          timer = null;
          remainingMs = 0;
          finish(false);
        }, remainingMs);
      };
      const handle = {
        pause() {
          if (timer) {
            clearTimeout(timer);
            timer = null;
            remainingMs = Math.max(0, remainingMs - (Date.now() - startedAt));
          }
        },
        resume() { arm(); },
        stop() { finish(true); },
      };
      activeTimer = handle;
      arm();
    });
  }

  async function playFile(file, seconds, mine, targetUid, privateUid, userPinned, privateOutput) {
    await waitWhileHeld(mine);
    if (mine !== generation) return { stopped: true };
    if (backend === 'mute' || backend === 'stream') {
      return playSimulated(seconds, mine);
    }
    if (backend === 'coreaudio') {
      return bridge.play(file, held, volume, whileListening, targetUid, { privateUid, seconds, userPinned, privateOutput });
    }
    return { stopped: true };
  }

  function setVolume(next) {
    volume = volumeOf(next);
    bridge?.setVolume(volume);
    return { volume };
  }

  function enqueue(workFn, lineVolume = 1, listening = false) {
    const mine = generation;
    const turn = queue.then(() => {
      if (mine === generation) [volume, whileListening] = [lineVolume, listening];
      return workFn(mine);
    });
    queue = turn.catch(() => {});
    return turn;
  }

  // PR #40 V4.1: Hold pauses active playback in place and pauses sentence transitions until resume() or stop().
  function hold() {
    held = true;
    activeTimer?.pause();
    bridge?.hold();
    return { held, generation, backend };
  }

  // PR #40 V4.1: Resume continues active playback from where it paused and unblocks waiting sentences.
  function resume() {
    held = false;
    activeTimer?.resume();
    bridge?.resume();
    wakeHoldWaiters();
    return { held, generation, backend };
  }

  // Epoch stop: increments generation, clears hold, wakes waiters, and stops active playback immediately.
  function stop() {
    generation += 1;
    held = false;
    activeTimer?.stop();
    bridge?.stop();
    wakeHoldWaiters();
    wakeStopWaiters();
    return { stopped: true, generation, backend };
  }

  function inventory() {
    return { backend, fresh: false, revision: 0, default_uid: null, target_uid: null, devices: null,
      bluetooth_output_present: false, ...bridge?.snapshot?.() };
  }

  async function listDevices(options) {
    await bridge?.listDevices(options);
    return inventory();
  }

  async function setRoute(uid) {
    if (uid !== null && !bridge) throw Object.assign(new Error('No local output'), { status: 409, code: 'target_unavailable' });
    await bridge?.setRoute(uid);
    return inventory();
  }

  function status() {
    const { devices, ...route } = inventory();
    return {
      ...route,
      devices_count: devices?.length ?? 0,
      held,
      generation,
      volume,
      output_latency_ms: bridge?.latencyMs() ?? null,
      output_route: bridge?.outputRoute?.() ?? null,
      hold_resume: true,
    };
  }

  function close() {
    stop();
    bridge?.close();
  }

  return {
    playFile,
    listDevices,
    setRoute,
    enqueue,
    hold,
    resume,
    stop,
    setVolume,
    status,
    close,
    waitWhileHeld,
    waitForStop,
    get generation() { return generation; },
    get held() { return held; },
    get backend() { return backend; },
  };
}

function targetOf(input, fallback) {
  const hasUid = Object.hasOwn(input ?? {}, 'target_uid');
  const uid = hasUid ? input.target_uid : fallback;
  if ((uid !== null && (typeof uid !== 'string' || !uid.trim())) ||
      (Object.hasOwn(input ?? {}, 'user_pinned') && typeof input.user_pinned !== 'boolean') ||
      (Object.hasOwn(input ?? {}, 'private_output') && typeof input.private_output !== 'boolean')) {
    throw Object.assign(new Error('Expected target_uid as a nonempty string or null and user_pinned and private_output as booleans'), { status: 400 });
  }
  if (input?.user_pinned === true && (!hasUid || uid === null)) {
    throw Object.assign(new Error('user_pinned requires an explicit nonempty target_uid'), { status: 400 });
  }
  return uid;
}

export function evaluateLocalAudibility(result, backend, userPinned = false, privateOutput = false) {
  const no = audible_reason => ({ audible: false, audible_reason });
  if (backend !== 'coreaudio') return no(backend === 'mute' ? 'backend_mute' : 'stream_only');
  if (result.error || result.error_code) return no(result.error_code ?? 'playback_error');
  if (result.stopped || result.interrupted_by) return no(result.interrupted_by ?? 'stopped');
  const route = result.output_route;
  if (route?.alive !== true) return no('output_unavailable');
  if (route.system_muted === true) return no('system_muted');
  if (route.system_muted !== false) return no('mute_state_unknown');
  if (typeof result.request_volume === 'number' && !(result.request_volume > 0)) return no('zero_volume');
  if (result.effective_volume === null || result.effective_volume === undefined) return no('volume_state_unknown');
  if (!(result.effective_volume > 0)) return no('zero_volume');
  if (result.partial || !(result.rendered_ratio >= 0.9)) return no('partial_render');
  if (result.silenced_frames > 0.1 * result.expected_frames) return no('system_muted');
  if (route.is_virtual && !userPinned && (privateOutput || route.is_default !== true)) return no('virtual_unpinned');
  return { audible: true, audible_reason: 'rendered' };
}

class SynthesisBeforePlayback extends Error {
  constructor(cause) {
    super(String(cause?.message ?? cause), { cause });
    this.status = cause?.status ?? 500;
    this.receipt = { error: this.message, error_code: 'synthesis_failed', rendered_frames: 0, partial: false, audible: false };
  }
}

export function sayAloud(playback, makeSound, text, asked, volume, whileListening, input = {}) {
  const explicitTarget = Object.hasOwn(input ?? {}, 'target_uid');
  const requestedUid = targetOf(input, playback.status().target_uid);
  const pinned = input?.user_pinned === true;
  const privateOutput = input?.private_output === true;
  return playback.enqueue(async mine => {
    const started = Date.now();
    const sticky = playback.status().target_uid;
    const targetUid = explicitTarget ? requestedUid : sticky;
    const effectivePinned = pinned || (!privateOutput && !explicitTarget && sticky !== null);
    const parts = sentences(text);
    const receipt = {
      voice: null, seconds: 0, sentences: parts.length, first_sound_after_seconds: null,
      backend: playback.backend, stopped: false, error: null, error_code: null, interrupted_by: null,
      expected_frames: 0, rendered_frames: 0, silenced_frames: 0, rendered_seconds: 0, rendered_ratio: 0,
      route_changed_mid_utterance: false, request_volume: volume, effective_volume: null,
      output_route: null, output_latency_ms: null, target_uid: targetUid, partial: false,
    };
    // Never let an unpinned stale automatic target override an active sticky headset pin.
    if (sticky !== null && explicitTarget && !pinned && targetUid !== sticky) {
      receipt.error = 'Sticky output pin active; automatic target refused';
      receipt.error_code = 'sticky_pin_conflict';
      return { ...receipt, ...evaluateLocalAudibility(receipt, playback.backend, effectivePinned, privateOutput) };
    }
    let next = mine === playback.generation ? makeSound(parts[0], asked) : null;
    next?.catch(() => {});
    let failure = null;
    let unknownVolume = false;
    let unknownFrames = false;
    let renderedFrames = 0;
    let privateUid = null;
    try {
      for (let i = 0; next; i++) {
        const stopRace = playback.waitForStop(mine);
        let sound;
        try {
          sound = await Promise.race([next, stopRace]);
        } catch (err) {
          next = null;
          if (i === 0 && mine === playback.generation) throw new SynthesisBeforePlayback(err);
          receipt.error = String(err?.message ?? err);
          receipt.error_code = 'synthesis_failed';
          receipt.interrupted_by = 'error';
          receipt.partial = true;
          break;
        } finally {
          stopRace.cancel?.();
        }
        if (sound?.__stopped) {
          const orphan = next;
          next = null;
          orphan?.then(s => rmSync(s.out, { force: true }), () => {});
          break;
        }
        next = null;
        try {
          if (mine !== playback.generation) break;
          if (i + 1 < parts.length) {
            next = makeSound(parts[i + 1], asked);
            next.catch(() => {});
          }
          receipt.first_sound_after_seconds ??= (Date.now() - started) / 1000;
          receipt.voice ??= sound.voice;
          receipt.seconds += sound.seconds ?? 0;
          let result;
          try {
            result = await playback.playFile(sound.out, sound.seconds, mine, targetUid, privateUid, effectivePinned, privateOutput);
          } catch (error) {
            result = { error: error.message, error_code: 'player_unavailable', interrupted_by: 'error', rendered_frames: 0 };
          }
          receipt.expected_frames += result.expected_frames ?? 0;
          unknownFrames ||= result.rendered_frames === null;
          renderedFrames += result.rendered_frames ?? 0;
          receipt.silenced_frames += result.silenced_frames ?? 0;
          if (result.output_route?.may_be_private) privateUid = result.output_route.device_uid;
          receipt.rendered_seconds += (result.rendered_duration_ms ?? 0) / 1000;
          receipt.route_changed_mid_utterance ||= Boolean(result.route_changed_mid_utterance ||
            (receipt.output_route && result.output_route && receipt.output_route.device_uid !== result.output_route.device_uid));
          receipt.output_route = result.output_route ?? null;
          receipt.output_latency_ms = result.output_latency_ms ?? receipt.output_route?.output_latency_ms ?? null;
          if (result.effective_volume === null || result.effective_volume === undefined) {
            unknownVolume = true;
          } else {
            receipt.effective_volume = Math.min(receipt.effective_volume ?? Infinity, result.effective_volume);
          }
          receipt.stopped = Boolean(result.stopped);
          receipt.error = result.error ?? null;
          receipt.error_code = result.error_code ?? null;
          // A refused virtual output interrupted nothing: without a reason here the service tries the next output.
          receipt.interrupted_by = result.interrupted_by ?? (receipt.error && receipt.error_code !== 'virtual_unpinned' ? 'error' : null);
          const evidence = evaluateLocalAudibility({ ...result, request_volume: volume }, playback.backend, effectivePinned, privateOutput);
          if (!evidence.audible) failure ??= evidence;
          if (receipt.stopped || receipt.error || receipt.error_code || receipt.interrupted_by) break;
        } finally { rmSync(sound.out, { force: true }); }
      }
    } finally {
      // A cancelled line must not block the next generation on synthesis still in flight.
      next?.then(sound => rmSync(sound.out, { force: true }), () => {}).catch(error => {
        console.error('Could not remove prefetched audio:', error.message);
      });
    }
    if (mine !== playback.generation) {
      receipt.stopped = true;
      receipt.interrupted_by = 'user_stop';
    }
    if (unknownVolume && (receipt.effective_volume === null || receipt.effective_volume > 0)) {
      receipt.effective_volume = null;
    }
    receipt.rendered_frames = unknownFrames ? null : renderedFrames;
    if (unknownFrames) receipt.rendered_ratio = null;
    else if (receipt.expected_frames) receipt.rendered_ratio = renderedFrames / receipt.expected_frames;
    receipt.partial = renderedFrames > 0 && (renderedFrames < receipt.expected_frames ||
      receipt.stopped || Boolean(receipt.error || receipt.error_code || receipt.interrupted_by));
    const total = evaluateLocalAudibility(receipt, playback.backend, effectivePinned, privateOutput);
    return { ...receipt, ...(total.audible && failure ? failure : total) };
  }, volume, whileListening);
}

let runtimeSettings = null;

function startServer() {
  // --place: a tool place record ({ place: { at } }) naming the installed tools tree that holds tools/generate-speech;
  // when the record names another tree, this server ends once idle so its keeper starts it on the new one.
  const placeFile = argument('--place');
  const QUIET_BEFORE_IT_ENDS_MS = Number(argument('--quiet-before-it-ends-ms') || 10 * 60_000);
  const LOOKS_FOR_A_NEW_PLACE_EVERY_MS = Number(argument('--looks-every-ms') || 60_000);
  const placeAt = () => JSON.parse(readFileSync(placeFile, 'utf8')).place.at;
  const startedAt = placeFile ? placeAt() : null;
  const speechFolder = argument('--speech') || (startedAt && path.join(startedAt, 'tools', 'generate-speech', 'read-data'));
  const rowsCommand = argument('--rows');
  // --files-range-source: tools/read-files-as-byte-ranges/do-work/files_range_source.py.
  const filesRangeSource = argument('--files-range-source');
  const port = Number(argument('--port', '8179'));
  if (!speechFolder || !rowsCommand) {
    console.error('usage: node serve.mjs (--speech <folder holding speak.mjs> | --place <tool place record>) --rows "<command printing voice rows as JSON>" [--port 8179] [--playback coreaudio|stream|mute] [--mute]');
    process.exit(2);
  }

  const playbackBackend = resolvePlaybackBackend();
  const ROWS_FRESH_MS = 5_000;
  const IDLE_MS = 120_000;
  const WARM = new Set(argument('--warm', 'kokoro').split(',').map(id => id.trim()).filter(Boolean));
  const SOUNDS = path.join(os.homedir(), 'Library', 'Caches', 'voice-local-server');
  mkdirSync(SOUNDS, { recursive: true, mode: 0o700 });

  const playback = createPlaybackController({ backend: playbackBackend, cacheDir: SOUNDS });

  import(pathToFileURL(path.join(speechFolder, 'speak.mjs')).href).then(({ engineFor, sayHere, speakSettings, warmSpeaker }) => {
    const settings = speakSettings();
    runtimeSettings = settings;
    const OFFERED = new Set(['default', 'offered']);
    const SPOKEN = new Set([...OFFERED, 'asked']);

    function sexOf(row) {
      if (row.sex === 'female' || row.sex === 'male') return row.sex;
      const code = /^[a-z]([fm])_/.exec(String(row.speaker || ''));
      return code ? (code[1] === 'f' ? 'female' : 'male') : null;
    }

    let rows = { at: 0, list: [] };
    function readRows() {
      return new Promise((resolve, reject) => execFile('/bin/sh', ['-c', rowsCommand], { maxBuffer: 4 << 20, timeout: 30_000 }, (error, stdout, stderr) => {
        if (error) return reject(new Error(`the voice rows could not be read: ${String(stderr).trim().split('\n').pop() || error.message}`));
        try {
          const list = JSON.parse(String(stdout).trim() || '[]')
            .filter(row => SPOKEN.has(row?.agents) && engineFor(row, settings))
            .sort((a, b) => (b.agents === 'default') - (a.agents === 'default'));
          rows = { at: Date.now(), list };
          resolve(list);
        } catch (parse) { reject(new Error(`the voice rows are not a JSON array: ${parse.message}`)); }
      }));
    }

    let reading = null;
    function currentRows() {
      if (Date.now() - rows.at >= ROWS_FRESH_MS) {
        reading ??= readRows().catch(error => { if (!rows.at) throw error; console.log(error.message); return rows.list; })
          .finally(() => { reading = null; });
      }
      return rows.at ? Promise.resolve(rows.list) : reading;
    }

    const voiceSpeedOf = async voiceId => (voiceId ? Number((await currentRows()).find(row => row.id === voiceId)?.speed) || null : null);

    async function pickVoice(asked) {
      const list = await currentRows();
      const defaults = list.filter(row => row.agents === 'default');
      if (defaults.length !== 1) throw Object.assign(new Error(`exactly one voice row must have agents "default"; ${defaults.length} do`), { status: 500 });
      const row = asked ? list.find(item => item.id === asked) : defaults[0];
      if (!row) throw Object.assign(new Error(`no voice ${asked}; offered: ${list.filter(item => OFFERED.has(item.agents)).map(item => item.id).join(', ')}`), { status: 400 });
      return { row, list };
    }
    async function voiceOf(input) {
      const { row } = await pickVoice(input.voice || null);
      if (!OFFERED.has(row.agents) && input.asked !== true) throw Object.assign(new Error(`${row.id} is a person's own voice. It speaks only when they asked for it themselves: then send "asked": true`), { status: 400 });
      return row.id;
    }

    let warm = null;
    let idle = null;
    let keepWarm = false;
    function speaker() {
      clearTimeout(idle);
      if (!keepWarm) idle = setTimeout(() => { warm?.close(); warm = null; }, IDLE_MS);
      warm ??= warmSpeaker({ settings });
      return warm;
    }

    function stretch(file, speed) {
      const out = file.replace(/\.wav$/, `-at-${speed}.wav`);
      const filter = tempoStages(speed).map(stage => `atempo=${stage}`).join(',');
      return new Promise((resolve, reject) => execFile('ffmpeg', ['-v', 'error', '-y', '-i', file, '-filter:a', filter, out], { timeout: 120_000 }, (error, _stdout, stderr) => {
        if (error) {
          rmSync(out, { force: true });
          return reject(new Error(`the speed change failed: ${String(stderr).trim().split('\n').pop() || error.message}`));
        }
        resolve(out);
      }));
    }

    // Only a cloned voice can add words of its own, so only its lines are heard again before they play. The hearing model
    // is let go after a pause, and loading it again kept a plain voice's answer waiting 4 to 13 s (Dec 23 2026).
    const playWhole = async () => ({ cut: false, why: 'only a cloned voice is heard again' });

    let made = 0;
    function referenceFromFiles(identity) {
      if (!filesRangeSource) throw Object.assign(new Error(`the voice reference ${identity} is a Files identity and this server was not given --files-range-source`), { status: 500 });
      const file = path.join(os.tmpdir(), `voice-ref-${process.pid}-${++made}.wav`);
      const pythonBin = process.env.XDIVE_PYTHON || '/opt/homebrew/anaconda3/bin/python3';
      return new Promise((resolve, reject) => execFile(pythonBin, ['-I', filesRangeSource, '--identity', identity, '--out', file], { timeout: 600_000 }, (error, stdout, stderr) => {
        let answer = null;
        try { answer = JSON.parse(String(stdout).trim().split('\n').pop()); } catch { /* reported below */ }
        if (error || !answer?.result?.ok) { rmSync(file, { force: true }); return reject(new Error(`the voice reference ${identity} could not be read from Files: ${answer?.error || String(stderr).trim().split('\n').pop() || error?.message}`)); }
        resolve(file);
      }));
    }

    async function voiceSpeed(input, voice) {
      if (input.speed !== undefined) {
        if (!Number.isFinite(input.speed) || input.speed < 0.25 || input.speed > 3) {
          throw Object.assign(new Error('Expected speed between 0.25 and 3'), { status: 400 });
        }
        return input.speed;
      }
      const seat = seatOf(voice)?.name;
      return speedAt(seat ? seatPath(seat) : 'speech', await voiceSpeedOf(voice));
    }

    async function makeSound(text, asked, speed) {
      const { row, list } = await pickVoice(asked);
      keepWarm = WARM.has(engineFor(row, settings)?.id);
      const out = path.join(SOUNDS, `line-${process.pid}-${++made}.wav`);
      const reference = row.reference && String(row.reference).startsWith('1f:') ? await referenceFromFiles(row.reference) : null;
      const voices = reference ? list.map(item => (item.id === row.id ? { ...item, reference } : item)) : list;
      const person = { chosen: row.id, voices, speed: null };
      const native = nativeFor(speed, settings);
      let answer;
      try {
        answer = await sayHere({ text, voice: row.id, out, native_speed: native }, { settings, ask: request => speaker().ask(request), person, allowFallback: false, ...(row.reference ? {} : { endsOn: playWhole }) });
      } catch (error) {
        warm?.close(); warm = null;
        rmSync(out, { force: true });
        throw error;
      } finally {
        if (reference) rmSync(reference, { force: true });
      }
      const rest = native === null ? speed : speed * durationRatioAt(native);
      let played = out;
      try {
        if (rest !== 1) { played = await stretch(out, rest); rmSync(out, { force: true }); }
      } catch (error) {
        rmSync(out, { force: true });
        throw error;
      }
      return { out: played, voice: answer.voice, seconds: answer.seconds == null ? undefined : answer.seconds / rest, took_seconds: answer.took_seconds, speed };
    }

    // The sounds of lines that come next, the newest few, each for one saying.
    const ready = new Map();
    const throwAway = sound => sound.then(made => rmSync(made.out, { force: true }), () => {});
    function makeReady(text, asked, speed) {
      for (const part of sentences(text)) {
        const line = JSON.stringify([part, asked, speed]);
        if (ready.has(line)) continue;
        ready.set(line, makeSound(part, asked, speed));
        ready.get(line).catch(() => {});
        if (ready.size <= 8) continue;
        const [oldest, sound] = ready.entries().next().value;
        ready.delete(oldest);
        throwAway(sound);
      }
      return { ok: true };
    }
    function soundOf(part, asked, speed) {
      const line = JSON.stringify([part, asked, speed]);
      const sound = ready.get(line);
      ready.delete(line);
      return sound ? sound.catch(() => makeSound(part, asked, speed)) : makeSound(part, asked, speed);
    }

    // Stream synthesized audio in non-blocking chunks (`pcm` or `wav`) so callers (AVAudioEngine / mic engine)
    // can play directly in-process without any server-side blocking audio subprocess.
    async function streamSpeech(response, text, asked, speed, format) {
      if (format !== 'pcm' && format !== 'wav') {
        throw Object.assign(new Error('only response_format pcm or wav is supported'), { status: 400 });
      }
      const sound = await soundOf(text, asked, speed);
      try {
        const raw = readFileSync(sound.out);
        const extracted = format === 'pcm' ? stripWavHeader(raw) : {
          pcm: raw,
          sampleRate: PLAYBACK.stream?.sample_rate ?? 24000,
          channels: PLAYBACK.stream?.channels ?? 1,
          bitsPerSample: PLAYBACK.stream?.bits_per_sample ?? 16,
        };
        const payload = extracted.pcm;
        const bytesPerSec = extracted.sampleRate * extracted.channels * Math.max(1, extracted.bitsPerSample / 8);
        const chunkBytes = Math.max(1024, Math.floor((bytesPerSec * (PLAYBACK.stream?.chunk_ms ?? 20)) / 1000));
        response.writeHead(200, {
          'Content-Type': format === 'pcm' ? 'audio/pcm' : 'audio/wav',
          'Transfer-Encoding': 'chunked',
          'X-Voice': sound.voice.id,
          'X-Playback-Backend': playback.backend,
          'X-Audio-Format': format,
          'X-Sample-Rate': String(extracted.sampleRate),
        });
        for (let off = 0; off < payload.length; off += chunkBytes) {
          if (response.destroyed) break;
          response.write(payload.subarray(off, Math.min(payload.length, off + chunkBytes)));
        }
        response.end();
      } finally {
        rmSync(sound.out, { force: true });
      }
    }

    let busy = 0;
    let askedAt = 0;
    if (placeFile) setInterval(() => {
      let now = startedAt;
      try { now = placeAt(); } catch { /* a record being rewritten */ }
      // Loading the voice again takes up to 17 seconds. In the middle of a talk an answer would be missing that long, so it waits for a pause.
      if (now !== startedAt && busy === 0 && Date.now() - askedAt >= QUIET_BEFORE_IT_ENDS_MS) {
        console.log(`tool place moved to ${now}: ending`);
        playback.close();
        warm?.close();
        process.exit(0);
      }
    }, LOOKS_FOR_A_NEW_PLACE_EVERY_MS).unref();

    function body(request) {
      return new Promise((resolve, reject) => {
        const parts = [];
        request.on('data', part => parts.push(part));
        request.on('end', () => {
          try { resolve(JSON.parse(Buffer.concat(parts).toString('utf8') || '{}')); }
          catch { reject(Object.assign(new Error('the body is not JSON'), { status: 400 })); }
        });
        request.on('error', reject);
      });
    }
    const reply = (response, status, payload) => {
      const data = Buffer.from(JSON.stringify(payload));
      response.writeHead(status, { 'Content-Type': 'application/json', 'Content-Length': data.length });
      response.end(data);
    };
    const words = input => {
      askedAt = Date.now();
      const text = String(input?.input ?? '').trim();
      if (!text) throw Object.assign(new Error('`input` holds no words'), { status: 400 });
      return text;
    };

    const server = http.createServer(async (request, response) => {
      busy += 1;
      response.on('close', () => { busy -= 1; });
      try {
        // A web page can send requests here too, and the devices' names and addresses are the person's own. A page always
        // names itself, and one on another name for this Mac shows in Host (xdive-voice/Server.swift has the same rule).
        if (request.headers.origin !== undefined || !['127.0.0.1', 'localhost'].includes(String(request.headers.host).split(':')[0])) {
          throw Object.assign(new Error('only programs on this Mac may ask'), { status: 403 });
        }
        const route = `${request.method} ${request.url}`;
        if (route === 'GET /health') {
          return reply(response, 200, { status: 'ok', backend: playback.backend, held: playback.held, generation: playback.generation });
        }
        const url = new URL(request.url, 'http://localhost');
        if (request.method === 'GET' && url.pathname === '/v1/audio/devices') {
          return reply(response, 200, await playback.listDevices({ fresh: url.searchParams.get('fresh') === '1' }));
        }
        if (route === 'PUT /v1/audio/route') {
          return reply(response, 200, await playback.setRoute(targetOf(await body(request))));
        }
        if (route === 'GET /v1/audio/playback') {
          return reply(response, 200, playback.status());
        }
        if (request.method === 'GET' && request.url.startsWith('/v1/audio/speed?')) {
          const p = new URL(request.url, 'http://127.0.0.1').searchParams.get('path') ?? 'speech';
          if (p !== 'speech' && !p.startsWith('speech.')) throw Object.assign(new Error(`path ${p} is not a speech path`), { status: 400 });
          const seatName = p.startsWith('speech.seat.') ? p.slice('speech.seat.'.length) : null;
          return reply(response, 200, { path: p, speed: speedAt(p, seatName ? await voiceSpeedOf(voiceOfSeat(seatName)) : null) });
        }
        if (route === 'GET /v1/audio/speech-rows') {
          const current = readSpeedRows();
          const named = Object.values(readSeats()).filter(seat => seat?.name);
          const seats = await Promise.all(named.map(async seat => {
            const path_ = seatPath(seat.name);
            return { name: seat.name, path: path_, speed: speedAt(path_, await voiceSpeedOf(seat.voice)), group: current[path_]?.group ?? null };
          }));
          const groups = [...new Set([...Object.keys(current).filter(key => key.startsWith('speech.group.')), ...seats.map(seat => seat.group).filter(Boolean)])];
          return reply(response, 200, { everyone: speedAt('speech'), step: SPEECH.step, seats, groups: groups.map(group => ({ path: group, speed: speedAt(group) })) });
        }
        if (route === 'POST /v1/audio/speed/set') {
          const input = await body(request);
          const target = String(input.path ?? '');
          if (!(target === 'speech' || target.startsWith('speech.seat.') || target.startsWith('speech.group.'))) throw Object.assign(new Error(`path ${target} is not a speech path`), { status: 400 });
          const current = readSpeedRows();
          if (input.op === 'join') {
            if (!target.startsWith('speech.seat.') || !String(input.group ?? '').startsWith('speech.group.')) throw Object.assign(new Error('join names a seat and a group path'), { status: 400 });
            current[target] = { ...(current[target] ?? {}), group: input.group };
          } else if (input.op === 'leave') {
            const { group: _left, ...kept } = current[target] ?? {};
            current[target] = kept;
          } else if (input.op === 'reset') {
            const { speed: _dropped, ...kept } = current[target] ?? {};
            current[target] = kept;
          } else {
            const seatName = target.startsWith('speech.seat.') ? target.slice('speech.seat.'.length) : null;
            const existing = speedAt(target, seatName ? await voiceSpeedOf(voiceOfSeat(seatName)) : null);
            const next = input.op === 'set' ? Number(input.value) : input.op === 'faster' ? existing * SPEECH.step : input.op === 'slower' ? existing / SPEECH.step : NaN;
            if (!(Number.isFinite(next) && next > 0)) throw Object.assign(new Error(`a speed must be a positive number; ${input.value ?? input.op} is not one`), { status: 400 });
            current[target] = { ...(current[target] ?? {}), speed: Math.round(next * 1e6) / 1e6 };
          }
          writeRows(current);
          const seatName = target.startsWith('speech.seat.') ? target.slice('speech.seat.'.length) : null;
          return reply(response, 200, { path: target, speed: speedAt(target, seatName ? await voiceSpeedOf(voiceOfSeat(seatName)) : null), group: current[target]?.group ?? null });
        }
        if (route === 'GET /v1/audio/voices') {
          const list = await currentRows();
          return reply(response, 200, { voices: list.filter(row => OFFERED.has(row.agents)).map(row => ({ id: row.id, name: row.label, engine: engineFor(row, settings).id, paid: false, default: row.agents === 'default', sex: sexOf(row) })) });
        }
        if (route === 'POST /v1/audio/volume') return reply(response, 200, playback.setVolume((await body(request)).volume ?? NaN));
        if (route === 'POST /v1/audio/hold') return reply(response, 200, playback.hold());
        if (route === 'POST /v1/audio/resume') return reply(response, 200, playback.resume());
        if (route === 'POST /v1/audio/stop') return reply(response, 200, playback.stop());
        if (route === 'POST /v1/audio/say') {
          const input = await body(request);
          const voice = await voiceOf(input);
          const speed = await voiceSpeed(input, voice);
          return reply(response, 200, await sayAloud(playback, (part, asked) => soundOf(part, asked, speed),
            words(input), voice, volumeOf(input.volume), input.while_listening === true, input));
        }
        if (route === 'POST /v1/audio/ready') {
          const input = await body(request);
          const line = words(input);
          const voice = await voiceOf(input);
          return reply(response, 200, makeReady(line, voice, await voiceSpeed(input, voice)));
        }
        if (route === 'POST /v1/audio/speech/stream') {
          const input = await body(request);
          const format = String(input.response_format || PLAYBACK.stream?.default_format || 'pcm').toLowerCase();
          const voice = await voiceOf(input);
          return await streamSpeech(response, words(input), voice, await voiceSpeed(input, voice), format);
        }
        if (route === 'POST /v1/audio/speech') {
          const input = await body(request);
          const format = String(input.response_format || 'wav').toLowerCase();
          if (input.stream === true || format === 'pcm') {
            const voice = await voiceOf(input);
            return await streamSpeech(response, words(input), voice, await voiceSpeed(input, voice), format);
          }
          if (format !== 'wav') throw Object.assign(new Error('only response_format wav or pcm is made'), { status: 400 });
          const voice = await voiceOf(input);
          const sound = await soundOf(words(input), voice, await voiceSpeed(input, voice));
          try {
            const data = readFileSync(sound.out);
            response.writeHead(200, {
              'Content-Type': 'audio/wav',
              'Content-Length': data.length,
              'X-Voice': sound.voice.id,
              'X-Playback-Backend': playback.backend,
            });
            return response.end(data);
          } finally { rmSync(sound.out, { force: true }); }
        }
        reply(response, 404, { error: 'not found' });
      } catch (error) {
        if (error instanceof SynthesisBeforePlayback) return reply(response, error.status, error.receipt);
        reply(response, error.status ?? 500, { error: String(error?.message ?? error), error_code: error.code });
      }
    });

    process.on('SIGTERM', () => { playback.close(); ready.forEach(throwAway); warm?.close(); server.close(() => process.exit(0)); });
    process.on('SIGINT', () => { playback.close(); ready.forEach(throwAway); warm?.close(); server.close(() => process.exit(0)); });

    server.listen(port, '127.0.0.1', () => currentRows().then(
      async () => {
        const warmed = Date.now();
        try {
          const voice = await voiceOf({});
          const sound = await makeSound('Ready.', voice, await voiceSpeed({}, voice));
          rmSync(sound.out, { force: true });
          console.log(`voice-local ready on 127.0.0.1:${port} (playback=${playback.backend}), default voice loaded in ${((Date.now() - warmed) / 1000).toFixed(1)} s`);
        } catch (error) {
          console.log(`voice-local ready on 127.0.0.1:${port} (playback=${playback.backend}); the default voice did not load: ${error.message}`);
        }
      },
      error => console.log(`voice-local on 127.0.0.1:${port}; ${error.message}`),
    ));
  });
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) startServer();
