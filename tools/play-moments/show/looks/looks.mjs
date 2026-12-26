// How words, cards and choices look. Each look is one file, named by its row in looks.json.
//
//   const looks = await openLooks({ looks, fonts });
//   const one = looks.make(name, { words, colour, wide, seed, picture, video, names, calm });  // one.el goes on the page
//   one.change({ words, colour });     // numbers roll, letters change
//   one.play(age);                     // what moves inside, by its age in ms. Call it until age passes one.lasts
//   one.choose(won, ms);               // kind `pick` only. `won` is a place in `names`
//   one.typed(share);                  // letter by letter, 1 is all of them. false: this look draws its words, so wipe it
//                                      // A file says `typed: true` when it types by itself, or which elements its letters are.
//
// One element is `wide` points across (never less than its row's `least`) and as tall as its words make it.
// `play` of a pick also gives `{ ticks }`, how many pegs or stops have gone by, for a host that wants to tap.
import { chance, counting, h, joined, letters, measured, textures } from './shared.mjs';

const ROLL = 700;

// file: [family, weight]
const FONTS = {
  'cal-sans': ['PM Cal', '400 700'],
  'playfair-black': ['PM Headline', '400 900'],
  fraktur: ['PM Masthead', '400 700'],
  oswald: ['PM Condensed', '400 700'],
  'courier-prime': ['PM Typed', '400 700'],
  arcade: ['PM Arcade', '400 700'],
  caveat: ['PM Hand', '400 700'],
  'tilt-neon': ['PM Tube', '400 700'],
  fell: ['PM Fell', '400 700'],
};

const SHARED = `
:where(.pm-look) { position: relative; display: block; }
.pm-look { container-type: inline-size; text-align: center; line-height: 1.2; user-select: none; -webkit-user-select: none;
  cursor: default; font-family: "PM Cal", system-ui, "Apple Color Emoji", "Segoe UI Emoji", "Noto Color Emoji", sans-serif;
  color: #191919; font-style: normal; font-weight: 400; letter-spacing: normal; text-transform: none; white-space: normal;
  -webkit-font-smoothing: antialiased; }
.pm-look *, .pm-look *::before, .pm-look *::after { box-sizing: border-box; margin: 0; padding: 0; }
.pm-look svg { display: block; overflow: visible; }
.pm-look .pm-text { display: block; white-space: pre-line; text-wrap: balance; unicode-bidi: isolate; font-kerning: normal; }
.pm-look .pm-joined { letter-spacing: 0 !important; text-transform: none !important; line-height: 1.45; }
.pm-look [lang="ja"] { word-break: auto-phrase; line-break: strict; }
.pm-look .pm-body { isolation: isolate; }
.pm-look .pm-under { position: absolute; left: 0; top: 0; z-index: -1; pointer-events: none; }
.pm-look .pm-media { display: block; }
.pm-look .pm-plate { position: relative; z-index: 2; margin: -2cqw auto 0; width: 84cqw; min-height: 17cqw; display: flex; align-items: center; justify-content: center; padding: 2.6cqw 4cqw; border-radius: 3cqw;
  background: var(--pm-fibre), #FFFDF8; background-size: 60cqw, auto; box-shadow: 0 0 0 1px rgba(25,25,25,.14), 0 1cqw 0 var(--edge), 0 2.4cqw 4cqw rgba(20,14,8,.3); }
.pm-look .pm-plate .pm-text { width: 100%; line-height: 1.12; letter-spacing: .011em; color: #191919; }
.pm-look .pm-plate .pm-joined { line-height: 1.45; }
.pm-look .pm-plate[hidden] { display: none; }
.pm-look .pm-said { position: absolute; width: 1px; height: 1px; overflow: hidden; clip-path: inset(50%); }
`;

export async function openLooks({ looks, fonts = new URL('./fonts/', import.meta.url) } = {}) {
  const rows = looks.rows ?? looks;
  const where = new URL(String(fonts).replace(/\/?$/, '/'), document.baseURI);
  const [, ...modules] = await Promise.all([
    Promise.all(Object.entries(FONTS).map(async ([file, [family, weight]]) => {
      const face = new FontFace(family, `url("${new URL(`${file}.woff2`, where)}")`, { weight });
      document.fonts.add(face);
      // A font that will not load leaves the system's own, which still reads.
      await face.load().catch(() => {});
    })),
    // A row whose file is missing or broken shows its words plainly, and the others are not held up.
    ...[...new Set(Object.values(rows).map((row) => row.file))].map(async (file) => [file, await import(new URL(file, import.meta.url)).then((m) => m.default, () => null)]),
  ]);
  const files = new Map(modules.filter(([, look]) => look));
  const paint = textures();
  document.querySelector('style[data-pm-looks]')?.remove();
  const style = h('style', '', document.head, [
    `:root { --pm-fibre: url(${paint.fibre}); --pm-speckle: url(${paint.speckle}); --pm-grain: url(${paint.grain}); --pm-smears: url(${paint.smears}); }`,
    SHARED,
    ...[...files.values()].map((file) => file.css),
  ].join('\n'));
  style.dataset.pmLooks = '';

  function make(name, given = {}) {
    let row = rows[name];
    if (!row || !files.has(row.file)) {
      // A name nobody knows still does its job: a choice still chooses, a card still holds its picture.
      const kind = row?.kind ?? (given.names?.length ? 'pick' : given.picture || given.video ? 'card' : 'words');
      const other = Object.values(rows).find((one) => one.kind === kind && files.has(one.file));
      row = { ...other, colour: row?.colour ?? other.colour };
    }
    const o = { words: '', wide: 420, seed: 1, names: [], calm: false, ...given };
    o.words = String(o.words ?? '');
    o.names = (o.names ?? []).map(String);
    o.colour = o.colour || row.colour;
    o.wide = Math.max(o.wide, row.least ?? 0);

    const el = h('div', `pm-look pm-${row.file.replace(/\..*/, '')}`);
    el.style.width = `${o.wide}px`;
    const body = h('div', 'pm-body', el);
    const look = files.get(row.file);
    const rand = chance(o.seed, row.file);
    let words = o.words;
    let age;
    let roll = null;
    let typing = null;
    const inside = measured(el, () => look.build({ el, body, o, row, rand, wide: o.wide, px: (share) => (share * o.wide) / 100 }));
    const ready = inside.ready ?? Promise.resolve();

    const put = (next, how) => measured(el, () => inside.write?.(next, how));
    return {
      el,
      ready,
      /** The age in ms after which `play` changes nothing, so the stage may rest. */
      get lasts() { return o.calm ? 0 : roll && roll.at === null ? Infinity : Math.max(inside.lasts?.() ?? 0, roll ? roll.at + ROLL : 0); },
      change(next = {}) {
        if (next.colour && next.colour !== o.colour) {
          o.colour = next.colour;
          measured(el, () => inside.paint?.(o.colour));
        }
        if (next.words === undefined || String(next.words) === words) return;
        const from = words;
        words = String(next.words);
        typing = null;
        const count = !o.calm && age !== undefined && !inside.turns ? counting(from, words) : null;
        roll = count ? { at: null, count } : null;
        put(words, { from, age, same: false });
      },
      play(now) {
        // Without motion a look is whole from the start, and stays as it is.
        if (o.calm) return undefined;
        age = now;
        if (roll) {
          roll.at ??= now;
          const share = (now - roll.at) / ROLL;
          put(roll.count(share), { age: now, same: share < 1 });
          if (share >= 1) roll = null;
        }
        return inside.play?.(now);
      },
      typed(share) {
        if (look.typed === true) return true;
        if (!typing) {
          if (share >= 1) return false;
          // What isn't typed yet keeps its room, so no line ever jumps.
          const pieces = look.typed ? [...el.querySelectorAll(look.typed)] : [];
          const nodes = el.querySelectorAll('.pm-text');
          if (pieces.length) typing = { all: pieces.length, show: (many) => pieces.forEach((piece, at) => { piece.style.visibility = at < many ? '' : 'hidden'; }) };
          else if (nodes.length !== 1 || nodes[0].children.length || !nodes[0].textContent) return false;
          else {
            const all = nodes[0].textContent;
            const parts = joined(all) ? all.split(/(?<=\s)/) : letters(all);
            typing = {
              all: parts.length,
              show(many) {
                const here = parts.slice(0, many).join('');
                nodes[0].textContent = here;
                if (many < parts.length) h('span', '', nodes[0], all.slice(here.length)).style.visibility = 'hidden';
              },
            };
          }
        }
        const many = share >= 1 ? typing.all : Math.floor(share * typing.all);
        if (many !== typing.many) typing.show(many);
        typing.many = many;
        if (share >= 1) typing = null;
        return true;
      },
      choose(won, ms) {
        const place = typeof won === 'number' ? won : o.names.indexOf(String(won));
        measured(el, () => inside.choose?.(Math.max(0, Math.min(o.names.length - 1, place)), o.calm ? 0 : ms, age ?? 0));
      },
    };
  }

  return { make, rows, has: (name) => name in rows };
}
