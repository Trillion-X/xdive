// An instant photo that comes out dark and develops, with the words written under it by hand.
import { INK, clamp, fit, h, media, mix, on, smooth, write } from './shared.mjs';

const DEVELOP = 2600;

export default {
  css: `
.pm-polaroid .pm-body { padding: 2cqw 0 6cqw; }
.pm-polaroid .pm-frame { width: 84cqw; margin: 0 auto; padding: 4.4cqw 4.4cqw 0; border-radius: 1cqw; background: var(--pm-fibre), #FBF9F2; background-size: 70cqw, auto;
  box-shadow: inset 0 .25cqw 0 #fff, 0 0 0 1px rgba(30,22,10,.16), 0 2.8cqw 4.4cqw rgba(20,14,6,.32), 0 .5cqw .9cqw rgba(20,14,6,.22); }
.pm-polaroid .pm-photo { position: relative; height: 75.2cqw; overflow: hidden; background: #171412; display: flex; align-items: center; justify-content: center; }
.pm-polaroid .pm-photo .pm-media { width: 100%; height: 100%; object-fit: cover; }
.pm-polaroid .pm-photo .pm-emoji { display: flex; align-items: center; justify-content: center; font-size: 46cqw; background: var(--ground); }
.pm-polaroid .pm-ground { position: absolute; inset: 0; display: flex; align-items: center; justify-content: center; padding: 5cqw; background: var(--ground); }
.pm-polaroid .pm-photo::after { content: ''; position: absolute; inset: 0; box-shadow: inset 0 .5cqw 1.4cqw rgba(0,0,0,.5); background: linear-gradient(128deg, rgba(255,255,255,.2), rgba(255,255,255,0) 34%, rgba(255,255,255,0) 72%, rgba(255,255,255,.09)); }
.pm-polaroid .pm-veil { position: absolute; inset: 0; background: #241a16; pointer-events: none; }
.pm-polaroid .pm-caption { min-height: 21cqw; display: flex; align-items: center; justify-content: center; padding: 1.5cqw 0 2.5cqw; }
.pm-polaroid .pm-text { width: 100%; font-family: "PM Hand", "Bradley Hand", cursive; line-height: 1.04; color: ${INK}; }
.pm-polaroid .pm-joined { line-height: 1.45; }
`,
  build({ body, o, wide, rand }) {
    const frame = h('div', 'pm-frame', body);
    frame.style.transform = `rotate(${rand.between(-1.6, 1.6).toFixed(2)}deg)`;
    const photo = h('div', 'pm-photo', frame);
    const shown = o.picture || o.video ? media(photo, o) : null;
    // With no picture, the words are the picture.
    const ground = shown ? null : h('div', 'pm-ground', photo);
    const veil = h('div', 'pm-veil', photo);
    const caption = h('div', 'pm-caption', frame);
    const text = h('div', 'pm-text', ground ?? caption);

    const paint = (colour) => {
      frame.style.setProperty('--ground', `radial-gradient(90% 80% at 42% 34%, ${mix(colour, '#ffffff', 0.2)}, ${colour} 46%, ${mix(colour, '#140b08', 0.55)})`);
      if (ground) text.style.color = on(colour);
    };
    const set = (next, how = {}) => {
      write(text, next);
      if (how.same) return;
      fit(text, ground ? { most: 21, least: 4.8, tall: 66, wide } : { most: 11, least: 4.6, tall: 26, wide });
    };
    paint(o.colour);
    set(o.words);
    let from = null;
    const develop = (since) => {
      const share = smooth(clamp((since - 250) / (DEVELOP - 250)));
      veil.style.opacity = (1 - share).toFixed(3);
      const media_ = shown?.node ?? ground;
      media_.style.filter = share < 1 ? `saturate(${(0.15 + 0.85 * share).toFixed(3)}) contrast(${(0.6 + 0.4 * share).toFixed(3)}) sepia(${(0.7 * (1 - share)).toFixed(3)})` : '';
    };
    if (o.calm) develop(1e9);
    else veil.style.opacity = 0;
    return {
      write: set,
      paint,
      ready: shown?.ready,
      play(age) {
        from ??= age;
        shown?.play(age);
        develop(age - from);
      },
      lasts: () => (shown?.moves ? Infinity : (from ?? 0) + DEVELOP),
    };
  },
};
