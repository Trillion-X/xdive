// What every look uses: elements, seeded chance, colour, words that fit, textures and pictures.

export const INK = '#191919';
export const PAPER = '#FFFDF8';

// ---- elements ----

export function h(tag, cls, parent, text) {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  if (text !== undefined) node.textContent = text;
  parent?.append(node);
  return node;
}

export function svg(tag, attributes = {}, parent) {
  const node = document.createElementNS('http://www.w3.org/2000/svg', tag);
  for (const [name, value] of Object.entries(attributes)) node.setAttribute(name, value);
  parent?.append(node);
  return node;
}

/** An SVG that lies exactly over or under a box, drawn in that box's own points. */
export function canvasFor(parent, cls, wide, tall) {
  return svg('svg', { class: cls, width: wide, height: tall, viewBox: `0 0 ${wide} ${tall}`, 'aria-hidden': 'true' }, parent);
}

// ---- chance from a seed ----

export function chance(seed, salt = '') {
  let state = (Number(seed) || 0) >>> 0;
  for (const letter of salt) state = Math.imul(state ^ letter.codePointAt(0), 2654435761) >>> 0;
  const next = () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let x = Math.imul(state ^ (state >>> 15), state | 1);
    x ^= x + Math.imul(x ^ (x >>> 7), x | 61);
    return ((x ^ (x >>> 14)) >>> 0) / 4294967296;
  };
  next.between = (low, high) => low + next() * (high - low);
  next.whole = (low, high) => Math.floor(next.between(low, high + 1));
  next.of = (list) => list[Math.floor(next() * list.length)];
  return next;
}

export const clamp = (x, low = 0, high = 1) => Math.min(high, Math.max(low, x));
export const ease = (x) => 1 - (1 - clamp(x)) ** 3;
export const smooth = (x) => { const t = clamp(x); return t * t * (3 - 2 * t); };

// ---- colour ----

let pen;
export function rgb(colour) {
  pen ??= document.createElement('canvas').getContext('2d');
  pen.fillStyle = '#000000';
  pen.fillStyle = colour;
  const made = pen.fillStyle;
  if (made.startsWith('#')) return [1, 3, 5].map((at) => parseInt(made.slice(at, at + 2), 16));
  return made.match(/[\d.]+/g).slice(0, 3).map(Number);
}
export const hex = (parts) => `#${parts.map((v) => Math.round(clamp(v, 0, 255)).toString(16).padStart(2, '0')).join('')}`;
export const mix = (a, b, share) => { const [x, y] = [rgb(a), rgb(b)]; return hex(x.map((v, i) => v + (y[i] - v) * share)); };
export const light = (colour) => rgb(colour).map((v) => v / 255).map((v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4)).reduce((sum, v, i) => sum + v * [0.2126, 0.7152, 0.0722][i], 0);
export const contrast = (a, b) => { const [hi, lo] = [light(a), light(b)].sort((x, y) => y - x); return (hi + 0.05) / (lo + 0.05); };

/** The colour itself, or as little darker or lighter as it must be to be read on that ground. */
export function readable(colour, ground, least = 4.5) {
  const toward = contrast('#000000', ground) > contrast('#ffffff', ground) ? '#000000' : '#ffffff';
  for (let share = 0; share < 1; share += 0.04) {
    const tried = mix(colour, toward, share);
    if (contrast(tried, ground) >= least) return tried;
  }
  return toward;
}
/** Black or white writing, whichever reads better on the ground. */
export const on = (ground) => (contrast(INK, ground) > contrast(PAPER, ground) ? INK : PAPER);

// ---- words ----

const cutter = typeof Intl.Segmenter === 'function' ? new Intl.Segmenter() : null;
export const letters = (words) => (cutter ? Array.from(cutter.segment(words), (part) => part.segment) : Array.from(words));
// These scripts join their letters, so they may only be cut between words.
const JOINED = /[\p{Script=Arabic}\p{Script=Syriac}\p{Script=Nko}\p{Script=Devanagari}\p{Script=Bengali}\p{Script=Gurmukhi}\p{Script=Gujarati}\p{Script=Tamil}\p{Script=Telugu}\p{Script=Kannada}\p{Script=Malayalam}\p{Script=Sinhala}\p{Script=Thai}\p{Script=Lao}\p{Script=Khmer}\p{Script=Myanmar}\p{Script=Tibetan}\p{Script=Mongolian}]/u;
export const joined = (words) => JOINED.test(words);
// Letters that join or carry marks fall apart into dots and tiles: looks that build letters so use a plain face.
export const noDots = (words) => joined(words) || /[\p{Script=Hebrew}\p{Script=Thaana}]/u.test(words);
export const rightToLeft = (words) => {
  const first = words.match(/[\p{Script=Hebrew}\p{Script=Arabic}\p{Script=Syriac}\p{Script=Thaana}\p{Script=Nko}]|\p{L}/u)?.[0];
  return !!first && /[\p{Script=Hebrew}\p{Script=Arabic}\p{Script=Syriac}\p{Script=Thaana}\p{Script=Nko}]/u.test(first);
};

const WIDE = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}、。！？「」ー]/u;
// Thai puts no spaces between its words, and a syllable cut in two can't be read.
const SPACELESS = /[\p{Script=Thai}\p{Script=Lao}\p{Script=Khmer}\p{Script=Myanmar}]/u;
const worded = typeof Intl.Segmenter === 'function' ? new Intl.Segmenter(undefined, { granularity: 'word' }) : null;
const pieces = (token) => {
  if (WIDE.test(token)) return letters(token);
  return SPACELESS.test(token) && worded ? Array.from(worded.segment(token), (part) => part.segment) : [token];
};

const CLOSING = /^[、。，．！？!?」』）,.:;]+$/;

/**
 * Words put into lines for looks that place their own letters. `fits(line)` says whether a line is short enough. Words
 * stay whole; a script without spaces breaks between letters, and only a word longer than a line is cut.
 */
export function wrap(words, fits) {
  const lines = [];
  for (const part of words.split('\n')) {
    let line = '';
    const push = () => { if (line.trim()) lines.push(line.trim()); line = ''; };
    const tokens = [];
    for (const token of part.split(/(\s+)/).flatMap(pieces).filter(Boolean)) {
      // A closing mark never starts a line.
      if (CLOSING.test(token) && tokens.length && !/\s/.test(tokens[tokens.length - 1])) tokens[tokens.length - 1] += token;
      else tokens.push(token);
    }
    for (const token of tokens) {
      if (fits((line + token).trim())) { line += token; continue; }
      push();
      if (fits(token.trim())) { line = token.trimStart(); continue; }
      for (const letter of letters(token)) {
        if (line && !fits(line + letter)) push();
        line += letter;
      }
    }
    push();
  }
  return lines;
}

/**
 * Words drawn small and read back as a grid of dots, for boards made of bulbs or pixels. Any alphabet works, and emoji
 * keep their own colours. A dot is null (off), '' (lit in the look's colour) or a colour of its own.
 */
export function dots(words, { cols, size, font, gap = 0.34, solid = 96 }) {
  const sheet = document.createElement('canvas');
  const g = sheet.getContext('2d', { willReadFrequently: true });
  const style = () => { g.font = `${size}px ${font}, "Apple Color Emoji", "Noto Color Emoji", sans-serif`; g.textBaseline = 'alphabetic'; g.textAlign = 'center'; g.fillStyle = '#000'; g.direction = rightToLeft(words) ? 'rtl' : 'ltr'; };
  style();
  const lines = wrap(words, (line) => g.measureText(line).width <= cols - 4);
  const step = Math.round(size * (1 + gap));
  const rows = Math.max(1, lines.length) * step + 4;
  sheet.width = cols;
  sheet.height = rows;
  style();
  lines.forEach((line, i) => g.fillText(line, Math.floor(cols / 2), 2 + i * step + Math.round((step + size * 0.74) / 2)));
  const data = g.getImageData(0, 0, cols, rows).data;
  const grid = new Array(cols * rows);
  for (let i = 0; i < grid.length; i += 1) {
    const [r, green, b, a] = data.subarray(i * 4, i * 4 + 4);
    grid[i] = a < solid ? null : r + green + b > 60 ? `rgb(${r},${green},${b})` : '';
  }
  return { cols, rows, grid, step, count: lines.length };
}

/** A sharp canvas `wide` by `tall` points, ready to draw on in points. */
export function screen(parent, wide, tall, cls) {
  const node = h('canvas', cls, parent);
  const density = 2;
  node.width = Math.round(wide * density);
  node.height = Math.round(tall * density);
  node.style.width = `${wide}px`;
  node.style.height = `${tall}px`;
  node.setAttribute('aria-hidden', 'true');
  const g = node.getContext('2d');
  g.scale(density, density);
  return { node, g };
}

/** Words go in as text, never as markup, and lay themselves out by their own alphabet. */
export function write(node, words) {
  node.textContent = words;
  node.dir = rightToLeft(words) ? 'rtl' : 'ltr';
  node.classList.toggle('pm-joined', joined(words));
  if (/[\p{Script=Hiragana}\p{Script=Katakana}]/u.test(words)) node.lang = 'ja';
  else node.removeAttribute('lang');
}

/**
 * The biggest size (in hundredths of the look's width) at which the node's words stay inside its width and `tall`.
 * Words stay whole if they can; only a word that can't fit even at the smallest size is broken. Nothing is cut: at the
 * smallest size the box simply grows taller.
 */
export function fit(node, { most, least, tall, wide: look, floor = 10 }) {
  // However small the look is asked to be, words stay big enough to read; the box grows instead.
  least = Math.min(most, Math.max(least, (floor * 100) / look));
  const room = (tall * look) / 100 + 1;
  const fits = (size) => {
    node.style.fontSize = `${size}cqw`;
    return node.scrollWidth <= node.clientWidth + 1 && node.offsetHeight <= room;
  };
  const search = (low, high) => {
    if (fits(high)) return high;
    for (let turn = 0; turn < 9; turn += 1) {
      const middle = (low + high) / 2;
      if (fits(middle)) low = middle; else high = middle;
    }
    fits(low);
    return low;
  };
  node.style.overflowWrap = 'normal';
  // A name or a short word stays on one line, also in scripts that would break anywhere.
  const one = node.textContent.length <= 9 && !/\s/.test(node.textContent);
  node.style.whiteSpace = one ? 'nowrap' : '';
  if (fits(least)) return search(least, most);
  // A long word gets a little smaller before it is broken in two.
  if (fits(least * 0.75)) return search(least * 0.75, least);
  node.style.overflowWrap = 'anywhere';
  node.style.whiteSpace = '';
  const size = Math.min(most, least * 1.5);
  return fits(least) ? search(least, size) : (fits(least), least);
}

/** The width the words really take, which for several lines is less than the box they wrapped in. */
export function inked(node) {
  const range = document.createRange();
  range.selectNodeContents(node);
  const rects = [...range.getClientRects()].filter((r) => r.width > 0);
  if (!rects.length) return { wide: 0, tall: 0, lines: [] };
  const base = node.getBoundingClientRect();
  // A transform on the look (a tilt, a coming-in motion) must not change what is measured.
  const scale = node.offsetWidth ? base.width / node.offsetWidth || 1 : 1;
  const left = Math.min(...rects.map((r) => r.left));
  const right = Math.max(...rects.map((r) => r.right));
  const lines = [];
  for (const r of rects) {
    const top = (r.top - base.top) / scale;
    const line = lines.find((l) => Math.abs(l.top - top) < (r.height / scale) * 0.5);
    const box = { top, bottom: top + r.height / scale, left: (r.left - base.left) / scale, right: (r.right - base.left) / scale };
    if (line) Object.assign(line, { top: Math.min(line.top, box.top), bottom: Math.max(line.bottom, box.bottom), left: Math.min(line.left, box.left), right: Math.max(line.right, box.right) });
    else lines.push(box);
  }
  return { wide: (right - left) / scale, tall: node.offsetHeight, lines: lines.sort((a, b) => a.top - b.top) };
}

/** Lays out an element that may not be on the screen yet. */
export function measured(el, work) {
  if (el.isConnected) return work();
  const holder = h('div', '', document.body);
  holder.style.cssText = 'position:fixed;left:-100000px;top:0;visibility:hidden;pointer-events:none';
  const home = el.parentNode;
  holder.append(el);
  try { return work(); } finally {
    holder.remove();
    el.remove();
    home?.append(el);
  }
}

// ---- the plate under a choice: the question, then the winner ----

export function plate(parent, question, { wide }) {
  const node = h('div', 'pm-plate', parent);
  const text = h('div', 'pm-text', node);
  text.setAttribute('aria-live', 'polite');
  let asked = question;
  let won = null;
  const set = () => {
    const words = won ?? asked;
    node.hidden = false;
    node.style.display = '';
    write(text, words);
    fit(text, { most: won === null ? 8 : 13, least: 3.8, tall: 30, wide });
    // Nothing to ask yet leaves the space, so the plate does not push the look about when the winner comes.
    node.style.visibility = words ? '' : 'hidden';
  };
  set();
  return {
    node,
    ask(words) { asked = words; set(); },
    win(name) { if (won === name) return; won = name; set(); },
    /** A little jump as the winner appears, by the ms since it did. */
    pop(since) { node.style.transform = since >= 0 && since < 500 ? `scale(${(1 + 0.12 * Math.sin((since / 500) * Math.PI * 2) * (1 - since / 500)).toFixed(4)})` : ''; },
  };
}

/** How far along a throw is at `y` from 0 to 1: quick to get going, then slowing to a stop. */
export function thrown(y, up = 0.1, drag = 1.8) {
  const t = clamp(y);
  const all = up / 2 + (1 - up) / (drag + 1);
  if (t < up) return (t * t) / (2 * up) / all;
  return (up / 2 + ((1 - up) / (drag + 1)) * (1 - ((1 - t) / (1 - up)) ** (drag + 1))) / all;
}

// ---- numbers that roll ----

const NUMBER = /\d+(?:[.,]\d+)*/g;
const read = (token) => Number(token.replace(/,(?=\d{3}\b)/g, '').replace(',', '.'));
function like(token, value) {
  const thousands = /\d,\d{3}\b/.test(token);
  const places = thousands ? (token.split('.')[1]?.length ?? 0) : (token.split(/[.,]/)[1]?.length ?? 0);
  let [whole, rest] = value.toFixed(places).split('.');
  if (thousands) whole = whole.replace(/\B(?=(\d{3})+$)/g, ',');
  if (token.startsWith('0') && token.length > 1) whole = whole.padStart(token.split(/[.,]/)[0].length, '0');
  return rest ? `${whole}${!thousands && token.includes(',') ? ',' : '.'}${rest}` : whole;
}
/** A function of 0 to 1 that counts the old numbers up to the new ones, or null when more than numbers changed. */
export function counting(from, to) {
  const old = from.match(NUMBER);
  const next = to.match(NUMBER);
  if (!old || !next || old.length !== next.length || from.replace(NUMBER, '#') !== to.replace(NUMBER, '#')) return null;
  return (share) => {
    if (share >= 1) return to;
    let at = 0;
    return to.replace(NUMBER, (token) => {
      const a = read(old[at]);
      const b = read(next[at]);
      at += 1;
      const value = a + (b - a) * ease(share);
      return Number.isFinite(value) ? like(token, value) : token;
    });
  };
}

// ---- textures, made here so there is no file to ship ----

function tile(size, draw) {
  const sheet = document.createElement('canvas');
  sheet.width = sheet.height = size;
  draw(sheet.getContext('2d'), size);
  return sheet.toDataURL();
}
let made;
export function textures() {
  made ??= {
    // Short hairs and specks, to lie over paper.
    fibre: tile(360, (g, size) => {
      const rand = chance(11, 'fibre');
      for (let i = 0; i < 9000; i += 1) {
        g.fillStyle = rand() < 0.5 ? `rgba(70,52,28,${rand.between(0.02, 0.09)})` : `rgba(255,255,255,${rand.between(0.1, 0.4)})`;
        g.fillRect(rand() * size, rand() * size, rand.between(0.6, 1.6), rand.between(0.6, 1.6));
      }
      for (let i = 0; i < 520; i += 1) {
        const x = rand() * size;
        const y = rand() * size;
        const turn = rand() * Math.PI;
        const long = rand.between(2, 9);
        g.strokeStyle = `rgba(92,70,40,${rand.between(0.05, 0.16)})`;
        g.lineWidth = rand.between(0.4, 0.9);
        g.beginPath();
        g.moveTo(x, y);
        g.quadraticCurveTo(x + Math.cos(turn) * long * 0.5 + rand.between(-2, 2), y + Math.sin(turn) * long * 0.5, x + Math.cos(turn) * long, y + Math.sin(turn) * long);
        g.stroke();
      }
    }),
    // Holes, to use as a mask where ink or chalk did not take.
    speckle: tile(300, (g, size) => {
      const rand = chance(23, 'speckle');
      g.fillStyle = '#000';
      g.fillRect(0, 0, size, size);
      g.globalCompositeOperation = 'destination-out';
      for (let i = 0; i < 5200; i += 1) {
        g.globalAlpha = rand.between(0.25, 0.95);
        g.beginPath();
        g.arc(rand() * size, rand() * size, rand() ** 3 * 2.4 + 0.35, 0, 7);
        g.fill();
      }
      for (let i = 0; i < 26; i += 1) {
        const x = rand() * size;
        const y = rand() * size;
        const r = rand.between(8, 34);
        const soft = g.createRadialGradient(x, y, 0, x, y, r);
        soft.addColorStop(0, `rgba(0,0,0,${rand.between(0.2, 0.6)})`);
        soft.addColorStop(1, 'rgba(0,0,0,0)');
        g.globalAlpha = 1;
        g.fillStyle = soft;
        g.fillRect(x - r, y - r, r * 2, r * 2);
      }
    }),
    // Even grain, for film, paint and slate.
    grain: tile(220, (g, size) => {
      const rand = chance(31, 'grain');
      const image = g.createImageData(size, size);
      for (let i = 0; i < image.data.length; i += 4) {
        const v = rand() < 0.5 ? 0 : 255;
        image.data.set([v, v, v, Math.floor(rand() * 38)], i);
      }
      g.putImageData(image, 0, 0);
    }),
    // Wide soft smears, like a board that was wiped.
    smears: tile(600, (g, size) => {
      const rand = chance(41, 'smears');
      for (let i = 0; i < 90; i += 1) {
        g.save();
        g.translate(rand() * size, rand() * size);
        g.rotate(rand.between(-0.5, 0.5));
        g.scale(rand.between(2, 5), 1);
        const r = rand.between(10, 34);
        const soft = g.createRadialGradient(0, 0, 0, 0, 0, r);
        soft.addColorStop(0, `rgba(235,240,232,${rand.between(0.01, 0.055)})`);
        soft.addColorStop(1, 'rgba(235,240,232,0)');
        g.fillStyle = soft;
        g.fillRect(-r, -r, r * 2, r * 2);
        g.restore();
      }
    }),
  };
  return made;
}

// ---- pictures and videos ----

const ADDRESS = /^(data:|blob:|https?:|file:|\.|\/)|\.(png|jpe?g|webp|gif|svg|avif|mp4|webm|mov)(\?|#|$)/i;

/**
 * A picture, a video or one big emoji, put into `parent`. `media.ready` resolves when its size is known; `play(age)`
 * keeps a video at the look's age.
 */
export function media(parent, { picture, video }, after) {
  const source = video ?? picture;
  if (!source) return null;
  let node;
  if (source instanceof Element) node = source;
  else if (typeof source === 'string' && !ADDRESS.test(source)) node = h('div', 'pm-emoji', null, source);
  else {
    node = document.createElement(video ? 'video' : 'img');
    if (video) Object.assign(node, { muted: true, playsInline: true, loop: true, preload: 'auto' });
    node.src = source instanceof Blob ? URL.createObjectURL(source) : source;
  }
  node.classList.add('pm-media');
  parent.append(node);
  const waits = node.tagName === 'IMG' ? !node.complete : node.tagName === 'VIDEO' ? node.readyState < 1 : false;
  const ready = !waits ? Promise.resolve() : new Promise((done) => {
    // A video whose file never comes says nothing at all, so nobody waits for it for ever.
    const late = setTimeout(done, 4000);
    for (const word of ['load', 'loadedmetadata', 'error']) node.addEventListener(word, () => { clearTimeout(late); after?.(); done(); }, { once: true });
  });
  return {
    node,
    ready,
    moves: node.tagName === 'VIDEO',
    play(age) {
      if (node.tagName !== 'VIDEO' || !node.duration) return;
      // One with a part of its own, or with a sound, knows better where it belongs (../part.mjs).
      if (node.follow) return node.follow(age);
      const at = (age / 1000) % node.duration;
      if (Math.abs(node.currentTime - at) > 0.3) node.currentTime = at;
      if (node.paused) node.play().catch(() => {});
    },
  };
}
