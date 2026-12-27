// The same cases as the native test, through the built core: `shelf-cases.json` in WebAssembly.
// node --test test/shelf.test.mjs      (after `node do-work/build.mjs`)
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { openCore } from '../do-work/moments.mjs';

const file = JSON.parse(readFileSync(new URL('shelf-cases.json', import.meta.url), 'utf8'));

async function openShelf(more) {
  const core = await openCore();
  if (more) core.data(more);
  const opened = core.call({ do: 'shelf_open', kept: null });
  return { core, opened };
}

const probe = await openShelf().catch((why) => ({ opened: { ok: false, words: why.message } }));
// Said out loud, never passed in silence: without the built core nothing here was proved.
const skip = probe.opened.ok ? false : `the built core has no shelf yet: ${probe.opened.words}`;

const named = (row) => (typeof row === 'string' && Object.hasOwn(file.rows, row) ? { ...file.rows[row], id: row } : row);

async function table(more) {
  const { core, opened } = await openShelf(more);
  let { shelf } = opened;
  const put = [];
  const ask = (what, asked = {}) => {
    const { ok, ...answer } = core.call({ do: what, shelf, ...asked });
    return ok ? answer : { ok, ...answer };
  };
  return {
    ask,
    put(row, on) {
      put.push(row);
      return ask('shelf_put', { row, on });
    },
    // The app closes and opens again: the kept text comes back and the rows are put again, without a switch.
    restart(kept) {
      const text = kept === undefined ? JSON.parse(JSON.stringify(ask('shelf_keep').kept)) : kept;
      const again = core.call({ do: 'shelf_open', kept: text });
      shelf = again.shelf;
      for (const row of put) ask('shelf_put', { row });
      return again.problems;
    },
  };
}

// Every field named in `wanted` must be so. A list must be as long as said. `null` means not there.
function like(wanted, got) {
  if (Array.isArray(wanted)) return Array.isArray(got) && wanted.length === got.length && wanted.every((one, at) => like(one, got[at]));
  if (wanted && typeof wanted === 'object') return Boolean(got) && typeof got === 'object' && Object.entries(wanted).every(([name, one]) => like(one, got[name] ?? null));
  return wanted === got;
}

for (const one of file.cases) {
  test(one.name, { skip }, async () => {
    const at = await table(one.data);
    let now = 0;
    for (const row of one.rows ?? []) at.put(named(row));
    for (const [index, step] of one.steps.entries()) {
      now = step.now ?? now;
      const state = step.state ?? null;
      const hear = () => at.ask('shelf_hear', { event: step.hear, own: step.own, now, state });
      for (let again = 1; again < (step.times ?? 1); again += 1) hear();
      let got;
      if ('put' in step) got = at.put(named(step.put), step.on).problems;
      else if ('hear' in step) got = hear();
      else if ('due' in step) got = at.ask('shelf_due', { now, state });
      else if ('done' in step) got = at.ask('shelf_done', { id: step.done, now, state });
      else if ('may' in step) got = at.ask('shelf_may', { row: named(step.may), from: step.from, allowed: step.allowed, now, state });
      else if ('drop' in step) got = at.ask('shelf_drop', step.drop);
      else if ('restart' in step) got = at.restart(step.kept);
      else assert.fail(`step ${index + 1} does nothing`);
      if (!('expect' in step)) continue;
      // A list asks about the answers, anything else about the whole reply.
      if (Array.isArray(step.expect) && got?.answers) got = got.answers;
      assert.ok(like(step.expect, got), `step ${index + 1}\n   wanted ${JSON.stringify(step.expect)}\n   got    ${JSON.stringify(got)}`);
    }
  });
}

test('the time for one event with 1,000 rows switched on, in WebAssembly', { skip }, async (t) => {
  const at = await table();
  for (let n = 0; n < 1000; n += 1) {
    const when = n % 100 === 0 ? [{ on: 'sale', if: { amount: [1, null] } }] : [{ on: `word-${n % 50}` }];
    at.put({ id: `row-${n}`, words: 'Something lands.', when, do: [{ play: 'picture:🌮' }, { play: 'sound:pop' }] });
  }
  for (const [what, on, from] of [['nothing listens', 'nothing-listens', 0], ['10 rows take it', 'sale', 5_000_000]]) {
    const started = performance.now();
    for (let n = 0; n < 500; n += 1) at.ask('shelf_hear', { event: { on, id: `${on}${n}`, name: 'Juno', amount: 5 }, now: from + n * 20_000 });
    t.diagnostic(`one event, ${what}: ${((performance.now() - started) / 500 * 1000).toFixed(0)} µs`);
  }
});
