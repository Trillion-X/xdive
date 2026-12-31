// tools/screens/show/screen-layer-host/brush.ts
//
// What a brush leaves behind. A line is pressed onto paper: for each spot, how hard the brush touched it. Paper has high and low
// spots, and colour stays on the high ones first. So a light hand leaves grain and a slow one fills everything, a quick stroke runs
// dry, the edges crumble, and where two strokes cross it gets darker. There is no picture of a brush in here.
//
// A brush is a row of data (`body.brush` of a tool, in addressed-marks), so anybody can add one, an AI too.

/** How a brush behaves. Every number goes from 0 to 1. */
export interface Brush {
  /** How strongly it covers under a slow, firm hand. */
  cover: number;
  /** How much of the paper shows through. 0 is as smooth as ink. */
  grain: number;
  /** How far the edge crumbles, as a part of the line's half. */
  edge: number;
  /** Streaks along the way, from the hairs. */
  hairs: number;
  /** What a quick or light hand takes from the colour. */
  light: number;
  /** What a quick or light hand takes from the width. */
  thin: number;
}

/** Where the hand was, when (in thousandths of a second), and how hard it pressed, when the pen can tell. */
export interface Touch {
  x: number;
  y: number;
  at?: number;
  press?: number;
}

/** The brush at one spot of its way: where, half its width, how hard it touches, and how far it has come. */
export interface Dab {
  x: number;
  y: number;
  half: number;
  touch: number;
  way: number;
}

/** A piece of the picture, in its own dots, and how hard each dot was touched. */
export interface Area {
  left: number;
  top: number;
  width: number;
  height: number;
  touched: Uint8Array;
}

export type Colour = readonly [red: number, green: number, blue: number];

const USUAL: Brush = { cover: 0.95, grain: 0.6, edge: 0.36, hairs: 0.2, light: 0.62, thin: 0.12 };

/** The brush in a row of data. What a row leaves out is as usual. None: this one draws a plain line. */
export function readBrush(raw: unknown): Brush | null {
  if (!raw || typeof raw !== 'object') return null;
  const row = raw as Record<string, unknown>;
  const read = (name: keyof Brush) => {
    const value = Number(row[name] ?? NaN);
    return Number.isFinite(value) ? Math.min(1, Math.max(0, value)) : USUAL[name];
  };
  return { cover: read('cover'), grain: read('grain'), edge: read('edge'), hairs: read('hairs'), light: read('light'), thin: read('thin') };
}

// The paper

/** One piece of paper, laid side by side with itself. Its dots are half a point wide. */
const PAPER = 512;
const DOTS = 2;
/** How big its bumps are, in dots, and how much each kind counts. */
const BUMPS: ReadonlyArray<readonly [size: number, share: number]> = [[1, 0.34], [2, 0.6], [4, 0.5], [8, 0.22], [32, 0.2], [128, 0.14]];
let made: Uint8Array | null = null;

/** Numbers that look like chance and are the same on every screen, so a line has the same grain for everybody. */
function dice(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let mixed = Math.imul(state ^ (state >>> 15), 1 | state);
    mixed = (mixed + Math.imul(mixed ^ (mixed >>> 7), 61 | mixed)) ^ mixed;
    return ((mixed ^ (mixed >>> 14)) >>> 0) / 4294967296;
  };
}

/** The bumps of the paper: 0 is the lowest spot and 255 the highest, each height as common as every other. */
export function paper(): Uint8Array {
  if (made) return made;
  const heights = new Float32Array(PAPER * PAPER);
  for (const [size, share] of BUMPS) {
    const cells = PAPER / size;
    const roll = dice(size * 7919);
    const at = Float32Array.from({ length: cells * cells }, roll);
    for (let y = 0; y < PAPER; y += 1) {
      const row = Math.floor(y / size);
      const down = (y % size) / size;
      const v = down * down * (3 - 2 * down);
      const [upper, lower] = [row * cells, ((row + 1) % cells) * cells];
      for (let x = 0; x < PAPER; x += 1) {
        const column = Math.floor(x / size);
        const along = (x % size) / size;
        const u = along * along * (3 - 2 * along);
        const next = (column + 1) % cells;
        const above = at[upper + column]! * (1 - u) + at[upper + next]! * u;
        const below = at[lower + column]! * (1 - u) + at[lower + next]! * u;
        heights[y * PAPER + x]! += share * (above * (1 - v) + below * v);
      }
    }
  }
  const most = BUMPS.reduce((sum, [, share]) => sum + share, 0);
  const steps = 4096;
  const counts = new Uint32Array(steps);
  for (const height of heights) counts[Math.min(steps - 1, Math.floor((height / most) * steps))]! += 1;
  let sum = 0;
  const share = counts.map((count) => ((sum += count) * 255) / heights.length);
  made = Uint8Array.from(heights, (height) => share[Math.min(steps - 1, Math.floor((height / most) * steps))]!);
  return made;
}

// The hand

/** A hand this quick, in points per thousandth of a second, is halfway to as light as it gets. */
const QUICK = 3.2;
/** How long the brush takes to follow a change of the hand, in thousandths of a second. */
const FOLLOWS = 45;

const mix = (from: number, to: number, share: number) => from + (to - from) * share;

/**
 * The way of the brush over everything the hand did, in steps small enough to be round. `settled`: how many of them stay as they are
 * when the hand goes on. `end`: the brush is still down, it was lifted, or the line runs back into its own beginning.
 */
export function follow(touches: readonly Touch[], width: number, brush: Brush, end: 'down' | 'lifted' | 'closed'): { dabs: Dab[]; settled: number } {
  const [first] = touches;
  if (!first) return { dabs: [], settled: 0 };
  const hasTime = touches.some((touch) => touch.at !== undefined);
  const dabs: Dab[] = [];
  let hand = first.press ?? (hasTime ? 0.8 : 0.85);
  let firm = hand;
  let way = 0;

  const put = (x: number, y: number) => {
    const last = dabs[dabs.length - 1];
    const step = last ? Math.hypot(x - last.x, y - last.y) : 0;
    way += step;
    // A hand that hesitates leaves no edge in the line: the brush needs a piece of way to change. A pen that tells how hard it's pressed is quicker.
    const most = step / (width * (first.press === undefined ? 4 : 1));
    firm += Math.max(-most, Math.min(most, hand - firm));
    dabs.push({ x, y, half: (width / 2) * (1 - brush.thin * (1 - firm)), touch: firm, way });
  };
  /** From where the brush is, bent towards `bend`, to `to`. */
  const go = (bend: Touch, to: { x: number; y: number }, from: { x: number; y: number }) => {
    const long = Math.hypot(bend.x - from.x, bend.y - from.y) + Math.hypot(to.x - bend.x, to.y - bend.y);
    const steps = Math.max(1, Math.min(64, Math.ceil(long / Math.max(2, width / 3))));
    for (let step = 1; step <= steps; step += 1) {
      const t = step / steps;
      const [a, b, c] = [(1 - t) * (1 - t), 2 * t * (1 - t), t * t];
      put(a * from.x + b * bend.x + c * to.x, a * from.y + b * bend.y + c * to.y);
    }
  };

  put(first.x, first.y);
  let from: { x: number; y: number } = first;
  let settled = 1;
  for (let index = 1; index < touches.length; index += 1) {
    const [before, touch] = [touches[index - 1]!, touches[index]!];
    if (touch.press !== undefined) {
      hand = touch.press;
    } else if (touch.at !== undefined && before.at !== undefined) {
      const time = Math.max(1, touch.at - before.at);
      const speed = Math.hypot(touch.x - before.x, touch.y - before.y) / time;
      hand = mix(hand, QUICK / (QUICK + speed), 1 - Math.exp(-time / FOLLOWS));
    }
    // Halfway to the next place the line is sure of itself, whatever the hand does then.
    const half = { x: (before.x + touch.x) / 2, y: (before.y + touch.y) / 2 };
    if (index === 1) go(first, half, first);
    else go(before, half, from);
    from = half;
    settled = dabs.length;
  }
  const last = touches[touches.length - 1]!;
  if (touches.length > 1) go(last, last, from);

  // A brush comes down and is lifted: both ends are a little lighter. A dot is all of it.
  if (end !== 'closed' && way > width / 2) {
    const [down, up] = [width * 0.5, Math.min(width * 0.9, way / 3)];
    for (const dab of dabs) {
      dab.touch *= mix(0.62, 1, Math.min(1, dab.way / down));
      if (end === 'lifted') dab.touch *= mix(0.5, 1, Math.min(1, (way - dab.way) / up));
    }
  }
  return { dabs, settled };
}

// The line on the paper

/** The least area that holds these spots, no bigger than `within`. */
export function areaOf(dabs: readonly Dab[], within: { left: number; top: number; width: number; height: number }): Area | null {
  let [left, top, right, bottom] = [Infinity, Infinity, -Infinity, -Infinity];
  for (const { x, y, half } of dabs) {
    left = Math.min(left, x - half);
    top = Math.min(top, y - half);
    right = Math.max(right, x + half);
    bottom = Math.max(bottom, y + half);
  }
  left = Math.max(within.left, Math.floor(left) - 1);
  top = Math.max(within.top, Math.floor(top) - 1);
  const width = Math.min(within.left + within.width, Math.ceil(right) + 1) - left;
  const height = Math.min(within.top + within.height, Math.ceil(bottom) + 1) - top;
  return width > 0 && height > 0 ? { left, top, width, height, touched: new Uint8Array(width * height) } : null;
}

const HAIRS = 48;
const hairs = Float32Array.from({ length: HAIRS * 64 }, dice(4211));

/** Presses the brush onto the area from one spot to the next. A dot that was touched harder before stays as it is. */
export function press(area: Area, a: Dab, b: Dab, brush: Brush, scale: number): void {
  const { touched, width: across } = area;
  const reach = Math.max(a.half, b.half);
  const left = Math.max(area.left, Math.floor(Math.min(a.x, b.x) - reach));
  const top = Math.max(area.top, Math.floor(Math.min(a.y, b.y) - reach));
  const right = Math.min(area.left + across, Math.ceil(Math.max(a.x, b.x) + reach) + 1);
  const bottom = Math.min(area.top + area.height, Math.ceil(Math.max(a.y, b.y) + reach) + 1);
  const dx = b.x - a.x;
  const dy = b.y - a.y;
  const long = dx * dx + dy * dy;
  const length = Math.sqrt(long) || 1;
  // Never sharper than one dot, or the edge gets steps.
  const soft = Math.max(brush.edge, Math.min(1, 1.5 / reach));
  // The hairs change slowly along the way.
  const stretch = Math.floor(a.way / (28 * scale)) % 64;
  const later = (stretch + 1) % 64;
  const blend = (a.way / (28 * scale)) % 1;
  for (let y = top; y < bottom; y += 1) {
    let at = (y - area.top) * across + left - area.left;
    const py = y + 0.5 - a.y;
    for (let x = left; x < right; x += 1, at += 1) {
      const px = x + 0.5 - a.x;
      let t = long ? (px * dx + py * dy) / long : 0;
      t = t < 0 ? 0 : t > 1 ? 1 : t;
      const ex = px - t * dx;
      const ey = py - t * dy;
      const half = a.half + (b.half - a.half) * t;
      const out = Math.sqrt(ex * ex + ey * ey) / half;
      if (out >= 1) continue;
      let hard = a.touch + (b.touch - a.touch) * t;
      if (brush.hairs) {
        const side = Math.floor((((px * dy - py * dx) / length / half) * 0.5 + 0.5) * (HAIRS - 1));
        const hair = hairs[(side < 0 ? 0 : side >= HAIRS ? HAIRS - 1 : side) + stretch * HAIRS]! * (1 - blend)
          + hairs[(side < 0 ? 0 : side >= HAIRS ? HAIRS - 1 : side) + later * HAIRS]! * blend;
        hard -= brush.hairs * hair * (1.1 - hard);
      }
      const inside = (1 - out) / soft;
      if (inside < 1) hard *= inside * (2 - inside);
      const value = hard <= 0 ? 0 : hard * 255;
      if (value > touched[at]!) touched[at] = value;
    }
  }
}

const tables = new Map<string, Uint8Array>();

/** How much colour stays, for each touch (0 to 255) on each height of the paper (0 to 255). */
function table(brush: Brush): Uint8Array {
  const name = `${brush.cover} ${brush.grain} ${brush.light}`;
  const known = tables.get(name);
  if (known) return known;
  const stays = new Uint8Array(256 * 256);
  const sharp = mix(1, 0.42, Math.min(1, brush.grain * 2));
  const smooth = (share: number) => (share <= 0 ? 0 : share >= 1 ? 1 : share * share * (3 - 2 * share));
  for (let touch = 1; touch < 256; touch += 1) {
    const hard = touch / 255;
    // A firm hand works some of it into the low spots as well.
    const worked = 0.86 * smooth((hard - 0.2) / 0.5);
    for (let height = 0; height < 256; height += 1) {
      const low = 1 - height / 255;
      const filled = Math.max(worked, smooth((hard - low * brush.grain) / sharp));
      stays[touch * 256 + height] = 255 * brush.cover * filled * (1 - brush.light * (1 - hard)) * (1 - 0.24 * brush.grain * low);
    }
  }
  tables.set(name, stays);
  return stays;
}

/**
 * The colour that stays on the paper, as dots of a picture. `scale`: dots of the picture for one point. `and`: the end of the line that
 * may still change, in the same area.
 */
export function colourIn(area: Area, colour: Colour, brush: Brush, scale: number, into: Uint8ClampedArray, and?: Area | null, angle=0): void {
  const { left, top, width, height, touched } = area;
  const bumps = paper();
  const stays = table(brush);
  const [red, green, blue] = colour;
  const step = DOTS / scale;
  const a=Math.cos(angle*Math.PI/180)*step, b=Math.sin(angle*Math.PI/180)*step;
  for (let y = 0; y < height; y += 1) {
    const row = (Math.floor((y + top) * step) & (PAPER - 1)) * PAPER;
    for (let x = 0; x < width; x += 1) {
      const at = y * width + x;
      let touch = touched[at]!;
      if (and) {
        const [ax, ay] = [x + left - and.left, y + top - and.top];
        if (ax >= 0 && ay >= 0 && ax < and.width && ay < and.height) touch = Math.max(touch, and.touched[ay * and.width + ax]!);
      }
      const dot = at * 4;
      into[dot] = red;
      into[dot + 1] = green;
      into[dot + 2] = blue;
      const grain=angle ? (Math.floor((y+top)*a-(x+left)*b) & (PAPER-1))*PAPER +
        (Math.floor((x+left)*a+(y+top)*b) & (PAPER-1)) : row + (Math.floor((x + left) * step) & (PAPER - 1));
      into[dot + 3] = touch === 0 ? 0 : stays[touch * 256 + bumps[grain]!]!;
    }
  }
}
