// Moments from and to friends, for a page in a browser: the card that asks, the moment over the picture, who sent it, stop,
// and sending one back. Every rule is in the core (`do-work/rust/src/friends.rs`); this only shows and passes on.
//
//   const friends = await openFriends({ root, tell, say, keep });
//   friends.people([{ id, name, key, may }], maySend);   whoever is in the room, from connections the page checked
//   friends.hear(id, message);                           a message of the type `moment`, and whose connection brought it
//
// `tell(id, message)` sends one, `say(words)` shows one line, `keep` is where the yeses stay: `{ read(), write(kept) }`.
import { openStage, pagePieces } from './stage.mjs';
import { openSound } from './sound-in-a-page.mjs';
import { openCore } from '../do-work/moments.mjs';

const LOOK = `
.mf { position: fixed; inset: 0; z-index: 85; pointer-events: none; font-family: var(--font-sans, system-ui, sans-serif); color: var(--text-primary, #191919); }
.mf-stage { position: absolute; inset: 0; overflow: hidden; }
.mf-panels { position: absolute; top: calc(60px + env(safe-area-inset-top, 0px)); right: calc(12px + env(safe-area-inset-right, 0px)); width: min(360px, calc(100% - 24px)); display: grid; gap: 8px; justify-items: end; }
.mf-panel { box-sizing: border-box; pointer-events: auto; background: var(--surface-panel, #fffdf8); border-radius: 20px;
  box-shadow: var(--shadow-floating, 0 16px 48px rgba(0,0,0,.24)); backdrop-filter: blur(24px) saturate(160%); -webkit-backdrop-filter: blur(24px) saturate(160%);
  animation: mf-come 200ms cubic-bezier(.23,1,.32,1); }
.mf-panel[data-is=card] { width: 100%; padding: 16px; }
.mf-panel:not([data-is=card]) { padding: 8px; display: flex; flex-wrap: wrap; align-items: center; gap: 4px 8px; }
.mf-who { display: grid; grid-template-columns: 44px 1fr; gap: 0 12px; align-items: center; }
.mf-face { width: 44px; height: 44px; border-radius: 50%; display: grid; place-items: center; font-size: 18px; font-weight: 700; color: #fff; }
.mf-panel:not([data-is=card]) .mf-face { width: 32px; height: 32px; font-size: 14px; }
.mf p { margin: 0; text-wrap: pretty; overflow-wrap: anywhere; }
.mf-name { font-size: 14px; font-weight: 600; }
.mf-words { font-size: 16px; line-height: 1.4; grid-column: 2; }
.mf-covers { margin: 12px 0 0 56px; padding: 0; list-style: none; font-size: 13px; line-height: 1.4; color: var(--text-secondary, #55524c); }
.mf-choices { display: flex; flex-wrap: wrap; gap: 8px; margin-top: 16px; }
.mf button { font: 600 14px/1 var(--font-sans, system-ui, sans-serif); min-height: 44px; padding: 0 16px; border: 0; border-radius: 12px; cursor: pointer; color: var(--text-primary, #191919);
  background: var(--surface-elevated, #efeae0); touch-action: manipulation; -webkit-tap-highlight-color: transparent; transition: transform 120ms cubic-bezier(.23,1,.32,1), opacity 120ms; }
.mf button:hover { opacity: .86; }
.mf button:active { transform: scale(.97); }
.mf button:focus-visible { outline: 2px solid var(--accent-primary, #ff1d1d); outline-offset: 2px; }
.mf .mf-main { flex: 1 1 96px; font-size: 19px; font-weight: 700; background: var(--accent-primary, #ff1d1d); color: var(--button-primary-text, #fff); }
.mf .mf-no { flex: 1 1 96px; }
.mf .mf-more { flex: 1 1 auto; }
.mf .mf-quiet { background: transparent; font-weight: 500; font-size: 13px; padding: 0 12px; }
.mf-pick { display: grid; grid-template-columns: repeat(4, 1fr); gap: 12px 8px; margin-top: 16px; }
.mf .mf-pick button { display: grid; justify-items: center; gap: 4px; padding: 4px 0; background: transparent; font-weight: 500; font-size: 12px; line-height: 1.25; min-width: 0; }
.mf-pick img { width: 60px; height: 60px; border-radius: 50%; object-fit: cover; box-shadow: var(--shadow-card, 0 4px 16px rgba(0,0,0,.18)); }
@keyframes mf-come { from { opacity: 0; transform: translateY(-8px) scale(.98); } }
@media (prefers-reduced-motion: reduce) { .mf-panel { animation: none; } .mf button { transition: none; } }`;

/** The same person always has the same color. White reads well on each. */
const INKS = ['#B3261E', '#7C3AED', '#1D5FD1', '#0B7A5B', '#A3480F', '#A21C6B'];

/** The picture that stands for a moment: its own, or the one its row names. An emoji's file is named by its code points. */
function stillOf(id, row) {
  const [kind, name] = row.still?.split(/:(.*)/s) ?? ['moment', id];
  const file = /^[ -~]+$/.test(name) ? name : [...name].map((letter) => letter.codePointAt(0).toString(16)).join('-');
  return new URL(`../built-stored-bytes/stills/${kind}/${file}.webp`, import.meta.url).href;
}

export async function openFriends({ root, tell, say = () => {}, keep = { read: () => null, write: () => {} }, data }) {
  const page = root.ownerDocument;
  const view = page.defaultView;
  data ??= await (await fetch(new URL('../built-stored-bytes/data.json', import.meta.url))).json();
  const core = await openCore({ data });
  const { friends } = core.friends('open', { kept: keep.read() });
  const words = (id, known = {}) => (data.sending[id]?.words ?? '').replace(/\{(\w+)\}/g, (_, name) => known[name] ?? '');

  const make = (tag, className, text) => {
    const node = page.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
  };
  const box = make('div', 'mf');
  const ground = make('div', 'mf-stage');
  const panels = make('div', 'mf-panels');
  box.append(make('style', '', LOOK), ground, panels);
  root.append(box);

  const cards = new Map();   // from -> the card that asks
  const playing = new Map(); // run_key -> who
  let back = null;           // whom one can be sent back to, for a few seconds
  let picking = null;        // whom one is being picked for
  let wake = null;
  let stage = null;

  // ---- the core

  const midnight = () => new Date().setHours(24, 0, 0, 0);
  function ask(what, more = {}) {
    const { out, next, kept } = core.friends(what, { friends, now: Date.now(), midnight: midnight(), state: { busy: page.hidden ? ['asleep'] : [], calm: calm() }, ...more });
    keep.write(kept);
    clearTimeout(wake);
    if (next !== null) wake = setTimeout(() => ask('due'), Math.max(50, next - Date.now()));
    for (const one of out) act[one.c]?.(one);
    show();
  }
  const act = {
    tell: ({ to, message }) => tell(to, message),
    // The stage opens while the card is read, so a yes is answered at once. Nothing of the moment is on it yet.
    card: (card) => { cards.set(card.from, card); stage ??= openIt(); },
    'card-gone': ({ from }) => cards.delete(from),
    play: (what) => { back = null; playing.set(what.run_key, what.from); play(what).catch(() => over(what.run_key)); },
    stop: ({ run_key: key }) => { playing.delete(key); stage?.then((at) => at.stop(key)); },
    words: ({ words: sentence }) => say(sentence),
    answer: ({ words: sentence }) => { if (sentence) say(sentence); },
    back: (whom) => {
      back = whom;
      setTimeout(() => { if (back === whom) { back = null; show(); } }, whom.ms);
    },
  };

  // ---- the stage, made when the first one plays

  const calm = () => view.matchMedia('(prefers-reduced-motion: reduce)').matches;
  let sound = null;
  let takes = [];
  let wants = {};
  // A browser plays no sound before the person has pressed something on the page, and neither do we.
  const mayBeHeard = () => view.navigator.userActivation?.hasBeenActive ?? true;
  async function openIt() {
    const beside = await pagePieces(data);
    const speaker = () => (sound ??= openSound({ address: (command) => beside.address(command) }));
    return openStage({
      root: ground, core, data, clock: 'screen', seed: Math.floor(view.performance.now() * 997) % 100000, calm: calm(),
      pieces: (kind, name, points) => handed.get(`${kind}:${name}`) ?? beside.pieces(kind, name, points),
      host: {
        sound: (command) => { if (mayBeHeard()) speaker().sound(command); },
        say: (command) => { if (mayBeHeard()) speaker().say(command); },
        hush: (command) => sound?.hush(command),
        taps: (boxes) => { takes = boxes; },
        wants: (needs) => { wants = needs; },
        ended: ({ key, left }) => { if (!left) over(key); },
      },
    });
  }
  const handed = new Map();
  async function play({ run_key: key, row, event, by, pieces, most_ms }) {
    const at = await (stage ??= openIt());
    // Stopped while it was still opening.
    if (!playing.has(key)) return;
    for (const [name, bytes] of Object.entries(pieces ?? {})) {
      handed.set(name, new Blob([Uint8Array.from(atob(bytes), (c) => c.charCodeAt(0))]));
      core.data({ pictures: { [name.slice(8)]: { words: 'A picture of theirs', wide_by_tall: 1, own: true } } });
    }
    ground.style.visibility = '';
    at.start(row, { key, event, by, most_ms });
  }
  function over(key, stopped = false) {
    if (playing.delete(key)) ask('over', { run_key: key, stopped });
  }

  /** Everything, at once. True when there was something. */
  function stop() {
    if (!playing.size && !cards.size) return false;
    // What is seen and heard goes first, and the ground stays hidden until something plays again. The core hears afterwards.
    ground.style.visibility = 'hidden';
    stage?.then((at) => at.stop());
    sound?.hush({});
    playing.clear();
    ask('stop');
    return true;
  }

  const place = (event) => {
    const around = ground.getBoundingClientRect();
    return { x: event.clientX - around.left, y: event.clientY - around.top };
  };
  // A page nobody looks at asks nothing. What waited for that comes now.
  page.addEventListener('visibilitychange', () => ask('due'));
  let pressed = false;
  // Clicks go to the picture underneath, except where a thing takes them.
  view.addEventListener('pointerdown', (event) => {
    if (event.target.closest?.('.mf-panel')) return;
    const { x, y } = place(event);
    if (!takes.some(({ box: [left, top, wide, tall] }) => x >= left && x <= left + wide && y >= top && y <= top + tall)) return;
    pressed = true;
    event.preventDefault();
    event.stopPropagation();
    stage?.then((at) => at.pointer({ x, y, down: true }));
  }, true);
  view.addEventListener('pointermove', (event) => { if (pressed || wants.pointer) stage?.then((at) => at.pointer({ ...place(event), down: pressed })); }, true);
  for (const end of ['pointerup', 'pointercancel']) {
    view.addEventListener(end, (event) => {
      if (!pressed) return;
      pressed = false;
      stage?.then((at) => at.pointer({ ...place(event), down: false }));
    }, true);
  }
  view.addEventListener('keydown', (event) => {
    if (event.key !== 'Escape') {
      if (wants.keys && !event.repeat) stage?.then((at) => at.key(event.key, true));
      return;
    }
    if (picking) { picking = null; show(); } else if (!stop()) return;
    event.preventDefault();
    event.stopPropagation();
  }, true);
  view.addEventListener('keyup', (event) => stage?.then((at) => at.key(event.key, false)), true);

  // ---- what is shown: what plays and how to stop it, and under it the one thing that is asked

  function face(id, name) {
    const node = make('span', 'mf-face', (name.trim()[0] ?? '?').toUpperCase());
    node.style.background = INKS[[...id].reduce((sum, letter) => (sum * 31 + letter.codePointAt(0)) >>> 0, 7) % INKS.length];
    node.setAttribute('aria-hidden', 'true');
    return node;
  }
  const button = (className, text, press) => {
    const node = make('button', className, text);
    node.type = 'button';
    node.onclick = press;
    return node;
  };

  function cardOf(card) {
    const who = make('div', 'mf-who');
    who.append(face(card.from, card.name), make('p', 'mf-name', card.by), make('p', 'mf-words', card.words));
    const covers = make('ul', 'mf-covers');
    covers.append(...card.covers.map((cover) => make('li', '', cover.words)));
    const choices = make('div', 'mf-choices');
    // Yes, no, and then how long a yes may go on.
    const order = [...card.choices].sort((one, other) => (other.main - one.main) || (other.no - one.no));
    choices.append(...order.map((choice) => button(choice.main ? 'mf-main' : choice.no ? 'mf-no' : 'mf-more', choice.words,
      () => ask('answer', { from: card.from, shown: card.shown, choice: choice.id }))));
    return ['card', card.by, [who, covers, choices]];
  }
  function playingOf(who) {
    const name = make('p', 'mf-name', who.by);
    return ['playing', who.by, [face(who.id, who.name), name, button('', who.stop, stop), button('mf-quiet', who.stop_all, () => ask('stop', { from: who.id }))]];
  }
  function backOf(whom) {
    return ['back', whom.name, [face(whom.from, whom.name), make('p', 'mf-name', whom.name), button('', whom.words, () => { picking = whom; back = null; show(); })]];
  }
  function pickOf(whom) {
    const who = make('div', 'mf-who');
    who.append(face(whom.from, whom.name), make('p', 'mf-name', whom.name));
    const all = make('div', 'mf-pick');
    all.append(...data.sending.back.first.filter((id) => data.moments[id]).map((id) => {
      const row = data.moments[id];
      const one = button('', '', () => {
        picking = null;
        send(row, [whom.from]);
        show();
      });
      const still = make('img');
      still.alt = '';
      still.src = stillOf(id, row);
      one.append(still, row.name);
      return one;
    }));
    return ['card', whom.name, [who, all]];
  }

  const shown = { playing: '', asked: '' };
  function put(place, made, about) {
    const now = made ? made.name + JSON.stringify(about) : '';
    if (now === shown[place]) return;
    const before = panels.querySelector(`[data-place=${place}]`);
    const was = before?.dataset.is;
    shown[place] = now;
    before?.remove();
    if (!made) return;
    const [is, label, parts] = made(about);
    const panel = make('section', 'mf-panel');
    panel.dataset.is = is;
    // It comes in once. More of the same only changes the words.
    if (was === is) panel.style.animation = 'none';
    panel.dataset.place = place;
    panel.setAttribute('role', is === 'card' ? 'dialog' : 'status');
    panel.setAttribute('aria-label', label);
    panel.append(...parts);
    panels[place === 'playing' ? 'prepend' : 'append'](panel);
  }
  function show() {
    const card = cards.values().next().value;
    const who = [...playing.values()].at(-1);
    put('playing', who && playingOf, who);
    put('asked', card ? cardOf : picking ? pickOf : back && backOf, card ?? picking ?? back);
  }

  function send(row, to) {
    try {
      ask('send', { id: view.crypto.randomUUID(), row, to });
    } catch (why) {
      say(why.message);
    }
  }

  return {
    people: (people, maySend) => ask('people', { people, may_send: maySend }),
    hear: (from, message) => ask('hear', { from, message }),
    send, stop,
    close: () => { clearTimeout(wake); stop(); box.remove(); },
  };
}
