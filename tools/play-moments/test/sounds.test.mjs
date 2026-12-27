// Every sound and song a row names is there, is ours to pass on, and is cut and levelled as agreed.
// node --test test/sounds.test.mjs
import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { madeBy } from '../do-work/made-by.mjs';
import { RATE, SONG, SOUND, cutSong, loudness, played, readySound, truePeak, writeWav } from '../do-work/ready-a-sound.mjs';

const tool = dirname(dirname(fileURLToPath(import.meta.url)));
const rows = (kind) => Object.entries(JSON.parse(readFileSync(join(tool, `read-data/pieces/${kind}.json`), 'utf8')).rows);
const often = ['pop', 'coin-drop', 'footstep', 'knock', 'clap', 'domino', 'typewriter', 'bubble-pop', 'tick'];
const long = ['applause', 'crowd-cheer', 'stadium-roar', 'plane-pass', 'rocket'];

/** What a player gets from a take, and how long the row says it is. */
function heard(take) {
  assert.match(take.file, /\.m4a$/);
  const count = Math.round(take.ms / 1000 * RATE);
  const decoded = played(join(tool, take.file));
  // The packing may leave up to two of its own blocks of nothing after the end: players of a loop stop at the row's ms.
  assert.ok(decoded[0].length >= count - 45 && decoded[0].length < count + 0.05 * RATE, `${take.file}: ${decoded[0].length} samples, the row says ${count}`);
  return decoded.map((c) => c.subarray(0, count));
}

function licence(name, row) {
  assert.ok(row.made_by, `${name}: made_by`);
  assert.equal(row.may_ship, true, name);
  assert.equal(row.may_pass_on, true, name);
  // Ours: the row names the script that makes it, so anybody can make it again.
  if (row.licence === 'own work') { for (const { from } of [row, ...row.takes]) assert.ok(existsSync(join(tool, from)), `${name}: ${from}`); return; }
  // US government recordings and the like are public domain, not CC0: only Wikimedia Commons pages say so here.
  if (row.licence === 'public-domain') assert.ok(row.takes.every((take) => take.from.startsWith('https://commons.wikimedia.org/')), `${name}: public domain from where`);
  else assert.equal(row.licence, 'CC0-1.0', name);
  assert.match(row.from, /^https:\/\//, `${name}: from`);
  for (const take of row.takes) {
    assert.match(take.from, /^https:\/\/(freesound\.org\/people\/[^/]+\/sounds\/\d+\/|kenney\.nl\/assets\/|opengameart\.org\/content\/|commons\.wikimedia\.org\/wiki\/File:)/, `${name}: where ${take.file} came from`);
    assert.ok(take.made_by, `${name}: who made ${take.file}`);
  }
}

test('every sound', async (t) => {
  for (const [name, row] of rows('sounds')) {
    await t.test(name, () => {
      assert.ok(row.takes?.length >= (often.includes(name) ? 3 : 1), `${name}: takes`);
      assert.ok(row.takes.length <= (often.includes(name) ? 6 : 3), `${name}: takes`);
      licence(name, row);
      for (const take of row.takes) {
        const channels = heard(take);
        assert.ok(take.ms <= (long.includes(name) ? 5000 : 3000) + 1, `${take.file}: ${take.ms} ms is too long`);
        assert.ok(take.starts_ms >= 0 && take.starts_ms < take.ms, `${take.file}: starts_ms`);
        const [loud, peak] = [loudness(channels), truePeak(channels)];
        assert.ok(peak <= SOUND.peak + 0.1, `${take.file}: peak ${peak.toFixed(1)}`);
        assert.ok(loud <= SOUND.loud + 0.5, `${take.file}: too loud, ${loud.toFixed(1)}`);
        // A sharp click can't be as loud as a voice without going over the peak: then it must sit at the peak.
        assert.ok(loud >= SOUND.loud - 1 || peak >= SOUND.peak - 1, `${take.file}: too quiet, ${loud.toFixed(1)} LUFS, peak ${peak.toFixed(1)}`);
        const level = (part) => Math.max(...part.map(Math.abs));
        assert.ok(level(channels[0].subarray(-64)) < 0.02, `${take.file}: ends with a click`);
        assert.ok(level(channels[0].subarray(0, 32)) < 0.05, `${take.file}: starts with a click`);
      }
    });
  }
});

/** How far the step over the join is from the steps around it: 1 is like any other step. */
function join_(c) {
  const step = (i) => Math.abs(c[(i + 1) % c.length] - c[i % c.length]);
  const near = [];
  for (let i = c.length - 2000; i < c.length + 2000; i += 1) if (i !== c.length - 1) near.push(step(i));
  near.sort((a, b) => a - b);
  return step(c.length - 1) / (near[Math.floor(near.length * 0.999)] + 0.002);
}

test('every song', async (t) => {
  for (const [name, row] of rows('songs')) {
    await t.test(name, () => {
      assert.equal(row.takes?.length, 1, name);
      licence(name, row);
      const [take] = row.takes;
      const channels = heard(take);
      // Whole tens of milliseconds are whole samples, so looping on the row's ms is exact.
      assert.equal(take.ms % 10, 0, `${name}: ms`);
      assert.ok(take.ms >= SONG.least * 1000 && take.ms <= SONG.most * 1000 + 1, `${name}: ${take.ms} ms`);
      const [loud, peak] = [loudness(channels), truePeak(channels)];
      assert.ok(peak <= SONG.peak + 0.2, `${name}: peak ${peak.toFixed(1)}`);
      assert.ok(Math.abs(loud - SONG.loud) <= 1.5 || (loud < SONG.loud && peak >= SONG.peak - 1.5), `${name}: ${loud.toFixed(1)} LUFS`);
      for (const c of channels) assert.ok(join_(c) <= 1.5, `${name}: the join jumps ${join_(c).toFixed(1)} times more than its neighbours`);
      if (row.beat) {
        const beats = take.ms / 1000 * row.beat / 60;
        assert.ok(Math.abs(beats - Math.round(beats)) < 0.02, `${name}: ${beats.toFixed(2)} beats is not a whole number`);
      }
    });
  }
});

test('no WAV is left among the pieces', () => {
  assert.deepEqual(readdirSync(join(tool, 'pieces'), { recursive: true }).filter((file) => /\.wav$/i.test(file)), []);
});

test('no piece lies about without a row', () => {
  for (const kind of ['sounds', 'songs']) {
    const named = new Set(rows(kind).flatMap(([, row]) => (row.takes ?? []).map((take) => take.file)));
    for (const file of readdirSync(join(tool, `pieces/${kind}`))) assert.ok(named.has(`pieces/${kind}/${file}`), `pieces/${kind}/${file}`);
  }
});

test('any recording becomes a piece', () => {
  const folder = mkdtempSync(join(tmpdir(), 'ready-a-sound-'));
  try {
    // Half a second of nothing, a hit that rings, and nothing again.
    const hit = Float32Array.from({ length: RATE * 2 }, (_, i) => (i < RATE / 2 ? 0 : 0.2 * Math.sin(i / 7) * Math.exp(-(i - RATE / 2) / 4000)));
    writeWav(join(folder, 'in.wav'), [hit, hit]);
    const piece = readySound(join(folder, 'in.wav'), join(folder, 'out.m4a'));
    // Both channels said the same, so the piece has one.
    assert.equal(played(piece.file).length, 1);
    assert.equal(piece.starts_ms, 10);
    assert.ok(piece.ms > 100 && piece.ms < 800, `${piece.ms}`);
    assert.ok(piece.peak <= -3 && piece.loudness <= -17.5);
    // A tune of clicks and notes at 120 beats a minute becomes a loop of whole beats.
    const tune = Float32Array.from({ length: RATE * 50 }, (_, i) => {
      const beat = i % (RATE / 2);
      return 0.3 * Math.sin(i * (Math.floor(i / RATE) % 2 ? 0.05 : 0.04)) * 0.3 + (beat < 2000 ? 0.5 * Math.sin(i / 3) * Math.exp(-beat / 400) : 0);
    });
    writeWav(join(folder, 'tune.wav'), [tune, tune]);
    const song = readySound(join(folder, 'tune.wav'), join(folder, 'tune.m4a'), { song: true });
    assert.ok(Math.abs(song.beat - 120) < 0.5, `beat ${song.beat}`);
    assert.ok(Math.abs((song.ms % 500) - 250) > 240, `${song.ms} ms is not whole beats`);
    assert.ok(song.ms >= 20000 && song.ms <= 60000);
  } finally { rmSync(folder, { recursive: true, force: true }); }
});

test('everybody who made something is thanked, by name and with where it came from', () => {
  const thanks = readFileSync(join(tool, 'pieces/made-by.txt'), 'utf8');
  assert.equal(thanks, madeBy(), 'node do-work/build.mjs data writes it anew');
  for (const kind of ['songs', 'sounds']) {
    for (const [name, row] of rows(kind)) {
      for (const take of row.takes) {
        if (take.from.startsWith('https://')) assert.ok(thanks.includes(`${take.made_by}: `) && thanks.includes(`  ${take.from}\n`), `${name}: ${take.file}`);
      }
    }
  }
});

test('a loop with no beat begins where it is quiet, and nothing of it is lost', () => {
  // Four seconds that swell and fade twice. Loud where the recording begins, near nothing after a second and after three.
  const wave = Float32Array.from({ length: 6 * RATE }, (_, i) => 0.6 * Math.sin(2 * Math.PI * 330 * i / RATE) * (0.52 + 0.48 * Math.cos(Math.PI * i / RATE)));
  const { channels: [loop] } = cutSong([wave, wave], { from: 0, to: 4, noBeat: true, blend: 1 });
  const loud = (from, to) => Math.sqrt(loop.subarray(from, to).reduce((sum, v) => sum + v * v, 0) / (to - from));
  const [edge, all] = [Math.max(loud(0, 2048), loud(loop.length - 2048, loop.length)), loud(0, loop.length)];
  assert.ok(edge < all / 5, `at the join ${edge.toFixed(3)}, all of it ${all.toFixed(3)}`);
  assert.ok(Math.abs(loop.length - 4 * RATE) < 0.1 * RATE, `${loop.length} samples`);
});
