// The words between two scenes of a silent film: black card, painted border, a little unsteady in the projector.
import { canvasFor, chance, fit, h, readable, svg, write } from './shared.mjs';

const BLACK = '#0d0b09';
const RUNS = 6000;

export default {
  css: `
.pm-title-card .pm-body { padding: 1.5cqw 2cqw 5cqw; }
.pm-title-card .pm-screen { position: relative; isolation: isolate; border-radius: 1.6cqw; overflow: hidden; min-height: 70cqw; display: flex; align-items: center; justify-content: center; padding: 12cqw 11cqw;
  background: radial-gradient(90% 80% at 50% 48%, #1d1a16, ${BLACK} 72%, #050403); box-shadow: 0 2.4cqw 4cqw rgba(0,0,0,.42), 0 0 0 1px rgba(255,255,255,.08); }
.pm-title-card .pm-screen::after { content: ''; position: absolute; inset: -4%; z-index: 2; pointer-events: none; background: var(--pm-grain); }
.pm-title-card .pm-text { width: 100%; font-family: "PM Fell", "Iowan Old Style", Georgia, serif; line-height: 1.2; color: var(--ink); text-shadow: 0 0 .5cqw rgba(255,240,210,.22); }
.pm-title-card .pm-joined { line-height: 1.55; }
.pm-title-card .pm-screen > svg.pm-under { z-index: -1; }
`,
  build({ body, o, wide, px }) {
    const panel = h('div', 'pm-screen', body);
    const text = h('div', 'pm-text', panel);
    const paint = (colour) => {
      panel.style.setProperty('--ink', readable(colour, BLACK, 9));
      if (panel.offsetWidth) border();
    };
    let frame;
    // Two ruled lines with stepped corners and a fan in each, as sign painters drew them.
    const border = () => {
      frame?.remove();
      const w = panel.offsetWidth;
      const t = panel.offsetHeight;
      frame = canvasFor(panel, 'pm-under', w, t);
      const ink = panel.style.getPropertyValue('--ink');
      const step = (inset, cut, weight) => svg('path', {
        d: `M${inset + cut} ${inset} H${w - inset - cut} V${inset + cut} H${w - inset} V${t - inset - cut} H${w - inset - cut} V${t - inset} H${inset + cut} V${t - inset - cut} H${inset} V${inset + cut} H${inset + cut} Z`,
        fill: 'none', stroke: ink, 'stroke-width': weight,
      }, frame);
      step(px(3.4), px(5), px(0.55));
      step(px(5), px(5), px(0.2));
      for (const [x, y, sx, sy] of [[px(3.4), px(3.4), 1, 1], [w - px(3.4), px(3.4), -1, 1], [px(3.4), t - px(3.4), 1, -1], [w - px(3.4), t - px(3.4), -1, -1]]) {
        const fan = svg('g', { transform: `translate(${x} ${y}) scale(${sx} ${sy})`, stroke: ink, 'stroke-width': px(0.28), fill: 'none' }, frame);
        for (const r of [px(1.7), px(3.1), px(4.4)]) svg('path', { d: `M${r} 0 A${r} ${r} 0 0 1 0 ${r}` }, fan);
      }
    };
    const set = (next, how = {}) => {
      write(text, next);
      if (how.same) return;
      fit(text, { most: 14, least: 4.8, tall: 66, wide });
      border();
    };
    paint(o.colour);
    set(o.words);
    let from = null;
    return {
      write: set,
      paint,
      // The picture weaves in the gate at film speed, never enough to flash.
      play(age) {
        from ??= age;
        const since = age - from;
        const tick = Math.floor(since / 83);
        const still = since >= RUNS;
        const rand = chance(o.seed, `frame ${tick}`);
        text.style.transform = still ? '' : `translate(${rand.between(-0.22, 0.22).toFixed(3)}cqw, ${rand.between(-0.3, 0.3).toFixed(3)}cqw)`;
        text.style.opacity = still ? '' : rand.between(0.9, 1).toFixed(3);
      },
      lasts: () => (from ?? 0) + RUNS,
    };
  },
};
