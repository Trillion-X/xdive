// How two people who hold the same link find each other with no server of ours: short sealed notes over public Nostr
// relays (NIP-01), several at once. The first copy to arrive counts. A relay sees a random-looking name that changes
// every day, a throwaway key, a sealed text in steps of 1 KB, and the internet address that asked. The notes are of a kind
// (20000 to 29999) that relays pass on and do not store. Runs in a browser, in a worker and in Node 22.
import * as secp from './noble_secp256k1.mjs';

const utf8 = new TextEncoder();
const hex = (bytes) => Array.from(new Uint8Array(bytes), (b) => b.toString(16).padStart(2, '0')).join('');
const b64 = (bytes) => btoa(Array.from(bytes, (b) => String.fromCharCode(b)).join(''));
const unb64 = (text) => Uint8Array.from(atob(text), (c) => c.charCodeAt(0));
const sha256 = async (text) => new Uint8Array(await crypto.subtle.digest('SHA-256', utf8.encode(text)));

const DAY = 86_400_000;
const NEAR_MIDNIGHT = 600_000; // Two clocks may differ by this much and still meet.
const KEEP_FOR = 10_000; // A network that opens late still gets the notes of the last ten seconds.
const GATHER = 150; // The first thing to say goes at once; what follows within this time goes together.
const STEP = 1024;

async function keysFrom(secret, roomId) {
  const root = await crypto.subtle.importKey('raw', secret, 'HKDF', false, ['deriveBits']);
  const make = (info) => crypto.subtle.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt: utf8.encode(roomId), info: utf8.encode(info) }, root, 256);
  const [name, seal] = await Promise.all([make('xdive-meeting-name-v1'), make('xdive-meeting-seal-v1')]);
  return {
    name: await crypto.subtle.importKey('raw', name, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']),
    seal: await crypto.subtle.importKey('raw', seal, 'AES-GCM', false, ['encrypt', 'decrypt']),
  };
}

/**
 * @param secret   32 bytes both sides have from the link
 * @param networks addresses of public relays (`meeting_networks` in share-transports.json)
 * @param onNote   called once for each thing said by somebody else
 */
export async function openMeeting({ secret, roomId, networks, onNote, atOnce = 5, WebSocket = globalThis.WebSocket, now = Date.now }) {
  const keys = await keysFrom(secret, roomId);
  const me = secp.utils.randomSecretKey();
  const pubkey = hex(secp.schnorr.getPublicKey(me));
  const placeOf = async (day) => {
    const name = new Uint8Array(await crypto.subtle.sign('HMAC', keys.name, utf8.encode(String(day))));
    return { name: hex(name.slice(0, 20)), kind: 20000 + ((name[20] << 8) | name[21]) % 10000 };
  };
  const placesNow = () => Promise.all([...new Set([-NEAR_MIDNIGHT, NEAR_MIDNIGHT].map((d) => Math.floor((now() + d) / DAY)))].map(placeOf));

  // Everyone with this link tries the networks in the same order, so they meet; other links use another order.
  const ranked = await Promise.all(networks.map(async (url) => ({ url, rank: hex(await crypto.subtle.sign('HMAC', keys.name, utf8.encode(url))) })));
  const order = ranked.sort((a, b) => (a.rank < b.rank ? -1 : 1)).map((r) => ({ url: r.url, socket: null, open: false, notBefore: 0, failed: 0 }));

  let places = await placesNow();
  let closed = false;
  const heard = new Set();
  let recent = [];
  let waiting = [];
  let gather = null;
  let firstOpen;
  const ready = new Promise((resolve) => { firstOpen = resolve; });

  const listen = (n) => n.socket.send(JSON.stringify(['REQ', 'm', ...places.map((p) => ({ kinds: [p.kind], '#x': [p.name] }))]));

  function lost(n, wait) {
    if (!n.socket) return;
    const { socket } = n;
    Object.assign(n, { socket: null, open: false, failed: n.failed + 1, notBefore: now() + (wait ?? Math.min(300_000, 5000 * 2 ** n.failed)) });
    try { socket.close(); } catch { /* it is gone already */ }
    fill();
  }

  function connect(n) {
    const socket = new WebSocket(n.url);
    n.socket = socket;
    const tooLong = setTimeout(() => n.socket === socket && !n.open && lost(n), 6000);
    socket.onopen = () => {
      if (n.socket !== socket) return;
      clearTimeout(tooLong);
      n.open = true;
      listen(n);
      recent = recent.filter((r) => now() - r.at < KEEP_FOR);
      for (const r of recent) socket.send(r.text);
      firstOpen();
    };
    socket.onclose = () => { clearTimeout(tooLong); if (n.socket === socket) lost(n); };
    socket.onerror = socket.onclose;
    socket.onmessage = ({ data }) => { if (n.socket === socket) hear(n, data).catch(() => {}); };
  }

  function fill() {
    if (closed) return;
    let using = order.filter((n) => n.socket).length;
    for (const n of order) {
      if (using >= atOnce) return;
      if (!n.socket && n.notBefore <= now()) { connect(n); using += 1; }
    }
  }

  async function hear(n, data) {
    const [what, a, b, c] = JSON.parse(data);
    // A network that will not carry our notes makes room for the next one.
    if (what === 'CLOSED' || (what === 'OK' && b === false && !String(c).startsWith('duplicate'))) return lost(n, 300_000);
    if (what === 'OK') n.failed = 0;
    if (what !== 'EVENT' || !b || b.pubkey === pubkey || typeof b.content !== 'string') return;
    const place = places.find((p) => b.tags?.some?.((t) => t[0] === 'x' && t[1] === p.name));
    if (!place) return;
    const sealed = unb64(b.content);
    const open = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: sealed.slice(0, 12), additionalData: utf8.encode(place.name) }, keys.seal, sealed.slice(12));
    // Counted only once it opened, so nobody without the link can use up the list.
    const { id, say } = JSON.parse(new TextDecoder().decode(open));
    if (closed || heard.has(id)) return;
    heard.add(id);
    if (heard.size > 2000) heard.delete(heard.values().next().value);
    for (const one of say) onNote(one);
  }

  async function sendNow() {
    gather = null;
    if (closed || !waiting.length) return;
    const say = waiting;
    waiting = [];
    gather = setTimeout(sendNow, GATHER);
    const place = await placeOf(Math.floor(now() / DAY));
    const plain = utf8.encode(JSON.stringify({ id: hex(crypto.getRandomValues(new Uint8Array(12))), say }));
    const padded = new Uint8Array(Math.ceil(plain.length / STEP) * STEP).fill(32); // Spaces after JSON are still JSON.
    padded.set(plain);
    const iv = crypto.getRandomValues(new Uint8Array(12));
    const ct = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData: utf8.encode(place.name) }, keys.seal, padded));
    const sealed = new Uint8Array(12 + ct.length);
    sealed.set(iv);
    sealed.set(ct, 12);
    const event = { pubkey, created_at: Math.floor(now() / 1000), kind: place.kind, tags: [['x', place.name]], content: b64(sealed) };
    const id = await sha256(JSON.stringify([0, pubkey, event.created_at, event.kind, event.tags, event.content]));
    event.id = hex(id);
    event.sig = hex(await secp.schnorr.signAsync(id, me));
    const text = JSON.stringify(['EVENT', event]);
    recent = [...recent.filter((r) => now() - r.at < KEEP_FOR), { at: now(), text }];
    for (const n of order) if (n.open) n.socket.send(text);
  }

  // A minute's look: a new day has a new name, and a network that failed may be back.
  const minute = setInterval(async () => {
    const next = await placesNow();
    if (closed) return;
    if (next.map((p) => p.name).join() !== places.map((p) => p.name).join()) {
      places = next;
      for (const n of order) if (n.open) listen(n);
    }
    fill();
  }, 60_000);

  fill();
  return {
    ready,
    say(one) { waiting.push(one); if (!gather) sendNow(); },
    networks: () => order.filter((n) => n.open).map((n) => n.url),
    close() {
      closed = true;
      clearInterval(minute);
      clearTimeout(gather);
      for (const n of order) if (n.socket) { const s = n.socket; n.socket = null; try { s.close(); } catch { /* gone */ } }
    },
  };
}
