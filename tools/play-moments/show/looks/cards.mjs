// Cards face down. A light hops between them, and the one it stops on comes forward and turns over.
import { INK, PAPER, clamp, ease, fit, h, mix, plate, smooth, write } from './shared.mjs';

const TALL = 1.4;
const HERO = 50; // the winning card's width, in hundredths of the look's width

export default {
  css: `
.pm-cards .pm-body { padding: 4cqw 0 4cqw; }
.pm-cards .pm-table { position: relative; width: 100cqw; }
.pm-cards .pm-card-back, .pm-cards .pm-face { border-radius: 9% / 6.4%; box-shadow: 0 0 0 1px rgba(25,25,25,.2), 0 1cqw 2cqw rgba(16,10,6,.34); }
.pm-cards .pm-card-back { background: var(--pm-fibre), ${PAPER}; background-size: 60cqw, auto; padding: 7%; }
.pm-cards .pm-card-back > i { display: block; width: 100%; height: 100%; border-radius: 6% / 4.3%; background-color: var(--ground);
  background-image: repeating-linear-gradient(45deg, var(--line) 0 .5cqw, transparent .5cqw 2.6cqw), repeating-linear-gradient(-45deg, var(--line) 0 .5cqw, transparent .5cqw 2.6cqw);
  box-shadow: inset 0 0 0 .6cqw var(--ground), inset 0 0 0 1.1cqw var(--line); }
.pm-cards .pm-small { position: absolute; left: 0; top: 0; }
.pm-cards .pm-small.pm-lifted { filter: brightness(1.12) drop-shadow(0 0 2cqw var(--ground)); z-index: 2; }
.pm-cards .pm-hero { position: absolute; left: 0; top: 0; width: ${HERO}cqw; height: ${HERO * TALL}cqw; z-index: 3; perspective: 200cqw; visibility: hidden; }
.pm-cards .pm-flip { position: relative; width: 100%; height: 100%; transform-style: preserve-3d; }
.pm-cards .pm-flip > * { position: absolute; inset: 0; backface-visibility: hidden; -webkit-backface-visibility: hidden; }
.pm-cards .pm-face { transform: rotateY(180deg); background: var(--pm-fibre), ${PAPER}; background-size: 60cqw, auto; display: flex; align-items: center; justify-content: center; padding: 4cqw; border: 1.4cqw solid var(--ground); }
.pm-cards .pm-face > .pm-text { width: 100%; line-height: 1.1; color: ${INK}; letter-spacing: .011em; }
.pm-cards .pm-face > .pm-joined { line-height: 1.45; }
`,
  build({ el, body, o, wide, rand, px }) {
    const names = o.names.length ? o.names : ['?'];
    const n = names.length;
    const table = h('div', 'pm-table', body);
    const cols = n <= 3 ? n : n <= 8 ? Math.ceil(n / 2) : n <= 15 ? 5 : 6;
    const rows = Math.ceil(n / cols);
    const card = Math.min(27, 88 / cols - 2.4);
    const gap = 2.4;
    const height = Math.max(rows * (card * TALL + gap), HERO * TALL + 4);
    table.style.height = `${height}cqw`;
    const places = names.map((_, i) => {
      const row = Math.floor(i / cols);
      const inRow = Math.min(cols, n - row * cols);
      const left = 50 - (inRow * (card + gap) - gap) / 2;
      return { x: left + (i % cols) * (card + gap), y: (height - rows * (card * TALL + gap) + gap) / 2 + row * (card * TALL + gap), tilt: rand.between(-3, 3) };
    });
    const back = (parent) => h('i', '', h('div', 'pm-card-back', parent));
    const cards = places.map(() => {
      const node = h('div', 'pm-small', table);
      back(node);
      node.firstChild.style.cssText = `width:${card}cqw;height:${card * TALL}cqw`;
      return node;
    });
    const hero = h('div', 'pm-hero', table);
    const flip = h('div', 'pm-flip', hero);
    back(flip);
    const face = h('div', 'pm-face', flip);
    const name = h('div', 'pm-text', face);
    const below = plate(body, o.words, { wide });
    below.node.style.marginTop = '4cqw';
    let spin = null;
    let age = 0;
    let born = null;

    const paint = (colour) => {
      el.style.setProperty('--edge', colour);
      el.style.setProperty('--ground', colour);
      el.style.setProperty('--line', mix(colour, PAPER, 0.42));
    };
    paint(o.colour);

    const place = () => {
      const dealt = born === null ? 1e9 : age - born;
      const since = spin ? (spin.ms ? age - spin.at : 1e9) : -1;
      // The light hops fast at first and ever slower, ending on the winner.
      let lit = -1;
      let reveal = 0;
      if (spin && since >= 0) {
        const hunt = spin.ms * 0.66 || 1;
        if (since < hunt) lit = spin.hops[Math.min(spin.hops.length - 1, Math.floor((1 - (1 - since / hunt) ** 1.9) * spin.hops.length))];
        else {
          lit = spin.won;
          reveal = spin.ms ? clamp((since - hunt - spin.ms * 0.06) / (spin.ms * 0.26)) : 1;
        }
      }
      cards.forEach((node, i) => {
        const { x, y, tilt } = places[i];
        const inn = ease((dealt - i * Math.min(70, 700 / n)) / 420);
        const cx = 50 - card / 2;
        const cy = height / 2 - (card * TALL) / 2;
        const up = lit === i && !reveal ? 1 : 0;
        node.style.transform = `translate(${(cx + (x - cx) * inn).toFixed(3)}cqw, ${(cy + (y - cy) * inn - up * 1.8).toFixed(3)}cqw) rotate(${(tilt * inn).toFixed(2)}deg) scale(${up ? 1.09 : 1})`;
        node.classList.toggle('pm-lifted', !!up);
        node.style.visibility = reveal && i === spin.won ? 'hidden' : 'visible';
        node.style.opacity = reveal && i !== spin.won ? 1 - 0.55 * smooth(reveal) : 1;
      });
      hero.style.visibility = reveal ? 'visible' : 'hidden';
      if (reveal) {
        const from = places[spin.won];
        const go = smooth(reveal);
        const scale = card / HERO + (1 - card / HERO) * go;
        const x = from.x + card / 2 + (50 - from.x - card / 2) * go;
        const y = from.y + (card * TALL) / 2 + (height / 2 - from.y - (card * TALL) / 2) * go;
        hero.style.transform = `translate(${(x - HERO / 2).toFixed(3)}cqw, ${(y - (HERO * TALL) / 2).toFixed(3)}cqw) rotate(${(from.tilt * (1 - go)).toFixed(2)}deg) scale(${scale.toFixed(4)})`;
        flip.style.transform = `rotateY(${(180 * smooth((reveal - 0.25) / 0.75)).toFixed(2)}deg)`;
        if (reveal >= 1) below.win(names[spin.won]);
      }
      el.dataset.angle = `${lit} ${reveal.toFixed(3)}`;
    };
    place();

    return {
      turns: true,
      paint,
      write: (next) => below.ask(next),
      choose(won, ms, at) {
        const hops = [];
        let last = -1;
        for (let i = 0; i < 22; i += 1) {
          let next = rand.whole(0, n - 1);
          if (next === last) next = (next + 1) % n;
          hops.push((last = next));
        }
        hops[hops.length - 1] = won;
        spin = { won, ms, at, hops };
        write(name, names[won]);
        // Sized while the card is its full size, so it reads once it has come forward.
        name.style.fontSize = '';
        fit(name, { most: 15, least: 3.4, tall: HERO * TALL - 14, wide });
        age = at;
        place();
      },
      play(next) {
        born ??= next;
        age = next;
        place();
      },
      lasts: () => Math.max((born ?? 0) + 1200, spin ? spin.at + spin.ms : 0),
    };
  },
};
