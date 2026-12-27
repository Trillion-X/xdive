// Three reels in a cabinet with a lever. They stop one by one, and the last one takes its time. A reel that spins
// fast is a pale haze, as the eye sees it.
import { INK, clamp, fit, h, mix, plate, thrown, write } from './shared.mjs';

const ITEM = 23; // one stop on a reel, in hundredths of the look's width
const STOPS = [0.5, 0.68, 1]; // when each reel is still, as shares of the whole
const mod = (a, b) => ((a % b) + b) % b;
// From 0 to 1, a little past and back.
const settle = (q) => 1 - Math.cos(clamp(q) * Math.PI * 1.5) * (1 - clamp(q));

export default {
  css: `
.pm-reels .pm-body { padding: 2cqw 2cqw 4cqw; }
.pm-reels .pm-cabinet { position: relative; width: 87cqw; margin: 0 0 0 2cqw; border-radius: 16cqw 16cqw 4cqw 4cqw; padding: 8cqw 4cqw 6cqw;
  background: linear-gradient(105deg, var(--lit), var(--body) 30%, var(--body) 68%, var(--dim));
  box-shadow: inset 0 .5cqw 0 rgba(255,255,255,.45), inset 0 -.8cqw 0 rgba(0,0,0,.35), 0 0 0 .3cqw rgba(0,0,0,.35), 0 2.6cqw 4cqw rgba(16,10,6,.36); }
.pm-reels .pm-windows { display: flex; gap: 1.6cqw; padding: 1.6cqw; border-radius: 2.6cqw; background: linear-gradient(180deg, #f2f3f5, #9a9da5 48%, #e6e7ea 52%, #7b7e86);
  box-shadow: inset 0 0 0 .25cqw rgba(0,0,0,.35), 0 .5cqw .6cqw rgba(0,0,0,.35); }
.pm-reels .pm-reel { position: relative; flex: 1; height: 38cqw; overflow: hidden; border-radius: 1.4cqw; background: #FBF8EF; }
.pm-reels .pm-reel::after { content: ''; position: absolute; inset: 0; pointer-events: none; border-radius: inherit;
  background: linear-gradient(180deg, rgba(20,14,8,.72), rgba(20,14,8,0) 30%, rgba(20,14,8,0) 70%, rgba(20,14,8,.72)); box-shadow: inset 0 0 1.6cqw rgba(0,0,0,.35); }
.pm-reels .pm-item { position: absolute; left: 0; right: 0; top: ${(38 - ITEM) / 2}cqw; height: ${ITEM}cqw; display: flex; align-items: center; justify-content: center; padding: 0 1cqw; }
.pm-reels .pm-item > .pm-text { width: 100%; font-family: "PM Cal", sans-serif; line-height: 1.05; color: ${INK}; }
.pm-reels .pm-item > .pm-joined { line-height: 1.4; }
.pm-reels .pm-windows.pm-won { box-shadow: inset 0 0 0 .25cqw rgba(0,0,0,.35), 0 0 0 1cqw #FFE9A8, 0 0 4cqw 1.4cqw rgba(255,206,74,.85); }
.pm-reels .pm-middle { position: relative; }
.pm-reels .pm-arm { position: absolute; left: 89cqw; top: 13cqw; width: 8cqw; height: 36cqw; }
.pm-reels .pm-slot { position: absolute; left: 0; bottom: 0; width: 4cqw; height: 10cqw; border-radius: 0 2cqw 2cqw 0; background: linear-gradient(90deg, #7b7e86, #e6e7ea); }
.pm-reels .pm-rod { position: absolute; left: 3.2cqw; bottom: 4cqw; width: 2cqw; height: 27cqw; border-radius: 1cqw; background: linear-gradient(90deg, #6d7078, #f4f5f7 45%, #83868e); transform-origin: 50% 100%; }
.pm-reels .pm-knob { position: absolute; left: -2.6cqw; top: -5cqw; width: 7.2cqw; height: 7.2cqw; border-radius: 50%; background: radial-gradient(circle at 35% 30%, #ffb3b3, #e01c24 45%, #6d0a0e); box-shadow: 0 .8cqw 1cqw rgba(0,0,0,.35); }
.pm-reels .pm-plate { margin-top: -3cqw; }
`,
  build({ el, body, o, wide, rand, px }) {
    const names = o.names.length ? o.names : ['?'];
    const n = names.length;
    const middle = h('div', 'pm-middle', body);
    const cabinet = h('div', 'pm-cabinet', middle);
    const windows = h('div', 'pm-windows', cabinet);
    const reels = STOPS.map(() => {
      const node = h('div', 'pm-reel', windows);
      const items = Array.from({ length: 4 }, () => {
        const item = h('div', 'pm-item', node);
        return { item, text: h('div', 'pm-text', item), name: -1 };
      });
      return { node, items, rest: rand.whole(0, n - 1), place: 0 };
    });
    for (const reel of reels) reel.place = reel.rest;
    const arm = h('div', 'pm-arm', middle);
    h('div', 'pm-slot', arm);
    const rod = h('div', 'pm-rod', arm);
    h('div', 'pm-knob', rod);
    const below = plate(body, o.words, { wide });
    let spin = null;
    let age = 0;

    const paint = (colour) => {
      el.style.setProperty('--edge', colour);
      cabinet.style.setProperty('--body', colour);
      cabinet.style.setProperty('--lit', mix(colour, '#ffffff', 0.34));
      cabinet.style.setProperty('--dim', mix(colour, '#000000', 0.42));
    };
    paint(o.colour);

    // Each name's size is worked out once, as big as one window lets it be.
    const sizes = names.map((name) => {
      const { text } = reels[0].items[0];
      write(text, name);
      return { size: fit(text, { most: [...name].length <= 2 ? 15 : 9.5, least: 2.2, tall: ITEM - 2, wide, floor: 0 }), wrap: text.style.overflowWrap, space: text.style.whiteSpace };
    });

    // Where one reel is at this age, counted in stops.
    const where = (i) => {
      const reel = reels[i];
      if (!spin) return reel.place;
      const time = spin.ms * STOPS[i];
      const y = time ? clamp((age - spin.at) / time) : 1;
      const to = spin.to[i];
      if (y >= 1) return to;
      if (i < 2) {
        const bounce = 0.86;
        if (y < bounce) return reel.rest + (to - reel.rest) * thrown(y / bounce, 0.14, 1.1);
        return to + 0.17 * Math.sin(((y - bounce) / (1 - bounce)) * Math.PI) * (1 - (y - bounce) / (1 - bounce));
      }
      // The last one crawls, hangs between two names, and then drops into place.
      const hang = 0.55;
      if (y < 0.84) return reel.rest + (to - hang - reel.rest) * thrown(y / 0.84, 0.09, 2.7);
      if (y < 0.92) return to - hang + 0.07 * ((y - 0.84) / 0.08);
      return to - (hang - 0.07) * (1 - settle((y - 0.92) / 0.08));
    };

    /** Stops a second that a reel goes by. Names that fly past flicker, so past a few a second they are only a haze. */
    const speedOf = (i) => {
      const later = age;
      age = later - 33;
      const before = where(i);
      age = later;
      return (Math.abs(where(i) - before) * 1000) / 33;
    };

    const place = () => {
      let passed = 0;
      const since = spin ? age - spin.at : -1;
      const done = spin && (!spin.ms || since >= spin.ms);
      reels.forEach((reel, i) => {
        const at = where(i);
        const speed = Math.abs(at - (reel.last ?? at));
        reel.last = at;
        reel.place = at;
        const haze = spin ? clamp(speedOf(i) / 2 - 1) : 0;
        passed += Math.floor(at - (spin ? reel.rest : at));
        const whole = Math.floor(at);
        const share = at - whole;
        reel.items.forEach((slot, k) => {
          const index = mod(whole + k - 1, n);
          if (slot.name !== index) {
            slot.name = index;
            write(slot.text, names[index]);
            slot.text.style.fontSize = `${sizes[index].size}cqw`;
            slot.text.style.overflowWrap = sizes[index].wrap;
            slot.text.style.whiteSpace = sizes[index].space;
          }
          slot.item.style.transform = `translateY(${((share - (k - 1)) * ITEM).toFixed(3)}cqw)`;
          slot.item.style.filter = speed > 0.3 && !done ? `blur(${Math.min(1.1, speed)}cqw)` : '';
          slot.item.style.opacity = done ? '' : (1 - 0.92 * haze).toFixed(3);
        });
      });
      el.dataset.angle = reels.map((r) => r.place.toFixed(3)).join(' ');
      const pull = since >= 0 && since < 520 && spin.ms ? Math.sin((since / 520) * Math.PI) : 0;
      rod.style.transform = `scaleY(${(1 - 1.55 * pull).toFixed(4)})`;
      rod.firstChild.style.transform = `scaleY(${(1 / (1 - 1.55 * pull || 0.01)).toFixed(4)})`;
      windows.classList.toggle('pm-won', !!done);
      if (done) {
        below.win(names[spin.won]);
        below.pop(spin.ms ? since - spin.ms : 1e9);
      }
      return passed;
    };
    place();

    return {
      turns: true,
      paint,
      write: (next) => below.ask(next),
      choose(won, ms, at) {
        const to = reels.map((reel, i) => {
          reel.rest = reel.place;
          const least = Math.round(reel.rest) + Math.max(10, Math.round((ms * STOPS[i]) / 150));
          return least + mod(won - least, n);
        });
        spin = { won, ms, at, to };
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
