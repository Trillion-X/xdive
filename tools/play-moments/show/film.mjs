// A moment as a film: the same player on a clock that only goes when it is told to, with its sounds written down
// instead of played. Whoever films it (the Mac's MomentFilm, test/film.mjs) takes a picture after each `at` and lays
// the sounds of `end` under the pictures. See HOW-THE-PARTS-TALK.md.
import { heardAs, openTakes } from '../do-work/takes.mjs';
import { openStage, trial } from './stage.mjs';

const SLICE = 1000 / 60;
/** As sound-in-a-page.mjs does it: a hush fades this long, and a take starts this much before its hit. */
const FADE = 25;
const BEFORE_THE_HIT = 10;

/** What is heard and from when to when: the rules of sound-in-a-page.mjs, written down. Times are the film's. */
function openList(most) {
  const all = [];
  const on = new Map(); // piece -> what sounds for it, the oldest first
  let extra = 0;
  function end(key, at) {
    const one = on.get(key);
    if (!one) return;
    on.delete(key);
    if (at + FADE < one.until) Object.assign(one, { until: at + FADE, fade: FADE });
  }
  return {
    sound(command, at, file = command.file, loud = 1) {
      if (!file) return;
      const key = command.piece ?? `extra-${(extra += 1)}`;
      for (const [other, one] of on) if (one.until <= at) on.delete(other);
      end(key, at);
      while (on.size >= most) end([...on].sort(([, a], [, b]) => a.loop - b.loop)[0][0], at);
      const loop = !!command.loop;
      // A part of the file (`cut`) says itself where it begins and ends. Else it is the take.
      const part = command.cut;
      const from = part ? part[0] : loop ? 0 : Math.max(0, (command.starts_ms ?? 0) - BEFORE_THE_HIT);
      const to = part?.[1] ?? command.ms;
      const speed = command.speed || 1;
      const one = {
        name: command.name, kind: command.kind ?? 'sound', file, from, at, speed, loud: (command.loud ?? 1) * loud,
        // A round is as long as the take says, not as long as its file, which may end in silence. 0: up to the file's end.
        loop, round: loop && to ? Math.max(0, to - from) : 0, until: !loop && to ? at + Math.max(0, to - from) / speed : Infinity, fade: 0,
      };
      on.set(key, one);
      all.push(one);
    },
    hush(command, at) {
      for (const key of command.piece === undefined || command.piece === null ? [...on.keys()] : [command.piece]) end(key, at);
    },
    /** When the last sound that ends by itself, or is hushed, is over. */
    get tail() { return Math.max(0, ...all.map((one) => one.until).filter(Number.isFinite)); },
    /** The list of a film this long. */
    of: (ms) => all.filter((one) => one.at < ms).map((one) => (one.until > ms ? { ...one, until: ms, fade: FADE } : one)),
  };
}

/** The finger in a film is a piece like any other, with a number and a run that no core gives. */
const FINGER = 4e6;
const HAND = 'hand';
/** How long it is on its way to a thing, a thing that just came is left alone, and a finger that has nothing to do stays. */
const GLIDE = 450;
const FRESH = 600;
const LINGERS = 500;
/** With this many things to press at once it goes twice as fast. */
const PLENTY = 4;
const HELD = 900;
/** What a hand does to a thing, the simplest first, and what the core hears then. */
const HANDS = { tap: ['tap'], flick: ['flick'], hold: ['hold', 'let-go'] };
/** How often it looks for the next one. */
const LOOKS_AGAIN = 100;

/** The counts a hand makes go up in this moment. What takes away from one of them would cost points. */
function countedUp(row) {
  const byHand = (list) => [list.when].flat().some((one) => Object.values(HANDS).flat().includes(one?.on));
  const counts = (row.while ?? []).filter(byHand).flatMap((list) => list.do ?? []).flatMap((step) => Object.entries(step.count ?? {}));
  return new Set(counts.filter(([, by]) => /^[+]/.test(by)).map(([name]) => name));
}

/**
 * The core with somebody in front of it, who looks for a while and then presses what waits for it, one thing after the
 * other. Without them a paper plane would fly in circles for half a minute, because nobody catches it. The core says what
 * a press would do right now, so the hand plays like somebody who knows the game: never the cat, never the wrong note, and
 * not what only ends the moment. The run that only measures and the one that is filmed both go through this, so both
 * press the same at the same time. `finger`: the film shows a finger that does it. What a moment puts in the hand, such
 * as a toy hammer, goes along instead. `points`: told where the hand is, or else the core is.
 */
export function withAHand(core, { row, rows, me = 'me', finger = true, points }) {
  const set = (name) => rows.film[name].value;
  const up = countedUp(row);
  const there = new Map(); // piece -> what takes clicks, where it is, since when, and how often it was pressed
  const held = new Set(); // what is in the hand
  let [wide, tall] = [1440, 900];
  let now = 0;
  let next = 0;
  let looked = 0;
  let pressed = null;
  let aim = null; // the piece it is on its way to, and when it gets there
  let todo = []; // what is still to be heard of a press that takes a while
  let tip = null; // where the hand is, where it set out from, and whether a finger is seen there
  let rests = null; // where it was last

  const see = (out) => {
    for (const c of out) {
      const thing = there.get(c.piece);
      if (c.c === 'show' && c.taps) {
        there.set(c.piece, { piece: c.piece, run: c.run, thing: c.thing, at: c.at, born: now, times: 0 });
        if (next === 0) next = now + set('looks');
      } else if (c.c === 'show' && c.with?.place === 'pointer' && c.with.force === 'follow') held.add(c.piece);
      else if (c.c === 'change' && thing && c.at) thing.at = c.at;
      else if (c.c === 'leave') {
        there.delete(c.piece);
        held.delete(c.piece);
      } else if (c.c === 'clear') for (const [piece, one] of there) if (one.run === c.run) there.delete(piece);
    }
  };
  const ready = (thing) => Math.max(next, thing.born + FRESH);
  const hears = (on, thing, more) => ({ on, piece: thing.piece, run: thing.run, thing: thing.thing, name: me, ...more });
  /** What to do to this thing right now, or nothing: nobody listens, it would cost points, or it was only a toy and had its turns. */
  const useful = (stage, thing) => Object.keys(HANDS).find((way) => {
    const comes = HANDS[way].map((on) => core.call({ do: 'would', stage, event: hears(on, thing, { held: HELD }) }).would).filter(Boolean);
    const counts = comes.flatMap(Object.entries);
    return comes.length > 0 && (counts.length > 0 || thing.times < set('presses')) && !counts.some(([name, by]) => up.has(name) && /^-/.test(by));
  });
  function wanted(stage) {
    if (now < looked + LOOKS_AGAIN) return null;
    looked = now;
    const waiting = [...there.values()].filter((one) => now + GLIDE >= ready(one));
    return waiting.sort((a, b) => a.times - b.times || a.born - b.born || a.piece - b.piece).find((one) => useful(stage, one));
  }

  /** Where everything is by now, and the hand on its way. With each step and not with each picture: the run that only measures has none. */
  function goes(stage) {
    const numbers = core.frame(stage) ?? [];
    for (let i = 0; i + 7 < numbers.length; i += 8) if (there.has(numbers[i])) there.get(numbers[i]).at = [numbers[i + 1], numbers[i + 2]];
    const thing = tip && aim && there.get(aim.piece);
    if (!thing) return;
    const left = (1 - Math.min(1, Math.max(0, (now - aim.from) / (aim.at - aim.from)))) ** 3;
    tip.at = thing.at.map((point, i) => point + (tip.from[i] - point) * left);
  }

  /** What it does by now: the events the core hears, and the commands that move the finger. */
  function acts(stage) {
    const [events, shown] = [[], []];
    if (aim && !there.has(aim.piece)) aim = null;
    const one = aim || todo.length ? null : wanted(stage);
    if (one) {
      aim = { piece: one.piece, at: Math.max(ready(one), now + GLIDE), from: now };
      if (!tip) {
        // Where a pointer is that nobody has moved yet. What follows it, such as the light of a torch, goes along with it.
        tip = { at: rests, seen: finger && !held.size };
        const size = wide * set('finger');
        if (tip.seen) shown.push({ c: 'show', piece: FINGER, run: HAND, kind: 'picture', name: '👆', at: tip.at, size: [size, size], front: FINGER, move: 'appear', with: { depth: 1 }, moves: true });
      }
      tip.from = tip.at;
    }
    if (aim && now >= aim.at) {
      const thing = there.get(aim.piece);
      // It may be somebody else's turn by now.
      const way = useful(stage, thing);
      if (way === 'tap') events.push(hears('tap', thing));
      else if (way === 'flick') events.push(hears('flick', thing, { way: [wide * 0.6, -tall * 0.55].map(Math.round) }));
      else if (way) todo.push([now + HELD / 2, hears('hold', thing)], [now + HELD, hears('let-go', thing, { held: HELD })]);
      if (way) {
        thing.times += 1;
        pressed = now;
        next = now + set('between') / (there.size >= PLENTY ? 2 : 1) + (todo.length ? HELD : 0);
        if (tip.seen) shown.push({ c: 'move', piece: FINGER, move: 'press' });
      }
      aim = null;
    }
    events.push(...todo.filter(([at]) => at <= now).map(([, event]) => event));
    todo = todo.filter(([at]) => at > now);
    if (tip?.seen && !aim && !todo.length && now > (pressed ?? now) + LINGERS) {
      rests = tip.at;
      tip = null;
      shown.push({ c: 'leave', piece: FINGER, leave: 'fade' }, { c: 'ended', run: HAND });
    }
    return [events, shown];
  }

  return {
    call(asked) {
      const answer = core.call(asked);
      if (asked.do === 'open') {
        [wide, tall] = [asked.wide, asked.tall];
        rests = [wide / 2, tall / 2];
      }
      if (!['start', 'step'].includes(asked.do)) return answer;
      if (asked.do === 'step') now += asked.ms;
      const out = [...(answer.out ?? [])];
      see(out);
      goes(asked.stage);
      const [events, shown] = acts(asked.stage);
      if (tip && points) points(tip.at);
      else if (tip) core.call({ do: 'pointer', stage: asked.stage, who: me, at: tip.at, down: false, keys: [] });
      for (const event of events) {
        const heard = core.call({ do: 'hear', stage: asked.stage, event }).out ?? [];
        see(heard);
        out.push(...heard);
      }
      return { ...answer, out: [...out, ...shown] };
    },
    frame(stage) {
      const numbers = core.frame(stage);
      if (!tip?.seen) return numbers;
      // It is the tip that points, and the tip is at the top of the picture.
      return Float32Array.from([...(numbers ?? []), FINGER, tip.at[0], tip.at[1] + wide * set('finger') * 0.46, 0, 0, 0, 1, 0]);
    },
  };
}

/**
 * How long the film of a moment that ends is: until nothing is left to see or to hear. The length a row promises is
 * only a guess (a wheel, a pile or a `while` changes it), so the core runs the moment once with nobody looking.
 */
function lengthOf({ core, rows, order, open, longest, most }) {
  const { stage } = core.call({ do: 'open', ...open });
  const list = openList(most);
  const take = openTakes(rows, open.seed);
  const seen = new Map(); // piece -> run, the effect's name, when it is gone
  let now = 0;
  let last = 0;
  const does = (commands) => {
    for (const c of commands ?? []) {
      if (c.piece === FINGER) continue;
      if (c.c === 'show' || c.c === 'pick') seen.set(c.piece, { run: c.run, effect: c.kind === 'effect' ? c.name : null, gone: Infinity });
      else if (c.c === 'leave' && seen.has(c.piece)) {
        const one = seen.get(c.piece);
        one.gone = now + (c.leave === null ? 0 : one.effect ? rows.effects[one.effect]?.out ?? 600 : rows.motions[c.leave ?? 'fade']?.ms ?? 0);
      } else if (c.c === 'clear') {
        for (const [piece, one] of seen) if (one.run === c.run) seen.delete(piece);
      } else if (c.c === 'sound') list.sound({ ...c, ...take(c) }, now, c.name);
      else if (c.c === 'hush') list.hush(c, now);
    }
  };
  does(core.call({ do: 'start', stage, ...order }).out);
  while (now < longest) {
    now += SLICE;
    does(core.call({ do: 'step', stage, ms: SLICE }).out);
    for (const [piece, one] of seen) if (one.gone <= now) seen.delete(piece);
    if (seen.size) last = now;
  }
  core.call({ do: 'close', stage });
  return Math.max(last, list.tail);
}

/**
 * `row`: a row or its id. `given`: as for `play`, and `ground` (`colour`, or `clear` for nothing behind it).
 * Gives `ms`, how long the film is, `at(ms)`, which draws that time of it and says `done` when nothing comes after,
 * and `end(ms)` with the sounds of a film that long.
 */
export async function openFilm({ core, data, pieces, handed = {}, row, given = {} }) {
  data.videos ??= {};
  const rows = Object.fromEntries(Object.entries(data).map(([name, table]) => [name, table?.rows ?? table]));
  const set = (name) => rows.film[name].value;
  const whole = typeof row === 'string' ? rows.moments[row] : row;
  if (!whole) throw new Error('There is no such moment.');
  const seed = given.seed ?? 1;
  const calm = !!given.calm;
  const me = 'me';
  // Filled in with the usual facts, as the maker's "Try it" does. Nothing of it counts.
  const order = {
    row, event: given.event ?? trial(whole, rows.events), blanks: given.blanks, people: given.people, facts: given.facts,
    by: given.by, boxes: given.boxes, own: given.own, inside: given.inside, test: true, seed,
  };

  const root = document.createElement('div');
  root.style.cssText = 'position:fixed;left:0;top:0;width:100%;height:100%';
  if (given.ground !== 'clear') {
    const colour = /^#[0-9a-f]{6}$/i.test(whole.colour) ? whole.colour : set('no-colour');
    root.style.background = `linear-gradient(color-mix(in srgb, ${colour} ${set('top') * 100}%, ${set('under')}), ${colour})`;
  }
  document.body.append(root);

  let now = 0;
  let loud = 1;
  let rested = false;
  const most = rows.limits['sounds-at-once'].value;
  const list = openList(most);
  const said = [];
  const stays = core.call({ do: 'check', row: whole }).lasts === null;
  // Whoever films a mode films its great beginning, and presses nothing.
  const mode = stays && whole.goodbye;
  const hand = (more) => (mode ? core : withAHand(core, { row: whole, rows, me, ...more }));
  // The painter needs to know where the pointer is as well: a torch shines there.
  const seen = hand({ finger: given.ground !== 'clear' && !calm, points: (at) => stage.pointer({ at: at.map((one) => one * (given.scale ?? 1)) }) });
  // A sound is heard at the step of the core that asks for it, not at the next picture.
  const timed = { call: (asked) => { if (asked.do === 'step') now += asked.ms; return seen.call(asked); }, frame: (stage) => seen.frame(stage) };
  const host = {
    sound: (command) => list.sound(command, now, handed[heardAs(command)] ?? command.file, loud),
    hush: (command) => list.hush(command, now),
    say: (command) => said.push({ words: command.words, voice: command.voice, at: now, loud: command.loud ?? 1 }),
    set: (command) => { if (command.name === 'loud') loud = command.value; },
    unset: (command) => { if (command.name === 'loud') loud = 1; },
    rest: () => { rested = true; },
  };
  const stage = await openStage({ root, core: timed, data, pieces, host, clock: 'hand', seed, me, calm, scale: given.scale ?? 1 });

  const [wide, tall] = [root.clientWidth, root.clientHeight].map((points) => points / (given.scale ?? 1));
  // One that stays may still come to an end when somebody plays it: a game is filmed until it is won.
  const until = mode ? Infinity : lengthOf({ core: hand({ finger: false }), rows, order, open: { wide, tall, seed, calm, me }, longest: set('longest'), most });
  const ends = !stays || until < set('longest');
  const length = ends ? Math.min(set('longest'), Math.max(set('shortest'), until)) : set('stays');

  stage.start(row, order);
  await document.fonts.ready;

  // A video's own clock stands still here, so each one is put where it would be by now.
  const born = new Map();
  async function videos() {
    for (const video of root.querySelectorAll('video')) {
      if (!born.has(video)) born.set(video, time);
      if (!(video.duration > 0)) continue;
      const age = (time - born.get(video)) / 1000;
      const there = video.momentPart ? video.momentPart.at(time - video.born) : video.loop ? age % video.duration : Math.min(age, video.duration - 0.01);
      if (Math.abs(video.currentTime - there) < 0.001) continue;
      await new Promise((done) => {
        video.addEventListener('seeked', done, { once: true });
        setTimeout(done, 500);
        video.currentTime = there;
      });
    }
  }

  let time = 0;
  let asked = 0; // what test/film.mjs has stepped, summed as it sums
  const film = {
    ms: length,
    ceiling: set('ceiling'),
    bits: set('bits'),
    get time() { return time; },
    async at(ms) {
      // In whole thousandths: two filmers that add up their times differently would part by a hair, and a style that
      // holds its poses would show one of them the pose before.
      const to = Math.round(ms * 1000) / 1000;
      await stage.step(Math.max(0, to - time));
      time = Math.max(time, to);
      now = time;
      await videos();
      // The player can know sooner than we did, when a video was over.
      return { done: ends && rested && time >= list.tail };
    },
    end: (ms = length) => ({ ms, sounds: list.of(ms), said }),
  };
  // What test/film.mjs looks for on a page it films.
  Object.assign(window, { momentFilm: film, step: (ms) => film.at((asked += ms)) });
  Object.defineProperty(window, 'said', { configurable: true, get: () => ({ ...film.end(Math.min(length, time)), ceiling: film.ceiling }) });
  await film.at(0);
  return film;
}
