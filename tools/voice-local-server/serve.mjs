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
//   GET  /v1/audio/playback       -> { backend, held, generation, output_latency_ms, hold_resume }
//   POST /v1/audio/speech         { input, voice?, response_format?: "wav"|"pcm", stream?: bool } -> audio/wav or audio/pcm
//   POST /v1/audio/speech/stream  { input, voice?, response_format?: "pcm"|"wav" } -> chunked non-blocking audio stream
//   POST /v1/audio/say            { input, voice? } -> plays via native CoreAudio (or configured backend), returns timing
//   POST /v1/audio/ready          { input, voice? } -> makes a line that will be said soon, so its `say` begins at once; answers at once
//   POST /v1/audio/volume         { volume: 0..1 } -> changes the line playing now; `say` takes { volume } for its own line
//   POST /v1/audio/hold           pauses active playback at the current frame/sentence (PR #40 V4.1) -> { held: true }
//   POST /v1/audio/resume         resumes held playback from where it paused (PR #40 V4.1) -> { held: false }
//   POST /v1/audio/stop           stops active playback, clears hold, and drops queued lines -> { stopped: true }
//
// Non-negotiable invariants
//   1. Voices are rows, never a list here: `--rows` prints a JSON array of { id, label, engine, speaker?, reference?,
//      reference_text?, lang_code?, speed?, agents }, and only rows whose `agents` is "default" or "offered" are spoken
//      or listed; exactly one row is "default" and speaks when a request names no voice. Adding a voice is adding a row;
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
//   8. Playback (PR #40 V4.1 + V8): native non-blocking CoreAudio / AVFoundation persistent daemon (`coreaudio_player.swift`)
//      or non-blocking PCM HTTP streaming (`/v1/audio/speech/stream`) by default — never hard-requires blocking `afplay`.
import { execFile, execFileSync, spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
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

// Native persistent CoreAudio / AVFoundation player daemon (do-work/coreaudio_player.swift).
function createCoreAudioBridge(cacheDir) {
  const sourcePath = path.join(HERE, PLAYBACK.coreaudio?.source ?? 'do-work/coreaudio_player.swift');
  let child = null;
  let nextId = 1;
  let outputLatencyMs = null;
  let outputRoute = null;
  const pending = new Map();

  function ensureBinary() {
    if (!existsSync(sourcePath)) {
      throw new Error(`CoreAudio player source missing at ${sourcePath}`);
    }
    const hash = createHash('sha256').update(readFileSync(sourcePath)).digest('hex').slice(0, 12);
    const binName = `${PLAYBACK.coreaudio?.cache_binary ?? 'coreaudio-player'}-${hash}`;
    const binPath = path.join(cacheDir, binName);
    if (!existsSync(binPath)) {
      mkdirSync(cacheDir, { recursive: true, mode: 0o700 });
      const tmp = `${binPath}.${process.pid}.tmp`;
      execFileSync('/usr/bin/swiftc', ['-O', sourcePath, '-o', tmp], { timeout: 60_000, stdio: 'pipe' });
      renameSync(tmp, binPath);
    }
    return binPath;
  }

  function ensureChild() {
    if (child && !child.killed && child.exitCode === null) return child;
    const binPath = ensureBinary();
    child = spawn(binPath, [], { stdio: ['pipe', 'pipe', 'ignore'] });
    const rl = readline.createInterface({ input: child.stdout });
    rl.on('line', line => {
      let msg;
      try { msg = JSON.parse(line); } catch { return; }
      if (typeof msg.output_latency_ms === 'number') outputLatencyMs = msg.output_latency_ms;
      if (msg.output_route && typeof msg.output_route === 'object') outputRoute = msg.output_route;
      if (msg.event === 'done' && pending.has(msg.id)) {
        const resolve = pending.get(msg.id);
        pending.delete(msg.id);
        resolve({ stopped: Boolean(msg.stopped), error: msg.error ?? null });
      }
    });
    child.on('exit', () => {
      child = null;
      for (const resolve of pending.values()) resolve({ stopped: true });
      pending.clear();
    });
    child.on('error', () => {
      child = null;
      for (const resolve of pending.values()) resolve({ stopped: true });
      pending.clear();
    });
    return child;
  }

  function send(cmd) {
    if (!child || child.killed || child.exitCode !== null || !child.stdin?.writable) return;
    child.stdin.write(`${JSON.stringify(cmd)}\n`);
  }

  return {
    play(file, isHeld, volume) {
      const proc = ensureChild();
      const id = nextId++;
      if (isHeld) send({ op: 'hold' });
      return new Promise(resolve => {
        pending.set(id, resolve);
        if (!proc.stdin?.writable) {
          pending.delete(id);
          return resolve({ stopped: true });
        }
        proc.stdin.write(`${JSON.stringify({ op: 'play', id, file, volume })}\n`);
      });
    },
    setVolume(volume) { send({ op: 'volume', volume }); },
    hold() { send({ op: 'hold' }); },
    resume() { send({ op: 'resume' }); },
    stop() { send({ op: 'stop' }); },
    close() {
      send({ op: 'quit' });
      child?.kill();
      child = null;
    },
    latencyMs() { return outputLatencyMs; },
    outputRoute() { return outputRoute; },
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
  let activeTimer = null;
  const holdWaiters = new Set();
  const bridge = backend === 'coreaudio' ? (coreAudio ?? createCoreAudioBridge(cacheDir)) : null;

  function wakeHoldWaiters() {
    for (const wake of holdWaiters) wake();
    holdWaiters.clear();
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

  async function playFile(file, seconds, mine) {
    await waitWhileHeld(mine);
    if (mine !== generation) return { stopped: true };
    if (backend === 'mute' || backend === 'stream') {
      return playSimulated(seconds, mine);
    }
    if (backend === 'coreaudio') {
      return bridge.play(file, held, volume);
    }
    return { stopped: true };
  }

  function setVolume(next) {
    volume = volumeOf(next);
    bridge?.setVolume(volume);
    return { volume };
  }

  function enqueue(workFn, lineVolume = 1) {
    const mine = generation;
    const turn = queue.then(() => {
      if (mine === generation) volume = lineVolume;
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
    return { stopped: true, generation, backend };
  }

  function status() {
    return {
      backend,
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
    enqueue,
    hold,
    resume,
    stop,
    setVolume,
    status,
    close,
    waitWhileHeld,
    get generation() { return generation; },
    get held() { return held; },
    get backend() { return backend; },
  };
}

let runtimeSettings = null;

function startServer() {
  // --place: a tool place record ({ place: { at } }) naming the installed tools tree that holds tools/generate-speech;
  // when the record names another tree, this server ends once idle so its keeper starts it on the new one.
  const placeFile = argument('--place');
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
            .filter(row => OFFERED.has(row?.agents) && engineFor(row, settings))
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
      if (!row) throw Object.assign(new Error(`no voice ${asked}; offered: ${list.map(item => item.id).join(', ')}`), { status: 400 });
      return { row, list };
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
        if (error) return reject(new Error(`the speed change failed: ${String(stderr).trim().split('\n').pop() || error.message}`));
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

    async function makeSound(text, asked) {
      const { row, list } = await pickVoice(asked);
      keepWarm = WARM.has(engineFor(row, settings)?.id);
      const out = path.join(SOUNDS, `line-${process.pid}-${++made}.wav`);
      const reference = row.reference && String(row.reference).startsWith('1f:') ? await referenceFromFiles(row.reference) : null;
      const voices = reference ? list.map(item => (item.id === row.id ? { ...item, reference } : item)) : list;
      const person = { chosen: row.id, voices, speed: null };
      const seat = seatOf(row.id)?.name ?? null;
      const speed = speedAt(seat ? seatPath(seat) : 'speech', Number(row.speed) || null);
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
    function makeReady(text, asked) {
      for (const part of sentences(text)) {
        const line = JSON.stringify([part, asked]);
        if (ready.has(line)) continue;
        ready.set(line, makeSound(part, asked));
        ready.get(line).catch(() => {});
        if (ready.size <= 8) continue;
        const [oldest, sound] = ready.entries().next().value;
        ready.delete(oldest);
        throwAway(sound);
      }
      return { ok: true };
    }
    function soundOf(part, asked) {
      const line = JSON.stringify([part, asked]);
      const sound = ready.get(line);
      ready.delete(line);
      return sound ? sound.catch(() => makeSound(part, asked)) : makeSound(part, asked);
    }

    function sayAloud(text, asked, volume) {
      return playback.enqueue(async mine => {
        if (mine !== playback.generation) return { stopped: true, backend: playback.backend };
        const started = Date.now();
        const parts = sentences(text);
        let first = null;
        let seconds = 0;
        let voice = null;
        let next = soundOf(parts[0], asked);
        for (let i = 0; i < parts.length && next; i += 1) {
          const sound = await next;
          next = i + 1 < parts.length && mine === playback.generation ? soundOf(parts[i + 1], asked) : null;
          next?.catch(() => {});
          try {
            if (mine !== playback.generation) break;
            first ??= (Date.now() - started) / 1000;
            voice ??= sound.voice;
            seconds += sound.seconds ?? 0;
            await playback.playFile(sound.out, sound.seconds, mine);
          } finally { rmSync(sound.out, { force: true }); }
        }
        if (next) throwAway(next);
        return {
          voice,
          seconds,
          sentences: parts.length,
          first_sound_after_seconds: first,
          stopped: mine !== playback.generation,
          backend: playback.backend,
          output_latency_ms: playback.status().output_latency_ms,
          output_route: playback.status().output_route,
        };
      }, volume);
    }

    // Stream synthesized audio in non-blocking chunks (`pcm` or `wav`) so callers (AVAudioEngine / mic engine)
    // can play directly in-process without any server-side blocking audio subprocess.
    async function streamSpeech(response, text, asked, format) {
      if (format !== 'pcm' && format !== 'wav') {
        throw Object.assign(new Error('only response_format pcm or wav is supported'), { status: 400 });
      }
      const sound = await makeSound(text, asked);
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
    if (placeFile) setInterval(() => {
      let now = startedAt;
      try { now = placeAt(); } catch { /* a record being rewritten */ }
      if (now !== startedAt && busy === 0) {
        console.log(`tool place moved to ${now}: ending`);
        playback.close();
        warm?.close();
        process.exit(0);
      }
    }, 60_000).unref();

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
      const text = String(input?.input ?? '').trim();
      if (!text) throw Object.assign(new Error('`input` holds no words'), { status: 400 });
      return text;
    };

    const server = http.createServer(async (request, response) => {
      busy += 1;
      response.on('close', () => { busy -= 1; });
      try {
        const route = `${request.method} ${request.url}`;
        if (route === 'GET /health') {
          return reply(response, 200, { status: 'ok', backend: playback.backend, held: playback.held, generation: playback.generation });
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
          return reply(response, 200, { voices: list.map(row => ({ id: row.id, name: row.label, engine: engineFor(row, settings).id, paid: false, default: row.agents === 'default', sex: sexOf(row) })) });
        }
        if (route === 'POST /v1/audio/volume') return reply(response, 200, playback.setVolume((await body(request)).volume ?? NaN));
        if (route === 'POST /v1/audio/hold') return reply(response, 200, playback.hold());
        if (route === 'POST /v1/audio/resume') return reply(response, 200, playback.resume());
        if (route === 'POST /v1/audio/stop') return reply(response, 200, playback.stop());
        if (route === 'POST /v1/audio/say') {
          const input = await body(request);
          return reply(response, 200, await sayAloud(words(input), input.voice || null, volumeOf(input.volume)));
        }
        if (route === 'POST /v1/audio/ready') {
          const input = await body(request);
          const line = words(input);
          await pickVoice(input.voice || null);
          return reply(response, 200, makeReady(line, input.voice || null));
        }
        if (route === 'POST /v1/audio/speech/stream') {
          const input = await body(request);
          const format = String(input.response_format || PLAYBACK.stream?.default_format || 'pcm').toLowerCase();
          return await streamSpeech(response, words(input), input.voice || null, format);
        }
        if (route === 'POST /v1/audio/speech') {
          const input = await body(request);
          const format = String(input.response_format || 'wav').toLowerCase();
          if (input.stream === true || format === 'pcm') {
            return await streamSpeech(response, words(input), input.voice || null, format);
          }
          if (format !== 'wav') throw Object.assign(new Error('only response_format wav or pcm is made'), { status: 400 });
          const sound = await makeSound(words(input), input.voice || null);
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
        reply(response, error.status ?? 500, { error: String(error?.message ?? error) });
      }
    });

    process.on('SIGTERM', () => { playback.close(); ready.forEach(throwAway); warm?.close(); server.close(() => process.exit(0)); });
    process.on('SIGINT', () => { playback.close(); ready.forEach(throwAway); warm?.close(); server.close(() => process.exit(0)); });

    server.listen(port, '127.0.0.1', () => currentRows().then(
      async () => {
        const warmed = Date.now();
        try {
          const sound = await makeSound('Ready.', null);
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
