// A sticky note: the glued strip at the top holds, the foot curls away.
import { fit, h, mix, on, write } from './shared.mjs';

export default {
  css: `
.pm-sticky-note .pm-body { padding: 3cqw 0 8cqw; }
.pm-sticky-note .pm-note { position: relative; isolation: isolate; width: 78cqw; margin: 0 auto; min-height: 76cqw; display: flex; align-items: center; justify-content: center; padding: 11cqw 7cqw 9cqw; }
.pm-sticky-note .pm-note::before { content: ''; position: absolute; inset: 0; z-index: -1; border-radius: 0 0 14% 3% / 0 0 8% 2%;
  background: var(--pm-fibre), linear-gradient(180deg, var(--glue) 0 13%, var(--paper) 13.6%, var(--paper) 70%, var(--lift)); background-size: 70cqw, auto;
  box-shadow: 0 .4cqw .7cqw rgba(30,22,4,.22), 0 1.6cqw 2.4cqw rgba(30,22,4,.14); }
/* The shadows under the two lifted corners are what make it stand off the screen. */
.pm-sticky-note .pm-curl { position: absolute; z-index: -2; bottom: 2.6cqw; width: 46%; height: 26%; box-shadow: 0 3cqw 3.4cqw rgba(20,14,0,.42); }
.pm-sticky-note .pm-curl:first-child { left: 3.5%; transform: rotate(-4.5deg); }
.pm-sticky-note .pm-curl:last-of-type { right: 3.5%; transform: rotate(5.5deg); }
.pm-sticky-note .pm-text { width: 100%; font-family: "PM Hand", "Bradley Hand", cursive; line-height: 1.02; color: var(--ink); }
.pm-sticky-note .pm-joined { line-height: 1.45; }
`,
  build({ body, o, wide, rand }) {
    const note = h('div', 'pm-note', body);
    note.style.transform = `rotate(${rand.between(-2.6, 2.6).toFixed(2)}deg)`;
    h('i', 'pm-curl', note);
    h('i', 'pm-curl', note);
    const text = h('div', 'pm-text', note);
    const paint = (colour) => {
      note.style.setProperty('--paper', colour);
      note.style.setProperty('--glue', mix(colour, '#000000', 0.05));
      note.style.setProperty('--lift', mix(colour, '#ffffff', 0.3));
      note.style.setProperty('--ink', on(colour) === '#191919' ? '#20243f' : on(colour));
    };
    const set = (next, how = {}) => {
      write(text, next);
      if (!how.same) fit(text, { most: 19, least: 5.4, tall: 64, wide });
    };
    paint(o.colour);
    set(o.words);
    return { write: set, paint };
  },
};
