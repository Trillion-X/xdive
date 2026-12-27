// Every piece on the stage: where it is, what motion it is in, how its style holds it, and who draws it.
// Nothing here touches the screen, so it can be tried without one.
import { at, breaks, calmed, outline, pieces, rests } from './motion.mjs';

/** Who draws each kind the core can send. A kind that isn't here is nobody's, and that is said out loud. */
export const WHO = { picture: 'paint', face: 'paint', model: 'paint', live: 'paint', effect: 'effect', words: 'look', card: 'look', video: 'look', pick: 'look' };
const CHANGE_MS = 280;
/** How long it takes to turn round. */
const ROUND_MS = 160;

const between = (a, b, t) => a + (b - a) * t;
const eased = (t) => 1 - (1 - Math.min(1, Math.max(0, t))) ** 3;
export const turned = (x, y, degrees) => {
  const [c, s] = [Math.cos((degrees * Math.PI) / 180), Math.sin((degrees * Math.PI) / 180)];
  return [x * c - y * s, x * s + y * c];
};
/** Big things move less than small ones: a front page doesn't wiggle like a coin. */
const heft = (wide, tall) => Math.min(1, Math.max(0.3, Math.sqrt(280 / Math.max(wide, tall, 1))));
const gently = (value, limit, weight) => (Math.abs(value) <= limit ? value * weight : value);

/** A bit's place on the screen, from its place inside the whole thing. */
export function placed(view, bit) {
  const [dx, dy] = turned((bit.mid[0] - 0.5 + bit.x) * view.wide * view.bend.wide, (bit.mid[1] - 0.5 + bit.y) * view.tall * view.bend.tall, view.turn);
  return { x: view.x + dx, y: view.y + dy, turn: view.turn + bit.turn };
}

export function openThings({ motions = {}, styles = {}, effects = {}, looks = {}, seed = 1 } = {}) {
  const all = new Map();
  const world = { wide: 1440, tall: 900, calm: false, settings: {} };

  const motionRow = (name) => {
    const row = motions[name];
    return world.calm ? calmed(row) : row;
  };

  /** `takes`: how long it shall take, when that is not the row's own length. */
  function begin(thing, name, now, takes) {
    const row = motionRow(name);
    if (!row) return false;
    const spins = Math.max(0, ...(row.steps ?? []).map((step) => Math.abs(step.turn ?? 0)));
    thing.motion = { name, row, start: now, pace: takes > 0 && row.ms ? row.ms / takes : 1, spins };
    return true;
  }

  function show(cmd, now) {
    const set = cmd.with ?? {};
    const thing = {
      piece: cmd.piece, run: cmd.run, thing: cmd.thing, kind: cmd.kind ?? (cmd.words === undefined ? 'picture' : 'words'),
      name: cmd.name, words: cmd.words, with: { ...set }, taps: !!cmd.taps, moves: !!cmd.moves, ground: cmd.ground, who: cmd.who,
      front: cmd.front ?? cmd.piece, keys: !!cmd.keys, born: now, for: cmd.for, seed: cmd.seed ?? seed * 7919 + cmd.piece,
      spot: [...(cmd.at ?? [world.wide / 2, world.tall / 2])], size: cmd.size ? [...cmd.size] : null, measured: null,
      from: null, turn: 0, flip: false, flipped: -Infinity, speed: [0, 0], tilt: {}, motion: null, going: false, held: null, last: null, box: cmd.box,
    };
    // The seed is one for the whole moment, so that effects agree. What each piece does by chance is its own.
    thing.own = (thing.seed ^ Math.imul(thing.piece, 0x9e3779b1)) >>> 0;
    if (!Object.hasOwn(WHO, thing.kind)) console.error(`moments: nobody draws a “${thing.kind}” (${thing.name})`);
    thing.drawer = looks[set.look]?.kind === 'card' ? 'look' : WHO[thing.kind] ?? 'nobody';
    all.set(thing.piece, thing);
    // An effect comes and goes its own way, and what was there before the app restarted is simply there.
    if (thing.drawer !== 'effect' && !cmd.back && cmd.move !== null) begin(thing, cmd.move ?? 'appear', now);
    return thing;
  }

  function pick(cmd, now) {
    const thing = show({ ...cmd, kind: 'pick', with: { ...cmd.with, look: cmd.look } }, now);
    thing.names = cmd.names;
    thing.won = cmd.won;
    thing.ms = cmd.ms;
    return thing;
  }

  function change(cmd, now) {
    const thing = all.get(cmd.piece);
    if (!thing) return null;
    const here = shape(thing, now);
    if (cmd.moves !== undefined) thing.moves = cmd.moves;
    // `flip`: it goes the other way now, and is seen as in a mirror. What has only just come is simply so.
    if (cmd.flip !== undefined && cmd.flip !== thing.flip) {
      thing.flip = cmd.flip;
      thing.flipped = now - thing.born > ROUND_MS && !world.calm ? now : -Infinity;
    }
    // `goes`: it is on its way, and the frame says where it is.
    const jumps = cmd.at && !cmd.goes;
    // `by`: the stage itself changed, by this much across and down. Nothing slides to follow.
    if (cmd.by) thing.from = null;
    else if (jumps || cmd.size) thing.from = { at: now, takes: cmd.ms > 0 ? cmd.ms : CHANGE_MS, spot: [here.x0, here.y0], size: [here.wide, here.tall] };
    if (cmd.by && thing.box) thing.box = thing.box.map((points, i) => points * cmd.by[i % 2]);
    if (jumps) thing.spot = [...cmd.at];
    if (cmd.kind !== undefined) thing.kind = cmd.kind;
    if (cmd.size) thing.size = [...cmd.size];
    if (cmd.box) thing.box = [...cmd.box];
    if (cmd.with) Object.assign(thing.with, cmd.with);
    if (cmd.words !== undefined) thing.words = cmd.words;
    if (cmd.name !== undefined) thing.name = cmd.name;
    return thing;
  }

  function move(cmd, now) {
    const thing = all.get(cmd.piece);
    if (!thing || thing.going || thing.drawer === 'effect') return thing;
    if (!begin(thing, cmd.move, now, cmd.ms)) return thing;
    // Once, it is a motion like every other. Again within a second it could beat like a light, and the flash guard looks.
    thing.motion.asked = now - thing.moved < 1000;
    // The one before went by unlooked at, and the guard must still count where it went.
    thing.motion.owes = thing.motion.asked && !thing.prior.asked ? thing.prior : null;
    thing.prior = thing.motion;
    thing.moved = now;
    return thing;
  }

  /** `how` null: it is already past the edge, so it is simply gone. */
  function leave(cmd, now) {
    const thing = all.get(cmd.piece);
    if (!thing) return;
    if (cmd.leave !== null && thing.drawer === 'effect') thing.gone = now + (effects[thing.name]?.out ?? 600);
    else if (cmd.leave === null || !begin(thing, cmd.leave ?? 'fade', now)) return void all.delete(cmd.piece);
    thing.going = true;
  }

  function clear(run) {
    for (const [piece, thing] of all) if (run === undefined || thing.run === run) all.delete(piece);
  }

  function frame(numbers) {
    for (let i = 0; i + 7 < (numbers?.length ?? 0); i += 8) {
      const thing = all.get(numbers[i]);
      if (!thing) continue;
      thing.turn = numbers[i + 3];
      thing.speed = [numbers[i + 4], numbers[i + 5]];
      thing.awake = !!numbers[i + 6];
      // Someone who wants no motion sees each thing where it first was.
      if (!world.calm || !thing.landed) thing.spot = [numbers[i + 1], numbers[i + 2]];
      thing.landed = true;
    }
  }

  /** Where a thing stands before its motion: its place and size, on their way if they were just changed. */
  function shape(thing, now) {
    const size = thing.size ?? thing.measured ?? [0, 0];
    let [x0, y0] = thing.spot;
    let [wide, tall] = [size[0] ?? thing.measured?.[0] ?? 0, size[1] ?? thing.measured?.[1] ?? 0];
    let changing = false;
    if (thing.from) {
      const t = (now - thing.from.at) / thing.from.takes;
      if (t >= 1) thing.from = null;
      else {
        const e = eased(t);
        [x0, y0] = [between(thing.from.spot[0], x0, e), between(thing.from.spot[1], y0, e)];
        [wide, tall] = [between(thing.from.size[0], wide, e), between(thing.from.size[1], tall, e)];
        changing = true;
      }
    }
    return { x0, y0, wide, tall, changing };
  }

  /** How one thing looks at a time. null: its motion out is over and it is gone. */
  function view(thing, now) {
    if (thing.gone <= now) return null;
    // Something that leaves while it falls or flies carries on its way, though the core has let go of it.
    if (thing.going && thing.moves && !world.calm) {
      const passed = (now - (thing.drifted ?? now)) / 1000;
      thing.spot = [thing.spot[0] + thing.speed[0] * passed, thing.spot[1] + thing.speed[1] * passed];
      thing.drifted = now;
    }
    const style = styles[world.calm ? 'smooth' : world.settings.style ?? thing.with.style] ?? {};
    // Slow motion slows the way out too, but never so far that a thing seems stuck on the glass.
    const rate = thing.going ? Math.max(0.5, style.rate ?? 1) : style.rate ?? 1;
    const base = shape(thing, now);
    let pose = null;
    let active = base.changing;
    const spins = thing.motion?.spins ?? 0;

    if (thing.motion) {
      const { row, start, pace } = thing.motion;
      let time = (now - start) * rate * pace;
      const done = time >= row.ms;
      // A style that moves by hand holds each pose for its own time.
      if (style.pose_hz && !done) time = (Math.floor((time * style.pose_hz) / 1000) * 1000) / style.pose_hz;
      if (done && thing.going) return null;
      const away = awayFrom(base);
      pose = at(row, done ? row.ms : time, { seed: thing.own, away });
      thing.shapeName = row.shape ?? null;
      if (done) {
        if (row.for === 'come') thing.tilt = rests(row, thing.own);
        thing.motion = null;
      } else {
        active = true;
      }
      if (row.for !== 'come') for (const [part, amount] of Object.entries(thing.tilt)) pose[part] += amount;
    }
    if (!pose) pose = { x: 0, y: 0, turn: 0, wide: 1, tall: 1, see: 1, blur: 0, light: 0, cut: 0, ...thing.tilt };

    const { wide, tall } = base;
    // Something large wiggles only half as much: its edges cross the same spots back and forth, and that is flashing.
    const large = wide * tall >= (world.wide * world.tall) / 45;
    const weight = heft(wide, tall) * (large ? 0.5 : 1);
    const x = gently(pose.x, 0.6, weight);
    const y = gently(pose.y, 0.6, weight);
    // Something large doesn't spin, it swings: a page going round carries all its print past every spot, and flashes.
    const lean = gently(pose.turn, 45, weight) * (large && spins > 90 ? 25 / spins : 1);
    const bend = { wide: 1 + gently(pose.wide - 1, 0.5, weight), tall: 1 + gently(pose.tall - 1, 0.5, weight) };

    // Turning and squashing happen about the motion's pivot, not the middle.
    const pivot = (thing.motion?.row.pivot ?? thing.lastPivot ?? [0.5, 0.5]);
    thing.lastPivot = thing.motion?.row.pivot ?? null;
    const [px, py] = [(pivot[0] - 0.5) * wide, (pivot[1] - 0.5) * tall];
    const [rx, ry] = turned(-px * bend.wide, -py * bend.tall, lean);

    let cx = base.x0 + x * wide + px + rx;
    let cy = base.y0 + y * tall + py + ry;
    let turn = thing.turn + lean;

    if (style.move_hz && thing.moves && !world.calm) {
      if (!thing.held || now - thing.held.at >= 1000 / style.move_hz) thing.held = { at: now, x: cx, y: cy, turn };
      ({ x: cx, y: cy, turn } = thing.held);
    }

    const dt = thing.last ? Math.max(1, now - thing.last.at) : 0;
    const speed = thing.moves ? thing.speed : dt && dt < 200 ? [((cx - thing.last.x) * 1000) / dt, ((cy - thing.last.y) * 1000) / dt] : [0, 0];
    thing.last = { at: now, x: cx, y: cy };

    // It turns round through its own thinnest, as a card does, not in one jump.
    const round = Math.min(1, (now - thing.flipped) / ROUND_MS);
    // Never so thin that it is only a line.
    bend.wide *= (thing.flip === round >= 0.5 ? -1 : 1) * Math.max(0.3, Math.abs(Math.cos(Math.PI * round)));
    active ||= round < 1;

    const cut = pose.cut;
    const name = cut > 0.001 ? thing.shapeName : null;
    return {
      piece: thing.piece, x: cx, y: cy, wide, tall, turn, bend, see: pose.see, blur: pose.blur, light: pose.light, speed,
      shape: name ? { name, cut, seed: thing.own } : null,
      bits: name && breaks(name) ? pieces(name, cut, thing.own) : null,
      outline: name ? outline(name, cut, thing.own) : null,
      // Where it is and how big it is apart from its own motion.
      rest: [base.x0, base.y0, wide, tall],
      glow: pose.light,
      asked: !!thing.motion?.asked,
      motion: thing.motion,
      owes: thing.motion?.owes ?? null,
      active,
    };
  }

  /** The way off the nearest side, in shares of the thing, with a little to spare. */
  function awayFrom({ x0, y0, wide, tall }) {
    const w = Math.max(wide, 1);
    const h = Math.max(tall, 1);
    const ways = [[x0, -1, 0], [world.wide - x0, 1, 0], [y0, 0, -1], [world.tall - y0, 0, 1]];
    const [room, across, down] = ways.reduce((near, way) => (way[0] < near[0] ? way : near));
    return [(across * (room + w)) / w, (down * (room + h)) / h];
  }

  const order = (a, b) => (a.with.depth ?? 0) - (b.with.depth ?? 0) || a.front - b.front || a.piece - b.piece;

  /** Everything there is at a time, far to near. */
  function views(now) {
    const list = [];
    let active = false;
    for (const thing of [...all.values()].sort(order)) {
      const seen = view(thing, now);
      if (!seen) { all.delete(thing.piece); active = true; continue; }
      thing.view = seen;
      active ||= seen.active || !!thing.awake;
      list.push({ thing, view: seen });
    }
    return { list, active };
  }

  /** The front thing that takes clicks at a point. */
  function under(x, y) {
    let found = null;
    for (const thing of [...all.values()].sort(order)) {
      const seen = thing.view;
      if (!thing.taps || thing.going || !seen) continue;
      const [dx, dy] = turned(x - seen.x, y - seen.y, -seen.turn);
      // Small things are given a finger's width of room.
      if (Math.abs(dx) <= Math.max(22, (seen.wide * Math.abs(seen.bend.wide)) / 2) && Math.abs(dy) <= Math.max(22, (seen.tall * Math.abs(seen.bend.tall)) / 2)) found = thing;
    }
    return found;
  }

  /** What takes clicks now, as boxes on the screen. */
  function takers() {
    return [...all.values()].filter((t) => t.taps && !t.going && t.view).map((t) => {
      const wide = Math.max(44, t.view.wide);
      const tall = Math.max(44, t.view.tall);
      return { piece: t.piece, box: [Math.round(t.view.x - wide / 2), Math.round(t.view.y - tall / 2), Math.round(wide), Math.round(tall)] };
    });
  }

  return {
    show, pick, change, move, leave, clear, frame, views, under, takers, world,
    get: (piece) => all.get(piece),
    get size() { return all.size; },
    some: (test) => [...all.values()].some(test),
    /** Someone turned calm on or off: what is moving stops where it would end. */
    calm(on) {
      world.calm = on;
      if (!on) return;
      for (const thing of [...all.values()]) {
        if (thing.going) all.delete(thing.piece);
        else thing.motion = null;
        thing.held = null;
      }
    },
  };
}
