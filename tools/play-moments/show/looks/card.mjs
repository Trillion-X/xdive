// A thick paper card with a painted edge, holding a picture, a video or words.
import { INK, PAPER, fit, h, media, write } from './shared.mjs';

export default {
  css: `
.pm-card .pm-body { padding: 2cqw 3cqw 5cqw; }
.pm-card .pm-stock { border-radius: 4.2cqw; background: var(--pm-fibre), ${PAPER}; background-size: 60cqw, auto; padding: 2.4cqw;
  box-shadow: 0 0 0 1px rgba(25,25,25,.12), inset 0 .35cqw 0 #fff, 0 1.5cqw 0 var(--edge), 0 1.5cqw 0 1px rgba(25,25,25,.16),
  0 3.4cqw 5cqw rgba(20,14,8,.26), 0 1.6cqw 1.6cqw rgba(20,14,8,.14); }
.pm-card .pm-window { border-radius: 1.8cqw; overflow: hidden; background: #ECE7DC; }
.pm-card .pm-window > .pm-media { width: 100%; height: auto; }
.pm-card .pm-window > .pm-emoji { font-size: 42cqw; line-height: 1.35; }
.pm-card .pm-text { margin: 0 auto; width: 80cqw; line-height: 1.1; letter-spacing: .011em; color: ${INK}; }
.pm-card .pm-joined { line-height: 1.45; }
.pm-card .pm-pad { padding: 7cqw 0; }
.pm-card .pm-window + .pm-pad { padding: 3.2cqw 0 1.4cqw; }
`,
  build({ body, o, wide }) {
    const stock = h('div', 'pm-stock', body);
    const paint = (colour) => stock.style.setProperty('--edge', colour);
    paint(o.colour);
    let shown = null;
    if (o.picture || o.video) shown = media(h('div', 'pm-window', stock), o);
    const pad = h('div', 'pm-pad', stock);
    const text = h('div', 'pm-text', pad);
    const set = (next, how = {}) => {
      pad.hidden = !next;
      pad.style.display = next ? '' : 'none';
      write(text, next);
      if (how.same || !next) return;
      fit(text, shown ? { most: 8.5, least: 4.2, tall: 30, wide } : { most: 17, least: 4.8, tall: 58, wide });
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
