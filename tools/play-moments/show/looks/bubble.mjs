// A speech bubble drawn by hand, sized to what is said.
import { INK, PAPER, canvasFor, chance, clamp, fit, h, inked, svg, write } from './shared.mjs';

export default {
  css: `
.pm-bubble .pm-body { position: relative; padding: 6cqw 0 15cqw; filter: drop-shadow(0 1.4cqw 2cqw rgba(16,10,6,.26)); }
.pm-bubble .pm-text { margin: 0 auto; width: 76cqw; line-height: 1.08; letter-spacing: .011em; color: ${INK}; }
.pm-bubble .pm-joined { line-height: 1.45; }
`,
  build({ body, o, wide, px }) {
    const text = h('div', 'pm-text', body);
    let colour = o.colour;
    let under;

    const draw = () => {
      under?.remove();
      under = canvasFor(body, 'pm-under', wide, body.offsetHeight);
      const half = clamp(inked(text).wide / 2 + px(9), px(19), px(46));
      const mid = wide / 2;
      const top = text.offsetTop - px(4.6);
      const bottom = text.offsetTop + text.offsetHeight + px(4.6);
      const [left, right] = [mid - half, mid + half];
      const round = Math.min(px(11), (bottom - top) / 2);
      const rand = chance(o.seed, 'bubble');
      // A pen never draws a side quite straight.
      const n = () => rand.between(-px(0.9), px(0.9));
      const root = left + Math.max(round, half * 0.34);
      const shape = `M${left + round} ${top}
        C${mid - half / 2} ${top - px(1.2) + n()} ${mid + half / 2} ${top - px(1.2) + n()} ${right - round} ${top}
        Q${right + n()} ${top + n()} ${right} ${top + round}
        C${right + px(1) + n()} ${top + (bottom - top) * 0.4} ${right + px(1) + n()} ${top + (bottom - top) * 0.6} ${right} ${bottom - round}
        Q${right + n()} ${bottom + n()} ${right - round} ${bottom}
        C${mid + half / 2} ${bottom + px(1.2) + n()} ${mid} ${bottom + px(1.2)} ${root + px(11)} ${bottom + px(0.6)}
        C${root + px(7)} ${bottom + px(5)} ${root + px(1)} ${bottom + px(10)} ${root - px(7)} ${bottom + px(12.5)}
        C${root - px(2)} ${bottom + px(8)} ${root - px(0.5)} ${bottom + px(4)} ${root} ${bottom}
        L${left + round} ${bottom - px(0.4)}
        Q${left + n()} ${bottom + n()} ${left} ${bottom - round}
        C${left - px(1) + n()} ${top + (bottom - top) * 0.6} ${left - px(1) + n()} ${top + (bottom - top) * 0.4} ${left} ${top + round}
        Q${left + n()} ${top + n()} ${left + round} ${top} Z`;
      svg('path', { d: shape, fill: colour, stroke: INK, 'stroke-width': px(1.1), 'stroke-linejoin': 'round', transform: `translate(${px(1.8)} ${px(2)})` }, under);
      svg('path', { d: shape, fill: PAPER, stroke: INK, 'stroke-width': px(1.1), 'stroke-linejoin': 'round' }, under);
    };
    const set = (next, how = {}) => {
      write(text, next);
      if (how.same) return;
      fit(text, { most: 14, least: 4.6, tall: 56, wide });
      draw();
    };
    set(o.words);
    return { write: set, paint: (next) => { colour = next; draw(); } };
  },
};
