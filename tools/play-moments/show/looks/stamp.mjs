// A rubber stamp pressed onto a slip of paper: the ink took unevenly.
import { fit, h, readable, rightToLeft, write } from './shared.mjs';

const SLIP = '#F7F3E8';

export default {
  css: `
.pm-stamp .pm-body { padding: 4cqw 2cqw 7cqw; }
.pm-stamp .pm-slip { width: 92cqw; margin: 0 auto; padding: 7cqw 5cqw; background: var(--pm-fibre), ${SLIP}; background-size: 70cqw, auto;
  box-shadow: 0 0 0 1px rgba(40,30,12,.14), 0 2.2cqw 3.4cqw rgba(20,14,6,.28), 0 .4cqw .7cqw rgba(20,14,6,.2); }
.pm-stamp .pm-press { color: var(--ink); border: 1.8cqw solid var(--ink); border-radius: 3.4cqw; padding: 1.2cqw; mix-blend-mode: multiply;
  -webkit-mask-image: linear-gradient(rgba(0,0,0,.66), rgba(0,0,0,.66)), var(--pm-speckle); mask-image: linear-gradient(rgba(0,0,0,.66), rgba(0,0,0,.66)), var(--pm-speckle);
  -webkit-mask-size: 100% 100%, 90cqw; mask-size: 100% 100%, 90cqw; }
.pm-stamp .pm-inner { border: .55cqw solid var(--ink); border-radius: 1.8cqw; padding: 3.4cqw 3cqw; }
.pm-stamp .pm-text { width: 100%; font-family: "PM Condensed", "Arial Narrow", sans-serif; font-weight: 600; line-height: 1.06; letter-spacing: .035em; }
.pm-stamp .pm-caps { text-transform: uppercase; }
.pm-stamp .pm-joined { line-height: 1.45; }
`,
  build({ body, o, wide, rand }) {
    const slip = h('div', 'pm-slip', body);
    slip.style.transform = `rotate(${rand.between(-1.5, 1.5).toFixed(2)}deg)`;
    const press = h('div', 'pm-press', slip);
    // Nobody stamps quite level.
    press.style.transform = `rotate(${(rand.between(3, 7) * (rand() < 0.5 ? -1 : 1)).toFixed(2)}deg)`;
    press.style.webkitMaskPosition = press.style.maskPosition = `0 0, ${rand.whole(0, 300)}px ${rand.whole(0, 300)}px`;
    const text = h('div', 'pm-text', h('div', 'pm-inner', press));
    const paint = (colour) => slip.style.setProperty('--ink', readable(colour, SLIP, 5));
    const set = (next, how = {}) => {
      write(text, next);
      text.classList.toggle('pm-caps', next.length <= 90 && !rightToLeft(next));
      if (!how.same) fit(text, { most: 19, least: 4.6, tall: 58, wide });
    };
    paint(o.colour);
    set(o.words);
    return { write: set, paint };
  },
};
