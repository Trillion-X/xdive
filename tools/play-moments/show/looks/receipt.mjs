// A till receipt that the printer pushes out a line at a time.
import { fit, h, readable, write } from './shared.mjs';

const THERMAL = '#FBFAF4';
const FEED = 92;

export default {
  css: `
.pm-receipt .pm-body { padding: 1cqw 0 5cqw; filter: drop-shadow(0 1.6cqw 2.2cqw rgba(16,12,6,.3)) drop-shadow(0 .3cqw .4cqw rgba(16,12,6,.24)); }
.pm-receipt .pm-roll { margin: 0 auto; width: 76cqw; }
.pm-receipt .pm-slip { padding: 6.5cqw 5cqw 7.5cqw; color: var(--ink); font-family: "PM Typed", "Courier New", monospace;
  background: var(--pm-fibre), linear-gradient(90deg, #ecebe4, ${THERMAL} 9%, ${THERMAL} 91%, #ecebe4); background-size: 70cqw, auto; }
.pm-receipt .pm-shop { font-weight: 700; font-size: 6.2cqw; letter-spacing: .1em; text-transform: uppercase; }
.pm-receipt .pm-rule { overflow: hidden; white-space: nowrap; font-size: 3.6cqw; line-height: 2.2; letter-spacing: .08em; text-align: left; }
.pm-receipt .pm-text { width: 100%; font-weight: 700; line-height: 1.22; }
.pm-receipt .pm-joined { line-height: 1.5; }
.pm-receipt .pm-thanks { font-size: 3.7cqw; margin-bottom: 3cqw; }
.pm-receipt .pm-bars { height: 9cqw; width: 52cqw; margin: 0 auto; }
.pm-receipt .pm-code { font-size: 3.2cqw; letter-spacing: .35em; margin-top: .8cqw; }
`,
  build({ body, o, row, rand, wide, px }) {
    const roll = h('div', 'pm-roll', body);
    const slip = h('div', 'pm-slip', roll);
    const paint = (colour) => slip.style.setProperty('--ink', readable(colour, THERMAL, 6));
    paint(o.colour);
    h('div', 'pm-shop', slip, row.shop ?? '');
    const rule = () => h('div', 'pm-rule', slip, '-'.repeat(60)).setAttribute('aria-hidden', 'true');
    rule();
    const text = h('div', 'pm-text', slip);
    rule();
    h('div', 'pm-thanks', slip, row.thanks ?? '');
    const code = Array.from({ length: 12 }, () => rand.whole(0, 9)).join('');
    const stripes = [];
    for (let at = 0; at < 100;) {
      const bar = rand.of([0.8, 0.8, 1.6, 2.4]);
      const gap = rand.of([1.2, 1.2, 2, 2.8]);
      stripes.push(`var(--ink) ${at}% ${at + bar}%`, `transparent ${at + bar}% ${at + bar + gap}%`);
      at += bar + gap;
    }
    h('div', 'pm-bars', slip).style.background = `linear-gradient(90deg, ${stripes.join(',')})`;
    h('div', 'pm-code', slip, code);

    // Torn off against the printer's teeth at both ends.
    const teeth = 30;
    const zig = (top) => Array.from({ length: teeth + 1 }, (_, i) => {
      const x = (((top ? i : teeth - i) / teeth) * 100).toFixed(2);
      const y = i % 2 ? '1.6cqw' : '0px';
      return `${x}% ${top ? y : `calc(100% - ${y})`}`;
    });
    slip.style.clipPath = `polygon(${[...zig(true), ...zig(false)].join(',')})`;

    let tall = 0;
    let from = null;
    let shown = -1;
    const line = () => px(6.4);
    const set = (next, how = {}) => {
      write(text, next);
      if (how.same) return;
      fit(text, { most: 11, least: 4.4, tall: 56, wide });
      tall = slip.offsetHeight;
      shown = -1;
    };
    set(o.words);
    const print = (age) => {
      from ??= age;
      const lines = Math.ceil(tall / line());
      const done = Math.min(lines, Math.floor((age - from) / FEED) + 1);
      if (done === shown) return;
      shown = done;
      roll.style.clipPath = done >= lines ? '' : `inset(0 0 ${tall - done * line()}px 0)`;
      // The paper jolts as each line is pushed out.
      roll.style.transform = done >= lines || done % 2 ? '' : `translateY(${px(0.35)}px)`;
    };
    return {
      write: set,
      paint,
      play: print,
      lasts: () => (from ?? 0) + Math.ceil(tall / line()) * FEED,
    };
  },
};
