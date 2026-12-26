// A front page: masthead, date line, headline, a photograph and columns of small grey print.
import { INK, chance, fit, h, media, readable, rightToLeft, write } from './shared.mjs';

const STOCK = '#EDE6D5';

// Print nobody is meant to read, made of word shapes so it looks like print and says nothing.
function filler(rand, words) {
  const starts = ['b', 'd', 'f', 'l', 'm', 'n', 'p', 'r', 's', 't', 'th', 'w', 'h', 'c', 'st', 'pr', ''];
  const ends = ['a', 'e', 'i', 'o', 'u', 'an', 'er', 'in', 'on', 'al', 'es', 'ou', 'ar', 'is'];
  let text = '';
  let stop = 0;
  for (let i = 0; i < words; i += 1) {
    let word = '';
    for (let part = rand.whole(1, 3); part > 0; part -= 1) word += rand.of(starts) + rand.of(ends);
    if (stop === 0) { word = word[0].toUpperCase() + word.slice(1); stop = rand.whole(7, 16); }
    stop -= 1;
    text += word + (stop === 0 ? '. ' : ' ');
  }
  return text;
}

/** A cheering crowd under two lamps, printed as dots, for a page with no picture of its own. */
function crowd(seed) {
  const [wide, tall] = [360, 240];
  const scene = document.createElement('canvas');
  scene.width = wide;
  scene.height = tall;
  const g = scene.getContext('2d', { willReadFrequently: true });
  const rand = chance(seed, 'crowd');
  g.fillStyle = '#e4e4e4';
  g.fillRect(0, 0, wide, tall);
  for (const x of [wide * 0.22, wide * 0.78]) {
    const beam = g.createRadialGradient(x, -20, 10, x, -20, tall * 1.1);
    beam.addColorStop(0, '#ffffff');
    beam.addColorStop(1, 'rgba(255,255,255,0)');
    g.fillStyle = beam;
    g.fillRect(0, 0, wide, tall);
  }
  for (const [row, shade, size] of [[0.52, 150, 15], [0.68, 100, 20], [0.9, 24, 27]]) {
    g.fillStyle = g.strokeStyle = `rgb(${shade},${shade},${shade})`;
    g.lineCap = 'round';
    for (let x = rand.between(-10, 20); x < wide + 20; x += size * rand.between(2, 2.7)) {
      const y = tall * row + rand.between(-9, 9);
      if (rand() < 0.7) {
        for (const side of [-1, 1]) {
          if (rand() < 0.25) continue;
          g.lineWidth = size * 0.45;
          g.beginPath();
          g.moveTo(x + side * size * 0.8, y + size * 1.4);
          const hand = [x + side * size * rand.between(1, 2.1), y - size * rand.between(0.6, 2.4)];
          g.lineTo(...hand);
          g.stroke();
          g.beginPath();
          g.arc(...hand, size * 0.34, 0, 7);
          g.fill();
        }
      }
      g.beginPath();
      g.arc(x, y, size * 0.72, 0, 7);
      g.fill();
      g.beginPath();
      g.ellipse(x, y + size * 2.3, size * 1.25, size * 1.7, 0, 0, 7);
      g.fill();
    }
  }
  const from = g.getImageData(0, 0, wide, tall).data;
  const print = document.createElement('canvas');
  print.width = wide * 2;
  print.height = tall * 2;
  const p = print.getContext('2d');
  p.fillStyle = INK;
  const step = 7;
  for (let row = 0, y = 0; y < print.height + step; row += 1, y += step * 0.86) {
    for (let x = (row % 2) * (step / 2); x < print.width + step; x += step) {
      const at = (Math.min(tall - 1, Math.floor(y / 2)) * wide + Math.min(wide - 1, Math.floor(x / 2))) * 4;
      const dark = 1 - from[at] / 255;
      p.beginPath();
      p.arc(x, y, Math.sqrt(dark) * step * 0.6, 0, 7);
      p.fill();
    }
  }
  return print.toDataURL();
}

export default {
  css: `
.pm-newspaper .pm-body { padding: 1cqw 3cqw 5cqw; }
.pm-newspaper .pm-sheet { position: relative; padding: 3cqw 3.6cqw 0; color: #1c1a17; background: var(--pm-fibre), ${STOCK}; background-size: 70cqw, auto;
  box-shadow: 0 0 0 1px rgba(40,30,12,.16), 0 2.6cqw 4cqw rgba(20,14,6,.3), 0 .5cqw .8cqw rgba(20,14,6,.2); }
.pm-newspaper .pm-crease { position: absolute; left: 0; right: 0; bottom: 19cqw; height: 6cqw; pointer-events: none; z-index: 3;
  background: linear-gradient(180deg, rgba(60,45,20,0), rgba(60,45,20,.1) 45%, rgba(255,255,255,.55) 52%, rgba(60,45,20,0)); }
.pm-newspaper .pm-masthead { font-family: "PM Masthead", "PM Headline", Georgia, serif; font-size: 10.6cqw; line-height: 1.1; white-space: nowrap; }
.pm-newspaper .pm-dateline { display: flex; justify-content: space-between; gap: 2cqw; margin-top: .6cqw; padding: .9cqw .4cqw; font: italic 2.35cqw/1.2 "PM Fell", Georgia, serif;
  border-top: .7cqw double var(--spot); border-bottom: .25cqw solid #1c1a17; }
.pm-newspaper .pm-headline { padding: 2.6cqw 0 2.4cqw; font-family: "PM Headline", Georgia, "Times New Roman", serif; font-weight: 900; line-height: 1; letter-spacing: -.006em; }
.pm-newspaper .pm-headline.pm-joined { line-height: 1.4; }
.pm-newspaper .pm-under-head { border-top: .25cqw solid #1c1a17; padding-top: 2cqw; display: grid; grid-template-columns: 1fr 2.15fr; gap: 2.6cqw; height: 47cqw; overflow: hidden; text-align: justify; }
.pm-newspaper .pm-column { font: 1.75cqw/1.34 Georgia, "Times New Roman", serif; color: #55504a; overflow: hidden; hyphens: none; word-break: break-all; }
.pm-newspaper .pm-column:first-child { border-right: .2cqw solid rgba(28,26,23,.45); padding-right: 2.4cqw; }
.pm-newspaper .pm-photo { border: .25cqw solid #1c1a17; padding: .5cqw; background: #e6dfce; }
.pm-newspaper .pm-photo .pm-media { width: 100%; height: 30cqw; object-fit: cover; filter: grayscale(1) contrast(1.15) sepia(.12); mix-blend-mode: multiply; }
.pm-newspaper .pm-photo .pm-emoji { font-size: 22cqw; line-height: 30cqw; text-align: center; }
.pm-newspaper .pm-two { display: grid; grid-template-columns: 1fr 1fr; gap: 2.4cqw; margin-top: 1.6cqw; }
.pm-newspaper .pm-two > * { font: 1.75cqw/1.34 Georgia, "Times New Roman", serif; color: #55504a; height: 14cqw; overflow: hidden; word-break: break-all; }
.pm-newspaper .pm-foot { height: 2.6cqw; background: ${STOCK}; position: relative; z-index: 2; }
`,
  build({ body, o, row, rand, wide }) {
    const sheet = h('div', 'pm-sheet', body);
    const paint = (colour) => sheet.style.setProperty('--spot', readable(colour, STOCK));
    paint(o.colour);
    const masthead = h('div', 'pm-masthead', sheet, row.masthead ?? '');
    const dateline = h('div', 'pm-dateline', sheet);
    h('span', '', dateline, `No. ${rand.whole(1200, 9800).toLocaleString('en-US')}`);
    h('span', '', dateline, row.edition ?? '');
    h('span', '', dateline, row.price ?? '');
    const headline = h('div', 'pm-text pm-headline', sheet);
    const lower = h('div', 'pm-under-head', sheet);
    const column = (parent, words) => { const c = h('div', 'pm-column', parent, filler(rand, words)); c.setAttribute('aria-hidden', 'true'); return c; };
    column(lower, 230);
    const side = h('div', '', lower);
    const frame = h('div', 'pm-photo', side);
    const shown = media(frame, o.picture || o.video ? o : { picture: crowd(o.seed) });
    const two = h('div', 'pm-two', side);
    for (let i = 0; i < 2; i += 1) h('div', '', two, filler(rand, 90)).setAttribute('aria-hidden', 'true');
    h('div', 'pm-foot', sheet);
    h('div', 'pm-crease', sheet);

    const set = (next, how = {}) => {
      write(headline, next);
      headline.style.textTransform = next.length <= 44 && !rightToLeft(next) ? 'uppercase' : 'none';
      if (how.same) return;
      fit(headline, { most: 19, least: 5.2, tall: 62, wide });
      // A masthead from a row may be longer than the page is wide.
      masthead.style.fontSize = '';
      if (masthead.scrollWidth > masthead.clientWidth) masthead.style.fontSize = `${(10.6 * masthead.clientWidth) / masthead.scrollWidth}cqw`;
    };
    set(o.words);
    return {
      write: set,
      paint,
      ready: shown?.ready,
      play: (age) => shown?.play(age),
      lasts: () => (shown?.moves ? Infinity : 0),
    };
  },
};
