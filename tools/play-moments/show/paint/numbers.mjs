// The numbers a row may have, in the order the shader gets them. A number a row leaves out is 0.
// A colour is one number too. In the shader every one is called by its own name: m_puff, s_line.

export const MATERIAL = [
  // how thick it is
  'puff', 'bevel', 'relief', 'groove', 'thick', 'flute', 'fold', 'bulge',
  // its edge
  'torn', 'torn_size', 'rim', 'border', 'fuzz', 'soft', 'stitch', 'stitch_in', 'heap', 'drops', 'backing',
  // its colour
  'colour', 'tint', 'keep', 'vivid', 'edge_colour', 'deep_colour', 'thread_colour', 'deep', 'rime', 'brush', 'strokes',
  // what it feels like: one fine grain, and one larger mark on top of it
  'grain', 'grain_size', 'grain_bump', 'grain_stain', 'mark', 'mark_size', 'mark_bump', 'mark_stain',
  // how it takes light
  'lit', 'metal', 'mirror', 'dull', 'coat', 'through', 'clear', 'rainbow',
  'sparkle', 'sheen', 'glow', 'tube', 'shadow', 'bubbles',
  // how it lives
  'boil', 'flow', 'wobble', 'gas',
];

export const STYLE = [
  'line', 'line_in', 'line_wobble', 'line_colour', 'tones', 'plain', 'shine', 'body',
  'soft', 'film', 'pencil', 'paper', 'pixel', 'dots', 'shade', 'vivid',
  'shutter_ms', 'smear', 'boil', 'bright', 'gloss', 'shadow', 'rim', 'streak',
];

/** The surfaces grain.glsl can draw. Their place in this list is their number there. */
export const GRAINS = ['none', 'paper', 'felt', 'knit', 'wood', 'stone', 'weave', 'sand', 'crinkle', 'fingerprint', 'cloud', 'frost', 'brushed', 'pile', 'tooth', 'crumple', 'ripples'];

/** How a thing is used up as its `cut` goes from 0 to 1. One rule in the shader reads all of them. */
const shape = (row) => ({ across: 0, down: 0, inward: 0, scatter: 0, size: 0, steps: 0, ember: 0, char: 0, soft: 0, drip: 0, curl: 0, crush: 0, rows: 0, ...row });
export const SHAPES = {
  draw: shape({ down: -1, rows: 8 }),
  type: shape({ across: 1, steps: 14 }),
  stitch: shape({ across: 1, scatter: 0.02, size: 20 }),
  roll: shape({ across: 1, curl: 0.5 }),
  peel: shape({ across: 0.5, down: 0.5, curl: 1 }),
  burn: shape({ down: 0.35, inward: 0.5, scatter: 0.5, size: 5, ember: 1, char: 1 }),
  melt: shape({ drip: 1 }),
  drain: shape({ down: -1, scatter: 0.06, size: 4 }),
  mist: shape({ down: 0.25, scatter: 1, size: 13, soft: 1 }),
  crumple: shape({ crush: 1 }),
};

const COLOURS = /colour$/;
export const rgb = (hex) => { const n = parseInt(String(hex).replace('#', ''), 16) || 0; return [(n >> 16 & 255) / 255, (n >> 8 & 255) / 255, (n & 255) / 255]; };

function one(name, value) {
  if (name === 'grain' || name === 'mark') return Math.max(0, GRAINS.indexOf(value));
  if (COLOURS.test(name)) return value === undefined ? -1 : parseInt(value.slice(1), 16);
  return Number(value) || 0;
}
export function pack(rows, names) {
  const wide = Math.ceil(names.length / 4) * 4, out = new Float32Array(wide * rows.length);
  rows.forEach((row, r) => names.forEach((name, i) => { out[r * wide + i] = one(name, row[name]); }));
  return out;
}

const layers = (names) => Math.ceil(names.length / 4);
const lines = (letter, names, value) => names.map((name, i) => `#define ${letter}_${name} ${value(name, i)}`).join('\n');

/** The names above as lines of shader text, so a new number needs one word here and nothing else. */
export function words() {
  const slot = (letter) => (name, i) => `${letter}[${i >> 2}].${'xyzw'[i & 3]}`;
  const both = `#define MATERIALS ${layers(MATERIAL)}\n#define STYLES ${layers(STYLE)}\n${lines('m', MATERIAL, slot('M'))}\n${lines('s', STYLE, slot('S'))}\n`;
  return { place: `${both}flat out vec4 M[MATERIALS];\nflat out vec4 S[STYLES];\n`, colour: `${both}flat in vec4 M[MATERIALS];\nflat in vec4 S[STYLES];\n` };
}

/**
 * The same lines with the numbers of one material and one style written into them. What is 0 there is then no work at all
 * for the graphics card, so gold never pays for what only fire needs.
 */
export function wordsFor(material, style, { cut, part, plain }) {
  const set = (row) => (name) => { const value = String(one(name, row[name])); return /[.e]/.test(value) ? `(${value})` : `(${value}.0)`; };
  const both = `#define OWN_NUMBERS\n${cut ? '' : '#define NEVER_CUT\n'}${part ? '' : '#define ALWAYS_WHOLE\n'}${plain ? '#define PLAIN_LIGHT\n' : ''}${lines('m', MATERIAL, set(material))}\n${lines('s', STYLE, set(style))}\n`;
  return { place: both, colour: both };
}
