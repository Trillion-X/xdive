// The player. It takes the core's commands, asks the core for time, draws, and tells the host.
// It runs only while something is alive. See HOW-THE-PARTS-TALK.md.
import { openTakes } from '../do-work/takes.mjs';
import { ACROSS, isRed, openGrid, redShare } from './guard.mjs';
import { chance, flap } from './motion.mjs';
import { openThings, placed, turned } from './things.mjs';
import { needsPart, openPart, READY_MS } from './part.mjs';

const FRAME = 1000 / 60;
const SECOND = 1000;
const HOLD = 500;
/** How fast a throw is, is measured over the last milliseconds before the hand lets go. */
const THROW = 120;
/** Points a second. Something that was only dragged goes this fast the way it was dragged. */
const SLOWEST = 600;
/** Points a finger may slip and still mean a tap. */
const SLIP = 24;
const CROSS = 28;
/** A picture this many points of the glass wide is about as large as the screen. */
const WHOLE = 1400;
/** What hasn't come in this long isn't coming. */
const LATE = 8000;
/** How long the name of a video that will never play is there. */
const SHOWN = 4000;
const EMOJI = /\p{Extended_Pictographic}|\p{Regional_Indicator}|[#*0-9]️?⃣/u;
const rowsOf = (table) => table?.rows ?? table ?? {};
/** The parts that draw. A test, or a page without one of them, may give its own. */
const PARTS = {
  painter: () => import('./paint/painter.mjs').then((m) => m.openPainter),
  effects: () => import('./effects/effects.mjs').then((m) => m.openEffects),
  looks: () => import('./looks/looks.mjs').then((m) => m.openLooks),
  guard: async () => openGrid,
};
const MOST_LAYERS = { paint: 3, effect: 2 };

/** What a page hands the player: the pictures, sounds and videos that lie beside it. `address` is for the sound. */
export async function pagePieces(data, root = new URL('../', import.meta.url)) {
  const { openPictures } = await import('../pieces/pictures/pictures.mjs');
  const read = async (path) => {
    const answer = await fetch(new URL(path, root));
    if (!answer.ok) throw new Error(`${answer.status} ${path}`);
    return answer.arrayBuffer();
  };
  const pictures = await openPictures({ rows: rowsOf(data.pictures), read });
  // A file's row may give its whole path from the tool's folder, or only its name.
  const address = (file, kind) => new URL(file.includes('/') ? file : `pieces/${kind}s/${file}`, root).href;
  return {
    address: ({ file, kind = 'sound' }) => address(file, kind),
    pieces(kind, name, points = 300) {
      if (kind === 'picture' || kind === 'face') return pictures.blob(name, points);
      const file = rowsOf(data[`${kind}s`])[name]?.file;
      return file ? address(file, kind) : null;
    },
  };
}

/** What a test press of a row sends: its own first trigger, with values that the trigger would answer. */
export function trial(row, events) {
  const on = row.when?.[0]?.on;
  if (!on) return undefined;
  const event = { on, ...events[on]?.try };
  for (const [fact, wanted] of Object.entries(row.when[0].if ?? {})) {
    // `{sticker}` is the row's own blank, not a value anybody can send: the event keeps the one it has to try with.
    if (/^\{.*\}$/.test(wanted)) continue;
    if (!Array.isArray(wanted)) event[fact] = wanted;
    else if (typeof wanted[0] === 'string') event[fact] = wanted[0];
    else event[fact] = Math.min(wanted[1] ?? Infinity, Math.max(wanted[0] ?? -Infinity, event[fact] ?? wanted[0] ?? wanted[1]));
  }
  return { ...event, test: true };
}

export async function openStage({ root, core, data, pieces = () => null, host = {}, clock = 'screen', seed = 1, me = 'me', calm = false, scale = 1, fonts, parts = {}, late = LATE }) {
  const page = root.ownerDocument;
  const view = page.defaultView ?? globalThis;
  // No video is ready-made, so the table for their own is made here, for the rows that are learned later.
  if (data) data.videos ??= {};
  const rows = Object.fromEntries(Object.entries(data ?? {}).map(([name, table]) => [name, rowsOf(table)]));
  const make = {};
  for (const [name, load] of Object.entries(PARTS)) make[name] = parts[name] ?? (await load());

  // Drawn in a small box, the stage still thinks in the points of a normal screen and draws it all smaller, so a
  // picture of a moment looks like the moment and not like four giant coins.
  const within = (value) => Math.min(1, Math.max(0.05, Number(value) || 1));
  let small = within(scale);
  const measureRoot = () => [(root.clientWidth || 1440 * small) / small, (root.clientHeight || 900 * small) / small];
  let [wide, tall] = measureRoot();
  let now = 0;
  let quiet = calm;
  let closed = false;
  const care = { low_power: false, hot: false, asleep: false };
  const density = () => (care.low_power || care.hot ? 1 : Math.min(view.devicePixelRatio || 1, 2)) * small;

  const ask = (call) => {
    const answer = core.call(call);
    if (answer && answer.ok === false) console.warn(`moments: ${answer.words}`);
    return answer ?? {};
  };
  ask({ do: 'data', data });
  const stage = ask({ do: 'open', wide, tall, seed, calm, me }).stage;

  const things = openThings({ motions: rows.motions, styles: rows.styles, effects: rows.effects, looks: rows.looks, seed });
  Object.assign(things.world, { wide, tall, calm });

  if (view.getComputedStyle?.(root).position === 'static') root.style.position = 'relative';
  const box = page.createElement('div');
  box.style.cssText = 'position:absolute;left:0;top:0;overflow:hidden;pointer-events:none;isolation:isolate;transform-origin:0 0';
  const frameBox = () => Object.assign(box.style, { width: `${wide}px`, height: `${tall}px`, transform: small === 1 ? '' : `scale(${small})` });
  frameBox();
  root.append(box);

  const looks = await make.looks({ looks: rows.looks, fonts });
  const layers = { paint: [], effect: [] };
  const waiting = new Set();         // pictures and layers still on their way
  const holds = new Map();           // of those, what the moments stand still for -> run
  const sources = new Map();         // picture name -> the image, once it is here
  const onScreen = new Map();        // piece -> a look on the screen
  const runs = new Set();
  const sounding = new Map();        // piece -> run
  const sentences = new Map();       // run -> { words, until, look }
  const films = new Set();           // things that show a video whose end the core hasn't heard of
  const voices = new Map();          // piece of a video -> the command for its sound, until the picture is there too
  const spoken = new Map();          // piece of that sound -> the video's part, which follows it

  /** The answer, or nothing when it fails or doesn't come. Nothing on the screen waits for one piece for ever. */
  const inTime = (job) => new Promise((done) => {
    const timers = view.setTimeout ? view : globalThis;
    const timer = timers.setTimeout(done, late);
    Promise.resolve(job).then(done, () => done()).finally(() => timers.clearTimeout(timer));
  });

  const later = (promise) => {
    const job = promise.catch((error) => console.warn(`moments: ${error.message ?? error}`)).finally(() => { waiting.delete(job); wake(); });
    waiting.add(job);
    return job;
  };

  // ---- Layers ----

  function canvas() {
    const it = page.createElement('canvas');
    it.style.cssText = 'position:absolute;left:0;top:0;pointer-events:none';
    box.append(it);
    return it;
  }

  function size(layer) {
    const d = density();
    Object.assign(layer.canvas.style, { width: `${wide}px`, height: `${tall}px` });
    if (layer.kind === 'effect') {
      layer.canvas.width = Math.round(wide * d);
      layer.canvas.height = Math.round(tall * d);
      layer.draws?.size?.(wide, tall, d);
    } else layer.draws?.size(wide, tall, d);
  }

  async function open(layer, number) {
    if (layer.kind === 'paint') {
      // `film`: the painter waits for its programs, so two films of one row are the same.
      layer.draws = await make.painter(layer.canvas, { materials: rows.materials, styles: rows.styles, lights: rows.lights, seed, wash: number === 0, film: clock === 'hand' });
      if (light !== 'as-is') layer.draws.light(light, 0);
      layer.draws.calm?.(quiet);
    } else {
      layer.gl = layer.canvas.getContext('webgl2', { premultipliedAlpha: true, alpha: true, antialias: false });
      layer.draws = await make.effects(layer.gl, { effects: rows.effects });
    }
    size(layer);
  }

  /** The nth canvas of a kind. null while it is being made. */
  function layer(kind, number) {
    let it = layers[kind][number];
    if (!it) {
      it = layers[kind][number] = { kind, canvas: canvas(), draws: null, names: new Map(), full: false };
      later(open(it, number));
    }
    return it.draws ? it : null;
  }

  // ---- Pictures ----

  function emoji(name, side) {
    const it = page.createElement('canvas');
    it.width = it.height = side;
    const pen = it.getContext('2d');
    pen.scale(side / 256, side / 256);
    pen.textAlign = 'center';
    pen.textBaseline = 'middle';
    pen.font = '208px "Apple Color Emoji", "Segoe UI Emoji", "Noto Color Emoji", sans-serif';
    pen.fillText(name, 128, 140);
    return it;
  }

  /** What stands in for a picture nobody has: its name on a round scrap, so it is seen to be missing. */
  function missing(name) {
    const it = page.createElement('canvas');
    it.width = it.height = 256;
    const pen = it.getContext('2d');
    pen.fillStyle = '#efe7d8';
    pen.beginPath();
    pen.arc(128, 128, 118, 0, Math.PI * 2);
    pen.fill();
    pen.fillStyle = '#2b2620';
    pen.textAlign = 'center';
    pen.textBaseline = 'middle';
    pen.font = '600 30px system-ui, sans-serif';
    pen.fillText(name.slice(0, 14), 128, 128);
    return it;
  }

  /** For a piece that is missing, broken or too long on the way. */
  function instead(kind, name, points) {
    // An emoji can always be drawn from the computer's own.
    if (EMOJI.test(name) && !/[a-z]{2}/i.test(name)) return emoji(name, points);
    if (kind !== 'live') return missing(name);
    // A live picture nobody gives is a screen with nothing on, or nothing at all.
    const { without = rows.limits?.['nothing-on']?.value } = rows.lives?.[name] ?? {};
    return without ? load('picture', without, points) : null;
  }

  async function load(kind, name, points) {
    const found = await inTime(Promise.resolve().then(() => pieces(kind, name, points)));
    if (!found) return instead(kind, name, points);
    if (typeof found !== 'string' && !(found instanceof view.ArrayBuffer) && !ArrayBuffer.isView(found) && !(view.Blob && found instanceof view.Blob)) return found;
    const image = new view.Image();
    image.src = typeof found === 'string' ? found : view.URL.createObjectURL(found instanceof view.Blob ? found : new view.Blob([found]));
    await inTime(image.decode());
    return image.naturalWidth ? image : instead(kind, name, points);
  }

  /** How many points of the glass a thing is wide. */
  const glass = (thing) => (thing.size?.[0] ?? 0) * density();
  /** The name a thing's picture is kept under. Big things get a finer one. What is live comes once for each moment, as fine as it is. */
  const pictureOf = (thing) => `${thing.kind}:${thing.name}${thing.kind === 'live' ? `@${thing.run}` : glass(thing) > 420 ? ':big' : ''}`;
  function source(thing) {
    const key = pictureOf(thing);
    if (!sources.has(key)) {
      sources.set(key, null);
      const coming = later(load(thing.kind, String(thing.name), glass(thing) > 420 ? 1024 : 300).then((image) => {
        // Gone again before it came.
        if (!sources.has(key)) return;
        sources.set(key, image);
        // The painter learns a picture before the frame it appears in: working out its shape takes a moment.
        const first = layers.paint[0];
        if (image && thing.drawer === 'paint' && first?.draws) register(first, key, image, glass(thing) > WHOLE);
      }));
      const most = thing.kind === 'live' && rows.lives?.[thing.name]?.hold_ms;
      if (most) {
        holds.set(coming, thing.run);
        // The time it took is not the moment's.
        const go = () => { if (holds.delete(coming)) { last = null; wake(); } };
        coming.finally(go);
        view.setTimeout?.(go, most);
      }
    }
    return sources.get(key);
  }

  /** `whole`: it fills the screen, so the painter keeps it finer, if there is more to see in it. */
  function register(layerIt, key, image, whole) {
    if (layerIt.names.has(key) && (layerIt.names.get(key) || !whole)) return;
    layerIt.draws.picture(key, image, { whole });
    layerIt.names.set(key, whole);
  }

  /** What fills the screen takes as much memory as a hundred others, so it goes with the last thing that shows it. And what is live goes with its moment. */
  function putAway(list) {
    const seen = new Set();
    for (const { thing } of list) { seen.add(thing.shown?.key); if (thing.kind === 'live') seen.add(pictureOf(thing)); }
    const isOver = (key) => !runs.has(Number(key.slice(key.lastIndexOf('@') + 1)));
    for (const key of sources.keys()) if (key.startsWith('live:') && !seen.has(key) && isOver(key)) sources.delete(key);
    for (const it of layers.paint) {
      for (const [key, whole] of it.names) {
        if (seen.has(key) || !(whole || key.startsWith('live:'))) continue;
        it.names.delete(key);
        it.draws.forget?.(key);
      }
    }
  }

  /** A picture that comes in many colours, confetti and the like: each piece is one of them. */
  function ownColour(thing) {
    const colours = rows.pictures?.[thing.name]?.colours;
    return colours?.[Math.floor(chance(thing.own, 'colour') * colours.length)];
  }

  function painted(layerIt, thing, seen, list) {
    // A thing that turns into another picture stays as it was until the other one is here.
    const ready = source(thing);
    if (ready) thing.shown = { key: pictureOf(thing), image: ready };
    if (!thing.shown) return;
    const { key, image } = thing.shown;
    register(layerIt, key, image, glass(thing) > WHOLE);
    const settings = things.world.settings;
    const base = {
      picture: key, piece: thing.piece, x: seen.x, y: seen.y, wide: seen.wide, tall: seen.tall, turn: seen.turn, bend: seen.bend, see: seen.see,
      blur: seen.blur, glow: seen.light, depth: thing.with.depth ?? 0, material: settings.material ?? thing.with.material,
      style: quiet ? 'smooth' : settings.style ?? thing.with.style, colour: thing.with.colour ?? ownColour(thing), speed: seen.speed,
      seed: thing.own, born: thing.born, front: thing.front, shape: seen.shape,
    };
    if (!seen.bits) { list.push(base); return; }
    // A broken thing is the same picture many times, each time only one part of it, turning about that part's middle.
    for (const bit of seen.bits) {
      const [wideBit, tallBit] = [seen.wide * bit.wide, seen.tall * bit.tall];
      const spot = placed(seen, bit);
      const [dx, dy] = turned((bit.mid[0] - 0.5) * wideBit * seen.bend.wide, (bit.mid[1] - 0.5) * tallBit * seen.bend.tall, spot.turn);
      list.push({ ...base, x: spot.x - dx, y: spot.y - dy, turn: spot.turn, wide: wideBit, tall: tallBit, see: seen.see * bit.see, part: bit.poly, shape: null });
    }
  }

  // ---- Words, cards and choices ----

  function lookFor(thing) {
    let it = onScreen.get(thing.piece);
    if (it) return it;
    // A card waits for its picture: it is made once, with the picture in it.
    const holds = !!thing.name && !['words', 'video', 'pick'].includes(thing.kind);
    const held = holds ? source({ kind: thing.kind === 'card' ? 'picture' : thing.kind, name: thing.name, size: thing.size, run: thing.run }) : null;
    if (holds && !held) return null;
    const name = thing.with.look ?? (thing.kind === 'video' || holds ? 'card' : 'plain');
    const lost = thing.film?.broken;
    const given = {
      words: thing.words, colour: thing.with.colour, wide: thing.size?.[0], seed: thing.own, names: thing.names, calm: quiet,
      video: thing.kind === 'video' && !lost ? video(thing) : undefined,
      picture: lost ? missing(String(thing.name)) : held ? copyOfPicture(held) : undefined,
    };
    // What the step leaves out is the look's own business.
    for (const key of Object.keys(given)) if (given[key] === undefined) delete given[key];
    const made = looks.make(name, given);
    const holder = page.createElement('div');
    holder.style.cssText = 'position:absolute;left:0;top:0;width:max-content;will-change:transform';
    holder.append(made.el);
    // A card that takes clicks can be put away.
    if (thing.taps && (thing.kind === 'card' || thing.kind === 'video')) {
      const cross = page.createElement('div');
      cross.textContent = '×';
      cross.style.cssText = `position:absolute;right:-9px;top:-9px;width:${CROSS}px;height:${CROSS}px;border-radius:50%;background:#191919;color:#fbf7ee;font:400 20px/${CROSS - 3}px system-ui;text-align:center;box-shadow:0 2px 8px rgba(20,14,8,.35)`;
      holder.append(cross);
    }
    // Not seen until it is let through.
    holder.style.visibility = 'hidden';
    box.append(holder);
    it = { made, holder, born: thing.born, words: thing.words, colour: thing.with.colour, bits: null, back: null };
    onScreen.set(thing.piece, it);
    measure(thing, it);
    if (thing.kind === 'pick') made.choose?.(thing.won, thing.ms);
    if (made.ready) later(inTime(made.ready).then(() => measure(thing, it)));
    return it;
  }

  function video(thing) {
    const it = page.createElement('video');
    it.muted = true;
    it.playsInline = true;
    it.loop = thing.for === 'stay';
    const film = thing.film = { el: it, broken: false };
    films.add(thing);
    const broke = () => {
      if (film.broken) return;
      film.broken = true;
      // Nothing blank stays: the card is made again, with the name where the video would have been.
      onScreen.get(thing.piece)?.holder.remove();
      onScreen.delete(thing.piece);
      wake();
    };
    it.addEventListener?.('error', broke);
    const voice = voices.get(thing.piece);
    if (needsPart(thing, voice)) (thing.part ??= openPart(thing, { time: handTime, hand: clock !== 'screen' })).take(it);
    later(inTime(Promise.resolve().then(() => pieces('video', thing.name))).then((found) => {
      if (typeof found !== 'string') return broke();
      it.src = found;
      if (!it.momentPart) return clock === 'screen' && it.play()?.catch(() => {});
      return clock === 'screen' && together(thing, it);
    }));
    return it;
  }

  /** The picture and its sound start in the same instant. The moment waits for both, so no part of either is missed. */
  function together(thing, it) {
    const voice = voices.get(thing.piece);
    const both = Promise.all([it.momentPart.ready(), voice && host.ready?.(voice)]);
    const coming = new Promise((done) => {
      const late = view.setTimeout(done, READY_MS);
      both.then(done, done).finally(() => view.clearTimeout(late));
    }).then(() => {
      if (holds.delete(coming)) last = null;
      if (it.momentPart.video !== it || things.get(thing.piece) !== thing) return;
      it.momentPart.waits = false;
      if (voice && voices.delete(thing.piece) && sounding.has(voice.piece)) {
        it.momentPart.began = handTime();
        spoken.set(voice.piece, it.momentPart);
        // A host that knows how long its sound is on the way says so.
        Promise.resolve(host.sound?.(voice)).then((ms) => sounded(voice.piece, ms), () => {});
      }
      it.momentPart.follow(now - thing.born);
      wake();
    });
    holds.set(coming, thing.run);
    return coming;
  }

  /** The sound of a video is heard from `ms` from now on, so that is when its picture starts to move. */
  function sounded(piece, ms) {
    const part = spoken.get(piece);
    if (part && ms >= 0) part.began = handTime() + ms;
  }

  /** When a video is over: at the end of its own length. One that never plays doesn't stay for ever either. */
  const overAt = ({ born, film, part }) => born + (film.broken ? SHOWN : film.el.duration > 0 ? part?.long ?? film.el.duration * 1000 : late);

  /** Only the player knows when a video is over, so it tells the core: once, however often the clip goes round. */
  function watching() {
    for (const thing of films) {
      const gone = things.get(thing.piece) !== thing || thing.going;
      if (!gone && now < overAt(thing)) continue;
      films.delete(thing);
      // With a length in the row, the core says itself when the thing is over.
      if (!gone && thing.for === 'stay') hear({ on: 'finished', piece: thing.piece, run: thing.run, thing: thing.thing });
    }
  }

  function measure(thing, it) {
    const [w, h] = [it.holder.offsetWidth, it.holder.offsetHeight];
    if (!w || !h) return;
    thing.measured = [w, h];
    thing.size = [w, h];
    // Words are never cut off by the side of the screen.
    if (!thing.moves) thing.spot = [keep(thing.spot[0], w, wide), keep(thing.spot[1], h, tall)];
  }
  const keep = (middle, size, whole) => (size + 16 >= whole ? whole / 2 : Math.min(whole - size / 2 - 8, Math.max(size / 2 + 8, middle)));

  const polygon = (points) => (points ? `polygon(${points.map(([x, y]) => `${(x * 100).toFixed(2)}% ${(y * 100).toFixed(2)}%`).join(',')})` : '');

  /** A look keeps the element it is given, so each gets one of its own. */
  function copyOfPicture(image) {
    if (!image.getContext) return image.cloneNode();
    const it = page.createElement('canvas');
    it.width = image.width;
    it.height = image.height;
    it.getContext('2d').drawImage(image, 0, 0);
    return it;
  }

  function dress(it, thing, seen, z) {
    if (it.words !== thing.words || it.colour !== thing.with.colour) {
      it.made.change?.({ words: thing.words, colour: thing.with.colour });
      it.words = thing.words;
      it.colour = thing.with.colour;
      measure(thing, it);
      it.bits?.forEach((copy) => copy.remove());
      it.bits = null;
    }
    const { holder, made } = it;
    holder.style.visibility = '';
    holder.style.zIndex = z;
    holder.style.transform = `translate(${(seen.x - seen.wide / 2).toFixed(2)}px,${(seen.y - seen.tall / 2).toFixed(2)}px) rotate(${seen.turn.toFixed(2)}deg) scale(${Math.abs(seen.bend.wide).toFixed(4)},${seen.bend.tall.toFixed(4)})`; // never mirrored: words stay readable
    holder.style.opacity = seen.see.toFixed(3);
    const mist = seen.shape?.name === 'mist' ? seen.shape.cut * 14 : 0;
    const filters = [];
    if (seen.blur > 0.01 || mist > 0.1) filters.push(`blur(${(seen.blur * 12 + mist).toFixed(1)}px)`);
    if (seen.light > 0.01) filters.push(`brightness(${(1 + seen.light * 0.25).toFixed(2)})`, `drop-shadow(0 0 ${(seen.light * 22).toFixed(1)}px ${thing.with.colour ?? '#ffd98a'})`);
    // The edge of a burning thing glows while what is left of it browns.
    if (seen.shape?.name === 'burn') filters.push(`sepia(${seen.shape.cut.toFixed(2)})`, 'drop-shadow(0 0 3px #ff8a1f)', 'drop-shadow(0 0 9px #ff5a0a)');
    holder.style.filter = filters.join(' ');
    const typed = seen.shape?.name === 'type' ? 1 - seen.shape.cut : 1;
    const byLetters = (typed < 1 || it.typed) && made.typed?.(typed);
    it.typed = typed < 1;
    made.el.style.clipPath = byLetters ? '' : polygon(seen.outline);

    const fold = seen.shape ? flap(seen.shape.name, seen.shape.cut) : null;
    if (fold) {
      if (!it.back) {
        it.back = page.createElement('div');
        it.back.style.cssText = 'position:absolute;inset:0;background:linear-gradient(315deg,#cfc6b4,#fbf7ee 45%,#e4dccb);filter:drop-shadow(-4px -4px 6px rgba(20,14,8,.35))';
        holder.append(it.back);
      }
      it.back.style.clipPath = polygon(fold);
      it.back.style.display = '';
    } else if (it.back) it.back.style.display = 'none';

    if (seen.bits) {
      if (!it.bits) it.bits = seen.bits.map(() => copyOf(made.el, holder));
      // Not hidden: the copies draw their holes and their grain by the name of what is in here.
      made.el.style.opacity = '0';
      seen.bits.forEach((bit, number) => {
        const copy = it.bits[number];
        copy.style.clipPath = polygon(bit.poly);
        copy.style.transformOrigin = `${bit.mid[0] * 100}% ${bit.mid[1] * 100}%`;
        copy.style.transform = `translate(${(bit.x * seen.wide).toFixed(1)}px,${(bit.y * seen.tall).toFixed(1)}px) rotate(${bit.turn.toFixed(1)}deg) scale(${bit.wide},${bit.tall})`;
        copy.style.opacity = bit.see.toFixed(3);
        copy.style.display = '';
      });
    } else if (it.bits) {
      made.el.style.opacity = '';
      it.bits.forEach((copy) => { copy.style.display = 'none'; });
    }
    if (quiet) return;
    // A wheel that goes past its pegs is felt under the finger.
    const ticks = made.play?.(now - thing.born)?.ticks ?? 0;
    if (ticks > (it.ticks ?? 0)) feel(thing);
    it.ticks = ticks;
  }

  /** A wheel that goes past its pegs is felt under the finger and heard. Each tick takes the place of the last. */
  function feel(thing) {
    const tick = { run: thing.run, name: 'tick' };
    host.tap?.(keyed({ c: 'tap', ...tick }));
    sounding.set(thing.piece, thing.run);
    host.sound?.(keyed({ c: 'sound', piece: thing.piece, kind: 'sound', ...tick, ...take(tick) }));
  }

  function copyOf(element, holder) {
    const copy = element.cloneNode(true);
    const [from, to] = [element.querySelectorAll('canvas'), copy.querySelectorAll('canvas')];
    from.forEach((canvasIt, i) => to[i].getContext('2d')?.drawImage(canvasIt, 0, 0));
    const wrap = page.createElement('div');
    wrap.style.cssText = 'position:absolute;inset:0';
    wrap.append(copy);
    holder.append(wrap);
    return wrap;
  }

  /** Does anything in a look still move by itself? */
  function lookMoves(thing) {
    const it = onScreen.get(thing.piece);
    if (!it || quiet) return false;
    const age = now - thing.born;
    // A video plays on; a look says itself when it has stopped moving.
    return thing.kind === 'video' || age < (it.made.lasts ?? 0) + FRAME;
  }

  // ---- Drawing ----

  let light = 'as-is';
  let told = '';
  let moving = false;

  let redraw = Infinity; // when a painter would look different by itself
  function draw(forced = false) {
    const { list, active } = things.views(now);
    let alive = active;
    redraw = Infinity;
    const used = { paint: -1, effect: -1 };
    const frame = { time: now, light, paint: [], effect: [], items: new Map() };
    const stills = new Set();
    let z = 0;
    let lastKind = null;

    for (const { thing, view: seen } of list) {
      if (quiet && thing.moves) {
        // Without motion, a crowd of falling things is one still one.
        const same = `${thing.run}:${thing.name}`;
        if (stills.has(same)) continue;
        stills.add(same);
        seen.x = keep(seen.x, seen.wide * 3, wide);
        seen.y = keep(seen.y, tall * 0.4, tall);
        seen.rest = [seen.x, seen.y, seen.wide, seen.tall];
      }
      z += 1;
      if (thing.drawer === 'nobody') continue;
      if (thing.drawer === 'look') {
        const it = lookFor(thing);
        if (it) frame.items.set(thing.piece, lookAt(it, thing, seen, z));
        alive ||= lookMoves(thing);
        lastKind = 'look';
        continue;
      }
      const kind = thing.drawer;
      if (lastKind !== kind && used[kind] < MOST_LAYERS[kind] - 1) used[kind] += 1;
      const it = layer(kind, used[kind]);
      lastKind = kind;
      if (!it) { alive = true; continue; }
      const group = (frame[kind][used[kind]] ??= { z, time: now, list: [] });
      if (kind === 'paint') {
        painted(it, thing, seen, group.list);
        if (thing.shown) frame.items.set(thing.piece, paintedAt(thing, seen, z));
      } else {
        thing.layer = used[kind];  // wiping is remembered by the canvas that draws it
        group.list.push(effect(thing, seen));
        alive ||= !quiet || now - thing.born < 600 || thing.going;
      }
    }

    hang(list);
    present(frame, forced);
    putAway(list);

    for (const [run, sentence] of sentences) {
      if (sentence.until > now) { alive ||= false; continue; }
      sentence.look?.remove();
      sentences.delete(run);
    }

    const takes = JSON.stringify(things.takers());
    if (takes !== told) { told = takes; host.taps?.(JSON.parse(takes).map(({ piece, box: at }) => ({ piece, box: at.map((points) => Math.round(points * small)) }))); }
    want();
    return alive || guarding || redraw < 3 * FRAME;
  }

  // ---- Nothing flashes ----
  // Every frame passes here, so no row and no piece gets round it. See guard.mjs.

  const flashLimits = { flashes: rows.limits?.flashes?.value ?? 2, red: rows.limits?.['red-flashes']?.value ?? 1 };
  const empty = () => ({ time: now, light: 'as-is', paint: [], effect: [], items: new Map() });
  let grid = null;           // there while something large is, or just was
  let passed = empty();      // the last frame that was let through
  let guarding = false;      // something large is being held still
  let frozen = 0;            // how many frames were held, for whoever checks that ordinary moments are untouched
  const copies = new Map();
  const tones = new WeakMap();

  /** A fifth of a ten degree field: what is smaller than this is nobody's flash. */
  const large = () => (wide * tall) / 45;
  const around = ([x, y, w, h]) => [x - w / 2, y - h / 2, w, h];

  const strings = new Map();  // piece -> the line it hangs on

  /** What hangs from the top edge hangs on a string, drawn behind it: up its own middle, to where it is tied. */
  function hang(list) {
    const gone = new Set(strings.keys());
    for (const { thing, view: seen } of list) {
      if (!rows.forces?.[thing.with.force]?.hangs) continue;
      let line = strings.get(thing.piece);
      if (!line) {
        line = box.appendChild(page.createElement('div'));
        // A light edge beside the dark, so that it is there on black too.
        // A hundred points long and stretched from there: a new length costs no new layout.
        line.style.cssText = 'position:absolute;left:0;top:0;width:2px;height:100px;z-index:0;transform-origin:1px 0;will-change:transform;background:#4a4038;box-shadow:1px 0 0 rgba(255,255,255,.6)';
        strings.set(thing.piece, line);
      }
      gone.delete(thing.piece);
      const turn = (seen.turn * Math.PI) / 180;
      const far = seen.y / Math.cos(turn);
      const long = Math.max(0, far - seen.tall * 0.36);
      line.style.opacity = seen.see.toFixed(3);
      line.style.transform = `translate(${(seen.x + Math.sin(turn) * far - 1).toFixed(2)}px,0) rotate(${seen.turn.toFixed(2)}deg) scaleY(${(long / 100).toFixed(4)})`;
    }
    for (const piece of gone) {
      strings.get(piece).remove();
      strings.delete(piece);
    }
  }

  /**
   * Where a thing stands to the guard: at `box` where it rests, at `real` where its motion has it just now. Our own
   * motion, once, is no flash; asked for again and again by a row it can be one, and then `real` is judged.
   * `size`: how large it is, however squashed it is just now.
   */
  function stands(thing, seen) {
    const [x, y, w, h] = seen.rest;
    const [wideAs, tallAs] = [w || thing.measured?.[0] || 0, h || thing.measured?.[1] || 0];
    const real = around([seen.x, seen.y, wideAs * Math.abs(seen.bend.wide), tallAs * Math.abs(seen.bend.tall)]);
    return { box: around([x, y, wideAs, tallAs]), real, asked: seen.asked, motion: seen.motion, owes: seen.owes, born: thing.born, size: wideAs * tallAs };
  }

  const births = new Map();  // large piece -> when it came
  const swept = new WeakMap(); // a motion judged at rest -> the most and the least of where it has taken its thing

  /** Keeps, as corners in cells, all a motion has covered and what it has covered the whole time. */
  function sweep(motion, [x, y, w, h]) {
    const box = [x, y, x + w, y + h];
    const [most, least] = swept.get(motion) ?? [box, box];
    swept.set(motion, [
      most.map((edge, i) => (i < 2 ? Math.min : Math.max)(edge, box[i])),
      least.map((edge, i) => (i < 2 ? Math.max : Math.min)(edge, box[i])),
    ]);
  }

  /** So many large things in one second that their ways in and out could beat together. */
  function crowded(frame) {
    for (const [piece, one] of frame.items) if (one.size >= large() && now - one.born < SECOND) births.set(piece, one.born);
    for (const [piece, born] of births) if (now - born >= SECOND) births.delete(piece);
    return births.size > flashLimits.flashes;
  }

  /** What a card or words are to the guard. */
  function lookAt(it, thing, seen, z) {
    // A look's own colour is mostly trim; its row says `red` when the body of it is.
    const red = thing.with.colour ? isRed(thing.with.colour) : !!rows.looks?.[thing.with.look]?.red;
    return { it, thing, seen, z, ...stands(thing, seen), see: seen.see, red, says: `${thing.with.colour}`, words: thing.words, ink: inkOf(thing.words) };
  }

  const inks = new Map();    // words -> where their ink lies, or null when it can't be seen

  function inkOf(words = '') {
    if (!inks.has(words)) {
      const slate = page.createElement('canvas');
      Object.assign(slate, { width: 96, height: 24 });
      const pen = slate.getContext('2d', { willReadFrequently: true });
      pen.font = '700 20px system-ui, sans-serif';
      pen.textBaseline = 'middle';
      pen.fillText(words, 0, 12, 96);
      const pixels = pen.getImageData(0, 0, 96, 24)?.data;
      if (inks.size > 200) inks.clear();
      inks.set(words, pixels ? Uint8Array.from({ length: 96 * 24 }, (_, i) => pixels[i * 4 + 3]) : null);
    }
    return inks.get(words);
  }

  /** New words make a card look different only where the ink moved: a counter that ticks over leaves most of it. */
  function reads(was, one) {
    if (was.words === one.words) return false;
    if (!was.ink || !one.ink) return true;
    let [moved, inked] = [0, 0];
    for (let i = 0; i < one.ink.length; i += 1) {
      if (Math.abs(one.ink[i] - was.ink[i]) > 96) moved += 1;
      if (one.ink[i] > 96 || was.ink[i] > 96) inked += 1;
    }
    return moved > inked * 0.35;
  }

  /** What a painted thing is to the guard. */
  function paintedAt(thing, seen, z) {
    const settings = things.world.settings;
    const colour = thing.with.colour ?? ownColour(thing);
    const own = toneOf(thing.shown.image);
    const hex = /^#[0-9a-f]{6}$/i.test(colour ?? '') ? parseInt(colour.slice(1), 16) : null;
    const tone = hex === null ? own.tone : (0.2126 * (hex >> 16) + 0.7152 * ((hex >> 8) & 255) + 0.0722 * (hex & 255)) / 255;
    return {
      z, ...stands(thing, seen), see: seen.see * own.cover, red: hex === null ? own.red : isRed(colour),
      tone: tone === undefined ? undefined : Math.min(1, tone + seen.glow * 0.3),
      says: `${colour}|${settings.material ?? thing.with.material}|${settings.style ?? thing.with.style}`,
    };
  }

  /** How light a picture is, how much of its box it fills, and whether most of it is red. Looked at once. */
  function toneOf(image) {
    let found = tones.get(image);
    if (!found) {
      const pixels = tiny(image, 16, 16);
      let [r, g, b, filled] = [0, 0, 0, 0];
      for (let i = 0; pixels && i < pixels.length; i += 4) {
        r += pixels[i] * pixels[i + 3];
        g += pixels[i + 1] * pixels[i + 3];
        b += pixels[i + 2] * pixels[i + 3];
        filled += pixels[i + 3];
      }
      const mean = [r, g, b].map((sum) => (filled ? sum / filled : 0));
      // A picture that can't be looked at is taken for the worst there is.
      found = pixels ? { tone: (0.2126 * mean[0] + 0.7152 * mean[1] + 0.0722 * mean[2]) / 255, cover: filled / (256 * 255), red: redShare(pixels) >= 0.5 }
        : { tone: undefined, cover: 1, red: false };
      tones.set(image, found);
    }
    return found;
  }

  function big(frame) {
    let sum = 0;
    for (const one of frame.items.values()) sum += one.size * one.see;
    for (const group of frame.effect) for (const one of group?.list ?? []) sum += one.box[2] * one.box[3] * (one.see ?? 1);
    return sum >= large() || frame.light !== passed.light;
  }

  /** A very small copy of a canvas, a picture or a video. null when it can't be read. */
  function tiny(source, across, down) {
    let pair = copies.get(`${across}x${down}`);
    if (!pair) {
      // In two steps, so that thin things are averaged in and not skipped over.
      pair = [4, 1].map((times) => Object.assign(page.createElement('canvas'), { width: across * times, height: down * times }));
      copies.set(`${across}x${down}`, pair);
    }
    try {
      let from = source;
      for (const [step, to] of pair.entries()) {
        const pen = to.getContext('2d', { willReadFrequently: step === 1 });
        pen.clearRect(0, 0, to.width, to.height);
        pen.imageSmoothingQuality = 'high';
        pen.drawImage(from, 0, 0, to.width, to.height);
        from = to;
      }
      return from.getContext('2d').getImageData(0, 0, across, down).data ?? null;
    } catch {
      return null;
    }
  }

  /** The canvases of one kind are drawn; `read`: and looked at, while their pixels are still there to see. */
  function render(kind, frame, read) {
    layers[kind].forEach((it, number) => {
      if (!it?.draws) return;
      it.copy = null;
      const group = frame[kind][number];
      if (!group && !it.full) return;
      if (group) it.canvas.style.zIndex = group.z;
      const soon = it.draws.draw(group?.list ?? [], group?.time ?? frame.time);
      if (kind === 'paint' && group && typeof soon === 'number') redraw = Math.min(redraw, soon);
      it.full = !!group;
      if (read && group) it.copy = tiny(it.canvas, grid.across, grid.down);
    });
  }

  /** Would showing this frame be a flash too many? Effects are drawn to be looked at; the rest is known. */
  function flashes(frame) {
    render('effect', frame, true);
    grid.clear();
    const over = [...frame.items].map(([piece, one]) => ({ z: one.z, one, was: passed.items.get(piece) }));
    layers.effect.forEach((it, number) => it?.copy && over.push({ z: frame.effect[number].z, copy: it.copy }));
    const [sx, sy] = [grid.across / wide, grid.down / tall];
    const busy = crowded(frame);
    for (const { copy, one, was } of over.sort((a, b) => a.z - b.z)) {
      if (copy) grid.canvas(copy);
      else {
        const inCells = ([x, y, w, h]) => [x * sx, y * sy, w * sx, h * sy];
        if (one.owes && swept.has(one.owes)) {
          grid.owe(...swept.get(one.owes), now);
          swept.delete(one.owes);
        }
        if (one.motion && !one.asked) sweep(one.motion, inCells(one.real));
        const [x, y, w, h] = busy || one.asked ? one.real : one.box;
        const anew = !!was && one.size >= large() && (was.says !== one.says || reads(was, one));
        grid.box(x * sx, y * sy, w * sx, h * sy, one.see, { tone: one.tone, red: one.red, anew });
      }
    }
    if (frame.light !== passed.light) grid.everywhere();
    return grid.flashing(now);
  }

  /** The frame as it is wanted, but what is large stays as it was. */
  function holdLarge(frame, from) {
    const isLarge = (one) => one && one.size >= large();
    const held = new Set([...frame.items.keys(), ...from.items.keys()].filter((piece) => isLarge(frame.items.get(piece)) || isLarge(from.items.get(piece))));
    const paint = [];
    for (let n = 0; n < MOST_LAYERS.paint; n += 1) {
      const [wanted, had] = [frame.paint[n]?.list ?? [], from.paint[n]?.list ?? []];
      const stays = had.filter((one) => held.has(one.piece));
      const list = [...wanted.filter((one) => !held.has(one.piece)), ...stays].sort((a, b) => a.depth - b.depth || a.front - b.front);
      if (list.length) paint[n] = { z: frame.paint[n]?.z ?? from.paint[n].z, time: now, list };
    }
    const whole = (group) => group?.list.some((one) => one.box[2] * one.box[3] >= large());
    const effects = [];
    for (let n = 0; n < MOST_LAYERS.effect; n += 1) effects[n] = whole(frame.effect[n]) || whole(from.effect[n]) ? from.effect[n] : frame.effect[n];
    const items = new Map([...frame.items].filter(([piece]) => !held.has(piece)));
    // What is large and new waits; what is large and gone stays a little.
    for (const piece of held) if (from.items.has(piece)) items.set(piece, { ...from.items.get(piece), still: true });
    return { time: now, light: frame.light, paint, effect: effects, items };
  }

  /** Puts the cards and words of a frame on the page. `wanted`: those there are, shown now or not. */
  function putLooks(frame, wanted) {
    for (const one of frame.items.values()) {
      if (!one.it || one.still) continue;
      dress(one.it, one.thing, one.seen, one.z);
      if (one.thing.film) steady(one.thing.film, one.box);
    }
    for (const [piece, it] of onScreen) {
      if (frame.items.has(piece) || wanted.has(piece)) continue;
      it.holder.remove();
      onScreen.delete(piece);
    }
  }

  /** A video's picture changes by itself and can't be held, so one that flashes is dimmed until it has calmed. */
  function steady(film, [, , w, h]) {
    if (film.broken || film.el.readyState < 2 || w * h < large()) return;
    const pixels = tiny(film.el, 16, 10);
    // One that can't be looked at can't be trusted either.
    let flashing = !pixels;
    if (pixels) {
      // One change sooner than the stage as a whole: a video has shown its frame before we have seen it.
      film.grid ??= make.guard(16, 10, { flashes: flashLimits.flashes - 0.5, field: 1 });
      film.grid.clear();
      film.grid.canvas(pixels);
      flashing = film.grid.flashing(now);
      film.grid.commit(now);
    }
    if (flashing) film.dimmed = now + 3000;
    film.el.style.filter = now < (film.dimmed ?? 0) ? 'brightness(0.15)' : '';
  }

  /** `forced`: the person said stop, and that is obeyed at once. */
  function present(frame, forced) {
    const wanted = new Set(frame.items.keys());
    const much = big(frame);
    // Nothing large there, or lately: nothing to judge, and nothing it costs.
    if (!grid && !much) {
      render('paint', frame, false);
      render('effect', frame, false);
      putLooks(frame, wanted);
      passed = frame;
      guarding = false;
      return;
    }
    grid ??= make.guard(ACROSS, Math.max(6, Math.round((ACROSS * tall) / wide)), flashLimits);
    let shown = frame;
    const tooMuch = flashes(shown) && !forced;
    if (tooMuch) {
      // The light is over everything, so a change of it can only wait whole.
      shown = frame.light === passed.light ? holdLarge(frame, passed) : null;
      if (!shown || flashes(shown)) {
        shown = { ...passed, items: new Map([...passed.items].map(([piece, one]) => [piece, { ...one, still: true }])) };
        flashes(shown);
      }
      frozen += 1;
    }
    render('paint', shown, false);
    putLooks(shown, wanted);
    grid.commit(now);
    passed = shown;
    guarding = tooMuch;
    if (!much && !guarding && grid.quiet(now)) grid = null;
  }

  let others = { pointers: [], front_window: false }; // what only the core knows it needs
  let wanted = JSON.stringify({ pointer: false, ground: false, keys: false });
  /** A panel that lets clicks through sees no pointer and no keys, so the app is told what to send, and when to stop. */
  function want() {
    const needs = JSON.stringify({
      pointer: things.some((t) => t.moves || (t.drawer === 'effect' && !!(rows.effects?.[t.name]?.wipes || rows.effects?.[t.name]?.pointer))),
      ground: things.some((t) => t.ground === 'windows'),
      keys: things.some((t) => t.keys || !!rows.forces?.[t.with.force]?.keys),
      ...(others.pointers.length && { pointers: others.pointers }),
      ...(others.front_window && { front_window: true }),
    });
    if (needs !== wanted) { wanted = needs; host.wants?.(JSON.parse(needs)); }
  }

  function effect(thing, seen) {
    const row = rows.effects?.[thing.name] ?? {};
    const all = !thing.size || !thing.size[1];
    const age = now - thing.born;
    return {
      // The core says which place it covers. Without that, its own size, or the whole stage.
      name: thing.name, piece: thing.piece, box: thing.box ?? (all ? [0, 0, wide, tall] : [seen.x - seen.wide / 2, seen.y - seen.tall / 2, seen.wide, seen.tall]),
      at: [seen.x, seen.y], age, for: thing.gone !== undefined ? thing.gone - thing.born : Number.isFinite(thing.for) ? thing.for + (row.out ?? 0) : undefined,
      many: thing.with.many, speed: thing.with.speed, colour: thing.with.colour, seed: thing.seed, pointer: cursor?.at, down: !!cursor?.down, see: seen.see,
      calm: quiet, with: thing.with,
    };
  }

  // ---- Time ----

  let asked = 0;
  let timer = 0;     // above 0 while it sleeps until something is due, -1 when it woke and has not caught up yet
  let last = null;
  let wakes = 0;     // when what it sleeps for is due
  let next;
  let resting = true;

  /** One step of the core. Its frame is read every time: a thing that comes to rest is in one frame only, once more. */
  function step(ms) {
    const answer = ask({ do: 'step', stage, ms });
    apply(answer.out);
    next = answer.next;
    const numbers = core.frame(stage);
    moving = !!numbers?.length;
    things.frame(numbers);
  }

  function advance(ms) {
    let left = ms;
    moving = false;
    do {
      const slice = Math.min(left, FRAME);
      left -= slice;
      now += slice;
      if (runs.size) step(slice);
      holding();
      watching();
    } while (left > 0.001);
  }

  /** The time since the last frame goes by. A sleep it chose counts in full, a frame that only came late does not. */
  function catchUp(time) {
    const passed = last === null ? 0 : Math.max(0, time - last);
    last = Math.max(last ?? time, time);
    // The screen is being taken. What breaks it begins once it is here.
    if (holds.size) { timer = 0; return; }
    if (!timer) return advance(Math.min(passed, 100));
    timer = 0;
    // Nothing moves while it sleeps, so all of that goes by in one step, however long it was.
    const still = Math.min(passed, Math.max(0, wakes - now - FRAME));
    now += still;
    if (runs.size) step(still);
    advance(passed - still);
  }

  /** What comes from outside happens now, not when the last frame was drawn. */
  function upToNow() {
    if (!timer || closed || care.asleep || page.hidden) return;
    if (timer > 0) view.clearTimeout(timer);
    timer = -1;
    catchUp(view.performance.now());
    asked ||= view.requestAnimationFrame(tick);
  }

  /** What there is, is drawn. True while something moves. */
  function shown() {
    const alive = draw();
    // A piece still on its way has nothing to be drawn into any more.
    const nothing = !things.size && !runs.size && !sentences.size && !guarding;
    if (nothing && !resting) { resting = true; settle(); host.rest?.(); }
    return alive || moving;
  }

  /** When nothing is left, what a moment changed about the light and the look is gone too. */
  function settle() {
    for (const name of Object.keys(things.world.settings)) set(name, undefined);
  }

  function tick(time) {
    asked = 0;
    catchUp(time);
    sleep(shown());
  }

  function sleep(alive) {
    timer = 0;
    if (closed || care.asleep || clock !== 'screen') return;
    // What is on its way wakes the stage when it arrives.
    if (alive) { asked ||= view.requestAnimationFrame(tick); return; }
    const sentence = Math.min(Infinity, ...[...sentences.values()].map((s) => s.until - now));
    const film = Math.min(Infinity, ...[...films].map((thing) => overAt(thing) - now));
    const due = Math.min(sentence, redraw, film, runs.size ? (next === null ? Infinity : next ?? 100) : Infinity);
    if (due === Infinity) { last = null; return; }
    wakes = now + due;
    timer = view.setTimeout(() => { timer = -1; asked ||= view.requestAnimationFrame(tick); }, Math.max(0, due - FRAME));
  }

  /** Something happened: draw it at the next frame. */
  function wake() {
    if (closed || care.asleep || clock !== 'screen' || page.hidden) return;
    if (timer > 0) { view.clearTimeout(timer); timer = -1; }
    asked ||= view.requestAnimationFrame(tick);
  }

  const hidden = () => {
    if (page.hidden || care.asleep) {
      if (asked) view.cancelAnimationFrame(asked);
      if (timer > 0) view.clearTimeout(timer);
      asked = timer = 0;
    } else {
      // The time it was hidden never happened.
      last = null;
      wake();
    }
  };
  page.addEventListener?.('visibilitychange', hidden);

  // ---- Commands ----

  function set(name, value) {
    if (value === undefined) delete things.world.settings[name];
    else things.world.settings[name] = value;
    if (name === 'light') {
      light = value ?? 'as-is';
      for (const it of layers.paint) it?.draws?.light(light, 600);
    }
  }

  function sentence(run, words) {
    sentences.get(run)?.look?.remove();
    const entry = { words, until: now + Math.max(4000, words.length * 70), look: null };
    sentences.set(run, entry);
    const made = looks.make('subtitle', { words, seed: run });
    const holder = page.createElement('div');
    holder.style.cssText = 'position:absolute;left:0;right:0;bottom:6%;display:flex;justify-content:center;z-index:9999';
    holder.append(made.el);
    box.append(holder);
    made.play?.(1e6);
    entry.look = holder;
  }

  const keys = new Map();            // run -> the name its starter gave it
  /** Everything said about a moment carries its key. */
  const keyed = (c) => (keys.has(c.run) ? { ...c, key: keys.get(c.run) } : c);
  /** The runs a number or a key stands for. */
  const runsOf = (which) => (which === undefined || which === null ? [] : [...keys].filter(([, key]) => key === which).map(([run]) => run)
    .concat(typeof which === 'number' ? [which] : []));

  const hush = (piece) => {
    const run = sounding.get(piece);
    sounding.delete(piece);
    spoken.delete(piece);
    host.hush?.(keyed({ c: 'hush', piece, ...(run !== undefined && { run }) }));
  };

  const take = openTakes(rows, seed);

  const DO = {
    show: (c) => {
      runs.add(c.run);
      const thing = things.show(c, now);
      if (thing.drawer === 'paint') source(thing);
    },
    pick: (c) => { runs.add(c.run); things.pick(c, now); },
    move: (c) => things.move(c, now),
    change: (c) => {
      const width = things.get(c.piece)?.size?.[0];
      const thing = things.change(c, now);
      if (!c.size || thing?.drawer !== 'look') return;
      const it = onScreen.get(c.piece);
      // Words and cards are laid out for a width: only a new width needs them made again.
      if (it && Math.abs(c.size[0] - width) < 1) return measure(thing, it);
      it?.holder.remove();
      onScreen.delete(c.piece);
    },
    leave: (c) => things.leave(c, now),
    clear: (c) => {
      things.clear(c.run);
      for (const [piece, run] of sounding) if (run === c.run) hush(piece);
    },
    sound: (c) => {
      sounding.set(c.piece, c.run);
      const command = keyed({ ...c, ...take(c) });
      // The sound of a video waits for its picture. In a film both are put where they belong.
      if (c.of === undefined || clock !== 'screen') host.sound?.(command);
      else voices.set(c.of, command);
    },
    hush: (c) => { if (sounding.has(c.piece)) hush(c.piece); },
    say: (c) => host.say?.(keyed(c)),
    tap: (c) => host.tap?.(keyed(c)),
    set: (c) => { set(c.name, c.value); host.set?.(keyed(c)); },
    unset: (c) => { set(c.name, undefined); host.unset?.(keyed(c)); },
    wants: (c) => { others = { pointers: c.pointers ?? [], front_window: !!c.front_window }; want(); },
    app: (c) => host.app?.(keyed(c)),
    tell: (c) => host.tell?.(keyed(c)),
    count: (c) => host.count?.(keyed(c)),
    words: (c) => { if (quiet) sentence(c.run, c.words); host.words?.(keyed(c)); },
    ended: (c) => {
      runs.delete(c.run);
      const told = keyed(c);
      keys.delete(c.run);
      // `left`: how many under the same key go on.
      host.ended?.(told.key === undefined ? told : { ...told, left: runsOf(told.key).filter((run) => run !== c.run).length });
    },
  };

  function apply(commands) {
    if (!commands?.length) return;
    resting = false;
    for (const command of commands) DO[command.c]?.(command);
  }

  /** A call to the core, what it answers done at once. */
  function tell(call) {
    const answer = ask({ ...call, stage });
    apply(answer.out);
    if (runs.size) step(0);
    if (clock === 'screen') wake();
    else draw();
    return answer;
  }

  // ---- The pointer ----

  let cursor = null;
  let press = null;
  let shook = { x: null, way: 0, turns: [], far: 0, until: 0 };
  const wiped = new Map();

  const hear = (event) => tell({ do: 'hear', event });
  const about = (thing) => ({ piece: thing.piece, run: thing.run, thing: thing.thing, name: me });
  /** A hand goes on between two frames, so it has a clock of its own. */
  const handTime = () => (clock === 'screen' ? view.performance.now() : now);

  /** Points a second to the right and down, or nothing when it was a tap: the last bit of the way, or else all of it. */
  function thrown({ from, moved, trail }, at) {
    if (!moved) return null;
    const time = handTime();
    const [then, x, y] = trail.findLast(([then]) => time - then >= THROW) ?? trail[0];
    const way = [at[0] - x, at[1] - y].map((far) => (far * 1000) / Math.max(16, time - then));
    if (Math.hypot(...way) > SLOWEST) return way.map(Math.round);
    const all = [at[0] - from[0], at[1] - from[1]];
    const far = Math.hypot(...all);
    return far > SLIP ? all.map((one) => Math.round((one * SLOWEST) / far)) : null;
  }

  function holding() {
    if (!press || press.held || press.moved || now - press.at < HOLD) return;
    press.held = true;
    hear({ on: 'hold', ...about(press.thing) });
  }

  function shaking(x) {
    const counts = rows.events?.shake?.counts;
    if (!counts) return;
    if (shook.x === null) { shook.x = x; return; }
    const step = x - shook.x;
    if (Math.abs(step) < counts.step) return;
    const way = Math.sign(step);
    if (way !== shook.way) {
      if (shook.far > counts.far) shook.turns.push(now);
      shook.way = way;
      shook.far = 0;
    }
    shook.far += Math.abs(step);
    shook.x = x;
    shook.turns = shook.turns.filter((t) => now - t < counts.within);
    if (shook.turns.length >= counts.turns && now > shook.until) {
      shook.until = now + counts.rest;
      shook.turns = [];
      if (runs.size) hear({ on: 'shake', name: me });
    }
  }

  function wipe(from, to) {
    for (const { thing, view: seen } of things.views(now).list) {
      if (thing.drawer !== 'effect' || !rows.effects?.[thing.name]?.wipes) continue;
      const it = layers.effect[thing.layer ?? 0];
      const share = it?.draws?.wipe(effect(thing, seen), from, to);
      if (share > (wiped.get(thing.piece) ?? 0) + 0.05) {
        wiped.set(thing.piece, share);
        hear({ on: 'wipe', ...about(thing), wiped: Math.round(share * 100) / 100 });
      }
    }
  }

  /** Was it the little cross in a card's upper right corner? */
  function onCross(thing, [x, y]) {
    if (thing.kind !== 'card' && thing.kind !== 'video') return false;
    const [dx, dy] = turned(x - thing.view.x, y - thing.view.y, -thing.view.turn);
    return dx > thing.view.wide / 2 - CROSS && dy < -thing.view.tall / 2 + CROSS;
  }

  const held = new Set();
  /** A key by any name a browser or an app gives it: `ArrowLeft` and `left` are the same key. */
  function key(name, down = true) {
    const word = name === ' ' ? 'space' : String(name).replace(/^Arrow/, '').toLowerCase();
    if (down === held.has(word)) return;
    if (down) held.add(word);
    else held.delete(word);
    if (!runs.size) return;
    ask({ do: 'pointer', stage, who: me, at: cursor?.at ?? [wide / 2, tall / 2], down: !!cursor?.down, keys: [...held] });
    if (down) hear({ on: 'key', key: word });
  }

  /** `{x, y, down, who, keys}`, or `at: [x, y]`. */
  function pointer(p) {
    const at = (p.at ?? [p.x, p.y]).map((points) => points / small);
    const down = !!p.down;
    // Somebody else's pointer presses nothing here. The core knows what their hand does.
    if (p.who && p.who !== me) {
      if (runs.size) ask({ do: 'pointer', stage, who: p.who, at, down, keys: p.keys ?? [] });
      return wake();
    }
    const was = cursor;
    cursor = { at, down, time: now, before: was && { at: was.at, time: was.time } };
    if (runs.size) ask({ do: 'pointer', stage, who: me, at, down, keys: p.keys ?? [...held] });
    shaking(at[0]);
    if (was && (was.at[0] !== at[0] || was.at[1] !== at[1])) wipe(was.at, at);
    if (down && !was?.down) {
      const thing = things.under(...at);
      if (thing) press = { thing, at: now, from: at, moved: false, held: false, trail: [[handTime(), ...at]] };
      if (thing && clock === 'screen') view.setTimeout(() => { if (press?.thing === thing) { upToNow(); advance(Math.max(0, HOLD - (now - press.at))); holding(); wake(); } }, HOLD);
    } else if (press && down) {
      if (Math.hypot(at[0] - press.from[0], at[1] - press.from[1]) > 8) press.moved = true;
      press.trail.push([handTime(), ...at]);
      // One that is older than the throw stays, so there is always something to measure from.
      while (press.trail.length > 2 && handTime() - press.trail[1][0] >= THROW) press.trail.shift();
    } else if (press && !down) {
      const way = thrown(press, at);
      const { thing, at: since, held: long } = press;
      press = null;
      if (long) hear({ on: 'let-go', ...about(thing), held: Math.round(now - since) });
      if (way) hear({ on: 'flick', ...about(thing), way });
      else if (!long) hear({ on: onCross(thing, at) ? 'close' : 'tap', ...about(thing) });
    }
    wake();
  }

  // ---- What the app calls ----

  /** Commands that came with a start: whose they are must be known before they are done. */
  function begun(call, key) {
    const answer = ask({ ...call, stage });
    const started = answer.runs?.map((one) => one.run) ?? (answer.run !== undefined ? [answer.run] : []);
    if (key !== undefined && key !== null) for (const run of started) keys.set(run, key);
    for (const run of started) if (!(answer.out ?? []).some((c) => c.c === 'ended' && c.run === run)) runs.add(run);
    apply(answer.out);
    if (runs.size) step(0);
    if (clock === 'screen') wake();
    else draw();
    return { answer, run: started[0] };
  }

  /** `which`: a run's number or a key. Left out: everything, in the same frame. */
  function stop(which) {
    const all = which === undefined || which === null;
    const chosen = all ? [] : runsOf(which);
    if (!all && !chosen.length) return;
    const is = (run) => all || chosen.includes(run);
    if (all) things.clear();
    else chosen.forEach((run) => things.clear(run));
    for (const [piece, run] of sounding) if (is(run)) hush(piece);
    for (const [run, entry] of sentences) if (is(run)) { entry.look?.remove(); sentences.delete(run); }
    for (const [coming, run] of holds) if (is(run)) holds.delete(coming);
    press = null;
    if (all) { runs.clear(); films.clear(); settle(); }
    else chosen.forEach((run) => runs.delete(run));
    draw(true);
    for (const run of all ? [undefined] : chosen) apply(ask({ do: 'stop', stage, run }).out);
    wake();
  }

  function resize(anyway) {
    const [w, h] = measureRoot();
    if (anyway !== true && w === wide && h === tall) return;
    const by = [w / wide, h / tall];
    [wide, tall] = [w, h];
    frameBox();
    Object.assign(things.world, { wide, tall });
    for (const list of Object.values(layers)) for (const it of list) if (it?.draws) size(it);
    grid = null;
    passed = empty();
    births.clear();
    // The core puts each thing at the same share of the new size, and that is where it is, without a slide.
    apply(ask({ do: 'size', stage, wide, tall }).out?.map((c) => (c.c === 'change' ? { ...c, by } : c)));
    draw();
    wake();
  }
  const watch = view.ResizeObserver ? new view.ResizeObserver(() => resize()) : null;
  watch?.observe(root);

  // The first canvas is made now, so the first moment starts without a wait.
  layer('paint', 0);
  await Promise.all(waiting);

  const calls = {
    start(row, { key, kept, event, blanks, people, test, facts, by, again, boxes, own, inside, most_ms, seed: luck } = {}) {
      // Whatever comes of it, the app hears `rest` when nothing is left.
      resting = false;
      // `kept`: what `keep` once gave. It is simply there again.
      const call = kept ? { do: 'back', kept: [kept] } : { do: 'start', row, event, blanks, people, test, facts, by, again, boxes, own, inside, most_ms, seed: luck };
      const { answer, run } = begun(call, key);
      if (answer.ok === false) { wake(); throw new Error(answer.words); }
      return run;
    },
    hear,
    sounded,
    fill: (which, blanks) => { for (const run of runsOf(which)) tell({ do: 'fill', run, blanks }); },
    /** Switched off, not stopped: what stays leaves and the goodbye plays. */
    end: (which) => { for (const run of runsOf(which)) tell({ do: 'end', run }); },
    /** Every moment that wants to be there again after a restart, under its key. */
    keep: () => (ask({ do: 'keep', stage }).kept ?? []).map(({ run, ...kept }) => ({ key: keys.get(run) ?? null, kept })),
    /** Where the window in front is, for who asked for it. */
    frontWindow(box) { tell({ do: 'front_window', box: box && box.map((points) => points / small) }); },
    stop,
    pointer,
    key,
    ground(boxes) { ask({ do: 'ground', stage, boxes: boxes.map((b) => b.map((points) => points / small)) }); wake(); },
    /** A share of a normal screen's points that one point of this box is: 1 is the screen itself. */
    zoom(value) {
      if (within(value) === small) return;
      small = within(value);
      resize(true);
    },
    /** The computer saves power, is hot, or its screen sleeps. */
    care(how) {
      Object.assign(care, how);
      hidden();
      resize(true);
    },
    calm(on) {
      quiet = !!on;
      things.calm(quiet);
      for (const it of layers.paint) it?.draws?.calm?.(quiet);
      if (!quiet) for (const [run, entry] of sentences) { entry.look?.remove(); sentences.delete(run); }
      tell({ do: 'calm', calm: quiet });
    },
  };
  for (const [name, does] of Object.entries(calls)) calls[name] = (...given) => { upToNow(); return does(...given); };

  return {
    ...calls,
    /** Only when the clock is `hand`. Answers when everything on the way has arrived and been drawn. */
    async step(ms) {
      advance(ms);
      shown();
      while (waiting.size) { await Promise.all(waiting); draw(); }
    },
    get busy() { return runs.size > 0 || things.size > 0; },
    get runs() { return [...runs]; },
    get held() { return frozen; },
    close() {
      stop();
      closed = true;
      hidden();
      watch?.disconnect();
      page.removeEventListener?.('visibilitychange', hidden);
      for (const it of layers.paint) it?.draws?.close();
      for (const it of layers.effect) it?.draws?.close();
      box.remove();
    },
  };
}
