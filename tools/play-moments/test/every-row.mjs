#!/usr/bin/env node
// Plays every ready-made moment from its first to its last frame, on the page an app loads (show/moments.html), in a
// hidden browser with a clock set by hand, and writes down what happened. A simple hand does what a person would: it
// taps the things, wipes, shakes, presses keys, and says what the row waits for, until the moment ends.
//
//   node test/every-row.mjs [rows…] [--tabs 3] [--out folder] [--browser webkit] [--faces folder]
//   node test/every-row.mjs --report [--out folder] [--flashes rows-10.txt] [--plan CSSOT.md] [--said verdicts.json] [--proof folder]
//
// `--faces` is a folder of `<name>.png`: the pictures an app hands over for the people a moment shows (`face:<name>`).
// A row with a `goodbye` is one that stays: it is watched coming, left alone to be worked beside, then ended or switched
// off, and its `home` says how much of the screen and of the windows it covers in between.
// A row is named like test/flashes.mjs names it: `games.json#tug`, `wins.json`, `cha-ching`. The folder gets for each
// moment a strip `<id>.webp` (the fullest frame, and eight from first to last) and `rows/<id>.jsonl` (the numbers).
// `--report` joins the numbers, the flash counts of test/flashes.mjs and what somebody who looked said about them into
// every-row.json, every-row.md and one page of all strips. What it can't know by itself, it takes from `--said`.
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';

const tool = dirname(dirname(fileURLToPath(import.meta.url)));
const read = (path) => JSON.parse(readFileSync(resolve(tool, path)));
const PACKS = readdirSync(join(tool, 'read-data/packs')).filter((file) => file.endsWith('.json')).sort();
const rows = PACKS.flatMap((file) => Object.entries(read(`read-data/packs/${file}`).rows)
  .map(([id, row]) => ({ id, pack: file.slice(0, -5), at: `${file}#${id}`, row: { id, ...row } })));

const { values, positionals } = parseArgs({ allowPositionals: true, options: {
  tabs: { type: 'string', default: '3' }, out: { type: 'string', default: '/tmp/moments/films/every-row' }, browser: { type: 'string', default: 'chromium' },
  faces: { type: 'string' }, report: { type: 'boolean' }, flashes: { type: 'string' }, plan: { type: 'string' }, said: { type: 'string' }, proof: { type: 'string' },
} });
const out = resolve(values.out);
/** What a host hands over for the people: `{"face:Juno": address}`, for every row. */
const PIECES = Object.fromEntries(values.faces ? readdirSync(resolve(values.faces)).filter((file) => file.endsWith('.png'))
  .map((file) => [`face:${file.slice(0, -4)}`, `data:image/png;base64,${readFileSync(join(resolve(values.faces), file)).toString('base64')}`]) : []);
/** A row that stays: the first moment, then the home nobody touches, then the hand, then the end. */
const [OPENING, ALONE, HOME] = [6000, 15000, 22000];

// The window is small and the stage draws itself smaller to fit, so it still thinks in the points of a normal screen.
const [WIDE, TALL, SCALE] = [960, 600, 2 / 3];
const TICK = 50;            // ms of the moment for each picture the player draws
const SHOT = 500;           // ms between two frames that are kept
const EMOJI = /\p{Extended_Pictographic}|\p{Regional_Indicator}|[#*0-9]️?⃣/u;
const HAND = ['tap', 'hold', 'flick', 'let-go', 'key', 'close', 'shake', 'wipe', 'said', 'typed', 'gesture'];
const INSIDE = ['touch', 'lands', 'leaves', 'finished', 'count'];
/** What the app knows and hands in when a row starts. */
const FACTS = { unread: 7, waiting: 2, working: 3, here: 4, streak: 6, hour: 21, day: 'Thursday', date: '24 December' };
const FRIENDS = ['You', 'Juno', 'Pax', 'Wren', 'Ode', 'Sam', 'Kit', 'Noor'];
/** Where things can stand: two windows, the second one in front, in the points of the window we film. */
const WINDOWS = [[77, 96, 365, 372], [499, 180, 384, 312]];

const triggersOf = (row) => (row.while ?? []).flatMap((one) => [one.when].flat().filter(Boolean));
const stepsOf = (value, found = []) => {
  if (Array.isArray(value)) value.forEach((one) => stepsOf(one, found));
  else if (value && typeof value === 'object') { found.push(value); Object.values(value).forEach((one) => stepsOf(one, found)); }
  return found;
};

/* Runs in the browser before the page does: the page finds an app to talk to, as in xDive, and what the core tells the
 * player is written down beside it. */
function listen() {
  window.__said = [];
  window.__core = [];
  window.__next = null;
  window.webkit = { messageHandlers: { moments: { postMessage: (what) => window.__said.push(JSON.parse(JSON.stringify(what))) } } };
  const parse = JSON.parse;
  JSON.parse = function (...given) {
    const found = parse.apply(this, given);
    if (found && typeof found === 'object' && found.ok !== undefined) {
      if (Array.isArray(found.out)) window.__core.push(...found.out);
      if (found.next !== undefined) window.__next = found.next;
      if (found.ok === false) window.__core.push({ c: 'refused', words: found.words });
    }
    return found;
  };
}

/** One moment from its first to its last frame. `tab` is fresh, `dark` takes pictures of it. */
async function play(tab, camera, { row }) {
  const listens = triggersOf(row);
  const ends = row.ends ?? [];
  const together = row.who === 'together';
  const people = together ? FRIENDS.slice(0, Math.max(2, row.people?.[0] ?? 1)) : undefined;
  const about = { pieces: new Map(), sounds: [], words: new Set(), ended: [], taps: [], wants: {}, apps: [], tells: [], counts: {}, shows: 0, refused: [] };
  const shots = [];
  const costs = [];
  let clock = 0;
  let next = null;
  let shotAt = 0;
  let over = null;
  let handEnds = false;       // whether the hand has begun to do what ends it
  let closing = null;         // when a row that stays began to end

  /** The part of the window a piece covers, when the core says it: what a wipe has to go over. */
  const areaOf = ({ box, at, size }) => {
    if (box) return box.map((points) => points * SCALE);
    if (at && size?.[1]) return [at[0] - size[0] / 2, at[1] - size[1] / 2, size[0], size[1]].map((points) => points * SCALE);
    return undefined;
  };

  const take = ({ said, core }) => {
    for (const one of core) {
      if (one.c === 'show' || one.c === 'pick') {
        about.shows += 1;
        about.pieces.set(one.piece, { piece: one.piece, run: one.run, thing: one.thing ?? one.name, name: one.name, kind: one.kind ?? (one.c === 'pick' ? 'pick' : one.words === undefined ? 'picture' : 'words'), born: clock, area: areaOf(one) });
        if (one.words !== undefined) about.words.add(String(one.words));
        if (one.names) about.words.add(`choice of: ${one.names.join(' | ')}`);
        if (['picture', 'face', 'model', 'live'].includes(about.pieces.get(one.piece).kind) || one.kind === 'card') about.pieces.get(one.piece).drawn = String(one.name ?? '');
      }
      if (one.c === 'change') {
        const piece = about.pieces.get(one.piece);
        if (one.words !== undefined) about.words.add(String(one.words));
        if (piece && one.into) piece.drawn = String(one.into).replace(/^picture:/, '');
        if (piece && one.name !== undefined) piece.drawn = piece.name = String(one.name);
        if (piece?.drawn !== undefined) about.sounds.push({ c: 'drawn', kind: piece.kind, name: piece.drawn });
      }
      if (one.c === 'show' && about.pieces.get(one.piece).drawn !== undefined) about.sounds.push({ c: 'drawn', kind: about.pieces.get(one.piece).kind, name: about.pieces.get(one.piece).drawn });
      if (one.c === 'leave' && about.pieces.has(one.piece)) about.pieces.get(one.piece).gone = true;
      if (one.c === 'refused') about.refused.push(one.words);
    }
    for (const one of said) {
      if (one.c === 'sound') about.sounds.push({ c: 'sound', kind: one.kind ?? 'sound', name: one.name, file: one.file, at: clock });
      if (one.c === 'say') about.words.add(`said aloud: ${one.words}`);
      if (one.c === 'taps') about.taps = one.boxes;
      if (one.c === 'wants') about.wants = one;
      if (one.c === 'app') about.apps.push(`${one.thing}${one.move ? ` ${one.move}` : ''}${one.with ? ` ${Object.keys(one.with).join('+')}` : ''}${one.gone ? ' goes' : ''}`);
      if (one.c === 'tell') about.tells.push(one.word);
      if (one.c === 'count') Object.assign(about.counts, one.boxes);
      if (one.c === 'ended') about.ended.push({ why: one.why, at: clock, left: one.left });
    }
    // The moment is over when the run that was started has ended, and nothing under its key goes on.
    const last = about.ended.at(-1);
    if (!over && last && last.left === 0) over = { ...last, byHand: handEnds };
  };

  const step = async (ms) => {
    const got = await tab.evaluate(async (time) => {
      const began = performance.now();
      await window.moments.step(time);
      // Reading one point back makes the graphics card finish, so its share of a frame is counted too.
      const one = (window.__one ??= Object.assign(document.createElement('canvas'), { width: 1, height: 1 })).getContext('2d', { willReadFrequently: true });
      for (const canvas of document.querySelectorAll('canvas')) if (canvas.width) { one.drawImage(canvas, 0, 0, 1, 1); one.getImageData(0, 0, 1, 1); }
      return { cost: performance.now() - began, said: window.__said.splice(0), core: window.__core.splice(0), next: window.__next };
    }, ms);
    clock += ms;
    next = got.next;
    if (ms <= TICK) costs.push(got.cost);
    take(got);
  };
  const shoot = async () => {
    const { data } = await camera.send('Page.captureScreenshot', { format: 'png', optimizeForSpeed: true });
    shots.push({ at: clock, png: data });
  };
  /** Lets the moment's time pass, keeping a frame now and then. */
  const pass = async (ms) => {
    for (let left = ms; left > 0 && !over;) {
      // While nothing moves and nothing is due for a while, time may go faster.
      const slice = Math.min(left, next > 1500 && clock > 6000 ? 250 : TICK);
      await step(slice);
      left -= slice;
      if (clock >= shotAt) {
        await shoot();
        shotAt = clock + (clock < 30000 ? SHOT : clock < 120000 ? 2000 : 30000);
      }
    }
  };

  const send = async (run) => { take(await tab.evaluate(async (code) => { await eval(code); return { said: window.__said.splice(0), core: window.__core.splice(0) }; }, run)); };
  const hear = (event) => send(`window.moments.hear(${JSON.stringify(event)})`);
  const point = (x, y, down) => send(`window.moments.pointer({x:${x.toFixed(1)},y:${y.toFixed(1)},down:${down}})`);

  const names = (thing) => [thing].flat().flatMap((one) => (typeof one === 'string' && one.includes('{name}') ? (people ?? ['You']).map((who) => one.replace('{name}', who)) : [one]));
  const living = () => [...about.pieces.values()].filter((piece) => !piece.gone);
  const matching = (wanted) => living().filter((piece) => wanted === undefined || names(wanted).some((one) => piece.thing === one || piece.name === one || `picture:${piece.name}` === one));
  /** The boxes that take a press now, of the thing asked for. A tap that would end it too soon is left out. */
  const boxes = (wanted) => {
    const keys = new Set(matching(wanted).map((piece) => piece.piece));
    const ending = wanted === undefined && !handEnds ? new Set(ends.filter((one) => one.on === 'tap' && one.if?.thing).flatMap((one) => matching(one.if.thing)).map((piece) => piece.piece)) : new Set();
    return about.taps.filter(({ piece }) => (wanted === undefined || keys.has(piece)) && !ending.has(piece))
      .filter(({ box: [x, y, w, h] }) => x + w / 2 > 0 && x + w / 2 < WIDE && y + h / 2 > 0 && y + h / 2 < TALL);
  };

  let turn = 0;
  let pointed = [WIDE / 2, TALL / 2];
  const glide = async (x, y, down = false, parts = 3) => {
    const [ax, ay] = pointed;
    for (let i = 1; i <= parts; i += 1) {
      pointed = [ax + ((x - ax) * i) / parts, ay + ((y - ay) * i) / parts];
      await point(...pointed, down);
      await step(TICK);
    }
  };

  /** The event that the trigger would answer, as a test press makes it. */
  const eventOf = (trigger) => tab.evaluate(async (one) => {
    window.__trial ??= (await import('./stage.mjs')).trial;
    window.__events ??= (await (await fetch('../built-stored-bytes/data.json')).json()).events;
    const event = window.__trial({ when: [one] }, window.__events);
    delete event.test;
    return event;
  }, trigger);

  /** One thing the hand does about one thing the row listens for. */
  async function act(trigger) {
    const { on } = trigger;
    const wanted = trigger.if?.thing;
    const mine = !together || turn % 5 !== 4;
    if (['tap', 'hold', 'flick', 'let-go', 'close'].includes(on)) {
      const found = boxes(wanted);
      const box = found[turn % Math.max(1, found.length)];
      const piece = box ? about.pieces.get(box.piece) : matching(wanted).at(turn % Math.max(1, matching(wanted).length));
      if (!piece) return false;
      if (!box || !mine) {
        if (!box && wanted === undefined) return false;
        await hear({ on, thing: piece.thing, piece: piece.piece, run: piece.run, name: mine ? 'You' : people[1], ...(on === 'flick' && { way: [900, -500] }), ...((on === 'hold' || on === 'let-go') && { held: 900 }) });
        return true;
      }
      const [x, y, w, h] = box.box;
      const [mx, my] = on === 'close' ? [x + w - 9, y + 9] : [x + w / 2, y + h / 2];
      await point(mx, my, false);
      await point(mx, my, true);
      pointed = [mx, my];
      if (on === 'hold' || on === 'let-go') await pass(800);
      else await step(TICK);
      if (on === 'flick') {
        for (let i = 1; i <= 3; i += 1) { await point(mx + 70 * i, my - 40 * i, true); await step(16); }
        pointed = [mx + 210, my - 120];
      }
      await point(...pointed, false);
      return true;
    }
    if (on === 'shake') {
      for (let i = 0; i < 9 && !over; i += 1) { await point(WIDE / 2 + (i % 2 ? 110 : -110), TALL / 2, false); await step(TICK); }
      pointed = [WIDE / 2, TALL / 2];
      return true;
    }
    if (on === 'wipe') {
      // To and fro over the whole of what is to be wiped, the button down, as fast as a hand goes.
      const what = matching(wanted).at(-1);
      const [left, top, wide, tall] = what?.area ?? [0, 0, WIDE, TALL];
      await point(left + 4, top + 4, false);
      for (let line = 0; line < 9 && !over; line += 1) {
        const y = top + (tall * (line + 0.5)) / 9;
        const xs = [0.02, 0.26, 0.5, 0.74, 0.98].map((x) => left + wide * (line % 2 ? 1 - x : x));
        await send(xs.map((x) => `window.moments.pointer({x:${x.toFixed(1)},y:${y.toFixed(1)},down:true});`).join(''));
        await step(TICK);
      }
      pointed = [left + wide / 2, top + tall / 2];
      await point(...pointed, false);
      return true;
    }
    if (on === 'key') {
      const event = await eventOf(trigger);
      if (about.wants.keys) { await send(`window.moments.key(${JSON.stringify(event.key)}, true)`); await step(TICK); await send(`window.moments.key(${JSON.stringify(event.key)}, false)`); }
      else await hear(event);
      return true;
    }
    const event = await eventOf(trigger);
    if (event.name !== undefined && together) event.name = people[turn % people.length];
    // A count that is heard by its total goes up each time.
    if (typeof event.total === 'number' && !trigger.if?.total) event.total += turn * 10;
    await hear(event);
    return true;
  }

  // With others, the hand keeps mostly to one thing, or nobody would ever pull ahead and win.
  const chosen = () => (!together || turn % 4 === 3 ? turn : 0);

  // ---- Start ----

  const first = row.when?.[0];
  const needsName = !first && /\{name\b/.test(JSON.stringify(row));
  const run = await tab.evaluate(async ([given, more]) => {
    try {
      return { run: await window.moments.play(given, more), said: window.__said.splice(0), core: window.__core.splice(0) };
    } catch (error) { return { failed: String(error.message ?? error), said: [], core: [] }; }
  }, [row, { key: 'm', test: true, own: true, facts: FACTS, people, pieces: PIECES, ...(needsName && { event: { on: 'tap', name: 'Juno', test: true } }) }]);
  take(run);
  if (run.failed) return { failed: run.failed, about, shots, costs, clock, over };
  await send(`window.moments.ground(${JSON.stringify(WINDOWS)}); window.moments.front_window(${JSON.stringify(WINDOWS[1])})`);
  await step(0);
  await pass(300);
  await shoot();
  shotAt = clock + SHOT;

  // ---- While it runs ----

  const during = listens.filter((trigger) => !INSIDE.includes(trigger.on) && !ends.some((one) => one.on === trigger.on && !HAND.includes(one.on)));
  const played = together || listens.some((trigger) => ['tap', 'count', 'touch', 'key'].includes(trigger.on));
  const lasts = run.said.find((one) => one.c === 'lasts')?.ms ?? null;
  const stays = !!row.goodbye;
  const playFor = stays ? HOME : lasts !== null ? Math.min(lasts + 3000, 60000) : played ? 45000 : during.length ? 26000 : 14000;
  let acted = 0;
  let quiet = 0;
  if (stays) await pass(ALONE - clock);
  while (!over && clock < playFor) {
    const before = about.shows + about.sounds.length;
    const busy = boxes(undefined).length;
    await pass(acted ? (busy > 3 ? 250 : 650) : 1200);
    if (over) break;
    if (about.wants.pointer && turn % 2 === 0) {
      // A slow round over the screen, so that what follows, flees or is steered has somebody to answer.
      const t = clock / 2600;
      await glide(WIDE / 2 + WIDE * 0.42 * Math.sin(t), TALL / 2 + TALL * 0.4 * Math.sin(t * 1.7), false, 6);
    }
    for (let i = 0; i < during.length && !over; i += 1) {
      if (await act(during[(chosen() + i) % during.length])) { acted += 1; break; }
    }
    if (about.wants.keys && !during.some((one) => one.on === 'key')) {
      const name = ['ArrowLeft', 'ArrowUp', 'ArrowRight', 'ArrowDown', ' '][turn % 5];
      await send(`window.moments.key(${JSON.stringify(name)}, true)`);
      await pass(200);
      await send(`window.moments.key(${JSON.stringify(name)}, false)`);
    }
    turn += 1;
    quiet = about.shows + about.sounds.length === before ? quiet + 1 : 0;
  }

  // ---- What ends it ----

  if (stays && !over) closing = clock;

  for (const trigger of ends) {
    if (over) break;
    if (INSIDE.includes(trigger.on)) continue;
    handEnds = true;
    for (let tries = 0; tries < 3 && !over; tries += 1) {
      await act(trigger);
      turn += 1;
      await pass(2500);
    }
  }
  // What none of those ended is switched off, as a person does from the app.
  if (!over && stays) {
    about.switched = true;
    handEnds = true;
    await send('window.moments.end()');
    await pass(12000);
  }
  // A count that ends it may need more of the same taps.
  if (!over && !stays && ends.some((one) => INSIDE.includes(one.on))) {
    for (const until = clock + 45000; !over && clock < until;) {
      for (let i = 0; i < during.length && !over; i += 1) if (await act(during[(chosen() + i) % during.length])) break;
      turn += 1;
      await pass(about.taps.length > 3 ? 250 : 900);
    }
  }
  if (!over) await pass(8000);
  // A row that still listens may show nothing for thirty seconds before the core calls it over.
  for (let i = 0; !over && i < 35 && !about.taps.length && !living().length; i += 1) await pass(1000);
  // What counts in minutes, or waits for tomorrow, is let run on without anybody.
  const slow = stepsOf([row.do, row.while]).some((one) => one.every >= 10000 || one.at >= 30000);
  if (!over && slow && ends.length) {
    for (let i = 0; !over && i < 1800; i += 1) {
      await step(1000);
      if (i % 30 === 0) await shoot();
    }
  }
  const stayed = !over;
  if (stayed) {
    await shoot();
    await send('window.moments.stop()');
    await step(TICK);
  }
  await step(TICK);
  await shoot();
  return { about, shots, costs, clock, over, stayed, lasts, closing };
}

/* Runs in the browser: the desktop behind, the numbers of what was seen, and the strip. */
function board({ WIDE, TALL, WINDOWS }) {
  const canvas = new OffscreenCanvas(1, 1);
  const bitmap = async (png) => createImageBitmap(await (await fetch(`data:image/png;base64,${png}`)).blob());
  const [SMALL_WIDE, SMALL_TALL] = [WIDE / 4, TALL / 4];
  window.strip = async ({ desk, shots, title, words, note, stays }) => {
    canvas.width = SMALL_WIDE;
    canvas.height = SMALL_TALL;
    const small = canvas.getContext('2d', { willReadFrequently: true });
    const seen = [];
    let union = null;
    for (const shot of shots) {
      shot.picture = await bitmap(shot.png);
      small.clearRect(0, 0, SMALL_WIDE, SMALL_TALL);
      small.drawImage(shot.picture, 0, 0, SMALL_WIDE, SMALL_TALL);
      const bytes = small.getImageData(0, 0, SMALL_WIDE, SMALL_TALL).data;
      let [count, weight, left, top, right, bottom] = [0, 0, SMALL_WIDE, SMALL_TALL, 0, 0];
      for (let y = 0; y < SMALL_TALL; y += 1) {
        for (let x = 0; x < SMALL_WIDE; x += 1) {
          const alpha = bytes[(y * SMALL_WIDE + x) * 4 + 3];
          weight += alpha;
          if (alpha < 40) continue;
          count += 1;
          [left, top, right, bottom] = [Math.min(left, x), Math.min(top, y), Math.max(right, x), Math.max(bottom, y)];
        }
      }
      shot.share = count / (SMALL_WIDE * SMALL_TALL);
      if (stays) {
        // What lies over the windows, where the text is: things that can be made out, and a veil however thin.
        let [over, veil, all] = [0, 0, 0];
        for (const [x, y, w, h] of WINDOWS) {
          const data = small.getImageData(x / 4, y / 4, w / 4, h / 4).data;
          for (let i = 3; i < data.length; i += 4) { all += 1; veil += data[i]; if (data[i] >= 100) over += 1; }
        }
        [shot.over, shot.veil] = [over / all, veil / (255 * all)];
      }
      // A veil over everything counts for less than things that can be made out.
      shot.full = Math.min(shot.share, 0.45) + weight / (255 * SMALL_WIDE * SMALL_TALL) * 0.3;
      if (count > 6) {
        seen.push(shot);
        union = union ? [Math.min(union[0], left), Math.min(union[1], top), Math.max(union[2], right), Math.max(union[3], bottom)] : [left, top, right, bottom];
      }
    }
    const fullest = seen.reduce((best, shot) => (shot.full > (best?.full ?? -1) ? shot : best), null) ?? shots[0];
    // Eight from the first thing seen to the last.
    const from = shots.indexOf(seen[0] ?? shots[0]);
    const to = shots.indexOf(seen.at(-1) ?? shots.at(-1));
    let eight = Array.from({ length: 8 }, (_, i) => shots[Math.round(from + ((to - from) * i) / 7)]);
    // A row that stays: five frames of the first moment, three of the home, four of the end.
    const near = (time) => shots.reduce((best, shot) => (Math.abs(shot.at - time) < Math.abs(best.at - time) ? shot : best), shots[0]);
    if (stays?.closing) {
      const { opening, closing } = stays;
      const end = shots.at(-1).at;
      eight = [500, 1400, 2500, 3500, 4600, opening + 1000, (opening + closing) / 2, closing - 500,
        closing + 600, closing + 1600, closing + 2800, Math.min(end, closing + 4200)].map(near);
    }
    // Each picture's time stands under it, where it hides nothing of a corner.
    const UNDER = 16;
    const sheet = new OffscreenCanvas(WIDE, 46 + TALL + UNDER + (SMALL_TALL + UNDER) * Math.ceil(eight.length / 4));
    const pen = sheet.getContext('2d');
    pen.fillStyle = '#14161b';
    pen.fillRect(0, 0, sheet.width, sheet.height);
    pen.fillStyle = '#fff';
    pen.font = '600 17px system-ui';
    pen.fillText(title, 10, 19, WIDE - 20);
    pen.fillStyle = '#c9c4b8';
    pen.font = '14px system-ui';
    pen.fillText(`${words}${note}`, 10, 38, WIDE - 20);
    const behind = await bitmap(desk);
    const put = (shot, x, y, wide, tall) => {
      if (!shot) return;
      pen.drawImage(behind, x, y, wide, tall);
      pen.drawImage(shot.picture, x, y, wide, tall);
      pen.fillStyle = '#c9c4b8';
      pen.font = '12px system-ui';
      pen.fillText(`${(shot.at / 1000).toFixed(1)} s`, x + 5, y + tall + 12);
      pen.strokeStyle = '#000';
      pen.strokeRect(x + 0.5, y + 0.5, wide - 1, tall - 1);
    };
    put(fullest, 0, 46, WIDE, TALL);
    eight.forEach((shot, i) => put(shot, (i % 4) * SMALL_WIDE, 46 + TALL + UNDER + Math.floor(i / 4) * (SMALL_TALL + UNDER), SMALL_WIDE, SMALL_TALL));
    const blob = await sheet.convertToBlob({ type: 'image/webp', quality: 0.82 });
    const bytes = new Uint8Array(await blob.arrayBuffer());
    let text = '';
    for (let i = 0; i < bytes.length; i += 0x8000) text += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
    const share = Math.max(0, ...seen.map((shot) => shot.share));
    shots.forEach((shot) => shot.picture.close());
    // The home, from the end of the first moment until the hand came.
    const alone = stays ? shots.filter((shot) => shot.at >= stays.opening + 1000 && shot.at <= stays.alone) : [];
    const most = (key) => Math.round(Math.max(0, ...alone.map((shot) => shot[key])) * 1000) / 1000;
    return {
      ...(alone.length && { home: { seen: most('share'), over_windows: most('over'), veil: most('veil') } }),
      webp: btoa(text), share: Math.round(share * 1000) / 1000, frames: seen.length, of: shots.length,
      box: union && [union[0] / SMALL_WIDE, union[1] / SMALL_TALL, (union[2] - union[0] + 1) / SMALL_WIDE, (union[3] - union[1] + 1) / SMALL_TALL].map((n) => Math.round(n * 100) / 100),
    };
  };
}

/** The drawn desktop a moment is seen over, the same as show/gallery.html has. */
const DESK = `<style>html,body{margin:0;width:${WIDE}px;height:${TALL}px;overflow:hidden;background:#7f9bb5;font:9px system-ui;color:#23211e}
div{position:absolute;box-sizing:border-box}.p{background:#fbfaf7;border-radius:8px;box-shadow:0 12px 30px #0000004d;padding-top:30px}.p b{display:block;height:6px;margin:10px 15px;border-radius:4px;background:#23211e26}
.p i{position:absolute;top:8px;width:8px;height:8px;border-radius:4px}.p u{position:absolute;left:48px;top:6px;text-decoration:none;font-weight:600}</style>
<div style="left:0;top:0;width:100%;height:18px;background:#ffffffb3;padding:3px 11px;font-weight:600">Editor&nbsp;&nbsp;&nbsp;File&nbsp;&nbsp;&nbsp;Edit</div>
${WINDOWS.map(([x, y, w, h], n) => `<div class="p" style="left:${x}px;top:${y}px;width:${w}px;height:${h}px"><i style="left:9px;background:#ff5f57"></i><i style="left:22px;background:#febc2e"></i><i style="left:35px;background:#28c840"></i><u>${n ? 'main.rs' : 'Notes for Thursday'}</u>${Array.from({ length: Math.floor((h - 36) / 26) }, (_, i) => `<b style="width:${30 + ((i * 37 + n * 13) % 55)}%"></b>`).join('')}</div>`).join('')}
<div style="left:${WIDE / 2 - 130}px;bottom:5px;width:260px;height:40px;border-radius:12px;background:#ffffffb3">${['#e8643c', '#3b82f6', '#22a06b', '#f2b01e', '#8b5cf6', '#e5484d', '#64748b'].map((c, i) => `<div style="left:${9 + i * 36}px;top:6px;width:28px;height:28px;border-radius:7px;background:${c}"></div>`).join('')}</div>`;

/** Is the file of a sound that was asked for really there? */
const fileThere = ({ file, kind }) => !!file && (file.includes(':') || existsSync(join(tool, file.includes('/') ? file : `pieces/${kind}s/${file}`)));

/** What was found, in the words of the list. */
function numbers(found, { row, pack, at }, checked, pictures) {
  const { about, costs, over, stayed, clock } = found;
  const sounds = about.sounds.filter((one) => one.c === 'sound');
  const drawn = about.sounds.filter((one) => one.c === 'drawn');
  const missing = [
    ...drawn.filter(({ kind, name }) => !PIECES[`${kind}:${name}`]).filter(({ kind, name }) => (kind === 'face' || kind === 'live' || kind === 'model' ? !pictures[name] : !pictures[name] && (!EMOJI.test(name) || /[a-z]{2}/i.test(name)))).map(({ kind, name }) => `${kind}:${name || '(nothing)'}`),
    ...sounds.filter((one) => !fileThere(one)).map((one) => `${one.kind}:${one.name}`),
  ];
  const sorted = [...costs].sort((a, b) => a - b);
  return {
    id: row.id, pack, at, words: row.words,
    ...(found.failed && { failed: found.failed }),
    sounds: [...new Set(sounds.filter((one) => one.kind === 'sound').map((one) => one.name))],
    songs: [...new Set(sounds.filter((one) => one.kind === 'song').map((one) => one.name))],
    missing: [...new Set(missing)],
    unknown: [...checked.problems.map((one) => one.words), ...about.refused],
    waits: checked.waits ?? [],
    shown: [...about.words].slice(0, 40),
    app: [...new Set(about.apps)], tells: [...new Set(about.tells)], counts: about.counts, things: about.shows,
    end: found.failed ? 'did not start' : over && !stayed ? (about.switched ? 'switched off' : over.why === 'done' ? 'by itself' : over.why === 'ended' ? 'by its ends' : over.why) : 'never',
    by_hand: !stayed && !!over?.byHand, stayed: !!stayed, ms: Math.round((!stayed && over?.at) || clock), lasts: found.lasts ?? null,
    frame_ms: sorted.length ? { mean: Math.round((sorted.reduce((a, b) => a + b, 0) / sorted.length) * 10) / 10, p95: Math.round(sorted[Math.floor(sorted.length * 0.95)] * 10) / 10, worst: Math.round(sorted.at(-1)) } : null,
  };
}

async function film(todo) {
  const playwright = await import('playwright');
  const { serve } = await import('./film.mjs');
  const { openCore } = await import('../do-work/moments.mjs');
  const { joinData } = await import('../do-work/build.mjs');
  const data = joinData();
  const core = await openCore({ data });
  const all = Object.fromEntries(rows.map(({ id, row }) => [id, row]));
  mkdirSync(join(out, 'rows'), { recursive: true });
  const door = await serve();
  const args = values.browser === 'chromium' ? ['--use-angle=metal', '--enable-gpu', '--ignore-gpu-blocklist'] : [];
  const app = await playwright[values.browser].launch({ args });
  const started = Date.now();
  const failed = [];
  try {
    await Promise.all(Array.from({ length: Math.min(Number(values.tabs), todo.length) }, async () => {
      const paper = await app.newPage({ viewport: { width: WIDE, height: TALL } });
      await paper.setContent(DESK);
      const desk = (await paper.screenshot()).toString('base64');
      await paper.goto(`${door.at}read-data/places.json`);
      await paper.evaluate(board, { WIDE, TALL, WINDOWS });
      while (todo.length) {
        const one = todo.shift();
        const began = Date.now();
        const context = await app.newContext({ viewport: { width: WIDE, height: TALL } });
        const wrong = [];
        try {
          const tab = await context.newPage();
          tab.on('pageerror', (error) => wrong.push(String(error.stack ?? error).slice(0, 300)));
          tab.on('console', (line) => { if (line.type() === 'error' || line.type() === 'warning') wrong.push(line.text().slice(0, 200)); });
          tab.on('response', (answer) => { if (answer.status() >= 400 && !answer.url().endsWith('/favicon.ico')) wrong.push(`${answer.status()} ${answer.url().replace(door.at, '')}`); });
          await tab.addInitScript(listen);
          await tab.goto(`${door.at}show/moments.html?hand&me=You&seed=1&scale=${SCALE}`);
          await tab.waitForFunction(() => window.__said.some((said) => said.c === 'ready'));
          await tab.evaluate((moments) => window.moments.data({ moments }), all);
          await tab.evaluate(() => window.__said.splice(0));
          // Chromium has a quicker way to a picture; the other browsers take it as anybody would.
          const camera = values.browser === 'chromium' ? await context.newCDPSession(tab)
            : { send: async (what) => what === 'Page.captureScreenshot' && { data: (await tab.screenshot({ omitBackground: true })).toString('base64') } };
          await camera.send('Emulation.setDefaultBackgroundColorOverride', { color: { r: 0, g: 0, b: 0, a: 0 } });
          const found = await play(tab, camera, one);
          const said = numbers(found, one, core.check(one.row), data.pictures);
          const strip = await paper.evaluate((given) => window.strip(given), {
            desk, shots: found.shots, title: `${one.pack} / ${one.id} — ${one.row.name}`, words: one.row.words,
            stays: one.row.goodbye ? { opening: OPENING, alone: ALONE, closing: found.closing } : null,
            note: `   [${said.end}${said.by_hand ? ', the hand ended it' : ''}, ${(said.ms / 1000).toFixed(1)} s]`,
          });
          writeFileSync(join(out, `${one.id}.webp`), Buffer.from(strip.webp, 'base64'));
          delete strip.webp;
          const { home, ...seen } = strip;
          Object.assign(said, { ...(home && { home }), seen, strip: `${one.id}.webp`, complaints: [...new Set(wrong)].slice(0, 12), took_s: Math.round((Date.now() - began) / 1000) });
          writeFileSync(join(out, 'rows', `${one.id}.jsonl`), `${JSON.stringify(said)}\n`);
          console.log(`${one.at.padEnd(40)} ${said.end.padEnd(12)} ${String(Math.round(said.ms / 1000)).padStart(4)} s  seen ${String(Math.round(strip.share * 100)).padStart(3)}%  `
            + `sounds ${said.sounds.length}+${said.songs.length}  frame ${said.frame_ms?.mean}/${said.frame_ms?.p95} ms${said.missing.length ? `  MISSING ${said.missing.join(' ')}` : ''}`
            + `${said.unknown.length ? `  UNKNOWN ${said.unknown.join(' ')}` : ''}${said.complaints.length ? `  SAYS ${said.complaints[0]}` : ''}  (${said.took_s} s)`);
        } catch (error) {
          failed.push(`${one.at}: ${String(error.message ?? error).split('\n').slice(0, 3).join(' ')}`);
          console.log(`${one.at.padEnd(40)} BROKE ${failed.at(-1)}`);
        }
        await context.close();
      }
      await paper.close();
    }));
  } finally { await app.close(); door.close(); }
  console.log(`\n${rows.length} rows in the packs; this run took ${Math.round((Date.now() - started) / 1000)} s, ${failed.length} broke the run.`);
  process.exitCode = failed.length ? 1 : 0;
}

// ---- The list ----

/** The numbers of the 120 in the plan, by id. */
function planned(path) {
  const table = readFileSync(path, 'utf8').split(/^## 7\./m)[1].split(/^## 8\./m)[0];
  const slug = (name) => name.toLowerCase().normalize('NFD').replace(/\p{Mn}/gu, '').replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '');
  const other = { 20: 'big-buzzer', 25: 'golden-horns', 26: 'first-framed', 30: 'bug-on-my-screen', 33: 'mariachi', 68: 'three-drums', 92: 'icon-hat' };
  return Object.fromEntries([...table.matchAll(/^\| (\d+) \| ([^|]+?) \|/gm)].map(([, n, name]) => [other[n] ?? slug(name), { n: Number(n), name }]));
}

/** What test/flashes.mjs counted: changes of brightness in a second by itself, and what is left of them when guarded. */
function flashCounts(path) {
  const found = {};
  for (const line of readFileSync(path, 'utf8').split('\n')) {
    const [, id, changes, red, rest] = /^.{8}\s+\S+\.json#(\S+)\s+by itself (\d+) changes, red (\d+)(.*)$/.exec(line) ?? [];
    if (!id) continue;
    const [, held, then, redThen] = /held (\d+) frames, then (\d+) changes, red (\d+)/.exec(rest) ?? [];
    found[id] = { changes: Number(changes), red: Number(red), ...(held && { held: Number(held), shown_changes: Number(then), shown_red: Number(redThen) }) };
  }
  return found;
}

function report() {
  const plan = values.plan ? planned(values.plan) : {};
  const flashes = values.flashes ? flashCounts(values.flashes) : {};
  const looked = values.said && existsSync(values.said) ? read(resolve(values.said)) : {};
  const proof = resolve(values.proof ?? out);
  mkdirSync(proof, { recursive: true });
  const list = rows.map(({ id, pack }) => {
    const path = join(out, 'rows', `${id}.jsonl`);
    const found = existsSync(path) ? JSON.parse(readFileSync(path, 'utf8')) : null;
    const counted = flashes[id];
    const eyes = looked[id] ?? {};
    const reasons = [];
    if (!found) reasons.push('not tried');
    else {
      if (found.failed) reasons.push(found.failed);
      if (!found.seen.share && !found.sounds.length && !found.songs.length) reasons.push('nothing was seen or heard');
      if (found.missing.length) reasons.push(`missing: ${found.missing.join(', ')}`);
      if (found.unknown.length) reasons.push(found.unknown.join(' '));
    }
    const over = counted && ((counted.shown_changes ?? counted.changes) > 4 || (counted.shown_red ?? counted.red) > 3);
    if (over) reasons.push(`flashes ${counted.shown_changes ?? counted.changes} changes in a second`);
    const state = eyes.state ?? (found?.waits.length ? 'needs' : reasons.length ? 'mend' : 'runs');
    const missing = eyes.why ?? (state === 'needs' ? `needs: ${found.waits.join(', ')}` : reasons.join('; '));
    return {
      n: plan[id]?.n ?? null, id, pack, state, missing, ...(eyes.smallest && { smallest: eyes.smallest }), ...(eyes.note && { note: eyes.note }),
      strip: found ? join(out, found.strip) : null,
      numbers: found && { ...(found.home && { home: found.home }), end: found.end, by_hand: found.by_hand, ms: found.ms, seen: found.seen.share, box: found.seen.box, sounds: found.sounds, songs: found.songs, frame_ms: found.frame_ms, flashes: counted ?? null },
    };
  });
  const count = (some) => `${some.filter((one) => one.state === 'runs').length} run, ${some.filter((one) => one.state === 'mend').length} to mend, ${some.filter((one) => one.state === 'needs').length} need a part, of ${some.length}`;
  const extras = list.filter((one) => one.n !== null).sort((a, b) => a.n - b.n);
  const head = { extras: count(extras), all: count(list) };
  writeFileSync(join(proof, 'every-row.json'), `${JSON.stringify({ what: 'Every ready-made moment, played from its first to its last frame by test/every-row.mjs', ...head, rows: list }, null, 1)}\n`);
  const line = (one) => `| ${one.n ?? ''} | ${one.id} | ${one.pack} | ${one.state} | ${[one.missing, one.smallest && `Smallest: ${one.smallest}`, one.note].filter(Boolean).join(' — ').replace(/\|/g, '/')} | ${one.numbers ? `${one.numbers.end}, ${Math.round(one.numbers.ms / 1000)} s` : ''} | ${one.strip ? `[strip](${one.strip})` : ''} |`;
  writeFileSync(join(proof, 'every-row.md'), [
    '# Every ready-made moment', '',
    `**Of the 120 extras of the plan: ${head.extras}.**`, `**Of all ready-made moments: ${head.all}.**`, '',
    'Made by `tools/play-moments/test/every-row.mjs --report`. “Runs”: something was seen or heard as its sentence says, it ended as it should, nothing was missing, and it flashes twice a second at most.', '',
    '| Plan | Moment | Pack | State | What is missing | How it ended | Strip |', '|---|---|---|---|---|---|---|',
    ...[...extras, ...list.filter((one) => one.n === null)].map(line), '',
  ].join('\n'));
  const esc = (text) => String(text).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/"/g, '&quot;');
  writeFileSync(join(out, 'index.html'), `<!doctype html><meta charset="utf-8"><title>Every moment</title><style>body{margin:16px;background:#14161b;color:#eee;font:14px system-ui}
.g{display:grid;grid-template-columns:repeat(auto-fill,minmax(320px,1fr));gap:14px}figure{margin:0}img{width:100%;display:block}.mend{color:#ffb454}.needs{color:#ff7a7a}.runs{color:#7ee08a}</style>
<h1>Every moment</h1><p>120 extras: ${head.extras}.<br>All: ${head.all}.</p>
${PACKS.map((file) => file.slice(0, -5)).map((pack) => `<h2>${pack}</h2><div class="g">${list.filter((one) => one.pack === pack).map((one) => `<figure>${one.strip ? `<a href="${one.id}.webp"><img loading="lazy" src="${one.id}.webp" alt="${esc(one.id)}"></a>` : ''}<figcaption>${one.n ? `${one.n}. ` : ''}<b>${one.id}</b> <span class="${one.state}">${one.state}</span> ${esc(one.missing)}</figcaption></figure>`).join('')}</div>`).join('')}
`);
  console.log(`120: ${head.extras}\nall: ${head.all}`);
}

if (values.report) report();
else {
  const todo = positionals.length ? positionals.flatMap((one) => {
    const found = rows.filter((row) => row.at === one || row.at.startsWith(`${one}#`) || row.id === one);
    if (!found.length) { console.error(`No such row: ${one}.`); process.exit(2); }
    return found;
  }) : [...rows];
  await film(todo);
}
