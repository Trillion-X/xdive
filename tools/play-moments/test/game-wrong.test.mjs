// What goes wrong in a game with friends: the line breaks, a computer sleeps, both leave at once, somebody hands in nonsense.
// Real cores and the player's own table of things, over a made-up line (two.mjs, line.mjs). Needs the built core.
//   node --test test/game-wrong.test.mjs
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { joinData } from '../do-work/build.mjs';
import { openGame } from './two.mjs';

const data = joinData();
const row = data.moments['sea-pong'];
const line = { late: 80, uneven: 60, lost: 0.05, twice: 0.05 };
const ball = (seat) => seat.find('ball')?.spot;
// Each paddle goes where the ball is, so the rally lasts.
const follow = (seat) => seat.point([seat.name === 'Juno' ? seat.wide * 0.1 : seat.wide * 0.9, ball(seat)?.[1] ?? seat.tall / 2]);
const hands = { Juno: follow, Maya: follow };
const pong = (more = {}) => openGame({ data, row, hands, line, ...more });
const nothingStays = (game) => { for (const seat of Object.values(game.seats)) assert.equal(seat.things.views(seat.now + 8000).list.length, 0, `${seat.name} has things left`); };
const waits = (seat) => seat.words.some((one) => /^Waiting for/.test(one));

test('a break of one second: nothing is said, and the game goes on', async () => {
  const game = await pong({ line: { ...line, breaks: [[6000, 7000]] } });
  game.run(9000);
  const { Juno, Maya } = game.seats;
  assert.ok(!waits(Juno) && !waits(Maya), `${Juno.words.join()} / ${Maya.words.join()}`);
  assert.ok(!Juno.ended && !Maya.ended);
  const before = [ball(Juno), ball(Maya)].map(String);
  game.run(700);
  assert.notDeepEqual([ball(Juno), ball(Maya)].map(String), before);
});

test('a break of thirty seconds ends it on both, and what comes after it wakes nothing', async () => {
  const game = await pong({ line: { ...line, breaks: [[6000, 36_000]] } });
  assert.ok(game.run(33_000, () => game.over), 'over while the line is still broken');
  assert.equal(game.seats.Juno.words.at(-1), 'Maya left');
  assert.equal(game.seats.Maya.words.at(-1), 'Juno left');
  const made = Object.values(game.seats).map((seat) => seat.said.filter((one) => one.c === 'show').length);
  game.run(15_000);
  assert.deepEqual(Object.values(game.seats).map((seat) => seat.said.filter((one) => one.c === 'show').length), made, 'what the sure lane kept shows nothing');
  nothingStays(game);
});

test('the friend’s Mac sleeps: the starter goes on alone to a word about it, and the sleeper wakes to the same', async () => {
  const game = await pong({ line: { ...line, breaks: [[6000, 40_000]] }, busy: { Maya: [[6000, 40_000]] } });
  game.run(34_000);
  assert.equal(game.seats.Juno.words.at(-1), 'Maya left');
  assert.ok(game.seats.Juno.ended);
  assert.ok(game.run(40_000, () => game.over), 'awake again, it ends there too');
  nothingStays(game);
});

test('both press Escape in the same frame: both are out, and neither waits for the other', async () => {
  const game = await pong();
  game.run(5000);
  const { Juno, Maya } = game.seats;
  Juno.stop();
  Maya.stop();
  game.run(30_000);
  assert.ok(Juno.ended && Maya.ended);
  assert.ok(!waits(Juno) && !waits(Maya), `${Juno.words.join()} / ${Maya.words.join()}`);
  nothingStays(game);
});

test('what a friend’s computer makes up changes nothing', async () => {
  const game = await pong();
  game.run(4000);
  const junk = [
    null, 7, 'x', [], {}, { k: 'now' }, { id: 'game-1' }, { id: 'game-1', k: 'nonsense' }, { id: 'game-1', k: 'bye', say: 'game' },
    { id: 'game-9', k: 'over' }, { id: 'game-9', k: 'now', out: [{ c: 'clear' }] }, { id: 'game-1', k: 'do', n: 1e12, out: 'all' },
    { id: 'game-1', k: 'at', n: 'first', pieces: { length: 1e9 } }, { id: 'game-1', k: 'do', n: -1, out: [{ c: 'show', piece: '__proto__' }] },
    { id: 'game-1', k: 'hand', at: ['a', 'b'], keys: 'all' },
  ];
  const { Juno, Maya } = game.ends;
  for (const message of junk) {
    // From somebody who isn't in the game, whatever it says.
    assert.doesNotThrow(() => Juno.hear(message, 'Mallory'), JSON.stringify(message));
    assert.doesNotThrow(() => Maya.hear(message, 'Mallory'), JSON.stringify(message));
  }
  for (const message of junk.filter((one) => one?.k !== 'bye')) {
    assert.doesNotThrow(() => Juno.hear(message, 'Maya'), JSON.stringify(message));
    assert.doesNotThrow(() => Maya.hear(message, 'Juno'), JSON.stringify(message));
  }
  game.run(3000);
  assert.ok(!game.seats.Juno.ended && !game.seats.Maya.ended, 'the game goes on');
  const before = String(ball(game.seats.Maya));
  game.run(500);
  assert.notEqual(String(ball(game.seats.Maya)), before);
});
