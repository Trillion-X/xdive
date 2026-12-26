// An admission ticket: torn off the roll on one end, a perforated stub with a number on the other.
import { canvasFor, fit, h, mix, on, readable, rightToLeft, svg, textures, write } from './shared.mjs';

const STUB = 22;

export default {
  css: `
.pm-ticket .pm-body { padding: 2cqw 2cqw 5cqw; filter: drop-shadow(0 1.6cqw 2cqw rgba(20,12,4,.3)) drop-shadow(0 .4cqw .4cqw rgba(20,12,4,.22)); }
.pm-ticket .pm-stock { position: relative; }
.pm-ticket .pm-main { position: relative; display: flex; align-items: center; justify-content: center; min-height: 41cqw; margin-right: ${STUB}cqw; padding: 7cqw 5cqw 7cqw 7.5cqw; }
.pm-ticket .pm-text { width: 100%; font-family: "PM Condensed", "Arial Narrow", sans-serif; font-weight: 600; line-height: 1.08; letter-spacing: .012em; color: var(--ink); }
.pm-ticket .pm-text.pm-caps { text-transform: uppercase; }
.pm-ticket .pm-joined { line-height: 1.45; }
.pm-ticket .pm-stub { position: absolute; top: 0; bottom: 0; right: 0; width: ${STUB}cqw; display: flex; flex-direction: column; align-items: center; justify-content: center; gap: .8cqw; color: var(--ink);
  writing-mode: vertical-rl; font-family: "PM Condensed", "Arial Narrow", sans-serif; font-weight: 600; white-space: nowrap; overflow: hidden; }
.pm-ticket .pm-stub > * { line-height: 1.1; }
.pm-ticket .pm-admit { font-size: 4.6cqw; letter-spacing: .12em; }
.pm-ticket .pm-number { font: 700 4.2cqw/1.1 "PM Typed", "Courier New", monospace; letter-spacing: .06em; }
`,
  build({ body, o, row, rand, wide, px }) {
    const stock = h('div', 'pm-stock', body);
    const main = h('div', 'pm-main', stock);
    const text = h('div', 'pm-text', main);
    const stub = h('div', 'pm-stub', stock);
    const number = String(rand.whole(1, 999999)).padStart(6, '0');
    h('div', 'pm-admit', stub, row.stub ?? '');
    h('div', 'pm-number', stub, `№ ${number}`);
    const torn = rand.whole(1, 1e9);
    let colour = o.colour;
    let under;

    const draw = () => {
      under?.remove();
      const w = stock.offsetWidth;
      const t = stock.offsetHeight;
      under = canvasFor(stock, 'pm-under', w, t);
      const ink = on(colour);
      stock.style.setProperty('--ink', readable(mix(ink, colour, 0.08), colour));
      const perf = w - px(STUB);
      const bite = px(3.2);
      const curl = px(3);
      // The left end was pulled off the roll, so it is ragged and no two are alike.
      let seed = torn;
      const jag = () => { seed = (Math.imul(seed, 48271) + 11) >>> 0; return (seed % 1000) / 1000; };
      const teeth = [];
      for (let y = t; y > 0; y -= px(1.5) + jag() * px(1.4)) teeth.push(`L${(jag() * px(1.9)).toFixed(1)} ${y.toFixed(1)}`);
      const shape = `M${px(1)} 0 H${perf - bite} A${bite} ${bite} 0 0 0 ${perf + bite} 0 H${w - curl} A${curl} ${curl} 0 0 0 ${w} ${curl} V${t - curl} A${curl} ${curl} 0 0 0 ${w - curl} ${t} H${perf + bite} A${bite} ${bite} 0 0 0 ${perf - bite} ${t} H${px(1)} ${teeth.join(' ')} Z`;
      const id = `pm-ticket-${o.seed}-${torn}`;
      const defs = svg('defs', {}, under);
      const holes = svg('mask', { id: `${id}-holes`, maskUnits: 'userSpaceOnUse', x: 0, y: 0, width: w, height: t }, defs);
      svg('rect', { width: w, height: t, fill: '#fff' }, holes);
      for (let y = bite + px(2.2); y < t - bite - px(1); y += px(2.9)) svg('circle', { cx: perf, cy: y, r: px(0.85), fill: '#000' }, holes);
      const grain = svg('pattern', { id: `${id}-fibre`, patternUnits: 'userSpaceOnUse', width: 240, height: 240 }, defs);
      svg('image', { href: textures().fibre, width: 240, height: 240 }, grain);
      const paper = svg('g', { mask: `url(#${id}-holes)` }, under);
      svg('path', { d: shape, fill: colour }, paper);
      svg('path', { d: shape, fill: `url(#${id}-fibre)` }, paper);
      const line = mix(ink, colour, 0.28);
      for (const [x, right] of [[px(4.4), perf - px(3.6)], [perf + px(3.6), w - px(3)]]) {
        for (const [inset, weight] of [[px(3), px(0.55)], [px(4.3), px(0.2)]]) {
          const edge = inset - px(3);
          svg('rect', { x: x + edge, y: inset, width: right - x - edge * 2, height: t - inset * 2, rx: px(0.8), fill: 'none', stroke: line, 'stroke-width': weight }, paper);
        }
      }
    };
    const set = (next, how = {}) => {
      write(text, next);
      text.classList.toggle('pm-caps', next.length <= 90 && !rightToLeft(next));
      if (how.same) return;
      fit(text, { most: 15, least: 4.2, tall: 54, wide });
      draw();
    };
    set(o.words);
    return { write: set, paint: (next) => { colour = next; draw(); } };
  },
};
