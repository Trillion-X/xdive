#!/usr/bin/env node
// The core for a page and for Node, with plain functions. HOW-THE-PARTS-TALK.md says what each one takes and gives.
//
//   import { openCore } from './moments.mjs';
//   const core = await openCore();
//   core.check(row)                                  → {row, problems, needs, lasts}
//   const stage = core.open({ wide, tall, seed });   → a number
//   core.start(stage, row, { event, blanks, people });
//   core.step(stage, 16).out;  core.frame(stage);
//
//   node do-work/moments.mjs check <file of rows>

const files = new URL('../built-stored-bytes/', import.meta.url);
const inNode = typeof process !== 'undefined' && Boolean(process.versions?.node);

async function read(name) {
  if (inNode) return (await import('node:fs')).readFileSync(new URL(name, files));
  const answer = await fetch(new URL(name, files));
  if (!answer.ok) throw new Error(`${name} did not load (${answer.status}).`);
  return new Uint8Array(await answer.arrayBuffer());
}

/** `wasm` and `data` left out: the files in built-stored-bytes. `data` is the joined rows. The core goes on with them as `rows`. */
export async function openCore({ wasm, data } = {}) {
  const [bytes, rows] = await Promise.all([wasm ?? read('play_moments.wasm'), data ?? read('data.json').then((json) => JSON.parse(new TextDecoder().decode(json)))]);
  return new Core(await WebAssembly.compile(bytes), rows);
}

const toBytes = new TextEncoder();
const toText = new TextDecoder();
/** What is opened in the core and gets a number. */
const OPENED = ['stage', 'shelf', 'keeper', 'friends'];

class Core {
  #module; #given = []; #door; #lost = 0; #last = 0; #broke = 0;

  constructor(module, rows) {
    this.#module = module;
    this.#begin();
    this.rows = rows;
    this.data(rows);
  }

  #begin() {
    this.#door = new WebAssembly.Instance(this.#module, {}).exports;
  }

  /** One call, as a plain object in and out. Never throws: `ok: false` and `words` say why not. */
  call(asked) {
    // A core that broke was made anew, and all that was opened in it is gone. A number from before means nothing now.
    const own = { ...asked };
    for (const name of OPENED) {
      if (own[name] === undefined) continue;
      if (own[name] <= this.#lost) return { ok: false, words: `That ${name} is gone. Open a new one.` };
      own[name] -= this.#lost;
    }
    try {
      const answer = this.#ask(own);
      // Remembered, for a core that has to begin again.
      if (asked.do === 'data' && answer.ok && !this.#given.includes(asked.data)) this.#given.push(asked.data);
      for (const name of OPENED) if (answer[name] !== undefined) this.#last = answer[name] += this.#lost;
      return answer;
    } catch (why) {
      this.#broke += 1;
      this.#lost = this.#last;
      this.#begin();
      for (const rows of this.#given) this.#ask({ do: 'data', data: rows });
      return { ok: false, words: `The core broke and was started again. What was open in it is gone. (${why.message})` };
    }
  }

  #ask(asked) {
    const text = toBytes.encode(JSON.stringify(asked));
    const at = this.#door.moments_alloc(text.length);
    new Uint8Array(this.#door.memory.buffer).set(text, at);
    const answer = this.#door.moments_call(at, text.length);
    this.#door.moments_free(at, text.length);
    const memory = new Uint8Array(this.#door.memory.buffer);
    return JSON.parse(toText.decode(memory.subarray(answer, memory.indexOf(0, answer))));
  }

  #do(what, more) {
    const { ok, words, ...answer } = this.call({ do: what, ...more });
    if (!ok) throw new Error(words);
    return words === undefined ? answer : { words, ...answer };
  }

  /** Where moving things are, straight from the core's memory: eight numbers each. Good until the next call. */
  frame(stage) {
    const own = stage - this.#lost;
    if (own < 1) return new Float32Array(0);
    const count = this.#door.moments_frame_count(own);
    return new Float32Array(this.#door.memory.buffer, count ? this.#door.moments_frame(own) : 0, count * 8);
  }

  /** How often it broke and was made anew. */
  get broke() { return this.#broke; }

  /** How much memory the core holds, in bytes. */
  get bytes() { return this.#door.memory.buffer.byteLength; }

  /** More rows: an app's own events, a person's own pictures and sounds. They are in `rows` too, for what draws and plays. */
  data(more) {
    this.#do('data', { data: more });
    for (const [table, rows] of Object.entries(more)) Object.assign(this.rows[table] ??= {}, rows);
  }
  check(row) { return this.#do('check', { row }); }
  /** The row as a sentence, in parts a person can tap, and the changes such a tap makes. */
  read(row, lang) { return this.#do('read', { row, lang }); }
  put(row, at, value) { return this.#do('put', { row, at, value }); }
  add(row, after, step) { return this.#do('add', { row, after, step }); }
  drop(row, at) { return this.#do('drop', { row, at }); }
  open(how) { return this.#do('open', how).stage; }
  close(stage) { return this.#do('close', { stage }); }
  start(stage, row, more) { return this.#do('start', { stage, row, ...more }); }
  hear(stage, event) { return this.#do('hear', { stage, event }); }
  fill(stage, run, blanks) { return this.#do('fill', { stage, run, blanks }); }
  stop(stage, run) { return this.#do('stop', { stage, run }); }
  pointer(stage, pointer) { return this.#do('pointer', { stage, ...pointer }); }
  ground(stage, boxes) { return this.#do('ground', { stage, boxes }); }
  size(stage, wide, tall) { return this.#do('size', { stage, wide, tall }); }
  calm(stage, calm) { return this.#do('calm', { stage, calm }); }
  step(stage, ms) { return this.#do('step', { stage, ms }); }
  /** What stays, for `back` after a restart. */
  keep(stage) { return this.#do('keep', { stage }).kept; }
  back(stage, kept) { return this.#do('back', { stage, kept }); }
  /** Switched off: it ends as its row wants it, goodbye and all. `stop` is for "gone now". */
  end(stage, run) { return this.#do('end', { stage, run }); }
  frontWindow(stage, box) { return this.#do('front_window', { stage, box }); }
  /** Every shelf call: `core.shelf('hear', { shelf, event, now, state })`. */
  shelf(what, more) { return this.#do(`shelf_${what}`, more); }
  /** Every keeper call: `core.keeper('ask', { keeper, op: 'moments_find', ask: {}, now, ahead })`. */
  keeper(what, more) { return this.#do(`keeper_${what}`, more); }
  /** Moments from and to friends, for a page that has no keeper: `core.friends('hear', { friends, from, message, now, state })`. */
  friends(what, more) { return this.#do(`friends_${what}`, more); }
}

/** Packs with their rows in them, `{id: {name, …, rows}}`, as the two tables the core reads. */
export function joinPacks(packs) {
  const tables = { moments: {}, packs: {} };
  for (const [name, { rows, ...pack }] of Object.entries(packs)) {
    for (const [id, row] of Object.entries(rows)) {
      if (tables.moments[id]) throw new Error(`Two packs have a row “${id}”.`);
      tables.moments[id] = { id, ...row };
    }
    tables.packs[name] = { ...pack, moments: Object.keys(rows) };
  }
  return tables;
}

/** Rows in whatever file holds them: an app's packs, a pack, a list, one row, or rows by their id. */
export function rowsOf(file) {
  if (Array.isArray(file)) return file;
  if (file?.packs) return Object.values(joinPacks(file.packs).moments);
  if (file?.do) return [file];
  const rows = file?.rows ?? file;
  return Array.isArray(rows) ? rows : Object.entries(rows ?? {}).map(([id, row]) => ({ id, ...row }));
}

async function checkFile(path) {
  const { readFileSync } = await import('node:fs');
  const core = await openCore();
  const file = JSON.parse(readFileSync(path, 'utf8'));
  const rows = rowsOf(file);
  core.data({ moments: Object.fromEntries(rows.map((row) => [row.id, row])), ...(file.packs && { events: file.events ?? {} }) });
  let found = 0;
  for (const row of rows) {
    const { problems, needs, lasts } = core.check(row);
    found += problems.length;
    console.log(`${problems.length ? '✗' : '✓'} ${row.id ?? row.name ?? '(no id)'}  ${lasts === null ? 'stays' : `${lasts / 1000} s`}  needs: ${needs.join(', ')}`);
    for (const { at, words, stops } of problems) console.log(`    ${at ? `${at}: ` : ''}${words}${stops ? ' (can’t be saved)' : ''}`);
  }
  console.log(`${rows.length} rows, ${found} problems`);
  process.exitCode = found ? 1 : 0;
}

if (inNode && process.argv[1] && import.meta.url === (await import('node:url')).pathToFileURL(process.argv[1]).href) {
  const [what, path] = process.argv.slice(2);
  if (what === 'check' && path) await checkFile(path);
  else console.log('node do-work/moments.mjs check <file of rows>');
}
