// Two computers, one moment: real cores, a made-up line, and games played by simple hands until somebody has won.
//   node --test test/far.test.mjs
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { joinData } from '../do-work/build.mjs';
import { openCore } from '../do-work/moments.mjs';
import { openFar } from '../show/far.mjs';
import { openGame } from './two.mjs';

const data = joinData();
const moments = data.moments;
const LINES = {
  near: { late: 20, uneven: 15, lost: 0.05, twice: 0.05 },
  usual: { late: 80, uneven: 60, lost: 0.05, twice: 0.05 },
  far: { late: 200, uneven: 90, lost: 0.05, twice: 0.05 },
};
/** Another shape and another size, so that shares count. */
const sizes = { Maya: { wide: 2560, tall: 1440 } };
const share = (seat, [x, y]) => [x / seat.wide, y / seat.tall];
const at = (seat, x, y) => [x * seat.wide, y * seat.tall];
const every = (seat, ms, name = 'did') => { if (seat.now - (seat[name] ?? -Infinity) < ms) return false; seat[name] = seat.now; return true; };
const spot = (seat, thing) => seat.find(thing)?.spot;
const notNotes = (words) => words.filter((one) => !/^Waiting for|left$/.test(one));
const shake = (seat) => every(seat, 1200) && seat.hear({ on: 'shake', name: seat.name });

/** Hands for each game, and what must be read at its end. */
const GAMES = {
  'sea-pong': { hands: { Juno: (s) => s.point([s.wide / 2, spot(s, 'ball')?.[1] ?? s.tall / 2]),
    Maya: (s) => s.point(at(s, 0.5 + 0.5 * Math.sin(s.now / 300), s.now < 9000 ? share(s, spot(s, 'ball') ?? [0, s.tall / 2])[1] : 0.5 + 0.4 * Math.sin(s.now / 400))) }, says: /went down! The other captain wins/ },
  'penalty-dock': { hands: { Juno: (s) => s.point(at(s, share(s, spot(s, 'ball') ?? [s.wide / 2, 0])[0], 0.9)), Maya: (s) => spot(s, 'ball') && s.now > 4000 && every(s, 2600) && s.press(spot(s, 'ball')) }, says: /(keeper|shooter) wins/ },
  tug: { hands: { Juno: (s) => spot(s, 'red') && every(s, 450) && s.press(spot(s, 'red')), Maya: (s) => spot(s, 'blue') && every(s, 200) && s.press(spot(s, 'blue')) }, says: /Blue wins/ },
  'hot-potato': { hands: { Juno: (s) => spot(s, 'potato') && every(s, 1700) && s.press(spot(s, 'potato')), Maya: (s) => spot(s, 'potato') && every(s, 1100) && s.press(spot(s, 'potato')) }, says: /BOOM/ },
  'high-noon': { hands: { Juno: () => {}, Maya: (s) => s.words.includes('DRAW!') && spot(s, 'trigger') && every(s, 9000) && s.press(spot(s, 'trigger')) }, says: /Fastest gun: Maya!/ },
  'draw-and-guess': { blanks: { word: 'cat' }, hands: { Juno: (s) => s.point(at(s, 0.5 + 0.3 * Math.cos(s.now / 500), 0.5 + 0.3 * Math.sin(s.now / 700))),
    Maya: (s) => { const nth = Math.floor(s.now / 900) - 4; const key = [...'dog', null, null, ...'cat'][nth]; if (key && s.nth !== nth) s.hear({ on: 'key', key }); s.nth = nth; } }, says: /Maya got it: cat!/ },
  'cursor-tag': { hands: { Juno: (s) => s.point(at(s, 0.5 + 0.3 * Math.cos(s.now / 900), 0.5 + 0.3 * Math.sin(s.now / 900))),
    Maya: (s) => s.point(at(s, ...(s.now % 4000 < 2000 ? share(s, spot(s, 'cat') ?? [0, 0]) : [0.8, 0.2 + 0.1 * Math.sin(s.now / 300)]))) }, says: /got the cat 5 times|Time!/ },
  'keep-it-up': { hands: Object.fromEntries(['Juno', 'Maya'].map((name, nth) => [name, (s) => { const b = spot(s, 'balloon'); if (b && b[1] / s.tall > 0.45 + nth * 0.06 && every(s, 500)) s.press(b); }])), says: /beat the sky|floor wins|cat wins/ },
  'high-five': { hands: { Juno: (s) => s.now > 900 && shake(s), Maya: (s) => { s.point(at(s, 0.6 + 0.1 * Math.sin(s.now / 90), 0.5)); if (s.now > 1300) shake(s); } }, sounds: /clap/ },
};

/** Watches every frame of the friend's screen, and says what an eye would mind. */
function watch(game) {
  const { Juno, Maya } = game.seats;
  const truth = new Map();
  const seen = { off: 0, worst: 0, back: 0, where: '' };
  const gone = new Set();
  let read = 0;
  game.each = () => {
    for (const { thing } of Juno.things.views(Juno.now).list) {
      const list = truth.get(thing.piece) ?? [];
      list.push({ t: Juno.now, at: share(Juno, thing.spot) });
      if (list.length > 60) list.shift();
      truth.set(thing.piece, list);
    }
    for (; read < Maya.said.length; read += 1) {
      const c = Maya.said[read];
      if (c.c === 'leave') gone.add(c.piece);
      if (c.c === 'show' && gone.has(c.piece)) seen.back += 1;
    }
    for (let i = 0; i < Maya.numbers.length; i += 8) {
      const piece = Maya.numbers[i];
      if (gone.has(piece)) seen.back += 1;
      const thing = Maya.things.get(piece);
      // What is at Maya's own hand is ahead of Juno's picture. That is tested by itself.
      if (!thing || thing.who === 'Maya' || /Maya/.test(thing.thing) || !truth.has(piece)) continue;
      const here = share(Maya, [Maya.numbers[i + 1], Maya.numbers[i + 2]]);
      const off = Math.min(...truth.get(piece).map((one) => Math.hypot(one.at[0] - here[0], one.at[1] - here[1])));
      if (off > seen.worst) Object.assign(seen, { worst: off, where: `${thing.thing} at ${Math.round(Maya.now)}` });
    }
  };
  return seen;
}

for (const [id, { hands, says, sounds, blanks }] of Object.entries(GAMES)) {
  for (const [name, line] of Object.entries(LINES)) {
    test(`${id}, ${name}: played to the end, and it is the same game on both screens`, async (t) => {
      const game = await openGame({ data, row: moments[id], blanks, hands, line, sizes });
      const seen = watch(game);
      assert.ok(game.run(140_000, () => game.over), 'it ends on both');
      const { Juno, Maya } = game.seats;
      assert.deepEqual(notNotes(Maya.words), notNotes(Juno.words));
      if (says) assert.match(Maya.words.join('\n'), says);
      // Her own press sounds at once, so the order may differ. How often may not.
      assert.deepEqual(Maya.sounds.map((one) => one.name).sort(), Juno.sounds.map((one) => one.name).sort());
      if (sounds) assert.match(Maya.sounds.map((one) => one.name).join(), sounds);
      assert.equal(Maya.ended, Juno.ended);
      assert.equal(seen.back, 0, 'nothing comes back from the dead');
      assert.ok(seen.worst < 0.03, `${seen.where} was ${seen.worst.toFixed(3)} of a screen from where it ever was`);
      const most = Object.values(game.line.seconds).map((seconds) => Math.max(...seconds.filter(Boolean)));
      assert.ok(most.every((bytes) => bytes < 40_000) && game.line.longest < 16_000, `${most}, longest ${game.line.longest}`);
      t.diagnostic(`bytes in the busiest second ${most.join(' there, ')} back; ${Math.round(game.ends.Maya.behind)} ms behind; off by ${(seen.worst * 100).toFixed(1)} % (${seen.where}); a step ${(Maya.cost / game.frames).toFixed(2)} ms, with the core ${(Juno.cost / game.frames).toFixed(2)} ms`);
    });
  }
}

const quiet = { Juno: () => {}, Maya: () => {} };
const pong = (more) => openGame({ data, row: moments['sea-pong'], hands: GAMES['sea-pong'].hands, line: LINES.usual, sizes, ...more });

test('half a second into the rally my paddle stands at my pointer, then in every frame, and keeps its edge', async () => {
  for (const [name, line] of Object.entries(LINES)) {
    const game = await pong({ line });
    const { Maya } = game.seats;
    let first = null;
    let last = null;
    const across = new Set();
    game.each = () => {
      const paddle = Maya.find('Maya-paddle');
      if (!paddle) return;
      const half = paddle.size[1] / 2;
      const off = Math.abs(paddle.spot[1] - Math.min(Maya.tall - half, Math.max(half, Maya.pointer[1]))) / Maya.tall;
      // Before the rally it stands still, however long the countdown is. Then this end has to learn whose hand it is in.
      if (off >= 0.001) { first ??= Maya.now; last = Maya.now; }
      across.add(Math.round(paddle.spot[0]));
    };
    game.run(11_000);
    assert.ok(first !== null && last - first < 500, `${name}: ${Math.round(last - first)} ms until it is in my hand`);
    assert.ok(Maya.now - last > 6000, `${name}: a rally long enough to say so, ${Math.round(Maya.now - last)} ms`);
    assert.ok(Math.max(...across) - Math.min(...across) <= 2, `its edge: ${[...across]}`);
  }
});

test('my name goes with my mouse, and the cat that chases me does not sit on my pointer', async () => {
  const game = await openGame({ data, row: moments['cursor-tag'], hands: GAMES['cursor-tag'].hands, line: LINES.usual, sizes });
  game.run(3000);
  const { Maya } = game.seats;
  let worst = 0;
  let name = 0;
  game.each = () => {
    const [dot, tag] = [Maya.find('Maya-dot'), Maya.find('Maya-tag')];
    if (Maya.now % 4000 < 2200) return; // she jumps to another place then
    worst = Math.max(worst, Math.hypot(dot.spot[0] - Maya.pointer[0], dot.spot[1] - Maya.pointer[1]) / Maya.wide);
    name = Math.max(name, Math.hypot(tag.spot[0] - dot.spot[0], tag.spot[1] - dot.spot[1]) / Maya.wide);
  };
  game.run(3900);
  assert.ok(worst < 0.002, `the mouse is off by ${worst}`);
  assert.ok(name < 0.02, `the name is off by ${name}`);
});

test('what I press gives way in the next frame, and is not done twice when the answer comes', async () => {
  const game = await openGame({ data, row: moments['penalty-dock'], hands: quiet, line: LINES.far, sizes });
  game.run(2300);
  const { Maya } = game.seats;
  const before = Maya.said.length;
  Maya.press(spot(Maya, 'ball'));
  game.step();
  const now = Maya.said.slice(before);
  const { move } = moments['penalty-dock'].while[0].do.find((step) => step.change === 'ball');
  assert.deepEqual(now.map((c) => c.c === 'sound' ? c.name : c.move).filter(Boolean), [move, 'punch']);
  game.run(1200);
  const ball = Maya.find('ball').piece;
  assert.equal(Maya.said.slice(before).filter((c) => c.c === 'move' && c.piece === ball).length, 1);
  assert.equal(Maya.sounds.filter((one) => one.name === 'punch').length, game.seats.Juno.sounds.filter((one) => one.name === 'punch').length);
});

test('a friend hits what they saw, not what has flown on since', async () => {
  const row = { id: 'catch', words: 'Catch it.', who: 'together', people: [2, 2], do: [{ play: 'picture:⚽', as: 'ball', for: 'stay', with: { size: 0.03, force: 'bounce', speed: 1.6 } }],
    while: [{ when: [{ on: 'tap', if: { thing: 'ball' } }], do: [{ count: { hits: '+1' } }] }], count: { hits: {} } };
  const game = await openGame({ data, row, line: LINES.far, sizes, hands: { Juno: () => {}, Maya: (s) => s.now > 1500 && spot(s, 'ball') && every(s, 700, 'hit') && (s.pressed = (s.pressed ?? 0) + 1) && s.press(spot(s, 'ball')) } });
  game.run(12_000);
  const hits = game.seats.Juno.said.filter((c) => c.c === 'count').length;
  assert.ok(hits >= game.seats.Maya.pressed - 1, `${hits} of ${game.seats.Maya.pressed}`);
});

test('both begin together, however long the friend takes', async () => {
  const game = await openGame({ data, row: moments['sea-pong'], late: ['Maya'], line: LINES.usual });
  game.run(3000);
  const { Juno } = game.seats;
  assert.deepEqual(Juno.words, ['Waiting for Maya…']);
  assert.equal(Juno.sounds.length, 0);
  game.join('Maya');
  game.run(3000);
  const { Maya } = game.seats;
  assert.deepEqual(Maya.sounds.map((one) => one.name), Juno.sounds.map((one) => one.name));
  const late = Maya.sounds[0].at + 3000 - Juno.sounds[0].at;
  assert.ok(late > 0 && late < 350, `the sea is heard ${late} ms later`);
  assert.ok(!/^Waiting/.test(Juno.find('words')?.words), 'the word is gone');
});

test('what flies, flies evenly, though the line does not', async (t) => {
  const row = { id: 'fly', words: 'It flies.', who: 'together', people: [2, 2], do: [{ play: 'picture:⚽', as: 'ball', for: 'stay', with: { size: 0.05, force: 'bounce', speed: 1 } }] };
  for (const [name, line] of Object.entries(LINES)) {
    const game = await openGame({ data, row, hands: quiet, line: { ...line, lost: 0.1 }, sizes });
    game.run(2500);
    const steps = [];
    let before = null;
    let way = null;
    let back = 0;
    game.each = () => {
      const here = share(game.seats.Maya, spot(game.seats.Maya, 'ball'));
      if (before) {
        const now = [here[0] - before[0], (here[1] - before[1]) * 0.6];
        // Away from the edges it goes on the same way.
        const free = here.every((side) => side > 0.12 && side < 0.88);
        if (free && way) { steps.push(Math.hypot(...now)); if (now[0] * way[0] < 0) back += 1; }
        way = free ? now : null;
      }
      before = here;
    };
    game.run(10_000);
    steps.sort((one, other) => one - other);
    const middle = steps[Math.floor(steps.length / 2)];
    t.diagnostic(`${name}: a step is ${(middle * 2560).toFixed(1)} points, the longest ${(steps.at(-1) * 2560).toFixed(1)}, the shortest ${(steps[0] * 2560).toFixed(1)}`);
    assert.equal(back, 0, 'never back');
    assert.ok(steps.at(-1) < middle * 2 && steps[0] > middle * 0.3, `${steps[0]} ${middle} ${steps.at(-1)}`);
  }
});

test('what has come to rest lies in the same place, whatever got lost', async () => {
  const row = { id: 'heap', words: 'A heap.', who: 'together', people: [2, 2], do: [{ play: 'picture:gold-coin', for: 'stay', with: { many: 30, size: 0.05, force: 'pile' } }] };
  const game = await openGame({ data, row, hands: quiet, line: { ...LINES.usual, lost: 0.4 }, sizes });
  game.run(12_000);
  const { Juno, Maya } = game.seats;
  assert.equal(Juno.numbers.length, 0, 'it rests');
  for (const { thing } of Juno.things.views(Juno.now).list) {
    const [here, there] = [share(Juno, thing.spot), share(Maya, Maya.things.get(thing.piece).spot)];
    assert.ok(Math.hypot(here[0] - there[0], here[1] - there[1]) < 0.0005, `${here} ${there}`);
  }
});

test('a thing that sits on a pointer ends where the pointer stopped, whatever got lost', async () => {
  const row = { id: 'hands', words: 'Hands.', who: 'together', people: [2, 2], where: 'cursor', do: [{ play: 'picture:✋', as: '{name}-hand', for: 'stay', with: { place: 'pointer', size: 0.05 } }] };
  const game = await openGame({ data, row, line: { ...LINES.usual, lost: 0.4 }, sizes, hands: { Maya: () => {}, Juno: (s) => s.point(at(s, 0.2 + 0.05 * (Math.floor(s.now / 700) % 12), 0.5)) } });
  game.run(1000);
  for (let stop = 0; stop < 15; stop += 1) {
    game.run(700 - (game.line.now % 700) + 650);
    const [here, there] = Object.values(game.seats).map((seat) => share(seat, spot(seat, 'Juno-hand')));
    assert.ok(Math.abs(here[0] - there[0]) < 0.0005, `${here} ${there}`);
  }
});

test('holes in the line and a computer that stumbles: it glides on, never back, and is where it was', async (t) => {
  const row = { id: 'fly', words: 'It flies.', who: 'together', people: [2, 2], do: [{ play: 'picture:⚽', as: 'ball', for: 'stay', with: { size: 0.05, force: 'bounce', speed: 1 } }] };
  const holes = Array.from({ length: 12 }, (_, i) => [3000 + i * 970, 3240 + i * 970]);
  const play = async (more) => {
    const game = await openGame({ data, row, hands: quiet, line: LINES.usual, sizes, ...more });
    const truth = [];
    const steps = [];
    const offs = [];
    let [before, shown, back] = [null, 0, 0];
    game.each = () => {
      const { Juno, Maya } = game.seats;
      if (!spot(Juno, 'ball')) return;
      truth.push({ t: Juno.now, at: share(Juno, spot(Juno, 'ball')) });
      if (Maya.now < 2500 || !spot(Maya, 'ball')) return;
      const here = share(Maya, spot(Maya, 'ball'));
      if (before) steps.push(Math.hypot(here[0] - before[0], (here[1] - before[1]) * 0.6));
      before = here;
      const time = game.ends.Maya.shown;
      if (time < shown) back += 1;
      shown = time;
      const then = truth.reduce((near, one) => (Math.abs(one.t - time) < Math.abs(near.t - time) ? one : near));
      offs.push(Math.hypot(here[0] - then.at[0], here[1] - then.at[1]));
    };
    game.run(15_000);
    for (const list of [steps, offs]) list.sort((one, other) => one - other);
    return { back, middle: steps[Math.floor(steps.length / 2)], longest: steps.at(-1), off: offs[Math.floor(offs.length * 0.95)], worst: offs.at(-1) };
  };
  const even = await play();
  assert.ok(even.off < 0.006 && even.worst < 0.03, JSON.stringify(even));
  const broken = await play({ line: { ...LINES.usual, breaks: holes } });
  assert.ok(broken.longest < broken.middle * 5, JSON.stringify(broken));
  const stumbles = await play({ busy: { Juno: holes.filter((_, i) => i % 3 === 0) } });
  assert.equal(stumbles.back, 0, 'time never goes back');
  assert.ok(stumbles.longest < stumbles.middle * 5, JSON.stringify(stumbles));
  t.diagnostic(`95 of 100 pictures are within ${(even.off * 100).toFixed(2)} % of the truth, the worst ${(even.worst * 100).toFixed(1)} %; with holes of 240 ms the longest step is ${(broken.longest / broken.middle).toFixed(1)} usual ones, with a stumbling computer ${(stumbles.longest / stumbles.middle).toFixed(1)}`);
});

test('a very slow line asks twice, and hears the beginning once', async () => {
  const names = Object.keys(data.sounds).slice(0, 24);
  const row = { id: 'sounds', words: 'Many sounds.', who: 'together', people: [2, 2], do: names.map((name, nth) => ({ play: `sound:${name}`, at: nth * 40 })), while: [{ when: [{ on: 'tap' }], do: [{ text: 'x' }] }] };
  const game = await openGame({ data, row, hands: quiet, line: { late: 300 } });
  game.run(4000);
  assert.deepEqual(game.seats.Maya.sounds.map((one) => one.name), names);
});

test('a picture that comes too late brings nobody back', async () => {
  const friend = await alone();
  friend.send(show({ piece: 40, moves: true }));
  friend.send({ c: 'leave', piece: 40, leave: 'fade' });
  friend.from({ k: 'at', t: 700, p: [40, 2000, 2000, 0, 100, 100], h: [] });
  assert.ok(!friend.step().length);
  for (let i = 0; i < 5; i += 1) { friend.step(16); assert.equal(friend.far.frame(1).length, 0); }
});

test('four hundred things at once come in messages that fit', async () => {
  const row = { id: 'crowd', words: 'A crowd.', who: 'together', people: [2, 2], do: [{ play: 'picture:confetti', for: 'stay', with: { many: 400, size: 0.02, force: 'bounce' } }] };
  const game = await openGame({ data, row, hands: quiet, line: LINES.usual, sizes });
  game.run(5000);
  assert.equal(game.seats.Maya.things.size, 400);
  assert.ok(game.line.longest < 16_000, `${game.line.longest}`);
  assert.ok(Math.max(...game.line.seconds['Juno>Maya'].slice(2)) < 40_000, `${game.line.seconds['Juno>Maya']}`);
});

test('nobody is waited for in words before they are late', async () => {
  const game = await openGame({ data, row: moments.tug, hands: GAMES.tug.hands, line: LINES.far });
  game.run(4000);
  for (const seat of Object.values(game.seats)) assert.ok(!seat.words.some((one) => /^Waiting/.test(one)), `${seat.words}`);
});

test('a break of five seconds: both wait and say for whom, and it goes on by itself', async () => {
  const game = await pong({ line: { ...LINES.usual, breaks: [[6000, 11_000]] } });
  const seen = watch(game);
  game.run(7900);
  const { Juno, Maya } = game.seats;
  assert.ok(!Juno.words.slice(1).some((one) => /^Waiting/.test(one)), 'not at once');
  game.run(1000);
  assert.equal(Juno.words.at(-1), 'Waiting for Maya…');
  assert.equal(Maya.words.at(-1), 'Waiting for Juno…');
  const [here, there] = [spot(Juno, 'ball').join(), spot(Maya, 'ball').join()];
  game.run(1500);
  assert.equal(spot(Juno, 'ball').join(), here, 'everything stands still');
  assert.equal(spot(Maya, 'ball').join(), there);
  game.run(1500);
  assert.notEqual(spot(Juno, 'ball').join(), here, 'it goes on');
  assert.notEqual(spot(Maya, 'ball').join(), there);
  for (const seat of [Juno, Maya]) assert.ok(![...seat.things.views(seat.now).list].some(({ thing }) => /^Waiting/.test(thing.words) && !thing.going));
  assert.ok(game.run(120_000, () => game.over));
  assert.deepEqual(notNotes(Maya.words), notNotes(Juno.words));
  const heard = Maya.sounds.map((one) => one.name);
  assert.ok(heard.length <= Juno.sounds.length && heard.length >= Juno.sounds.length - 8, 'a sound too late is left out, none comes twice');
  assert.equal(seen.back, 0);
});

test('what I press while the line is gone gives way to nothing: nobody over there hears it', async () => {
  const game = await openGame({ data, row: moments['penalty-dock'], hands: quiet, line: { ...LINES.usual, breaks: [[3000, 9000]] } });
  game.run(6000);
  const { Maya } = game.seats;
  const ball = Maya.find('ball');
  const before = Maya.said.length;
  Maya.press(ball.spot);
  game.run(500);
  assert.deepEqual(Maya.said.slice(before).filter((c) => c.c === 'move' || c.c === 'sound'), []);
});

test('twenty seconds of silence end it on both sides, with a word about who left', async () => {
  const game = await pong({ line: { ...LINES.usual, breaks: [[6000, 200_000]] } });
  assert.ok(game.run(40_000, () => game.over));
  assert.ok(game.line.now > 27_000 && game.line.now < 33_000, `${game.line.now}`);
  assert.equal(game.seats.Juno.words.at(-1), 'Maya left');
  assert.equal(game.seats.Maya.words.at(-1), 'Juno left');
  for (const seat of Object.values(game.seats)) assert.ok(!seat.things.views(seat.now + 5000).list.length, 'nothing stays');
});

test('the goodbye of a row is said on a computer that lost the line, too', async () => {
  const row = { id: 'bye', words: 'A row.', who: 'together', people: [2, 2], do: [{ play: 'picture:⚽', as: 'ball', for: 'stay' }], goodbye: [{ text: 'So long!', for: 1000 }, { set: { light: 'night' } }] };
  const game = await openGame({ data, row, line: { breaks: [[3000, 200_000]] }, hands: quiet });
  assert.ok(game.run(40_000, () => game.over));
  assert.ok(game.seats.Juno.words.includes('So long!'));
  assert.ok(game.seats.Maya.words.includes('So long!'));
  assert.ok(!game.seats.Maya.said.some((c) => c.c === 'set'));
});

test('Escape: a friend is out at once, whoever started it ends it for all', async () => {
  const two = await pong();
  two.run(5000);
  two.seats.Maya.stop();
  assert.equal(two.seats.Maya.ended, 'stopped');
  assert.equal(two.seats.Maya.things.size, 0);
  assert.ok(two.run(6000, () => two.seats.Juno.ended));
  assert.ok(two.seats.Juno.words.includes('Maya left'));

  const other = await pong();
  other.run(5000);
  other.seats.Juno.stop();
  assert.ok(other.run(160, () => other.seats.Maya.ended), 'as fast as the line');
  assert.equal(other.seats.Maya.things.size, 0);

  const three = await openGame({ data, row: moments['keep-it-up'], people: ['Juno', 'Maya', 'Pax'], line: LINES.usual, hands: { ...GAMES['keep-it-up'].hands, Pax: () => {} } });
  three.run(3000);
  three.seats.Pax.stop();
  three.run(1500);
  assert.ok(three.seats.Maya.words.includes('Pax left') && three.seats.Juno.words.includes('Pax left'));
  assert.ok(three.run(100_000, () => three.seats.Juno.ended && three.seats.Maya.ended));
  assert.match(three.seats.Maya.words.join(), /beat the sky|floor wins|cat wins/);
});

test('who comes late sees what is there, without arrivals and in its order', async () => {
  const game = await openGame({ data, row: moments['keep-it-up'], people: ['Juno', 'Maya', 'Pax'], line: LINES.usual, sizes: { Pax: sizes.Maya }, hands: GAMES['keep-it-up'].hands, late: ['Pax'] });
  game.run(6000);
  game.join('Pax');
  game.run(1000);
  const { Juno, Pax } = game.seats;
  const names = (seat) => seat.things.views(seat.now).list.filter(({ thing }) => !thing.going && !/^Waiting|left$/.test(thing.words)).map(({ thing }) => thing.thing).filter((one) => one !== 'who');
  assert.deepEqual(names(Pax), names(Juno));
  assert.equal(Pax.read('score'), Juno.read('score'));
  assert.ok(Pax.said.filter((c) => c.c === 'show' && c.thing === 'balloon').every((c) => c.back && c.move === null));
});

test('a sure message that got lost all the same is asked for again', async () => {
  let dropped = 0;
  const game = await openGame({ data, row: moments.tug, hands: GAMES.tug.hands, line: LINES.usual, change: (message) => {
    if (message.k !== 'do' || message.t < 3000 || dropped) return message;
    dropped = game.line.now;
    return { ...message, id: 'lost' };
  } });
  let asked = null;
  game.passed = (message) => { if (message.k === 'again' && dropped) asked ??= game.line.now; };
  assert.ok(game.run(60_000, () => game.over));
  assert.ok(asked - dropped < 1500, `asked after ${asked - dropped} ms`);
  assert.equal(game.seats.Maya.words.at(-1), game.seats.Juno.words.at(-1));
});

test('eight people in one game', async () => {
  const people = ['Juno', 'Maya', 'Pax', 'Sam', 'Ada', 'Kim', 'Lee', 'Noa'];
  const hands = Object.fromEntries(people.map((name, nth) => [name, (s) => s.point(at(s, 0.5 + 0.4 * Math.cos(s.now / 900 + nth), 0.5 + 0.4 * Math.sin(s.now / 700 + nth)))]));
  const game = await openGame({ data, row: moments['cursor-tag'], people, line: LINES.usual, hands });
  game.run(8000);
  for (const name of people) for (const who of people) assert.ok(game.seats[name].find(`${who}-dot`), `${name} sees ${who}`);
  const each = Math.max(...Object.entries(game.line.seconds).filter(([way]) => way.startsWith('Juno')).map(([, seconds]) => Math.max(...seconds.filter(Boolean))));
  assert.ok(each < 40_000, `${each} bytes to each`);
});

test('forty moving things cost less than 40 KB a second, and a hand that rests costs next to nothing', async (t) => {
  const row = { id: 'many', words: 'Many.', who: 'together', people: [2, 2], do: [{ play: 'picture:gold-coin', for: 'stay', with: { many: 40, size: 0.03, force: 'bounce' } }] };
  let still = false;
  const game = await openGame({ data, row, line: LINES.usual, hands: { Juno: () => {}, Maya: (s) => s.point(still ? s.pointer : at(s, 0.5 + 0.4 * Math.sin(s.now / 300), 0.5)) } });
  game.run(6000);
  still = true;
  game.run(5000);
  const [there, back] = [game.line.seconds['Juno>Maya'], game.line.seconds['Maya>Juno']];
  assert.ok(Math.max(...there) < 40_000 && Math.max(...back) < 8000, `${there} | ${back}`);
  assert.ok(back[9] < 400, `a still hand: ${back[9]}`);
  t.diagnostic(`forty things: ${there[4]} bytes a second there, a moving hand ${back[4]}, a still one ${back[9]}; reading it ${(game.seats.Maya.cost / game.frames).toFixed(2)} ms a frame`);
});

// ---- What another computer may do here ----

/** A friend's end that somebody talks to who doesn't keep to the rules. */
async function alone(row = moments['sea-pong']) {
  const core = await openCore({ data: structuredClone(data) });
  let now = 0;
  const told = [];
  const far = openFar({ core, people: ['Juno', 'Maya'], me: 'Maya', from: 'Juno', id: 'g', clock: () => now, say: (message) => told.push(message), pieces: ['picture:my-dog'] });
  far.call({ do: 'open', wide: 1000, tall: 500 });
  far.call({ do: 'start', stage: 1, row });
  let n = 0;
  const from = (more) => far.hear({ type: 'moment', say: 'game', id: 'g', t: now, ...more }, 'Juno');
  from({ k: 'now', n: 0, part: 0, of: 1, out: [] });
  const step = (ms = 200) => { now += ms; from({ k: 'at', p: [], h: [] }); return far.call({ do: 'step', stage: 1, ms }).out; };
  step();
  return { far, told, step, from, send(...out) { from({ k: 'do', n: (n += 1), out }); return step(); } };
}
const show = (more) => ({ c: 'show', piece: 5, thing: 'x', kind: 'picture', name: 'gold-coin', at: [0.5, 0.5], size: [0.1, 0.1], with: {}, moves: false, taps: false, for: 'stay', seed: 1, front: 1, move: 'pop', ...more });

test('only commands of the list come through, and only what may be in them', async () => {
  const friend = await alone();
  for (const c of ['set', 'unset', 'tell', 'count', 'wants', 'constructor', '__proto__', 'eval']) assert.deepEqual(friend.send({ c, name: 'light', value: 'night', word: 'x' }), [], c);
  for (const thing of ['cursor', 'view', 'icon', 'stickers']) assert.deepEqual(friend.send({ c: 'app', thing, who: 'Juno', move: 'hop' }), [], `${thing}: the row moves no cursor`);
  for (const bad of [{ name: 'https://evil.example/x.png' }, { name: '../../secret' }, { name: 'nobody-knows' }, { kind: 'live', name: 'camera' }, { kind: 'moment', name: 'tug' }, { piece: -1 }, { piece: 1.5 }, { piece: 16_000_001 }, { at: ['a', 1] }, { at: null }, { name: 'constructor' }]) assert.deepEqual(friend.send(show(bad)), [], JSON.stringify(bad));
  assert.equal(friend.send(show({ piece: 6, name: 'my-dog' })).length, 1, 'what came with the invitation');
  assert.equal(friend.send(show({ piece: 7, name: '🌮' })).length, 1);
  const [big] = friend.send(show({ piece: 8, size: [99, 99], at: [77, -5], front: 1e99, html: '<b>', with: { size: 5, speed: 99, colour: 'red;background:url(x)', material: 'nope', look: 'nope', evil: 1, loud: 4 } }));
  assert.deepEqual(big.with, { size: 1, speed: 4, loud: data.limits['friend-loud'].value });
  assert.equal(big.html, undefined);
  assert.ok(big.size[0] <= 4000 && big.at[0] <= 2000 && big.at[1] >= -500);
  assert.deepEqual(friend.send({ c: 'sound', piece: 9, kind: 'sound', name: 'nope', loud: 1 }), []);
  assert.equal(friend.send({ c: 'sound', piece: 9, kind: 'sound', name: 'splash', loud: 9, file: 'http://x' })[0].loud, data.limits['friend-loud'].value);
  assert.equal(friend.send({ c: 'sound', piece: 10, kind: 'sound', name: 'splash', file: 'http://x' })[0].file, undefined);
});

test('a sure message that comes twice is done once, and one that came too early waits', async () => {
  const friend = await alone();
  const again = (n) => friend.from({ k: 'do', n, out: [{ c: 'sound', piece: 30 + n, kind: 'sound', name: 'splash', loud: 1 }] });
  again(1); again(1); again(3);
  assert.equal(friend.step().length, 1);
  again(2); again(3);
  assert.deepEqual(friend.step().map((c) => c.piece), [32, 33]);
  const before = friend.told.length;
  again(1); again(2);
  for (let i = 0; i < 6; i += 1) friend.step();
  assert.ok(!friend.told.slice(before).some((one) => one.k === 'again'), 'nobody asks because of an old one');
});

test('words are cleaned as everywhere', async () => {
  const friend = await alone();
  const say = (piece, words) => friend.send(show({ piece, kind: 'words', words, size: [0.3, null] }))[0]?.words;
  assert.equal(say(20, 'go to https://evil.example/a now'), 'go to now');
  assert.equal(say(21, 'call +1 (212) 555-0199 ok'), 'call ok');
  assert.equal(say(22, 'x'.repeat(900)).length, 280);
  assert.equal(say(23, 'www.evil.example'), undefined);
  assert.equal(friend.send({ c: 'change', piece: 20, words: 'mail me@example.com please' })[0].words, 'mail please');
});

test('a cursor moves only when the row said so', async () => {
  const friend = await alone(moments['high-five']);
  assert.equal(friend.send({ c: 'app', thing: 'cursor', who: 'Juno', move: 'hop' }).length, 1);
  assert.deepEqual(friend.send({ c: 'app', thing: 'cursor', who: 'Somebody', move: 'hop' }), []);
  assert.deepEqual(friend.send({ c: 'app', thing: 'view', who: 'Juno', move: 'hop' }), []);
});

test('never more things than a stage holds, and nothing from somebody else', async () => {
  const friend = await alone();
  let shown = 0;
  for (let part = 0; part < 10; part += 1) shown += friend.send(...Array.from({ length: 60 }, (_, i) => show({ piece: 100 + part * 60 + i }))).length;
  assert.equal(shown, 400);
  friend.far.hear({ type: 'moment', say: 'game', id: 'g', k: 'do', n: 11, t: 0, out: [{ c: 'clear' }] }, 'Mallory');
  assert.ok(!friend.step().some((c) => c.c === 'clear'));
  for (const junk of [null, 5, 'x', [], {}, { k: 'at', t: 1, p: 'x' }, { k: 'at', t: NaN, p: [1] }, { k: 'do', n: 11, t: 1, out: [null, 5, { c: 'show' }], rests: [1, null] }]) friend.far.hear(junk && typeof junk === 'object' ? { id: 'g', ...junk } : junk, 'Juno');
  assert.ok(friend.step());
});

test('no noise from another computer: as many sounds at once as anywhere, never louder than a friend may be, and no speech without end', async () => {
  const friend = await alone();
  const loudest = data.limits['friend-loud'].value;
  const sounds = (from, many, more) => Array.from({ length: many }, (_, i) => ({ c: 'sound', piece: from + i, kind: 'sound', name: 'crowd-cheer', loud: 1, ...more }));
  const heard = friend.send(...sounds(100, 40));
  assert.equal(heard.length, data.limits['sounds-at-once'].value);
  assert.ok(heard.every((one) => one.loud <= loudest), `${heard[0].loud}`);
  assert.deepEqual(friend.send(...sounds(200, 3)), [], 'they still sound');
  assert.equal(friend.send({ c: 'hush', piece: 100 }, ...sounds(300, 3)).filter((one) => one.c === 'sound').length, 1, 'one was hushed, so there is room for one');
  for (let i = 0; i < 26; i += 1) friend.step();
  assert.equal(friend.send(...sounds(400, 3)).length, 3, 'five seconds later they are over');
  const long = { c: 'say', words: 'Listen to me. '.repeat(11), voice: 'warm', loud: 1 };
  const said = friend.send(...Array.from({ length: 9 }, () => long));
  assert.deepEqual([said.length, said[0].loud], [1, loudest], 'one voice after the other, and never a queue of them');
  assert.deepEqual(friend.send(show({ piece: 500, with: { loud: 1 } }))[0].with, { loud: loudest });
});

test('a friend gives a place, what their hand did and a few keys, and nothing else counts', async () => {
  const passed = [];
  const game = await openGame({ data, row: moments['sea-pong'], hands: { Juno: () => {}, Maya: (s) => { s.point([-500, 9999]); if (every(s, 400)) for (const key of ['q', 'left', '7', 'F13']) s.hear({ on: 'key', key }); } } });
  game.passed = (message, from) => { if (from === 'Maya') passed.push(message); };
  game.run(3000);
  const hands = passed.filter((one) => one.k === 'hand');
  assert.ok(hands.length > 5);
  for (const one of hands) for (const name of Object.keys(one)) assert.ok(['type', 'say', 'id', 'k', 'n', 'x', 'y', 's', 'on', 'did', 'key', 'keys'].includes(name), name);
  assert.ok(hands.every((one) => one.x === undefined || (one.x >= 0 && one.x <= 1 && one.y >= 0 && one.y <= 1)));
  assert.deepEqual([...new Set(hands.map((one) => one.key).filter(Boolean))], ['left'], 'letters stay here when nothing is typed');
  const before = game.seats.Juno.said.length;
  for (const bad of [{ on: 'count', did: 99 }, { on: 'finished', did: 99 }, { on: 'tap', did: 98, x: 'a' }, { n: 1e9, x: NaN, y: 5, keys: ['evil', {}] }, { k: 'do', out: [{ c: 'clear' }] }, { k: 'now' }]) game.ends.Juno.hear({ id: 'game-1', k: 'hand', ...bad }, 'Maya');
  const answers = [];
  const line = game.line.send;
  game.line.send = (message, lane, name, deliver) => { answers.push(name); line(message, lane, name, deliver); };
  game.ends.Juno.hear({ id: 'game-1', k: 'bye' }, 'Mallory');
  game.ends.Juno.hear({ id: 'game-1', k: 'again' }, 'Mallory');
  game.run(500);
  assert.ok(!answers.some((one) => /Mallory/.test(one)), 'a stranger hears nothing');
  assert.ok(!game.seats.Juno.ended && !game.seats.Juno.said.slice(before).some((c) => c.c === 'clear'));
});

test('a hand of another game counts for nothing, and none reaches beyond the screen', async () => {
  const game = await pong({ hands: quiet });
  game.run(3000);
  const core = game.cores.Juno;
  const call = core.call.bind(core);
  const places = [];
  core.call = (asked) => { if (asked.do === 'pointer' && asked.who === 'Maya') places.push(asked.at); return call(asked); };
  const hand = (id, n, x, y) => game.ends.Juno.hear({ type: 'moment', say: 'game', id, k: 'hand', n, x, y }, 'Maya');
  hand('game-2', 1e6, 0.2, 0.9);
  assert.deepEqual(places, []);
  hand('game-1', 1e6, 7, -3);
  assert.deepEqual(places, [[1440, 0]]);
});

test('sea pong: whoever started is the crab and the friend the octopus, on both screens', async () => {
  const game = await openGame({ data, row: moments['sea-pong'], hands: quiet, line: LINES.usual });
  game.run(4000);
  for (const [name, seat] of Object.entries(game.seats)) {
    const paddles = [...seat.things.views(seat.now).list].map((one) => one.thing).filter((one) => /paddle$/.test(one.thing)).map((one) => `${one.thing} ${one.name}`).sort();
    assert.deepEqual(paddles, ['Juno-paddle 🦀', 'Maya-paddle 🐙'], `${name}'s screen`);
  }
});
