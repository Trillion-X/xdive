// Two or more computers in one process: real cores, the player's own table of things, and a made-up line between them.
import { openCore } from '../do-work/moments.mjs';
import { openFar, openShared } from '../show/far.mjs';
import { openThings } from '../show/things.mjs';
import { openLine } from './line.mjs';

const FRAME = 1000 / 60;
const ID = 'game-1';

/** A player without a screen: it does what `show/stage.mjs` does with a core. */
function openSeat({ core, name, wide, tall, data }) {
  const things = openThings({ motions: data.motions, styles: data.styles, effects: data.effects, looks: data.looks });
  Object.assign(things.world, { wide, tall });
  const { stage } = core.call({ do: 'open', wide, tall, seed: 7, me: name });
  const seat = { name, wide, tall, core, things, now: 0, runs: new Set(), said: [], sounds: [], words: [], ended: null, numbers: [], pointer: [wide / 2, tall / 2], out: [], cost: 0 };
  const DO = {
    show: (c) => { things.show(c, seat.now); if (c.words) seat.words.push(c.words); },
    pick: (c) => things.pick(c, seat.now),
    move: (c) => things.move(c, seat.now),
    change: (c) => { const before = things.get(c.piece)?.words; things.change(c, seat.now); if (c.words && c.words !== before) seat.words.push(c.words); },
    leave: (c) => things.leave(c, seat.now),
    clear: () => things.clear(),
    sound: (c) => seat.sounds.push({ at: seat.now, name: c.name, loop: c.loop }),
    ended: (c) => { seat.runs.delete(c.run); seat.ended = c.why; },
  };
  const apply = (out) => { for (const c of out ?? []) { seat.said.push({ at: seat.now, ...c }); DO[c.c]?.(c); } };
  const ask = (call) => { const answer = core.call({ ...call, stage }); apply(answer.out); return answer; };
  return Object.assign(seat, {
    ask,
    start(row, more) {
      const answer = ask({ do: 'start', row, ...more });
      if (!answer.ok) throw new Error(answer.words);
      seat.runs.add(answer.run);
    },
    step(ms) {
      seat.now += ms;
      seat.numbers = [];
      if (seat.runs.size) {
        const began = performance.now();
        const answer = core.call({ do: 'step', stage, ms });
        const numbers = core.frame(stage);
        seat.cost += performance.now() - began;
        seat.numbers = [...numbers];
        apply(answer.out);
        things.frame(numbers);
      }
      things.views(seat.now);
    },
    point(at, down = false, keys = []) {
      seat.pointer = at;
      if (seat.runs.size) core.call({ do: 'pointer', stage, who: name, at, down, keys });
    },
    hear: (event) => seat.runs.size && ask({ do: 'hear', event }),
    press(at) {
      seat.point(at, true);
      const thing = things.under(...at);
      if (thing) seat.hear({ on: 'tap', piece: thing.piece, run: thing.run, thing: thing.thing, name });
      seat.point(at, false);
    },
    find: (thing) => [...things.views(seat.now).list].map((one) => one.thing).filter((one) => one.thing === thing && !one.going).at(-1),
    read: (thing) => seat.find(thing)?.words,
    stop() { ask({ do: 'stop' }); seat.runs.clear(); },
  });
}

/** `row` between `people`, the first one starts it. `hands[name](seat, game)` moves that hand, sixty times a second. */
export async function openGame({ data, row, people = ['Juno', 'Maya'], line: how, sizes = {}, starter = people[0], hands = {}, blanks, friendsRow = row, change, late = [], busy = {} }) {
  const cores = {};
  for (const name of people) cores[name] = await openCore({ data: structuredClone(data) });
  const line = openLine(how);
  const ends = {};
  const seats = {};
  const deliver = (to, from) => (message) => { game.passed?.(message, from, to); ends[to]?.hear(message, from); };
  ends[starter] = openShared({ core: cores[starter], people, me: starter, id: ID,
    say: (message, lane, to) => { for (const name of to ? [to] : people.filter((one) => one !== starter)) line.send(change?.(message) ?? message, lane, `${starter}>${name}`, deliver(name, starter)); } });
  const join = (name) => {
    ends[name] = openFar({ core: cores[name], people, me: name, from: starter, id: ID, clock: line.clock, say: (message, lane) => line.send(message, lane, `${name}>${starter}`, deliver(starter, name)) });
    seat(name);
    seats[name].start(friendsRow);
  };
  const seat = (name) => { seats[name] = openSeat({ core: ends[name], name, data, ...(sizes[name] ?? { wide: 1440, tall: 900 }) }); };
  const game = {
    line, ends, seats, cores, frames: 0, join,
    /** One frame of every screen. */
    step(ms = FRAME) {
      line.go(ms);
      for (const [name, one] of Object.entries(seats)) {
        // A computer that is busy with something else for a moment. That time never happened to its game.
        if (busy[name]?.some(([from, till]) => line.now > from && line.now < till)) continue;
        hands[name]?.(one, game);
        one.step(ms);
      }
      game.frames += 1;
      game.each?.(game);
    },
    run(ms, till = () => false) {
      const end = line.now + ms;
      while (line.now < end && !till(game)) game.step();
      return till(game);
    },
    get over() { return Object.values(seats).every((one) => one.ended); },
  };
  seat(starter);
  seats[starter].start(row, { blanks });
  for (const name of people) if (name !== starter && !late.includes(name)) join(name);
  return game;
}
