// The departure board at an old airport: every flap turns through the alphabet until it reaches its own letter.
import { h, joined, letters, readable, rightToLeft, wrap } from './shared.mjs';

const DRUM = " ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.,:'!?-+&/$#@%";
const STEP = 68;
const MOST_TURNS = 13;
const FLAP = '#1d1d21';
const TALL = 1.46;

// What one flap shows on its way from one letter to another.
function path(from, to, rand) {
  if (from === to) return [to];
  const end = DRUM.indexOf(to);
  const start = Math.max(0, DRUM.indexOf(from));
  if (end < 0) {
    // Not on the drum: a few other flaps go by first.
    const some = Array.from({ length: rand.whole(5, MOST_TURNS - 1) }, () => DRUM[rand.whole(1, 36)]);
    return [from, ...some, to];
  }
  const turns = (end - start + DRUM.length) % DRUM.length || DRUM.length;
  const count = Math.min(turns, MOST_TURNS);
  return [from, ...Array.from({ length: count }, (_, i) => DRUM[(end - (count - 1 - i) + DRUM.length) % DRUM.length])];
}

export default {
  typed: true,
  css: `
.pm-split-flap .pm-body { padding: 1cqw 2cqw 4.5cqw; }
.pm-split-flap .pm-case { border-radius: 2.6cqw; padding: 3cqw 2.6cqw; background: linear-gradient(180deg, #2c2c31, #141417 30%, #0c0c0e);
  box-shadow: inset 0 .3cqw 0 rgba(255,255,255,.14), inset 0 -.4cqw 0 rgba(0,0,0,.6), 0 2cqw 3.4cqw rgba(0,0,0,.36), 0 0 0 1px rgba(0,0,0,.5); }
.pm-split-flap .pm-row { display: flex; justify-content: center; gap: var(--gap); margin-top: var(--gap); }
.pm-split-flap .pm-row:first-child { margin-top: 0; }
.pm-split-flap .pm-cell { position: relative; flex: none; width: var(--w); height: var(--h); perspective: calc(var(--h) * 4);
  font-family: "PM Condensed", "Arial Narrow", sans-serif; font-weight: 600; font-size: var(--f); color: var(--ink); line-height: var(--h); text-align: center; }
.pm-split-flap .pm-half { position: absolute; left: 0; right: 0; height: 50%; overflow: hidden; white-space: pre; backface-visibility: hidden; }
.pm-split-flap .pm-half > span { display: block; height: var(--h); }
.pm-split-flap .pm-top { top: 0; border-radius: .11em .11em 0 0; background: linear-gradient(180deg, #303036, ${FLAP} 90%, #141417); box-shadow: inset 0 1px 0 rgba(255,255,255,.1); }
.pm-split-flap .pm-bottom { bottom: 0; border-radius: 0 0 .11em .11em; background: linear-gradient(180deg, #18181b, #232328 30%, ${FLAP}); box-shadow: 0 .05em .04em rgba(0,0,0,.5); }
.pm-split-flap .pm-bottom > span { transform: translateY(-50%); }
.pm-split-flap .pm-cell::after { content: ''; position: absolute; left: 0; right: 0; top: calc(50% - var(--hinge) / 2); height: var(--hinge); z-index: 3; background: rgba(5,5,6,.85); box-shadow: 0 var(--hinge) 0 rgba(255,255,255,.06); }
.pm-split-flap .pm-word::after { background: rgba(5,5,6,.45); box-shadow: none; }
.pm-split-flap .pm-flip.pm-top { transform-origin: 50% 100%; z-index: 2; }
.pm-split-flap .pm-flip.pm-bottom { transform-origin: 50% 0; z-index: 2; }
`,
  build({ el, body, o, rand, wide, px }) {
    const said = h('div', 'pm-said', el);
    const box = h('div', 'pm-case', body);
    let colour = o.colour;
    let cells = [];
    let cols = 0;
    let rows = 0;
    let end = 0;
    let start = 0; // the age the flaps began to turn; null until the next play says it
    let shown = o.words;

    const plan = (words) => {
      const whole = joined(words);
      const up = whole ? words : words.toLocaleUpperCase();
      // A script that joins its letters has a flap for every word instead of every letter.
      if (whole) {
        const most = Math.max(10, Math.ceil(Math.sqrt([...up].length * 7)));
        const lines = wrap(up, (line) => [...line].length <= most).map((line) => line.split(/\s+/));
        return { lines, most, whole };
      }
      const count = (line) => letters(line).length;
      let most = 9;
      let lines = wrap(up, (line) => count(line) <= most);
      while (most < 30 && (lines.length * TALL) / most > 0.82) {
        most += 1;
        lines = wrap(up, (line) => count(line) <= most);
      }
      return { lines: lines.map(letters), most, whole };
    };

    const half = (cell, name, flip) => {
      const node = h('div', `pm-half ${name}${flip ? ' pm-flip' : ''}`, cell.node);
      const span = h('span', '', node);
      span.textContent = cell.now;
      return { node, span };
    };

    const layout = ({ lines, most, whole }) => {
      cols = most;
      rows = lines.length;
      box.textContent = '';
      cells = [];
      const inner = box.clientWidth - px(5.2);
      const gap = Math.max(1, inner / most / 11);
      const w = whole ? 0 : (inner - gap * (most - 1)) / most;
      const tall = whole ? Math.min(px(19), (inner / most) * 2.6) : w * TALL;
      box.style.setProperty('--gap', `${gap}px`);
      box.style.setProperty('--h', `${tall}px`);
      box.style.setProperty('--hinge', `${Math.min(1.6, Math.max(0.5, tall / 44))}px`);
      for (const [r, line] of lines.entries()) {
        const row = h('div', 'pm-row', box);
        row.dir = rightToLeft(shown) ? 'rtl' : 'ltr';
        const pad = whole ? 0 : Math.floor((most - line.length) / 2);
        // Right to left, the row itself runs that way, so letters go in the order they are read.
        const parts = whole ? line : Array.from({ length: most }, (_, i) => line[i - pad] ?? ' ');
        for (const [c, target] of parts.entries()) {
          const node = h('div', whole ? 'pm-cell pm-word' : 'pm-cell', row);
          node.setAttribute('aria-hidden', 'true');
          const cell = { node, row: r, col: c, now: target, path: [target], from: 0, step: -1 };
          const wideLetter = /[^\u0000-ɏ -⁯]/.test(target);
          const size = whole ? tall * 0.55 : Math.min(w * (wideLetter ? 0.84 : 1.24), tall * 0.76);
          node.style.setProperty('--f', `${size}px`);
          node.style.setProperty('--w', whole ? 'auto' : `${w}px`);
          if (whole) { node.style.flex = `${[...target].length + 2} 1 0`; }
          cell.top = half(cell, 'pm-top');
          cell.bottom = half(cell, 'pm-bottom');
          cell.falling = half(cell, 'pm-top', true);
          cell.rising = half(cell, 'pm-bottom', true);
          cell.falling.node.style.visibility = cell.rising.node.style.visibility = 'hidden';
          cells.push(cell);
        }
      }
      paint(colour);
    };

    const paint = (next) => {
      colour = next;
      box.style.setProperty('--ink', readable(next, FLAP));
    };

    // Sets every flap turning from what it shows to its new letter.
    const send = (targets, blank) => {
      end = 0;
      start = null;
      cells.forEach((cell, i) => {
        const from = blank ? ' ' : cell.now;
        cell.path = o.calm ? [targets[i]] : path(from, targets[i], rand);
        cell.from = cell.col * 26 + cell.row * 70 + rand.between(0, 60);
        cell.now = targets[i];
        cell.step = -1;
        if (cell.path.length > 1) end = Math.max(end, cell.from + (cell.path.length - 1) * STEP);
      });
    };

    const show = (cell, age) => {
      const last = cell.path.length - 1;
      const t = (age - cell.from) / STEP;
      const k = Math.max(0, Math.min(last, Math.floor(t)));
      const share = k >= last || t <= 0 ? 0 : t - k;
      if (share === 0 && cell.step === k) return;
      cell.step = share === 0 ? k : -1;
      const now = cell.path[k];
      const next = cell.path[Math.min(last, k + 1)];
      cell.top.span.textContent = share ? next : now;
      cell.bottom.span.textContent = now;
      const falls = share > 0 && share < 0.5;
      const rises = share >= 0.5;
      cell.falling.node.style.visibility = falls ? 'visible' : 'hidden';
      cell.rising.node.style.visibility = rises ? 'visible' : 'hidden';
      if (falls) {
        cell.falling.span.textContent = now;
        cell.falling.node.style.transform = `rotateX(${-180 * share}deg)`;
        cell.falling.node.style.filter = `brightness(${1 - share})`;
      }
      if (rises) {
        cell.rising.span.textContent = next;
        cell.rising.node.style.transform = `rotateX(${180 * (1 - share)}deg)`;
        cell.rising.node.style.filter = `brightness(${0.6 + share * 0.4})`;
      }
    };

    const flat = ({ lines, most, whole }) => (whole ? lines.flat() : lines.flatMap((line) => {
      const pad = Math.floor((most - line.length) / 2);
      return Array.from({ length: most }, (_, i) => line[i - pad] ?? ' ');
    }));

    const first = plan(shown);
    said.textContent = shown;
    layout(first);
    let arrived = false;

    return {
      // Flaps change by turning, so numbers don't need counting up.
      turns: true,
      paint,
      write(next, { age }) {
        shown = next;
        said.textContent = next;
        const made = plan(next);
        const targets = flat(made);
        const fits = !made.whole && made.most <= cols && made.lines.length <= rows && !joined(cells.map((c) => c.now).join(''));
        if (fits) {
          // Keep the same board, so only the flaps that differ turn.
          for (const row of box.children) row.dir = rightToLeft(next) ? 'rtl' : 'ltr';
          send(flat({ lines: Array.from({ length: rows }, (_, r) => made.lines[r] ?? []), most: cols }), false);
        } else {
          layout(made);
          send(targets, true);
        }
        // Never played, or no motion: the board just shows the new words.
        if (age === undefined || o.calm) {
          start = 0;
          end = 0;
          for (const cell of cells) show(cell, 1e9);
        }
      },
      play(age) {
        if (!arrived) {
          arrived = true;
          send(cells.map((cell) => cell.now), true);
        }
        start ??= age;
        for (const cell of cells) show(cell, age - start);
      },
      lasts: () => (!arrived || start === null ? Infinity : start + end),
    };
  },
};
