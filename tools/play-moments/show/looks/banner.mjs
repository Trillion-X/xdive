// A wide cloth ribbon with folded, notched tails.
import { INK, PAPER, canvasFor, clamp, fit, h, inked, mix, readable, svg, write } from './shared.mjs';

export default {
  css: `
.pm-banner .pm-body { position: relative; padding: 6cqw 0 9cqw; filter: drop-shadow(0 1.4cqw 1.8cqw rgba(20,8,6,.3)); }
.pm-banner .pm-text { position: relative; z-index: 1; margin: 0 auto; width: 68cqw; line-height: 1.06; letter-spacing: .011em; color: ${PAPER};
  text-shadow: 0 .06em 0 rgba(0,0,0,.28); }
.pm-banner .pm-joined { line-height: 1.45; }
`,
  build({ body, o, wide, px, rand }) {
    const text = h('div', 'pm-text', body);
    let under;
    let tails = [];
    let colour = o.colour;
    let words = o.words;
    let lasts = 1500;

    const draw = () => {
      under?.remove();
      const tall = body.offsetHeight;
      const top = text.offsetTop - px(3.6);
      const bottom = text.offsetTop + text.offsetHeight + px(4.2);
      const half = clamp(inked(text).wide / 2 + px(7), px(24), px(39));
      const mid = wide / 2;
      const [left, right] = [mid - half, mid + half];
      const sag = px(1.2);
      // White writing needs a ground dark enough to carry it.
      const cloth = readable(colour, PAPER);
      const dark = mix(cloth, INK, 0.42);
      under = canvasFor(body, 'pm-under', wide, tall);
      const defs = svg('defs', {}, under);
      const id = `pm-cloth-${o.seed}-${Math.round(rand() * 1e9)}`;
      const folds = svg('linearGradient', { id, x1: 0, x2: 1, y1: 0, y2: 0 }, defs);
      for (const [at, colourAt] of [[0, mix(cloth, INK, 0.22)], [0.09, mix(cloth, '#ffffff', 0.08)], [0.2, cloth], [0.55, mix(cloth, INK, 0.05)], [0.82, mix(cloth, '#ffffff', 0.07)], [1, mix(cloth, INK, 0.2)]]) {
        svg('stop', { offset: at, 'stop-color': colourAt }, folds);
      }
      const drop = px(5);
      tails = [-1, 1].map((side) => {
        const edge = mid + side * half;
        const inner = edge - side * px(7);
        const out = edge + side * px(10.5);
        const tail = svg('g', {}, under);
        svg('path', { fill: mix(cloth, INK, 0.2), d: `M${inner} ${top + drop} L${out} ${top + drop + sag} L${out - side * px(5)} ${(top + bottom) / 2 + drop} L${out} ${bottom + drop + sag} L${inner} ${bottom + drop} Z` }, tail);
        svg('path', { fill: 'none', stroke: PAPER, 'stroke-opacity': 0.4, 'stroke-width': px(0.3), 'stroke-dasharray': `${px(1.2)} ${px(0.9)}`, d: `M${inner} ${bottom + drop - px(1.4)} L${out - side * px(1.6)} ${bottom + drop + sag - px(1.4)}` }, tail);
        svg('path', { fill: dark, d: `M${edge} ${bottom} L${inner} ${bottom} L${inner} ${bottom + drop} Z` }, under);
        return { tail, side, pivot: `${inner} ${top + drop}` };
      });
      svg('path', { fill: `url(#${id})`, d: `M${left} ${top} C${left + half * 0.6} ${top - sag} ${right - half * 0.6} ${top + sag} ${right} ${top} L${right} ${bottom} C${right - half * 0.6} ${bottom + sag} ${left + half * 0.6} ${bottom - sag} ${left} ${bottom} Z` }, under);
      for (const [edge, lift] of [[top, px(1.5)], [bottom, -px(1.5)]]) {
        const bend = edge === top ? sag : -sag;
        svg('path', { fill: 'none', stroke: PAPER, 'stroke-opacity': 0.55, 'stroke-width': px(0.32), 'stroke-dasharray': `${px(1.3)} ${px(1)}`,
          d: `M${left + px(1.6)} ${edge + lift} C${left + half * 0.6} ${edge + lift - bend} ${right - half * 0.6} ${edge + lift + bend} ${right - px(1.6)} ${edge + lift}` }, under);
      }
    };
    const set = (next, how = {}) => {
      words = next;
      write(text, words);
      if (how.same) return;
      fit(text, { most: 13, least: 4.2, tall: 44, wide });
      draw();
    };
    set(words);
    return {
      write: set,
      paint: (next) => { colour = next; draw(); },
      // The tails swing on after the ribbon arrives, then hang still.
      play(age) {
        const swing = age < lasts ? Math.sin(age / 105) * 7 * Math.exp(-age / 380) : 0;
        for (const { tail, side, pivot } of tails) tail.setAttribute('transform', `rotate(${(swing * side).toFixed(2)} ${pivot})`);
      },
      lasts: () => lasts,
    };
  },
};
