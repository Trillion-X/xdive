// A note made of letters cut from different magazines, each on its own scrap.
import { INK, PAPER, chance, contrast, fit, h, joined, letters, mix, readable, rightToLeft } from './shared.mjs';

const FACES = [
  '900 1em "PM Headline", Georgia, serif',
  '600 1em "PM Condensed", "Arial Narrow", sans-serif',
  '400 1em "PM Cal", sans-serif',
  '700 .92em "PM Typed", "Courier New", monospace',
  '400 1.06em "PM Fell", Georgia, serif',
  'italic 900 1em "PM Headline", Georgia, serif',
  '400 1.04em "PM Masthead", serif',
  '900 1em "Arial Black", "Helvetica Neue", sans-serif',
];
const PAPERS = [PAPER, '#EFE6D2', INK, null, '#FFD23F', '#BFD9E8', '#D9D6CE', null, PAPER];

export default {
  typed: '.pm-scrap',
  css: `
.pm-letters .pm-body { padding: 2.5cqw 2cqw 4cqw; }
.pm-letters .pm-text { display: flex; flex-wrap: wrap; justify-content: center; align-items: center; column-gap: .42em; row-gap: .16em; margin: 0 auto; width: 94cqw; line-height: 1.2; }
.pm-letters .pm-word { display: flex; flex-wrap: nowrap; justify-content: center; align-items: center; max-width: 100%; }
.pm-letters .pm-text[style*="anywhere"] .pm-word { flex-wrap: wrap; }
.pm-letters .pm-pair { display: flex; align-items: center; }
.pm-letters .pm-line-end { flex-basis: 100%; height: 0; }
.pm-letters .pm-scrap { position: relative; display: block; filter: drop-shadow(.03em .07em .06em rgba(10,6,2,.42)); margin: 0 -.01em; }
.pm-letters .pm-cut { display: block; min-width: .74em; padding: .06em .13em; text-align: center; white-space: pre; line-height: 1.22; }
`,
  build({ el, body, o, wide }) {
    const said = h('div', 'pm-said', el);
    const text = h('div', 'pm-text', body);
    text.setAttribute('aria-hidden', 'true');
    let colour = o.colour;
    let words = o.words;

    const scrap = (parent, part, index, whole) => {
      // Seeded by its place, so when the words change the letters that stay keep their scraps.
      const rand = chance(o.seed, `scrap ${index}`);
      const holder = h('span', 'pm-scrap', parent);
      const cut = h('span', 'pm-cut', holder, part);
      const paper = PAPERS[rand.whole(0, PAPERS.length - 1)] ?? colour;
      let ink = contrast(INK, paper) > contrast(PAPER, paper) ? INK : PAPER;
      if (paper === PAPER && rand() < 0.45) ink = readable(colour, paper);
      const fibres = paper === INK ? '' : 'var(--pm-fibre), ';
      cut.style.cssText = `font: ${rand.of(FACES)}; line-height: 1.22; color: ${ink}; background: ${fibres}${paper === PAPER || paper === INK ? paper : mix(paper, PAPER, 0.04)}`;
      if (!whole && rand() < 0.3 && /\p{Ll}/u.test(part)) cut.textContent = part.toLocaleUpperCase();
      // Scissors never cut a true rectangle.
      const off = () => rand.between(0, 7).toFixed(1);
      cut.style.clipPath = `polygon(${off()}% ${off()}%, ${rand.between(35, 65).toFixed(0)}% ${off()}%, ${100 - off()}% ${off()}%, ${100 - off() / 2}% ${rand.between(35, 65).toFixed(0)}%, ${100 - off()}% ${100 - off()}%, ${rand.between(35, 65).toFixed(0)}% ${100 - off() / 2}%, ${off()}% ${100 - off()}%, ${off() / 2}% ${rand.between(35, 65).toFixed(0)}%)`;
      holder.style.transform = `translateY(${rand.between(-0.06, 0.06).toFixed(3)}em) rotate(${rand.between(-6.5, 6.5).toFixed(2)}deg)`;
    };

    const set = (next, how = {}) => {
      words = next;
      said.textContent = next;
      text.textContent = '';
      text.dir = rightToLeft(next) ? 'rtl' : 'ltr';
      // Letters of a joined script can't be cut apart, so there each word is one scrap.
      const whole = joined(next);
      let index = 0;
      next.split('\n').forEach((line, i) => {
        if (i) h('span', 'pm-line-end', text);
        for (const token of line.split(/\s+/).filter(Boolean)) {
          const word = h('span', 'pm-word', text);
          for (const part of whole ? [token] : letters(token)) {
            // A closing mark stays beside the letter before it and never starts a line.
            const before = /^[、。，．」』）]$/.test(part) && word.lastElementChild;
            const home = before ? h('span', 'pm-pair', word) : word;
            if (before) home.prepend(before);
            scrap(home, part, (index += 1), whole);
          }
          index += 1;
        }
      });
      if (!how.same) fit(text, { most: 17, least: 5, tall: 78, wide });
      else text.style.fontSize = text.style.fontSize || '8cqw';
    };
    set(words);
    return { write: set, paint: (next) => { colour = next; set(words); } };
  },
};
