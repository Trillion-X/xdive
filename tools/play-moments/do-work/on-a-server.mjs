// The moments of an app that has a server: what its person has of their own, what is on, and what plays now.
//
// The server decides, counts and says what is heard. Every page that is open is told the same and only draws, so two pages
// never count twice, and one that is closed changes nothing. The keeper and a stage that nobody sees run in the one core.
// This file gives them the time, passes their words on, and hands over what is to be written. It knows no app.
// HOW-THE-PARTS-TALK.md has the verbs and the messages.

import { openTakes } from './takes.mjs';

/** While something moves, the stage that nobody sees goes on this often. */
const FRAME_MS = 33;
/** Many changes in one go are written once. */
const WRITE_MS = 500;
const STANDS_MS = 1000;

/**
 * - `core`: from `openCore`, with the app's own rows in it
 * - `kept`: what `write` was given last time
 * - `write(kept)`: something is to be kept. Never called when what was there could not be read
 * - `show(message)`: for every page that draws: `{c: 'play' | 'hear' | 'fill' | 'end' | 'stop', key, …}`, and `{c: 'data', data}`:
 *   more rows for its core, their own pictures among them
 * - `host`, all of it optional: `sound`, `hush` (no `piece`: everything), `say`, `count`, `words`, `began`, `ended`,
 *   `changed(id)`, `trouble(words)`
 * - `ai()`: for each row that is written, what asks an AI: `(letter) → {answer, by}`, or nothing when there is none
 * - `format()`: the text of `THE-FORMAT.md`, for that AI, and what it has to know of this app
 * - `files`: where their own pictures, sounds and videos go (`own-files.mjs`). Left out: they can't bring any
 */
export function openMoments({
  core, kept = null, files = null, wide = 1920, tall = 1080, format = () => '',
  write = () => {}, show = () => {}, host = {}, ai = () => async () => null,
  clock = Date.now, ahead = () => -new Date(clock()).getTimezoneOffset(),
  wait = setTimeout, forget = clearTimeout, seed = () => Math.floor(Math.random() * 2 ** 32),
}) {
  const take = openTakes(core.rows, seed());
  const own = {};              // their own pictures, sounds and videos, as tables
  const keys = new Map();      // a run on the stage → the keeper's name for it
  const playing = new Map();   // that name → what the pages were told
  const sounding = new Map();  // a piece that may be heard → its run
  const timers = new Map();
  let keeper;
  let stage;
  let broke;
  let written = kept;
  let came = clock();          // until when the stage has come
  let quiet = false;
  let letters = 0;

  const time = () => ({ now: clock(), ahead: ahead() });
  const pass = (message) => { if (!quiet) show(message); };
  const keyed = (c) => ({ ...c, key: keys.get(c.run) });
  const runsOf = (key) => [...keys].filter(([, one]) => one === key).map(([run]) => run);

  /** One timer for each name. A new time takes the place of the old one, null takes it away. */
  function later(name, ms, job) {
    forget(timers.get(name));
    timers.delete(name);
    if (ms === null) return;
    const timer = wait(() => { try { whole(job); } catch (why) { host.trouble?.(why.message); } }, ms);
    timer?.unref?.();
    timers.set(name, timer);
  }

  /** A core that broke was made anew, and all that was in it is gone: it is opened again from what was written last. */
  function whole(job) {
    try {
      return job();
    } catch (why) {
      if (core.broke !== broke) {
        for (const all of [keys, playing, sounding]) all.clear();
        show({ c: 'stop' });
        host.hush?.({});
        open();
      }
      throw why;
    }
  }

  function open() {
    broke = core.broke;
    const opened = core.keeper('open', { kept: written, ...time() });
    keeper = opened.keeper;
    stage = core.open({ wide, tall, seed: seed() });
    came = clock();
    for (const words of opened.troubles) host.trouble?.(words);
    learn(opened.pieces);
    ask('moment:ready').play.forEach(play);
  }

  /** Their own pieces are rows like the others, for this core and for every page. */
  function learn(tables) {
    for (const [table, rows] of Object.entries(tables ?? {})) own[table] = { ...own[table], ...rows };
    if (!tables) return;
    core.data(tables);
    show({ c: 'data', data: tables });
  }

  /** A file of theirs becomes a piece that rows can use. */
  function bring({ file, name }) {
    if (!files) return { ok: false, kind: 'forbidden', words: 'Nobody here keeps files of your own.' };
    try {
      const said = whole(() => ask('moment:piece', files.take(file, name)));
      if (said.ok) learn({ [`${said.kind}s`]: { [said.id]: said.row } });
      return said;
    } catch (why) {
      return { ok: false, kind: 'asked', words: why.message };
    }
  }

  // ---- The keeper

  /** Tells or asks the keeper something, and does what it says. */
  function tell(what, more) {
    const { out, next, changed, ...said } = core.keeper(what, { keeper, ...more, ...time() });
    // Before its words are passed on: one of them may come back here with a newer time.
    later('due', next, () => tell('due'));
    if (changed && !timers.has('write')) later('write', WRITE_MS, writeNow);
    for (const message of out) TOLD[message.type]?.(message);
    return said;
  }

  const ask = (op, more = {}, asker) => tell('ask', { op, ask: more, ai: asker }).answer;

  function writeNow() {
    later('write', null);
    written = core.keeper('keep', { keeper, ...time() }).kept;
    write(written);
  }

  const TOLD = {
    'moment:play': play,
    'moment:hear': ({ event }) => { pass({ c: 'hear', event }); go(() => core.hear(stage, event)); },
    'moment:fill': ({ run_key: key, blanks }) => {
      pass({ c: 'fill', key, blanks });
      const one = playing.get(key);
      if (one) one.message.blanks = { ...one.message.blanks, ...blanks };
      for (const run of runsOf(key)) go(() => core.fill(stage, run, blanks));
    },
    'moment:end': ({ run_key: key }) => { pass({ c: 'end', key }); for (const run of runsOf(key)) go(() => core.end(stage, run)); },
    'moment:stop': ({ run_key: key }) => { pass({ c: 'stop', key }); for (const run of key ? runsOf(key) : [undefined]) go(() => core.stop(stage, run)); },
    'moment:words': (message) => host.words?.(message),
    'moments:changed': ({ id }) => host.changed?.(id),
    'moments:trouble': ({ words }) => host.trouble?.(words),
  };

  // ---- The stage that nobody sees

  /** The stage comes to now, and then does something. */
  function go(job) {
    const now = clock();
    const ms = Math.max(0, now - came);
    came = now;
    if (keys.size) heard(core.step(stage, ms));
    if (job) heard(job());
  }

  function heard({ out = [], next = null }) {
    later('step', next === 0 ? FRAME_MS : next, () => go());
    for (const command of out) SAID[command.c]?.(command);
    // What is there again after a restart is there as it stood.
    if (out.length && !timers.has('stands') && [...playing.values()].some((one) => one.message.row.how?.keep)) later('stands', STANDS_MS, stands);
  }

  function play({ run_key: key, row, event, blanks, boxes, inside, kept: stood, test }) {
    const message = { c: 'play', key, row, event, blanks, boxes, inside, test, seed: seed(), ...(stood && { kept: stood }) };
    playing.set(key, { message, stays: !!stood });
    pass(message);
    host.began?.({ key, row, event, test });
    try {
      go(() => {
        const answer = stood ? core.back(stage, [stood]) : core.start(stage, row, message);
        const runs = stood ? answer.runs.map((one) => one.run) : [answer.run];
        for (const run of runs) keys.set(run, key);
        if (playing.has(key)) playing.get(key).stays ||= answer.lasts === null;
        return answer;
      });
    } catch (why) {
      host.trouble?.(why.message);
    }
    if (!runsOf(key).length && playing.has(key)) over(key, 'stopped');
  }

  function over(key, why) {
    playing.delete(key);
    ask('moment:ended', { run_key: key });
    host.ended?.({ key, why });
  }

  function hush(piece) {
    if (sounding.delete(piece)) host.hush?.({ piece });
  }

  /** What the stage says that is not for drawing. */
  const SAID = {
    sound: (c) => {
      if (quiet) return;
      sounding.set(c.piece, c.run);
      host.sound?.(keyed({ ...c, ...take(c) }));
    },
    hush: (c) => hush(c.piece),
    clear: (c) => { for (const [piece, run] of sounding) if (run === c.run) hush(piece); },
    say: (c) => { if (!quiet) host.say?.(keyed(c)); },
    count: (c) => { ask('moment:count', c); host.count?.(keyed(c)); },
    tell: ({ word, facts, test }) => ask('moment:told', { event: { ...facts, on: word, ...(test && { test }) } }),
    words: (c) => host.words?.(keyed(c)),
    ended: ({ run, why }) => {
      const key = keys.get(run);
      keys.delete(run);
      // One that came to its end has let its sounds end too.
      for (const [piece, of] of sounding) if (of === run) sounding.delete(piece);
      if (key !== undefined && !runsOf(key).length && playing.has(key)) over(key, why);
    },
  };

  const standing = () => new Map(core.keep(stage).map(({ run, ...stood }) => [keys.get(run), stood]));

  function stands() {
    for (const [key, stood] of standing()) if (playing.has(key)) ask('moment:keep', { run_key: key, kept: stood });
  }

  // ---- What the app calls

  /** Plain words to a row. What is wrong with the answer goes back to the AI, until the keeper has enough of it. */
  async function letter(op, more, asker) {
    const making = `made-${letters += 1}-${clock().toString(36)}`;
    let { answer, ask: words, closest } = whole(() => tell('write', { op, ask: more, format: format(), making, ai: asker }));
    if (answer) return answer;
    // An AI that asks for itself writes the row itself.
    if (asker) return { ok: true, ask: words, closest };
    const asking = ai();
    for (;;) {
      const said = await asking(words).catch(() => null);
      const next = whole(() => tell('wrote', { making, answer: said?.answer, by: said?.by }));
      if (next.made) return { ...next.made, closest };
      words = next.ask;
    }
  }

  open();
  return {
    /** Every `moments_…` verb, for the app's screens and for AIs. `asker`: `{key, name}` of the AI that asks. Gives the answer,
     *  or a promise of it when an AI has to write a row first. */
    ask(op, more = {}, asker) {
      if (op === 'moments_piece') return bring(more);
      if (!String(op).startsWith('moments_')) return { ok: false, kind: 'asked', words: `There is no “${op}”.` };
      const words = (op === 'moments_change' || (op === 'moments_make' && !more.row)) && more.words;
      return words ? letter(op, more, asker) : whole(() => ask(op, more, asker));
    },
    /** Something happened: `{on, …facts}`. `own`: the person did it with their own hand, key or voice. */
    hear(event, own = false) {
      try {
        return whole(() => tell('hear', { event, own })).answers;
      } catch (why) {
        host.trouble?.(why.message);
        return [];
      }
    },
    /** What the computer is doing: `{busy: ['call']}`. */
    state: (state) => whole(() => ask('moment:state', { state })),
    /** What a page that was opened just now has to be told. */
    showing() {
      const first = Object.keys(own).length ? [{ c: 'data', data: own }] : [];
      if (quiet) return first;
      const stood = standing();
      return [...first, ...[...playing].filter(([, one]) => one.stays).map(([key, { message }]) => ({ ...message, ...(stood.has(key) && { kept: stood.get(key) }) }))];
    },
    /** While it is quiet, nothing is seen or heard. What happens still counts. */
    quiet(on) {
      if (quiet === !!on) return;
      if (on) show({ c: 'stop' });
      quiet = !!on;
      sounding.clear();
      if (on) host.hush?.({});
      else this.showing().forEach(show);
    },
    get isQuiet() { return quiet; },
    /** Writes what is not written yet, and lets go of the core. */
    close() {
      if (stage === null) return;
      stands();
      if (timers.has('write') || timers.has('stands')) writeNow();
      for (const name of [...timers.keys()]) later(name, null);
      core.keeper('close', { keeper });
      core.close(stage);
      stage = null;
    },
  };
}
