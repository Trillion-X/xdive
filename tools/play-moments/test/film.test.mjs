// A film tells the whole story: somebody does what the moment waits for, though nobody is there.
//   node --test test/film.test.mjs
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { openCore } from '../do-work/moments.mjs';
import { withAHand } from '../show/film.mjs';

const rows = JSON.parse(readFileSync(new URL('../built-stored-bytes/data.json', import.meta.url), 'utf8'));
const FRAME = 1000 / 60;

/** Everything the player would be told in the first `ms` of a moment, and when. */
async function told(row, ms, more = {}) {
  const core = withAHand(await openCore(), { row, rows, ...more });
  const { stage } = core.call({ do: 'open', wide: 1440, tall: 900, seed: 1, me: 'me' });
  const all = [];
  const take = (answer, at) => all.push(...(answer.out ?? []).map((command) => ({ ...command, ms: at })));
  take(core.call({ do: 'start', stage, row, test: true, seed: 1 }), 0);
  for (let now = FRAME; now < ms; now += FRAME) {
    take(core.call({ do: 'step', stage, ms: FRAME }), now);
    core.frame(stage);
  }
  core.call({ do: 'close', stage });
  return all;
}
const heard = (all, name) => all.filter((one) => one.c === 'sound' && one.name === name).map((one) => one.ms);
const fingers = (all) => all.filter((one) => one.name === '👆');
const mine = (more) => ({ id: 'mine', name: 'Mine', words: 'Mine.', ...more });
const dog = (more) => ({ play: 'picture:🐶', as: 'dog', for: 9000, with: { place: 'middle', size: 0.2 }, ...more });

test('somebody looks at the plane for a while, then catches it', async () => {
  const all = await told({ ...rows.moments['paper-plane'], id: 'paper-plane' }, 14000);
  const plane = all.find((one) => one.c === 'show' && one.name === 'paper-plane').ms;
  const [caught, ...more] = heard(all, 'page-turn');
  assert.deepEqual(more, [], 'once');
  assert.ok(caught - plane > 2500 && caught - plane < 3200, `${Math.round(caught - plane)} ms after it came`);
  const [finger] = fingers(all);
  assert.ok(finger.ms < caught - 300, 'the finger is on its way before');
  assert.ok(all.some((one) => one.c === 'move' && one.piece === finger.piece && one.move === 'press'));
  const gone = all.find((one) => one.c === 'leave' && one.piece === finger.piece);
  assert.ok(gone.ms > caught && gone.ms < caught + 1200, 'and goes when there is nothing more to do');
  assert.ok(all.some((one) => one.c === 'ended' && one.run !== finger.run && one.ms < 14000), 'the moment ends by itself');
});

test('whether the finger is seen or not, the same happens at the same time', async () => {
  const row = { ...rows.moments['paper-plane'], id: 'paper-plane' };
  const [seen, unseen] = [await told(row, 9000), await told(row, 9000, { finger: false })];
  assert.equal(fingers(unseen).length, 0);
  const { piece, run } = fingers(seen)[0];
  assert.deepEqual(seen.filter((one) => one.piece !== piece && one.run !== run), unseen);
});

test('what only ends the moment is left alone', async () => {
  const all = await told(mine({ do: [dog()], ends: [{ on: 'tap', if: { thing: 'dog' } }] }), 10000);
  assert.equal(fingers(all).length, 0);
  assert.ok(all.find((one) => one.c === 'leave').ms > 8500, 'it stays as long as it says');
});

test('one thing is tapped four times at most, and many are done twice as fast', async () => {
  const pops = (step) => told(mine({ do: [step], while: [{ when: [{ on: 'tap' }], do: [{ play: 'sound:pop' }] }] }), 9000).then((all) => heard(all, 'pop'));
  const one = await pops(dog());
  assert.equal(one.length, 4);
  const many = await pops({ play: 'picture:soap-bubble', as: 'bubble', for: 9000, with: { many: 8, size: 0.05 } });
  assert.ok(many.length > 8, `${many.length} in nine seconds`);
  assert.ok(many[1] - many[0] < 700 && one[1] - one[0] > 1000);
});

test('what stands only for a moment is caught, and what would cost points is left alone', async () => {
  const at = (play, as, place, more) => ({ play, as, with: { place, size: 0.1 }, ...more });
  const all = await told(mine({
    count: { points: { most: 9 } },
    do: [at('picture:🐱', 'cat', 'right', { for: 'stay' }), { pick: [{ do: [at('picture:🐹', 'mole', 'left', { for: 1500 })] }], every: 2000, for: 12000 }],
    while: [
      { when: [{ on: 'tap', if: { thing: 'mole' } }], do: [{ count: { points: '+1' } }, { play: 'sound:pop' }, { stop: 'it' }] },
      { when: [{ on: 'tap', if: { thing: 'cat' } }], do: [{ count: { points: '-2' } }, { play: 'sound:bonk' }] },
    ],
  }), 12000);
  assert.ok(heard(all, 'pop').length > 3, `${heard(all, 'pop').length} moles`);
  assert.deepEqual(heard(all, 'bonk'), []);
});

test('it presses whoever has the turn, and plays a game to its end', async () => {
  const all = await told({ ...rows.moments['one-note-each'], id: 'one-note-each' }, 29000);
  const pressed = all.filter((one) => one.c === 'move' && one.move === 'press');
  assert.equal(heard(all, 'glockenspiel').length, pressed.length, 'no wrong note');
  assert.ok(all.some((one) => one.c === 'ended' && one.run !== 'hand'), 'the whole song');
});

test('what a moment puts into the hand is the hand', async () => {
  const went = [];
  const all = await told({ ...rows.moments['whack-a-mole'], id: 'whack-a-mole' }, 29000, { points: (at) => went.push(at) });
  assert.equal(fingers(all).length, 0, 'no finger beside the hammer');
  assert.deepEqual(went[0], [720, 450], 'it sets out from where the pointer is');
  assert.ok(new Set(went.map(String)).size > 50, 'and goes from one mole to the next');
  assert.ok(all.some((one) => one.c === 'ended'), 'ten are bonked before the time is up');
});

test('a flick and a long press are done as such', async () => {
  const does = async (on, more) => {
    const all = await told(mine({ do: [dog(more)], while: [{ when: [{ on, if: { thing: 'dog' } }], do: [{ play: 'sound:pop' }] }] }), 6000);
    return heard(all, 'pop').length;
  };
  assert.ok(await does('flick') > 0, 'flick');
  assert.ok(await does('hold') > 0, 'hold');
  assert.ok(await does('let-go') > 0, 'let go');
});
