// A prize wheel: pegs on the rim, a flapper that ticks over them, and one slice it comes to rest in.
import { INK, PAPER, clamp, fit, h, hex, light, mix, on, plate, rgb, svg, thrown, write } from './shared.mjs';

const R = 45; // the face's radius, in hundredths of the look's width
const spot = (r, turn) => [50 + r * Math.sin((turn * Math.PI) / 180), 50 - r * Math.cos((turn * Math.PI) / 180)];
const mod = (a, b) => ((a % b) + b) % b;
/** The same colour made as light or as dark as asked, `lum` from 0 to 1 as the eye measures it. */
function atLight(colour, lum) {
  const linear = rgb(colour).map((v) => v / 255).map((v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4));
  const now = light(colour);
  const scaled = linear.map((v) => Math.min(1, v * (lum / Math.max(now, 1e-4))));
  // What can't be made lighter by more of itself is made lighter with white.
  const got = 0.2126 * scaled[0] + 0.7152 * scaled[1] + 0.0722 * scaled[2];
  const white = got < lum ? (lum - got) / (1 - got) : 0;
  return hex(scaled.map((v) => v + (1 - v) * white).map((v) => 255 * (v <= 0.0031308 ? v * 12.92 : 1.055 * v ** (1 / 2.4) - 0.055)));
}
/**
 * The colours of a wheel that spins fast. Slices and the smears of their names all stay within a tenth of one another
 * in how light they are, whichever is under the eye next, so it is seen to turn and never flickers. `ink(i, dark)` is
 * the smear of the name on slice `i`: a deeper or a paler tone of it.
 */
function level(colours, main) {
  const lights = colours.map(light);
  const [low, high] = [Math.min(...lights), Math.max(...lights)];
  const middle = clamp(light(main) + 0.09, 0.3, 0.5);
  // What has no color of its own would turn a dirty gray, so it takes a little of the wheel's.
  const slices = colours.map((colour, i) => atLight(mix(colour, main, lights[i] > 0.8 ? 0.22 : 0), middle + ((lights[i] - (low + high) / 2) / Math.max(high - low, 0.01)) * 0.04));
  return { slices, ink: (i, dark) => atLight(dark ? slices[i] : mix(slices[i], PAPER, 0.75), middle + (dark ? -0.045 : 0.045)) };
}

export default {
  css: `
.pm-wheel .pm-body { padding: 4cqw 0 4cqw; }
.pm-wheel .pm-stand { contain: layout; position: relative; width: 100cqw; height: 100cqw; }
.pm-wheel .pm-back, .pm-wheel .pm-turn, .pm-wheel .pm-front { position: absolute; inset: 0; }
.pm-wheel .pm-back { filter: drop-shadow(0 2.4cqw 3cqw rgba(16,10,6,.38)); }
.pm-wheel .pm-turn { transform-origin: 50% 50%; }
.pm-wheel .pm-fast, .pm-wheel .pm-labels, .pm-wheel .pm-ghosts { position: absolute; inset: 0; }
.pm-wheel .pm-fast, .pm-wheel .pm-ghosts { opacity: 0; }
.pm-wheel .pm-ghosts { filter: blur(.45cqw); will-change: transform; }
.pm-wheel .pm-label { position: absolute; left: 50cqw; display: flex; align-items: center; transform-origin: 0 50%; }
.pm-wheel .pm-label > .pm-text { width: 100%; font-family: "PM Condensed", "Arial Narrow", sans-serif; font-weight: 600; line-height: 1.04; text-align: right; }
.pm-wheel .pm-label > .pm-joined { line-height: 1.35; }
.pm-wheel .pm-flapper { position: absolute; left: 45.5cqw; top: -3.6cqw; width: 9cqw; height: 12.4cqw; transform-origin: 50% 27%; filter: drop-shadow(0 1cqw 1cqw rgba(0,0,0,.4)); }
.pm-wheel .pm-flapper svg { width: 100%; height: 100%; }
`,
  build({ el, body, o, wide, rand, px }) {
    const names = o.names.length ? o.names : ['?'];
    const n = names.length;
    const step = 360 / n;
    // Few slices get more pegs, so there is always something to tick over.
    const each = Math.max(1, Math.round(18 / n));
    const peg = step / each;
    const inside = rand.between(0.22, 0.78);
    let theta = -rand.between(0.3, 0.7) * step;
    let spin = null;
    let age = 0;
    let colour = o.colour;

    const stand = h('div', 'pm-stand', body);
    const back = h('div', 'pm-back', stand);
    const turn = h('div', 'pm-turn', stand);
    let fast;
    let labels;
    let ghosts;
    const front = h('div', 'pm-front', stand);
    const flapper = h('div', 'pm-flapper', stand);
    const below = plate(body, o.words, { wide });
    let shade;
    let glow;

    const slice = (from, to, r = R) => {
      if (to - from >= 359.99) return `M50 ${50 - r} A${r} ${r} 0 1 1 49.99 ${50 - r} Z`;
      const [a, b] = [spot(r, from), spot(r, to)];
      return `M50 50 L${a} A${r} ${r} 0 ${to - from > 180 ? 1 : 0} 1 ${b} Z`;
    };
    const full = (parent) => svg('svg', { viewBox: '0 0 100 100', width: '100%', height: '100%', 'aria-hidden': 'true' }, parent);

    const paint = (next) => {
      colour = next;
      el.style.setProperty('--edge', colour);
      back.textContent = turn.textContent = front.textContent = flapper.textContent = '';
      const inks = [colour, PAPER, mix(colour, '#000000', 0.5), mix(colour, PAPER, 0.62)];
      const fill = (i) => (n > 1 && i === n - 1 && i % inks.length === 0 ? inks[1] : inks[i % inks.length]);

      const rim = full(back);
      svg('circle', { cx: 50, cy: 50, r: 49, fill: mix(colour, '#000000', 0.62) }, rim);
      svg('circle', { cx: 50, cy: 50, r: 48.4, fill: 'none', stroke: mix(colour, PAPER, 0.35), 'stroke-width': 0.5 }, rim);

      const face = full(turn);
      names.forEach((_, i) => svg('path', { d: slice(i * step, (i + 1) * step), fill: fill(i) }, face));
      names.forEach((_, i) => { if (n > 1) svg('line', { x1: 50, y1: 50, x2: spot(R, i * step)[0], y2: spot(R, i * step)[1], stroke: 'rgba(0,0,0,.28)', 'stroke-width': 0.35 }, face); });
      for (let k = 0; k < n * each; k += 1) {
        const [x, y] = spot(R - 1.6, k * peg);
        svg('circle', { cx: x + 0.3, cy: y + 0.6, r: 1.25, fill: 'rgba(0,0,0,.35)' }, face);
        svg('circle', { cx: x, cy: y, r: 1.25, fill: '#8f9198' }, face);
        svg('circle', { cx: x - 0.35, cy: y - 0.35, r: 0.62, fill: '#ffffff' }, face);
      }
      // What it looks like at speed: the same slices and pegs, as light as each other, with lines between them.
      const even = level(names.map((_, i) => fill(i)), colour);
      fast = full(h('div', 'pm-fast', turn)).parentNode;
      const blur = fast.firstChild;
      names.forEach((_, i) => svg('path', { d: slice(i * step, (i + 1) * step), fill: even.slices[i] }, blur));
      names.forEach((_, i) => { if (n > 1) svg('line', { x1: 50, y1: 50, x2: spot(R, i * step)[0], y2: spot(R, i * step)[1], stroke: 'rgba(255,255,255,.34)', 'stroke-width': 0.4 }, blur); });
      for (let k = 0; k < n * each; k += 1) {
        const [a, b] = [spot(R - 1.6, k * peg - Math.min(2.6, peg * 0.2)), spot(R - 1.6, k * peg)];
        svg('path', { d: `M${a} A${R - 1.6} ${R - 1.6} 0 0 1 ${b}`, fill: 'none', stroke: 'rgba(255,255,255,.42)', 'stroke-width': 2.1, 'stroke-linecap': 'round' }, blur);
      }

      shade = svg('path', { d: '', fill: 'rgba(12,8,6,.46)', 'fill-rule': 'evenodd' }, face);
      glow = svg('path', { d: '', fill: 'rgba(255,208,70,.34)', stroke: '#FFE27A', 'stroke-width': 1.6, 'stroke-linejoin': 'round' }, face);

      // Names run out along their slices, as big as the slice lets them be, and stop short of the tongue.
      labels = h('div', 'pm-labels', turn);
      ghosts = h('div', 'pm-ghosts', turn);
      const length = n === 1 ? 56 : 25.5;
      const height = n === 1 ? 24 : Math.min(17, 2 * 28 * Math.sin((Math.min(step, 180) * Math.PI) / 360) * 0.86);
      names.forEach((name, i) => {
        const label = h('div', 'pm-label', labels);
        const text = h('div', 'pm-text', label);
        const mid = (i + 0.5) * step;
        label.style.width = `${length}cqw`;
        label.style.height = `${height}cqw`;
        label.style.top = `${50 - height / 2}cqw`;
        const lies = (by) => (n === 1 ? 'translate(-28cqw, -22cqw)' : `rotate(${mid - 90 + by}deg) translateX(13.2cqw)`);
        label.style.transform = lies(0);
        if (n === 1) text.style.textAlign = 'center';
        write(text, name);
        text.style.color = on(fill(i));
        // A very long word is broken across the slice before it is allowed to get tiny.
        fit(text, { most: 8.6, least: Math.min(4, height / 2.4), tall: height, wide, floor: 0 });
        // Its smear along the ring: the same name, faint, a little before and behind.
        for (const by of [-2, -1, 0, 1, 2]) {
          const ghost = label.cloneNode(true);
          ghost.style.transform = lies(by * Math.min(2.6, step * 0.09));
          ghost.style.opacity = by ? '.45' : '.7';
          ghost.firstChild.style.color = even.ink(i, light(on(fill(i))) < 0.5);
          ghosts.append(ghost);
        }
      });

      const top = full(front);
      for (let i = 0; i < 24; i += 1) {
        const [x, y] = spot(47, i * 15);
        svg('circle', { cx: x, cy: y, r: 0.85, fill: PAPER }, top);
      }
      const dome = svg('radialGradient', { id: `pm-hub-${o.seed}-${n}`, cx: 0.36, cy: 0.3, r: 0.75 }, svg('defs', {}, top));
      svg('stop', { offset: 0, 'stop-color': mix(colour, '#ffffff', 0.7) }, dome);
      svg('stop', { offset: 0.5, 'stop-color': colour }, dome);
      svg('stop', { offset: 1, 'stop-color': mix(colour, '#000000', 0.6) }, dome);
      svg('circle', { cx: 50, cy: 51.2, r: 10, fill: 'rgba(0,0,0,.3)' }, top);
      svg('circle', { cx: 50, cy: 50, r: 10, fill: '#d9dbe0', stroke: '#7c7f88', 'stroke-width': 0.6 }, top);
      svg('circle', { cx: 50, cy: 50, r: 7.6, fill: `url(#pm-hub-${o.seed}-${n})` }, top);

      const tongue = svg('svg', { viewBox: '0 0 10 14', 'aria-hidden': 'true' }, flapper);
      svg('path', { d: 'M5 13.6 L1.6 5.2 A3.9 3.9 0 1 1 8.4 5.2 Z', fill: PAPER, stroke: INK, 'stroke-width': 0.55, 'stroke-linejoin': 'round' }, tongue);
      svg('circle', { cx: 5, cy: 3.8, r: 1.5, fill: '#8f9198', stroke: INK, 'stroke-width': 0.3 }, tongue);
      place();
    };

    // Where the wheel is at this age: a small pull back, the throw, and the rock against the last peg.
    const angle = () => {
      if (!spin) return theta;
      const { at, ms, from, to, over } = spin;
      const y = ms ? clamp((age - at) / ms) : 1;
      if (y >= 1) return to;
      const pull = 0.07;
      const back_ = Math.min(14, step * 0.4);
      if (y < pull) return from - back_ * Math.sin((y / pull) * Math.PI * 0.5) ** 2;
      const rock = 0.9;
      if (y < rock) return from - back_ + (to + over - from + back_) * thrown((y - pull) / (rock - pull), 0.09, 2.1);
      const q = (y - rock) / (1 - rock);
      return to + over * Math.cos(q * Math.PI * 1.5) * (1 - q);
    };

    /** How much of the wheel is a smear: none at one slice a second, all of it at two, when slices would flicker. */
    const smeared = (now) => {
      const later = age;
      age = later - 33;
      const speed = (Math.abs(now - angle()) * 1000) / 33;
      age = later;
      return n > 1 ? clamp(speed / step - 1) : 0;
    };

    const place = () => {
      const now = angle();
      const speeding = smeared(now);
      fast.style.opacity = ghosts.style.opacity = speeding.toFixed(3);
      labels.style.opacity = (1 - speeding).toFixed(3);
      turn.style.transform = `rotate(${now.toFixed(3)}deg)`;
      el.dataset.angle = now.toFixed(3);
      // A peg meets the tongue just before the top, carries it along, and lets it spring back.
      const touch = Math.min(5.5, peg * 0.34);
      const past = mod(now, peg);
      const bend = past > peg - touch ? (past - (peg - touch)) / touch : past < touch * 0.6 ? 1 - past / (touch * 0.6) : 0;
      flapper.style.transform = `rotate(${(-34 * bend).toFixed(2)}deg)`;
      const stopped = spin && (!spin.ms || age >= spin.at + spin.ms);
      if (shade) {
        const from = stopped ? spin.won * step : 0;
        shade.setAttribute('d', stopped && n > 1 ? `${slice(0, 360)} ${slice(from, from + step)}` : '');
        glow.setAttribute('d', stopped && n > 1 ? slice(from, from + step, R - 0.6) : '');
      }
      if (stopped) {
        below.win(names[spin.won]);
        below.pop(spin.ms ? age - spin.at - spin.ms : 1e9);
      }
      return Math.floor((now - (spin?.from ?? now)) / peg);
    };

    paint(colour);
    return {
      turns: true,
      paint,
      write: (next) => below.ask(next),
      choose(won, ms, at) {
        const lands = mod(-(won + inside) * step, 360);
        const laps = Math.max(2, Math.round(ms / 1300));
        const to = theta + mod(lands - theta, 360) + 360 * laps;
        // The overshoot never leaves the winning slice.
        spin = { at, ms, won, from: theta, to, over: Math.min(6, Math.min(inside, 1 - inside) * step * 0.7) };
        age = at;
        place();
      },
      play(next) {
        age = next;
        return { ticks: place() };
      },
      lasts: () => (spin ? spin.at + spin.ms + 520 : 0),
    };
  },
};
