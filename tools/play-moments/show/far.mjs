// One moment on several computers. The one who starts it has the only true stage; the others draw what it says.
// Both ends are a core to the player: an object with `call` and `frame`. Nothing here touches a page or reads a clock.
// See “Two computers, one moment” in HOW-THE-PARTS-TALK.md.

/** Numbers for what an end shows or plays by itself. The core counts its pieces from 1 and never comes this far. */
const OWN = 16_000_000;
const GOODBYE = 8_000_000;
/** How long a player may sleep during a game. What comes over the line in the meantime is seen then. */
const LOOK = 30;
/** Steps in one second of the numbers in a frame: a ten-thousandth of a screen is a quarter of a point. */
const FINE = 10_000;
const SPEED = 1000;
const NUMBERS = 6;
/** A finger's width of room round small things, as the player gives it. */
const ROOM = 22;
const EMOJI = /\p{Extended_Pictographic}|\p{Regional_Indicator}|[#*0-9]️?⃣/u;
/** What a hand can do that a place alone doesn't say. The player notices these, so nobody has to work them out twice. */
const DID = ['tap', 'hold', 'let-go', 'flick', 'close', 'shake', 'key'];
// Letters are words the person may be typing: only a row that listens for them gets them.
const KEYS = ['left', 'right', 'up', 'down', 'space', 'enter'];
const LETTER = /^([\p{L}\p{N}]|space|enter|backspace)$/u;

const within = (value, least, most) => Math.min(most, Math.max(least, value));
const isNumber = Number.isFinite;
const isPair = (value) => Array.isArray(value) && value.length === 2 && value.every(isNumber);
const round = (value, steps = 1e5) => Math.round(value * steps) / steps;
const bytes = (value) => new TextEncoder().encode(JSON.stringify(value)).length;
const all = (steps) => (steps ?? []).flatMap((step) => [step, ...(step.pick ?? []).flatMap((option) => all(option.do))]);
const lists = (row) => [row?.do, row?.goodbye, ...(row?.while ?? []).map((one) => one.do)].flatMap(all);
const triggers = (row) => [...(row?.while ?? []).flatMap((one) => one.when ?? []), ...(row?.ends ?? [])];
/** Is it played by typing? Only then do letters leave a computer. */
const isTyped = (row) => triggers(row).some((when) => when.on === 'typed');
const mayPress = (key, row, typed = false) => typeof key === 'string' && (KEYS.includes(key) || ((typed || isTyped(row)) && LETTER.test(key)));

// ---- Shares of a screen: 1440 × 900 and 2560 × 1440 play the same table ----

/** Places are shares of both sides. Sizes are shares of the width, as in a row; only light covers a share of the height. */
const measures = (kind, wide, tall) => ({ at: [wide, tall], size: [wide, kind === 'effect' ? tall : wide], box: [wide, tall, wide, tall] });

function resized(command, kind, wide, tall, change) {
  const out = { ...command };
  for (const [name, by] of Object.entries(measures(kind, wide, tall))) {
    if (Array.isArray(out[name])) out[name] = out[name].map((value, side) => (value === null ? null : change(value, by[side])));
  }
  return out;
}
const toShares = (command, kind, wide, tall) => resized(command, kind, wide, tall, (points, by) => round(points / by));
const toPoints = (command, kind, wide, tall) => resized(command, kind, wide, tall, (share, by) => share * by);

/** Sixty pieces of confetti differ only in their place, so each says only what is new since the one before it. */
function pack(commands) {
  let before = {};
  return commands.map((command) => {
    if (command.c !== 'show') return command;
    const short = { c: 'show' };
    for (const name of new Set([...Object.keys(before), ...Object.keys(command)])) {
      if (JSON.stringify(before[name]) !== JSON.stringify(command[name])) short[name] = command[name] ?? null;
    }
    before = command;
    return short;
  });
}

function unpack(commands) {
  let before = {};
  return commands.map((command) => (command?.c === 'show' ? (before = { ...before, ...command }) : command));
}

/** What is on the stage as the commands tell it, in the order it was made. */
function openTable() {
  const things = new Map();
  const loops = new Map();
  const DO = {
    show: (c) => things.set(c.piece, { ...c }),
    pick: (c) => things.set(c.piece, { ...c, kind: 'pick' }),
    change(c) {
      const thing = things.get(c.piece);
      if (!thing) return;
      for (const name of ['at', 'size', 'box', 'words', 'name', 'kind', 'moves', 'flip']) if (c[name] !== undefined) thing[name] = c[name];
      if (c.with) thing.with = { ...thing.with, ...c.with };
    },
    leave: (c) => things.delete(c.piece),
    sound: (c) => c.loop && loops.set(c.piece, c),
    hush: (c) => loops.delete(c.piece),
    clear: () => { things.clear(); loops.clear(); },
  };
  return {
    things,
    loops,
    take: (command) => DO[command.c]?.(command),
    /** The front thing that takes clicks at a place. `where` says where each one is, or was. */
    under([x, y], wide, tall, where = (thing) => thing.at) {
      let found = null;
      for (const thing of things.values()) {
        const at = thing.taps && where(thing);
        if (!at) continue;
        const [half, high] = [thing.size?.[0] ?? 0, thing.size?.[1] ?? (thing.size?.[0] ?? 0) * 0.3].map((share) => Math.max(ROOM, (share * wide) / 2));
        if (Math.abs(x - at[0]) * wide <= half && Math.abs(y - at[1]) * tall <= high && (thing.front ?? 0) >= (found?.front ?? 0)) found = thing;
      }
      return found;
    },
  };
}

/** One line of words this end shows by itself: who is waited for, who has left. */
function openNote(rows) {
  let up = null;
  let count = 0;
  return (wanted, name, run, wide, tall) => {
    const key = wanted ? `${wanted} ${name}` : null;
    if (key === (up?.key ?? null)) return [];
    const out = up ? [{ c: 'leave', piece: up.piece, leave: 'fade' }] : [];
    up = null;
    if (!wanted) return out;
    const { text, look, size, place } = rows.together[wanted];
    up = { key, piece: OWN + (count += 1) };
    out.push({ c: 'show', piece: up.piece, run, thing: 'words', kind: 'words', words: text.replace('{name}', name), at: [place[0] * wide, place[1] * tall],
      size: [size * wide, null], front: 2 ** 31, move: 'appear', with: { look, depth: 1 }, moves: false, taps: false, for: 'stay', seed: 1 });
    return out;
  };
}

const message = (id, k, more) => ({ type: 'moment', say: 'game', id, k, ...more });

// ---- The computer that started it ----

/**
 * The core for the player of whoever starts the game. It plays one game on a stage of its own and tells the others.
 * `people`: everybody in it, the starter too, first the one with the left edge. `say(message, lane, to)`: `lane` is `cursor`
 * or `control`, `to` a name, or nothing for everybody. `hear(message, from)`: `from` is the person whose connection was checked.
 */
export function openShared({ core, say, people, me, id }) {
  const rows = core.rows;
  const value = (name) => rows.together[name].value;
  const table = openTable();
  const note = openNote(rows);
  const others = new Map(people.filter((name) => name !== me).map((name) => [name, { heard: -value('silent-ms') - 1, n: 0, did: 0, at: [0.5, 0.5], keys: [], asked: -Infinity, word: null }]));
  const seats = [...people];
  const mine = { word: null };
  let [stage, wide, tall, run, row, fewest] = [null, 1440, 900, null, null, 1];
  let now = 0;            // this end's time: it goes on while everybody waits
  let count = 0;          // of the messages that must all arrive
  let begun = 0;
  let held = null;        // what the start brought, until everybody is there to see it
  let waiting = null;
  let leaving = null;
  let still = true;
  let over = false;
  let between = 1;        // what a hand sets off comes after the picture of this moment, what a step does belongs to it
  let fresh = [];         // what a friend's hand set off, for this end's own player
  let sent = { at: -Infinity, gap: 0 };
  const pending = new Map();  // piece -> where it is, not told yet
  const awake = new Map();    // piece -> what was told last, and when, until it is known to rest
  const trail = new Map();    // piece that takes clicks -> where it was lately

  const tell = (k, lane, more, to) => { if (others.size) say(message(id, k, more), lane, to); };
  const surely = (more) => tell('do', 'control', { n: (count += 1), t: Math.round(now) + between, ...more });

  /** Commands go to everybody in order, cut so that no message is too long. */
  function pass(out) {
    const told = [];
    for (const command of out ?? []) {
      if (command.c === 'app' ? command.thing !== 'cursor' : !Object.hasOwn(FIELDS, command.c)) continue;
      const { run: _, ground: __, where: ___, row: ____, ...rest } = command;
      const short = toShares(rest, command.kind ?? table.things.get(command.piece)?.kind, wide, tall);
      table.take(short);
      if (command.c === 'leave' || short.at) for (const known of [pending, awake, trail]) known.delete(command.piece);
      if (command.c === 'clear') for (const known of [pending, awake, trail]) known.clear();
      told.push(short);
      over ||= command.c === 'ended';
    }
    for (let from = 0, till; from < told.length; from = till) {
      till = told.length;
      while (till > from + 1 && bytes(pack(told.slice(from, till))) > value('message-bytes')) till = from + Math.ceil((till - from) / 2);
      surely({ out: pack(told.slice(from, till)) });
    }
  }

  /** What this end's own player gets of it. The pointers of the others come with the game, so no app has to send them. */
  function own(out) {
    const typed = isTyped(row);
    return (out ?? []).map((c) => (c.c === 'wants' ? { ...c, pointers: (c.pointers ?? []).filter((name) => !people.includes(name)) } : typed && c.c === 'show' ? { ...c, keys: true } : c));
  }

  function ask(call) {
    const answer = core.call({ ...call, stage });
    if (!answer.out) return answer;
    const out = own(answer.out);
    pass(out);
    return { ...answer, out };
  }

  const point = (who, at, keys) => ask({ do: 'pointer', who, at: [at[0] * wide, at[1] * tall], down: false, keys });

  function start(asked) {
    row = typeof asked.row === 'string' ? rows.moments[asked.row] : asked.row;
    fewest = core.call({ do: 'check', row }).row?.people?.[0] ?? 1;
    // Whoever has a hand in the game has it from the first step on. A hand nobody knows would count as the starter's.
    for (const [who, one] of others) point(who, one.at, []);
    const answer = core.call({ ...asked, stage, people: seats });
    if (!answer.ok) return answer;
    run = answer.run;
    begun = now;
    held = answer.out ?? [];
    return { ...answer, out: [] };
  }

  /** Everything as it stands, for somebody who comes late or lost the thread. */
  function whole() {
    const things = [...table.things.values()].map(({ kind, ...thing }) => (kind === 'pick' ? { ...thing, kind, c: 'pick' } : { ...thing, kind, c: 'show', back: true, move: null }));
    return [...table.loops.values(), ...things];
  }

  function sendWhole(to) {
    const parts = [[]];
    let size = 0;
    for (const command of whole()) {
      size += bytes(command);
      if (size > value('message-bytes')) { parts.push([]); size = bytes(command); }
      parts.at(-1).push(command);
    }
    parts.forEach((out, part) => tell('now', 'control', { n: count, t: Math.round(now), part, of: parts.length, out: pack(out) }, to));
  }

  function leave(name) {
    if (!others.delete(name) || over || run === null) return;
    const enough = others.size + 1 >= fewest;
    leaving = { name, at: now, ends: !enough };
    // It never began, so there is nothing to see but its end.
    if (held && !enough) held = core.call({ do: 'stop', stage }).out ?? [];
    surely({ left: name });
    fresh.push(...(ask({ do: 'hear', event: { on: 'left', name } }).out ?? []));
  }

  // ---- What the others do ----

  /** Letters become a word as they are typed. Nobody has to press a key to send it. */
  function typed(who, one, key) {
    if (!isTyped(row) || !LETTER.test(key)) return;
    const word = one.word && now - one.word.at < value('word-ms') ? one.word.text : '';
    const text = key === 'enter' ? '' : key === 'backspace' ? word.slice(0, -1) : (word + (key === 'space' ? ' ' : key)).slice(-40);
    one.word = { text, at: now };
    if (text.trim()) return ask({ do: 'hear', event: { on: 'typed', words: text.trim(), name: who } }).out;
  }

  /** What was under a place in the picture somebody saw when they pressed, a little while ago. */
  function seen(at, time) {
    const then = within(isNumber(time) ? time : now, now - value('look-back-ms'), now);
    return table.under(at, wide, tall, (thing) => {
      const list = trail.get(thing.piece);
      const next = list?.findIndex((one) => one.t > then) ?? -1;
      return (next < 0 ? list?.at(-1) : list[Math.max(0, next - 1)])?.at ?? thing.at;
    });
  }

  function did(who, one, { on, x, y, s, way, held: long, key }) {
    const here = isPair([x, y]) ? [within(x, 0, 1), within(y, 0, 1)] : one.at;
    const hear = (event) => fresh.push(...(ask({ do: 'hear', event: { on, name: who, ...event } }).out ?? []));
    if (on === 'shake') return hear({});
    if (on === 'key') {
      if (!mayPress(key, row)) return;
      hear({ key });
      fresh.push(...(typed(who, one, key) ?? []));
      return;
    }
    if (on === 'tap') one.pressed = seen(here, s)?.piece;
    const piece = one.pressed;
    if (piece === undefined && on !== 'tap') return;
    const far = isPair(way) && [way[0] * wide, way[1] * tall].map((points, side) => within(points, -5 * [wide, tall][side], 5 * [wide, tall][side]));
    hear({ ...(piece !== undefined && { piece }), ...(on === 'flick' && far && { way: far }), ...(on === 'let-go' && { held: within(Number(long) || 0, 0, 60_000) }) });
  }

  function hear(said, from) {
    const one = others.get(from);
    if (said?.id !== id || !seats.includes(from)) return;
    if (over || !one) return void (said.k !== 'bye' && say(message(id, 'over'), 'control', from));
    // Who has not asked how things stand can't draw yet, so nothing begins without them.
    if (said.k === 'again' || one.asked > -Infinity) one.heard = now;
    if (said.k === 'bye') return leave(from);
    if (said.k === 'again') {
      if (now - one.asked < 200) return;
      one.asked = now;
      return sendWhole(from);
    }
    if (said.k !== 'hand') return;
    if (isNumber(said.n) && said.n > one.n) {
      one.n = said.n;
      if (isPair([said.x, said.y])) one.at = [within(said.x, 0, 1), within(said.y, 0, 1)];
      if (Array.isArray(said.keys)) one.keys = said.keys.filter((key) => mayPress(key, row)).slice(0, 8);
      if (stage !== null) point(from, one.at, one.keys);
    }
    if (!DID.includes(said.on) || !(said.did > one.did)) return;
    one.did = said.did;
    if (!still) did(from, one, said);
  }

  // ---- Time ----

  function step(ms) {
    now += ms;
    const out = fresh;
    fresh = [];
    if (over || run === null) return { ok: true, out, next: over ? null : LOOK };
    const missing = [...others].filter(([, one]) => now - one.heard > value('silent-ms')).map(([name]) => name);
    for (const name of missing) if (now - others.get(name).heard > value('gone-ms')) leave(name);
    if (leaving && now - leaving.at > value('bye-ms')) {
      const { ends } = leaving;
      leaving = null;
      if (ends) {
        out.push(...note(null), ...(ask({ do: 'end', run }).out ?? []));
        fewest = 0;
      }
    }
    const here = 1 + others.size - missing.filter((name) => others.has(name)).length;
    waiting = fewest && here < Math.max(fewest, Math.min(2, others.size + 1)) ? missing.find((name) => others.has(name)) ?? null : null;
    still = waiting !== null || !!leaving?.ends;
    // Friends who come at once are not waited for in words.
    const says = waiting && (!held || now - begun > value('patience-ms')) ? waiting : null;
    out.push(...note(leaving ? 'left' : says && 'waiting', leaving?.name ?? says, run, wide, tall));
    let next = LOOK;
    if (!still) {
      if (held) {
        // Everybody is there: it begins for all of them in the same moment.
        const first = own(held);
        held = null;
        pass(first);
        out.push(...first);
      }
      for (const one of others.values()) one.seen = one.n;
      between = 0;
      const answer = ask({ do: 'step', ms });
      between = 1;
      out.push(...(answer.out ?? []));
      next = Math.min(LOOK, answer.next ?? LOOK);
      gather(core.frame(stage));
    }
    if (!over) picture();
    return { ok: true, out, next };
  }

  /** What moved since the last picture, and what has come to rest. */
  function gather(numbers) {
    for (let i = 0; i < numbers.length; i += 8) {
      const [piece, x, y, turn, across, down] = numbers.subarray(i, i + 6);
      const thing = table.things.get(piece);
      if (!thing) continue;
      thing.at = [round(x / wide), round(y / tall)];
      const place = [piece, Math.round((x / wide) * FINE), Math.round((y / tall) * FINE), Math.round(turn), Math.round((across / wide) * SPEED), Math.round((down / tall) * SPEED)];
      pending.set(piece, place);
      awake.set(piece, { place, t: now });
      if (!thing.taps) continue;
      const list = trail.get(piece) ?? [];
      list.push({ t: now, at: thing.at });
      while (list.length > 2 && list[1].t < now - value('look-back-ms')) list.shift();
      trail.set(piece, list);
    }
    // Pictures may be lost. The last place of a thing may not.
    const rests = [];
    for (const [piece, { place, t }] of awake) {
      if (now - t < 100) continue;
      awake.delete(piece);
      rests.push([Math.round(t), ...place.slice(0, 4)]);
    }
    if (rests.length) surely({ rests });
  }

  function picture() {
    const quiet = now - sent.at;
    if (pending.size ? quiet < sent.gap : quiet < value('beat-ms')) return;
    let last = 0;
    const p = [...pending.values()].sort((one, other) => one[0] - other[0]).flatMap(([piece, ...rest]) => {
      const by = piece - last;
      last = piece;
      return [by, ...rest];
    });
    const said = { t: Math.round(now), p, h: seats.map((name) => others.get(name)?.seen ?? 0), ...(waiting && !held && { w: waiting }) };
    tell('at', 'cursor', said);
    // The steps of a screen are a little uneven, so it need not be later than the time by more than half of one.
    sent = { at: now, gap: Math.max(value('frame-ms') - 4, (bytes(said) * 1000) / value('frame-bytes-a-second')) };
    pending.clear();
  }

  return {
    rows,
    hear,
    /** The road knows that somebody has gone: their connection was closed, or they were taken out of the room. */
    left: leave,
    get over() { return over; },
    frame: () => (still || over || stage === null ? new Float32Array(0) : core.frame(stage)),
    call(asked) {
      if (asked.do === 'open') {
        ({ wide, tall } = asked);
        const answer = core.call({ ...asked, me });
        stage = answer.stage ?? null;
        return answer;
      }
      if (asked.stage === undefined || asked.stage !== stage) return core.call(asked);
      if (asked.do === 'start') return run === null ? start(asked) : { ok: false, words: 'This stage plays one game.' };
      if (asked.do === 'step') return step(asked.ms);
      if (asked.do === 'size') {
        ({ wide, tall } = asked);
        // The others have screens of their own.
        return core.call(asked);
      }
      const answer = ask(asked);
      fresh.push(...(answer.out ?? []));
      if (asked.do === 'hear' && asked.event?.on === 'key') fresh.push(...(typed(me, mine, asked.event.key) ?? []));
      if (asked.do === 'close') stage = null;
      // The player drops what these two bring, so it waits for the next step. Whatever a friend's hand set off earlier comes first.
      if (asked.do !== 'pointer' && asked.do !== 'ground') { answer.out = fresh; fresh = []; } else delete answer.out;
      return answer;
    },
  };
}

// ---- What comes in from another computer ----

/** What a command from another computer may be, and what it may say. Everything else is left out. */
const FIELDS = {
  show: ['piece', 'thing', 'kind', 'name', 'words', 'at', 'size', 'box', 'front', 'move', 'with', 'moves', 'taps', 'keys', 'who', 'for', 'seed', 'back'],
  pick: ['piece', 'thing', 'look', 'names', 'won', 'ms', 'at', 'size', 'front', 'move', 'with', 'for', 'seed'],
  move: ['piece', 'move', 'ms'],
  change: ['piece', 'ms', 'with', 'size', 'at', 'box', 'words', 'kind', 'name', 'moves', 'into', 'goes', 'flip'],
  leave: ['piece', 'leave'],
  clear: [],
  sound: ['piece', 'kind', 'name', 'loud', 'loop', 'speed'],
  hush: ['piece'],
  say: ['words', 'voice', 'loud'],
  tap: ['name'],
  app: ['thing', 'who', 'move', 'with', 'for', 'gone', 'back'],
  words: ['words'],
  ended: ['why'],
};
const DRAWN = ['picture', 'effect', 'video', 'face'];
const HEARD = ['sound', 'song'];

/** `clean`: the core's own way with words from outside. `pieces`: names like `picture:my-dog` that came with the invitation. */
function openGate({ rows, clean, people, row, pieces }) {
  const is = (table, name) => typeof name === 'string' && Object.hasOwn(rows[table] ?? {}, name);
  const words = (value) => (typeof value === 'string' ? clean(value) : undefined);
  const number = (least, most) => (value) => (isNumber(value) ? within(value, least, most) : undefined);
  const yes = (value) => (typeof value === 'boolean' ? value : undefined);
  const list = (check, long) => (value) => {
    const kept = Array.isArray(value) && long.includes(value.length) ? value.map((one, side) => (one === null && side === 1 ? null : check(one))) : [undefined];
    return kept.includes(undefined) ? undefined : kept;
  };
  const motion = (value) => (value === null || is('motions', value) ? value : undefined);
  const long = rows.limits.for.value[1];
  /** The computer that says how loud it is belongs to somebody else. */
  const quiet = rows.limits['friend-loud'].value;
  const cursors = lists(row).some((step) => /^cursor(:|$)/.test(step.change ?? step.stop ?? ''));

  /** A kind and a name of something that ships, came along, or can be drawn by every computer. */
  function piece(kind, name) {
    if (typeof name !== 'string' || ![...DRAWN, ...HEARD].includes(kind)) return false;
    return is(`${kind}s`, name) || pieces.includes(`${kind}:${name}`) || (kind === 'face' && people.includes(name)) || (kind === 'picture' && name.length <= 24 && EMOJI.test(name) && !/[a-z]{2}/i.test(name));
  }

  const KINDS = {
    number: (limit) => number(...limit.value), force: () => (value) => (is('forces', value) ? value : undefined),
    material: () => (value) => (is('materials', value) ? value : undefined), style: () => (value) => (is('styles', value) ? value : undefined),
    look: () => (value) => (is('looks', value) ? value : undefined), colour: () => (value) => (/^#[0-9a-f]{6}$/i.test(value) ? value : undefined),
    pair: (limit) => list(number(...limit.value), [2]), voice: () => (value) => (/^[\w .:-]{1,60}$/.test(value) ? value : undefined),
    // The player doesn't read it: it says what a thing goes along with.
    spot: () => (value) => (typeof value === 'string' ? value.slice(0, 80) : list(number(0, 1), [2])(value)),
  };

  /** The settings of a thing, each inside its limits. An effect has some of its own. */
  function settings(value, name) {
    if (typeof value !== 'object' || value === null) return undefined;
    const kept = {};
    for (const [key, one] of Object.entries(value)) {
      const limit = Object.hasOwn(rows.limits, `with.${key}`) ? rows.limits[`with.${key}`] : null;
      const its = Object.hasOwn(rows.effects?.[name]?.settings ?? {}, key) ? rows.effects[name].settings[key] : null;
      const fits = limit ? KINDS[limit.kind]?.(limit)(one) : its && isNumber(its.least) ? number(its.least, its.most)(one) : undefined;
      if (fits !== undefined) kept[key] = key === 'loud' ? Math.min(fits, quiet) : fits;
    }
    return kept;
  }

  const FIT = {
    piece: (value) => (Number.isInteger(value) && value > 0 && value < GOODBYE ? value : undefined),
    thing: (value) => (typeof value === 'string' ? value.slice(0, 80) : undefined),
    kind: (value) => ([...DRAWN, ...HEARD, 'words'].includes(value) ? value : undefined),
    name: (value) => (typeof value === 'string' ? value : undefined),
    who: (value) => (people.includes(value) ? value : undefined),
    words, voice: KINDS.voice(), at: list(number(-1, 2), [2]), size: list(number(0, 4), [2]), box: list(number(-1, 2), [4]), front: number(0, 2 ** 31 - 1),
    move: motion, leave: motion, moves: yes, taps: yes, keys: yes, back: yes, into: yes, goes: yes, flip: yes, gone: yes, loop: yes, ms: number(0, long),
    for: (value) => (value === 'stay' ? value : number(0, long)(value)), seed: number(0, 2 ** 32 - 1), loud: number(0, quiet), speed: number(...rows.limits['with.speed'].value),
    names: (value) => (Array.isArray(value) ? value.slice(0, rows.limits.pick.value[1]).map((one) => words(one) ?? '') : undefined), won: number(0, 23),
    look: KINDS.look(), why: (value) => (['done', 'ended', 'stopped'].includes(value) ? value : undefined),
  };

  /** The command as it may be done here, or null. `thing`: what the table knows under its number. */
  return (command, thing) => {
    const fields = typeof command?.c === 'string' && Object.hasOwn(FIELDS, command.c) ? FIELDS[command.c] : null;
    if (!fields) return null;
    const kept = { c: command.c };
    for (const field of fields) {
      if (command[field] === undefined) continue;
      const value = field === 'with' ? settings(command.with, command.name ?? thing?.name) : FIT[field](command[field]);
      if (value !== undefined) kept[field] = value;
    }
    if (fields[0] === 'piece' && kept.piece === undefined) return null;
    switch (kept.c) {
      case 'show': return kept.at && (kept.kind === 'words' ? kept.words : piece(kept.kind, kept.name)) ? kept : null;
      case 'pick': return kept.at && kept.look && kept.names?.length > kept.won ? { ...kept, run: 0 } : null;
      case 'move': return kept.move ? kept : null;
      case 'change': return kept.name === undefined || piece(kept.kind ?? thing?.kind, kept.name) ? kept : null;
      case 'leave': return kept.leave === undefined ? { ...kept, leave: 'fade' } : kept;
      case 'sound': return HEARD.includes(kept.kind) && piece(kept.kind, kept.name) ? kept : null;
      case 'tap': return rows.limits['play.tap'].value.includes(kept.name) ? kept : null;
      // Of what belongs to the app only a cursor, and only when the row that was said yes to moves cursors.
      case 'app': return cursors && command.thing === 'cursor' && kept.who ? { ...kept, thing: 'cursor' } : null;
      case 'say': case 'words': return kept.words ? kept : null;
      default: return kept;
    }
  };
}

/** Words from another computer go through the core's own cleaning, on a stage nobody sees. */
function openCleaner(core) {
  const known = new Map();
  const { stage } = core.call({ do: 'open', wide: 1440, tall: 900, seed: 1, me: 'me' });
  return (text) => {
    const said = text.replace(/[{}]/g, '');
    if (!said.trim()) return '';
    if (!known.has(said)) {
      if (known.size > 300) known.clear();
      const { out } = core.call({ do: 'start', stage, by: 'somebody else', row: { id: 'words', words: 'Words.', how: { again: 'restart' }, do: [{ text: said }] } });
      const kept = out?.find((command) => command.c === 'show')?.words ?? '';
      // Where nothing was taken out, the gaps between the words stay as wide as they were.
      known.set(said, kept === said.replace(/ +/g, ' ').trim() ? said : kept);
    }
    return known.get(said);
  };
}

// ---- When things are drawn ----

/** Turns the other end's time into the one to draw: a little behind the newest picture, as little as the line allows. */
function openTime([least, most], gap) {
  let lags = [];
  let behind = least;
  let shown = null;
  let last = null;
  return {
    get shown() { return shown; },
    get behind() { return behind; },
    heard(t, at) {
      lags.push({ at, lag: at - t });
      lags = lags.filter((one) => at - one.at < 3000);
    },
    /** `at`: this computer's time. Never goes back; a break is skipped. */
    go(at) {
      if (!lags.length) return shown;
      const passed = last === null ? 0 : at - last;
      last = at;
      const sorted = lags.map((one) => one.lag).sort((one, other) => one - other);
      const uneven = sorted[Math.floor((sorted.length - 1) * 0.95)] - sorted[0];
      behind += (within(uneven + gap, least, most) - behind) * Math.min(1, passed / 500);
      const wanted = at - sorted[0] - behind;
      const off = shown === null ? Infinity : wanted - shown - passed;
      if (off > 300) shown = wanted;
      else if (off > -300) shown += passed + within(off * 0.1, passed * -0.15, passed * 0.15);
      return shown;
    },
  };
}

/** Where one thing was, picture by picture, and what lies between two of them. */
function openPath() {
  let list = [];
  const insert = (one) => {
    let at = list.length;
    while (at && list[at - 1].t > one.t) at -= 1;
    if (at && list[at - 1].t === one.t) list[(at -= 1)] = one;
    else list.splice(at, 0, one);
    // It was taken to rest where it was last seen, and now it was seen later than that.
    for (let next = at + 1; list[next]?.guess; next += 1) Object.assign(list[next], { x: one.x, y: one.y, turn: one.turn });
  };
  return {
    insert,
    get last() { return list.at(-1); },
    /** It was put somewhere: what was before that says nothing any more. */
    put(t, [x, y], turn = 0) {
      list = list.filter((one) => one.t >= t);
      if (list[0]?.t !== t) list.unshift({ t, x, y, turn, across: 0, down: 0, rest: true, put: true });
    },
    /** A newer picture came without it, so it stands where it was. */
    missed(t) {
      const last = list.at(-1);
      if (last && !last.rest && last.t < t) list.push({ ...last, t, across: 0, down: 0, rest: true, guess: true });
    },
    /** `till`: a jump that is known and not done yet. What comes after it is not looked at before. */
    at(t, guess, till = Infinity) {
      while (list.length > 1 && list[1].t <= t) list.shift();
      const [from, to] = list;
      if (!from || from.t >= till) return null;
      if (from.t > t) return null;
      if (to && to.t < till) {
        // Just put there, and moving at once: the first picture is where it really begins.
        const since = from.put && to.t - from.t <= 50 ? -Infinity : from.rest ? Math.max(from.t, to.t - 50) : from.t;
        const part = since === -Infinity ? 1 : within((t - since) / (to.t - since), 0, 1);
        const way = ((((to.turn - from.turn) % 360) + 540) % 360) - 180;
        return { x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part, turn: from.turn + way * part, across: to.across, down: to.down, rest: false, base: null };
      }
      if (from.rest) return { ...from, base: null };
      const on = Math.min(t - from.t, guess) / 1000;
      return { ...from, x: from.x + from.across * on, y: from.y + from.down * on, base: from.t };
    },
  };
}

// ---- The computer of a friend ----

/**
 * The core for the player of a friend. `from`: who started it. `clock()`: this computer's milliseconds, which only go forward.
 * `pieces`: names of pictures and sounds that came with the invitation. `core` is this computer's own: it cleans words, and
 * plays the goodbye when the line is gone.
 */
export function openFar({ core, say, me, from, people, id, clock, pieces = [] }) {
  const rows = core.rows;
  const value = (name) => rows.together[name].value;
  const table = openTable();
  const note = openNote(rows);
  const time = openTime(value('behind-ms'), value('frame-ms'));
  const paths = new Map();    // piece -> its path
  const jumps = new Map();    // piece -> when it will be put somewhere else
  const hands = new Map();    // piece -> on which side it stands at my pointer
  const drawn = new Map();    // piece -> how it was drawn last
  const pointed = new Map([[0, [0.5, 0.5]]]); // number of a message -> where my pointer was
  const early = new Map();    // messages that overtook another one
  const foretold = [];        // seen and heard here already
  const sounding = new Map(); // piece -> until when, in the starter's time
  let speech = -Infinity;     // until when there is something to say out loud
  let [wide, tall, row, gate] = [1440, 900, null, null];
  let queue = [];
  let parts = [];
  let newest = -Infinity;
  let lost = false;           // the thread, and how things stand was asked for
  let taken = null;           // the number of the last message that must not be missed
  let heard = clock();
  let asked = -Infinity;
  let waitsFor = null;
  let leaving = null;
  let still = true;
  let started = false;
  let goodbye = null;
  let over = false;
  let soon = [];
  let numbers = new Float32Array(0);
  let own = 0;
  const hand = { n: 0, did: 0, at: null, keys: [], told: -Infinity, new: false };

  const tell = (k, lane, more) => say(message(id, k, more), lane, from);
  const clean = openCleaner(core);
  const mayBe = () => (gate ??= openGate({ rows, clean, people, row, pieces }));
  const jumpOf = (piece) => jumps.get(piece)?.[0] ?? Infinity;

  // ---- What comes over the line ----

  function hear(said, who) {
    if (over || (leaving && !leaving.stays) || who !== from || said?.id !== id) return;
    const at = clock();
    heard = at;
    if (said.k === 'over') return void (leaving = { at: -Infinity });
    if (!isNumber(said.t)) return;
    time.heard(said.t, at);
    if (said.k === 'at') return picture(said);
    if (!Number.isInteger(said.n)) return;
    if (said.k === 'now') return whole(said);
    if (said.k !== 'do' || taken === null || said.n <= taken) return;
    early.set(said.n, said);
    while (early.has(taken + 1)) take(early.get(taken += 1));
    // One is missing for good, or somebody floods us: ask how things stand.
    if (early.size > 40 || queue.length > 2000) again();
  }

  function take(said) {
    early.delete(said.n);
    for (const rest of Array.isArray(said.rests) ? said.rests : []) {
      if (!Array.isArray(rest) || !rest.every(isNumber)) continue;
      const [t, piece, x, y, turn] = rest;
      path(piece)?.insert({ t, x: x / FINE, y: y / FINE, turn, across: 0, down: 0, rest: true });
    }
    if (people.includes(said.left)) queue.push({ t: said.t, left: said.left });
    if (!Array.isArray(said.out)) return;
    const out = unpack(said.out);
    // A stop is obeyed at once.
    const stops = out.some((command) => command?.c === 'ended' && command.why === 'stopped');
    if (stops) queue = [];
    for (const command of out) if (isPair(command?.at) && Number.isInteger(command.piece)) jumps.set(command.piece, [...(jumps.get(command.piece) ?? []), said.t]);
    queue.push({ t: stops ? -Infinity : said.t, out });
  }

  function whole(said) {
    // Asked twice, answered twice: the second one would only throw away what is on its way.
    if (!lost) return;
    if (!(said.of > 0 && said.of < 40)) return;
    if (parts.n !== said.n) parts = Object.assign([], { n: said.n });
    parts[said.part] = said.out;
    for (let part = 0; part < said.of; part += 1) if (!Array.isArray(parts[part])) return;
    const out = parts.flatMap(unpack);
    parts = [];
    lost = false;
    taken = said.n;
    for (const n of early.keys()) if (n <= taken) early.delete(n);
    // What waited is part of it.
    queue = [{ t: said.t, out, whole: true }];
    jumps.clear();
    while (early.has(taken + 1)) take(early.get(taken += 1));
  }

  function path(piece) {
    if (!Number.isInteger(piece) || piece < 1 || (!paths.has(piece) && paths.size > 1000)) return null;
    if (!paths.has(piece)) paths.set(piece, openPath());
    return paths.get(piece);
  }

  function picture({ t, p, h, w }) {
    if (!Array.isArray(p) || p.length % NUMBERS || p.length > 1000 * NUMBERS || !p.every(isNumber)) return;
    const isNew = t > newest;
    const there = new Set();
    const pointer = pointed.get(Array.isArray(h) ? h[people.indexOf(me)] : undefined);
    for (let i = 0, piece = 0; i < p.length; i += NUMBERS) {
      piece += p[i];
      const one = { t, x: within(p[i + 1] / FINE, -2, 3), y: within(p[i + 2] / FINE, -2, 3), turn: p[i + 3], across: within(p[i + 4] / SPEED, -9, 9), down: within(p[i + 5] / SPEED, -9, 9), rest: false };
      path(piece)?.insert(one);
      there.add(piece);
      if (isNew && pointer) atMyHand(piece, one, pointer);
    }
    if (!isNew) return;
    newest = t;
    waitsFor = people.includes(w) ? w : null;
    for (const [piece, one] of paths) if (!there.has(piece)) one.missed(t);
  }

  // ---- My own hand ----

  /** Kept on the screen, as the core keeps what stands or follows. */
  function inside(thing, at) {
    const [broad, high = broad * 0.3] = (thing.size ?? [0, 0]).map((share) => share ?? undefined);
    const half = [broad / 2, (high * wide) / tall / 2];
    return at.map((side, axis) => (half[axis] >= 0.5 ? 0.5 : within(side, half[axis], 1 - half[axis])));
  }

  /** Something that goes after a pointer or sits on one. Not what goes after a thing: that is as late as the thing. */
  function follows(thing) {
    const force = rows.forces[thing.with?.force];
    const place = thing.with?.place;
    const free = place === undefined || Array.isArray(place) || rows.limits['with.place'].value.includes(place) || /^(cursor|pointer):/.test(place);
    // Of a crowd only the first one is at the pointer.
    const first = ![...table.things.values()].some((one) => one.thing === thing.thing && one.piece < thing.piece);
    return thing.moves && thing.who === me && free && first && (!force || force.how === 'fixed' || (force.how === 'chase' && !force.pull));
  }

  /** On which side does it stand where my pointer was when this picture was made? There it stands where my pointer is now. */
  function atMyHand(piece, one, pointer) {
    const thing = table.things.get(piece);
    if (!thing || !follows(thing) || one.t >= jumpOf(piece)) return;
    const is = [one.x, one.y];
    const to = inside(thing, pointer);
    const known = hands.get(piece) ?? { by: [undefined, undefined], stuck: [0, 0] };
    for (const side of [0, 1]) {
      const off = is[side] - to[side];
      const bind = (by) => { if (known.by[side] === undefined) known.by[side] = by; };
      const speed = [one.across, one.down][side];
      const [went, moved] = known.is ? [to[side] - known.to[side], is[side] - known.is[side]] : [0, 0];
      if (Math.abs(went) > 0.005 && Math.abs(moved) < 0.0002 && Math.abs(speed) < 0.002 && Math.abs(off) > 0.005) {
        // My hand went and it stayed: this side is its edge.
        if ((known.stuck[side] += 1) > 1) known.by[side] = null;
      } else if (Math.abs(off) < 0.004) bind(0);
      else if (thing.with?.force ? speed * off < -0.0001 : Math.abs(went) > 0.004 && Math.abs(moved - went) < 0.002) bind(thing.with?.force ? 0 : off);
      if (Math.abs(moved) > 0.001) known.stuck[side] = 0;
    }
    hands.set(piece, { ...known, is, to });
  }

  /** `tap`, `hold`, a key: these must arrive, so they go the sure way, with the picture they were made in. */
  function did(on, more) {
    send('control', { on, did: (hand.did += 1), ...more });
  }

  function send(lane, more) {
    const n = (hand.n += 1);
    pointed.set(n, hand.at ?? pointed.get(n - 1) ?? [0.5, 0.5]);
    pointed.delete(n - 600);
    tell('hand', lane, { n, ...(hand.at && { x: round(hand.at[0], FINE), y: round(hand.at[1], FINE) }), s: Math.round(time.shown ?? 0), ...(hand.keys.length && { keys: hand.keys }), ...more });
    hand.told = clock();
    hand.new = false;
  }

  /** What I press gives way at once. What it means is decided over there. */
  function press() {
    const thing = table.under(hand.at, wide, tall, (one) => drawn.get(one.piece)?.at ?? one.at);
    did('tap');
    if (!thing || still) return;
    const about = (row?.while ?? []).filter(({ when }) => when?.some((one) => one.on === 'tap' && (one.if?.thing === undefined || [one.if.thing].flat().includes(thing.thing))));
    const first = about.map((one) => one.do.filter((step) => !step.at));
    const move = first.flat().find((step) => step.change === thing.thing && step.move)?.move ?? rows.together.press.move;
    const sounds = first.map((steps) => steps.find((step) => step.play?.startsWith('sound:')));
    const until = clock() + 1500;
    soon.push({ c: 'move', piece: thing.piece, move, ms: null });
    foretold.push({ c: 'move', piece: thing.piece, move, until });
    // Only a sound that comes whatever the game says. Where it depends, the game says it.
    if (!sounds[0] || !sounds.every((step) => step?.play === sounds[0].play)) return;
    const name = sounds[0].play.slice(6);
    const heardHere = mayBe()({ c: 'sound', piece: 1, kind: 'sound', name, loud: (row.how?.loud ?? rows.limits['how.loud'].start) * (sounds[0].with?.loud ?? 1), loop: false, speed: sounds[0].with?.speed ?? 1 });
    if (!heardHere) return;
    soon.push({ ...heardHere, piece: OWN * 1.5 + (own += 1), run: 1 });
    foretold.push({ c: 'sound', name, until });
  }

  /** Was it done here already, when I pressed? Then not a second time. */
  function isDone(command) {
    const at = clock();
    while (foretold[0]?.until < at) foretold.shift();
    const found = foretold.findIndex((one) => one.c === command.c && (one.c === 'sound' ? one.name === command.name : one.piece === command.piece && one.move === command.move));
    if (found >= 0) foretold.splice(found, 1);
    return found >= 0;
  }

  /** As many sounds at once as the core lets sound, and no queue of speech. A game keeps to that by itself, so it loses none. */
  function isNoise({ c, piece, kind, name, loop, speed = 1, words }, t) {
    if (c === 'say') {
      const until = Math.max(speech, t) + (words.length / 14) * 1000;
      if (until > t + value('speech-ms')) return true;
      speech = until;
      return false;
    }
    for (const [one, until] of sounding) if (until <= t) sounding.delete(one);
    if (sounding.size >= rows.limits['sounds-at-once'].value) return true;
    const { takes = [], ms = rows.limits.for.start } = rows[`${kind}s`][name] ?? {};
    const lasts = Math.max(...takes.map((take) => take.ms ?? 0), 0) || ms;
    // Times are rounded on their way here, so one that is about to end makes room.
    sounding.set(piece, loop ? Infinity : t + lasts / Math.max(speed, 0.01) - LOOK);
    return false;
  }

  // ---- Doing what is due ----

  function perform(command, t, late) {
    const thing = table.things.get(command?.piece);
    const kept = mayBe()(command, thing);
    if (!kept) return [];
    if (kept.at && kept.c !== 'app') {
      const left = jumps.get(kept.piece)?.filter((one) => one > t);
      if (left?.length) jumps.set(kept.piece, left);
      else jumps.delete(kept.piece);
    }
    if (kept.c === 'show' || kept.c === 'pick') {
      if (table.things.size >= rows.limits.things.value || thing) return [];
    } else if (kept.piece && kept.c !== 'sound' && kept.c !== 'hush' && !thing && !table.loops.has(kept.piece)) return [];
    if (late && !kept.loop && ['sound', 'say', 'tap'].includes(kept.c)) return [];
    if (kept.c === 'hush') sounding.delete(kept.piece);
    if (kept.c === 'clear') sounding.clear();
    if (isDone(kept) || (['sound', 'say'].includes(kept.c) && isNoise(kept, t))) return [];
    if (kept.at && kept.piece) path(kept.piece)?.put(t, kept.at, kept.c === 'show' ? 0 : drawn.get(kept.piece)?.turn);
    if (kept.at || kept.with?.force || kept.with?.place) { hands.delete(kept.piece); if (kept.at) drawn.delete(kept.piece); }
    if (kept.c === 'leave') for (const known of [paths, jumps, hands, drawn]) known.delete(kept.piece);
    table.take(kept);
    return [{ ...toPoints(kept, kept.kind ?? thing?.kind, wide, tall), run: 1 }];
  }

  /** How things stand over there, laid over what is here. */
  function settle(out, t) {
    const now = new Map(out.map((command) => [command?.piece, command]));
    const gone = [...[...table.things.keys()].filter((piece) => !now.has(piece)).map((piece) => ({ c: 'leave', piece, leave: null })),
      ...[...table.loops.keys()].filter((piece) => !now.has(piece)).map((piece) => ({ c: 'hush', piece }))];
    const come = out.flatMap((command) => {
      if (table.loops.has(command?.piece)) return [];
      if (!table.things.has(command?.piece)) return [command];
      const { at, size, words, kind, name, with: settings, moves } = command;
      return [{ c: 'change', piece: command.piece, ms: 0, at, size, words, with: settings, moves, ...(kind !== 'words' && kind !== 'pick' && { kind, name }) }];
    });
    return [...gone, ...come].flatMap((command) => perform(command, t, false));
  }

  function due(shown) {
    const out = [];
    while (queue.length && queue[0].t <= shown) {
      const { t, out: commands, left, whole: all } = queue.shift();
      if (left) { leaving = { at: clock(), name: left, stays: true }; continue; }
      if (all) { out.push(...settle(commands, t)); continue; }
      for (const command of commands) {
        const done = perform(command, t, shown - t > value('late-sound-ms'));
        if (done[0]?.c === 'ended') { out.push(...note(null)); over = true; }
        out.push(...done);
      }
    }
    return out;
  }

  // ---- Where things are ----

  function place(shown, passed) {
    const list = [];
    const put = (thing, one) => {
      const before = drawn.get(thing.piece);
      const moves = !before || Math.abs(one.at[0] - before.at[0]) > 1e-6 || Math.abs(one.at[1] - before.at[1]) > 1e-6 || Math.abs(one.turn - before.turn) > 0.01;
      // Said once more when it has come to rest, as the core does.
      if (moves || before.moves) list.push(thing.piece, one.at[0] * wide, one.at[1] * tall, one.turn, one.speed[0] * wide, one.speed[1] * tall, moves ? 1 : 0, 0);
      drawn.set(thing.piece, { ...one, moves });
    };
    /** Where a picture showed it, with nothing guessed. */
    const seenAt = (thing) => {
      const seen = paths.get(thing.piece)?.at(shown, 0, jumpOf(thing.piece));
      return seen ? [seen.x, seen.y] : thing.at;
    };
    const carries = new Map();
    const places = new Map();
    for (const thing of table.things.values()) {
      const seen = paths.get(thing.piece)?.at(shown, value('guess-ms'), jumpOf(thing.piece));
      const known = hands.get(thing.piece);
      const mine = hand.at && known?.by.some(isNumber);
      // Where a command put it, the player has it already.
      if ((!seen || seen.put) && !mine) continue;
      const before = drawn.get(thing.piece);
      const raw = seen ? [seen.x, seen.y] : [...thing.at];
      const at = [...raw];
      const speed = seen ? [seen.across, seen.down] : [0, 0];
      // It flew on by itself and a picture shows it elsewhere: it glides there.
      const soft = before?.soft ?? [0, 0];
      const corrected = before && before.base !== null && before.base !== (seen?.base ?? null);
      const my = mine ? inside(thing, hand.at.map((side, axis) => side + (known.by[axis] ?? 0))) : null;
      for (const side of [0, 1]) {
        if (my && isNumber(known.by[side])) {
          at[side] = my[side];
          speed[side] = before && passed ? within(((my[side] - before.at[side]) * 1000) / passed, -9, 9) : 0;
          soft[side] = 0;
          continue;
        }
        if (corrected) soft[side] = before.at[side] + (before.speed[side] * passed) / 1000 - raw[side];
        soft[side] = Math.abs(soft[side]) < 0.0002 ? 0 : soft[side] * Math.exp(-passed / 70);
        at[side] += soft[side];
      }
      const one = { at, turn: my && known.by.every(isNumber) && !seen ? 0 : seen?.turn ?? before?.turn ?? 0, speed, soft, base: seen?.base ?? null };
      if (my) carries.set(thing.thing, { at, turn: 0, speed, was: seenAt(thing) });
      places.set(thing, one);
    }
    // What sits on a thing in my hand goes with it: a name under my mouse is not left behind.
    for (const thing of carries.size ? table.things.values() : []) {
      const on = (thing.with?.force ?? 'still') === 'still' && thing.moves && carries.get(thing.with?.place);
      if (!on) continue;
      const is = seenAt(thing);
      places.set(thing, { at: on.at.map((side, axis) => side + is[axis] - on.was[axis]), turn: 0, speed: on.speed, soft: [0, 0], base: null });
    }
    for (const [thing, one] of places) put(thing, one);
    return Float32Array.from(list);
  }

  // ---- Time ----

  function again() {
    if (clock() - asked < 500) return;
    asked = clock();
    lost = true;
    tell('again', 'control');
  }
  let last = null;
  let gap = 0;                // since when a message is missing

  function step(ms) {
    const at = clock();
    const passed = last === null ? 0 : at - last;
    last = at;
    numbers = new Float32Array(0);
    const out = soon;
    soon = [];
    if (over || !started) return { ok: true, out, next: over ? null : LOOK };
    if (goodbye) return partingStep(ms, out);
    if (lost) again();
    if (!early.size) gap = at;
    else if (at - gap > 500) again();
    const silent = at - heard;
    if (silent > value('gone-ms') && !leaving) leaving = { at, name: from };
    // Somebody left and the others go on, or that was the end and the starter says so.
    if (leaving?.stays && at - leaving.at > value('bye-ms')) leaving = null;
    if (leaving && !leaving.stays && at - leaving.at > value('bye-ms')) return part(out);
    if (hand.new && at - hand.told >= value('hand-ms') - 4) send('cursor');
    else if (at - hand.told > value('beat-ms')) send('cursor');
    const gone = silent > value('silent-ms') || (leaving && !leaving.stays);
    if (!gone) out.push(...due(time.go(at) ?? -Infinity));
    still = gone || !!waitsFor || taken === null;
    if (over) return { ok: true, out, next: null };
    const missing = silent > value('silent-ms') ? from : waitsFor === me ? null : waitsFor;
    out.push(...(leaving?.name ? note('left', leaving.name, 1, wide, tall) : note(missing && 'waiting', missing, 1, wide, tall)));
    if (time.shown !== null) numbers = place(time.shown, passed);
    const dead = time.shown - 3000;
    for (const [piece, one] of paths) if (!table.things.has(piece) && one.last?.t < dead) paths.delete(piece);
    return { ok: true, out, next: numbers.length || queue[0]?.t - time.shown < LOOK ? 0 : LOOK };
  }

  /** The line is gone for good. What is there leaves, and the goodbye of the row plays from here. */
  function part(out) {
    out.push(...note(null), ...[...table.things.keys()].map((piece) => ({ c: 'leave', piece, leave: 'fade' })), ...[...table.loops.keys()].map((piece) => ({ c: 'hush', piece })));
    table.take({ c: 'clear' });
    const { stage } = core.call({ do: 'open', wide, tall, seed: 1, me });
    const begun = row?.goodbye?.length ? core.call({ do: 'start', stage, by: from, people, row: { id: 'goodbye', words: row.words, do: row.goodbye, ...(row.blanks && { blanks: row.blanks }) } }) : {};
    if (begun.run === undefined) { core.call({ do: 'close', stage }); return finish(out, 'ended'); }
    goodbye = { stage };
    return partingStep(0, out, begun.out);
  }

  function partingStep(ms, out, first = []) {
    const { stage } = goodbye;
    const answer = core.call({ do: 'step', stage, ms });
    for (const command of [...first, ...(answer.out ?? [])]) {
      if (command.c === 'ended') { core.call({ do: 'close', stage }); return finish(out, 'ended'); }
      if (Object.hasOwn(FIELDS, command.c) && command.c !== 'app') out.push({ ...command, run: 1, ...(command.piece && { piece: command.piece + GOODBYE }) });
    }
    numbers = Float32Array.from(core.frame(stage), (one, at) => (at % 8 ? one : one + GOODBYE));
    return { ok: true, out, next: Math.min(answer.next ?? LOOK, LOOK) };
  }

  function finish(out, why) {
    over = true;
    if (why === 'stopped') out.push({ c: 'clear', run: 1 });
    out.push({ c: 'ended', run: 1, row: row?.id, why });
    return { ok: true, out, next: null };
  }

  const DO = {
    data: (asked) => core.call(asked),
    check: (asked) => core.call(asked),
    open: (asked) => { ({ wide, tall } = asked); return { ok: true, stage: 1 }; },
    start(asked) {
      if (started) return { ok: false, words: 'This stage plays one game.' };
      row = typeof asked.row === 'string' ? rows.moments[asked.row] : asked.row;
      started = true;
      heard = clock();
      again();
      return { ok: true, run: 1, lasts: null, out: [] };
    },
    step: (asked) => step(asked.ms),
    pointer({ at, down, keys = [] }) {
      const now = [within(at[0] / wide, 0, 1), within(at[1] / tall, 0, 1)];
      const typed = [...table.things.values()].some((thing) => thing.keys);
      const held = keys.filter((key) => mayPress(key, row, typed)).slice(0, 8);
      const other = held.join() !== hand.keys.join();
      hand.new ||= now.join() !== hand.at?.join();
      hand.at = now;
      hand.keys = held;
      if (!started || over) return { ok: true };
      if (other) send('control');
      if (down && !hand.down) press();
      hand.down = !!down;
      return { ok: true };
    },
    hear({ event = {} }) {
      const { on, way, held, key } = event;
      if (!started || over || on === 'tap' || !DID.includes(on)) return { ok: true, out: [] };
      const typed = [...table.things.values()].some((thing) => thing.keys);
      if (on !== 'key' || mayPress(key, row, typed)) did(on, { ...(way && { way: [round(way[0] / wide), round(way[1] / tall)] }), ...(held !== undefined && { held }), ...(key && { key }) });
      return { ok: true, out: [] };
    },
    size(asked) {
      ({ wide, tall } = asked);
      const out = [...table.things.values()].map(({ piece, kind, at, size, moves }) => ({ c: 'change', piece, ...toPoints({ size, ...(!moves && { at: drawn.get(piece)?.at ?? at }) }, kind, wide, tall) }));
      drawn.clear();
      return { ok: true, out };
    },
    /** Escape. It is over here at once, and nobody over there can keep anybody in. */
    stop() {
      if (over || !started) return { ok: true, out: [] };
      tell('bye', 'control');
      return finish([], 'stopped');
    },
  };
  DO.end = DO.stop;

  return {
    rows,
    hear,
    get over() { return over; },
    /** For who looks at it closely: how far behind the newest picture it draws, and which moment of the starter's time. */
    get behind() { return time.behind; },
    get shown() { return time.shown; },
    frame: () => numbers,
    call: (asked) => (DO[asked.do] ?? (() => ({ ok: true, out: [], kept: [] })))(asked),
  };
}
