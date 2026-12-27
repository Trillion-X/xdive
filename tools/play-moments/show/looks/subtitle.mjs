// A line of film subtitles: pale letters with a dark edge, readable over any picture.
import { INK, fit, h, readable, write } from './shared.mjs';
import { ring } from './plain.mjs';

export default {
  css: `
.pm-subtitle .pm-body { padding: 1.5cqw 1cqw 2.5cqw; filter: drop-shadow(0 .4cqw .9cqw rgba(0,0,0,.65)); }
.pm-subtitle .pm-text { margin: 0 auto; width: 96cqw; line-height: 1.24; letter-spacing: .014em; }
.pm-subtitle .pm-joined { line-height: 1.55; }
`,
  build({ body, o, wide }) {
    const text = h('div', 'pm-text', body);
    text.style.textShadow = ring(INK, 0.085);
    const paint = (colour) => { text.style.color = readable(colour, INK, 7); };
    const set = (next, how = {}) => {
      write(text, next);
      if (!how.same) fit(text, { most: 7.6, least: 4.2, tall: 38, wide });
    };
    paint(o.colour);
    set(o.words);
    return { write: set, paint };
  },
};
