#!/usr/bin/env node
// One small see-through picture for each moment and each choice, drawn by the player itself in a hidden browser:
// built-stored-bytes/stills/<kind>/<id>.webp, 242 by 152 points at two pixels a point, or at one if it is only ever a
// small choice beside others. Only what changed is drawn again.
// A moment whose row says `still` has no file of its own: its still is that picture's. An emoji's file is named by its
// code points, `1f3ac.webp`. No two stills are alike, because nobody could tell what they stand for.
//
//   node test/stills.mjs [kind …] [--only id,id] [--again]
//   node test/stills.mjs --app moments.json --out FOLDER    those of an app's own moments, for a folder of the app
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import * as playwright from 'playwright';

import { joinData } from '../do-work/build.mjs';
import { rowsOf } from '../do-work/moments.mjs';
import { at } from '../show/motion.mjs';
import { serve } from './film.mjs';

const tool = fileURLToPath(new URL('..', import.meta.url));
const WIDE = 242;
const TALL = 152;
const TABS = 3;
const SMALL = new Set(['effect', 'force', 'light', 'look', 'material', 'motion', 'place', 'style']); // at one pixel a point
const READY = 900; // ms until a thing stands there, before it is told to move or leave
const { values, positionals } = parseArgs({ allowPositionals: true, options: { only: { type: 'string' }, again: { type: 'boolean' }, app: { type: 'string' }, out: { type: 'string' } } });
const data = joinData();
/** An app's rows: moments that go on what this folder holds, set off by events only the app has. */
const app = values.app && JSON.parse(readFileSync(values.app, 'utf8'));
const own = app && Object.fromEntries(rowsOf(app).map((row) => [row.id, row]));
if (app) {
  Object.assign(data.moments, own);
  Object.assign(data.events, app.events);
}
const out = app ? resolve(values.out) : join(tool, 'built-stored-bytes', 'stills');

// ---- What to draw ----
// A job is: a stage (`real` core or a list of commands), and the times to look at it.

/** The same small thing in every material, style and motion, so they can be compared. */
const SAME = { kind: 'picture', name: '❤️' };
const SCALE = 0.4;
const middle = (scale) => [WIDE / scale / 2, TALL / scale / 2];
const size = [150, 150];
const shown = (more = {}) => ({ c: 'show', piece: 1, run: 1, seed: 7, at: middle(SCALE), size, ...SAME, ...more });

/**
 * A motion as three copies side by side, read from left to right: each a moment of it, the faint ones those where
 * there is less of it to see. So one that stays in place shows too.
 */
function strip(row) {
  const far = (ms) => {
    const pose = at(row, ms, { seed: 7, away: [-2, 0] });
    return Math.hypot(pose.x, pose.y) + Math.abs(pose.wide - 1) + Math.abs(pose.tall - 1) + (Math.abs(pose.turn) % 360) / 90 + pose.cut + pose.light / 2 + (1 - pose.see) / 2;
  };
  const times = Array.from({ length: 32 }, (_, i) => (row.ms * (i + 0.5)) / 32).filter((ms) => at(row, ms, { seed: 7 }).see > 0.45 && at(row, ms, { seed: 7 }).cut < 0.65);
  const furthest = (list) => list.reduce((best, ms) => (far(ms) > far(best) ? ms : best), list[0]);
  const first = furthest(times) ?? row.ms / 2;
  const second = furthest(times.filter((ms) => Math.abs(ms - first) > row.ms / 5)) ?? first / 2;
  const whole = row.for === 'go' ? Math.min(first, second) / 4 : row.ms + 50;
  const fade = row.for === 'go' ? [1, 0.6, 0.35] : [0.35, 0.6, 1];
  // One that moves or leaves is there first, and starts when it is asked to.
  const start = row.for === 'come' ? 0 : READY;
  return [first, second, whole].sort((a, b) => a - b).map((ms, i) => [start + ms, fade[i], (i - 1) * 68]);
}

/** A picture's file name: an emoji's code points, so that every tool and every disk can carry it. */
const fileOf = (name) => (/^[\x20-\x7e]+$/.test(name) ? name : Array.from(name, (sign) => sign.codePointAt(0).toString(16)).join('-'));
const stillOf = (row) => row.still && String(row.still).replace(/^picture:/, '');
/** A drawing keeps its own shape in its tile: a wide one may use the width, a tall one the height, and none is pulled into a
 *  square (sunglasses would look like boots). An emoji is square. */
const shapeOf = (row) => {
  const wide = row?.wide_by_tall ?? 1;
  const across = wide > 1 ? Math.min(460, 260 * wide) : 260 * wide;
  return [Math.round(across), Math.round(across / wide)];
};

const JOBS = {
  moment: () => Object.entries(own ?? data.moments).filter(([, row]) => !row.still).map(([id, row]) => ({ id, row, scale: WIDE / 1440, real: true, best: 10 })),
  picture: () => [...new Set([...Object.keys(data.pictures), ...Object.values(data.moments).map(stillOf).filter(Boolean)])]
    .map((name) => ({ id: fileOf(name), row: data.pictures[name] ?? { name }, scale: SCALE, list: [shown({ name, size: shapeOf(data.pictures[name]) })], look: [[900, 1]] })),
  material: () => Object.entries(data.materials).map(([id, row]) => ({ id, row, scale: SCALE, list: [shown({ size: [260, 260], with: { material: id } })], look: [[900, 1]] })),
  // Caught while it crosses, so that streaks, smears and held poses show.
  style: () => Object.entries(data.styles).map(([id, row]) => ({ id, row, scale: SCALE, list: [shown({ at: [middle(SCALE)[0] - 190, middle(SCALE)[1]], with: { style: id } })],
    ready: READY, then: { c: 'change', piece: 1, at: [middle(SCALE)[0] + 90, middle(SCALE)[1]] }, look: [[READY + 110, 1]], smooth: 110 })),
  motion: () => Object.entries(data.motions).map(([id, row]) => ({ id, row, scale: 0.34, look: strip(row),
    list: [shown({ at: middle(0.34), ...(row.for === 'come' && { move: id }) })],
    ready: READY, then: row.for === 'come' ? null : { c: row.for === 'go' ? 'leave' : 'move', piece: 1, [row.for === 'go' ? 'leave' : 'move']: id } })),
  effect: () => Object.entries(data.effects).map(([id, row]) => ({ id, row, scale: 0.25, list: [shown({ kind: 'effect', name: id, size: null, at: middle(0.25) })], line: row.sample, look: [[row.still ?? Math.min(2500, (row.ms ?? 3000) * 0.6), 1]] })),
  look: () => Object.entries(data.looks).map(([id, row]) => ({ id, row, scale: 0.38, look: [[2400, 1]],
    list: [row.kind === 'pick'
      ? { c: 'pick', piece: 1, run: 1, seed: 7, look: id, names: ['Juno', 'Pax', 'Wren', 'Ode'], won: 1, ms: 1500, at: middle(0.38), size: [330, null] }
      : shown({ kind: row.kind === 'card' ? 'card' : 'words', name: row.kind === 'card' ? '🌅' : undefined, words: 'Hooray!', at: middle(0.38), size: [row.kind === 'card' ? 300 : 440, null], with: { look: id } })] })),
  light: () => Object.entries(data.lights).map(([id, row]) => ({ id, row, scale: SCALE, list: [{ c: 'set', name: 'light', value: id }, shown({ size: [230, 230], with: { material: 'clay' } })], look: [[1400, 1]] })),
  force: () => Object.entries(data.forces).map(([id, row]) => ({ id, row, scale: 0.3, real: true, look: [[500, 0.22], [900, 0.45], [1400, 1]],
    moment: { id: 'still', name: 'Still', words: 'Still.', do: [{ play: 'picture:❤️', for: 6000, with: { force: id, many: 5, size: 0.11 } }] } })),
  place: () => Object.entries(data.places).map(([id, row]) => ({ id, row, drawn: true })),
};
if (app) for (const kind of Object.keys(JOBS)) if (kind !== 'moment') delete JOBS[kind];

// ---- What is in the page ----

/* Runs in the browser. */
async function setUp({ WIDE, TALL }) {
  const { openStage, pagePieces, trial } = await import('../show/stage.mjs');
  const { openCore } = await import('../do-work/moments.mjs');
  const data = await (await fetch('../built-stored-bytes/data.json')).json();
  Object.assign(data, window.fresh);
  const { pieces } = await pagePieces(data);
  const stages = new Map();
  let queue = [];
  let asker = null;
  window.lasts = (row) => asker?.check(row).lasts ?? null;
  const list = { call: (call) => (call.do === 'open' ? { ok: true, stage: 1 } : { ok: true, run: 1, out: call.do === 'start' || call.do === 'step' ? queue.splice(0) : [] }), frame: () => null };

  async function stageFor(scale, real) {
    const key = `${scale}:${real}`;
    if (!stages.has(key)) {
      const root = document.body.appendChild(document.createElement('div'));
      root.style.cssText = `position:fixed;left:0;top:0;width:${WIDE}px;height:${TALL}px`;
      const core = real ? await openCore({ data }) : list;
      if (real) asker = core;
      stages.set(key, { root, stage: await openStage({ root, core, data, pieces, clock: 'hand', seed: 7, scale }) });
    }
    for (const other of stages.values()) other.root.style.display = 'none';
    const found = stages.get(key);
    found.root.style.display = '';
    return found;
  }
  /** Looks closer at one spot: the same moment, drawn `by` times as large with that spot in the middle. */
  function closer({ root, stage: it }, scale, { by = 1, x = WIDE / 2, y = TALL / 2 } = {}) {
    Object.assign(root.style, { width: `${WIDE * by}px`, height: `${TALL * by}px`, left: `${WIDE / 2 - x * by}px`, top: `${TALL / 2 - y * by}px` });
    if (by === 1) Object.assign(root.style, { left: '0px', top: '0px' });
    it.zoom(scale * by);
  }

  let stage;
  let clock = 0;
  window.begin = async (job) => {
    stage?.stop();
    const found = await stageFor(job.scale, !!job.real);
    stage = found.stage;
    stage.stop();
    queue = [];
    await stage.step(1200); // to the guard one still right after the other is a flash, and it remembers a second
    closer(found, job.scale, job.close);
    clock = 0;
    queue = job.real ? [] : [...job.list];
    if (!job.real) stage.start({});
    else {
      const row = job.moment ?? job.row;
      stage.start(row, { event: trial(row, data.events), test: true });
    }
    await stage.step(0);
    if (job.then) {
      await stage.step(job.ready);
      clock = job.ready;
      queue = [job.then];
    }
    // What follows the pointer is drawn by one: along the row's own line, in curves, held down.
    const line = job.line ?? [];
    for (let i = 0; i <= (line.length - 1) * 8; i += 1) {
      const [k, t] = [Math.min(Math.floor(i / 8), line.length - 2), i / 8 - Math.min(Math.floor(i / 8), line.length - 2)];
      const [a, b, c, d] = [-1, 0, 1, 2].map((n) => line[Math.min(Math.max(k + n, 0), line.length - 1)]);
      const at = [0, 1].map((n) => 0.5 * (2 * b[n] + (c[n] - a[n]) * t + (2 * a[n] - 5 * b[n] + 4 * c[n] - d[n]) * t * t + (3 * b[n] - a[n] - 3 * c[n] + d[n]) * t ** 3));
      stage.pointer({ at: [at[0] * WIDE, at[1] * TALL], down: i > 0 });
      await stage.step(16);
      clock += 16;
    }
  };
  /** Goes on to a time, never in one leap: a board starts to be written on when it is first seen. The last moments in
   *  small steps, so that what is fast shows that it is. */
  window.to = async (ms, smooth = 60) => {
    for (let far = ms - smooth - clock; far > 0; far -= 250) await stage.step(Math.min(250, far));
    for (let left = Math.min(smooth, ms - clock); left > 0; left -= 16) await stage.step(Math.min(16, left));
    clock = Math.max(clock, ms);
  };

  const canvas = new OffscreenCanvas(WIDE * 2, TALL * 2);
  const pen = canvas.getContext('2d', { willReadFrequently: true });
  const bitmap = async (png) => createImageBitmap(await (await fetch(`data:image/png;base64,${png}`)).blob());
  /** How much of a picture is painted, and the box around it in the tile's points. */
  window.painted = async (png) => {
    pen.clearRect(0, 0, canvas.width, canvas.height);
    pen.drawImage(await bitmap(png), 0, 0);
    const bytes = pen.getImageData(0, 0, canvas.width, canvas.height).data;
    let sum = 0;
    let [left, top, right, bottom] = [WIDE, TALL, 0, 0];
    for (let y = 0; y < TALL * 2; y += 3) {
      for (let x = 0; x < WIDE * 2; x += 3) {
        const alpha = bytes[(y * WIDE * 2 + x) * 4 + 3];
        if (alpha < 40) continue;
        sum += alpha;
        [left, top, right, bottom] = [Math.min(left, x / 2), Math.min(top, y / 2), Math.max(right, x / 2), Math.max(bottom, y / 2)];
      }
    }
    return { sum, box: sum ? [left, top, right - left, bottom - top] : null };
  };
  const webp = async () => {
    const picture = window.small ? new OffscreenCanvas(WIDE, TALL) : canvas;
    if (window.small) {
      const small = picture.getContext('2d');
      small.imageSmoothingQuality = 'high';
      small.drawImage(canvas, 0, 0, WIDE, TALL);
    }
    const blob = await picture.convertToBlob({ type: 'image/webp', quality: 0.8 });
    const bytes = new Uint8Array(await blob.arrayBuffer());
    return btoa(Array.from(bytes, (byte) => String.fromCharCode(byte)).join(''));
  };
  window.together = async (layers) => {
    pen.clearRect(0, 0, canvas.width, canvas.height);
    for (const [png, see, aside = 0] of layers) {
      pen.globalAlpha = see;
      pen.drawImage(await bitmap(png), aside * 2, 0);
    }
    pen.globalAlpha = 1;
    return webp();
  };
  /** A place is a little screen, phone or watch with the place marked on it in red. */
  window.place = async (id, row) => {
    pen.clearRect(0, 0, canvas.width, canvas.height);
    const [RED, LINE, GLASS] = ['#ff1d1dcc', '#8b8578', '#8b857822'];
    const box = (x, y, wide, tall, round, fill, line) => {
      pen.lineWidth = 4;
      pen.beginPath();
      pen.roundRect(x, y, wide, tall, round);
      if (fill) { pen.fillStyle = fill; pen.fill(); }
      if (line) { pen.strokeStyle = line; pen.stroke(); }
    };
    const screen = (x, y, wide, tall) => {
      box(x, y, wide, tall, 18, GLASS, LINE);
      box(x, y + 20, wide, 3, 0, LINE);
    };
    if (id === 'phone') {
      box(182, 22, 120, 260, 26, GLASS, LINE);
      box(192, 32, 100, 240, 18, RED);
      box(222, 40, 40, 9, 5, LINE);
      return webp();
    }
    if (id === 'watch') {
      for (const y of [14, 220]) box(196, y, 92, 70, 16, GLASS, LINE);
      box(172, 72, 140, 160, 40, GLASS, LINE);
      box(184, 84, 116, 136, 30, RED);
      box(312, 126, 10, 40, 5, LINE);
      return webp();
    }
    if (id === 'our-screens') {
      for (const x of [22, 252]) {
        screen(x, 80, 210, 140);
        box(x, 103, 210, 117, [0, 0, 18, 18], RED);
      }
      return webp();
    }
    const [x, y, wide, tall] = [62, 40, 360, 224];
    screen(x, y, wide, tall);
    if (id === 'windows') {
      // On top of them: what falls lands there.
      for (const [left, top, across, down] of [[26, 104, 122, 84], [120, 62, 126, 96], [220, 118, 116, 82]]) {
        box(x + left, y + top, across, down, 10, '#cfc9bd', LINE);
        box(x + left, y + top - 14, across, 14, 7, RED);
      }
      return webp();
    }
    if (id === 'front-window') {
      box(x + 34, y + 44, 190, 118, 10, GLASS, LINE);
      box(x + 118, y + 76, 206, 126, 10, RED, LINE);
      return webp();
    }
    const where = row.box ?? { pointer: [0.56, 0.5, 0.14, 0.2], icon: [0.42, 0.82, 0.16, 0.14], it: [0.36, 0.34, 0.28, 0.34] }[row.at] ?? [0, 0, 1, 1];
    box(x + where[0] * wide, y + where[1] * tall, Math.max(10, where[2] * wide), Math.max(10, where[3] * tall), 10, RED);
    if (id === 'show') {
      // Seen by others: somebody on camera.
      pen.fillStyle = '#fff';
      pen.beginPath();
      pen.arc(x + wide / 2, y + tall * 0.42, 34, 0, 7);
      pen.fill();
      pen.beginPath();
      pen.ellipse(x + wide / 2, y + tall * 0.9, 70, 56, 0, Math.PI, 0);
      pen.fill();
    }
    if (row.at === 'pointer') {
      pen.fillStyle = '#191919';
      pen.strokeStyle = '#fff';
      pen.beginPath();
      for (const [px, py] of [[0, 0], [0, 46], [11, 36], [19, 54], [28, 50], [20, 33], [34, 32]]) pen.lineTo(x + wide * 0.6 + px, y + tall * 0.55 + py);
      pen.closePath();
      pen.fill();
      pen.stroke();
    }
    return webp();
  };
}

// ---- Drawing them ----

/** Changes when anything that draws changes. */
function fingerprintOfCode() {
  const hash = createHash('sha256');
  const walk = (folder) => readdirSync(join(tool, folder), { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name)).forEach((entry) => {
    const path = join(folder, entry.name);
    if (entry.isDirectory()) walk(path);
    else if (/\.(mjs|glsl|json)$/.test(entry.name) && !path.startsWith('read-data/packs')) hash.update(path).update(readFileSync(join(tool, path)));
  });
  walk('show');
  walk('read-data');
  hash.update(readFileSync(fileURLToPath(import.meta.url)));
  return hash.digest('hex');
}

const code = fingerprintOfCode();
mkdirSync(out, { recursive: true });
const keptFile = join(out, 'fingerprints.json');
const kept = existsSync(keptFile) ? JSON.parse(readFileSync(keptFile, 'utf8')) : {};
const only = values.only?.split(',');
const jobs = (positionals.length ? positionals : Object.keys(JOBS)).flatMap((kind) => {
  if (!JOBS[kind]) throw new Error(`No kind “${kind}”. There are: ${Object.keys(JOBS).join(', ')}.`);
  return JOBS[kind]().map((job) => ({ ...job, kind, key: `${kind}/${job.id}`, print: createHash('sha256').update(code).update(JSON.stringify([job.row, job.moment])).digest('hex').slice(0, 20) }));
}).filter((job) => (!only || only.includes(job.id)) && (values.again || kept[job.key] !== job.print || !existsSync(join(out, `${job.key}.webp`))));

const started = performance.now();
const failed = [];
let made = 0;
if (jobs.length) {
  const [door, browser] = await Promise.all([serve(), playwright.chromium.launch({ args: ['--use-angle=metal', '--enable-gpu', '--ignore-gpu-blocklist'] })]);
  const worker = async () => {
    const context = await browser.newContext({ viewport: { width: WIDE, height: TALL }, deviceScaleFactor: 2 });
    const tab = await context.newPage();
    tab.on('pageerror', (error) => failed.push(String(error).slice(0, 300)));
    await tab.goto(`${door.at}read-data/places.json`);
    await tab.setContent('<!doctype html><meta charset="utf-8"><style>html,body{margin:0;background:transparent;overflow:hidden}</style><body></body>');
    await tab.evaluate((fresh) => { window.fresh = fresh; }, { moments: data.moments, events: data.events });
    await tab.evaluate(setUp, { WIDE, TALL });
    const shot = async () => (await tab.screenshot({ omitBackground: true })).toString('base64');
    for (let job = jobs.shift(); job; job = jobs.shift()) {
      try {
        let picture;
        await tab.evaluate((small) => { window.small = small; }, SMALL.has(job.kind));
        if (job.drawn) picture = await tab.evaluate(([id, row]) => window.place(id, row), [job.id, job.row]);
        else {
          await tab.evaluate((one) => window.begin(one), job);
          const layers = [];
          if (job.best) {
            const long = Math.min(Math.max((await tab.evaluate((row) => window.lasts?.(row) ?? null, job.row)) ?? 4000, 1500), 6000);
            const seen = [];
            for (let i = 1; i <= job.best; i += 1) {
              const ms = (long * i) / (job.best + 0.5);
              await tab.evaluate((time) => window.to(time), ms);
              const png = await shot();
              seen.push({ ...await tab.evaluate((p) => window.painted(p), png), png, ms });
            }
            // Of those that show about as much, the one with the most in it: by then the board is written on.
            // What stays is taken last, when it has settled: no letters that are still turning.
            const much = 0.95 * Math.max(...seen.map(({ sum }) => sum));
            const full = seen.filter(({ sum }) => sum >= much);
            const most = job.row.do?.some((step) => step.for === 'stay') ? full.at(-1) : full.reduce((a, b) => (b.png.length > a.png.length ? b : a));
            // A small quiet moment would be a speck in its tile, so it is looked at from closer.
            const [x, y, wide, tall] = most.box ?? [0, 0, WIDE, TALL];
            const by = Math.min(5, (WIDE * 0.62) / Math.max(wide, 1), (TALL * 0.62) / Math.max(tall, 1));
            if (most.box && by > 1.3) {
              await tab.evaluate((one) => window.begin(one), { ...job, close: { by, x: x + wide / 2, y: y + tall / 2 } });
              await tab.evaluate((time) => window.to(time), most.ms);
              most.png = await shot();
            }
            if (!most.box) {
              // An app's moment that is only heard has no still, nor an old one: its symbol stands for it.
              if (app) { rmSync(join(out, `${job.key}.webp`), { force: true }); continue; }
              failed.push(`${job.key}: there is nothing to see`);
            }
            layers.push([most.png, 1]);
          } else {
            const faint = [...job.look].sort((a, b) => a[0] - b[0]);
            for (const [ms, see, aside = 0] of faint) {
              await tab.evaluate(([time, smooth]) => window.to(time, smooth), [ms, job.smooth]);
              layers.push([await shot(), see, aside]);
            }
          }
          picture = await tab.evaluate((all) => window.together(all), layers);
        }
        mkdirSync(join(out, job.kind), { recursive: true });
        writeFileSync(join(out, `${job.key}.webp`), Buffer.from(picture, 'base64'));
        kept[job.key] = job.print;
        made += 1;
      } catch (error) {
        failed.push(`${job.key}: ${String(error.message ?? error).split('\n')[0]}`);
      }
    }
    await context.close();
  };
  try {
    await Promise.all(Array.from({ length: TABS }, worker));
  } finally {
    await browser.close();
    door.close();
  }
}

// ---- What is there afterwards ----

const wanted = new Set(Object.entries(JOBS).flatMap(([kind, list]) => list().map(({ id }) => `${kind}/${id}`)));
const alike = new Map();
for (const kind of readdirSync(out, { withFileTypes: true }).filter((entry) => entry.isDirectory())) {
  for (const file of readdirSync(join(out, kind.name))) {
    const key = `${kind.name}/${file.replace(/\.webp$/, '')}`;
    const path = join(out, kind.name, file);
    if (!wanted.has(key)) { rmSync(path); continue; }
    const print = createHash('sha256').update(readFileSync(path)).digest('hex');
    alike.set(print, [...(alike.get(print) ?? []), key]);
  }
}
for (const keys of alike.values()) if (keys.length > 1) failed.push(`nobody can tell these apart: ${keys.join(', ')}`);
for (const key of Object.keys(kept)) if (!wanted.has(key)) delete kept[key];
writeFileSync(keptFile, JSON.stringify(kept, null, 1));
console.log(JSON.stringify({ made, failed: failed.length, seconds: Math.round((performance.now() - started) / 1000), folder: out }));
for (const line of failed.slice(0, 20)) console.error(line);
process.exit(failed.length ? 1 : 0);
