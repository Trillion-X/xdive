// The drawing hand: paths, soft gradients and the one light every picture shares (from the top left).
// No filters and no outlines, so a drawing looks the same in every engine and stays sharp at any size.
// A colour may carry how much of it shows: '#ffffff@0.4'.

const n = (value) => Math.round(value * 1000) / 1000;
const colour = (text) => {
  const [code, see] = text.split('@');
  return see === undefined ? `stop-color="${code}"` : `stop-color="${code}" stop-opacity="${see}"`;
};

export const P = (d, fill, more = '') => `<path d="${d}" fill="${fill}" ${more}/>`;
export const S = (d, stroke, width, more = '') => `<path d="${d}" fill="none" stroke="${stroke}" stroke-width="${width}" stroke-linecap="round" stroke-linejoin="round" ${more}/>`;
export const E = (cx, cy, rx, ry, fill, more = '') => `<ellipse cx="${n(cx)}" cy="${n(cy)}" rx="${n(rx)}" ry="${n(ry)}" fill="${fill}" ${more}/>`;
export const C = (cx, cy, r, fill, more = '') => `<circle cx="${n(cx)}" cy="${n(cy)}" r="${n(r)}" fill="${fill}" ${more}/>`;
export const R = (x, y, wide, tall, r, fill, more = '') => `<rect x="${n(x)}" y="${n(y)}" width="${n(wide)}" height="${n(tall)}" rx="${n(r)}" fill="${fill}" ${more}/>`;
export const G = (more, ...inside) => `<g ${more}>${inside.join('')}</g>`;
export const turn = (deg, x, y) => `transform="rotate(${deg} ${x} ${y})"`;

/** The outline of a box with round corners, as a path, so it can be shaded like any other shape. */
export const box = (x, y, w, h, r) => `M${x + r} ${y}h${w - 2 * r}a${r} ${r} 0 0 1 ${r} ${r}v${h - 2 * r}a${r} ${r} 0 0 1 ${-r} ${r}h${2 * r - w}a${r} ${r} 0 0 1 ${-r} ${-r}v${2 * r - h}a${r} ${r} 0 0 1 ${r} ${-r}z`;
export const oval = (cx, cy, rx, ry = rx) => `M${cx - rx} ${cy}a${rx} ${ry} 0 1 0 ${2 * rx} 0a${rx} ${ry} 0 1 0 ${-2 * rx} 0z`;

const RINGS = 10;

export function sheet(name) {
  let count = 0;
  const defs = [];
  const parts = {};
  const id = () => `${name}-${(count += 1)}`;
  const stops = (list) => (typeof list === 'string' ? list.trim().split(/\s+/) : list).map((stop, i, all) => {
    const [at, value] = Array.isArray(stop) ? stop : [i / (all.length - 1 || 1), stop];
    return `<stop offset="${n(at)}" ${colour(value)}/>`;
  }).join('');
  const define = (tag, attributes, inside) => {
    const own = id();
    defs.push(`<${tag} id="${own}" ${attributes}>${inside}</${tag}>`);
    return `url(#${own})`;
  };

  const s = {
    defs, parts,
    /** A gradient across the shape's own box, or across the picture when `user` is true. */
    lin: (list, x1 = 0, y1 = 0, x2 = 0, y2 = 1, user = false) =>
      define('linearGradient', `x1="${x1}" y1="${y1}" x2="${x2}" y2="${y2}"${user ? ' gradientUnits="userSpaceOnUse"' : ''}`, stops(list)),
    rad: (list, cx = 0.35, cy = 0.3, r = 0.8, user = false) =>
      define('radialGradient', `cx="${cx}" cy="${cy}" r="${r}"${user ? ' gradientUnits="userSpaceOnUse"' : ''}`, stops(list)),
    clip: (d) => define('clipPath', '', `<path d="${d}"/>`),
    /** Draws `inside`, cut to the outline `d`. */
    inside: (d, ...inside) => `<g clip-path="${s.clip(d)}">${inside.join('')}</g>`,
    /** A soft white light on a surface. */
    shine: (cx, cy, rx, ry, see = 0.8, deg = 0, tint = '#ffffff') =>
      E(cx, cy, rx, ry, s.rad([[0, `${tint}@${see}`], [0.55, `${tint}@${n(see * 0.55)}`], [1, `${tint}@0`]], 0.5, 0.5, 0.5), deg ? turn(deg, cx, cy) : ''),
    /** A soft dark patch, where one thing hides another from the light. */
    shade: (cx, cy, rx, ry, see = 0.35, deg = 0, tint = '#3a1530') => s.shine(cx, cy, rx, ry, see, deg, tint),
    /**
     * A shape with volume: lit from the top left, turning dark toward the bottom right, with a light edge above
     * and a shadowed edge below. `rim` is how far the rounding reaches in from the edge.
     */
    solid: (d, [light, base, dark], { rim = 16, edge = 0.5, lit = 0.6, angle, more = '' } = {}) => {
      // Upright things (a post, a bar, a tube) are lit along one side. Everything else is lit from a spot at the top
      // left: a round gradient, because WebKit draws a slanted straight one with stripes.
      const out = P(d, angle ? s.lin([[0, light], [0.45, base], [1, dark]], ...angle) : s.rad([[0, light], [0.5, base], [1, dark]], 0.3, 0.2, 0.95), more);
      if (!rim) return out;
      // The rounded edge: the outline drawn many times, thinner and thinner, nudged away from the light for the shade
      // and toward it for the shine, and cut to the shape. Flat colours only, because WebKit leaves stripes where
      // many faint gradients lie on each other. The outline is written once and used for each ring.
      const shape = id();
      defs.push(`<path id="${shape}" d="${d}"/>`);
      const rings = (paint, width, see, dx, dy) => Array.from({ length: RINGS }, (_, i) =>
        `<use href="#${shape}" x="${n(dx)}" y="${n(dy)}" fill="none" stroke="${paint}" stroke-width="${n(width * (2 * (1 - i / RINGS) ** 1.3 + 0.1))}" opacity="${n(see)}"/>`).join('');
      const edges = rings(dark, rim, edge * 0.13, -rim * 0.4, -rim * 0.55) + rings('#ffffff', rim * 0.42, lit * 0.06, rim * 0.22, rim * 0.3);
      return out + s.inside(d, edges);
    },
    /** A round thing: a ball, a knob, a belly. */
    ball: (cx, cy, rx, [light, base, dark], ry = rx, more = '') =>
      E(cx, cy, rx, ry, s.rad([[0, light], [0.48, base], [1, dark]], 0.36, 0.3, 0.74), more)
      + E(cx, cy, rx, ry, s.rad([[0.72, `${light}@0`], [1, `${light}@0.45`]], 0.42, 0.38, 0.62), more),
    /** An eye with a spark of light in it. */
    eye: (cx, cy, r, { look = [0, 0], white = true, ry = 1.1 } = {}) => {
      const [dx, dy] = look;
      const big = white ? r * 0.62 : r;
      return (white ? E(cx, cy, r, r * ry, s.rad(['#ffffff', '#ffffff', '#d9d3e6'], 0.45, 0.4, 0.62)) : '')
        + E(cx + dx, cy + dy, big, big * ry, s.rad(['#4a3552', '#1d1024'], 0.4, 0.35, 0.7))
        + C(cx + dx - big * 0.32, cy + dy - big * 0.42, big * 0.36, '#ffffff')
        + C(cx + dx + big * 0.34, cy + dy + big * 0.38, big * 0.16, '#ffffff', 'opacity="0.75"');
    },
    /** Something that will move later: it keeps its own id, and the row says where its middle is and what it does. */
    part: (own, does, x, y, ...inside) => {
      parts[own] = { does, at: [x, y] };
      return `<g id="${own}">${inside.join('')}</g>`;
    },
  };
  return s;
}

export const star = (cx, cy, out, inner, points = 5, deg = 0) => `M${Array.from({ length: points * 2 }, (_, i) => {
  const a = (deg - 90 + (i * 180) / points) * Math.PI / 180, r = i % 2 ? inner : out;
  return `${n(cx + r * Math.cos(a))} ${n(cy + r * Math.sin(a))}`;
}).join('L')}z`;
export const heart = (cx, cy, w) => `M${cx} ${n(cy + w * 0.42)}C${n(cx - w * 0.2)} ${n(cy + w * 0.28)} ${n(cx - w * 0.5)} ${n(cy + w * 0.08)} ${n(cx - w * 0.5)} ${n(cy - w * 0.14)}C${n(cx - w * 0.5)} ${n(cy - w * 0.46)} ${n(cx - w * 0.1)} ${n(cy - w * 0.5)} ${cx} ${n(cy - w * 0.2)}C${n(cx + w * 0.1)} ${n(cy - w * 0.5)} ${n(cx + w * 0.5)} ${n(cy - w * 0.46)} ${n(cx + w * 0.5)} ${n(cy - w * 0.14)}C${n(cx + w * 0.5)} ${n(cy + w * 0.08)} ${n(cx + w * 0.2)} ${n(cy + w * 0.28)} ${cx} ${n(cy + w * 0.42)}z`;
/** A four-pointed glint. */
export const glint = (cx, cy, r, fill = '#ffffff', more = '') => P(`M${cx} ${cy - r}Q${n(cx + r * 0.14)} ${n(cy - r * 0.14)} ${cx + r} ${cy}Q${n(cx + r * 0.14)} ${n(cy + r * 0.14)} ${cx} ${cy + r}Q${n(cx - r * 0.14)} ${n(cy + r * 0.14)} ${cx - r} ${cy}Q${n(cx - r * 0.14)} ${n(cy - r * 0.14)} ${cx} ${cy - r}z`, fill, more);
/** Numbers in a row, for things that repeat. */
export const times = (count, make) => Array.from({ length: count }, (_, i) => make(i)).join('');
/** A flat shape with round corners, from its corner points. */
export const poly = (points, r = 6) => `M${points.map(([x, y], i) => {
  const before = points[(i + points.length - 1) % points.length], after = points[(i + 1) % points.length];
  const toward = ([px, py]) => { const d = Math.hypot(px - x, py - y) || 1, k = Math.min(r, d / 2) / d; return `${n(x + (px - x) * k)} ${n(y + (py - y) * k)}`; };
  return `${toward(before)}Q${x} ${y} ${toward(after)}`;
}).join('L')}z`;
