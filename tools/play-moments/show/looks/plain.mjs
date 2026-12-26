// Only the words, cut out like a die-cut sticker so they read over anything.
import { INK, PAPER, contrast, fit, h, readable, write } from './shared.mjs';

/** A round edge out of many shadows, which every engine draws the same, emoji too. */
export const ring = (colour, size, steps = 20) => Array.from({ length: steps }, (_, i) => {
  const turn = (i / steps) * Math.PI * 2;
  return `${(Math.cos(turn) * size).toFixed(3)}em ${(Math.sin(turn) * size).toFixed(3)}em 0 ${colour}`;
}).concat(Array.from({ length: 8 }, (_, i) => {
  const turn = (i / 8) * Math.PI * 2;
  return `${(Math.cos(turn) * size * 0.5).toFixed(3)}em ${(Math.sin(turn) * size * 0.5).toFixed(3)}em 0 ${colour}`;
})).join(',');

export default {
  css: `
.pm-plain .pm-stack { display: grid; padding: 2.5cqw 4cqw 3.5cqw; filter: drop-shadow(0 .9cqw 1.4cqw rgba(10,8,6,.34)); }
.pm-plain .pm-stack > * { grid-area: 1 / 1; width: 92cqw; line-height: 1.08; letter-spacing: .011em; }
.pm-plain .pm-stack > .pm-joined { line-height: 1.45; }
`,
  build({ body, o, wide }) {
    const stack = h('div', 'pm-stack', body);
    const back = h('div', 'pm-text', stack);
    const front = h('div', 'pm-text', stack);
    back.setAttribute('aria-hidden', 'true');
    let words = o.words;

    let halo = PAPER;
    let edge = 0.1;
    const outline = () => { back.style.textShadow = ring(halo, edge); };
    const paint = (colour) => {
      halo = contrast(colour, PAPER) >= contrast(colour, INK) ? PAPER : INK;
      front.style.color = readable(colour, halo);
      back.style.color = halo;
      outline();
    };
    const set = (next, how = {}) => {
      words = next;
      write(front, words);
      write(back, words);
      if (how.same) return;
      back.style.wordSpacing = front.style.wordSpacing = '';
      const first = fit(front, { most: 21, least: 5.4, tall: 66, wide });
      // Small letters get a thinner edge. The edge fills the gap between two words from both sides, so they move apart.
      edge = Math.min(0.09, Math.max(0.055, 0.055 + ((first * wide) / 100 - 20) * 0.0012));
      outline();
      back.style.wordSpacing = front.style.wordSpacing = `${(edge * 2.2).toFixed(3)}em`;
      const size = fit(front, { most: first, least: 5.4, tall: 66, wide });
      back.style.fontSize = front.style.fontSize = `${size}cqw`;
      back.style.overflowWrap = front.style.overflowWrap;
    };
    paint(o.colour);
    set(words);
    return { write: set, paint };
  },
};
