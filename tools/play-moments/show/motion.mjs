// A motion is a row of steps (read-data/motions.json). Here a row and a time become a pose. Nothing is kept:
// the same row, time and seed always give the same pose.

export const REST = Object.freeze({ x: 0, y: 0, turn: 0, wide: 1, tall: 1, see: 1, blur: 0, light: 0, cut: 0, edge: 0, peep: 0 });
const PARTS = Object.keys(REST);

/** A number from 0 to 1 that is always the same for the same words. */
export function chance(...of) {
  let h = 2166136261;
  for (const c of of.join(':')) h = Math.imul(h ^ c.charCodeAt(0), 16777619);
  h = Math.imul(h ^ (h >>> 15), 2246822507);
  h = Math.imul(h ^ (h >>> 13), 3266489909);
  return ((h ^ (h >>> 16)) >>> 0) / 4294967296;
}
const either = (amount, ...of) => (chance(...of) * 2 - 1) * amount;

/** A spring that is let go: passes its place, comes back and settles exactly there. */
const spring = (stiff, fast) => {
  const raw = (t) => 1 - Math.exp(-stiff * t) * (Math.cos(fast * t) + (stiff / fast) * Math.sin(fast * t));
  const end = raw(1);
  return (t) => raw(t) / end;
};
export const EASES = {
  linear: (t) => t,
  in: (t) => t * t * t,
  out: (t) => 1 - (1 - t) ** 3,
  io: (t) => (t < 0.5 ? 4 * t * t * t : 1 - (2 - 2 * t) ** 3 / 2),
  land: (t) => t ** 2.6,
  back: (t) => 1 + 2.70158 * (t - 1) ** 3 + 1.70158 * (t - 1) ** 2,
  spring: spring(6, 12),
  wobble: spring(5, 22),
  hold: (t) => (t < 1 ? 0 : 1),
};

const within = (n) => Math.min(1, Math.max(0, n));

/** Where the steps of a row are at a time, without the seed's part. */
function along(steps, ms) {
  let from = REST;
  let gone = 0;
  for (const step of steps) {
    const to = { ...REST, ...step };
    if (ms < gone + step.ms) {
      const t = (EASES[step.ease] ?? EASES.io)((ms - gone) / step.ms);
      const out = {};
      for (const part of PARTS) out[part] = from[part] + (to[part] - from[part]) * t;
      return out;
    }
    gone += step.ms;
    from = to;
  }
  const out = {};
  for (const part of PARTS) out[part] = from[part];
  return out;
}

/** How crooked a thing is left by the way it came. */
export function rests(motion, seed) {
  return Object.fromEntries(Object.entries(motion?.rests ?? {}).map(([part, amount]) => [part, either(amount, seed, 'rests', part)]));
}

/**
 * The pose of a thing this long after its motion began.
 * `away` is how far off the nearest edge of the screen is, in shares of the thing: [across, down].
 * A thing that came is left as its `rests` say. One that has gone stays gone.
 */
export function at(motion, ms, { seed = 0, away = [-1.5, 0] } = {}) {
  const total = motion?.ms ?? 0;
  const goes = motion?.for === 'go';
  const time = Math.max(0, ms);
  const pose = !motion ? { ...REST } : time >= total && !goes ? { ...REST } : along(motion.steps, time);
  const tilt = rests(motion, seed);
  const settled = total ? within(time / total) ** 2 : 1;
  for (const [part, amount] of Object.entries(tilt)) pose[part] += amount * settled;
  // `edge` 1 is just off the nearest side; `peep` is how much of itself it then shows round it.
  pose.x += pose.edge * away[0] - pose.peep * Math.sign(away[0]);
  pose.y += pose.edge * away[1] - pose.peep * Math.sign(away[1]);
  pose.see = within(pose.see);
  pose.light = within(pose.light);
  pose.cut = within(pose.cut);
  pose.blur = within(pose.blur);
  delete pose.edge;
  delete pose.peep;
  return pose;
}

/** What a motion becomes for people who want none: its row says `fade`, `colour` or `at-once`. */
export function calmed(motion) {
  if (!motion) return motion;
  const goes = motion.for === 'go';
  const comes = motion.for === 'come';
  let steps = [];
  if (motion.calm !== 'at-once' && (comes || goes)) steps = goes ? [{ ms: 260, see: 0 }] : [{ ms: 0, see: 0 }, { ms: 260 }];
  else if (motion.calm === 'colour') steps = [{ ms: 300, light: 0.6 }, { ms: 400 }];
  else if (goes) steps = [{ ms: 0, see: 0 }];
  return { for: motion.for, steps, ms: steps.reduce((sum, step) => sum + step.ms, 0) };
}

// ---- Shapes: what a transform alone can't do. A shape is named by the row and used up as `cut` goes to 1. ----

const BOX = [[0, 0], [1, 0], [1, 1], [0, 1]];

/** A line across the box that isn't straight. */
const jagged = (seed, name, count, amount) => Array.from({ length: count + 1 }, (_, i) => [i / count, i === 0 || i === count ? 0 : either(amount, seed, name, i)]);

/** The part of a polygon on the side of a straight line where `keep` is not above 0. */
function cutBy(polygon, keep) {
  const out = [];
  polygon.forEach((a, i) => {
    const b = polygon[(i + 1) % polygon.length];
    const [da, db] = [keep(a), keep(b)];
    if (da <= 0) out.push(a);
    if (da * db < 0) out.push([a[0] + (b[0] - a[0]) * (da / (da - db)), a[1] + (b[1] - a[1]) * (da / (da - db))]);
  });
  return out;
}

/** Outlines that show what is left of one thing, in shares of its box. null: all of it. */
const OUTLINES = {
  draw: (cut, seed) => wipe(cut, seed, 0.035),
  roll: (cut) => [[0, 0], [1 - cut, 0], [1 - cut, 1], [0, 1]],
  type: (cut) => { const to = Math.floor((1 - cut) * 14) / 14; return [[0, 0], [to, 0], [to, 1], [0, 1]]; },
  stitch: (cut, seed) => wipe(cut, seed, 0.012),
  drain: (cut, seed) => [...jagged(seed, 'drain', 12, 0.04).map(([x, d]) => [x, within(cut + d * cut)]), [1, 1], [0, 1]],
  melt: (cut, seed) => [[0, 0], [1, 0], ...jagged(seed, 'melt', 14, 0.5).reverse().map(([x, d]) => [x, within(1 - cut * 0.45 + d * cut)])],
  burn: (cut, seed) => [...jagged(seed, 'burn', 26, 0.09).map(([x, d]) => [x, within(cut * 1.15 - 0.075 + d + 0.12 * Math.sin(x * 5 + seed) * cut)]).map(([x, y]) => [x, 1 - y]).reverse(), [0, 0], [1, 0]],
  peel: (cut) => cutBy(BOX, ([x, y]) => x + y - 2 * (1 - cut)),
  crumple: (cut, seed) => Array.from({ length: 22 }, (_, i) => {
    const angle = (i / 22) * Math.PI * 2;
    const [c, s] = [Math.cos(angle), Math.sin(angle)];
    const toEdge = 0.5 / Math.max(Math.abs(c), Math.abs(s));
    const radius = toEdge + (0.36 + either(0.12, seed, 'crumple', i) - toEdge) * cut;
    return [0.5 + c * radius, 0.5 + s * radius];
  }),
};
function wipe(cut, seed, ragged) {
  const to = 1 - cut;
  const edge = jagged(seed, 'wipe', 10, ragged).map(([y, d]) => [within(to + d), y]);
  return [[0, 0], ...edge, [0, 1]];
}
export function outline(shape, cut, seed = 0) {
  return cut > 0.001 && OUTLINES[shape] ? OUTLINES[shape](cut, seed) : null;
}

/** The back of a peeled corner, as it lies folded over. */
export function flap(shape, cut) {
  if (shape !== 'peel' || cut <= 0.001) return null;
  const line = 2 * (1 - cut);
  const peeled = cutBy(BOX, ([x, y]) => line - x - y);
  return peeled.map(([x, y]) => [line - y, line - x]);
}

const middle = (points) => points.reduce(([a, b], [x, y]) => [a + x / points.length, b + y / points.length], [0, 0]);

/** Wedges from one point to the edges of the box, so that together they are the whole box. */
function wedges(seed, count, [px, py]) {
  const toEdge = (angle) => {
    const [c, s] = [Math.cos(angle), Math.sin(angle)];
    const far = Math.min(c > 0 ? (1 - px) / c : c < 0 ? -px / c : Infinity, s > 0 ? (1 - py) / s : s < 0 ? -py / s : Infinity);
    return [px + c * far, py + s * far];
  };
  const corners = BOX.map((corner) => ({ corner, angle: (Math.atan2(corner[1] - py, corner[0] - px) + Math.PI * 2) % (Math.PI * 2) }));
  const angles = Array.from({ length: count }, (_, i) => ((i + 0.15 + 0.7 * chance(seed, 'wedge', i)) / count) * Math.PI * 2);
  return angles.map((from, i) => {
    const to = i + 1 < count ? angles[i + 1] : angles[0] + Math.PI * 2;
    const between = corners.map((c) => ({ ...c, angle: c.angle < from ? c.angle + Math.PI * 2 : c.angle }))
      .filter((c) => c.angle < to).sort((a, b) => a.angle - b.angle).map((c) => c.corner);
    return [[px, py], toEdge(from), ...between, toEdge(to)];
  });
}

/** Breaks a wedge into an inner splinter and an outer piece. */
function splinter([hub, a, ...rest], seed, i) {
  const reach = 0.35 + 0.3 * chance(seed, 'reach', i);
  const toward = (point) => [hub[0] + (point[0] - hub[0]) * reach, hub[1] + (point[1] - hub[1]) * reach];
  const last = rest[rest.length - 1];
  const [near, far] = [toward(a), toward(last)];
  return [[hub, near, far], [near, a, ...rest, far]];
}

const PIECES = {
  // Straight down the middle, each half to its own side, like a curtain.
  part: (cut) => [-1, 1].map((side) => {
    const [from, to] = side < 0 ? [0, 0.5] : [0.5, 1];
    return { poly: [[from, 0], [to, 0], [to, 1], [from, 1]], x: side * 1.1 * cut, y: 0, turn: side * 3 * cut, see: within((1 - cut) * 3) };
  }),
  tear: (cut, seed) => {
    const line = jagged(seed, 'tear', 16, 0.07).map(([y, d]) => [0.5 + d + either(0.05, seed, 'lean') * (y - 0.5), y]);
    return [-1, 1].map((side) => {
      const poly = side < 0 ? [[0, 0], ...line, [0, 1]] : [[1, 0], [1, 1], ...[...line].reverse()];
      return { poly, x: side * 0.42 * cut ** 0.8, y: 1.5 * cut ** 3 + (side < 0 ? -0.05 : 0.08) * cut, turn: side * 26 * cut, see: within((1 - cut) * 4) };
    });
  },
  shatter: (cut, seed) => {
    const hub = [0.38 + 0.24 * chance(seed, 'hx'), 0.34 + 0.24 * chance(seed, 'hy')];
    return wedges(seed, 9, hub).flatMap((wedge, i) => splinter(wedge, seed, i)).map((poly, i) => {
      const [cx, cy] = middle(poly);
      const speed = 0.6 + chance(seed, 'speed', i);
      return { poly, x: (cx - hub[0]) * 2.2 * speed * cut, y: (cy - hub[1]) * 1.6 * speed * cut + 2.6 * cut * cut, turn: either(220, seed, 'turn', i) * cut, see: within((1 - cut) * 2.5) };
    });
  },
  burst: (cut, seed) => wedges(seed, 11, [0.5, 0.5]).map((poly, i) => {
    const [cx, cy] = middle(poly);
    const out = 1 - (1 - cut) ** 3;
    const size = 1 - 0.6 * cut;
    return { poly, x: (cx - 0.5) * 4 * out, y: (cy - 0.5) * 4 * out + 0.9 * cut * cut, turn: either(160, seed, 'turn', i) * out, wide: size, tall: size, see: within((1 - cut) * 1.6) };
  }),
  crumble: (cut, seed) => {
    const [across, down] = [5, 4];
    const corner = (i, j) => [i / across + (i % across ? either(0.07, seed, 'i', i, j) : 0), j / down + (j % down ? either(0.08, seed, 'j', i, j) : 0)];
    return Array.from({ length: across * down }, (_, n) => {
      const [i, j] = [n % across, Math.floor(n / across)];
      const poly = [corner(i, j), corner(i + 1, j), corner(i + 1, j + 1), corner(i, j + 1)];
      // The lowest let go first, so the rest has something to fall past.
      const late = ((down - 1 - j) / down) * 0.45 + chance(seed, 'late', n) * 0.2;
      const t = within((cut - late) / (1 - late));
      return { poly, x: either(0.5, seed, 'x', n) * t, y: (2 + chance(seed, 'y', n)) * t * t, turn: either(200, seed, 'turn', n) * t, see: within((1 - t) * 3) };
    });
  },
};
/**
 * The bits a shape breaks a thing into: each an outline with its own place. null: it is in one piece.
 * x and y are shares of the whole thing, `turn` is about the bit's own middle (`mid`).
 */
export function pieces(shape, cut, seed = 0) {
  if (!(cut > 0.001) || !PIECES[shape]) return null;
  return PIECES[shape](cut, seed).map((piece) => ({ wide: 1, tall: 1, ...piece, mid: middle(piece.poly) }));
}
export const breaks = (shape) => shape in PIECES;
