// The moments of an app with a server, with a clock that only goes when it is told to.
import assert from 'node:assert/strict';
import { copyFileSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { openCore } from '../do-work/moments.mjs';
import { openMoments } from '../do-work/on-a-server.mjs';
import { openOwnFiles } from '../do-work/own-files.mjs';
import { handClock } from './hand-clock.mjs';

const data = JSON.parse(readFileSync(new URL('../built-stored-bytes/data.json', import.meta.url), 'utf8'));
const SAYS = ['sound', 'hush', 'say', 'count', 'words', 'began', 'ended', 'changed', 'trouble'];

async function app({ core, ...more } = {}) {
  core ??= await openCore({ data: structuredClone(data) });
  const { go, timers, ...hands } = handClock();
  const [pages, host, kept] = [[], [], []];
  const moments = openMoments({
    core, ...hands, ahead: () => -360,
    show: (message) => pages.push(message), write: (all) => kept.push(all), format: () => 'THE FORMAT',
    host: Object.fromEntries(SAYS.map((name) => [name, (said) => host.push([name, said])])), ...more,
  });
  return {
    core, moments, pages, go,
    /** How many timers there are for the next minute. */
    soon: () => [...timers].filter(({ at }) => at < hands.clock() + 60_000).length,
    get kept() { return JSON.parse(JSON.stringify(kept.at(-1))); },
    said: (name) => host.filter(([one]) => one === name).map(([, said]) => said),
  };
}

const six = ['one', 'two', 'three', 'four', 'five', 'six'];
const wheel = {
  id: 'my-wheel', name: 'Wheel', words: 'It says {won}.', when: [{ on: 'sale' }], count: { won: {} }, how: { rest: 0 },
  do: [{ play: 'sound:ding' }, { pick: six.map((name) => ({ name, do: [{ count: { won: `=${name}` } }] })), for: 1000, with: { look: 'wheel' } }],
};
const coins = {
  id: 'my-coins', name: 'Coins', words: '{coins} coins.', when: [{ on: 'sale' }], count: { coins: { keep: true } }, how: { rest: 0 },
  do: [{ count: { coins: '+{amount}' } }, { play: 'sound:ding' }, { text: '{coins}', for: 1000 }],
};
const lamp = {
  id: 'my-lamp', name: 'Lamp', words: '{lit} lights.', when: [{ on: 'on-air' }], ends: [{ on: 'off-air' }], count: { lit: {} }, how: { keep: true, rest: 0 },
  do: [{ play: 'picture:💡', for: 'stay', as: 'lamp' }], while: [{ when: [{ on: 'sale' }], do: [{ count: { lit: '+1' } }] }],
};
const make = (one, ...rows) => rows.forEach((row) => assert.equal(one.moments.ask('moments_make', { row }).ok, true, row.id));

test('every page draws what the server decided, and it sounds once', async () => {
  const one = await app();
  make(one, wheel);
  for (let sale = 0; sale < 12; sale += 1) {
    one.moments.hear({ on: 'sale', id: `s${sale}`, name: 'Juno', amount: 5 });
    const [message] = one.pages.splice(0).filter(({ c }) => c === 'play');
    one.go(9000);
    const won = one.said('count').at(-1).boxes.won;
    // A page has a core of its own, and another size.
    const page = await openCore({ data });
    const stage = page.open({ wide: 1080, tall: 1920, seed: sale });
    const seen = [...page.start(stage, message.row, message).out, ...page.step(stage, 9000).out];
    assert.equal(seen.find(({ c }) => c === 'count').boxes.won, won);
  }
  const sounds = one.said('sound');
  assert.equal(sounds.length, 12);
  assert.ok(sounds.every(({ file, key }) => file && key));
  assert.equal(one.said('ended').length, 12);
  assert.equal(one.soon(), 0, 'and then it rests');
});

test('a moment inside another is the person’s own one, on the server and in a page', async () => {
  const one = await app();
  const [ships] = Object.keys(data.moments);
  make(one, { id: 'inner', name: 'Inner', words: 'Inside.', do: [{ tell: '{word}' }], blanks: { word: { label: 'Word', kind: 'words', start: 'hello' } } });
  make(one, { id: 'outer', name: 'Outer', words: 'Outside.', do: [{ play: 'moment:inner' }, { play: `moment:${ships}` }] });
  one.moments.ask('moments_change', { id: 'inner', blanks: { word: 'hooray' } });
  one.moments.ask('moments_play', { id: 'outer' });
  const { row, inside } = one.pages.at(-1);
  assert.deepEqual(Object.keys(inside), ['inner'], 'what ships is there already');
  const page = await openCore({ data });
  assert.equal(page.start(page.open({}), row, { inside }).out.find(({ c }) => c === 'tell').word, 'hooray');
});

test('what stays is there again after a restart, and in a page that opens late', async () => {
  const before = await app();
  make(before, lamp, coins);
  before.moments.hear({ on: 'on-air' });
  for (const amount of [5, 7]) before.moments.hear({ on: 'sale', id: `a${amount}`, amount });
  before.go(5000);
  assert.deepEqual(before.moments.showing().map(({ row }) => row.id), ['my-lamp']);

  const after = await app({ kept: before.kept });
  const [play] = after.pages.splice(0);
  assert.equal(play.row.id, 'my-lamp');
  assert.ok(play.kept, 'as it stood');
  after.moments.hear({ on: 'sale', id: 'a7', amount: 100 });
  after.moments.hear({ on: 'sale', id: 'b', amount: 1 });
  after.go(3000);
  assert.deepEqual(after.said('count').filter(({ row }) => row === 'my-coins').map(({ boxes }) => boxes.coins), [13], 'a sale counts once, and the numbers go on');
  assert.deepEqual(after.said('count').filter(({ row }) => row === 'my-lamp').map(({ boxes }) => boxes.lit), [3]);
  after.moments.hear({ on: 'off-air' });
  after.go(3000);
  assert.deepEqual(after.moments.showing(), []);
});

test('while it is quiet nothing is seen or heard, and everything counts', async () => {
  const one = await app();
  make(one, coins, lamp);
  one.moments.hear({ on: 'on-air' });
  one.go(100);
  one.pages.length = 0;
  one.moments.quiet(true);
  assert.deepEqual(one.pages.splice(0), [{ c: 'stop' }]);
  assert.deepEqual(one.said('hush'), [{}]);
  one.moments.hear({ on: 'sale', amount: 5 });
  one.go(3000);
  assert.deepEqual([one.pages, one.said('sound')], [[], []]);
  assert.equal(one.said('count').find(({ row }) => row === 'my-coins').more.coins, 5);
  one.moments.quiet(false);
  assert.deepEqual(one.pages.map(({ row }) => row?.id), ['my-lamp'], 'what stays is back');
});

test('words become a moment, a wrong answer goes back, and nothing is kept before the person says so', async () => {
  const letters = [];
  const answers = ['Sure! Here it is.', JSON.stringify(coins)];
  const one = await app({ ai: () => async (letter) => { letters.push(letter); return { answer: answers.shift(), by: 'A made-up AI' }; } });
  const made = await one.moments.ask('moments_make', { words: 'count the coins of every sale' });
  assert.equal(made.ok, true, made.words);
  assert.equal(letters.length, 2);
  assert.ok(letters[0].includes('THE FORMAT') && letters[0].includes('count the coins'));
  assert.equal(one.moments.ask('moments_read', { id: 'my-coins' }).ok, false);
  one.moments.ask('moments_make', { row: made.row, making: made.making });
  assert.deepEqual([one.moments.ask('moments_read', { id: 'my-coins' }).on, one.said('changed')], [true, ['my-coins']]);
  const nobody = await app({ ai: () => async () => null });
  assert.equal((await nobody.moments.ask('moments_make', { words: 'anything' })).ok, false, 'with no AI it says so');
});

test('a picture and a sound of their own are used like any other, also after a restart', { skip: process.platform !== 'darwin' && 'the Mac reads how long a sound is' }, async () => {
  const folder = mkdtempSync(path.join(tmpdir(), 'own-files-'));
  const files = openOwnFiles(path.join(folder, 'kept'));
  const here = (name, bytes) => { writeFileSync(path.join(folder, name), bytes); return path.join(folder, name); };
  const [boing] = data.sounds.boing.takes;
  const sound = path.join(folder, `my_entrance${path.extname(boing.file)}`);
  copyFileSync(new URL(`../${boing.file}`, import.meta.url), sound);
  const dog = here('My dog.png', Buffer.from('89504e470d0a1a0a0000000d49484452', 'hex'));

  const one = await app({ files });
  const bring = (file, name) => one.moments.ask('moments_piece', { file, name });
  assert.deepEqual([bring(dog).value, bring(sound).value, bring(dog, 'Again').value], ['picture:my-dog', 'sound:my-entrance', 'picture:my-dog']);
  const { file } = one.pages.at(-1).data.pictures['my-dog'];
  assert.equal(readFileSync(files.at(file)).length, 16, 'a page finds it');
  assert.deepEqual([files.at('own/../../etc/hosts'), files.at('pieces/x.png')], [null, null]);
  for (const [wrong, why] of [[here('song.mp3', 'just words'), /no picture, sound or video/], [here('broken.mp3', 'ID3 and nothing'), /can’t play/], ['my-dog.png', /no such file/], [undefined, /no such file/]]) {
    const said = bring(wrong);
    assert.equal(said.ok, false);
    assert.match(said.words, why);
  }
  make(one, { id: 'walk-on', words: 'I walk on.', do: [{ play: 'sound:my-entrance' }, { play: 'picture:my-dog' }], how: { rest: 0 } });
  one.go(1000);

  const after = await app({ files, kept: one.kept });
  after.moments.ask('moments_play', { id: 'walk-on' });
  const [heard] = after.said('sound');
  assert.equal(files.at(heard.file), path.join(folder, 'kept', path.basename(heard.file)));
  assert.ok(Math.abs(heard.ms - boing.ms) < 60, 'and it lasts as long as it is');
  assert.ok(after.moments.showing()[0].data.pictures['my-dog'], 'a page that opens late gets it first');
  assert.equal((await app()).moments.ask('moments_piece', { file: dog }).ok, false, 'with no folder it says so');
});

test('while they still try things nothing is kept, and an AI can change what isn’t kept', async () => {
  const letters = [];
  const slower = { ...coins, do: [...coins.do.slice(0, 2), { text: '{coins}', for: 9000 }] };
  const one = await app({ ai: () => async (letter) => { letters.push(letter); return { answer: JSON.stringify(slower), by: 'A made-up AI' }; } });
  const tried = one.moments.ask('moments_change', { row: coins, keep: false, put: { at: 'icon', value: 'symbol:star.fill' } });
  assert.deepEqual([tried.row.icon, tried.sentence.head.length > 0], ['symbol:star.fill', true]);
  const made = await one.moments.ask('moments_change', { row: tried.row, keep: false, words: 'slower' });
  assert.deepEqual([made.row.id, made.row.do[2].for, letters.length], ['my-coins', 9000, 1]);
  assert.ok(letters[0].includes('symbol:star.fill') && letters[0].includes('slower'));
  assert.equal(one.moments.ask('moments_read', { id: 'my-coins' }).ok, false);
});

test('a core that broke is opened again with everything that was written', async () => {
  const real = await openCore({ data });
  const opened = [];
  let broke = 0;
  const core = {
    rows: real.rows, get broke() { return broke; },
    open(how) { const stage = real.open(how); opened.push(() => real.close(stage)); return stage; },
    keeper(what, more) { const answer = real.keeper(what, more); if (what === 'open') opened.push(() => real.keeper('close', { keeper: answer.keeper })); return answer; },
    ...Object.fromEntries(['start', 'back', 'hear', 'fill', 'stop', 'end', 'step', 'keep', 'close'].map((name) => [name, (...given) => real[name](...given)])),
  };
  const one = await app({ core });
  make(one, coins, lamp);
  one.moments.hear({ on: 'on-air' });
  one.go(5000);
  broke += 1;
  opened.splice(0).forEach((gone) => gone());
  one.pages.length = 0;
  one.moments.hear({ on: 'sale', amount: 5 });
  assert.equal(one.said('trouble').length, 1);
  assert.deepEqual(one.pages.map(({ c, row }) => row?.id ?? c), ['stop', 'my-lamp']);
  one.moments.hear({ on: 'sale', amount: 6 });
  one.go(3000);
  assert.equal(one.said('count').find(({ row }) => row === 'my-coins').boxes.coins, 6);
});

test('a wish for something else than a moment is refused in plain words', async () => {
  const { moments } = await app();
  assert.deepEqual(moments.ask('moment:count', {}), { ok: false, kind: 'asked', words: 'There is no “moment:count”.' });
  assert.equal(moments.ask('moments_play', { id: 'nope' }).ok, false);
  assert.ok(moments.ask('moments_find', { whole: false }).groups.length > 3);
});
