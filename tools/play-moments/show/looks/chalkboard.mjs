// A slate in a wooden frame, written on in chalk while you watch.
import { clamp, fit, h, inked, mix, readable, rightToLeft, write } from './shared.mjs';

const PER_LINE = 620;
const WHOLE = 2800; // a long text is written faster, so it is all there while the moment lasts

export default {
  css: `
.pm-chalkboard .pm-body { padding: 1cqw 2cqw 6cqw; }
.pm-chalkboard .pm-frame { padding: 3.4cqw; border-radius: 2cqw;
  background: repeating-linear-gradient(2deg, rgba(60,30,8,.0) 0 .7cqw, rgba(60,30,8,.2) .9cqw 1.2cqw, rgba(255,220,170,.12) 1.5cqw 2.1cqw), linear-gradient(135deg, #c08a50, #94602f 50%, #a9733e);
  box-shadow: inset 0 .35cqw 0 rgba(255,232,196,.6), inset 0 -.5cqw 0 rgba(50,24,4,.45), 0 2.4cqw 3.6cqw rgba(20,12,4,.36), 0 0 0 1px rgba(40,20,4,.5); }
.pm-chalkboard .pm-slate { position: relative; min-height: 58cqw; display: flex; align-items: center; justify-content: center; padding: 5cqw 4cqw; border-radius: .8cqw;
  background: var(--pm-grain), var(--pm-smears), var(--slate); background-size: auto, 90cqw, auto; box-shadow: inset 0 .8cqw 2.4cqw rgba(0,0,0,.55); }
.pm-chalkboard .pm-hand { width: 100%; -webkit-mask-image: linear-gradient(rgba(0,0,0,.5), rgba(0,0,0,.5)), var(--pm-speckle); mask-image: linear-gradient(rgba(0,0,0,.5), rgba(0,0,0,.5)), var(--pm-speckle);
  -webkit-mask-size: 100% 100%, 52cqw; mask-size: 100% 100%, 52cqw; }
.pm-chalkboard .pm-text { width: 100%; font-family: "PM Hand", "Bradley Hand", cursive; line-height: 1.08; color: var(--chalk); text-shadow: 0 0 .7cqw var(--chalk), 0 0 .1cqw var(--chalk); }
.pm-chalkboard .pm-joined { line-height: 1.45; }
.pm-chalkboard .pm-ledge { position: relative; height: 0; }
.pm-chalkboard .pm-chalk { position: absolute; right: 9cqw; top: -1.3cqw; width: 12cqw; height: 2.6cqw; border-radius: 1cqw; background: linear-gradient(180deg, #fff, #d8d5cc); box-shadow: 0 .8cqw 1cqw rgba(0,0,0,.4); transform: rotate(-1.5deg); }
.pm-chalkboard .pm-chalk + .pm-chalk { right: 23cqw; width: 6cqw; transform: rotate(3deg); background: linear-gradient(180deg, var(--stick), var(--stick-dim)); }
`,
  build({ body, o, wide }) {
    const frame = h('div', 'pm-frame', body);
    const slate = h('div', 'pm-slate', frame);
    const hand = h('div', 'pm-hand', slate);
    const text = h('div', 'pm-text', hand);
    const ledge = h('div', 'pm-ledge', body);
    h('i', 'pm-chalk', ledge);
    h('i', 'pm-chalk', ledge);
    let lines = [];
    let from = null;
    let done = false;

    const paint = (colour) => {
      // Whatever colour is asked for, a board is dark enough to write on.
      const board = readable(colour, '#f5f3ea', 8);
      slate.style.setProperty('--slate', board);
      slate.style.setProperty('--chalk', mix('#f7f5ec', colour, 0.06));
      ledge.style.setProperty('--stick', mix(colour, '#ffffff', 0.7));
      ledge.style.setProperty('--stick-dim', mix(colour, '#ffffff', 0.45));
    };
    const set = (next, how = {}) => {
      write(text, next);
      if (how.same) return;
      fit(text, { most: 19, least: 6.2, tall: 82, wide });
      lines = inked(text).lines;
      done = false;
    };
    // Shows the lines above the chalk whole, and the one being written as far as the chalk has got.
    const reveal = (since) => {
      const at = since / Math.min(PER_LINE, WHOLE / Math.max(1, lines.length));
      const row = Math.floor(at);
      if (o.calm || row >= lines.length) {
        hand.style.clipPath = '';
        done = true;
        return;
      }
      done = false;
      const line = lines[row];
      const w = hand.offsetWidth;
      const x = (line.right - line.left) * clamp(at - row);
      const [near, far, edge] = rightToLeft(text.textContent) ? [w, 0, line.right - x] : [0, w, line.left + x];
      const top = row ? (lines[row - 1].bottom + line.top) / 2 : -20;
      const next = lines[row + 1];
      const bottom = next ? (line.bottom + next.top) / 2 : hand.offsetHeight + 20;
      hand.style.clipPath = `polygon(${near}px -20px, ${far}px -20px, ${far}px ${top}px, ${edge}px ${top}px, ${edge}px ${bottom}px, ${near}px ${bottom}px)`;
    };
    paint(o.colour);
    set(o.words);
    return {
      write: set,
      paint,
      play(age) {
        from ??= age;
        reveal(age - from);
      },
      lasts: () => (done ? 0 : (from ?? 0) + Math.min(lines.length * PER_LINE, WHOLE)),
    };
  },
};
