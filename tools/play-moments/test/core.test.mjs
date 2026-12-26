// The core as a page sees it: WebAssembly through moments.mjs, compared with the same core built for this Mac.
//   node --test test/core.test.mjs
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { openCore } from '../do-work/moments.mjs';

const tool = fileURLToPath(new URL('..', import.meta.url));
const read = (path) => JSON.parse(readFileSync(join(tool, path), 'utf8'));
const sixteen = read('test/rows/sixteen.json').rows;
const data = read('built-stored-bytes/data.json');

test('a row is put right, and every problem says where it is', async () => {
  const core = await openCore();
  const { row, problems } = core.check({ words: 'A big rain.', do: [
    { play: 'picture:gold-coinn', with: { size: 7, forse: 'fall' } }, { text: 'hi', every: 10 }, { play: 'pop' }] });
  assert.equal(row.id, 'a-big-rain');
  assert.equal(row.do[0].with.size, 1);
  assert.deepEqual(row.how, { loud: 0.6, quiet: 'later', again: 'join', gather: 0, rest: 4000, most: { times: 60, per: 'hour' } });
  const at = Object.fromEntries(problems.map((problem) => [problem.at, problem.words]));
  assert.match(at['do 1, play'], /Did you mean “gold-coin”/);
  assert.match(at['do 1, with.size'], /7 is more than 1, so it is 1/);
  assert.match(at['do 1, with.forse'], /Did you mean “force”/);
  assert.match(at['do 2, every'], /250/);
  assert.match(at['do 3, play'], /here “sound:pop”/);
});

test('the sixteen rows have no problems and need what they should', async () => {
  const core = await openCore();
  const needs = {};
  for (const [id, row] of Object.entries(sixteen)) {
    const checked = core.check({ id, ...row });
    assert.deepEqual(checked.problems, [], id);
    needs[id] = checked.needs.join(' ');
  }
  assert.equal(needs['stick-it'], 'drop-sticker');
  assert.equal(needs['clip-card'], 'show-card');
  assert.equal(needs['cha-ching'], 'send-moment');
  assert.equal(needs['sea-pong'], 'play-together');
  assert.match(needs['crack-and-mend'], /take-over-screen/);
});

test('it has not grown a new hole: broken text is answered in words', async () => {
  const core = await openCore();
  assert.equal(core.call({ do: 'nobody' }).ok, false);
  assert.throws(() => core.step(99, 16), /no such stage/i);
  assert.equal(core.frame(99).length, 0);
});

/** An evening on one stage: every one of the sixteen rows, with events, a pointer and windows. The same list each time. */
function evening() {
  const calls = [{ do: 'data', data }, { do: 'open', wide: 1440, tall: 900, seed: 12, me: 'Me' }, { do: 'ground', stage: 1, boxes: [[200, 300, 500, 300], [800, 500, 400, 200]] }];
  const on = (more) => calls.push({ stage: 1, ...more });
  let id = 0;
  for (const [name, row] of Object.entries(sixteen)) {
    on({ do: 'start', row: { id: name, ...row }, event: { name: 'Juno', amount: 40, shown: '$40' }, people: ['Me', 'Sam'], facts: { unread: 9 }, blanks: name === 'clip-card' ? { clip: 'video:x', title: 'x' } : {} });
    for (let step = 0; step < 90; step += 1) {
      if (step % 20 === 7) on({ do: 'pointer', who: step % 40 === 7 ? 'Me' : 'Sam', at: [(step * 131) % 1440, (step * 77) % 900], down: step % 40 !== 7, keys: ['ArrowLeft'] });
      if (step % 30 === 11) for (const word of ['sale', 'work.done', 'work.step', 'notice']) on({ do: 'hear', event: { on: word, id: `e${id += 1}`, name: 'Pax', amount: 3 } });
      on({ do: 'step', ms: [16, 17, 8, 33][step % 4] });
    }
  }
  on({ do: 'keep' });
  on({ do: 'stop' });
  on({ do: 'step', ms: 100 });
  return calls;
}

function native(calls, ...more) {
  const target = process.env.CARGO_TARGET_DIR ?? join(tool, 'do-work/rust/target');
  const player = join(target, 'release/examples/play');
  // One that is older than its source would compare yesterday's core with today's.
  const source = join(tool, 'do-work/rust/src');
  const changed = Math.max(...readdirSync(source, { recursive: true }).map((file) => statSync(join(source, file)).mtimeMs));
  if (!existsSync(player) || statSync(player).mtimeMs < changed) execFileSync('cargo', ['build', '--release', '--example', 'play'], { cwd: join(tool, 'do-work/rust'), stdio: 'inherit' });
  const done = spawnSync(player, more, { input: calls.map((call) => JSON.stringify(call)).join('\n'), encoding: 'utf8', maxBuffer: 1 << 30 });
  assert.equal(done.status, 0, done.stderr);
  return done.stdout.trimEnd().split('\n');
}

test('the same evening is the same, byte for byte, on this Mac and in WebAssembly', async () => {
  const { instance } = await WebAssembly.instantiate(readFileSync(join(tool, 'built-stored-bytes/play_moments.wasm')), {});
  const door = instance.exports;
  const calls = evening();
  const here = native(calls);
  let things = 0;
  calls.forEach((call, at) => {
    const text = Buffer.from(JSON.stringify(call));
    const from = door.moments_alloc(text.length);
    new Uint8Array(door.memory.buffer).set(text, from);
    const answer = door.moments_call(from, text.length);
    door.moments_free(from, text.length);
    const memory = Buffer.from(door.memory.buffer);
    assert.equal(memory.subarray(answer, memory.indexOf(0, answer)).toString('utf8'), here[at * 2], `answer to call ${at}: ${JSON.stringify(call).slice(0, 200)}`);
    const count = door.moments_frame_count(1);
    const frame = [...new Uint32Array(door.memory.buffer, count ? door.moments_frame(1) : 0, count * 8)].map((bits) => bits.toString(16).padStart(8, '0')).join('');
    assert.equal(frame, here[at * 2 + 1] ?? '', `frame after call ${at}`);
    things += count;
  });
  assert.ok(things > 10_000, `only ${things} moving things were compared`);
});

test('a busy stage for half an hour does not grow', async () => {
  const core = await openCore();
  const stage = core.open({ wide: 1440, tall: 900, seed: 5, me: 'Me' });
  const pack = ['cha-ching', 'coin-pile', 'deadline-boss', 'house-rising', 'night-mode', 'crack-and-mend', 'first-arrival'];
  let bytes = 0;
  let said = 0;
  for (let second = 0; second < 1800; second += 1) {
    if (second % 5 === 0) {
      const id = pack[(second / 5) % pack.length];
      core.call({ do: 'start', stage, row: { id, ...sixteen[id] }, event: { name: `Someone ${second}`, amount: 20 + second % 30, shown: '$20' } });
    }
    for (const word of ['sale', 'work.done', 'work.step', 'notice']) said += core.hear(stage, { on: word, id: `${word}${second}`, name: 'Pax', amount: 1 }).out?.length ?? 0;
    if (second % 97 === 0) core.pointer(stage, { who: `Guest ${second}`, at: [second % 1440, 400], down: true });
    if (second % 600 === 599) core.stop(stage);
    for (let step = 0; step < 10; step += 1) said += core.step(stage, 100).out.length;
    if (second === 600) bytes = core.bytes;
  }
  assert.ok(said > 10_000);
  // The memory of a page grows in big pieces, so one more at the busiest second is no leak. What stays behind for good is
  // counted to the byte in do-work/rust/tests/memory.rs.
  assert.ok(core.bytes - bytes < 1 << 20, `${bytes} bytes after ten minutes, ${core.bytes} after half an hour`);
});

const crowd = (force, many) => ({ id: 'x', words: 'Many.', do: [{ play: 'picture:gold-coin', for: 'stay', with: { many, size: 0.02, force } }] });

test('how long a step takes, and how big the core is', async (t) => {
  const rain = (force) => [{ do: 'data', data }, { do: 'open', wide: 1440, tall: 900, seed: 5, me: 'Me' },
    { do: 'start', stage: 1, row: crowd(force, 400) },
    ...Array.from({ length: 600 }, () => ({ do: 'step', stage: 1, ms: 1000 / 60 }))];
  for (const force of ['pile', 'float', 'flock', 'bounce']) {
    const calls = rain(force);
    const [mac] = native(calls, 'time').map((line) => JSON.parse(line));
    const core = await openCore();
    const times = [];
    for (const call of calls) {
      const began = performance.now();
      assert.ok(core.call(call).ok);
      if (call.do === 'step') times.push(performance.now() - began);
    }
    times.sort((a, b) => a - b);
    const mean = times.reduce((sum, ms) => sum + ms, 0) / times.length;
    t.diagnostic(`400 × ${force}, a sixtieth of a second: Mac ${mac.mean} ms (99 in 100 under ${mac.p99}), WebAssembly ${mean.toFixed(3)} ms (99 in 100 under ${times[594].toFixed(3)}, longest ${times[599].toFixed(1)})`);
  }
  const size = statSync(join(tool, 'built-stored-bytes/play_moments.wasm')).size;
  t.diagnostic(`play_moments.wasm: ${size} bytes`);
  // 2.5 MB when it was first measured, nearly all of it Rapier. Half as much again would be news.
  assert.ok(size < 3_800_000);
});

test('200 things in a page: a step stays far inside a frame', async (t) => {
  const [{ serve }, playwright] = await Promise.all([import('./film.mjs'), import('playwright')]);
  const door = await serve();
  try {
    for (const browser of ['chromium', 'webkit']) {
      const app = await playwright[browser].launch();
      try {
        const page = await app.newPage();
        await page.goto(`${door.at}read-data/limits.json`);
        for (const force of ['pile', 'float', 'flock', 'bounce', 'fall']) {
          const { times, moved } = await page.evaluate(async ({ at, row }) => {
            const { openCore } = await import(`${at}do-work/moments.mjs`);
            const core = await openCore();
            // WebKit's clock has whole milliseconds. Forty stages with the same evening take the same step, and share the time.
            const stages = Array.from({ length: 40 }, () => core.open({ wide: 1440, tall: 900, seed: 5, me: 'Me' }));
            for (const stage of stages) core.start(stage, row);
            const times = [];
            let moved = 0;
            for (let step = 0; step < 600; step += 1) {
              const began = performance.now();
              for (const stage of stages) { core.step(stage, 1000 / 60); moved += core.frame(stage).length / 8; }
              times.push((performance.now() - began) / stages.length);
            }
            return { times, moved: moved / stages.length / 600 };
          }, { at: door.at, row: crowd(force, 200) });
          const mean = times.reduce((sum, ms) => sum + ms, 0) / times.length;
          times.sort((a, b) => a - b);
          t.diagnostic(`${browser}, 200 × ${force} (${moved.toFixed(0)} move at a time): ${mean.toFixed(3)} ms, 99 in 100 under ${times[594].toFixed(3)}, longest ${times[599].toFixed(3)}`);
          assert.ok(times[594] < 8, 'half a frame at the very most, however busy this Mac is');
        }
      } finally { await app.close(); }
    }
  } finally { door.close(); }
});
