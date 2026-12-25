// Two people with the same link find each other over public networks (do-work/meeting_notes.mjs). The networks here are in memory.
import test from 'node:test';
import assert from 'node:assert/strict';
import { openMeeting } from '../do-work/meeting_notes.mjs';

const secret = crypto.getRandomValues(new Uint8Array(32));
const NETWORKS = Array.from({ length: 7 }, (_, i) => `wss://n${i}`);

/** Networks in memory. `off` cannot be reached, `refuses` takes a connection and then no notes, `slow` opens late. */
function world({ off = new Set(), refuses = new Set(), slow = {} } = {}) {
  const seen = [];
  const sockets = new Set();
  class Socket {
    constructor(url) {
      this.url = url;
      setTimeout(() => {
        if (off.has(url)) return this.onclose?.();
        sockets.add(this);
        this.onopen?.();
      }, slow[url] ?? 1);
    }
    say(message) { setTimeout(() => this.onmessage?.({ data: JSON.stringify(message) }), 1); }
    send(text) {
      const [what, a, ...filters] = JSON.parse(text);
      if (what === 'REQ') this.filters = filters;
      if (what !== 'EVENT') return;
      if (refuses.has(this.url)) return this.say(['OK', a.id, false, 'blocked: not here']);
      seen.push({ url: this.url, event: a });
      for (const s of sockets) {
        if (s.url === this.url && s.filters?.some((f) => f.kinds.includes(a.kind) && f['#x'].includes(a.tags[0][1]))) s.say(['EVENT', 'm', a]);
      }
    }
    close() { sockets.delete(this); }
  }
  return { Socket, seen, sockets, few: off.size + refuses.size > 0 };
}

const wait = (ms) => new Promise((r) => setTimeout(r, ms));
/** Nothing is stored, so a note said before the other one listens is gone. Whoever calls says it again until it is heard. */
async function sayUntilHeard(from, words, heard) {
  for (let i = 0; i < 50 && !heard.includes(words); i += 1) {
    from.say(words);
    await wait(100);
  }
  assert.ok(heard.includes(words), `"${words}" was heard`);
}
const until = async (yes) => { for (let i = 0; i < 100 && !yes(); i += 1) await wait(20); };
async function pair(t, w, more = {}, others = {}) {
  const heard = { ana: [], ben: [] };
  const open = (who, extra) => openMeeting({ secret, roomId: 'room-1', networks: NETWORKS, WebSocket: w.Socket, onNote: (n) => heard[who].push(n), ...more, ...extra });
  const [ana, ben] = await Promise.all([open('ana', {}), open('ben', others)]);
  t.after(() => { ana.close(); ben.close(); });
  await until(() => ana.networks().length === 5 && ben.networks().length === 5 || w.few);
  return { ana, ben, heard };
}

test('what one says the other hears once, though five networks carry it', async (t) => {
  const w = world();
  const { ana, ben, heard } = await pair(t, w);
  ana.say({ type: 'offer', sdp: 'v=0 hello' });
  await until(() => heard.ben.length);
  ben.say({ type: 'answer' });
  await until(() => heard.ana.length);
  await wait(60); // time for the four other copies
  assert.deepEqual(heard, { ben: [{ type: 'offer', sdp: 'v=0 hello' }], ana: [{ type: 'answer' }] });
  assert.equal(new Set(w.seen.map((s) => s.url)).size, 5);
});

test('things said close together go in two notes, in order', async (t) => {
  const w = world();
  const { ana, heard } = await pair(t, w);
  for (let i = 0; i < 20; i += 1) ana.say(i);
  await until(() => heard.ben.length === 20);
  assert.deepEqual(heard.ben, Array.from({ length: 20 }, (_, i) => i));
  assert.equal(new Set(w.seen.map((s) => s.event.id)).size, 2);
});

test('the networks read nothing: no words, no room id, no size', async (t) => {
  const w = world();
  const { ana } = await pair(t, w);
  ana.say({ secret_word: 'pineapple' });
  await wait(200);
  ana.say({ secret_word: 'pineapple'.repeat(20) });
  await wait(60);
  const text = JSON.stringify(w.seen) + w.seen.map((s) => atob(s.event.content)).join();
  assert.ok(!/pineapple|room-1|secret_word/.test(text));
  assert.equal(new Set(w.seen.map((s) => s.event.content.length)).size, 1);
});

test('another link hears nothing, even in the same room', async (t) => {
  const w = world();
  const { ana, heard } = await pair(t, w, {}, { secret: crypto.getRandomValues(new Uint8Array(32)) });
  ana.say('hello');
  await wait(60);
  assert.deepEqual(heard.ben, []);
});

test('any one network can be gone, and so can the five that would be used first', async (t) => {
  for (const gone of [...NETWORKS.map((n) => [n]), NETWORKS.slice(0, 5), NETWORKS.slice(2)]) {
    const { ana, heard } = await pair(t, world({ off: new Set(gone) }));
    await sayUntilHeard(ana, `without ${gone}`, heard.ben);
  }
});

test('a network that takes no notes is left for another one', async (t) => {
  const w = world({ refuses: new Set(NETWORKS.slice(0, 4)) });
  const { ana, ben, heard } = await pair(t, w);
  await sayUntilHeard(ana, 'one', heard.ben);
  await sayUntilHeard(ben, 'two', heard.ana);
  assert.ok(ana.networks().every((n) => !NETWORKS.slice(0, 4).includes(n)));
});

test('something said before my own networks are open goes out when they are', async (t) => {
  const w = world({ slow: Object.fromEntries(NETWORKS.map((n) => [n, 40])) });
  const heard = [];
  const open = (onNote) => openMeeting({ secret, roomId: 'room-1', networks: NETWORKS, WebSocket: w.Socket, onNote });
  const ben = await open((n) => heard.push(n));
  await ben.ready;
  const ana = await open(() => {});
  t.after(() => { ana.close(); ben.close(); });
  ana.say('early');
  await until(() => heard.length);
  assert.deepEqual(heard, ['early']);
});

test('two clocks five minutes apart meet over midnight', async (t) => {
  const midnight = 20_000 * 86_400_000;
  const { ana, ben, heard } = await pair(t, world(), { now: () => midnight - 120_000 }, { now: () => midnight + 180_000 });
  await sayUntilHeard(ana, 'before', heard.ben);
  await sayUntilHeard(ben, 'after', heard.ana);
});
