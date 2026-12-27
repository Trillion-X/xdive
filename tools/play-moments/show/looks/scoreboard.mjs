// A stadium board of light bulbs. New numbers wipe in from the left.
import { clamp, dots, fit, h, light, mix, noDots, rightToLeft, screen, write } from './shared.mjs';

const PANEL = '#0b0c0e';
const COME = 750;
const WIPE = 560;
/** More letters than this and the bulbs run together: a lit plain face is read across a desk. */
const DOTTED = 48;

export default {
  css: `
.pm-scoreboard .pm-body { padding: 1cqw 2cqw 4.5cqw; }
.pm-scoreboard .pm-frame { border-radius: 3cqw; padding: 2.6cqw; background: var(--frame);
  box-shadow: inset 0 .35cqw 0 rgba(255,255,255,.22), inset 0 -.5cqw 0 rgba(0,0,0,.45), 0 2cqw 3.4cqw rgba(0,0,0,.36), 0 0 0 1px rgba(0,0,0,.45); }
.pm-scoreboard .pm-panel { position: relative; border-radius: 1.2cqw; overflow: hidden; background: ${PANEL}; box-shadow: inset 0 .8cqw 2cqw rgba(0,0,0,.9); }
.pm-scoreboard canvas { display: block; margin: 0 auto; }
.pm-scoreboard .pm-lit { padding: 4cqw 3.6cqw; font-family: "PM Condensed", "Arial Narrow", sans-serif; font-weight: 600; line-height: 1.24; letter-spacing: .018em;
  background: radial-gradient(circle, #202226 30%, transparent 34%) 0 0 / 2cqw 2cqw; }
.pm-scoreboard .pm-screw { position: absolute; width: 1.3cqw; height: 1.3cqw; border-radius: 50%; background: radial-gradient(circle at 35% 30%, #f2f2f2, #8d8d8d 45%, #333); }
`,
  build({ el, body, o, wide, px }) {
    const said = h('div', 'pm-said', el, o.words);
    const frame = h('div', 'pm-frame', body);
    const panel = h('div', 'pm-panel', frame);
    for (const corner of ['left:.7cqw;top:.7cqw', 'right:.7cqw;top:.7cqw', 'left:.7cqw;bottom:.7cqw', 'right:.7cqw;bottom:.7cqw']) {
      h('i', 'pm-screw', frame).style.cssText = corner;
    }
    frame.style.position = 'relative';
    const room = wide - px(9.2);
    let colour = o.colour;
    let now;
    let before = null;
    let changed = 0;
    let born = null;
    let age = 1e9;
    let canvas;
    let face = null; // the words in a plain face, when bulbs would not do

    const make = (words) => {
      const long = [...words].length;
      if (long > DOTTED || noDots(words)) return { plain: words };
      // Fewer, bigger bulbs for few words; the board widens until the words are not too tall for it.
      let cols = long < 6 ? 44 : 66;
      const how = { size: 17, font: '"PM Condensed"', solid: 96 };
      let grid = dots(words, { cols, ...how });
      // Few and large: a finer board only smears the letters.
      while (grid.rows > cols * 0.66 && cols < 106) {
        cols += 11;
        grid = dots(words, { cols, ...how });
      }
      return grid;
    };

    // The same light and the same wipe, in letters that keep their shape.
    const drawPlain = () => {
      canvas?.node.remove();
      canvas = null;
      if (face?.words !== now.plain) {
        face?.node.remove();
        const node = h('div', 'pm-text pm-lit', panel);
        write(node, now.plain);
        fit(node, { most: 9, least: 4.6, tall: 66, wide });
        face = { node, words: now.plain };
      }
      const lamp = light(colour) < 0.18 ? mix(colour, '#ffffff', 0.45) : colour;
      face.node.style.color = mix(lamp, '#ffffff', 0.18);
      face.node.style.textShadow = `0 0 .28em ${mix(lamp, PANEL, 0.4)}`;
      const start = changed || born;
      const share = start === null || changed === null ? 1 : clamp((age - start) / WIPE);
      const hidden = `${((1 - share) * 100).toFixed(1)}%`;
      face.node.style.clipPath = share < 1 ? (rightToLeft(now.plain) ? `inset(0 0 0 ${hidden})` : `inset(0 ${hidden} 0 0)`) : '';
    };

    const draw = () => {
      if (now.plain !== undefined) return drawPlain();
      face?.node.remove();
      face = null;
      const { cols, rows, grid } = now;
      const pitch = room / cols;
      if (!canvas || canvas.cols !== cols || canvas.rows !== rows) {
        canvas?.node.remove();
        canvas = { ...screen(panel, room, rows * pitch), cols, rows };
      }
      const { g } = canvas;
      // Lamps are never the dark colour of a dim choice: a bulb that is on has to glow.
      const lamp = light(colour) < 0.18 ? mix(colour, '#ffffff', 0.45) : colour;
      const radius = pitch * 0.4;
      const dot = (ctx, x, y, r) => { ctx.beginPath(); ctx.arc(x, y, r, 0, Math.PI * 2); ctx.fill(); };
      // The unlit lamps and each colour of lit lamp are drawn once and stamped from then on.
      if (!canvas.off) {
        const off = screen(null, room, rows * pitch);
        off.g.fillStyle = '#24262a';
        for (let r = 0; r < rows; r += 1) for (let c = 0; c < cols; c += 1) dot(off.g, (c + 0.5) * pitch, (r + 0.5) * pitch, radius * 0.8);
        canvas.off = off.node;
        canvas.lamps = new Map();
      }
      const bulb = (own) => {
        const key = own || lamp;
        let made = canvas.lamps.get(key);
        if (!made) {
          const s = screen(null, pitch * 2, pitch * 2);
          const mid = pitch;
          s.g.fillStyle = key;
          s.g.globalAlpha = 0.2;
          dot(s.g, mid, mid, radius * 2.1);
          s.g.globalAlpha = 1;
          dot(s.g, mid, mid, radius * 1.08);
          s.g.fillStyle = own ? own : mix(lamp, '#ffffff', 0.55);
          dot(s.g, mid - radius * 0.12, mid - radius * 0.12, radius * 0.56);
          canvas.lamps.set(key, (made = s.node));
        }
        return made;
      };
      const since = born === null ? 1e9 : age - born;
      const rolled = changed === null ? 0 : age - changed;
      g.clearRect(0, 0, room, rows * pitch);
      g.drawImage(canvas.off, 0, 0, room, rows * pitch);
      for (let c = 0; c < cols; c += 1) {
        if (since < (c / cols) * (COME - 120)) continue;
        // Each column changes over once, one after the other. Bulbs that rolled past would flicker a whole board.
        const old = before && before.cols === cols && before.rows === rows && rolled < (c / cols) * WIPE;
        for (let r = 0; r < rows; r += 1) {
          const value = (old ? before : now).grid[r * cols + c];
          if (value !== null && value !== undefined) g.drawImage(bulb(value), (c - 0.5) * pitch, (r - 0.5) * pitch, pitch * 2, pitch * 2);
        }
      }
    };

    const paint = (next) => {
      colour = next;
      if (canvas) canvas.lamps?.clear();
      frame.style.setProperty('--frame', `linear-gradient(180deg, ${mix(next, '#20242a', 0.66)}, ${mix(next, '#0c0e12', 0.8)})`);
      if (now) draw();
    };
    paint(colour);
    now = make(o.words);
    draw();

    return {
      turns: true,
      paint,
      write(next, { age: at }) {
        said.textContent = next;
        const grid = make(next);
        before = o.calm || at === undefined ? null : now;
        now = grid;
        // The wipe starts at the next play; until then the old bulbs stay lit.
        changed = before ? null : 0;
        age = at ?? 1e9;
        draw();
      },
      play(next) {
        age = next;
        born ??= next;
        changed ??= next;
        draw();
      },
      lasts: () => (changed === null ? Infinity : before ? changed + WIPE + 180 : (born ?? 0) + COME),
    };
  },
};
