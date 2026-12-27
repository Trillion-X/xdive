// End credits: lines rise through a dark screen and come to rest.
import { fit, h, readable, write } from './shared.mjs';

const SCREEN = '#08070a';
const SPEED = 27;

export default {
  css: `
.pm-credits .pm-body { padding: 1cqw 2cqw 4.5cqw; }
.pm-credits .pm-screen { position: relative; border-radius: 2cqw; overflow: hidden; background: ${SCREEN}; box-shadow: 0 2.4cqw 4cqw rgba(0,0,0,.4), 0 0 0 1px rgba(255,255,255,.08); }
.pm-credits .pm-screen::after { content: ''; position: absolute; inset: 0; background: var(--pm-grain); opacity: .5; pointer-events: none; }
.pm-credits .pm-window { overflow: hidden; -webkit-mask-image: linear-gradient(transparent, #000 17%, #000 83%, transparent); mask-image: linear-gradient(transparent, #000 17%, #000 83%, transparent); }
.pm-credits .pm-window.pm-still { -webkit-mask-image: none; mask-image: none; }
.pm-credits .pm-roll { padding: 0 7cqw; }
.pm-credits .pm-text { width: 100%; color: #F3EEE3; font-family: "PM Fell", "Iowan Old Style", Georgia, serif; line-height: 1.55; }
.pm-credits .pm-text > div { unicode-bidi: plaintext; text-wrap: balance; }
.pm-credits .pm-text > .pm-first { font-family: "PM Headline", Georgia, serif; font-weight: 900; font-size: 1.45em; line-height: 1.15; margin-bottom: .55em; color: var(--accent); }
.pm-credits .pm-gap { height: .9em; }
`,
  build({ body, o, wide, px }) {
    const panel = h('div', 'pm-screen', body);
    const view = h('div', 'pm-window', panel);
    const roll = h('div', 'pm-roll', view);
    const text = h('div', 'pm-text', roll);
    const paint = (colour) => panel.style.setProperty('--accent', readable(colour, SCREEN));
    paint(o.colour);
    let tall = 0;
    let long = 0;
    let window_ = 0;
    let from = null;

    const set = (next, how = {}) => {
      const lines = next.split('\n');
      write(text, next);
      text.textContent = '';
      lines.forEach((line, i) => h('div', line.trim() ? (i === 0 && lines.length > 1 ? 'pm-first' : '') : 'pm-gap', text, line.trim()));
      if (how.same) return;
      fit(text, { most: lines.length > 1 ? 8.4 : 13, least: 4.8, tall: lines.length > 1 ? 400 : 64, wide });
      tall = text.offsetHeight;
      view.classList.toggle('pm-still', o.calm);
      // Without motion the screen holds all of it at once.
      if (o.calm) {
        view.style.height = `${tall + px(14)}px`;
        roll.style.transform = `translateY(${px(7)}px)`;
        return;
      }
      window_ = Math.min(px(88), Math.max(px(46), tall * 1.25));
      view.style.height = `${window_}px`;
      long = ((window_ + rest()) / px(SPEED)) * 1000;
      at(from === null ? 1e9 : 0);
    };
    // Where the roll stops: all of it in the middle, or its last lines resting low of the middle.
    const rest = () => (tall <= window_ * 0.8 ? -(window_ - tall) / 2 : tall - window_ * 0.72);
    const at = (age) => {
      const share = Math.min(1, Math.max(0, age / long));
      // A steady roll that eases off only at the very end.
      const eased = share < 0.82 ? share / 0.91 : 1 - (1 - share) ** 2 / (0.18 * 0.18 / (1 - 0.82 / 0.91));
      const start = -window_;
      roll.style.transform = `translateY(${-(start + (rest() - start) * eased).toFixed(2)}px)`;
    };
    set(o.words);
    return {
      write: set,
      paint,
      play(age) {
        from ??= age;
        at(age - from);
      },
      lasts: () => (from ?? 0) + long,
    };
  },
};
