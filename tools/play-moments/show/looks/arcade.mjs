// The screen of an arcade machine: fat square pixels typed out, then a cursor that waits for you.
import { dots, fit, h, light, mix, noDots, rightToLeft, screen, write } from './shared.mjs';

const BLACK = '#07060d';
const PER_DOT = 5; // ms for each column of pixels as the words are typed
const WHOLE = 2400; // a long text is typed faster, so it is all there while the moment lasts
const BLINKS = 3000;

export default {
  typed: true,
  css: `
.pm-arcade .pm-body { padding: 1cqw 2cqw 5cqw; }
.pm-arcade .pm-cabinet { padding: 2.6cqw; border-radius: 5cqw; background: linear-gradient(180deg, var(--trim), var(--trim-dim));
  box-shadow: inset 0 .35cqw 0 rgba(255,255,255,.4), inset 0 -.6cqw 0 rgba(0,0,0,.35), 0 2.4cqw 4cqw rgba(0,0,0,.4), 0 0 0 1px rgba(0,0,0,.5); }
.pm-arcade .pm-tube { position: relative; border-radius: 3.4cqw; overflow: hidden; padding: 5cqw 0; display: flex; justify-content: center; background: radial-gradient(80% 90% at 50% 50%, #17142a, ${BLACK} 80%); box-shadow: inset 0 0 4cqw #000; }
.pm-arcade .pm-plainly { position: relative; z-index: 1; width: calc(100% - 7cqw); font-family: system-ui, "Helvetica Neue", Arial, sans-serif; font-weight: 700; line-height: 1.55; }
.pm-arcade .pm-cursor { position: absolute; width: .45em; height: .9em; margin-top: .3em; background: currentColor; }
.pm-arcade .pm-tube::after { content: ''; position: absolute; inset: 0; pointer-events: none; background: repeating-linear-gradient(0deg, rgba(0,0,0,.34) 0 1px, transparent 1px 3px), radial-gradient(70% 45% at 34% 18%, rgba(255,255,255,.09), transparent 70%); }
`,
  build({ el, body, o, wide, px }) {
    const said = h('div', 'pm-said', el, o.words);
    const cabinet = h('div', 'pm-cabinet', body);
    const tube = h('div', 'pm-tube', cabinet);
    const room = wide - px(9.2) - px(3);
    let colour = o.colour;
    let art;
    let canvas;
    let from = null;
    let age = 1e9;
    let typed = 0;
    let again = false; // new words are typed from the next play
    let face = null;   // the words in a plain face, for scripts that pixels would break

    const make = (words) => {
      if (noDots(words)) return { plain: words };
      // The arcade font is eight pixels square. Other alphabets need more pixels to keep their shape.
      const latin = !/[^\u0000-ɏ -⁯]/.test(words);
      const how = { size: latin ? 8 : 15, font: '"PM Arcade"', gap: latin ? 0.55 : 0.3, solid: latin ? 100 : 90 };
      let cols = latin ? 92 : 80;
      let made = dots(words, { cols, ...how });
      // No pixel gets smaller than a point and a half, or the letters turn to fuzz.
      while (made.rows > cols * 0.68 && cols + 16 <= room / 1.5) {
        cols += 16;
        made = dots(words, { cols, ...how });
      }
      // Where each line of pixels starts and ends, so it can be typed across.
      const lines = [];
      for (let i = 0; i < made.count; i += 1) {
        const top = 2 + i * made.step;
        const bottom = i === made.count - 1 ? made.rows : top + made.step;
        let left = cols;
        let right = -1;
        for (let r = top; r < bottom; r += 1) {
          for (let c = 0; c < cols; c += 1) {
            if (made.grid[r * cols + c] === null) continue;
            left = Math.min(left, c);
            right = Math.max(right, c);
          }
        }
        if (right >= 0) lines.push({ top, bottom: bottom - 1, left, right, caret: top + Math.round((made.step - how.size * 0.26) / 2) - Math.round(how.size * 0.37), size: how.size });
      }
      return { ...made, lines, backwards: rightToLeft(words) };
    };

    // Joined letters keep their shape: a bold face, typed word by word, in the same glow.
    const drawPlain = () => {
      canvas?.node.remove();
      canvas = null;
      if (face?.words !== art.plain) {
        face?.node.remove();
        const node = h('div', 'pm-text pm-plainly', tube);
        write(node, art.plain);
        node.textContent = '';
        const parts = art.plain.split(/(\s+)/).filter(Boolean).map((part) => h('span', '', node, part));
        fit(node, { most: 10.5, least: 4.6, tall: 52, wide });
        face = { node, parts, cursor: h('i', 'pm-cursor', node), words: art.plain };
      }
      const lamp = light(colour) < 0.18 ? mix(colour, '#ffffff', 0.45) : colour;
      face.node.style.color = lamp;
      face.node.style.textShadow = `.07em .07em 0 ${mix(lamp, BLACK, 0.66)}, 0 0 .3em ${mix(lamp, BLACK, 0.55)}`;
      const total = art.plain.length;
      const pace = Math.min(PER_DOT * 6, WHOLE / Math.max(1, total));
      const out = again ? 0 : o.calm || from === null ? Infinity : (age - from) / pace;
      let at = 0;
      let last = null;
      for (const part of face.parts) {
        const shows = at < out;
        part.style.visibility = shows ? '' : 'hidden';
        if (shows && part.textContent.trim()) last = part;
        at += part.textContent.length;
      }
      typed = total * pace;
      const since = from === null ? 1e9 : age - from - typed;
      const blinks = !o.calm && since < BLINKS && (since < 0 || Math.floor(since / 500) % 2 === 0);
      face.cursor.style.display = blinks && last ? '' : 'none';
      if (blinks && last) {
        const { offsetLeft: x, offsetTop: y, offsetWidth: w } = last;
        face.cursor.style.left = rightToLeft(art.plain) ? `calc(${x}px - .65em)` : `calc(${x + w}px + .2em)`;
        face.cursor.style.top = `${y}px`;
      }
    };

    const draw = () => {
      if (art.plain !== undefined) return drawPlain();
      face?.node.remove();
      face = null;
      const { cols, rows, grid, lines, backwards } = art;
      // Whole or half points, so every pixel comes out the same size.
      const dot = Math.floor((room / cols) * 2) / 2 || room / cols;
      if (!canvas || canvas.cols !== cols || canvas.rows !== rows) {
        canvas?.node.remove();
        canvas = { ...screen(tube, cols * dot, rows * dot), cols, rows };
      }
      const { g } = canvas;
      g.clearRect(0, 0, cols * dot, rows * dot);
      const lamp = light(colour) < 0.18 ? mix(colour, '#ffffff', 0.45) : colour;
      const shade = mix(lamp, BLACK, 0.66);
      const size = dot + 0.35;
      const total = lines.reduce((sum, line) => sum + line.right - line.left + 1, 0);
      const pace = Math.min(PER_DOT, WHOLE / Math.max(1, total));
      let left = again ? 0 : o.calm || from === null ? Infinity : (age - from) / pace;
      let cursor = null;
      for (const line of lines) {
        const across = line.right - line.left + 1;
        const show = Math.max(0, Math.min(across, Math.floor(left)));
        if (show > 0 || !cursor) cursor = { x: backwards ? line.right - show - 4 : line.left + show + 2, line };
        left -= across;
        for (const [shift, own] of [[1, shade], [0, null]]) {
          for (let r = line.top; r <= line.bottom; r += 1) {
            const start = backwards ? line.right - show + 1 : line.left;
            for (let c = start; c < start + show; c += 1) {
              const value = grid[r * cols + c];
              if (value === null) continue;
              g.fillStyle = own ?? (value || lamp);
              g.fillRect((c + shift) * dot, (r + shift) * dot, size, size);
            }
          }
        }
      }
      typed = total * pace;
      const since = from === null ? 1e9 : age - from - typed;
      if (cursor && !o.calm && since < BLINKS && (since < 0 || Math.floor(since / 500) % 2 === 0)) {
        g.fillStyle = lamp;
        g.fillRect(Math.max(0, Math.min(cursor.x, cols - 4)) * dot, cursor.line.caret * dot, dot * 3.5, cursor.line.size * dot);
      }
    };

    const paint = (next) => {
      colour = next;
      cabinet.style.setProperty('--trim', mix(next, '#241a52', 0.62));
      cabinet.style.setProperty('--trim-dim', mix(next, '#0b0820', 0.78));
      if (art) draw();
    };
    art = make(o.words);
    paint(colour);

    return {
      turns: true,
      paint,
      write(next, { age: at }) {
        said.textContent = next;
        art = make(next);
        again = at !== undefined && !o.calm;
        from = null;
        age = at ?? 1e9;
        draw();
      },
      play(next) {
        age = next;
        if (again) from = null;
        again = false;
        from ??= next;
        draw();
      },
      lasts: () => (again ? Infinity : (from ?? 0) + typed + BLINKS),
    };
  },
};
