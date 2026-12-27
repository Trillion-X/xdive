#!/usr/bin/env node
// Turns any recording into a piece: the silence cut off, the loudness set, and for a song a loop with no gap.
//
//   node ready-a-sound.mjs door.mp3 door.m4a   [--from 1.2] [--to 2.4] [--most 3] [--stereo]
//   node ready-a-sound.mjs tune.flac tune.m4a  --song [--from s] [--to s] [--beat 120] [--bar 4] [--no-beat] [--blend ms]
//
// Prints one line of JSON: { file, starts_ms, ms, beat?, loudness, peak }. Needs ffmpeg.
import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';

export const RATE = 44100;
/**
 * Loudest 400 ms, in LUFS, the highest peak between samples, in dB, and the bytes: for one channel and for two. A song lies under
 * everything else and is most of the download, so it gets fewer: against its recording every third of an octave stays within 1 dB.
 */
export const SOUND = { loud: -18, peak: -3, most: 3, rates: ['80k', '128k'] };
export const SONG = { loud: -20, peak: -3, least: 20, most: 60, rates: ['64k', '80k'] };

const db = (v) => 20 * Math.log10(Math.max(v, 1e-9));
const gainOf = (d) => 10 ** (d / 20);

export function decode(file, rate = RATE) {
  const bytes = execFileSync('ffmpeg', ['-v', 'error', '-nostdin', '-protocol_whitelist', 'file,pipe', '-i', resolve(file), '-vn', '-ac', '2', '-ar', String(rate), '-f', 'f32le', '-'], { maxBuffer: 1 << 30 });
  const all = new Float32Array(bytes.buffer, bytes.byteOffset, bytes.length >> 2);
  const left = new Float32Array(all.length >> 1);
  const right = new Float32Array(all.length >> 1);
  for (let i = 0; i < left.length; i += 1) { left[i] = all[2 * i]; right[i] = all[2 * i + 1]; }
  return [left, right];
}

/** A piece as its file holds it, one channel or two: what a player gets. */
export function played(file, rate = RATE) {
  const wide = Number(execFileSync('ffprobe', ['-v', 'error', '-protocol_whitelist', 'file,pipe', '-select_streams', 'a:0', '-show_entries', 'stream=channels', '-of', 'csv=p=0', resolve(file)]).toString().trim());
  const bytes = execFileSync('ffmpeg', ['-v', 'error', '-nostdin', '-protocol_whitelist', 'file,pipe', '-i', resolve(file), '-vn', '-ar', String(rate), '-f', 'f32le', '-'], { maxBuffer: 1 << 30 });
  const all = new Float32Array(bytes.buffer, bytes.byteOffset, bytes.length >> 2);
  return Array.from({ length: wide }, (_, c) => Float32Array.from({ length: all.length / wide }, (_, i) => all[i * wide + c]));
}

/** Two channels that say the same are one channel. */
const narrow = (channels) => (channels.length === 2 && channels[0].every((v, i) => Math.abs(v - channels[1][i]) < 0.003) ? [channels[0]] : channels);

// One second-order filter, from the usual audio-cookbook formulas.
function filter(x, b0, b1, b2, a1, a2) {
  const y = new Float32Array(x.length);
  let [x1, x2, y1, y2] = [0, 0, 0, 0];
  for (let i = 0; i < x.length; i += 1) {
    const v = b0 * x[i] + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2;
    [x2, x1, y2, y1] = [x1, x[i], y1, v];
    y[i] = v;
  }
  return y;
}

function highpass(x, hz, q = Math.SQRT1_2, rate = RATE) {
  const w = 2 * Math.PI * hz / rate;
  const [c, a] = [Math.cos(w), Math.sin(w) / (2 * q)];
  const n = 1 + a;
  return filter(x, (1 + c) / 2 / n, -(1 + c) / n, (1 + c) / 2 / n, -2 * c / n, (1 - a) / n);
}

// The two filters of the loudness standard (BS.1770), worked out for any rate.
function weigh(x, rate = RATE) {
  const K = Math.tan(Math.PI * 1681.974450955533 / rate);
  const q = 0.7071752369554196;
  const vh = 10 ** (3.999843853973347 / 20);
  const vb = vh ** 0.4996667741545416;
  const n = 1 + K / q + K * K;
  const shelf = filter(x, (vh + vb * K / q + K * K) / n, 2 * (K * K - vh) / n, (vh - vb * K / q + K * K) / n, 2 * (K * K - 1) / n, (1 - K / q + K * K) / n);
  const L = Math.tan(Math.PI * 38.13547087602444 / rate);
  const r = 0.5003270373238773;
  const m = 1 + L / r + L * L;
  return filter(shelf, 1, -2, 1, 2 * (L * L - 1) / m, (1 - L / r + L * L) / m);
}

/** The loudest 400 ms of a sound, in LUFS. A sound shorter than that is heard with the silence after it. */
export function loudness(channels, rate = RATE) {
  const heard = channels.map((c) => weigh(c, rate));
  const window = Math.round(0.4 * rate);
  const power = new Float64Array(heard[0].length);
  for (const c of heard) for (let i = 0; i < c.length; i += 1) power[i] += c[i] * c[i];
  let [sum, most] = [0, 0];
  for (let i = 0; i < power.length; i += 1) {
    sum += power[i];
    if (i >= window) sum -= power[i - window];
    if (sum > most) most = sum;
  }
  return -0.691 + 10 * Math.log10(Math.max(most / window, 1e-12));
}

// Four points between every two samples, to see the peaks a player will really make.
const PHASES = [1, 2, 3].map((p) => {
  const taps = [];
  for (let k = -11; k <= 12; k += 1) {
    const t = k - p / 4;
    taps.push([k, Math.sin(Math.PI * t) / (Math.PI * t) * (0.5 + 0.5 * Math.cos(Math.PI * t / 12.5))]);
  }
  return taps;
});

function between(x, i) {
  let most = Math.abs(x[i]);
  for (const taps of PHASES) {
    let v = 0;
    for (const [k, w] of taps) v += (x[i + k] ?? 0) * w;
    most = Math.max(most, Math.abs(v));
  }
  return most;
}

export function truePeak(channels) {
  let most = 0;
  for (const c of channels) {
    for (let i = 0; i < c.length; i += 1) {
      if (Math.abs(c[i]) > most * 0.5) most = Math.max(most, between(c, i));
    }
  }
  return db(most);
}

/** Holds peaks under a ceiling, looking 3 ms ahead and letting go slowly. */
function limit(channels, ceiling) {
  const top = gainOf(ceiling);
  const n = channels[0].length;
  const need = new Float32Array(n).fill(1);
  for (const c of channels) {
    for (let i = 0; i < n; i += 1) {
      if (Math.abs(c[i]) < top * 0.6) continue;
      const v = between(c, i);
      if (v > top) need[i] = Math.min(need[i], top / v);
    }
  }
  const ahead = Math.round(0.003 * RATE);
  const free = Math.exp(-1 / (0.06 * RATE));
  let g = 1;
  const hold = new Float32Array(n);
  for (let i = 0; i < n; i += 1) {
    let low = 1;
    for (let k = i; k < Math.min(n, i + ahead); k += 1) if (need[k] < low) low = need[k];
    g = low < g ? low : low + (g - low) * free;
    hold[i] = g;
  }
  // Smoothed, so the turning down makes no click of its own.
  let sum = 0;
  const smooth = Math.round(0.001 * RATE);
  for (let i = 0; i < n; i += 1) {
    sum += hold[i] - (i >= smooth ? hold[i - smooth] : 0);
    const k = Math.min(sum / Math.min(i + 1, smooth), need[i]);
    for (const c of channels) c[i] *= k;
  }
}

const scale = (channels, d) => { const g = gainOf(d); for (const c of channels) for (let i = 0; i < c.length; i += 1) c[i] *= g; };

/** Sets the loudness. Sharp clicks can't get there under the peak rule: they are limited a little, never crushed. */
export function level(channels, { loud, peak }, squeeze = 5) {
  scale(channels, -1 - truePeak(channels));
  let want = loud - loudness(channels);
  const room = peak - 0.1 - truePeak(channels);
  want = Math.min(want, room + squeeze);
  scale(channels, want);
  if (want > room) limit(channels, peak - 0.3);
  const spare = peak - 0.05 - truePeak(channels);
  // Limiting can leave a click lower than it may be: give that back, without passing the loudness.
  if (spare < 0) scale(channels, spare);
  else if (want > room) scale(channels, Math.min(spare, Math.max(0, loud - loudness(channels))));
}

/** The loudest sample in each step of `step` samples, over all channels, in dB. */
function outline(channels, step) {
  const out = new Float32Array(Math.ceil(channels[0].length / step));
  for (const c of channels) for (let i = 0; i < c.length; i += 1) out[(i / step) | 0] = Math.max(out[(i / step) | 0], Math.abs(c[i]));
  return out.map(db);
}

/** `count` samples from `from`; what lies outside the recording is silence. */
const part = (channels, from, count) => channels.map((c) => {
  const out = new Float32Array(count);
  const a = Math.max(0, from);
  const b = Math.min(c.length, from + count);
  if (b > a) out.set(c.subarray(a, b), a - from);
  return out;
});

function fade(channels, from, count, shape) {
  for (const c of channels) for (let i = 0; i < count && from + i < c.length; i += 1) c[from + i] *= shape((i + 0.5) / count);
}

export function cutSound(recording, { from, to, most = SOUND.most, stereo = false } = {}) {
  let channels = stereo ? recording : [recording[0].map((v, i) => (v + recording[1][i]) / 2)];
  if (from !== undefined || to !== undefined) {
    const a = Math.round((from ?? 0) * RATE);
    channels = part(channels, a, Math.round((to ?? channels[0].length / RATE) * RATE) - a);
  }
  channels = channels.map((c) => highpass(c, 35));
  const step = Math.round(0.002 * RATE);
  const out = outline(channels, step);
  const top = out.reduce((a, b) => Math.max(a, b), -200);
  if (top < -70) throw new Error('there is only silence in this recording');
  const hit = out.findIndex((v) => v > top - 20);
  // A long faint run-up is not the sound: keep half a second of it at most.
  const first = Math.max(out.findIndex((v) => v > top - 36), hit - Math.round(0.5 * RATE / step));
  // What is as quiet as the quietest twentieth of the recording is its room, not the sound.
  const floor = [...out].sort((a, b) => a - b)[Math.floor(out.length / 20)];
  const quiet = Math.max(top - 48, Math.min(floor + 8, top - 30));
  let last = out.length - 1;
  while (last > first && out[last] < quiet) last -= 1;
  const lead = Math.round(0.01 * RATE);
  const start = first * step - lead;
  const whole = (last + 1) * step + Math.round(0.02 * RATE) - start;
  const count = Math.min(whole, Math.round(most * RATE));
  const cut = part(channels, start, count);
  fade(cut, 0, Math.round(0.008 * RATE), (t) => t);
  // A soft end: longer when the sound is stopped while still going.
  const soft = whole > count ? Math.min(0.6 * RATE, count * 0.25) : Math.min(0.06 * RATE, count * 0.2);
  fade(cut, count - Math.round(soft), Math.round(soft), (t) => Math.cos(t * Math.PI / 2) ** 2);
  return { channels: narrow(cut), starts_ms: Math.round((lead + (hit - first) * step) / RATE * 1000) };
}

// ---- songs ----

const HOP = 441; // 10 ms

/** How much new sound begins in each 10 ms, listened to in three ranges. */
function beginnings(mono) {
  const low = (x, hz) => { const w = 2 * Math.PI * hz / RATE; const a = Math.sin(w) / Math.SQRT2; const c = Math.cos(w); const n = 1 + a; return filter(x, (1 - c) / 2 / n, (1 - c) / n, (1 - c) / 2 / n, -2 * c / n, (1 - a) / n); };
  const bands = [low(mono, 180), highpass(low(mono, 2000), 180), highpass(mono, 2000)];
  const energy = bands.map((b) => {
    const out = new Float32Array(Math.floor(b.length / HOP));
    for (let f = 0; f < out.length; f += 1) {
      let s = 0;
      for (let i = f * HOP; i < (f + 1) * HOP; i += 1) s += b[i] * b[i];
      out[f] = Math.log(1e-6 + s / HOP);
    }
    return out;
  });
  const rise = new Float32Array(energy[0].length);
  for (const e of energy) for (let f = 1; f < e.length; f += 1) rise[f] += Math.max(0, e[f] - e[f - 1]);
  return { rise, energy };
}

/** Beats a minute, from how the beginnings repeat. `sure` is near 0 for rain and near 1 for a drum machine. */
export function tempo(rise) {
  const mean = rise.reduce((a, b) => a + b, 0) / rise.length;
  const x = rise.map((v) => v - mean);
  const at = (lag) => {
    const [a, part] = [Math.floor(lag), lag % 1];
    let s = 0;
    for (let i = a + 1; i < x.length; i += 1) s += x[i] * (x[i - a] * (1 - part) + x[i - a - 1] * part);
    return s / (x.length - a - 1);
  };
  const base = at(0) || 1;
  let best = { bpm: 0, score: -Infinity, sure: 0 };
  for (let bpm = 64; bpm <= 184; bpm += 0.25) {
    const lag = 6000 / bpm;
    const r = [1, 2, 4].map((n) => at(lag * n) / base);
    // Middling speeds are the likely ones: it settles whether this is 60 or 120.
    const score = (r[0] + r[1] + r[2]) * Math.exp(-0.5 * (Math.log2(bpm / 112) / 0.9) ** 2);
    if (score > best.score) best = { bpm, score, sure: Math.max(0, (r[0] + r[1] + r[2]) / 3) };
  }
  return best;
}

/** How unlike two stretches of 10 ms slices are. */
function unlike(energy, a, b, count) {
  let [sum, n] = [0, 0];
  for (const e of energy) {
    for (let i = 0; i < count; i += 1) {
      if (a + i < 0 || b + i < 0 || a + i >= e.length || b + i >= e.length) continue;
      sum += Math.abs(e[a + i] - e[b + i]);
      n += 1;
    }
  }
  return n ? sum / n : 9;
}

/** Whole bars, 20 to 60 seconds of them, where the end sounds most like it runs into the beginning. */
function findBars(mono, { beat, bar }) {
  const { rise, energy } = beginnings(mono);
  const found = beat ? { bpm: beat, sure: 1 } : tempo(rise);
  if (found.sure < 0.06) return null;
  const beatFrames = 6000 / found.bpm;
  const barFrames = beatFrames * bar;
  const pull = (f) => Math.max(rise[f - 1] ?? 0, rise[f] ?? 0, rise[f + 1] ?? 0);
  // Where the first beat falls, then which of the beats is the "one".
  let phase = 0;
  let most = -1;
  for (let p = 0; p < beatFrames; p += 1) {
    let s = 0;
    for (let f = p; f < rise.length; f += beatFrames) s += pull(Math.round(f));
    if (s > most) [phase, most] = [p, s];
  }
  let one = 0;
  most = -1;
  for (let k = 0; k < bar; k += 1) {
    let s = 0;
    for (let f = phase + k * beatFrames; f < rise.length; f += barFrames) s += energy[0][Math.round(f)] ? Math.exp(energy[0][Math.round(f)]) * pull(Math.round(f)) : 0;
    if (s > most) [one, most] = [k, s];
  }
  let zero = phase + one * beatFrames;
  if (zero - barFrames > -3) zero -= barFrames;
  const seconds = barFrames / 100;
  const total = rise.length / 100;
  let best = null;
  for (let bars = Math.ceil(SONG.least / seconds); bars * seconds <= SONG.most; bars += 1) {
    for (let first = 0; zero / 100 + (first + bars) * seconds <= total + 0.05; first += 1) {
      const s = Math.round(zero + first * barFrames);
      const e = Math.round(zero + (first + bars) * barFrames);
      const span = Math.round(barFrames);
      // Liked: the same music after both ends, groups of four bars, about half a minute, not the fading very end.
      const score = unlike(energy, s, e, span) + unlike(energy, s - span, e - span, span)
        + (bars % 8 === 0 ? 0 : bars % 4 === 0 ? 0.08 : bars % 2 === 0 ? 0.3 : 0.5)
        + Math.abs(bars * seconds - 34) / 120 + (e >= rise.length - 50 ? 0.25 : 0) + (s < 0 ? 1 : 0);
      if (!best || score < best.score) best = { score, from: s / 100, to: s / 100 + bars * seconds, beats: bars * bar };
    }
  }
  return best;
}

// Where a loop with no beat may begin: the wave is near nothing there, and it is quiet around. Packing starts from silence, so
// a loop that begins in the middle of a loud wave ticks once a round.
function calmest(channels) {
  const count = channels[0].length;
  const near = Math.min(1024, count >> 1);
  const at = (i) => (i + count) % count;
  const strength = (i) => channels.reduce((sum, c) => sum + c[at(i)] ** 2, 0);
  let [energy, least, calm] = [0, Infinity, 0];
  for (let i = -near; i < near; i += 1) energy += strength(i);
  for (let i = 0; i < count; i += 1) {
    let edge = 0;
    for (const c of channels) edge = Math.max(edge, 4 * Math.abs(c[i]) + 40 * Math.abs(c[i] - c[at(i - 1)]));
    const loud = Math.sqrt(Math.max(energy, 0) / (2 * near)) + edge;
    if (loud < least) [least, calm] = [loud, i];
    energy += strength(i + near) - strength(i - near);
  }
  return calm;
}

export function cutSong(recording, { from, to, beat, bar = 4, noBeat = false, blend } = {}) {
  let channels = recording.map((c) => highpass(c, 25));
  const mono = channels[0].map((v, i) => (v + channels[1][i]) / 2);
  const length = mono.length / RATE;
  let beats = null;
  if (from === undefined && to === undefined && !noBeat) {
    const bars = findBars(mono, { beat, bar });
    if (bars) [from, to, beats] = [bars.from, bars.to, bars.beats];
    // Join just before the beat, not on its attack: packing is least exact at the two ends of a file.
    if (bars && from >= 0.06) [from, to] = [from - 0.03, to - 0.03];
  } else if (beat && !noBeat) {
    beats = Math.round(((to ?? length) - (from ?? 0)) * beat / 60);
    to = (from ?? 0) + beats * 60 / beat;
  }
  // A sound of a place has no bars: take the steadiest stretch from the middle.
  from ??= length > 40 ? Math.min(5, length - 36) : 0;
  to ??= Math.min(length, from + 34);
  let start = Math.round(from * RATE);
  // A whole number of 10 ms, so the row's ms is the loop to the sample: a player that loops on it makes no click.
  const tenth = RATE / 100;
  const count = Math.min(Math.round((Math.round(to * RATE) - start) / tenth) * tenth, Math.round(SONG.most * RATE));
  // A beat hides a short blend; water and wind need a long one.
  const n = Math.round((blend ?? (beats ? 25 : 2000)) / 1000 * RATE);
  const loop = part(channels, start, count);
  // The join: the end turns into what came just before the beginning, so the next sample is the first one.
  // With nothing before it, the beginning comes out of what followed the end instead.
  const before = start >= n;
  if (!before && start + count + n > mono.length) throw new Error('too short to blend into a loop: give --from at least the blend length');
  const other = part(channels, before ? start - n : start + count, n);
  const equal = !beats; // unrelated noise keeps its strength with equal power, matching music with a straight line
  for (let c = 0; c < 2; c += 1) {
    for (let i = 0; i < n; i += 1) {
      const t = (i + 0.5) / n;
      const [a, b] = equal ? [Math.cos(t * Math.PI / 2), Math.sin(t * Math.PI / 2)] : [1 - t, t];
      if (before) loop[c][count - n + i] = loop[c][count - n + i] * a + other[c][i] * b;
      else loop[c][i] = other[c][i] * a + loop[c][i] * b;
    }
  }
  const calm = beats ? 0 : calmest(loop);
  if (calm) for (const c of loop) c.set([...c.subarray(calm), ...c.subarray(0, calm)]);
  return { channels: narrow(loop), beat: beats ? Math.round(beats * 60 / (count / RATE) * 100) / 100 : undefined };
}

// ---- writing ----

export function writeWav(file, channels) {
  const [n, wide] = [channels[0].length, channels.length];
  const bytes = Buffer.alloc(44 + n * wide * 2);
  bytes.write('RIFF', 0);
  bytes.writeUInt32LE(36 + n * wide * 2, 4);
  bytes.write('WAVEfmt ', 8);
  bytes.writeUInt32LE(16, 16);
  bytes.writeUInt16LE(1, 20);
  bytes.writeUInt16LE(wide, 22);
  bytes.writeUInt32LE(RATE, 24);
  bytes.writeUInt32LE(RATE * wide * 2, 28);
  bytes.writeUInt16LE(wide * 2, 32);
  bytes.writeUInt16LE(16, 34);
  bytes.write('data', 36);
  bytes.writeUInt32LE(n * wide * 2, 40);
  let at = 44;
  for (let i = 0; i < n; i += 1) {
    for (const c of channels) { bytes.writeInt16LE(Math.max(-32768, Math.min(32767, Math.round(c[i] * 32767))), at); at += 2; }
  }
  writeFileSync(file, bytes);
}

// Apple's encoder, where there is one, leaves peaks nearly where they were, so a click is not turned down for it.
let codec;
const encoder = () => (codec ??= execFileSync('ffmpeg', ['-v', 'error', '-encoders']).toString().includes(' aac_at ') ? 'aac_at' : 'aac');

function pack(file, channels, rate) {
  const [n, wide] = [channels[0].length, channels.length];
  const all = new Float32Array(n * wide);
  for (let i = 0; i < n; i += 1) for (let c = 0; c < wide; c += 1) all[i * wide + c] = channels[c][i];
  // Through a file: fed through a pipe, ffmpeg was once left waiting for ever for the end of it.
  const folder = mkdtempSync(join(tmpdir(), 'ready-a-sound-'));
  try {
    const raw = join(folder, 'in.f32');
    writeFileSync(raw, Buffer.from(all.buffer));
    execFileSync('ffmpeg', ['-v', 'error', '-nostdin', '-y', '-f', 'f32le', '-ar', String(RATE), '-ac', String(wide), '-i', raw, '-c:a', encoder(), '-b:a', rate, '-map_metadata', '-1', '-fflags', '+bitexact', '-flags:a', '+bitexact', '-movflags', '+faststart', resolve(file)]);
  } finally { rmSync(folder, { recursive: true, force: true }); }
}

/** Writes M4A, and listens to what came back: packing can push a peak up, or shave one and leave a click quieter. */
export function writeM4a(file, channels, { loud, peak, rates }) {
  let best;
  let last;
  // More bytes only for a sound the usual rate can't hold: a few hard clicks.
  for (const rate of [rates[channels.length - 1], '192k']) {
    let gain = 0;
    for (let go = 0; go < 5; go += 1) {
      const g = gainOf(gain);
      pack(file, channels.map((c) => c.map((v) => v * g)), rate);
      const back = played(file).map((c) => c.subarray(0, channels[0].length));
      const [top, now] = [truePeak(back), loudness(back)];
      last = { gain, rate, back, now, top };
      if (top <= peak && (!best || now > best.now)) best = last;
      const step = top > peak ? peak - top - 0.2 : Math.min(peak - top - 0.2, loud - now);
      if (top <= peak && step < 0.3) break;
      gain += step;
    }
    // Loud enough, or as loud as its peak allows.
    if (best && (best.now >= loud - 0.8 || best.top >= peak - 0.8)) break;
  }
  best ??= last;
  const g = gainOf(best.gain);
  if (best !== last) pack(file, channels.map((c) => c.map((v) => v * g)), best.rate);
  return best.back;
}

export function readySound(input, output, options = {}) {
  const recording = decode(input);
  const round = (v) => Math.round(v * 10) / 10;
  const made = options.song ? cutSong(recording, options) : cutSound(recording, options);
  const rule = options.song ? SONG : SOUND;
  // A fire or a record's crackle is all sharp points: a loop may be squeezed more, or it plays too soft to hear.
  level(made.channels, rule, options.song ? 8 : undefined);
  const back = writeM4a(output, made.channels, rule);
  return { file: output, starts_ms: made.starts_ms ?? 0, ms: Math.round(made.channels[0].length / RATE * 1000), ...(made.beat && { beat: made.beat }), loudness: round(loudness(back)), peak: round(truePeak(back)) };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const numbers = ['from', 'to', 'most', 'beat', 'bar', 'blend'];
  const { values, positionals } = parseArgs({ allowPositionals: true, options: { ...Object.fromEntries(numbers.map((n) => [n, { type: 'string' }])), stereo: { type: 'boolean' }, song: { type: 'boolean' }, 'no-beat': { type: 'boolean' } } });
  const [input, output] = positionals;
  if (!input || !output || !output.endsWith('.m4a')) {
    console.error('use: node ready-a-sound.mjs <recording> <out.m4a> [--song]');
    process.exit(2);
  }
  statSync(input);
  const options = { ...values, noBeat: values['no-beat'] };
  for (const n of numbers) if (values[n] !== undefined) options[n] = Number(values[n]);
  console.log(JSON.stringify(readySound(input, output, options)));
}
