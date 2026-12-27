// The player without a screen: motions, things, the stage with a core and parts of its own, and the page's sound.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

import { openCore } from '../do-work/moments.mjs';
import { openGrid, redShare } from '../show/guard.mjs';
import { at, calmed, EASES, outline, pieces, REST } from '../show/motion.mjs';
import { openPart, placeAt } from '../show/part.mjs';
import { openSound } from '../show/sound-in-a-page.mjs';
import { openStage, trial } from '../show/stage.mjs';
import { openThings, WHO } from '../show/things.mjs';

const read = (name) => JSON.parse(readFileSync(new URL(`../read-data/${name}.json`, import.meta.url))).rows;
const motions = read('motions');
const rows = Object.entries(motions);

// ---- A part of a video ----

test('a part of a video begins at its first handle, ends at its last, and goes round between them', () => {
  const once = { cut: [8000, 21000], long: 30 };
  assert.deepEqual([0, 5000, 13000, 60000].map((ms) => placeAt(ms, once)), [8, 13, 21, 21]);
  assert.equal(placeAt(14000, { ...once, round: true }), 9);
  assert.equal(placeAt(2000, { ...once, speed: 2 }), 12);
  assert.equal(placeAt(60000, { cut: [8000, null], long: 30 }), 30, 'with no end, the end of the file');
});

test('at the end of its part the picture stands still, on the last one', () => {
  const video = { duration: 30, currentTime: 21.03, paused: false, playbackRate: 1, seeking: false, addEventListener() {},
    pause() { this.paused = true; }, async play() { this.paused = false; } };
  const part = openPart({ with: { cut: [8000, 21000] }, for: 13000 }, { time: () => 0 });
  part.take(video);
  part.waits = false;
  part.follow(6000);
  assert.ok(!video.paused && Math.abs(video.currentTime - 14) < 0.01, `in the middle it plays, at ${video.currentTime}`);
  video.currentTime = 21.03;
  part.follow(13010);
  assert.ok(video.paused && Math.abs(video.currentTime - 21) < 0.01, `it stands at ${video.currentTime}`);
});

// ---- Motions ----

test('every motion is written the same way', () => {
  assert.ok(rows.length >= 84);
  for (const [name, row] of rows) {
    assert.ok(['come', 'go', 'do'].includes(row.for), name);
    assert.ok(['fade', 'colour', 'at-once'].includes(row.calm), `${name}: calm`);
    assert.equal(row.ms, row.steps.reduce((sum, step) => sum + step.ms, 0), `${name}: ms`);
    for (const step of row.steps) {
      assert.ok(step.ease === undefined || step.ease in EASES, `${name}: ease ${step.ease}`);
      for (const part of Object.keys(step)) assert.ok(part === 'ms' || part === 'ease' || part in REST, `${name}: ${part}`);
    }
  }
});

test('what comes or moves ends at rest, what goes ends gone', () => {
  for (const [name, row] of rows) {
    const end = at(row, row.ms + 1, { seed: 7 });
    if (row.for === 'go') {
      assert.ok(end.see === 0 || end.cut === 1, `${name} is still there`);
      continue;
    }
    for (const part of ['x', 'y', 'blur', 'light', 'cut']) assert.ok(Math.abs(end[part]) <= Math.abs(row.rests?.[part] ?? 0) + 1e-9, `${name}: ${part} ${end[part]}`);
    assert.ok(Math.abs(end.turn % 360) <= (row.rests?.turn ?? 0) + 1e-9, `${name}: turn ${end.turn}`);
    for (const part of ['wide', 'tall', 'see']) assert.equal(end[part], 1, `${name}: ${part}`);
  }
});

test('no motion jumps at its end, so nothing snaps into place', () => {
  for (const [name, row] of rows) {
    const [before, after] = [at(row, row.ms - 1, { seed: 3 }), at(row, row.ms, { seed: 3 })];
    for (const part of ['x', 'y', 'wide', 'tall', 'see']) assert.ok(Math.abs(before[part] - after[part]) < 0.06, `${name}: ${part} ${before[part]} → ${after[part]}`);
    // A whole turn more or less looks the same.
    assert.ok(Math.abs(((((before.turn - after.turn) % 360) + 540) % 360) - 180) < 3, `${name}: turn`);
  }
});

test('nothing flashes more than twice a second', () => {
  for (const [name, row] of rows) {
    const dims = [];
    let high = at(row, 0).see;
    let low = high;
    for (let ms = 0; ms <= row.ms; ms += 5) {
      const { see } = at(row, ms);
      if (see > high) high = see;
      if (high - see > 0.4) { dims.push(ms); high = see; low = see; }
      if (see - low > 0.4) high = see;
    }
    for (const t of dims) assert.ok(dims.filter((u) => u >= t && u < t + 1000).length <= 2, `${name}: ${dims}`);
  }
});

test('the same seed gives the same pose, another leaves a slapped thing crooked another way', () => {
  assert.deepEqual(at(motions.slap, 200, { seed: 4 }), at(motions.slap, 200, { seed: 4 }));
  const [a, b] = [at(motions.slap, 1e4, { seed: 4 }), at(motions.slap, 1e4, { seed: 5 })];
  assert.notEqual(a.turn, b.turn);
  assert.ok(Math.abs(a.turn) <= 10);
});

test('something that slides in starts off the nearest edge', () => {
  assert.ok(at(motions['slide-in'], 0, { away: [-3, 0] }).x <= -3);
  assert.ok(at(motions['slide-in'], 0, { away: [0, 2] }).y >= 2);
});

test('calm never moves anything', () => {
  for (const [name, row] of rows) {
    const calm = calmed(row);
    for (let ms = 0; ms <= calm.ms + 20; ms += 20) {
      const pose = at(calm, ms, { seed: 1 });
      for (const part of ['x', 'y', 'turn']) assert.equal(pose[part], 0, `${name}: ${part}`);
      assert.equal(pose.wide, 1);
      assert.equal(pose.tall, 1);
    }
    if (row.for === 'go') assert.equal(at(calm, calm.ms + 1).see, 0, `${name} leaves`);
  }
});

const area = (poly) => Math.abs(poly.reduce((sum, [x, y], i) => sum + x * poly[(i + 1) % poly.length][1] - poly[(i + 1) % poly.length][0] * y, 0)) / 2;

test('a thing that is just breaking is still the whole thing', () => {
  for (const shape of ['tear', 'shatter', 'burst', 'crumble']) {
    for (const seed of [1, 2, 3, 99]) {
      const bits = pieces(shape, 0.002, seed);
      const sum = bits.reduce((all, bit) => all + area(bit.poly), 0);
      assert.ok(Math.abs(sum - 1) < 0.01, `${shape} ${seed}: ${sum}`);
      for (const bit of bits) for (const [x, y] of bit.poly) assert.ok(x >= -1e-6 && x <= 1 + 1e-6 && y >= -1e-6 && y <= 1 + 1e-6, `${shape}: ${x},${y}`);
    }
    assert.ok(pieces(shape, 1, 5).every((bit) => bit.see < 0.05), `${shape} is gone at the end`);
  }
  assert.equal(pieces('tear', 0, 1), null);
});

test('every shape a motion names can be shown', () => {
  for (const [name, row] of rows) {
    if (!row.shape) continue;
    const shown = pieces(row.shape, 0.5, 1) ?? outline(row.shape, 0.5, 1) ?? (['mist', 'fold'].includes(row.shape) || null);
    assert.ok(shown, `${name}: ${row.shape}`);
  }
});

// ---- Things ----

const show = (piece, more = {}) => ({ c: 'show', piece, run: 1, kind: 'picture', name: 'star', at: [400, 300], size: [100, 100], ...more });

test('far things are under near ones, and a tap finds the front one', () => {
  const things = openThings({ motions });
  things.show(show(1, { taps: true, with: { depth: 0.5 } }), 0);
  things.show(show(2, { taps: true }), 0);
  things.show(show(3, { taps: true }), 0);
  assert.deepEqual(things.views(1000).list.map((one) => one.thing.piece), [2, 3, 1]);
  assert.equal(things.under(400, 300).piece, 1);
  things.clear(1);
  assert.equal(things.under(400, 300), null);
});

test('a thing that leaves is gone when its motion is over, one past the edge at once', () => {
  const things = openThings({ motions });
  things.show(show(1), 0);
  things.show(show(2), 0);
  things.leave({ piece: 1, leave: 'fade' }, 1000);
  things.leave({ piece: 2, leave: null }, 1000);
  assert.equal(things.views(1100).list.length, 1);
  assert.equal(things.views(1000 + motions.fade.ms).list.length, 0);
});

test('what leaves while it moves carries on its way', () => {
  const things = openThings({ motions });
  things.show(show(1, { moves: true, move: null }), 0);
  things.frame(Float32Array.of(1, 400, 300, 0, 0, 200, 1, 0));
  things.views(1000);
  things.leave({ piece: 1, leave: 'fade' }, 1000);
  things.views(1000);
  assert.equal(things.views(1200).list[0].thing.spot[1], 340);
});

test('nothing is busy once everything stands still', () => {
  const things = openThings({ motions });
  things.show(show(1, { move: 'drop' }), 0);
  assert.equal(things.views(100).active, true);
  things.views(5000);
  assert.equal(things.views(5016).active, false);
});

test('a style that moves by hand holds its poses', () => {
  const things = openThings({ motions, styles: { hand: { pose_hz: 10 } } });
  things.show(show(1, { move: 'drop', with: { style: 'hand' } }), 0);
  const seen = (now) => things.views(now).list[0].view.y;
  assert.equal(seen(101), seen(199));
  assert.notEqual(seen(199), seen(201));
});

// ---- The stage ----

function element(tag) {
  return {
    tag, style: {}, dataset: {}, children: [], parent: null, offsetWidth: 200, offsetHeight: 60, width: 0, height: 0,
    append(...all) { for (const child of all) { child.parent = this; this.children.push(child); } },
    remove() { this.parent?.children.splice(this.parent.children.indexOf(this), 1); this.parent = null; },
    cloneNode() { return element(tag); },
    querySelectorAll: () => [],
    getContext: () => new Proxy({}, { get: (of, key) => (key in of ? of[key] : () => ({})), set: (of, key, value) => ((of[key] = value), true) }),
  };
}

async function stageFor({ calm = false, pieces = () => null, more = {}, view = {}, painter, looks, late, clock = 'hand', core: given } = {}) {
  const document = { createElement: element, addEventListener() {}, removeEventListener() {}, defaultView: { devicePixelRatio: 1, ArrayBuffer, Blob, ...view } };
  const root = Object.assign(element('div'), { ownerDocument: document, clientWidth: 1000, clientHeight: 700 });
  const calls = [];
  const queue = [];
  const frames = [];
  const core = given ? { call: (call) => (calls.push(call), given.call(call)), frame: (stage) => given.frame(stage) } : {
    call(call) {
      calls.push(call);
      if (call.do === 'open') return { ok: true, stage: 1 };
      if (call.do === 'start') return { ok: true, run: 1, out: queue.splice(0) };
      if (call.do === 'stop') return { ok: true, out: [{ c: 'clear', run: 1 }, { c: 'ended', run: 1, why: 'stopped' }] };
      return { ok: true, out: queue.splice(0) };
    },
    frame: () => frames.shift() ?? new Float32Array(0),
  };
  let drawn = [];
  const said = [];
  const host = Object.fromEntries(['sound', 'hush', 'tap', 'taps', 'wants', 'rest', 'words', 'ended'].map((name) => [name, (what) => said.push([name, what])]));
  const parts = {
    painter: painter ?? (async () => ({ picture() {}, light() {}, size() {}, close() {}, draw: (list) => { drawn = list; } })),
    effects: async () => ({ size() {}, close() {}, draw() {}, wipe: () => 0 }),
    looks: looks ?? (async () => ({ make: () => ({ el: element('div'), lasts: 0, play() {}, change() {}, choose() {} }) })),
  };
  const data = { motions, styles: {}, sounds: { pop: { takes: [{ file: 'pop-1.wav', starts_ms: 12 }, { file: 'pop-2.wav', starts_ms: 20 }] } } };
  const stage = await openStage({ root, core, data: { ...data, ...more }, pieces, host, clock, calm, parts, late });
  const events = () => calls.filter((call) => call.do === 'hear').map((call) => call.event);
  const told = (name) => said.filter(([n]) => n === name).map(([, what]) => what);
  return { stage, core, queue, frames, calls, told, events, drawn: () => drawn, root };
}

test('shows what the core says, tells the host what takes clicks and what it needs, and rests', async () => {
  const { stage, queue, told, drawn } = await stageFor();
  queue.push(show(1, { taps: true, moves: true, ground: 'windows', move: 'drop' }));
  stage.start({});
  await stage.step(1000);
  assert.equal(drawn().length, 1);
  assert.deepEqual(told('taps').at(-1)[0].piece, 1);
  assert.deepEqual(told('wants').at(-1), { pointer: true, ground: true, keys: false });
  assert.equal(told('rest').length, 0);
  queue.push({ c: 'leave', piece: 1, leave: 'fade' }, { c: 'ended', run: 1, why: 'done' });
  await stage.step(100);
  await stage.step(2000);
  assert.equal(drawn().length, 0);
  assert.deepEqual(told('wants').at(-1), { pointer: false, ground: false, keys: false });
  assert.equal(told('rest').length, 1);
});

test('a thing that comes to rest between two drawings is drawn where it came to rest', async () => {
  const { stage, queue, frames, drawn } = await stageFor();
  queue.push(show(1, { moves: true, move: null }));
  stage.start({});
  // The core says it once more, in the step where it rests, and not after.
  frames.push(Float32Array.of(1, 100, 120, 0, 0, 0, 0, 0));
  await stage.step(100);
  assert.deepEqual([drawn()[0].x, drawn()[0].y], [100, 120]);
});

test('stop empties the screen before it has asked anyone, and hushes', async () => {
  const { stage, queue, told, drawn } = await stageFor();
  queue.push(show(1), { c: 'sound', piece: 2, run: 1, name: 'pop', kind: 'sound' });
  stage.start({});
  await stage.step(500);
  assert.equal(drawn().length, 1);
  stage.stop();
  assert.equal(drawn().length, 0);
  assert.deepEqual(told('hush'), [{ c: 'hush', piece: 2, run: 1 }]);
  assert.equal(stage.busy, false);
});

test('a sound goes to the host with its take, never the same one twice in a row', async () => {
  const { stage, queue, told } = await stageFor();
  queue.push({ c: 'sound', piece: 1, run: 1, name: 'pop' }, { c: 'sound', piece: 2, run: 1, name: 'pop' }, { c: 'sound', piece: 3, run: 1, name: 'pop' });
  stage.start({});
  const files = told('sound').map((sound) => sound.file);
  assert.equal(files.length, 3);
  assert.notEqual(files[0], files[1]);
  assert.notEqual(files[1], files[2]);
});

test('tap, hold and flick reach the core with the piece', async () => {
  const { stage, queue, events } = await stageFor();
  queue.push(show(5, { taps: true, thing: 'coin' }));
  stage.start({});
  await stage.step(1000);
  stage.pointer({ x: 400, y: 300, down: true });
  await stage.step(80);
  stage.pointer({ x: 400, y: 300, down: false });
  stage.pointer({ x: 400, y: 300, down: true });
  await stage.step(600);
  stage.pointer({ x: 400, y: 300, down: false });
  stage.pointer({ x: 400, y: 300, down: true });
  await stage.step(30);
  stage.pointer({ x: 460, y: 300, down: true });
  await stage.step(30);
  stage.pointer({ x: 560, y: 300, down: false });
  stage.pointer({ x: 900, y: 600, down: true });
  stage.pointer({ x: 900, y: 600, down: false });
  assert.deepEqual(events().map((e) => e.on), ['tap', 'hold', 'let-go', 'flick']);
  assert.deepEqual(events()[0], { on: 'tap', piece: 5, run: 1, thing: 'coin', name: 'me' });
  assert.ok(events()[2].held >= 600);
  assert.ok(events()[3].way[0] > 600 && events()[3].way[1] === 0, `${events()[3].way}`);
});

/** A browser's clock in the test's hand: `pass(ms)` lets time go by, with a frame for whoever asked for one. */
function browserClock() {
  let time = 1000;
  let nth = 0;
  const jobs = new Map();
  const later = (at, does) => (jobs.set(nth += 1, { at, does }), nth);
  const view = {
    performance: { now: () => time },
    requestAnimationFrame: (does) => later(Math.floor(time / 16) * 16 + 16, () => does(time)),
    setTimeout: (does, ms) => later(time + ms, does),
    cancelAnimationFrame: (id) => jobs.delete(id),
    clearTimeout: (id) => jobs.delete(id),
  };
  return { view, pass(ms) {
    const until = time + ms;
    for (;;) {
      const [id, job] = [...jobs].filter(([, one]) => one.at <= until).sort((a, b) => a[1].at - b[1].at)[0] ?? [];
      if (!job) break;
      jobs.delete(id);
      time = Math.max(time, job.at);
      job.does();
    }
    time = until;
  } };
}

/** A stage with the real core and a browser's clock, on which a balloon has hung still for a while. */
async function balloonHangs(ms, still = 5000) {
  const clock = browserClock();
  const made = await stageFor({ clock: 'screen', view: clock.view, core: await openCore() });
  made.stage.start({ id: 'still', words: 'It hangs there.', do: [{ play: 'picture:🎈', as: 'balloon', for: ms, move: 'appear', with: { place: [0.25, 0.5], size: 0.2 } }],
    while: [{ when: [{ on: 'tap', if: { thing: 'balloon' } }], do: [{ play: 'sound:pop' }] }] }, { key: 'still' });
  clock.pass(still);
  return { ...made, clock };
}

test('a tap on a thing that hung still for a while is a tap, not a hold', async () => {
  const { stage, clock, events } = await balloonHangs(20000);
  stage.pointer({ x: 250, y: 350, down: true });
  clock.pass(40);
  stage.pointer({ x: 250, y: 350, down: false });
  assert.deepEqual(events().map((e) => e.on), ['tap']);
  clock.pass(3000);
  stage.pointer({ x: 250, y: 350, down: true });
  clock.pass(700);
  stage.pointer({ x: 250, y: 350, down: false });
  assert.deepEqual(events().map((e) => e.on), ['tap', 'hold', 'let-go']);
  assert.ok(events()[2].held >= 680 && events()[2].held <= 720, `held ${events()[2].held}`);
});

test('a throw arrives however it was made, and a finger that slips is a tap', async () => {
  /** Where the hand is after this share of its way: slow, fast, slow. */
  const eased = (part) => part * part * (3 - 2 * part);
  const drag = async ({ far, steps, every, rest = 0, pushes = 0 }) => {
    const { stage, clock, events } = await balloonHangs(60000);
    stage.pointer({ x: 250, y: 350, down: true });
    for (let step = 1; step <= steps; step += 1) {
      clock.pass(every);
      // An app that sends the pointer too says where it is more than once.
      for (let push = 0; push <= pushes; push += 1) stage.pointer({ x: 250 + far * eased(step / steps), y: 350, down: true });
    }
    clock.pass(rest);
    stage.pointer({ x: 250 + far, y: 350, down: false });
    assert.equal(events().length, 1, JSON.stringify(events()));
    return events()[0];
  };
  const fast = await drag({ far: 300, steps: 11, every: 12 });
  assert.ok(fast.on === 'flick' && fast.way[0] > 1500 && fast.way[1] === 0, JSON.stringify(fast));
  const pushed = await drag({ far: 300, steps: 11, every: 12, pushes: 3 });
  assert.deepEqual([pushed.on, pushed.way], ['flick', fast.way], 'how often the app says it makes no difference');
  for (const slow of [{ far: 300, steps: 30, every: 16, rest: 300 }, { far: -60, steps: 20, every: 20 }]) {
    const { on, way } = await drag(slow);
    assert.deepEqual([on, way], ['flick', [600 * Math.sign(slow.far), 0]], 'dragged slowly, it goes that way too');
  }
  assert.equal((await drag({ far: 15, steps: 4, every: 30 })).on, 'tap');
});

test('a moment that starts while another one hangs still stays as long as it says', async () => {
  const { stage, clock, told } = await balloonHangs(60000, 30000);
  const over = () => told('ended').some((ended) => ended.key === 'short');
  stage.start({ id: 'short', words: 'Two seconds.', do: [{ play: 'picture:⭐', for: 2000, with: { place: [0.7, 0.5], size: 0.1 } }] }, { key: 'short' });
  clock.pass(1900);
  assert.equal(over(), false, 'it was over before its time');
  clock.pass(1200);
  assert.equal(over(), true);
});

test('what breaks the screen begins once the picture of the screen is here, and waits for it only so long', async () => {
  const clock = browserClock();
  const core = await openCore();
  let arrive;
  const { stage, drawn, told } = await stageFor({ clock: 'screen', view: clock.view, core, more: core.rows, pieces: () => new Promise((done) => { arrive = done; }) });
  const soon = () => new Promise((done) => setImmediate(done));
  const breaks = { id: 'breaks', words: 'It breaks.', do: [{ play: 'live:screen-still', as: 'glass', for: 1000, with: { size: 1, place: 'middle' } }, { play: 'sound:pop', at: 1000 }] };
  const heard = () => told('sound').length;

  // A busy Mac needs a second and a half for it.
  stage.start(breaks, { key: 'one', own: true });
  clock.pass(20);
  await soon();
  clock.pass(1500);
  assert.deepEqual([heard(), drawn().length], [0, 0]);
  arrive({ width: 1000, height: 700 });
  await soon();
  clock.pass(950);
  assert.deepEqual([heard(), drawn().length], [0, 1], 'it breaks a second after the picture came');
  clock.pass(100);
  assert.equal(heard(), 1);
  clock.pass(3000);

  // It never comes: the moment goes on without it.
  stage.start(breaks, { key: 'two', own: true });
  clock.pass(3300);
  assert.equal(heard(), 1);
  clock.pass(400);
  assert.equal(heard(), 2);
  clock.pass(8000);

  // Stopped while it waits: what starts next doesn't wait for it.
  stage.start(breaks, { key: 'three', own: true });
  clock.pass(200);
  stage.stop();
  stage.start({ id: 'pop', words: 'Pop.', do: [{ play: 'sound:pop', at: 100 }] }, { key: 'four', own: true });
  clock.pass(200);
  assert.equal(heard(), 3);
});

test('an hour in which nothing moves goes by in one step', async () => {
  const { stage, clock, calls } = await balloonHangs(7200000, 3600000);
  const before = calls.length;
  stage.pointer({ x: 10, y: 10 });
  clock.pass(20);
  assert.ok(calls.length - before < 12, `${calls.length - before} calls`);
});

test('calm: one still thing for a crowd of moving ones', async () => {
  const { stage, queue, drawn } = await stageFor({ calm: true });
  for (let piece = 1; piece <= 20; piece += 1) queue.push(show(piece, { moves: true, move: 'drop', at: [piece * 10, -200] }));
  stage.start({});
  await stage.step(16);
  assert.equal(drawn().length, 1);
  assert.equal(drawn()[0].turn, 0);
  assert.ok(drawn()[0].y > 0 && drawn()[0].y < 700);
});

// ---- Kinds ----

test('every kind the core can send has somebody who draws it', async () => {
  const format = readFileSync(new URL('../THE-FORMAT.md', import.meta.url), 'utf8');
  const kinds = [...format.match(/Kinds: (.*?)\./)[1].matchAll(/`([a-z]+)`/g)].map((found) => found[1]);
  assert.ok(kinds.includes('picture') && kinds.includes('effect'), `the format names its kinds: ${kinds}`);
  // Heard or done, not drawn.
  const drawn = kinds.filter((kind) => !['sound', 'song', 'tap', 'moment'].includes(kind));
  for (const kind of [...drawn, 'words', 'pick']) assert.ok(WHO[kind], `nobody draws “${kind}”`);

  const core = await openCore();
  const stage = core.open({ wide: 1000, tall: 700, seed: 1 });
  const named = { effect: 'ripple', live: 'camera' };
  const steps = [...drawn.map((kind) => ({ play: `${kind}:${named[kind] ?? '🐸'}` })), { text: 'Hello' },
    { pick: [{ do: [{ text: 'a' }], name: 'a' }, { do: [{ text: 'b' }], name: 'b' }], with: { look: 'wheel' } }];
  const { out } = core.start(stage, { id: 'kinds', name: 'Kinds', words: 'Kinds.', do: steps });
  const sent = out.filter((command) => command.c === 'show' || command.c === 'pick');
  assert.ok(sent.length >= 4, JSON.stringify(out));
  for (const command of sent) assert.ok(command.c === 'pick' || WHO[command.kind], `the core sent “${command.kind}”`);
});

test('a kind nobody knows is said out loud and not drawn', async () => {
  const said = [];
  const real = console.error;
  console.error = (words) => said.push(words);
  try {
    const { stage, queue, drawn } = await stageFor();
    queue.push(show(1, { kind: 'hologram' }));
    stage.start({});
    await stage.step(100);
    assert.equal(drawn().length, 0);
  } finally {
    console.error = real;
  }
  assert.match(said.join(), /nobody draws a .hologram./);
});

// ---- Keys ----

test('a moment has a key: all that is said about it carries it, and it is asked for by it', async () => {
  const { stage, queue, told, calls } = await stageFor();
  queue.push({ c: 'words', run: 1, words: 'Hi.' }, { c: 'sound', piece: 2, run: 1, name: 'pop' }, show(1));
  stage.start({}, { key: 'run-7' });
  assert.equal(told('words')[0].key, 'run-7');
  assert.equal(told('sound')[0].key, 'run-7');
  stage.fill('run-7', { x: 1 });
  stage.end('run-7');
  assert.deepEqual(calls.filter((call) => call.do === 'fill' || call.do === 'end').map((call) => [call.do, call.run]), [['fill', 1], ['end', 1]]);
  queue.push({ c: 'ended', run: 1, why: 'ended' });
  await stage.step(100);
  assert.deepEqual(told('ended'), [{ c: 'ended', run: 1, why: 'ended', key: 'run-7', left: 0 }]);
  stage.stop('nobody');
  assert.equal(calls.filter((call) => call.do === 'stop').length, 0, 'a key nobody has stops nothing');
});

// ---- Sound in a page ----

function audio() {
  const sources = [];
  const node = () => ({ connect(next) { return next; }, value: 1 });
  const param = () => ({ value: 1, setValueAtTime() {}, linearRampToValueAtTime(v, t) { this.ramp = [v, t]; }, cancelScheduledValues() {} });
  const context = {
    currentTime: 0, destination: node(), resume() {}, suspend() {}, close() {},
    createGain: () => ({ ...node(), gain: param() }),
    createDynamicsCompressor: () => ({ ...node(), threshold: param(), knee: param(), ratio: param(), attack: param(), release: param() }),
    createBufferSource() {
      const source = { ...node(), playbackRate: param(), start: (when, offset) => { source.offset = offset; }, stop: (when) => { source.stopped = when; } };
      sources.push(source);
      return source;
    },
    decodeAudioData: async (data) => data,
  };
  return { context, sources };
}
const settle = () => new Promise((done) => setImmediate(done));

test('six at once, the oldest one-off makes room, and hush is within 30 ms', async () => {
  const { context, sources } = audio();
  const sound = openSound({ context, bytes: async () => new ArrayBuffer(1), speech: null });
  sound.sound({ piece: 0, file: 'song.m4a', loop: true });
  for (let piece = 1; piece <= 6; piece += 1) sound.sound({ piece, file: `${piece}.wav`, starts_ms: 210 });
  await settle();
  assert.equal(sound.playing, 6);
  assert.equal(sources.length, 6, 'the first one-off was dropped before it was heard');
  assert.equal(sources[0].loop, true);
  assert.equal(sources[1].offset, 0.2);
  sound.hush({});
  assert.equal(sound.playing, 0);
  assert.ok(sources.every((s) => s.stopped <= 0.03));
  sound.close();
});

test('hushed while still loading: never heard', async () => {
  const { context, sources } = audio();
  const sound = openSound({ context, bytes: async () => new ArrayBuffer(1), speech: null });
  sound.sound({ piece: 1, file: 'a.wav' });
  sound.hush({ piece: 1 });
  await settle();
  assert.equal(sources.length, 0);
  sound.close();
});

// ---- What doesn't come ----

const finished = (events) => events().filter((event) => event.on === 'finished');

test('a picture that fails or never comes is shown by its name, and holds nothing up', async () => {
  for (const pieces of [() => { throw new Error('no such file'); }, () => Promise.reject(new Error('404')), () => new Promise(() => {})]) {
    const warned = console.warn;
    console.warn = () => {};
    try {
      const { stage, queue, told, drawn } = await stageFor({ pieces, late: 20 });
      queue.push(show(1));
      stage.start({});
      await stage.step(100);
      assert.equal(drawn().length, 1, 'the scrap with the name stands in');
      queue.push({ c: 'leave', piece: 1, leave: null }, { c: 'ended', run: 1, why: 'done' });
      await stage.step(100);
      assert.equal(drawn().length, 0);
      assert.equal(told('rest').length, 1);
    } finally {
      console.warn = warned;
    }
  }
});

test('the app hears rest while a piece is still on its way', async () => {
  const { stage, queue, told } = await stageFor({ pieces: () => new Promise((done) => setTimeout(done, 80)), late: 1000 });
  queue.push(show(1), { c: 'clear', run: 1 }, { c: 'ended', run: 1, why: 'stopped' });
  stage.start({});
  const stepped = stage.step(100);
  assert.equal(told('rest').length, 1);
  await stepped;
});

test('a picture of right now is asked for once by each moment, and where nobody gives it, its row says what stands in', async () => {
  const core = await openCore();
  const asked = [];
  const pictures = [];
  const painter = async () => ({ picture: (name, image) => pictures.push([name, image]), forget() {}, light() {}, size() {}, close() {}, draw() {} });
  const given = { 'live:screen-still': () => ({ width: 1000, height: 700, nth: asked.length }), 'picture:no-signal': () => 'no signal, as a picture' };
  const pieces = (kind, name) => { asked.push(`${kind}:${name}`); return given[`${kind}:${name}`]?.(); };
  const { stage, drawn } = await stageFor({ core, pieces, painter, more: core.rows, view: { Image: class { decode() {} get naturalWidth() { return 1; } } } });
  const moment = (...steps) => ({ id: 'now', name: 'Now', words: 'Now.', how: { again: 'again' }, do: steps });
  const still = (more) => ({ play: 'live:screen-still', with: { size: 1, place: 'middle' }, ...more });
  // Twice in one moment, with nothing of it on the screen in between: one picture. The next moment, while this one still fades, asks anew.
  stage.start(moment(still({ for: 400, leave: null }), still({ at: 900, for: 400, leave: 'fade' })), { seed: 1 });
  await stage.step(16); await stage.step(1000);
  assert.deepEqual(asked, ['live:screen-still']);
  await stage.step(350);
  stage.start(moment(still({ for: 400 })), { seed: 1 });
  await stage.step(16); await stage.step(50);
  assert.deepEqual(asked, ['live:screen-still', 'live:screen-still']);
  assert.deepEqual([...new Set(pictures.map(([, image]) => image.nth))], [1, 2], 'each moment has its own');
  await stage.step(3000);
  assert.ok(!stage.busy);

  // Nobody gives them: the camera is a screen with nothing on, and the screen itself is simply not there.
  given['live:screen-still'] = undefined;
  asked.length = pictures.length = 0;
  stage.start(moment(still({ for: 400 }), { play: 'live:camera', for: 400 }), { seed: 1 });
  await stage.step(16); await stage.step(50); await stage.step(50);
  assert.deepEqual(asked.sort(), ['live:camera', 'live:screen-still', 'picture:no-signal']);
  assert.deepEqual([...new Set(pictures.map(([name]) => name.split('@')[0]))], ['live:camera']);
});

test('a live picture on a card is asked for once, not again in every frame', async () => {
  const core = await openCore();
  const asked = [];
  const cards = [];
  const looks = async () => ({ make: (name, given) => { cards.push([name, given.picture]); return { el: element('div'), lasts: 0, play() {}, change() {}, choose() {} }; } });
  // One that is asked for without end would never let go of the page, so after a few the moment is stopped.
  const pieces = (kind, name) => { asked.push(`${kind}:${name}`); if (asked.length > 9) stage.stop(); return name === 'no-signal' ? { width: 160, height: 90, cloneNode: () => element('img') } : null; };
  const { stage } = await stageFor({ core, pieces, looks, late: 50, more: core.rows });
  stage.start({ id: 'tv', name: 'TV', words: 'TV.', do: [{ play: 'live:show', for: 'stay', with: { look: 'card', size: 0.3, place: 'middle' } }] }, { seed: 1 });
  for (const ms of [0, 16, 16, 500]) await stage.step(ms);
  assert.deepEqual(asked, ['live:show', 'picture:no-signal']);
  assert.deepEqual(cards.map(([name]) => name), ['card']);
});

test('a video that never comes is over after a little while, and the core hears it', async () => {
  const { stage, queue, events } = await stageFor({ late: 20 });
  queue.push(show(1, { kind: 'video', name: 'nothing', for: 'stay' }));
  stage.start({});
  await stage.step(0);  // the answer that there is no such video arrives
  await stage.step(100);
  assert.equal(finished(events).length, 0, 'long enough to read its name');
  await stage.step(4000);
  assert.deepEqual(finished(events), [{ on: 'finished', piece: 1, run: 1, thing: undefined }]);
  await stage.step(4000);
  assert.equal(finished(events).length, 1, 'said once');
});

test('a video is over when its own length is up, unless the row gave it a length', async () => {
  const video = (tag) => Object.assign(element(tag), tag === 'video' ? { duration: 2, play: async () => {} } : {});
  for (const [long, heard] of [['stay', 1], [3000, 0]]) {
    const { stage, queue, events, root } = await stageFor({ pieces: () => 'clip.mp4' });
    root.ownerDocument.createElement = video;
    queue.push(show(1, { kind: 'video', name: 'clip', for: long }));
    stage.start({});
    await stage.step(1900);
    assert.equal(finished(events).length, 0);
    await stage.step(200);
    assert.equal(finished(events).length, heard, String(long));
  }
});

// ---- Chance, ticks, loops ----

test('each piece of one moment does its own chance things, and takes its own colour', async () => {
  const colours = ['#f00', '#0f0', '#00f', '#ff0', '#0ff', '#f0f'];
  const { stage, queue, drawn } = await stageFor({ more: { pictures: { confetti: { colours } } } });
  for (let piece = 1; piece <= 12; piece += 1) queue.push(show(piece, { name: 'confetti', seed: 5, move: 'slap' }));
  queue.push(show(13, { name: 'confetti', seed: 5, with: { colour: '#123456' } }));
  stage.start({});
  await stage.step(2000);
  const all = drawn().slice(0, 12);
  assert.ok(new Set(all.map((one) => one.colour)).size > 2, 'many colours');
  assert.ok(all.every((one) => colours.includes(one.colour)));
  assert.ok(new Set(all.map((one) => one.turn.toFixed(3))).size > 8, 'each lands crooked its own way');
  assert.equal(drawn()[12].colour, '#123456', 'the step named one');
});

test('a wheel is felt and heard at its pegs', async () => {
  let ticks = 0;
  const looks = async () => ({ make: () => ({ el: element('div'), lasts: 1000, play: () => ({ ticks: (ticks += 1) < 4 ? ticks : 3 }), change() {}, choose() {} }) });
  const { stage, queue, told } = await stageFor({ looks, more: { sounds: { tick: { takes: [{ file: 'tick.wav', starts_ms: 20, ms: 72 }] } } } });
  queue.push({ c: 'pick', piece: 1, run: 1, look: 'wheel', names: ['a', 'b'], won: 0, ms: 900, at: [400, 300], size: [200, 200] });
  stage.start({});
  for (let i = 0; i < 8; i += 1) await stage.step(16);
  assert.equal(told('tap').length, 3);
  assert.deepEqual(told('sound')[0], { c: 'sound', piece: 1, kind: 'sound', run: 1, name: 'tick', file: 'tick.wav', starts_ms: 20, ms: 72 });
  assert.equal(told('sound').length, 3);
  stage.stop();
  assert.deepEqual(told('hush'), [{ c: 'hush', piece: 1, run: 1 }]);
});

test('a loop goes round at the length of its take, not of its file', async () => {
  const { context, sources } = audio();
  const sound = openSound({ context, bytes: async () => new ArrayBuffer(1), speech: null });
  sound.sound({ piece: 1, file: 'rain.wav', loop: true, ms: 2500 });
  await settle();
  assert.deepEqual([sources[0].loopStart, sources[0].loopEnd], [0, 2.5]);
  sound.close();
});

// ---- Nothing flashes ----

/** Frames of 33 ms: each frame asks to show `wanted(time)`; what is refused leaves the screen as it was. */
function watched(wanted, seconds = 4) {
  const grid = openGrid(48, 30);
  let shown = [];
  const seen = [];
  for (let i = 0; i <= seconds * 30; i += 1) {
    const time = i * (1000 / 30);
    const lay = (things) => { grid.clear(); for (const [x, y, wide, tall, more] of things) grid.box(x, y, wide, tall, 1, more); return grid.flashing(time); };
    const next = wanted(time);
    if (!lay(next)) shown = next;
    else lay(shown);
    grid.commit(time);
    seen.push(shown);
  }
  return seen;
}
/** The most times in any second that one spot went on or off. */
function changes(seen, [x, y]) {
  const on = seen.map((things) => things.some(([left, top, wide, tall]) => x >= left && x < left + wide && y >= top && y < top + tall));
  const at = on.flatMap((is, i) => (i && is !== on[i - 1] ? [i] : []));
  return Math.max(0, ...at.map((from) => at.filter((i) => i >= from && i < from + 30).length));
}
const blink = (box, every, from = 0) => (time) => (Math.floor((time + from) / every) % 2 ? [box] : []);

test('what is large changes four times a second at most, two flashes, however fast it is asked to', () => {
  for (const every of [40, 80, 100, 160, 250]) {
    const most = changes(watched(blink([10, 5, 30, 20], every)), [20, 10]);
    assert.ok(most <= 4, `${every} ms: ${most}`);
    assert.ok(most >= 2, `${every} ms: it still blinks, only slower (${most})`);
  }
});

test('two moments that take turns are counted together', () => {
  const [a, b] = [blink([10, 5, 20, 20], 250), blink([14, 5, 20, 20], 250, 125)];
  assert.ok(changes(watched((time) => [...a(time), ...b(time).map((box) => (a(time).length ? [0, 0, 0, 0] : box))]), [22, 12]) <= 4);
});

test('a small thing blinks as it likes, and a large one that passes by is never held', () => {
  const small = blink([2, 2, 4, 4], 60);
  assert.deepEqual(watched(small).map((s) => s.length), watched(small).map((_, i) => small(i * (1000 / 30)).length));
  for (const red of [false, true]) {
    const sweeps = (time) => [[(time / 25) % 70 - 16, 8, 14, 10, { red }]];
    assert.ok(watched(sweeps).every((shown, i) => shown[0][0] === sweeps(i * (1000 / 30))[0][0]), red ? 'a red one' : 'a white one');
    // Thrown across the whole screen in a third of a second, every two seconds.
    const thrown = (time) => [[((time % 2000) / 330) * 64 - 16, 8, 14, 10, { red }]];
    assert.ok(watched(thrown, 5).every((shown, i) => shown[0][0] === thrown(i * (1000 / 30))[0][0]), red ? 'a red one, fast' : 'a white one, fast');
  }
});

test('a large red thing may come, stay, and go again, and does not blink', () => {
  const card = [10, 5, 30, 20, { red: true }];
  assert.equal(watched(() => [card]).at(-1).length, 1);
  const once = (time) => (time > 500 && time < 1000 ? [card] : []);
  assert.deepEqual(watched(once).map((s) => s.length), watched(once).map((_, i) => once(i * (1000 / 30)).length));
  for (const every of [80, 100, 170, 250]) assert.ok(changes(watched(blink(card, every)), [20, 10]) <= 3, `${every} ms: once on and off in a second, no more`);
});

test('new words on something large, over and over, are held to four a second; stop is obeyed at once', async () => {
  const changed = [];
  const looks = async () => ({ make: () => ({ el: element('div'), lasts: 0, play() {}, change: (to) => changed.push(to.words), choose() {} }) });
  const { stage, queue, told, root } = await stageFor({ looks });
  // A card as wide as most of the screen.
  root.ownerDocument.createElement = (tag) => Object.assign(element(tag), { offsetWidth: 800, offsetHeight: 300 });
  queue.push({ c: 'show', piece: 1, run: 1, kind: 'words', words: 'a', at: [500, 350], size: [800, null] });
  stage.start({});
  await stage.step(600);
  for (let i = 0; i < 30; i += 1) {
    queue.push({ c: 'change', piece: 1, words: `${i}` });
    await stage.step(100);
  }
  assert.ok(changed.length <= 14, `${changed.length} of 30 shown in 3 seconds`);
  assert.ok(stage.held > 5);
  stage.stop();
  assert.equal(stage.busy, false);
  await stage.step(2000);
  assert.equal(told('rest').length, 1);
});

test('a motion of ours, once, is not held on something large, whichever it is; asked for again and again it is', async () => {
  const looks = async () => ({ make: () => ({ el: element('div'), lasts: 0, play() {}, change() {}, choose() {} }) });
  const held = async (move, times) => {
    const { stage, queue, root } = await stageFor({ looks });
    root.ownerDocument.createElement = (tag) => Object.assign(element(tag), { offsetWidth: 400, offsetHeight: 400 });
    queue.push({ c: 'show', piece: 1, run: 1, kind: 'words', words: 'a', at: [500, 350], size: [400, null] });
    stage.start({});
    await stage.step(1500);
    for (let i = 0; i < times; i += 1) {
      queue.push({ c: 'move', piece: 1, move });
      for (let f = 0; f < (times > 1 ? 13 : motions[move].ms / 33 + 2); f += 1) await stage.step(33);
    }
    return stage.held;
  };
  for (const [name, row] of rows) if (row.for === 'do') assert.equal(await held(name, 1), 0, name);
  assert.ok(await held('blink', 12) > 0);
  assert.ok(await held('jump', 12) > 0);
});

test('a picture that is mostly red is red, though its mean is not', () => {
  const picture = (share) => Uint8ClampedArray.from({ length: 400 }, (_, i) => (Math.floor(i / 4) < share * 100 ? [240, 30, 30, 255] : [200, 200, 200, 255])[i % 4]);
  assert.ok(redShare(picture(0.6)) > 0.5);
  assert.ok(redShare(picture(0.1)) < 0.5);
});

test('a stage that gets lower keeps each thing at its share of the height, at once', async () => {
  const { stage, queue, drawn, root, calls } = await stageFor();
  queue.push(show(1, { at: [500, 560], move: null }));
  stage.start({});
  await stage.step(100);
  root.clientHeight = 350;
  queue.push({ c: 'change', piece: 1, at: [500, 280] });
  stage.care({});
  assert.deepEqual(calls.find((call) => call.do === 'size'), { do: 'size', stage: 1, wide: 1000, tall: 350 });
  assert.equal(drawn()[0].y, 280);
});

test('a test press never sends a row’s own blank as a fact', () => {
  const sent = trial({ when: [{ on: 'used', if: { sticker: '{sticker}', uses: [3, 9] } }] }, { used: { try: { sticker: 'picture:⭐' } } });
  assert.deepEqual(sent, { on: 'used', sticker: 'picture:⭐', uses: 3, test: true });
});

test('a change that was a second ago, to the frame, is not counted with this one', () => {
  const grid = openGrid(48, 30);
  const held = [];
  // Four changes, then the next one exactly thirty frames after the first of them.
  for (let f = 0; f <= 40; f += 1) {
    const on = [3, 9, 15, 21, 33].filter((at) => at <= f).length % 2;
    grid.clear();
    if (on) grid.box(5, 5, 30, 20, 1, { tone: 1 });
    if (grid.flashing(f * (1000 / 30))) held.push(f);
    grid.commit(f * (1000 / 30));
  }
  assert.deepEqual(held, []);
});

test('a motion that went by unlooked at is counted where it went, and only there', () => {
  // Blinking what was swept is held after one more time; what was never left blinks as if nothing had happened.
  for (const [box, allowed] of [[[5, 5, 30, 5], 2], [[10, 10, 20, 10], 4]]) {
    const grid = openGrid(48, 30);
    grid.owe([5, 5, 35, 25], [5, 10, 35, 25], 0);
    let [on, changed] = [false, 0];
    for (let f = 1; f <= 6; f += 1) {
      grid.clear();
      if (!on) grid.box(...box, 1, { tone: 1 });
      const held = grid.flashing(f * 100);
      if (held) { grid.clear(); if (on) grid.box(...box, 1, { tone: 1 }); grid.flashing(f * 100); } else { on = !on; changed += 1; }
      grid.commit(f * 100);
    }
    assert.equal(changed, allowed, `${box}`);
  }
});

test('a counter that ticks on something large is not held; words that swap their ink are', async () => {
  // A canvas that inks one cell for each mark that isn't a space, so that where the ink lies is known.
  const slate = () => {
    let drawn = '';
    return { width: 0, height: 0, getContext: () => ({ fillText: (words) => { drawn = words; }, getImageData: () => ({ data: Uint8ClampedArray.from({ length: 96 * 24 * 4 }, (_, i) => (drawn[Math.floor(i / 4) % 96]?.trim() ? 255 : 0)) }) }) };
  };
  const looks = async () => ({ make: () => ({ el: element('div'), lasts: 0, play() {}, change() {}, choose() {} }) });
  for (const [first, second, holds] of [['24 unread', '23 unread', false], ['x x x x x ', ' x x x x x', true]]) {
    const { stage, queue, root } = await stageFor({ looks });
    root.ownerDocument.createElement = (tag) => (tag === 'canvas' ? slate() : Object.assign(element(tag), { offsetWidth: 800, offsetHeight: 300 }));
    queue.push({ c: 'show', piece: 1, run: 1, kind: 'words', words: first, at: [500, 350], size: [800, null] });
    stage.start({});
    await stage.step(1500);
    for (let i = 0; i < 20; i += 1) {
      queue.push({ c: 'change', piece: 1, words: i % 2 ? first : second });
      await stage.step(100);
    }
    assert.equal(stage.held > 0, holds, `${second}: held ${stage.held}`);
  }
});
