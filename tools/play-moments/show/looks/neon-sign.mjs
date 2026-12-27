// A real neon sign: glass tubes on a black board, chrome stand-offs, and the two wires that feed them.
import { canvasFor, fit, h, inked, mix, svg, write } from './shared.mjs';

// Off, a first strike, one stutter, then steady. Only one drop to dark, so it never counts as flashing.
const STRIKE = [[0, 0], [130, 0], [190, 0.85], [330, 0.95], [350, 0.2], [450, 0.3], [480, 1], [760, 1]];

export default {
  css: `
.pm-neon-sign .pm-body { padding: 2cqw 3cqw 5cqw; }
.pm-neon-sign .pm-board { position: relative; isolation: isolate; border-radius: 4cqw; padding: 9cqw 8cqw 12cqw; overflow: hidden;
  background: var(--pm-grain), radial-gradient(120% 90% at 50% 45%, #201c24, #121015 62%, #0b0a0e);
  box-shadow: inset 0 .3cqw 0 rgba(255,255,255,.1), 0 2.4cqw 4cqw rgba(0,0,0,.42), 0 0 0 1px rgba(0,0,0,.6); }
.pm-neon-sign .pm-spill { position: absolute; inset: 0; z-index: -1; background: radial-gradient(70% 62% at 50% 46%, var(--spill), transparent 72%); }
.pm-neon-sign .pm-screw { position: absolute; width: 3cqw; height: 3cqw; border-radius: 50%; background: radial-gradient(circle at 36% 30%, #fff, #b9bcc2 30%, #55585f 70%, #24262b);
  box-shadow: 0 .6cqw .8cqw rgba(0,0,0,.6); }
.pm-neon-sign .pm-tubes { display: grid; grid-template-columns: minmax(0, 1fr); }
.pm-neon-sign .pm-tubes > * { grid-area: 1 / 1; width: 100%; font-family: "PM Tube", "PM Cal", sans-serif; line-height: 1.22; padding: .04em 0; }
.pm-neon-sign .pm-tubes > .pm-joined { line-height: 1.55; }
.pm-neon-sign .pm-glass { color: var(--glass); text-shadow: 0 .02em 0 rgba(255,255,255,.16), 0 -.01em 0 rgba(255,255,255,.1); }
.pm-neon-sign .pm-lit { color: var(--core); text-shadow: 0 0 .02em var(--core), 0 0 .07em var(--tube), 0 0 .13em var(--tube), 0 0 .28em var(--tube), 0 0 .55em var(--tube), 0 0 1em var(--tube); }
`,
  build({ body, o, wide, px }) {
    const board = h('div', 'pm-board', body);
    const spill = h('div', 'pm-spill', board);
    const tubes = h('div', 'pm-tubes', board);
    const glass = h('div', 'pm-text pm-glass', tubes);
    const lit = h('div', 'pm-text pm-lit', tubes);
    glass.setAttribute('aria-hidden', 'true');
    for (const corner of ['left:3cqw;top:3cqw', 'right:3cqw;top:3cqw', 'left:3cqw;bottom:3cqw', 'right:3cqw;bottom:3cqw']) {
      h('i', 'pm-screw', board).style.cssText = corner;
    }
    let wires;
    let from = null;

    const paint = (colour) => {
      board.style.setProperty('--tube', colour);
      board.style.setProperty('--core', mix(colour, '#ffffff', 0.72));
      board.style.setProperty('--glass', mix('#2a262e', colour, 0.22));
      board.style.setProperty('--spill', `color-mix(in srgb, ${colour} 30%, transparent)`);
    };
    // The tubes' two ends drop into black boots, and their wires run off the bottom of the board.
    const wire = () => {
      wires?.remove();
      const w = board.offsetWidth;
      const t = board.offsetHeight;
      wires = canvasFor(board, 'pm-under', w, t);
      const { lines } = inked(lit);
      if (!lines.length) return;
      const last = lines[lines.length - 1];
      const size = parseFloat(getComputedStyle(lit).fontSize);
      const left = tubes.offsetLeft + last.left;
      const right = tubes.offsetLeft + last.right;
      const y = tubes.offsetTop + last.bottom - size * 0.3;
      for (const [x, to] of [[left + px(1), w * 0.42], [right - px(1), w * 0.58]]) {
        svg('path', { d: `M${x} ${y} C ${x} ${y + px(8)} ${to} ${t - px(9)} ${to} ${t}`, fill: 'none', stroke: '#000', 'stroke-width': px(0.9), 'stroke-linecap': 'round' }, wires);
        svg('path', { d: `M${x + px(0.2)} ${y} C ${x + px(0.2)} ${y + px(8)} ${to + px(0.2)} ${t - px(9)} ${to + px(0.2)} ${t}`, fill: 'none', stroke: '#5b5960', 'stroke-width': px(0.22) }, wires);
        svg('rect', { x: x - px(0.9), y: y - px(0.6), width: px(1.8), height: px(3.6), rx: px(0.7), fill: '#060507', stroke: '#4a474f', 'stroke-width': px(0.2) }, wires);
      }
    };
    const set = (next, how = {}) => {
      write(lit, next);
      write(glass, next);
      if (how.same) return;
      const size = fit(lit, { most: 22, least: 5.4, tall: 42, wide });
      glass.style.fontSize = `${size}cqw`;
      glass.style.overflowWrap = lit.style.overflowWrap;
      wire();
    };
    const power = (level) => {
      lit.style.opacity = level;
      spill.style.opacity = level;
    };
    paint(o.colour);
    set(o.words);
    return {
      write: set,
      paint,
      play(age) {
        from ??= age;
        const since = age - from;
        const next = STRIKE.findIndex(([ms]) => ms > since);
        if (next < 0) return power(1);
        const [a, x] = STRIKE[Math.max(0, next - 1)];
        const [b, y] = STRIKE[next];
        power(x + ((y - x) * (since - a)) / Math.max(1, b - a));
      },
      lasts: () => (from ?? 0) + STRIKE[STRIKE.length - 1][0],
    };
  },
};
