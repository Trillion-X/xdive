#!/usr/bin/env node
// Counts from the pixels how often a moment or an effect flashes. The count shares no code with the guard, so it can
// judge it: a row that stays inside the limit is never held for a single frame, and no row gets past the limit while
// guarded. An effect by itself has no guard in front of it and has to stay inside the limit by its own work. Ends with 1
// when any of that fails, or a page complains.
//
//   node test/flashes.mjs                                    every row of the packs, several minutes
//   node test/flashes.mjs games.json#tug wins.json cha-ching some rows, a whole pack, a row by its name
//   node test/flashes.mjs effects                            every effect, six ways each
//   node test/flashes.mjs effect:speed-lines                 one: its own settings, both extremes, between them, a tiny
//                                                            and a huge box
//   node test/flashes.mjs 'effect:speed-lines&at=0.5,0.5&with={"opening":0.75}'    one case, in test/effects.html's words
//   [--tabs 4] [--look folder]   the folder gets, for each that goes over, a sheet of its worst second and a map of
//                                where it happens
//
// Counted as WCAG 2.3.1 says: a change of a tenth or more in brightness one way or the other, the darker side under
// 0.8, or to or from a saturated red 0.2 away in colour; over a quarter of any field a third of the screen each way;
// in any one second; over black and over white, since what is behind is anybody's. A flash is two changes.
import { execFileSync } from 'node:child_process';
import { mkdirSync, readFileSync, readdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import * as playwright from 'playwright';
import { serve } from './film.mjs';

const tool = dirname(dirname(fileURLToPath(import.meta.url)));
const read = (path) => JSON.parse(readFileSync(join(tool, path))).rows;
const limits = read('read-data/limits.json');
const effects = read('read-data/effects.json');
// Two changes are one flash. Red that comes and goes once may come once more before anybody could call it blinking.
const MOST = { light: 2 * limits.flashes.value, red: 2 * limits['red-flashes'].value + 1 };

const FPS = 30;
const LONGEST = 20 * FPS;
const [BIG_WIDE, BIG_TALL] = [360, 225];
const [WIDE, TALL] = [90, 56];
const FIELD = [WIDE / 3, Math.round(TALL / 3)];
const ENOUGH = Math.ceil(FIELD[0] * FIELD[1] * 0.25);
const CELLS = WIDE * TALL;
const LINEAR = Float32Array.from({ length: 256 }, (_, v) => (v / 255 <= 0.04045 ? v / 255 / 12.92 : ((v / 255 + 0.055) / 1.055) ** 2.4));

/** Each frame small, as red, green and blue in light over a black or a white ground. `ground`: 0 or 255. */
function small(raw, frame, ground, into) {
  const from = frame * BIG_WIDE * BIG_TALL * 4;
  for (let y = 0; y < TALL; y += 1) {
    for (let x = 0; x < WIDE; x += 1) {
      let [r, g, b] = [0, 0, 0];
      for (let j = 0; j < 4; j += 1) {
        for (let i = from + ((y * 4 + j) * BIG_WIDE + x * 4) * 4, end = i + 16; i < end; i += 4) {
          const share = raw[i + 3] / 255;
          r += raw[i] * share + ground * (1 - share);
          g += raw[i + 1] * share + ground * (1 - share);
          b += raw[i + 2] * share + ground * (1 - share);
        }
      }
      const cell = (y * WIDE + x) * 3;
      into[cell] = LINEAR[Math.round(r / 16)];
      into[cell + 1] = LINEAR[Math.round(g / 16)];
      into[cell + 2] = LINEAR[Math.round(b / 16)];
    }
  }
}

/** For each cell, the frames in which its brightness, or its redness, changed. */
function changes(raw, frames, ground) {
  const light = Array.from({ length: CELLS }, () => []);
  const red = Array.from({ length: CELLS }, () => []);
  const at = new Float32Array(CELLS);
  const way = new Int8Array(CELLS);
  const was = new Uint8Array(CELLS);
  const colour = new Float32Array(CELLS * 2);
  const now = new Float32Array(CELLS * 3);
  // Before the first picture there is only the ground, so what is simply there has come.
  const bare = ground ? 1 : 0;
  at.fill(bare);
  colour.forEach((_, i) => { colour[i] = i % 2 ? 0.4683 : 0.1978; });
  for (let f = 0; f < frames; f += 1) {
    small(raw, f, ground, now);
    for (let i = 0; i < CELLS; i += 1) {
      const [r, g, b] = [now[i * 3], now[i * 3 + 1], now[i * 3 + 2]];
      const value = 0.2126 * r + 0.7152 * g + 0.0722 * b;
      const saturated = r >= 0.05 && r >= 0.8 * (r + g + b) ? 1 : 0;
      const X = 0.4124 * r + 0.3576 * g + 0.1805 * b;
      const sum = X + 15 * value + 3 * (0.0193 * r + 0.1192 * g + 0.9505 * b);
      const [u, v] = sum > 1e-4 ? [(4 * X) / sum, (9 * value) / sum] : [0.1978, 0.4683];
      const far = value - at[i];
      if (Math.abs(far) >= 0.1 && Math.sign(far) !== way[i] && Math.min(value, at[i]) < 0.8) {
        way[i] = Math.sign(far);
        at[i] = value;
        light[i].push(f);
      } else if (way[i] * far > 0) at[i] = value;
      if (saturated === was[i]) { colour[i * 2] = u; colour[i * 2 + 1] = v; } else if (Math.hypot(u - colour[i * 2], v - colour[i * 2 + 1]) > 0.2) {
        was[i] = saturated;
        colour[i * 2] = u;
        colour[i * 2 + 1] = v;
        red[i].push(f);
      }
    }
  }
  return { light, red };
}

/** The most changes in any second that a quarter of some field made, when that second began, and where. */
function worst(lists) {
  const starts = [...new Set(lists.flat())].sort((a, b) => a - b);
  const count = new Uint8Array(CELLS);
  const sums = new Int32Array((WIDE + 1) * (TALL + 1));
  let [most, from] = [0, 0];
  for (const start of starts) {
    let top = 0;
    for (let i = 0; i < CELLS; i += 1) {
      let n = 0;
      for (const f of lists[i]) if (f >= start && f < start + FPS) n += 1;
      count[i] = n;
      if (n > top) top = n;
    }
    for (let level = most + 1; level <= top; level += 1) {
      for (let y = 0; y < TALL; y += 1) {
        let row = 0;
        for (let x = 0; x < WIDE; x += 1) {
          if (count[y * WIDE + x] >= level) row += 1;
          sums[(y + 1) * (WIDE + 1) + x + 1] = sums[y * (WIDE + 1) + x + 1] + row;
        }
      }
      let found = false;
      for (let y = 0; y + FIELD[1] <= TALL && !found; y += 1) {
        for (let x = 0; x + FIELD[0] <= WIDE && !found; x += 1) {
          const [a, b] = [y * (WIDE + 1) + x, (y + FIELD[1]) * (WIDE + 1) + x];
          found = sums[b + FIELD[0]] - sums[b] - sums[a + FIELD[0]] + sums[a] >= ENOUGH;
        }
      }
      if (!found) break;
      [most, from] = [level, start];
    }
  }
  return { most, from };
}

/** What a film of see-through pictures shows: the worst of over black and over white. */
function count(pictures) {
  const raw = execFileSync('ffmpeg', ['-v', 'error', '-f', 'image2pipe', '-c:v', 'png', '-i', '-', '-f', 'rawvideo', '-pix_fmt', 'rgba', '-'],
    { input: Buffer.concat(pictures), maxBuffer: 2 ** 31 - 1 });
  const found = { light: { most: 0, from: 0 }, red: { most: 0, from: 0 } };
  for (const ground of [0, 255]) {
    const lists = changes(raw, pictures.length, ground);
    for (const kind of ['light', 'red']) {
      const here = worst(lists[kind]);
      if (here.most > found[kind].most) found[kind] = { ...here, ground, where: lists[kind] };
    }
  }
  return found;
}

/** For whoever mends the row: the worst second as a sheet, and a map of the places that change in it. */
function show(folder, name, pictures, { from, most, where, ground }) {
  mkdirSync(folder, { recursive: true });
  const second = pictures.slice(from, from + FPS + 2).filter((_, i) => i % 2 === 0);
  const colour = ground ? 'white' : 'black';
  execFileSync('ffmpeg', ['-v', 'error', '-y', '-f', 'image2pipe', '-c:v', 'png', '-i', '-', '-f', 'lavfi', '-i', `color=c=${colour}:s=${BIG_WIDE}x${BIG_TALL}`,
    '-filter_complex', `[1][0]overlay=format=auto:shortest=1,tile=4x4:padding=3:color=lime`, '-frames:v', '1', join(folder, `${name}.png`)],
  { input: Buffer.concat(second) });
  const map = Buffer.from(Uint8Array.from(where, (list) => Math.min(255, 40 * list.filter((f) => f >= from && f < from + FPS).length)));
  execFileSync('ffmpeg', ['-v', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', 'gray', '-s', `${WIDE}x${TALL}`, '-i', '-', '-vf', `scale=${BIG_WIDE * 2}:${BIG_TALL * 2}:flags=neighbor`, '-frames:v', '1', join(folder, `${name}-where.png`)],
    { input: map });
  return most;
}

/** A row played as the gallery plays it, one picture a frame, see-through, a quarter as wide as the stage. */
async function filmRow(tab, camera, address) {
  await tab.goto(address);
  await tab.evaluate(() => window.ready);
  const pictures = [];
  for (let f = 0; f < LONGEST; f += 1) {
    const busy = await tab.evaluate(async (ms) => { await window.step(ms); return window.player.busy; }, 1000 / FPS);
    const { data } = await camera.send('Page.captureScreenshot', { format: 'png', optimizeForSpeed: true, clip: { x: 0, y: 0, width: 1440, height: 900, scale: 0.25 } });
    pictures.push(Buffer.from(data, 'base64'));
    if (!busy) break;
  }
  return { pictures, held: await tab.evaluate(() => window.player.held) };
}

/** An effect alone: its own canvas, without the desktop under it. */
async function filmEffect(tab, address, frames) {
  await tab.goto(address);
  await tab.evaluate(() => window.ready);
  const pictures = [];
  for (let f = 0; f < frames; f += 1) {
    const shot = await tab.evaluate((ms) => {
      window.step(ms);
      // Halved twice, so that each small point is the mean of those it stands for. Read at once, while it is there.
      window.sheets ??= [2, 4].map((by) => Object.assign(document.createElement('canvas'), { width: 1440 / by, height: 900 / by }));
      let from = document.getElementById('stage');
      for (const sheet of window.sheets) {
        const pen = sheet.getContext('2d');
        pen.clearRect(0, 0, sheet.width, sheet.height);
        pen.imageSmoothingQuality = 'high';
        pen.drawImage(from, 0, 0, sheet.width, sheet.height);
        from = sheet;
      }
      return from.toDataURL().slice(22);
    }, 1000 / FPS);
    pictures.push(Buffer.from(shot, 'base64'));
  }
  return { pictures };
}

/** One effect, six ways: as it is, everything at its least, at its most and three quarters up, in a tiny and a huge box. */
function ways(row) {
  const settings = Object.entries(row.settings ?? {});
  const all = (share) => JSON.stringify(Object.fromEntries(settings.map(([key, rule]) => [key,
    rule.choices ? rule.choices[Math.round(share * (rule.choices.length - 1))] : rule.least + share * (rule.most - rule.least)])));
  // the spot in the middle: there the box's corners are nearest, so what grows from it covers the most
  const middle = { at: '0.5,0.5' };
  return {
    own: {},
    least: { with: all(0), many: 1, speed: 0 },
    most: { with: all(1), many: 400, speed: 4, ...middle },
    between: { with: all(0.75), many: 40, speed: 2, ...middle },
    'tiny box': { box: '0.46,0.45,0.07,0.08' },
    'huge box': { box: '-0.5,-0.5,2,2' },
  };
}

/** What was asked for, as one job each. */
function jobs(asked) {
  const rows = readdirSync(join(tool, 'read-data/packs')).filter((file) => file.endsWith('.json'))
    .flatMap((file) => Object.keys(read(`read-data/packs/${file}`)).map((id) => `${file}#${id}`));
  if (!asked.length) return rows.map((row) => ({ row }));
  return asked.flatMap((one) => {
    const [, name, exact] = /^effect:([^&]*)&?(.*)$/.exec(one) ?? [];
    if (one === 'effects') return Object.keys(effects).flatMap((effect) => jobs([`effect:${effect}`]));
    if (name === undefined) {
      const found = rows.filter((row) => row === one || row.startsWith(`${one}#`) || row.endsWith(`#${one}`));
      if (!found.length) throw new Error(`No such row: ${one}. A row is named like games.json#tug.`);
      return found.map((row) => ({ row }));
    }
    const row = effects[name];
    if (!row) throw new Error(`There is no effect “${name}”.`);
    return Object.entries(exact ? { asked: Object.fromEntries(new URLSearchParams(exact)) } : ways(row))
      .map(([way, query]) => ({ effect: name, way, query }));
  });
}

const { values, positionals } = parseArgs({ allowPositionals: true, options: { tabs: { type: 'string', default: '4' }, look: { type: 'string' } } });
let todo;
try { todo = jobs(positionals); } catch (error) { console.error(error.message); process.exit(2); }
const many = todo.length;
const over = (of) => of.light.most > MOST.light || of.red.most > MOST.red;
const said = (of) => `${of.light.most} changes, red ${of.red.most}`;
const look = (name, pictures, of) => { if (values.look && over(of)) show(values.look, name.replace(/\W+/g, '-'), pictures, of.light.most > MOST.light ? of.light : of.red); };

const door = await serve();
// Not waiting for a screen that isn't there makes each picture twice as quick.
const app = await playwright.chromium.launch({ args: ['--use-angle=metal', '--enable-gpu', '--ignore-gpu-blocklist', '--disable-frame-rate-limit', '--disable-gpu-vsync'] });
const wrong = [];
const started = Date.now();
try {
  await Promise.all(Array.from({ length: Math.min(Number(values.tabs), todo.length) }, async () => {
    const tab = await app.newPage({ viewport: { width: 1440, height: 900 } });
    let now = '';
    tab.on('pageerror', (error) => wrong.push(`${now}: the page complains: ${String(error).slice(0, 200)}`));
    tab.on('console', (line) => { if (line.type() === 'error') wrong.push(`${now}: the page complains: ${line.text().slice(0, 200)}`); });
    const camera = await tab.context().newCDPSession(tab);
    await camera.send('Emulation.setDefaultBackgroundColorOverride', { color: { r: 0, g: 0, b: 0, a: 0 } });
    while (todo.length) {
      const { row, effect, way, query } = todo.shift();
      if (effect) {
        now = `effect:${effect} (${way})`;
        const lasts = Math.min(12000, Math.max(effects[effect].ms ?? 4000, (effects[effect].in ?? 0) + (effects[effect].out ?? 0) + 1000));
        const hand = effects[effect].traces ? { pen: 1 } : effects[effect].pointer ? { pointer: 1 } : {};
        const { pictures } = await filmEffect(tab, `${door.at}test/effects.html?${new URLSearchParams({ effect, for: lasts, ...query, ...hand })}`, Math.ceil((lasts + 500) / (1000 / FPS)));
        const own = count(pictures);
        look(`effect-${effect}-${way}`, pictures, own);
        if (over(own)) wrong.push(`${now}: ${said(own)}`);
        console.log(`${over(own) ? 'OVER    ' : 'fine    '} ${`effect:${effect}`.padEnd(44)} ${way.padEnd(9)} ${said(own)}`);
        continue;
      }
      now = row;
      const address = `${door.at}show/gallery.html?row=${encodeURIComponent(`read-data/packs/${row}`)}&bare&hand&seed=1`;
      const guarded = await filmRow(tab, camera, address);
      const seen = count(guarded.pictures);
      // Not held, so what was filmed is the row as it is.
      const bare = guarded.held ? await filmRow(tab, camera, `${address}&unguarded`) : guarded;
      const own = guarded.held ? count(bare.pictures) : seen;
      look(row, bare.pictures, own);
      if (over(seen)) wrong.push(`${row}: gets past the guard: ${said(seen)}`);
      if (guarded.held && !over(own)) wrong.push(`${row}: held ${guarded.held} frames for nothing: ${said(own)} in a second at most`);
      const word = over(seen) ? 'THROUGH ' : guarded.held ? (over(own) ? 'held    ' : 'IN VAIN ') : 'fine    ';
      console.log(`${word} ${row.padEnd(44)} by itself ${said(own)}${guarded.held ? `; held ${guarded.held} frames, then ${said(seen)}` : ''}`);
    }
    await tab.close();
  }));
} finally { await app.close(); door.close(); }
console.log(`\n${many} played in ${Math.round((Date.now() - started) / 1000)} s. ${wrong.length ? `${wrong.length} wrong:` : 'All as they should be.'}`);
for (const line of wrong) console.log(`  ${line}`);
process.exit(wrong.length ? 1 : 0);
