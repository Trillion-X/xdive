// A postcard: the view on the front, then it turns over to the handwriting, the stamp and the postmark.
import { INK, canvasFor, chance, clamp, fit, h, media, mix, readable, smooth, svg, write } from './shared.mjs';

const STOCK = '#F8F2E2';
const TURN = [1100, 2000];

/** A painted view of hills and water in the card's colour, different for every seed. */
export function view(colour, seed) {
  const [wide, tall] = [600, 400];
  const sheet = document.createElement('canvas');
  sheet.width = wide;
  sheet.height = tall;
  const g = sheet.getContext('2d');
  const rand = chance(seed, 'view');
  const sky = g.createLinearGradient(0, 0, 0, tall * 0.62);
  sky.addColorStop(0, mix(colour, '#12306b', 0.35));
  sky.addColorStop(0.62, mix(colour, '#ffd9a8', 0.7));
  sky.addColorStop(1, '#ffedc4');
  g.fillStyle = sky;
  g.fillRect(0, 0, wide, tall);
  const sun = rand.between(wide * 0.2, wide * 0.8);
  g.fillStyle = '#fff6d0';
  g.beginPath();
  g.arc(sun, tall * 0.4, 52, 0, 7);
  g.fill();
  g.fillStyle = 'rgba(255,255,255,.75)';
  for (let i = 0; i < 4; i += 1) {
    const x = rand() * wide;
    const y = rand.between(30, 150);
    for (let puff = 0; puff < 6; puff += 1) {
      g.beginPath();
      g.ellipse(x + puff * 17, y + rand.between(-6, 6), rand.between(16, 34), rand.between(9, 17), 0, 0, 7);
      g.fill();
    }
  }
  const ridge = (base, height, shade) => {
    g.fillStyle = shade;
    g.beginPath();
    g.moveTo(0, tall);
    const a = rand.between(0, 7);
    const b = rand.between(0, 7);
    for (let x = 0; x <= wide; x += 8) g.lineTo(x, base - height * (Math.sin(x / 130 + a) * 0.65 + Math.sin(x / 47 + b) * 0.2 + 0.5));
    g.lineTo(wide, tall);
    g.fill();
  };
  ridge(tall * 0.64, 90, mix(colour, '#e9d2c0', 0.45));
  ridge(tall * 0.68, 62, mix(colour, '#20413a', 0.45));
  const sea = g.createLinearGradient(0, tall * 0.66, 0, tall);
  sea.addColorStop(0, mix(colour, '#ffffff', 0.35));
  sea.addColorStop(1, mix(colour, '#08203a', 0.5));
  g.fillStyle = sea;
  g.fillRect(0, tall * 0.68, wide, tall);
  g.fillStyle = 'rgba(255,246,208,.85)';
  for (let y = tall * 0.7; y < tall; y += 9) {
    const spread = (y - tall * 0.66) * 0.7;
    for (let i = 0; i < 5; i += 1) g.fillRect(sun + rand.between(-spread, spread), y + rand.between(-3, 3), rand.between(8, 30), 2.4);
  }
  g.fillStyle = mix(colour, '#0d2018', 0.78);
  g.beginPath();
  g.moveTo(0, tall * 0.8);
  g.bezierCurveTo(wide * 0.14, tall * 0.76, wide * 0.26, tall * 0.9, wide * 0.4, tall);
  g.lineTo(0, tall);
  g.fill();
  return sheet.toDataURL();
}

export default {
  css: `
.pm-postcard .pm-body { padding: 3cqw 2cqw 6cqw; perspective: 220cqw; }
.pm-postcard .pm-turn { position: relative; width: 96cqw; transform-style: preserve-3d; }
.pm-postcard .pm-face { position: absolute; inset: 0; border-radius: 1.4cqw; backface-visibility: hidden; -webkit-backface-visibility: hidden; background: var(--pm-fibre), ${STOCK}; background-size: 70cqw, auto;
  box-shadow: 0 0 0 1px rgba(40,30,12,.18), 0 2.4cqw 3.6cqw rgba(20,14,6,.3), 0 .4cqw .7cqw rgba(20,14,6,.2); }
.pm-postcard .pm-front { padding: 3cqw; }
.pm-postcard .pm-front .pm-media { width: 100%; height: 100%; object-fit: cover; }
.pm-postcard .pm-front .pm-emoji { display: flex; align-items: center; justify-content: center; font-size: 36cqw; }
.pm-postcard .pm-rear { transform: rotateY(180deg); }
.pm-postcard .pm-message { position: absolute; left: 4cqw; top: 4cqw; bottom: 4cqw; width: 54cqw; display: flex; align-items: center; justify-content: center; }
.pm-postcard .pm-message > .pm-text { width: 100%; font-family: "PM Hand", "Bradley Hand", cursive; line-height: 1.08; color: #1f2a5c; }
.pm-postcard .pm-message > .pm-joined { line-height: 1.5; }
.pm-postcard .pm-middle { position: absolute; left: 61cqw; top: 6cqw; bottom: 6cqw; width: .3cqw; background: rgba(60,48,26,.4); }
.pm-postcard .pm-line { position: absolute; left: 65cqw; right: 5cqw; height: .25cqw; background: rgba(60,48,26,.4); }
.pm-postcard .pm-stamp { position: absolute; right: 4cqw; top: 4cqw; transform: rotate(2.5deg); }
.pm-postcard .pm-mark { position: absolute; left: 60cqw; top: 2.5cqw; transform: rotate(-11deg); opacity: .78; mix-blend-mode: multiply; }
.pm-postcard .pm-mark text { font: 700 4.4px "PM Typed", "Courier New", monospace; letter-spacing: .5px; }
`,
  build({ body, o, row, rand, wide, px }) {
    const turn = h('div', 'pm-turn', body);
    const front = h('div', 'pm-face pm-front', turn);
    const rear = h('div', 'pm-face pm-rear', turn);
    const scene = view(o.colour, o.seed);
    const shown = media(front, o.picture || o.video ? o : { picture: scene });

    const message = h('div', 'pm-message', rear);
    const text = h('div', 'pm-text', message);
    h('div', 'pm-middle', rear);
    const lines = [0, 1, 2].map(() => h('div', 'pm-line', rear));

    const stamp = canvasFor(rear, 'pm-stamp', px(19), px(23));
    stamp.setAttribute('viewBox', '0 0 38 46');
    svg('rect', { width: 38, height: 46, fill: '#fffdf6' }, stamp);
    svg('image', { href: scene, x: 3.5, y: 3.5, width: 31, height: 39, preserveAspectRatio: 'xMidYMid slice' }, stamp);
    for (let x = 1.4; x < 38; x += 3.9) for (const y of [0, 46]) svg('circle', { cx: x, cy: y, r: 1.35, fill: STOCK }, stamp);
    for (let y = 1.5; y < 46; y += 3.9) for (const x of [0, 38]) svg('circle', { cx: x, cy: y, r: 1.35, fill: STOCK }, stamp);

    // The postmark: two rings, the post office round them, and the waves that cancel the stamp.
    const mark = canvasFor(rear, 'pm-mark', px(34), px(20));
    mark.setAttribute('viewBox', '0 0 68 40');
    const inkOfMark = '#2b2622';
    for (const r of [17, 11]) svg('circle', { cx: 19, cy: 20, r, fill: 'none', stroke: inkOfMark, 'stroke-width': 0.9 }, mark);
    const id = `pm-post-${o.seed}-${rand.whole(1, 1e9)}`;
    svg('path', { id, d: 'M19 20 m0 -12.2 a12.2 12.2 0 1 1 -0.01 0', fill: 'none' }, svg('defs', {}, mark));
    const round = svg('textPath', { href: `#${id}` }, svg('text', { fill: inkOfMark }, mark));
    round.textContent = `${row.post ?? ''} · ${row.post ?? ''} ·`;
    round.setAttribute('textLength', '75');
    for (let i = 0; i < 5; i += 1) {
      svg('path', { d: `M34 ${10 + i * 5} q4 -3 8 0 t8 0 t8 0 t8 0`, fill: 'none', stroke: inkOfMark, 'stroke-width': 0.9 }, mark);
    }

    let colour = o.colour;
    let from = null;
    let tall = 0;
    const set = (next, how = {}) => {
      write(text, next);
      text.style.color = readable(mix(colour, INK, 0.55), STOCK, 7);
      if (how.same) return;
      turn.style.height = '66cqw';
      fit(text, { most: 14, least: 4.6, tall: 58, wide });
      // A very long message makes a taller card.
      tall = Math.max(66, (text.offsetHeight / wide) * 100 + 9);
      turn.style.height = `${tall}cqw`;
      lines.forEach((line, i) => { line.style.top = `${tall - 26 + i * 8}cqw`; });
    };
    set(o.words);
    const place = (age) => {
      const since = o.calm ? 1e9 : age - (from ?? age); // calm places it once, turned over
      const share = smooth(clamp((since - TURN[0]) / (TURN[1] - TURN[0])));
      const lift = Math.sin(share * Math.PI);
      turn.style.transform = `translateY(${(-lift * 3).toFixed(3)}cqw) rotateY(${(share * 180).toFixed(2)}deg) scale(${(1 + lift * 0.04).toFixed(4)})`;
      // WebKit can paint the face that is turned away, mirrored, over the other one. So it is not there at all.
      front.style.visibility = share < 0.5 ? '' : 'hidden';
      rear.style.visibility = share < 0.5 ? 'hidden' : '';
      // WebKit shows the back of a face through, mirrored, so only the side that faces out is there at all.
      front.style.visibility = share < 0.5 ? '' : 'hidden';
      rear.style.visibility = share < 0.5 ? 'hidden' : '';
    };
    place(o.calm ? 1e9 : 0);
    return {
      write: set,
      paint: (next) => { colour = next; set(text.textContent, { same: true }); },
      ready: shown?.ready,
      play(age) {
        from ??= age;
        shown?.play(age);
        place(age);
      },
      lasts: () => (shown?.moves ? Infinity : (from ?? 0) + TURN[1]),
    };
  },
};
