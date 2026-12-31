// tools/share-live-screens-and-surfaces/show/viewer.js
//
// Thin, zero-knowledge, cross-device transport bridge connecting the canonical
// `screen-layer-host` (addressed-marks, infinite layers, 52 board items, stickers,
// A2UI surfaces, cursors) to an xdive Live Share room.
// - Reads `#t` (capability token) and `#k` (256-bit E2EE root key) from location.hash
//   on tick 0 and IMMEDIATELY strips the fragment via `history.replaceState` (Gate H4).
// - Sends `#t` exclusively in `Authorization: Bearer` headers over `fetch()` and
//   `fetch()` ReadableStream SSE (NEVER in `?token=` query parameters).
// - Verifies every offer and answer (`k_sdp_sign`) before `setRemoteDescription()` (Gate H5), and
//   sends no media in a room without a key. Media gets the RFC 9605 SFrame lock (`sframe_worker.mjs`)
//   unless both sides say the connection is direct ("p2p"); AES-256-GCM (`k_data`) covers DataChannels,
//   encrypted fallback frames, and relayed `screen-layer-host` events.
// - Syncs `screen-layer-host` events over encrypted DataChannels and accepts room overlay events over SSE.
// - Sends guest control input only over the checked, sealed lane to the host.
// - Stops immediately on `room.revoked` / HTTP `410 Gone` and shows "This share has ended" (Gate H7).

import {
  E2EE_SUITE,
  deriveRoomKeys,
  decryptDataEnvelope,
  encryptDataEnvelope,
  generateE2eeRootKey,
  itemsMadeBy,
  newConnectionId,
  offerConnectionAction,
  overlayWireAccepted,
  parseJoinFragment,
  sframeNeeded,
  SdpOfferLedger,
  signSdpMessage,
  verifySdpMessage,
} from '/assets/e2ee_crypto.mjs';
import { checkConnectionProof, connectionProof, myKeyFor, signAsPerson } from '/assets/person_key.mjs';

// The kind this page opens every connection as. Direct links (a TURN relay included) are "p2p".
const LOCAL_CONNECTION_KIND = 'p2p';

const SYNC_BRIDGE_EVENTS = new Set([
  'mark:operation',
  'mark:style',
  'mark:tool',
  'item:put',
  'item:move',
  'item:resize',
  'item:remove',
  'sticker:placed',
  'link:created',
  'link:deleted',
  'comment:added',
  'layer:create',
  'layer:toggle',
  'layer:opacity',
  'layer:merge',
  'screen:patch',
  'screen:revert',
  'decision:respond',
  'draft:revise',
  'window:moved',
]);

const PICTURE_SPACE = 'picture-norm-v1';
// The one room message size, the same message_bytes as starting-rows.json. A test fails if they differ.
const ROOM_MESSAGE_BYTES = 262144;
// <room-parts>
// A sealed room message can be larger than one safe data-channel message (16 KB on the wire), so it goes
// out as ordered chunks: {chunk: {id, i, n}, data}. The receiver joins them. Limits, so nobody can fill
// this side's memory with halves: at most ROOM_JOIN_MAX_UNFINISHED unfinished messages per connection,
// at most ROOM_JOIN_MAX_BYTES of their pieces, a message at most ROOM_MAX_WIRE_CHARS, and an unfinished
// message is dropped after ROOM_JOIN_TIMEOUT_MS.
const ROOM_CHANNEL_SAFE_BYTES = 12000;
const ROOM_MAX_WIRE_CHARS = 4 * Math.ceil((ROOM_MESSAGE_BYTES + 16) / 3) + 1024;
const ROOM_PART_MAX_COUNT = 64;
const ROOM_JOIN_MAX_UNFINISHED = 4;
const ROOM_JOIN_MAX_BYTES = 1500000;
const ROOM_JOIN_TIMEOUT_MS = 10000;
function roomUtf8Length(text) { return new TextEncoder().encode(text).length; }
function roomPartId() { return Date.now().toString(36) + Math.random().toString(36).slice(2, 10); }
// Frames to send for one sealed wire string: the string itself when it fits, else ordered chunks.
// Chunks never split a character (code points stay whole), so joining gives back exactly the same string.
function splitRoomWire(wire, id = roomPartId()) {
  if (roomUtf8Length(wire) <= ROOM_CHANNEL_SAFE_BYTES) return [wire];
  const pieces = [];
  let cur = '';
  let bytes = 0;
  for (const ch of wire) {
    const b = roomUtf8Length(ch);
    if (bytes + b > ROOM_CHANNEL_SAFE_BYTES) { pieces.push(cur); cur = ''; bytes = 0; }
    cur += ch;
    bytes += b;
  }
  if (cur) pieces.push(cur);
  return pieces.map((data, i) => JSON.stringify({ chunk: { id, i, n: pieces.length }, data }));
}
// Joins chunks from one connection. onWhole gets each complete wire string. Anything that breaks a limit
// or a rule is dropped without a reply.
function makeRoomJoiner(onWhole, setTimer = setTimeout, clearTimer = clearTimeout) {
  const open = new Map();
  let pendingBytes = 0;
  const drop = (id) => {
    const e = open.get(id);
    if (!e) return;
    clearTimer(e.timer);
    pendingBytes -= e.bytes;
    open.delete(id);
  };
  return {
    accept(raw) {
      let frame = null;
      try { frame = JSON.parse(raw); } catch { return onWhole(raw); }
      if (!frame || typeof frame !== 'object' || !frame.chunk) return onWhole(raw);
      const { id, i, n } = frame.chunk;
      const data = frame.data;
      if (typeof id !== 'string' || id.length > 64 || !Number.isInteger(i) || !Number.isInteger(n)) return;
      if (n < 2 || n > ROOM_PART_MAX_COUNT || i < 0 || i >= n || typeof data !== 'string') return;
      let e = open.get(id);
      if (!e) {
        if (open.size >= ROOM_JOIN_MAX_UNFINISHED) return;
        e = { parts: new Array(n), got: 0, n, chars: 0, bytes: 0, timer: null };
        e.timer = setTimer(() => drop(id), ROOM_JOIN_TIMEOUT_MS);
        open.set(id, e);
      }
      if (e.n !== n || e.parts[i] !== undefined) return;
      const b = roomUtf8Length(data);
      if (pendingBytes + b > ROOM_JOIN_MAX_BYTES || e.chars + data.length > ROOM_MAX_WIRE_CHARS) { drop(id); return; }
      e.parts[i] = data;
      e.got += 1;
      e.chars += data.length;
      e.bytes += b;
      pendingBytes += b;
      if (e.got === e.n) {
        const whole = e.parts.join('');
        drop(id);
        onWhole(whole);
      }
    },
    pending: () => open.size,
    pendingBytes: () => pendingBytes,
  };
}
// </room-parts>
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// The signed room token carries its claims in its payload. The viewer reads them to pick the
// polite side of each pair, sign its own SDP, and tell a shared pass apart from a personal one.
function parseTokenClaims(tok) {
  try {
    const part = String(tok || '').split('.')[1] || '';
    const b64 = part.replace(/-/g, '+').replace(/_/g, '/');
    return JSON.parse(atob(b64 + '='.repeat((4 - (b64.length % 4)) % 4)));
  } catch {
    return null;
  }
}

function tokenActorId(tok) {
  return String(parseTokenClaims(tok)?.actor_id || '');
}

function isSharedToken(tok) {
  const claims = parseTokenClaims(tok);
  if (!claims || claims.is_host || claims.via_actor) return false;
  if (typeof claims.shared === 'boolean') return claims.shared;
  return claims.actor_id === 'link';
}

// A reloaded page has no fragment (it is removed on first load), so the token and the room key
// are kept for this tab only, in sessionStorage, until the room ends. For a shared-link visitor,
// the original shared pass (`st`) is also kept so a duplicated tab can start a visit of its own.
function readRoomSession(roomId) {
  try {
    const v = JSON.parse(globalThis.sessionStorage.getItem(`xdive:room:${roomId}`) || 'null');
    return v && typeof v.t === 'string' && v.t ? v : null;
  } catch {
    return null;
  }
}

function writeRoomSession(roomId, t, k, f, st = '') {
  try {
    globalThis.sessionStorage.setItem(
      `xdive:room:${roomId}`,
      JSON.stringify({ t, k: k || '', f: f || '', ...(st ? { st } : {}) }),
    );
  } catch {}
}

function clearRoomSession(roomId) {
  try {
    globalThis.sessionStorage.removeItem(`xdive:room:${roomId}`);
  } catch {}
}

function newVisitId() {
  if (globalThis.crypto?.randomUUID) return globalThis.crypto.randomUUID();
  const bytes = new Uint8Array(16);
  globalThis.crypto?.getRandomValues?.(bytes);
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

// Holds a visitor identity exclusively for one living tab so a duplicated tab (which inherits
// sessionStorage) starts a visit of its own, while a reload keeps the same visitor.
function createVisitHolder() {
  let release = null;
  let heldKey = '';

  const drop = () => {
    heldKey = '';
    if (release) {
      const fn = release;
      release = null;
      try { fn(); } catch {}
    }
  };

  // Waits up to `timeoutMs` for the exclusive visit lock. When free, acquires immediately (0 ms).
  // When a reloading old page still holds the lock while unloading, wakes up the exact moment it releases.
  // When another living tab holds it, aborts after `timeoutMs` so the duplicate starts its own visit.
  function tryWebLock(name, timeoutMs = 650) {
    return new Promise((resolve) => {
      let settled = false;
      const ac = typeof AbortController === 'function' ? new AbortController() : null;
      const done = (ok) => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          resolve(ok);
        }
      };
      const timer = setTimeout(() => {
        if (ac) {
          try { ac.abort(); } catch {}
        }
        done(false);
      }, timeoutMs);
      const opts = ac ? { signal: ac.signal } : { ifAvailable: true };
      navigator.locks.request(name, opts, (lock) => {
        if (!lock || settled) {
          done(false);
          return;
        }
        return new Promise((unlock) => {
          release = unlock;
          done(true);
        });
      }).catch(() => done(false));
    });
  }

  // BroadcastChannel fallback when Web Locks are unavailable.
  // Two tabs opening simultaneously compare random tabIds (smaller tabId wins on both sides).
  // If an already-holding tab replies `held`, wait briefly once in case it is unloading on reload.
  function tryBroadcastChannel(roomId, actorId) {
    return new Promise((resolve) => {
      if (typeof BroadcastChannel !== 'function') {
        resolve(true);
        return;
      }
      const tabId = newVisitId();
      const ch = new BroadcastChannel(`xdive:visit:${roomId}`);
      let state = 'seeking'; // 'seeking' | 'holding' | 'lost'
      let sawHeld = false;
      let retriedAfterHeld = false;
      let timer = null;

      const lose = () => {
        if (state !== 'seeking') return;
        state = 'lost';
        clearTimeout(timer);
        try { ch.close(); } catch {}
        resolve(false);
      };

      const win = () => {
        if (state !== 'seeking') return;
        state = 'holding';
        clearTimeout(timer);
        release = () => {
          try { ch.postMessage({ type: 'release', actorId, from: tabId }); } catch {}
          try { ch.close(); } catch {}
        };
        resolve(true);
      };

      const startWindow = (ms) => {
        clearTimeout(timer);
        timer = setTimeout(() => {
          if (state !== 'seeking') return;
          if (sawHeld && !retriedAfterHeld) {
            retriedAfterHeld = true;
            sawHeld = false;
            try { ch.postMessage({ type: 'claim', actorId, from: tabId }); } catch {}
            startWindow(140);
            return;
          }
          if (sawHeld) lose();
          else win();
        }, ms);
      };

      ch.onmessage = (ev) => {
        const msg = ev?.data;
        if (!msg || msg.actorId !== actorId || msg.from === tabId) return;
        if (state === 'holding') {
          if (msg.type === 'claim' && msg.from) {
            try { ch.postMessage({ type: 'held', actorId, from: tabId, to: msg.from }); } catch {}
          }
          return;
        }
        if (state !== 'seeking') return;
        if (msg.type === 'held' && (!msg.to || msg.to === tabId)) {
          if (retriedAfterHeld) {
            lose();
          } else {
            sawHeld = true;
            startWindow(320);
          }
        } else if (msg.type === 'release' && sawHeld) {
          sawHeld = false;
          retriedAfterHeld = true;
          try { ch.postMessage({ type: 'claim', actorId, from: tabId }); } catch {}
          startWindow(140);
        } else if (msg.type === 'claim' && msg.from) {
          // Simultaneous duplicate tabs settle with the exact same rule on both sides: smaller tabId wins.
          if (msg.from < tabId) {
            lose();
          } else {
            try { ch.postMessage({ type: 'claim', actorId, from: tabId }); } catch {}
          }
        }
      };

      try { ch.postMessage({ type: 'claim', actorId, from: tabId }); } catch {}
      startWindow(140);
    });
  }

  return {
    async claim(roomId, actorId) {
      if (!roomId || !actorId) return true;
      const key = `${roomId}:${actorId}`;
      if (heldKey === key && release) return true;
      drop();
      if (typeof navigator !== 'undefined' && typeof navigator.locks?.request === 'function') {
        const lockName = `xdive:visit:${key}`;
        const ok = await tryWebLock(lockName, 650);
        if (ok) heldKey = key;
        return ok;
      }
      const ok = await tryBroadcastChannel(roomId, actorId);
      if (ok) heldKey = key;
      return ok;
    },
    release: drop,
  };
}

export function extractRoomAndFragmentSecrets(loc = globalThis.location, hist = globalThis.history) {
  const pathname = String(loc?.pathname || '/');
  const match = pathname.match(/^\/r\/([^/]+)/) || pathname.match(/^\/rooms\/([^/]+)/);
  const roomId = match ? decodeURIComponent(match[1]) : '';
  const frag = parseJoinFragment(loc?.hash || '');

  // Gate H4: Strip `#t=...&k=...` synchronously on tick 0 so secrets never sit in location.hash or history
  if (loc?.hash && hist && typeof hist.replaceState === 'function') {
    hist.replaceState(null, '', pathname);
  }
  return {
    roomId,
    token: frag.token,
    e2eeKey: frag.e2ee_key,
    hostFingerprint: frag.host_fingerprint,
    mode: frag.mode,
  };
}

function initViewer() {
  if (typeof document === 'undefined' || !document.getElementById('stage')) return;

  const secrets = extractRoomAndFragmentSecrets(window.location, window.history);
  const roomId = secrets.roomId;
  const cleanPathname = window.location.pathname;
  let token = secrets.token;
  let sharedPass = isSharedToken(token) ? token : '';
  let e2eeKey = secrets.e2eeKey;
  // The host's key as the link names it: whoever is the host here must sign with it.
  let hostFingerprint = secrets.hostFingerprint;
  let hostId = null;
  // This person's own key. A browser that cannot make one still gets in, unproved.
  let myKey = null;
  const visitHolder = createVisitHolder();
  window.addEventListener('pagehide', () => visitHolder.release());
  const mode = secrets.mode;
  const origin = window.location.origin;
  if (!token && roomId) {
    const saved = readRoomSession(roomId);
    if (saved) {
      token = saved.t;
      sharedPass = saved.st || (isSharedToken(saved.t) ? saved.t : '');
      e2eeKey = saved.k || '';
      hostFingerprint = saved.f || '';
    }
  }

  // Tell screen-layer-host's LiveBridgeTransport to stay offline until our room bridge connects,
  // avoiding dead /api/state and /ws requests on join.goxdive.com. Restored right after mount.
  const injectedOfflineFlag = !window.xdiveLayerBridge && !window.location.search.includes('offline=1');
  if (injectedOfflineFlag) {
    window.history.replaceState(null, '', `${cleanPathname}?offline=1`);
  }

  const statusDot = document.getElementById('statusDot');
  const statusBadge = document.getElementById('statusBadge');
  const aclBadge = document.getElementById('aclBadge');
  const securityBadge = document.getElementById('securityBadge');
  const peerPresenceStrip = document.getElementById('peerPresenceStrip');
  const surfaceSwitcher = document.getElementById('surfaceSwitcher');
  const stage = document.getElementById('stage');
  const videoEl = document.getElementById('remoteVideo');
  const btnPlayVideo = document.getElementById('btnPlayVideo');
  const fallbackImg = document.getElementById('fallbackImg');
  const emptyState = document.getElementById('emptyState');
  const emptyTitle = document.getElementById('emptyTitle');
  const emptySub = document.getElementById('emptySub');
  const btnConnectAi = document.getElementById('btnConnectAi');
  const btnPullCursorDesktop = document.getElementById('btnPullCursorDesktop');
  const btnShareSurface = document.getElementById('btnShareSurface');
  const btnCopyDrawLink = document.getElementById('btnCopyDrawLink');
  const btnCopyViewLink = document.getElementById('btnCopyViewLink');
  const btnStopShare = document.getElementById('btnStopShare');
  const btnDockVoice = document.getElementById('btnDockVoice');
  const btnVoiceDesktop = document.getElementById('btnVoiceDesktop');
  // Both Voice buttons (phone dock and computer bar) show the same state.
  const voiceButtons = [btnDockVoice, btnVoiceDesktop].filter(Boolean);
  const btnDockDraw = document.getElementById('btnDockDraw');
  const drawButtons = [document.getElementById('btnDrawDesktop'), btnDockDraw].filter(Boolean);
  const controlButtons = [document.getElementById('btnControlDesktop'), document.getElementById('btnControlMobile')];
  const controlCuePill = document.getElementById('controlCuePill');
  const onPhone = window.matchMedia('(max-width: 640px)');
  const btnDockPullCursor = document.getElementById('btnDockPullCursor');
  const btnDockMore = document.getElementById('btnDockMore');
  const handoffPortal = document.getElementById('handoffPortal');
  const handoffTrailSvg = document.getElementById('handoffTrailSvg');
  const handoffTrailPath = document.getElementById('handoffTrailPath');
  const handoffCursor = document.getElementById('handoffCursor');
  const handoffCursorLabel = document.getElementById('handoffCursorLabel');
  const toastEl = document.getElementById('toast');

  // Bring your AI sheet elements
  const aiModal = document.getElementById('aiModal');
  const btnCloseAi = document.getElementById('btnCloseAi');
  const aiEmptyMsg = document.getElementById('aiEmptyMsg');
  const aiDetailsWrap = document.getElementById('aiDetailsWrap');
  const btnCopyAiInvite = document.getElementById('btnCopyAiInvite');
  const btnCopyAiInviteLabel = document.getElementById('btnCopyAiInviteLabel');
  const aiPermSummary = document.getElementById('aiPermSummary');
  const aiTechDetails = document.getElementById('aiTechDetails');
  const aiKeyNote = document.getElementById('aiKeyNote');
  const btnCopyAiKey = document.getElementById('btnCopyAiKey');
  const aiEndpointsList = document.getElementById('aiEndpointsList');
  const aiTokenDisplay = document.getElementById('aiTokenDisplay');
  const btnToggleAiToken = document.getElementById('btnToggleAiToken');
  const btnCopyAiToken = document.getElementById('btnCopyAiToken');
  const aiCurlSnippet = document.getElementById('aiCurlSnippet');
  const btnCopyAiCurl = document.getElementById('btnCopyAiCurl');
  const aiBridgeSnippet = document.getElementById('aiBridgeSnippet');
  const btnCopyAiBridge = document.getElementById('btnCopyAiBridge');

  let bridge = null;
  let bridgeUnsub = null;
  let applyingRemote = 0;
  let selfPeer = null;
  let roomKeys = null;
  let sframeWorker = null;
  // People removed from this room: their connections are closed and nothing they send is taken.
  const removedPeople = new Set();
  const offerLedger = new SdpOfferLedger();
  let sseAbort = null;
  let computerSoundStream = null;
  let audioVisit = null;
  let ended = false;
  let surfaces = new Map();
  let activeSurfaceId = null;
  let controlApprovalState = 'requestable';
  let controlExpiryTimer;
  let controlExpiresAt = Infinity;
  let isControlling = false;
  let controlRun = 0;
  let controlSendQueue = Promise.resolve();
  let controlRequestRelay = null;
  let heldControlPointer = null;
  let lastControlMove = -Infinity;
  let lastControlEscape = -Infinity;
  let followed = null; // the person this page goes along with
  let pickedByHand = false;
  let iceServers = [];
  let iceTransportPolicy = 'all';
  let waysGoodUntil = 0;
  let askingForWays = null;
  let dataChannelCfg = {
    cursors: { label: 'xdive-cursors', ordered: false, maxRetransmits: 0 },
    control: { label: 'xdive-control', ordered: true },
  };
  let lastCursorSentMs = 0;
  let cursorShownInside = false;
  let cursorLastU = 0.5;
  let cursorLastV = 0.5;
  let dataSeq = 0;
  let lastFallbackBlobUrl = null;
  let aiTokenRevealed = false;
  let copyResetTimer = null;
  // Voice: this page's microphone is one local track under VOICE_KEY, sent on every connection like a
  // screen track, so the same encrypt transform, offers and late-joiner path apply. Mute disables the
  // track (silence is sent, the sender stays); leaving the room stops it.
  const VOICE_KEY = 'voice';
  let voiceOn = false;
  let micOpening = false;
  let penBarOpen = false;
  let activeHandoffAnimations = [];
  const seenHandoffIds = new Set();
  const roomPeers = new Map();
  // The lasting key each person proved, by person. A yes that is kept belongs to it.
  const provedKeys = new Map();
  // What plays moments from friends. Nothing of it is loaded before the first one comes.
  let moments = null;
  // Network addresses that arrived before their connection, by person: { session, candidates }.
  const earlyIce = new Map();
  const peerWork = new Map();
  const roomRequests = new AbortController();

  const peerConnections = new Map();
  const localStreams = new Map();
  const remoteVoice = new Map();
  // Each picture that arrives, and the id its stream came with.
  const pictures = new WeakMap();
  const seenSurfaces = new Set();
  const pendingRemote = [];
  const appliedOpIds = new Set();
  let selfId = tokenActorId(token);
  let camCache = { at: 0, value: null };

  const narrow = matchMedia('(max-width: 640px)'); // a phone: no room for two screens, or for faces a finger can tell apart
  const peopleSheet = document.getElementById('peopleSheet');
  const peopleList = document.getElementById('peopleList');
  peopleSheet.onclick = (e) => { if (e.target === peopleSheet) peopleSheet.close(); };
  document.getElementById('btnClosePeople').onclick = () => peopleSheet.close();

  function openPeople() {
    renderPeople();
    if (!peopleSheet.open) peopleSheet.showModal();
  }
  // Everybody in the room. A press goes along with that person, and a second one stops it.
  function renderPeople() {
    const at = document.activeElement?.dataset?.person;
    peopleList.replaceChildren(...[...roomPeers.values()].map((peer) => {
      const isMe = peer.actor_id === selfId;
      const isFollowed = peer.actor_id === followed;
      const row = document.createElement(isMe ? 'div' : 'button');
      row.className = 'person-row';
      row.dataset.person = peer.actor_id;
      const part = (className, words) => Object.assign(document.createElement('span'), { className, textContent: words });
      const face = part(`peer-avatar ${peerToneClass(peer)}`, peerInitials(peer));
      face.setAttribute('aria-hidden', 'true');
      row.append(face, part('person-name', peer.display_name || peer.actor_id), part('person-does', isMe ? 'You' : isFollowed ? 'Following' : 'Follow'));
      if (!isMe) {
        row.type = 'button';
        row.onclick = () => {
          peopleSheet.close();
          follow(isFollowed ? null : peer.actor_id);
        };
      }
      return row;
    }));
    if (at) peopleList.querySelector(`[data-person="${CSS.escape(at)}"]`)?.focus();
  }

  function peerInitials(peer) {
    const raw = String(peer?.display_name || peer?.actor_id || '?').trim();
    const numbered = raw.match(/^([A-Za-z]).*\s+(\d+)$/);
    if (numbered && numbered[2].length <= 2) return `${numbered[1].toUpperCase()}${numbered[2]}`;
    return raw.slice(0, 1).toUpperCase();
  }

  function syncBridgeMakers() {
    if (!bridge || typeof bridge.setMakers !== 'function') return;
    const prev = bridge.getState?.()?.makers || { others: true, by: {} };
    const names = {};
    const people = [];
    for (const peer of roomPeers.values()) {
      const label = peer.display_name || peer.actor_id;
      names[peer.actor_id] = label;
      people.push({ id: peer.actor_id, name: label, isYou: peer.actor_id === selfId, makers: [peer.actor_id] });
    }
    bridge.setMakers({ others: prev.others ?? true, by: prev.by || {}, names, people });
  }

  function peerToneClass(peer) {
    if (selfPeer && peer.actor_id === selfPeer.actor_id) return 'is-accent';
    let h = 0;
    const s = String(peer?.actor_id || '');
    for (let i = 0; i < s.length; i += 1) h = (h * 31 + s.charCodeAt(i)) >>> 0;
    return h % 3 === 0 ? 'is-ink' : h % 3 === 1 ? 'is-accent' : '';
  }

  function renderPeerPresenceStrip() {
    syncBridgeMakers();
    moments?.then(tellMomentsWhoIsHere).catch(() => {});
    if (!peerPresenceStrip) return;
    if (peopleSheet.open) renderPeople();
    const hadFocus = document.activeElement?.classList.contains('people-btn');
    peerPresenceStrip.innerHTML = '';
    const list = [...roomPeers.values()];
    if (list.length === 0) {
      peerPresenceStrip.setAttribute('aria-label', 'No active peers');
      return;
    }
    const maxVisible = window.innerWidth >= 1000 ? 8 : 3;
    const visible = list.slice(0, maxVisible);
    for (const peer of visible) {
      const isOther = peer.actor_id !== selfId && !narrow.matches;
      const av = document.createElement(isOther ? 'button' : 'span');
      av.className = `peer-avatar ${peerToneClass(peer)}`.trim();
      if (isOther) {
        av.type = 'button';
        av.onclick = () => follow(peer.actor_id === followed ? null : peer.actor_id);
      }
      if (peer.actor_id !== selfId) av.setAttribute('aria-pressed', String(peer.actor_id === followed));
      av.textContent = peerInitials(peer);
      const label = peer.display_name || peer.actor_id;
      const role = peer.actor_kind || 'participant';
      av.title = `${label} (${role})`;
      av.setAttribute('aria-label', isOther ? `Follow ${label}` : `${label}, ${role}`);
      av.dataset.peerId = peer.actor_id;
      peerPresenceStrip.appendChild(av);
    }
    const overflow = list.length - maxVisible;
    if (overflow > 0) {
      const more = document.createElement(narrow.matches ? 'span' : 'button');
      if (!narrow.matches) Object.assign(more, { type: 'button', onclick: openPeople });
      more.className = 'peer-avatar is-overflow';
      more.textContent = `+${overflow}`;
      more.title = `${overflow} more in room`;
      more.setAttribute('aria-label', `${overflow} more active peers`);
      peerPresenceStrip.appendChild(more);
    }
    if (narrow.matches) {
      const all = Object.assign(document.createElement('button'), { type: 'button', className: 'people-btn', onclick: openPeople });
      all.setAttribute('aria-label', `People, ${list.length}`);
      peerPresenceStrip.appendChild(all);
      if (hadFocus) all.focus();
    }
    peerPresenceStrip.setAttribute('aria-label', `${list.length} active room peers`);
  }

  function rememberHandoffId(id) {
    if (!id) return true;
    if (seenHandoffIds.has(id)) return false;
    if (seenHandoffIds.size >= 64) {
      const oldest = seenHandoffIds.values().next().value;
      seenHandoffIds.delete(oldest);
    }
    seenHandoffIds.add(id);
    return true;
  }

  function cancelHandoffAnimations() {
    for (const anim of activeHandoffAnimations) {
      try { anim.cancel(); } catch {}
    }
    activeHandoffAnimations = [];
  }

  function vibrateArrival() {
    try {
      if (typeof navigator !== 'undefined' && typeof navigator.vibrate === 'function') {
        navigator.vibrate([12, 22, 18]);
      }
    } catch {}
  }

  function playCursorHandoff(event = {}) {
    if (!handoffPortal || !handoffCursor || !handoffTrailSvg || !handoffTrailPath) return;
    if (event.handoff_id && !rememberHandoffId(event.handoff_id)) return;

    cancelHandoffAnimations();
    const vw = window.innerWidth || 390;
    const vh = window.innerHeight || 844;
    const validEdges = new Set(['left', 'right', 'top', 'bottom']);
    const edge = validEdges.has(event.to_edge) ? event.to_edge : validEdges.has(event.from_edge) ? event.from_edge : 'left';
    const frac = Math.max(0.14, Math.min(0.84, Number.isFinite(Number(event.normalized_y)) ? Number(event.normalized_y) : 0.44));
    const velocity = Number.isFinite(Number(event.velocity_pt_s)) ? Number(event.velocity_pt_s) : 1180;
    const stretch = velocity > 900 ? Math.min(1.34, 1 + (velocity - 900) / 3600) : 1.08;
    const squash = velocity > 900 ? Math.max(0.84, 1 - (velocity - 900) / 9000) : 0.96;

    const label = String(
      event.label || roomPeers.get(event.peer_id || event.actor_id)?.display_name || event.peer_id || event.actor_id || 'Cursor',
    ).slice(0, 18);
    if (handoffCursorLabel) handoffCursorLabel.textContent = label;

    let startX = 0;
    let startY = Math.round(vh * frac);
    let endX = Math.round(vw * 0.56);
    let endY = Math.round(vh * Math.min(0.68, Math.max(0.26, frac)));
    let angleDeg = 0;

    if (edge === 'right') {
      startX = vw;
      endX = Math.round(vw * 0.42);
      angleDeg = 180;
    } else if (edge === 'top') {
      startX = Math.round(vw * frac);
      startY = 0;
      endX = Math.round(vw * 0.5);
      endY = Math.round(vh * 0.42);
      angleDeg = 90;
    } else if (edge === 'bottom') {
      startX = Math.round(vw * frac);
      startY = vh;
      endX = Math.round(vw * 0.5);
      endY = Math.round(vh * 0.52);
      angleDeg = -90;
    }

    const reducedMotion = typeof window.matchMedia === 'function' && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
    if (reducedMotion) {
      handoffPortal.style.opacity = '0';
      handoffTrailPath.setAttribute('opacity', '0');
      handoffCursor.style.transform = `translate3d(${endX - 7}px, ${endY - 7}px, 0)`;
      if (typeof handoffCursor.animate === 'function') {
        const fade = handoffCursor.animate(
          [
            { opacity: 0 },
            { opacity: 1, offset: 0.28 },
            { opacity: 1, offset: 0.72 },
            { opacity: 0 },
          ],
          { duration: 220, easing: 'ease-out', fill: 'forwards' },
        );
        activeHandoffAnimations.push(fade);
      }
      vibrateArrival();
      return;
    }

    // Position the 44 px glowing edge portal slit on the arrival bezel
    const isHoriz = edge === 'top' || edge === 'bottom';
    handoffPortal.classList.toggle('is-horizontal', isHoriz);
    if (edge === 'left') {
      handoffPortal.style.left = '0px';
      handoffPortal.style.top = `${Math.max(16, startY - 22)}px`;
      handoffPortal.style.right = 'auto';
      handoffPortal.style.bottom = 'auto';
    } else if (edge === 'right') {
      handoffPortal.style.left = 'auto';
      handoffPortal.style.right = '0px';
      handoffPortal.style.top = `${Math.max(16, startY - 22)}px`;
      handoffPortal.style.bottom = 'auto';
    } else if (edge === 'top') {
      handoffPortal.style.top = '0px';
      handoffPortal.style.left = `${Math.max(16, startX - 22)}px`;
      handoffPortal.style.right = 'auto';
      handoffPortal.style.bottom = 'auto';
    } else {
      handoffPortal.style.top = 'auto';
      handoffPortal.style.bottom = '0px';
      handoffPortal.style.left = `${Math.max(16, startX - 22)}px`;
      handoffPortal.style.right = 'auto';
    }

    // Tapered comet trail SVG path spanning from portal slit to arrival coordinate
    handoffTrailSvg.setAttribute('viewBox', `0 0 ${vw} ${vh}`);
    const grad = handoffTrailSvg.querySelector('#handoffTrailGrad');
    if (grad) {
      grad.setAttribute('x1', String(startX));
      grad.setAttribute('y1', String(startY));
      grad.setAttribute('x2', String(endX));
      grad.setAttribute('y2', String(endY));
    }
    const ctrlX = startX + (endX - startX) * 0.46;
    const ctrlY = startY + (endY - startY) * 0.34 - (isHoriz ? 0 : 18);
    handoffTrailPath.setAttribute('d', `M ${startX} ${startY} Q ${ctrlX} ${ctrlY} ${endX} ${endY}`);

    if (typeof handoffPortal.animate === 'function') {
      const portalAnim = handoffPortal.animate(
        [
          { opacity: 0, transform: isHoriz ? 'scaleX(0.35)' : 'scaleY(0.35)' },
          { opacity: 1, transform: isHoriz ? 'scaleX(1.15)' : 'scaleY(1.15)', offset: 0.1 },
          { opacity: 1, transform: isHoriz ? 'scaleX(1.04)' : 'scaleY(1.04)', offset: 0.65 },
          { opacity: 0, transform: isHoriz ? 'scaleX(0.4)' : 'scaleY(0.4)' },
        ],
        { duration: 520, easing: 'cubic-bezier(0.22, 1, 0.36, 1)', fill: 'forwards' },
      );
      activeHandoffAnimations.push(portalAnim);
    }

    if (typeof handoffTrailPath.animate === 'function') {
      const trailAnim = handoffTrailPath.animate(
        [
          { opacity: 0, strokeWidth: 3 },
          { opacity: 1, strokeWidth: 9, offset: 0.36 },
          { opacity: 0.62, strokeWidth: 5, offset: 0.72 },
          { opacity: 0, strokeWidth: 1.5 },
        ],
        { duration: 520, easing: 'cubic-bezier(0.22, 1, 0.36, 1)', fill: 'forwards' },
      );
      activeHandoffAnimations.push(trailAnim);
    }

    const dx0 = startX - 7;
    const dy0 = startY - 7;
    const dxMid = Math.round(startX + (endX - startX) * 0.52) - 7;
    const dyMid = Math.round(startY + (endY - startY) * 0.46) - 7;
    const dx1 = endX - 7;
    const dy1 = endY - 7;

    if (typeof handoffCursor.animate === 'function') {
      const flightAnim = handoffCursor.animate(
        [
          {
            opacity: 0,
            transform: `translate3d(${dx0}px, ${dy0}px, 0) scale(0.75)`,
          },
          {
            opacity: 1,
            transform: `translate3d(${dx0}px, ${dy0}px, 0) scale(1.02)`,
            offset: 0.1,
          },
          {
            opacity: 1,
            transform: `translate3d(${dxMid}px, ${dyMid}px, 0) rotate(${angleDeg * 0.04}deg) scale(${stretch}, ${squash})`,
            offset: 0.46,
          },
          {
            opacity: 1,
            transform: `translate3d(${dx1}px, ${dy1}px, 0) scale(1.12, 0.94)`,
            offset: 0.8,
          },
          {
            opacity: 1,
            transform: `translate3d(${dx1}px, ${dy1}px, 0) scale(1)`,
            offset: 0.92,
          },
          {
            opacity: 0,
            transform: `translate3d(${dx1}px, ${dy1}px, 0) scale(0.96)`,
          },
        ],
        {
          duration: 520,
          easing: 'ease-out',
          fill: 'forwards',
        },
      );
      activeHandoffAnimations.push(flightAnim);
      flightAnim.onfinish = () => {
        if (bridge && !ended) {
          withRemoteGuard(() => {
            bridge.pushCursor({
              actor_id: event.peer_id || event.actor_id || 'handoff-cursor',
              x: endX,
              y: endY,
              label,
              poking: true,
              updated_at: Date.now(),
            });
          });
        }
      };
    }

    setTimeout(() => {
      if (!ended) vibrateArrival();
    }, 360);
  }

  // Deterministic hook for visual QA / automated browser proofs
  window.__xdivePlayCursorHandoff = (opts = {}) => playCursorHandoff(opts);

  async function triggerPullCursor() {
    const handoffId = `hoff-${Date.now().toString(36)}-${Math.random().toString(16).slice(2, 6)}`;
    const payload = {
      handoff_id: handoffId,
      surface_id: activeSurfaceId,
      from_device_id: 'remote-host',
      to_device_id: selfPeer?.computer_id || 'mobile-web',
      from_edge: 'right',
      to_edge: 'left',
      normalized_y: 0.44,
      velocity_pt_s: 1280,
      sent_mono_ms: Math.round(performance.now()),
      cursor_skin_id: 'default',
      peer_id: selfPeer?.actor_id || 'you',
    };

    if (btnDockPullCursor) {
      btnDockPullCursor.classList.add('is-active');
      setTimeout(() => btnDockPullCursor.classList.remove('is-active'), 560);
    }

    // Play immediately for responsive 0-ms tactile feedback
    playCursorHandoff(payload);

    if (roomId && token && !ended) {
      if (selfPeer?.acl_mode === 'view') {
        toast('Ask the host for draw access to share your cursor');
        return;
      }
      const wire = await sealChannelMessage({ type: 'cursor_handoff', handoff: payload });
      for (const conn of peerConnections.values()) {
        if (conn.controlDc && conn.controlDc.readyState === 'open') {
          try { for (const frame of splitRoomWire(wire)) conn.controlDc.send(frame); } catch {}
        }
      }
      try {
        await api(`/rooms/${encodeURIComponent(roomId)}/handoff`, payload);
        toast('Cursor pulled to this screen');
      } catch (err) {
        toast(err.message);
      }
    } else {
      toast('Cursor handoff preview');
    }
  }

  function setStatus(state, label) {
    statusDot.className = state === 'live' ? 'status-dot live' : state === 'ended' ? 'status-dot ended' : 'status-dot';
    statusDot.setAttribute('title', label);
    statusBadge.textContent = label;
  }

  function toast(msg) {
    toastEl.textContent = msg;
    toastEl.classList.add('show');
    clearTimeout(toast._t);
    toast._t = setTimeout(() => toastEl.classList.remove('show'), 2200);
  }

  async function copyText(text) {
    if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
      try {
        await navigator.clipboard.writeText(text);
        return true;
      } catch {
        // Fallback below for restricted mobile WebViews
      }
    }
    const ta = document.createElement('textarea');
    ta.value = text;
    ta.setAttribute('readonly', '');
    ta.style.position = 'fixed';
    ta.style.top = '-9999px';
    ta.style.left = '-9999px';
    document.body.appendChild(ta);
    ta.select();
    let ok = false;
    try {
      ok = document.execCommand('copy');
    } catch {
      ok = false;
    }
    ta.remove();
    if (!ok) throw new Error('Copy failed. Please copy manually.');
    return true;
  }

  function clearAiPanelSecrets() {
    aiTokenRevealed = false;
    if (copyResetTimer) {
      clearTimeout(copyResetTimer);
      copyResetTimer = null;
    }
    if (btnCopyAiInviteLabel) btnCopyAiInviteLabel.textContent = 'Copy AI invite';
    if (aiTechDetails) aiTechDetails.open = false;
    if (btnToggleAiToken) btnToggleAiToken.textContent = 'Show';
    if (aiEndpointsList) aiEndpointsList.textContent = '';
    if (aiTokenDisplay) aiTokenDisplay.textContent = '';
    if (aiCurlSnippet) aiCurlSnippet.textContent = '';
    if (aiBridgeSnippet) aiBridgeSnippet.textContent = '';
    if (aiKeyNote) aiKeyNote.hidden = true;
    if (aiModal) aiModal.hidden = true;
    if (btnConnectAi) btnConnectAi.setAttribute('aria-expanded', 'false');
  }

  function buildAiData() {
    const encodedRoom = encodeURIComponent(roomId);
    const surfaceRef = activeSurfaceId ? encodeURIComponent(activeSurfaceId) : '<surface_id>';
    const base = `${origin}/rooms/${encodedRoom}`;
    const roomUrl = `${origin}/r/${encodedRoom}`;
    const snapshotUrl = `${base}/snapshot`;
    const frameUrl = `${base}/frames/${surfaceRef}`;
    const drawUrl = `${base}/draw`;
    const inputUrl = `${base}/input`;
    const displayToken = aiTokenRevealed ? token : '<YOUR_ROOM_TOKEN>';
    const curl = `curl -sS -H "Authorization: Bearer ${displayToken}" "${snapshotUrl}"`;
    const bridgeObj = {
      room_id: roomId,
      origin,
      acl_mode: selfPeer?.acl_mode || 'unknown',
      auth_header: 'Authorization: Bearer <YOUR_ROOM_TOKEN>',
      endpoints: {
        snapshot: { method: 'GET', url: snapshotUrl },
        frame: { method: 'GET', url: frameUrl },
        draw: { method: 'POST', url: drawUrl },
        input: { method: 'POST', url: inputUrl },
      },
      end_to_end_encrypted: Boolean(e2eeKey),
      token_transport: 'authorization_bearer_header_only',
    };

    const acl = selfPeer?.acl_mode || 'view';
    const aclText =
      acl === 'control'
        ? 'view, draw, and request control'
        : acl === 'draw'
          ? 'view and draw on your own layer'
          : 'view only';

    const inviteLines = [
      `Join my live xdive screen room (${aclText}).`,
      `Room link: ${roomUrl}`,
      `Send the access token in the "Authorization: Bearer <token>" header (never in a URL query string).`,
      `Access token: ${token}`,
    ];
    if (e2eeKey) {
      inviteLines.push(`Room encryption key (AES-256-GCM / SFrame): ${e2eeKey}`);
    }
    inviteLines.push(
      `Read state: GET ${snapshotUrl}`,
      `Read frame: GET ${frameUrl}`,
      `Draw on your own layer: POST ${drawUrl}`,
    );
    if (acl === 'control') {
      inviteLines.push(`Request input (needs host approval): POST ${inputUrl}`);
    }

    return {
      snapshotUrl,
      frameUrl,
      drawUrl,
      inputUrl,
      curl,
      curlWithSecret: `curl -sS -H "Authorization: Bearer ${token}" "${snapshotUrl}"`,
      bridgeJson: JSON.stringify(bridgeObj, null, 2),
      invitePrompt: inviteLines.join('\n'),
    };
  }

  function renderAiPanel() {
    if (!aiModal || !aiEmptyMsg || !aiDetailsWrap) return;
    if (ended || !roomId || !token) {
      aiEmptyMsg.hidden = false;
      aiEmptyMsg.textContent = ended
        ? 'This share has ended. AI access is closed.'
        : 'Open a share invite link first to get an AI invite for this room.';
      aiDetailsWrap.style.display = 'none';
      return;
    }

    aiEmptyMsg.hidden = true;
    aiDetailsWrap.style.display = 'flex';
    const acl = selfPeer?.acl_mode || 'view';
    aiPermSummary.textContent =
      acl === 'control'
        ? 'Access: View, draw & control'
        : acl === 'draw'
          ? 'Access: View & draw'
          : 'Access: View only';
    if (aiKeyNote) aiKeyNote.hidden = !e2eeKey;

    const info = buildAiData();
    aiEndpointsList.textContent = '';
    const rows = [
      ['GET', info.snapshotUrl, 'Shared screen list and room state'],
      ['GET', info.frameUrl, 'Latest image frame'],
      ['POST', info.drawUrl, 'Cursor or drawing on your own layer'],
      ['POST', info.inputUrl, 'Click or type input after host approval'],
    ];
    for (const [method, url, desc] of rows) {
      const li = document.createElement('li');
      const strong = document.createElement('strong');
      strong.textContent = `${method} `;
      const code = document.createElement('code');
      code.textContent = url;
      const note = document.createElement('div');
      note.style.color = 'var(--text-muted)';
      note.style.fontSize = '11px';
      note.style.marginTop = '2px';
      note.textContent = desc;
      li.appendChild(strong);
      li.appendChild(code);
      li.appendChild(note);
      aiEndpointsList.appendChild(li);
    }

    aiTokenDisplay.textContent = aiTokenRevealed ? token : '•'.repeat(Math.min(32, Math.max(16, token.length)));
    btnToggleAiToken.textContent = aiTokenRevealed ? 'Hide' : 'Show';
    aiCurlSnippet.textContent = info.curl;
    aiBridgeSnippet.textContent = info.bridgeJson;
  }

  function openAiPanel() {
    if (!aiModal) return;
    renderAiPanel();
    aiModal.hidden = false;
    btnConnectAi?.setAttribute('aria-expanded', 'true');
    (btnCopyAiInvite && aiEmptyMsg.hidden ? btnCopyAiInvite : btnCloseAi)?.focus();
  }

  function closeAiPanel() {
    if (!aiModal) return;
    aiModal.hidden = true;
    btnConnectAi?.setAttribute('aria-expanded', 'false');
    btnConnectAi?.focus();
  }

  function ensureVideoPlaying() {
    if (!videoEl.srcObject) return;
    const playPromise = videoEl.play?.();
    if (playPromise && typeof playPromise.then === 'function') {
      playPromise
        .then(() => {
          if (btnPlayVideo) btnPlayVideo.hidden = true;
        })
        .catch(() => {
          if (btnPlayVideo) btnPlayVideo.hidden = false;
        });
    }
  }

  function computeContainedRect(viewerW, viewerH, streamW, streamH) {
    const scale = Math.min(viewerW / streamW, viewerH / streamH);
    const renderW = streamW * scale;
    const renderH = streamH * scale;
    return {
      offsetX: (viewerW - renderW) / 2,
      offsetY: (viewerH - renderH) / 2,
      renderW,
      renderH,
      scale,
    };
  }

  function currentStreamDims() {
    if (videoEl.videoWidth > 0 && videoEl.videoHeight > 0) {
      return { w: videoEl.videoWidth, h: videoEl.videoHeight };
    }
    if (fallbackImg.naturalWidth > 0 && fallbackImg.naturalHeight > 0) {
      return { w: fallbackImg.naturalWidth, h: fallbackImg.naturalHeight };
    }
    const s = surfaces.get(activeSurfaceId);
    return { w: s?.width || 1920, h: s?.height || 1080 };
  }

  function viewportToNormalized(vx, vy) {
    const fit = stageFit();
    const rawU = (vx - fit.left - fit.offsetX) / fit.renderW;
    const rawV = (vy - fit.top - fit.offsetY) / fit.renderH;
    return {
      u: Math.max(0, Math.min(1, rawU)),
      v: Math.max(0, Math.min(1, rawV)),
      inside: rawU >= 0 && rawU <= 1 && rawV >= 0 && rawV <= 1,
    };
  }

  // Strokes and pointers travel in picture space: (0, 0) to (1, 1) across the shared picture, so a
  // phone and a computer draw them in the same place. The bridge keeps its own world coordinates
  // (screen = pan + world * zoom); the camera is read from the bridge, cached for a quarter second.
  function stageFit() {
    const r = stage.getBoundingClientRect();
    const { w, h } = currentStreamDims();
    return { ...computeContainedRect(r.width, r.height, w, h), left: r.left, top: r.top };
  }

  function cameraOf() {
    const now = performance.now();
    if (now - camCache.at < 250 && camCache.value) return camCache.value;
    const cam = bridge?.getState?.()?.camera || {};
    const zoom = Number(cam.zoom);
    camCache = {
      at: now,
      value: { panX: Number(cam.pan_x) || 0, panY: Number(cam.pan_y) || 0, zoom: zoom > 0 ? zoom : 1 },
    };
    return camCache.value;
  }

  function worldToPicture(x, y, cam = cameraOf(), fit = stageFit()) {
    const sx = cam.panX + x * cam.zoom;
    const sy = cam.panY + y * cam.zoom;
    return { u: (sx - fit.left - fit.offsetX) / fit.renderW, v: (sy - fit.top - fit.offsetY) / fit.renderH };
  }

  function pictureToWorld(u, v, cam = cameraOf(), fit = stageFit()) {
    const sx = fit.left + fit.offsetX + u * fit.renderW;
    const sy = fit.top + fit.offsetY + v * fit.renderH;
    return { x: (sx - cam.panX) / cam.zoom, y: (sy - cam.panY) / cam.zoom, fit };
  }

  function mapPoint(p, toPoint) {
    if (Array.isArray(p?.values)) {
      const [a, b] = toPoint(Number(p.values[0]), Number(p.values[1]));
      return { ...p, values: [a, b, ...p.values.slice(2)] };
    }
    if (typeof p?.x === 'number' && typeof p?.y === 'number') {
      const [a, b] = toPoint(p.x, p.y);
      return { ...p, x: a, y: b };
    }
    return p;
  }

  // Maps every coordinate set of an operation (camelCase, and the raw snake_case copy) without
  // touching the original object.
  function mapOpCoordinates(op, toPoint) {
    const mapSets = (sets) => sets.map((set) => ({ ...set, points: (set.points || []).map((p) => mapPoint(p, toPoint)) }));
    const body = { ...(op.body || {}) };
    const effects = body.effects;
    if (effects?.translate_by_ref) {
      const [u,v] = toPoint(0,0);
      body.effects = {...effects, translate_by_ref: Object.fromEntries(Object.entries(effects.translate_by_ref).map(([ref, delta]) => {
        if (!Array.isArray(delta)) return [ref,delta];
        const [x,y] = toPoint(delta[0],delta[1]);
        return [ref,[x-u,y-v]];
      }))};
    }
    for (const key of ['coordinateSets', 'coordinate_sets']) {
      if (Array.isArray(body[key])) body[key] = mapSets(body[key]);
    }
    if (effects?.transform_by_ref) {
      body.effects = {...body.effects, transform_by_ref: Object.fromEntries(Object.entries(effects.transform_by_ref).map(([ref,spec])=>
        [ref,Array.isArray(spec?.origin) ? {...spec,origin:toPoint(...spec.origin)} : spec]))};
    }
    if (body.raw && typeof body.raw === 'object') {
      const raw = { ...body.raw };
      for (const key of ['coordinateSets', 'coordinate_sets']) {
        if (Array.isArray(raw[key])) raw[key] = mapSets(raw[key]);
      }
      body.raw = raw;
    }
    return { ...op, body };
  }

  function mapOpToPicture(op) {
    const cam = cameraOf();
    const fit = stageFit();
    return mapOpCoordinates(op, (x, y) => {
      const p = worldToPicture(x, y, cam, fit);
      return [p.u, p.v];
    });
  }

  function mapOpFromPicture(op) {
    const cam = cameraOf();
    const fit = stageFit();
    return mapOpCoordinates(op, (u, v) => {
      const w = pictureToWorld(u, v, cam, fit);
      return [w.x, w.y];
    });
  }

  // The board keeps every line in pixels of this page. When the picture moves or gets another shape (its first frame, a
  // resized window, another screen), the lines move with it, so each stays on its place in the picture.
  let inkFit = null;
  function settleInk() {
    if (!bridge) return;
    const was = inkFit;
    const now = stageFit();
    inkFit = now;
    if (!was || !['left', 'top', 'offsetX', 'offsetY', 'renderW', 'renderH'].some((side) => was[side] !== now[side])) return;
    const { operations = [] } = bridge.getState();
    if (!operations.length || !(was.renderW > 0 && was.renderH > 0)) return;
    const cam = cameraOf();
    bridge.setState({ operations: operations.map((op) => mapOpCoordinates(op.raw ?? op, (x, y) => {
      const { u, v } = worldToPicture(x, y, cam, was);
      const place = pictureToWorld(u, v, cam, now);
      return [place.x, place.y];
    })) });
  }
  for (const what of ['loadedmetadata', 'resize']) videoEl.addEventListener(what, settleInk);
  new ResizeObserver(settleInk).observe(stage);

  // Strokes that arrived before the bridge was attached are applied as soon as it is.
  function flushPendingRemote() {
    while (bridge && pendingRemote.length) {
      const item = pendingRemote.shift();
      if (item.sl) applyRemoteSlEvent(item.sl);
      else applyStandardOverlayToBridge(item.ov);
    }
  }
  function enterEndedState(
    detail = 'The host stopped sharing or revoked this link.',
    { title = 'This share has ended', status = 'Ended' } = {},
  ) {
    if (ended) return;
    ended = true;
    setControlApproval('requestable');
    roomRequests.abort();
    if (bridgeUnsub) {
      try { bridgeUnsub(); } catch {}
      bridgeUnsub = null;
    }
    if (bridge) {
      try { bridge.setState({ inkAccess: 'none' }); bridge.setInteractive(false); } catch {}
      showPenBar(false);
    }
    if (sseAbort) {
      try { sseAbort.abort(); } catch {}
      sseAbort = null;
    }
    for (const conn of [...peerConnections.values()]) closeEntry(conn);
    earlyIce.clear();
    for (const stream of localStreams.values()) {
      for (const t of stream.getTracks()) {
        try { t.stop(); } catch {}
      }
    }
    localStreams.clear();
    for (const track of [...remoteVoice.keys()]) dropRemoteVoice(track);
    voiceOn = false;
    paintVoiceButtons();
    if (sframeWorker) {
      try { sframeWorker.postMessage({ type: 'revoke' }); sframeWorker.terminate(); } catch {}
      sframeWorker = null;
    }
    if (lastFallbackBlobUrl) {
      URL.revokeObjectURL(lastFallbackBlobUrl);
      lastFallbackBlobUrl = null;
    }
    videoEl.srcObject = null;
    if (btnPlayVideo) btnPlayVideo.hidden = true;
    fallbackImg.removeAttribute('src');
    fallbackImg.style.display = 'none';
    surfaces.clear();
    roomPeers.clear();
    moments?.then((friends) => friends.close()).catch(() => {});
    moments = null;
    seenHandoffIds.clear();
    cancelHandoffAnimations();
    renderPeerPresenceStrip();
    renderSurfaceSwitcher();
    if (btnDockPullCursor) btnDockPullCursor.disabled = true;
    if (btnPullCursorDesktop) btnPullCursorDesktop.disabled = true;
    visitHolder.release();
    clearRoomSession(roomId);
    token = '';
    sharedPass = '';
    e2eeKey = '';
    roomKeys = null;
    clearAiPanelSecrets();

    setStatus('ended', status);
    aclBadge.textContent = 'Closed';
    emptyState.style.display = 'flex';
    emptyTitle.textContent = title;
    emptySub.textContent = detail;
  }

  async function api(path, body = null, method = 'POST') {
    if (ended) throw new Error('This share has ended');
    const res = await fetch(`${origin}${path}`, {
      method,
      headers: {
        'content-type': 'application/json',
        authorization: `Bearer ${token}`,
      },
      body: body !== null ? JSON.stringify(body) : undefined,
      signal: AbortSignal.any([roomRequests.signal, AbortSignal.timeout(20_000)]),
    });
    if (res.status === 410) {
      enterEndedState();
      throw new Error('This share has ended');
    }
    const json = await res.json().catch(() => ({}));
    if (!res.ok) throw Object.assign(new Error(json.error || `Request failed (${res.status})`), { status: res.status });
    return json;
  }

  async function sealChannelMessage(obj, surfaceId = activeSurfaceId || '*') {
    if (!roomKeys) return JSON.stringify(obj);
    dataSeq += 1;
    const env = await encryptDataEnvelope({
      keys: roomKeys,
      roomId,
      surfaceId,
      actorId: selfPeer?.actor_id || 'peer',
      seq: dataSeq,
      plaintext: obj,
    });
    return JSON.stringify({ encrypted: true, envelope: env });
  }

  // A message on a DataChannel that is not sealed is dropped in a room with a key (null).
  async function openChannelMessage(rawData, expectedActorId) {
    const parsed = JSON.parse(rawData);
    if (!overlayWireAccepted({ keyed: Boolean(e2eeKey), sealed: Boolean(parsed.encrypted && parsed.envelope) })) return null;
    if (parsed.encrypted && parsed.envelope) {
      if (!roomKeys) throw new Error('Missing encryption key');
      const message = await decryptDataEnvelope({
        keys: roomKeys,
        roomId,
        envelope: parsed.envelope,
        asJson: true,
      });
      if (message?.type === 'control.state' && parsed.envelope.actor_id !== expectedActorId) return null;
      return message;
    }
    return parsed;
  }

  function watchingHostScreen() {
    const surface = surfaces.get(activeSurfaceId);
    return !ended && selfPeer && !selfPeer.is_host && !removedPeople.has(selfId) &&
      surface && surface.owner_actor === hostId && surface.kind !== 'camera';
  }

  function hasControlPicture() {
    const track = videoEl.srcObject?.getVideoTracks()[0];
    return track && sends(track) && !videoEl.paused && videoEl.readyState >= 2 && (
      pictures.get(track) === activeSurfaceId ||
      (!surfaces.has(pictures.get(track)) &&
        [...surfaces.values()].filter((surface) => surface.owner_actor === hostId).length === 1)
    );
  }

  function hostControlChannel() {
    const entry = peerConnections.get(hostId);
    if (roomKeys && entry && linked(entry) && entry.sframe !== null &&
        entry.pc.remoteDescription && entry.controlDc?.readyState === 'open') return entry.controlDc;
    return null;
  }

  function paintControl() {
    const visible = Boolean(watchingHostScreen());
    const state = isControlling ? 'controlling' : controlApprovalState;
    const label = {
      requestable: 'Request control', requested: 'Requested…', granted: 'Control', controlling: 'Hand back',
    }[state];
    for (const button of controlButtons) {
      button.hidden = !visible;
      button.disabled = !isControlling && (!hostControlChannel() || (state === 'granted' && !hasControlPicture()));
      button.dataset.state = state;
      button.querySelector('span').textContent = label;
      if (state === 'requested') button.title = 'Waiting for host · Click to cancel';
      else button.removeAttribute('title');
    }
    controlCuePill.hidden = !isControlling;
    const hostName = roomPeers.get(hostId)?.display_name || 'the host';
    const cueKey = isControlling ? hostName : '';
    if (controlCuePill.dataset.host !== cueKey) {
      controlCuePill.dataset.host = cueKey;
      controlCuePill.replaceChildren();
      if (isControlling) {
        const d = document.createElement('span');
        d.className = 'cue-desktop';
        d.textContent = 'Press Esc twice to stop';
        const m = document.createElement('span');
        m.className = 'cue-mobile';
        m.textContent = 'Tap Hand back to stop';
        controlCuePill.append(document.createTextNode(`Controlling ${hostName} · `), d, m);
      }
    }
  }

  function setControlling(on) {
    if (isControlling === on) return;
    if (on) cursorLeftPicture();
    isControlling = on;
    controlRun++;
    lastControlMove = lastControlEscape = -Infinity;
    document.body.classList.toggle('is-controlling', on);
    if (heldControlPointer) {
      const { pointerId } = heldControlPointer;
      heldControlPointer = null;
      if (stage.hasPointerCapture(pointerId)) stage.releasePointerCapture(pointerId);
    }
    if (!ended) updateDrawingInteractivity();
    if (on) {
      showPenBar(false);
      stage.focus({ preventScroll: true });
    } else if (document.activeElement === stage && watchingHostScreen()) {
      controlButtons[onPhone.matches ? 1 : 0].focus({ preventScroll: true });
    }
  }

  function setControlApproval(state, expiresAt = Infinity) {
    clearTimeout(controlExpiryTimer);
    controlApprovalState = state;
    controlExpiresAt = expiresAt;
    if (state !== 'granted') setControlling(false);
    if (state === 'granted' && Number.isFinite(expiresAt)) {
      controlExpiryTimer = setTimeout(
        () => setControlApproval('requestable'),
        Math.min(2_147_483_647, Math.max(0, expiresAt - Date.now())),
      );
    }
    paintControl();
  }

  // Keep down, drag, up and handback in order across asynchronous sealing.
  // A stopped run discards any input that hasn't reached the checked channel yet.
  function sendControlMessage(message, surfaceId, stillCurrent = () => true) {
    const channel = hostControlChannel();
    if (!channel) return Promise.resolve(false);
    controlSendQueue = controlSendQueue.then(async () => {
      if (channel !== hostControlChannel() || !stillCurrent()) return false;
      const wire = await sealChannelMessage(message, surfaceId);
      if (channel !== hostControlChannel() || !stillCurrent()) return false;
      sendOn(channel, wire);
      return true;
    }).catch(() => false);
    return controlSendQueue;
  }

  function sendControlEvent(kind, fields) {
    const run = controlRun;
    const surfaceId = activeSurfaceId;
    const stillCurrent = () => isControlling && run === controlRun && Date.now() < controlExpiresAt;
    if (!stillCurrent() || (kind !== 'control_mouse_up' && !hasControlPicture())) return;
    sendControlMessage({
      type: 'overlay.event',
      event: { kind, actor_id: selfPeer.actor_id, surface_id: surfaceId, ...fields },
    }, surfaceId, stillCurrent);
  }

  function handBackControl() {
    const surfaceId = activeSurfaceId;
    setControlApproval('requestable');
    return sendControlMessage({ type: 'control.handback', surface_id: surfaceId }, surfaceId);
  }

  function cancelControlRequest() {
    const surfaceId = activeSurfaceId;
    const relay = controlRequestRelay;
    const message = { type: 'control.cancel', surface_id: surfaceId };
    setControlApproval('requestable');
    const sent = sendControlMessage(message, surfaceId);
    // A late relay response can put the request back in the host's queue after the first cancel.
    if (relay?.pending) relay.result.then((delivered) => {
      if (delivered) sendControlMessage(message, surfaceId,
        () => controlRequestRelay === relay && controlApprovalState === 'requestable');
    });
    return sent;
  }

  async function toggleControl() {
    if (!watchingHostScreen()) return;
    if (isControlling) return handBackControl();
    if (!hostControlChannel()) return;
    if (controlApprovalState === 'requested') return cancelControlRequest();
    if (controlApprovalState === 'granted') {
      if (Date.now() >= controlExpiresAt) setControlApproval('requestable');
      else if (hasControlPicture()) {
        setControlling(true);
        paintControl();
      }
      return;
    }
    const surfaceId = activeSurfaceId;
    setControlApproval('requested');
    const relay = { pending: true };
    controlRequestRelay = relay;
    relay.result = api(`/rooms/${encodeURIComponent(roomId)}/control-request`, { surface_id: surfaceId })
      .then(() => true, () => false).finally(() => { relay.pending = false; });
    const sent = await sendControlMessage({ type: 'control.request', surface_id: surfaceId }, surfaceId);
    if (!sent && !(await relay.result) && controlRequestRelay === relay && controlApprovalState === 'requested') {
      setControlApproval('requestable');
      toast("Couldn't ask for control. Try again.");
    }
  }

  function applyControlAcl(data) {
    if (data.revoked || data.acl_mode !== 'control') {
      setControlApproval('requestable');
      return;
    }
    const approval = data.control_approval;
    if (watchingHostScreen() && approval?.actor_id === selfPeer.actor_id &&
        (!approval.surface_id || approval.surface_id === activeSurfaceId) && approval.revoked !== true &&
        Number.isFinite(approval.expires_at) && approval.expires_at > Date.now()) {
      setControlApproval('granted', approval.expires_at);
    } else {
      setControlApproval('requestable');
    }
  }

  async function sendScreenLayerEvent(eventType, payload) {
    if (ended || !activeSurfaceId || !token || !selfPeer) return;
    if (selfPeer.acl_mode === 'view') return;

    // The screen layer's own maker is not this person's id (its state keeps no actor), so this person names
    // itself on every item and stroke it sends. Receivers credit the sender (rekey-design.md, trust rule).
    let outPayload = payload;
    if ((eventType === 'item:put' || eventType === 'sticker:placed') && payload?.item) {
      outPayload = { ...payload, item: { ...payload.item, made_by: selfPeer.actor_id } };
    } else if (eventType === 'mark:operation' && payload?.operation) {
      outPayload = { ...payload, operation: { ...mapOpToPicture(payload.operation), made_by: selfPeer.actor_id }, coord_space: PICTURE_SPACE };
    }
    const msg = {
      channel: 'sl',
      event_type: eventType,
      payload: outPayload,
      actor_id: selfPeer.actor_id,
      surface_id: activeSurfaceId,
      ts: Date.now(),
    };

    // Only the data channels carry these events. No web request does (room-messages.md).
    const wire = await sealChannelMessage(msg);
    // A message the other side would throw away (over the room's message size) is not sent. The sender is told,
    // and the item is taken off its own board, so it does not look as if it arrived.
    if (wire.length > ROOM_MAX_WIRE_CHARS) {
      const itemId = payload?.item?.id;
      toast(itemId ? 'That picture is too big to send.' : 'That is too big to send.');
      if (itemId) withRemoteGuard(() => bridge?.removeItem(itemId));
      return;
    }
    rememberOwnSl(wire);
    for (const conn of peerConnections.values()) if (conn.controlDc) sendOn(conn.controlDc, wire);
  }

  async function sendCursorEvent(u, v, gone = false) {
    if (ended || !activeSurfaceId || !token || !selfPeer || selfPeer.acl_mode === 'view') return;
    const payload = { kind: 'cursor', u, v, surface_id: activeSurfaceId, actor_id: selfPeer.actor_id };
    // The pointer has left the shared picture: friends' screens take this cursor away.
    if (gone) payload.gone = true;
    const wire = await sealChannelMessage({ type: 'overlay.event', event: payload });
    // A cursor goes only over an open data channel. Without one it is not sent (room-messages.md).
    for (const conn of peerConnections.values()) {
      if (conn.cursorDc) sendOn(conn.cursorDc, wire);
    }
  }

  function withRemoteGuard(fn) {
    applyingRemote += 1;
    try {
      fn();
    } finally {
      applyingRemote -= 1;
    }
  }

  function applyRemoteSlEvent(msg) {
    if (!msg || msg.channel !== 'sl') return;
    if ((selfId && msg.actor_id === selfId) || removedPeople.has(msg.actor_id)) return;
    if (!bridge) {
      pendingRemote.push({ sl: msg });
      return;
    }
    const { event_type: type } = msg;
    let payload = msg.payload || {};
    if (type === 'mark:operation' && payload.operation) {
      settleInk();
      const op = payload.coord_space === PICTURE_SPACE ? mapOpFromPicture(payload.operation) : payload.operation;
      // The same stroke can arrive over the DataChannel and the relay, and again after a reconnect.
      if (op.id) {
        if (appliedOpIds.has(op.id)) return;
        appliedOpIds.add(op.id);
      }
      // A stroke is credited to the checked sender, whatever maker the message names.
      payload = { ...payload, operation: { ...op, made_by: msg.actor_id, target: markTargetOf(msg.surface_id) } };
    }
    withRemoteGuard(() => {
      if (type === 'mark:operation' && payload.operation) {
        bridge.pushOperation(payload.operation);
      } else if (type === 'mark:style' && payload.style) {
        bridge.pushStyle(payload.style);
      } else if (type === 'mark:tool' && payload.tool) {
        bridge.pushTool(payload.tool);
      } else if ((type === 'item:put' || type === 'sticker:placed') && payload.item) {
        // An item names its maker. A sender may name only itself; the room's opener may replay what its
        // people placed (trust rule: rekey-design.md). Any other claim of a different maker is dropped.
        const maker = payload.item.made_by;
        if (maker && maker !== msg.actor_id && !isOpenerPeer(msg.actor_id)) return;
        const item = { ...payload.item, made_by: maker || msg.actor_id };
        bridge.putItem(item);
      } else if (type === 'item:move' && payload.id) {
        bridge.moveItem(payload.id, payload.x, payload.y);
      } else if (type === 'item:resize' && payload.id) {
        bridge.resizeItem(payload.id, payload.width, payload.height);
      } else if (type === 'item:remove' && payload.id) {
        bridge.removeItem(payload.id);
      } else if (type === 'link:created' && payload.link) {
        bridge.linkItems(payload.link.from_id, payload.link.to_id, payload.link.label || '');
      } else if (type === 'link:deleted' && payload.id) {
        bridge.unlinkItems(payload.id);
      } else if (type === 'comment:added' && payload.item_id && payload.comment) {
        bridge.addComment(payload.item_id, payload.comment.text, payload.comment.parent_comment_id ?? null);
      } else if (type === 'layer:toggle' && payload.path) {
        bridge.toggleLayer(payload.path);
      } else if (type === 'layer:opacity' && payload.path) {
        bridge.setLayerOpacity(payload.path, payload.opacity);
      } else if (type === 'screen:patch' && payload.item_id && payload.version) {
        bridge.patchScreenItem(payload.item_id, payload.version.ops || [], msg.actor_id, payload.version.note);
      } else if (type === 'screen:revert' && payload.item_id && payload.version) {
        bridge.revertScreenItem(payload.item_id, payload.version.revertedToId || payload.version.id, msg.actor_id);
      }
    });
  }

  function applyStandardOverlayToBridge(ev) {
    if (!ev || !ev.actor_id || removedPeople.has(ev.actor_id)) return;
    if (!bridge) {
      pendingRemote.push({ ov: ev });
      return;
    }
    if (selfId && ev.actor_id === selfId && ev.kind !== 'cursor') return;
    const m = ev.mapped || ev;
    const kind = String(ev.kind || '').toLowerCase();

    settleInk();
    withRemoteGuard(() => {
      if (kind === 'cursor' || kind === 'pointer') {
        if (selfId && ev.actor_id === selfId && ev.source !== 'handoff') return;
        // A cursor on another screen than the one looked at here is not on this picture.
        if (ev.gone || (surfaces.has(ev.surface_id) && ev.surface_id !== activeSurfaceId)) {
          takeCursorAway(ev.actor_id);
          return;
        }
        const pt = pictureToWorld(m.u ?? 0.5, m.v ?? 0.5);
        bridge.pushCursor({
          actor_id: ev.actor_id,
          x: pt.x,
          y: pt.y,
          label: ev.display_name || roomPeers.get(ev.actor_id)?.display_name || ev.label || ev.actor_id,
          updated_at: Date.now(),
        });
        return;
      }

      const layerPath = `/actors/${ev.actor_id}`;
      const activeOps = (applyStandardOverlayToBridge._ops ??= new Map());
      const nextSeq = () => {
        applyStandardOverlayToBridge._seq = (applyStandardOverlayToBridge._seq || 0) + 1;
        return applyStandardOverlayToBridge._seq;
      };
      const slot = ev.item_id ? `${ev.surface_id || ''}\0${ev.actor_id}\0${ev.item_id}` : '';
      const baseOp = {
        id: ev.item_id
          ? `room:${ev.surface_id || ''}:${ev.actor_id}:${ev.item_id}:${nextSeq()}`
          : `remote:${ev.actor_id}:${Date.now()}:${nextSeq()}`,
        target: markTargetOf(ev.surface_id),
        made_by: ev.actor_id,
        layer_path: layerPath,
        created_at: new Date().toISOString(),
      };

      if (kind === 'clear') {
        const actorNeedle = `\0${ev.actor_id}\0`;
        for (const k of [...activeOps.keys()]) {
          if (k.includes(actorNeedle)) activeOps.delete(k);
        }
        const st = bridge.getState();
        const refs = marksOf(st, ev.actor_id).map((op) => op.id);
        if (refs.length > 0) {
          bridge.pushOperation({
            ...baseOp,
            tool_ref: 'tool:erase',
            body: { coordinate_sets: [], effects: { hide_refs: refs } },
          });
        }
        return;
      }

      if (kind === 'erase' && ev.item_id) {
        const targetId = activeOps.get(slot) || ev.item_id;
        activeOps.delete(slot);
        bridge.pushOperation({
          ...baseOp,
          id: `erase:${targetId}:${Date.now()}:${nextSeq()}`,
          tool_ref: 'tool:erase',
          body: { coordinate_sets: [], effects: { hide_refs: [targetId] } },
        });
        return;
      }
      if (slot) activeOps.set(slot, baseOp.id);

      let points = [];
      let toolRef = 'tool:draw';
      let closed = false;
      let text;
      if (kind === 'label' && typeof ev.text === 'string') {
        const at = pictureToWorld(m.u ?? 0.5, m.v ?? 0.5);
        points = [{ values: [at.x, at.y] }];
        text = { content: ev.text, font_size: 16 };
        toolRef = 'tool:text';
      } else if (kind === 'stroke' && Array.isArray(ev.points || m.points)) {
        const rawPts = ev.points || m.points;
        points = rawPts.map((p) => {
          const u = Array.isArray(p) ? p[0] : p.u;
          const v = Array.isArray(p) ? p[1] : p.v;
          const c = pictureToWorld(u, v);
          return { values: [c.x, c.y] };
        });
      } else if (kind === 'arrow' || kind === 'line') {
        const p1 = pictureToWorld(ev.u1 ?? m.u1 ?? 0, ev.v1 ?? m.v1 ?? 0);
        const p2 = pictureToWorld(ev.u2 ?? m.u2 ?? 0, ev.v2 ?? m.v2 ?? 0);
        points = [{ values: [p1.x, p1.y] }, { values: [p2.x, p2.y] }];
        toolRef = kind === 'arrow' ? 'tool:arrow' : 'tool:line';
      } else if (kind === 'circle') {
        const c = pictureToWorld(m.u ?? 0.5, m.v ?? 0.5);
        const r = (ev.radius_norm || 0.04) * Math.min(c.fit.renderW, c.fit.renderH) / cameraOf().zoom;
        for (let i = 0; i <= 24; i += 1) {
          const a = (i / 24) * Math.PI * 2;
          points.push({ values: [c.x + Math.cos(a) * r, c.y + Math.sin(a) * r] });
        }
        closed = true;
      } else if (kind === 'box') {
        const p1 = pictureToWorld(m.u ?? 0, m.v ?? 0);
        const p2 = pictureToWorld((m.u ?? 0) + (ev.w_norm ?? 0.1), (m.v ?? 0) + (ev.h_norm ?? 0.1));
        points = [
          { values: [p1.x, p1.y] },
          { values: [p2.x, p1.y] },
          { values: [p2.x, p2.y] },
          { values: [p1.x, p2.y] },
        ];
        closed = true;
      }

      if (text || points.length >= 2) {
        bridge.pushOperation({
          ...baseOp,
          tool_ref: toolRef,
          style_ref: 'style:ink-accent',
          body: {
            coordinate_sets: [{ id: 'path:0', closed, points, ...(text && { text }),
              ...(kind === 'arrow' && { head: { kind: 'chevron' } }) }],
            style: { stroke: ev.color || '#ff1d1d', stroke_width: ev.width || 3, glow: false },
            effects: {},
          },
        });
      }
    });
  }

  async function handleIncomingOverlay(ev) {
    if (!ev) return;
    // In a room with a key, an overlay that is not sealed is dropped: from the stream and the snapshot alike.
    if (!overlayWireAccepted({ keyed: Boolean(e2eeKey), sealed: Boolean(ev.encrypted && ev.e2ee_envelope) })) return;
    if (ev.encrypted && ev.e2ee_envelope) {
      if (!roomKeys) return;
      try {
        const decrypted = await decryptDataEnvelope({
          keys: roomKeys,
          roomId,
          envelope: ev.e2ee_envelope,
          asJson: true,
        });
        if (decrypted?.channel === 'sl') {
          applyRemoteSlEvent({ ...decrypted, actor_id: ev.actor_id });
        } else if (decrypted?.type === 'overlay.event' && decrypted.event) {
          applyStandardOverlayToBridge({ ...decrypted.event, actor_id: ev.actor_id });
        }
      } catch {}
      return;
    }
    applyStandardOverlayToBridge(ev);
  }

  // Whether the bar with your pen is there. Your pen is on from the start. On a phone its bar waits until you press Draw.
  function showPenBar(on) {
    penBarOpen = on;
    document.body.classList.toggle('mobile-draw-open', on);
    for (const button of drawButtons) {
      button.classList.toggle('is-active', on);
      button.setAttribute('aria-pressed', String(on));
    }
  }

  function inkAccess() {
    if (ended || !selfPeer || selfPeer.acl_mode === 'view') return 'none';
    return selfPeer.is_host ? 'all' : 'own';
  }

  function attachScreenLayerBridge() {
    if (bridge) return true;
    if (!window.xdiveLayerBridge) return false;
    bridge = window.xdiveLayerBridge;
    // The bridge may attach after the join: then its items carry this person's id from here on.
    bridge.setState({ target: markTargetOf(activeSurfaceId), inkAccess: inkAccess(), ...(selfPeer && { actor: selfPeer.actor_id }) });

    // Restore clean URL once screen-layer-host has consumed ?offline=1
    if (injectedOfflineFlag) {
      window.history.replaceState(null, '', cleanPathname);
    }

    bridgeUnsub = bridge.onEvent((ev) => {
      if (!ev || applyingRemote > 0 || ended) return;
      if (SYNC_BRIDGE_EVENTS.has(ev.type) && !isControlling) {
        sendScreenLayerEvent(ev.type, ev.payload || {}).catch(() => {});
      } else if (ev.type === 'mode:interactive') {
        const on = ev.payload?.interactive === true;
        if (!on || !onPhone.matches) showPenBar(on);
      }
    });

    updateDrawingInteractivity();
    syncBridgeMakers();
    settleInk();
    flushPendingRemote();
    return true;
  }

  // Lines belong to the screen they were drawn on.
  const markTargetOf = (surfaceId) => ({ address: `screen:${surfaceId || 'primary'}` });

  // The one screen this page looks at: its picture, its lines and its cursors. The cursors come back with their next move.
  function lookAt(surfaceId) {
    const isOther = surfaceId !== activeSurfaceId;
    if (isOther) {
      cursorLeftPicture();
      if (controlApprovalState === 'granted') handBackControl();
      else if (controlApprovalState === 'requested') cancelControlRequest();
    }
    activeSurfaceId = surfaceId;
    if (isOther) bridge?.setState({ target: markTargetOf(surfaceId), cursors: {} });
    renderSurfaceSwitcher();
    refreshPicture();
    settleInk();
    paintCamera();
    paintControl();
    tellWhatIsSmall().catch(() => {});
    if (aiModal && !aiModal.hidden) renderAiPanel();
  }

  // A camera that somebody turns on never takes the place of a screen that is being shown.
  const worthLookingAt = ({ surface_id: id, kind }) => (kind === 'camera' && surfaces.has(activeSurfaceId) ? null : id);

  // Following a person: this page looks at what they look at, until a screen is picked by hand here.
  function follow(actorId) {
    followed = actorId;
    const hadFocus = document.activeElement?.dataset?.peerId;
    renderPeerPresenceStrip();
    if (hadFocus) peerPresenceStrip.querySelector(`[data-peer-id="${CSS.escape(hadFocus)}"]`)?.focus();
    goWithFollowed();
  }

  // What somebody looks at is the one screen they neither hide nor show small. Older pages do not say, so nobody goes along.
  function goWithFollowed() {
    const entry = followed && peerConnections.get(followed);
    if (!entry) return;
    const big = [...surfaces.keys()].filter((id) => !entry.notWatching.has(id) && !entry.small.has(id));
    if (big.length !== 1 || big[0] === activeSurfaceId) return;
    pickedByHand = true;
    lookAt(big[0]);
    smallPictures.get(big[0])?.scrollIntoView({ block: 'nearest', inline: 'nearest' });
  }

  // Screens come and go. Who picked one by hand stays on it for as long as it is there.
  function surfacesChanged(newest = null) {
    for (const id of surfaces.keys()) seenSurfaces.add(id);
    if (pickedByHand && surfaces.has(activeSurfaceId)) lookAt(activeSurfaceId);
    else {
      pickedByHand = false;
      lookAt(newest ?? (surfaces.has(activeSurfaceId) ? activeSurfaceId : surfaces.keys().next().value ?? null));
    }
    goWithFollowed();
  }

  // With more than one screen shared, each is here small and live. The one shown big has the outline.
  const smallPictures = new Map();
  let isSideBySide = false; // all of them big, on this page only
  const IN_FULL_SIDE_BY_SIDE = 4; // with more, only the chosen one is sent in full: nobody's line carries more
  const btnSideBySide = document.getElementById('btnSideBySide');
  btnSideBySide.onclick = () => {
    isSideBySide = !isSideBySide;
    layOut();
    tellWhatIsSmall().catch(() => {});
  };
  for (const [what, told] of [[window, 'resize'], [narrow, 'change']]) what.addEventListener(told, () => layOut());
  narrow.addEventListener('change', renderPeerPresenceStrip);

  // As many columns as make the pictures biggest in this window.
  function columnsFor(count) {
    const width = (columns) => Math.min(innerWidth / columns, (innerHeight / Math.ceil(count / columns)) * (16 / 9));
    return Array.from({ length: count }, (_, i) => i + 1).reduce((best, columns) => (width(columns) > width(best) ? columns : best), 1);
  }

  // Where the big picture is: beside the small ones, or over its own place among them.
  function layOut() {
    const all = isSideBySide && surfaces.size > 1 && !narrow.matches;
    document.body.classList.toggle('side-by-side', all);
    btnSideBySide.classList.toggle('is-active', isSideBySide);
    btnSideBySide.setAttribute('aria-pressed', String(isSideBySide));
    surfaceSwitcher.style.setProperty('--columns', String(columnsFor(surfaces.size)));
    const place = all ? smallPictures.get(activeSurfaceId)?.querySelector('video').getBoundingClientRect() : null;
    for (const side of ['left', 'top', 'width', 'height']) stage.style[side] = place ? `${place[side]}px` : '';
    settleInk();
  }

  function renderSurfaceSwitcher() {
    const several = surfaces.size > 1;
    document.body.classList.toggle('several-screens', several);
    for (const [id, btn] of smallPictures) {
      if (several && surfaces.has(id)) continue;
      btn.querySelector('video').srcObject = null;
      btn.remove();
      smallPictures.delete(id);
    }
    if (!several) isSideBySide = false;
    for (const { surface_id: id, title } of several ? surfaces.values() : []) {
      const btn = smallPictures.get(id) ?? addSmallPicture(id);
      btn.querySelector('span').textContent = title;
      btn.classList.toggle('active', id === activeSurfaceId);
      btn.setAttribute('aria-pressed', String(id === activeSurfaceId));
    }
    layOut();
  }

  function addSmallPicture(id) {
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'surface-btn';
    const video = Object.assign(document.createElement('video'), { muted: true, autoplay: true, playsInline: true });
    btn.append(video, document.createElement('span'));
    btn.onclick = async () => {
      pickedByHand = true;
      if (followed) follow(null);
      lookAt(id);
      btn.scrollIntoView({ block: 'nearest', inline: 'nearest' });
      if (!videoEl.srcObject) loadFallbackFrame(id).catch(() => {});
      try {
        await api(`/rooms/${encodeURIComponent(roomId)}/switch`, { surface_id: id });
      } catch (err) {
        toast(err.message);
      }
    };
    smallPictures.set(id, btn);
    surfaceSwitcher.appendChild(btn);
    return btn;
  }

  function ensureMediaWorker() {
    if (!e2eeKey || typeof Worker === 'undefined') return null;
    if (!sframeWorker) {
      const worker = new Worker('/assets/sframe_worker.mjs', { type: 'module' });
      worker.postMessage({ type: 'configure', room_id: roomId, root_key: e2eeKey, key_id: 0 });
      // A worker that dies (the page lost the network, for example) drops every frame sent to it,
      // silently. Replace it and attach every media transform to the new one; the new worker loads
      // from the relay, so the retry keeps going until the network is back.
      worker.addEventListener('error', () => {
        if (sframeWorker === worker) sframeWorker = null;
        try { worker.terminate(); } catch {}
        if (!ended) setTimeout(reattachMediaTransforms, 800);
      });
      sframeWorker = worker;
    }
    return sframeWorker;
  }

  function reattachMediaTransforms() {
    if (ended || !ensureMediaWorker()) return;
    for (const entry of peerConnections.values()) {
      if (entry.sframe !== true) continue;
      for (const sender of entry.pc.getSenders()) {
        if (sender.track && !attachMediaTransform(sender, 'encrypt')) dropUnlockedSender(sender);
      }
      for (const receiver of entry.pc.getReceivers()) {
        if (receiver.track) attachMediaTransform(receiver, 'decrypt');
      }
    }
  }

  // False when the frame lock cannot be set on this sender or receiver. The caller then sends nothing.
  function attachMediaTransform(target, operation) {
    const worker = e2eeKey && target ? ensureMediaWorker() : null;
    if (!worker) return false;
    if (typeof RTCRtpScriptTransform !== 'undefined' && 'transform' in target) {
      try {
        target.transform = new RTCRtpScriptTransform(worker, {
          operation,
          room_id: roomId,
          root_key: e2eeKey,
          key_id: 0,
        });
        return true;
      } catch {
        return false;
      }
    }
    if (typeof target.createEncodedStreams === 'function') {
      try {
        const { readable, writable } = target.createEncodedStreams();
        worker.postMessage({ type: 'pipe', operation, readable, writable }, [readable, writable]);
        return true;
      } catch {
        return false;
      }
    }
    return false;
  }

  function dropUnlockedSender(sender) {
    const track = sender.track;
    sender.replaceTrack(null).catch(() => {});
    reportNotSent(track);
  }

  function reportNotSent(track) {
    const what = track?.kind !== 'audio' ? 'screen' : track === micTrack() ? 'voice' : 'sound';
    toast(`Your ${what} was not sent. This browser cannot lock it for the room.`);
  }

  // Our own board events, kept so that a channel which opens later, or a person who joins later, gets
  // what is already on the board. Bounded: the oldest go first. Cursors are not kept; only the newest is useful.
  const OWN_SL_LOG_BYTES = 512 * 1024;
  const ownSlLog = [];
  let ownSlBytes = 0;
  function rememberOwnSl(wire) {
    ownSlLog.push(wire);
    ownSlBytes += wire.length;
    while (ownSlBytes > OWN_SL_LOG_BYTES && ownSlLog.length > 1) ownSlBytes -= ownSlLog.shift().length;
  }
  function replayOwnSl(dc) {
    for (const wire of ownSlLog) sendOn(dc, wire);
  }
  // One message on one channel, in as many parts as it needs.
  function sendOn(dc, wire) {
    if (dc.readyState === 'open') for (const frame of splitRoomWire(wire)) dc.send(frame);
  }

  // Whether a peer is the room's opener. Our own flag, or the flag the server gave us for them.
  function isOpenerPeer(actorId) {
    return actorId === selfId ? Boolean(selfPeer?.is_host) : Boolean(roomPeers.get(actorId)?.is_host);
  }
  // The room's opener also sends what the others placed, as it stands on the board now, so someone who comes in after
  // its maker left still gets it. Nobody else may: a guest's word about who made an item is not taken.
  async function replayOthersItems(dc) {
    const { items = [], actor } = bridge?.getState() || {};
    for (const item of items) {
      // Our own are in our log already. The board files them under its own name for whoever sits here, not our id.
      if (!item.made_by || item.made_by === selfId || item.made_by === actor) continue;
      sendOn(dc, await sealChannelMessage({ channel: 'sl', event_type: 'item:put', payload: { item }, actor_id: selfPeer.actor_id, surface_id: activeSurfaceId, ts: Date.now() }));
    }
  }
  // Everybody hears which screens this page shows small, so nobody sends it those in full (JOIN-A-ROOM.md). A screen it has
  // not named is sent in full.
  async function tellWhatIsSmall(channels = [...peerConnections.values()].map((entry) => entry.controlDc)) {
    if (!roomKeys || !selfPeer || ended) return;
    const allBig = isSideBySide && !narrow.matches && surfaces.size <= IN_FULL_SIDE_BY_SIDE;
    const small = [...surfaces.keys()].filter((id) => id !== activeSurfaceId && !allBig);
    const wire = await sealChannelMessage({ type: 'not_watching', surfaces: [], small });
    for (const dc of channels) if (dc) sendOn(dc, wire);
  }

  function tellMomentsWhoIsHere(friends) {
    const others = [...roomPeers.values()].filter((peer) => peer.actor_id !== selfId);
    friends.people(others.map((peer) => ({ id: peer.actor_id, name: peer.display_name || '', key: provedKeys.get(peer.actor_id) ?? null, may: peer.acl_mode !== 'view' })), selfPeer?.acl_mode !== 'view');
  }
  async function openMoments() {
    const { openFriends } = await import('/assets/moments/show/friends.mjs');
    // Sealed one after the other, so what must arrive in order leaves in order.
    let last = Promise.resolve();
    return openFriends({
      root: document.body,
      say: toast,
      // `cursor`: what may get lost, such as where a game's ball is. Everything else goes over the sure channel.
      tell: (to, message, lane) => {
        const sealed = sealChannelMessage(message);
        last = last.then(async () => {
          const wire = await sealed;
          const conn = peerConnections.get(to);
          const dc = lane === 'cursor' && conn?.cursorDc?.readyState === 'open' ? conn.cursorDc : conn?.controlDc;
          if (dc) sendOn(dc, wire);
        }).catch(() => {});
      },
    });
  }
  async function hearMoment(from, message) {
    moments ??= openMoments();
    const friends = await moments.catch((err) => {
      moments = null;
      throw err;
    });
    if (ended) return;
    // A running game talks many times a second. Who is here was told when it was asked for.
    if (message.say !== 'game') tellMomentsWhoIsHere(friends);
    friends.hear(from, message);
  }

  // How one of our screens goes to one person: in full, small, or not at all. On that person's connection only.
  // Left alone, a browser gives every picture an equal part of the line, and the big one goes blurry. It also stops at
  // 2.5 Mbit/s, too little for a large screen. The line itself still decides how much goes out.
  const SMALL_SIDE = 320;
  const SMALL = { maxFramerate: 5, maxBitrate: 100_000 };
  const FULL = { maxFramerate: undefined, maxBitrate: 20_000_000 };
  // Faces and hands move: smooth goes before sharp, also when small.
  const CAMERA = { maxFramerate: 30, maxBitrate: 2_500_000 };
  const SMALL_CAMERA = { maxFramerate: 15, maxBitrate: 200_000 };
  const isCamera = (id) => surfaces.get(id)?.kind === 'camera';
  const SOUND = { maxFramerate: undefined, maxBitrate: 128_000 }; // music, not only a voice
  function howItIsSent(entry, id, track) {
    if (track.kind === 'audio') return { active: !entry.notWatching.has(id), ...SOUND };
    const { width = 0, height = 0 } = track.getSettings();
    const isSmall = entry.small.has(id);
    return {
      active: !entry.notWatching.has(id),
      scaleResolutionDownBy: isSmall ? Math.max(1, Math.max(width, height) / SMALL_SIDE) : 1,
      ...(isCamera(id) ? (isSmall ? SMALL_CAMERA : CAMERA) : isSmall ? SMALL : FULL),
    };
  }
  async function sendWhatIsWatched(entry) {
    entry.watchedChanged = true;
    if (entry.settingWatched) return; // the run that is busy takes this change along
    entry.settingWatched = true;
    while (entry.watchedChanged) {
      entry.watchedChanged = false;
      for (const sender of entry.pc.getSenders()) {
        const [id] = [...localStreams].find(([, stream]) => stream.getTracks().includes(sender.track)) ?? [VOICE_KEY];
        const settings = sender.getParameters();
        if (id === VOICE_KEY || !settings.encodings?.length) continue;
        const want = howItIsSent(entry, id, sender.track);
        const isSo = (e) => (e.active ?? true) === want.active && e.maxFramerate === want.maxFramerate && e.maxBitrate === want.maxBitrate
          && Math.abs((e.scaleResolutionDownBy ?? 1) - (want.scaleResolutionDownBy ?? 1)) < 0.01;
        if (settings.encodings.every(isSo)) continue;
        for (const encoding of settings.encodings) {
          Object.assign(encoding, want);
          if (!want.maxFramerate) delete encoding.maxFramerate;
        }
        if (sender.track?.kind === 'video') settings.degradationPreference = isCamera(id) ? 'maintain-framerate' : 'maintain-resolution'; // on a slow line, words stay sharp
        await sender.setParameters(settings).catch(() => {});
      }
    }
    entry.settingWatched = false;
  }

  // A Mac sends computer sound separately from the microphone. The signed SDP binds the peer
  // to this DTLS connection. One channel carries one share, with no resends or saved audio.
  const computerSound = 'xdive-computer-pcm24-v1';
  function canShareComputerSound(peer) {
    return peer?.is_host || ['draw', 'control'].includes(peer?.acl_mode);
  }

  function computerSoundAllowed(entry) {
    const peer = roomPeers.get(entry.remoteId);
    return !ended && computerSoundStream && !computerSoundStream.signal.aborted && roomKeys &&
      canSignal(entry) && peer?.session_id && canShareComputerSound(peer);
  }

  function reconcileComputerSound(entry) {
    if (!entry) return;
    if (!computerSoundAllowed(entry)) {
      entry.computerSoundOptIn = null;
      entry.stopComputerSound?.();
      return;
    }
    const dc = entry.controlDc;
    if (dc?.readyState !== 'open' || !(window.AudioContext || window.webkitAudioContext) ||
        entry.computerSoundOptIn?.dc === dc) return;
    const optIn = { dc };
    entry.computerSoundOptIn = optIn;
    sealChannelMessage({ type: computerSound }).then((wire) => {
      if (entry.computerSoundOptIn === optIn && entry.controlDc === dc && computerSoundAllowed(entry)) sendOn(dc, wire);
    }).catch(() => {
      if (entry.computerSoundOptIn === optIn) entry.computerSoundOptIn = null;
    });
  }

  function setComputerSoundStream(stream) {
    if (computerSoundStream === stream) return;
    computerSoundStream = stream;
    for (const entry of peerConnections.values()) reconcileComputerSound(entry);
  }

  function listenToComputer(entry, dc) {
    if (!computerSoundAllowed(entry)) return dc.close();
    entry.stopComputerSound?.();
    let context, track, play, next = 0;
    const stop = () => {
      if (entry.stopComputerSound !== stop) return;
      dc.onmessage = dc.onclose = null;
      entry.stopComputerSound = null;
      entry.resumeComputerSound = null;
      if (track) { dropRemoteVoice(track); track.stop(); }
      context?.close().catch(() => {});
      dc.close();
    };
    entry.stopComputerSound = stop;
    dc.binaryType = 'arraybuffer';
    dc.onclose = stop;
    dc.onmessage = ({ data }) => {
      if (entry.stopComputerSound !== stop || !entry.remoteKind || !computerSoundAllowed(entry) ||
          !(data instanceof ArrayBuffer) || data.byteLength !== 960) return;
      try {
        if (!context) {
          context = new (window.AudioContext || window.webkitAudioContext)();
          // Use the existing room player so muting a room on a phone mutes computer sound too.
          const output = context.createMediaStreamDestination();
          track = output.stream.getAudioTracks()[0];
          playRemoteVoice(track);
          entry.resumeComputerSound = () => {
            if (entry.stopComputerSound === stop && computerSoundAllowed(entry)) context.resume().catch(() => {});
          };
          play = (pcm, when) => {
            const buffer = context.createBuffer(1, 480, 24000);
            const samples = buffer.getChannelData(0);
            for (let i = 0; i < samples.length; ++i) samples[i] = pcm.getInt16(i * 2, true) / 32768;
            const source = context.createBufferSource();
            source.buffer = buffer;
            source.connect(output);
            source.start(when);
          };
        }
        if (context.state !== 'running' || next > context.currentTime + 0.12) return;
        if (next <= context.currentTime) next = context.currentTime + 0.04;
        play(new DataView(data), next);
        next += 0.02;
      } catch { stop(); }
    };
  }

  function onControlOpen(dc, entry) {
    if (entry.remoteId === hostId) paintControl();
    reconcileComputerSound(entry);
    replayOwnSl(dc);
    tellWhatIsSmall([dc]).catch(() => {});
    if (selfPeer?.is_host) replayOthersItems(dc).catch(() => {});
  }

  function wireDataChannel(dc, entry) {
    const peerId = entry.remoteId;
    if (dc.label === dataChannelCfg.control.label) {
      const open = () => {
        if (peerConnections.get(peerId) === entry) onControlOpen(dc, entry);
      };
      if (dc.readyState === 'open') open();
      else dc.addEventListener('open', open);
      dc.addEventListener('close', () => {
        if (peerId === hostId && peerConnections.get(peerId) === entry && entry.controlDc === dc) {
          setControlApproval('requestable');
        }
      });
    }
    let received = 0;
    let lastControlState = 0;
    const joiner = makeRoomJoiner((whole) => {
      const messageNumber = ++received;
      openChannelMessage(whole, peerId).then((parsed) => {
        if (peerConnections.get(peerId) !== entry) return;
        if (parsed?.type === 'control.state') {
          if (peerId !== hostId || dc !== hostControlChannel() || !watchingHostScreen() ||
              parsed.surface_id !== activeSurfaceId || messageNumber <= lastControlState) return;
          lastControlState = messageNumber;
          const expiresAt = parsed.expires_at ?? Infinity;
          if (parsed.approved === true && typeof expiresAt === 'number' && expiresAt > Date.now()) {
            setControlApproval('granted', expiresAt);
          } else setControlApproval('requestable');
          return;
        }
        // These messages never pass the server, so each page checks the sender itself. Someone who may only watch, or
        // who is not in the room, puts nothing on this screen, whatever their own page lets them send.
        // What they do not look at is theirs to say, also when they may only watch.
        if (parsed?.type === 'not_watching' && Array.isArray(parsed.surfaces)) {
          entry.notWatching = new Set(parsed.surfaces);
          entry.small = new Set(Array.isArray(parsed.small) ? parsed.small : []);
          sendWhatIsWatched(entry);
          if (peerId === followed) goWithFollowed();
          return;
        }
        if ((roomPeers.get(peerId)?.acl_mode || 'view') === 'view') return;
        if (parsed?.channel === 'sl') {
          // Who said it is the person this connection was checked for, never a name in the message.
          applyRemoteSlEvent({ ...parsed, actor_id: peerId });
        } else if (parsed?.type === 'cursor_handoff' && parsed.handoff) {
          playCursorHandoff(parsed.handoff);
        } else if (parsed?.type === 'moment') {
          return hearMoment(peerId, parsed);
        } else if (parsed?.type === 'overlay.event' && parsed.event) {
          // A person's AI may be named here; another person in the room may not.
          const named = parsed.event.actor_id;
          applyStandardOverlayToBridge({ ...parsed.event, actor_id: named && named !== selfId && !roomPeers.has(named) ? named : peerId });
        }
      }).catch(() => {});
    });
    dc.onmessage = (msg) => joiner.accept(msg.data);
  }

  // One RTCPeerConnection per remote page. For each pair of pages, the one with the lower actor id
  // is the initiator: it creates the connection and the two DataChannels, and makes the first offer.
  // The other side answers that offer and only then offers its own tracks, so the first negotiation
  // never has two offers in flight (a rollback of an offer that carries the DataChannel transport
  // cannot be completed). Later renegotiations (a screen added or stopped, a reconnect) use perfect
  // negotiation: the polite side rolls back its own offer when they collide.
  function makeEntry(remoteId, session, connId = null) {
    const pc = new RTCPeerConnection({ iceServers, iceTransportPolicy });
    const initiator = selfId < remoteId;
    // sframe stays null until a signed offer or answer names this connection's kind (agreeKind).
    const entry = {
      remoteId,
      session,
      pc,
      initiator,
      connId: connId || newConnectionId(),
      openedAt: performance.now(),
      kind: LOCAL_CONNECTION_KIND,
      remoteKind: null,
      sframe: null,
      pendingOffer: null,
      answering: false,
      pendingIce: [],
      cursorDc: null,
      controlDc: null,
      disconnectTimer: null,
      notWatching: new Set(),
      small: new Set(),
      askedLastWay: false,
      failedBefore: false,
      noWay: false,
      reached: false, // we once had a connection, this one or the one before it
    };
    const early = earlyIce.get(remoteId);
    if (early?.session === session) {
      entry.pendingIce = early.candidates;
      earlyIce.delete(remoteId);
    }
    peerConnections.set(remoteId, entry);
    if (initiator) {
      entry.cursorDc = pc.createDataChannel(dataChannelCfg.cursors.label, {
        ordered: Boolean(dataChannelCfg.cursors.ordered),
        maxRetransmits: dataChannelCfg.cursors.maxRetransmits ?? 0,
      });
      entry.controlDc = pc.createDataChannel(dataChannelCfg.control.label, { ordered: true });
      wireDataChannel(entry.cursorDc, entry);
      wireDataChannel(entry.controlDc, entry);
      // An empty lane for sound and one for a picture. When both sides then add their own at the same moment, one offer gives
      // way to the other, and browsers can do that only if both number the lanes' parts alike, which this first offer settles.
      for (const kind of ['audio', 'video']) pc.addTransceiver(kind, { direction: 'recvonly' });
    }
    pc.ondatachannel = (e) => {
      if (peerConnections.get(remoteId) !== entry) return e.channel.close();
      if (e.channel.label === computerSound) return listenToComputer(entry, e.channel);
      if (e.channel.label === dataChannelCfg.cursors.label) entry.cursorDc = e.channel;
      else if (e.channel.label === dataChannelCfg.control.label) entry.controlDc = e.channel;
      else return; // from a newer app: whoever doesn't know a channel leaves it alone
      wireDataChannel(e.channel, entry);
    };
    pc.onicecandidate = (e) => {
      if (e.candidate && canSignal(entry)) {
        api(`/rooms/${encodeURIComponent(roomId)}/ice`, { to_actor: remoteId, candidate: e.candidate }).catch(() => {});
      }
    };
    pc.onnegotiationneeded = () => {
      if (!entry.answering) negotiate(entry);
    };
    pc.ontrack = (e) => {
      if (peerConnections.get(remoteId) === entry) onRemoteTrack(e, entry);
    };
    pc.onconnectionstatechange = () => onConnectionState(entry);
    return entry;
  }

  function closeEntry(entry) {
    if (peerConnections.get(entry.remoteId) === entry) {
      peerConnections.delete(entry.remoteId);
      if (entry.remoteId === hostId && !ended) setControlApproval('requestable');
    }
    entry.stopComputerSound?.();
    clearTimeout(entry.disconnectTimer);
    clearTimeout(entry.failedTimer);
    clearTimeout(entry.goneTimer);
    clearOffer(entry);
    offerLedger.closeConnection(entry.connId);
    try { entry.cursorDc?.close(); } catch {}
    try { entry.controlDc?.close(); } catch {}
    const tracks = new Set(entry.pc.getReceivers().map((r) => r.track));
    for (const track of tracks) {
      if (track?.kind === 'audio') dropRemoteVoice(track);
    }
    const clearPicture = (video) => {
      const track = video.srcObject?.getVideoTracks()[0];
      if (track && tracks.has(track)) video.srcObject = null;
    };
    clearPicture(videoEl);
    for (const btn of smallPictures.values()) clearPicture(btn.querySelector('video'));
    try { entry.pc.close(); } catch {}
  }

  // The connection for this remote page. A page that reloaded has a new session id, and the other side
  // starts a new connection with a new connection id: the old one is closed and replaced, not renegotiated.
  function entryFor(remoteId, session, connId = null) {
    const sid = session ?? null;
    const cur = peerConnections.get(remoteId);
    if (cur && cur.session === sid && cur.pc.connectionState !== 'closed' && (!connId || cur.connId === connId)) return cur;
    if (cur) closeEntry(cur);
    return makeEntry(remoteId, sid, connId);
  }

  // The kind of a connection is fixed by the first signed offer or answer that names it. The frame
  // lock (entry.sframe) follows from it and never changes on that connection.
  function agreeKind(entry, remoteKind) {
    if (entry.remoteKind !== null && entry.remoteKind !== remoteKind) {
      throw new Error('a connection cannot change its kind');
    }
    entry.remoteKind = remoteKind;
    entry.sframe = sframeNeeded(entry.kind, remoteKind);
  }

  // Make the RTCRtpSenders of this connection match the local streams: every live track is sent,
  // and every track that was stopped is removed. Nothing is sent before there is a room key and the
  // connection's kind is agreed. A track that needs the frame lock and cannot get it is not sent.
  // Reads the connection's own senders each time: a rolled-back offer removes its transceivers, so a
  // cached list would keep a track that is no longer sent.
  function syncTracks(entry) {
    if (ended || !roomKeys || entry.sframe === null) return;
    const wanted = new Set();
    for (const stream of localStreams.values()) {
      for (const track of stream.getTracks()) wanted.add(track);
    }
    const sending = new Set();
    for (const sender of entry.pc.getSenders()) {
      if (!sender.track) continue;
      if (wanted.has(sender.track)) sending.add(sender.track);
      else {
        try { entry.pc.removeTrack(sender); } catch {}
      }
    }
    for (const stream of localStreams.values()) {
      for (const track of stream.getTracks()) {
        if (sending.has(track)) continue;
        if (entry.sframe && !ensureMediaWorker()) {
          reportNotSent(track);
          continue;
        }
        try {
          const sender = entry.pc.addTrack(track, stream);
          if (entry.sframe && !attachMediaTransform(sender, 'encrypt')) {
            entry.pc.removeTrack(sender);
            reportNotSent(track);
          }
        } catch {}
      }
    }
    sendWhatIsWatched(entry);
  }

  function syncTracksAll() {
    for (const entry of [...peerConnections.values()]) syncTracks(entry);
  }

  // A server departure stops new signaling. Finish description changes
  // already started on a live direct call, until that connection is retired.
  function linked(entry) {
    return !ended && peerConnections.get(entry.remoteId) === entry && entry.pc.connectionState !== 'closed';
  }

  function canSignal(entry) {
    return linked(entry) && present(entry.remoteId, entry.session);
  }

  function clearOffer(entry) {
    clearTimeout(entry.pendingOffer?.timer);
    entry.pendingOffer = null;
  }

  // A successful POST means only that the server received the offer. Keep the
  // outstanding change until the matching answer (or a negotiated rollback).
  async function negotiate(entry, retries = 0) {
    if (!linked(entry)) return;
    clearOffer(entry);
    const offer = entry.pendingOffer = { creating: canSignal(entry), retries };
    const current = () => entry.pendingOffer === offer && canSignal(entry);
    if (!current()) return;
    try {
      try {
        await entry.pc.setLocalDescription();
      } finally {
        offer.creating = false;
      }
      if (!current()) return;
      const { type, sdp } = entry.pc.localDescription;
      const desc = { type, sdp: nameStreams(sdp) };
      const signed = roomKeys
        ? await signSdpMessage({ keys: roomKeys, direction: 'offer', fromActor: selfId, toActor: entry.remoteId, kind: entry.kind, connId: entry.connId, sdp: desc.sdp })
        : null;
      offer.signature = signed?.sdp_sig ?? null;
      const proof = await connectionProof(myKey, roomId, offer.signature);
      if (!current()) return;
      const sent = await api(`/rooms/${encodeURIComponent(roomId)}/offer`, {
        to_actor: entry.remoteId,
        surface_id: activeSurfaceId,
        sdp: desc,
        sdp_sig: offer.signature,
        ...proof,
        conn_id: entry.connId,
        conn_kind: entry.kind,
        offer_sig: null,
        e2ee_suite: roomKeys ? E2EE_SUITE : null,
      });
      if (current() && sent.delivered !== 0) armOfferWatch(entry, 6000);
    } catch (err) {
      if (!current()) return;
      console.warn('xdive offer not sent', err?.message || err);
      armOfferWatch(entry, 1500);
    }
  }

  function armOfferWatch(entry, ms) {
    const offer = entry.pendingOffer;
    if (!offer || !canSignal(entry)) return;
    clearTimeout(offer.timer);
    if (offer.retries >= 10) return;
    offer.timer = setTimeout(() => {
      if (entry.pendingOffer !== offer || !canSignal(entry)) return;
      // While a computer slept, the others closed their side of the connection, and nothing brings that one back. It worked
      // once, is down, and a call on it gets no answer: whoever opens the pair starts a new one.
      if (entry.initiator && entry.worked && entry.pc.connectionState !== 'connected' && entry.pc.signalingState === 'have-local-offer') {
        closeEntry(entry);
        queuePeerWork(entry.remoteId, entry.session, async (current) => {
          await freshWays();
          if (!current() || peerConnections.has(entry.remoteId)) return;
          const next = entryFor(entry.remoteId, entry.session);
          next.reached = true;
          if (next.pc.connectionState !== 'connected') cannotReach(next);
        });
        return;
      }
      if (entry.pc.signalingState === 'have-local-offer' || entry.pc.signalingState === 'stable') negotiate(entry, offer.retries + 1);
    }, ms);
  }

  async function flushIce(entry) {
    while (entry.pendingIce.length) {
      await entry.pc.addIceCandidate(entry.pendingIce.shift()).catch(() => {});
    }
  }

  async function checkWhoSigned(message, current) {
    try {
      const key = await checkConnectionProof({ roomId, message, hostId, hostFingerprint });
      if (current()) provedKeys.set(message.from_actor, key);
    } catch (err) {
      if (current() && err.code === 'HOST_NOT_PROVED') {
        emptyTitle.textContent = 'This isn\'t the person your link came from';
        emptySub.textContent = 'You weren\'t connected. Ask them for a new link.';
      }
      throw err;
    }
  }

  // Checked before anything is applied: who sent it and to whom, the kind, the connection and the exact
  // SDP. An offer already answered gets the same answer again; any other old offer is refused.
  async function onRemoteOffer(data, current) {
    const remoteId = data.from_actor;
    let verified = null;
    if (roomKeys) {
      verified = await verifySdpMessage({
        keys: roomKeys,
        direction: 'offer',
        fromActor: remoteId,
        toActor: data.to_actor,
        selfActor: selfId,
        kind: data.conn_kind,
        connId: data.conn_id,
        sdp: data.sdp?.sdp,
        sdpSig: data.sdp_sig,
      });
      await checkWhoSigned(data, current);
    }
    if (!current()) return;
    // An offer from another connection of the same page session never ends a working one (a replayed
    // offer from an earlier session has no place here). See offerConnectionAction.
    const cur = peerConnections.get(remoteId);
    const action = offerConnectionAction({
      current: cur,
      sessionId: data.from_session ?? null,
      connId: data.conn_id,
      connected: cur?.pc.connectionState === 'connected',
    });
    if (action === 'refuse') return;
    if (roomKeys) {
      const verdict = offerLedger.admitOffer(data.conn_id, data.sdp_sig);
      if (verdict === 'resend') {
        const answer = offerLedger.answerFor(data.conn_id, data.sdp_sig);
        if (answer) await sendAnswer(answer);
        return;
      }
      if (verdict === 'busy') return;
    }
    const entry = entryFor(remoteId, data.from_session, data.conn_id);
    entry.answering = true;
    let answered = false;
    try {
      if (verified) agreeKind(entry, verified.kind);
      if (entry.initiator && (entry.pendingOffer?.creating || entry.pc.signalingState === 'have-local-offer')) return;
      // Invalidate a crossing local offer before any delayed proof can post it.
      clearOffer(entry);
      await entry.pc.setRemoteDescription(new RTCSessionDescription(data.sdp));
      if (!linked(entry)) return;
      await flushIce(entry);
      if (!linked(entry)) return;
      // What this side sends goes into the answer. An offer of its own right after it would cross the other side's, and after
      // that browsers can go on calling a picture muted that does arrive; Safari then never shows it.
      syncTracks(entry);
      await entry.pc.setLocalDescription();
      if (!linked(entry)) return;
      const { type, sdp } = entry.pc.localDescription;
      const desc = { type, sdp: nameStreams(sdp) };
      const signed = roomKeys
        ? await signSdpMessage({ keys: roomKeys, direction: 'answer', fromActor: selfId, toActor: remoteId, kind: entry.kind, connId: entry.connId, offerSig: data.sdp_sig, sdp: desc.sdp })
        : null;
      const body = {
        to_actor: remoteId,
        sdp: desc,
        sdp_sig: signed?.sdp_sig ?? null,
        ...(await connectionProof(myKey, roomId, signed?.sdp_sig)),
        conn_id: entry.connId,
        conn_kind: entry.kind,
        offer_sig: data.sdp_sig ?? null,
        e2ee_suite: roomKeys ? E2EE_SUITE : null,
      };
      if (!linked(entry)) return;
      // Keep the answer for a retry, even if the return stream went away.
      if (roomKeys) offerLedger.finishOffer(data.conn_id, data.sdp_sig, body);
      answered = true;
      if (current()) await sendAnswer(body);
    } finally {
      entry.answering = false;
      if (roomKeys && !answered) offerLedger.abandonOffer(data.conn_id, data.sdp_sig);
    }
    if (!linked(entry)) return;
    // A track that found no room in the answer needs its own offer. So does one whose sending direction did not survive a
    // collision (the polite side's offer was rolled back), so no screen is left silently receive-only.
    syncTracks(entry);
    if (localTrackNotNegotiated(entry)) negotiate(entry);
  }

  function localTrackNotNegotiated(entry) {
    for (const stream of localStreams.values()) {
      for (const track of stream.getTracks()) {
        const sent = entry.pc.getTransceivers().some((t) => t.sender.track === track
          && !t.stopped
          && (t.currentDirection === 'sendonly' || t.currentDirection === 'sendrecv'));
        if (!sent) return true;
      }
    }
    return false;
  }

  async function sendAnswer(body) {
    try {
      await api(`/rooms/${encodeURIComponent(roomId)}/answer`, body);
    } catch {
      // The offering side's watch sends its offer again, and the answer goes out again with it.
    }
  }

  // Only an answer to the offer this page still waits on is applied.
  async function onRemoteAnswer(data, current) {
    const remoteId = data.from_actor;
    const entry = peerConnections.get(remoteId);
    if (!entry || entry.session !== (data.from_session ?? null)) return;
    const offer = entry.pendingOffer;
    if (!offer || data.conn_id !== entry.connId || entry.pc.signalingState !== 'have-local-offer') return;
    if (roomKeys) {
      const verified = await verifySdpMessage({
        keys: roomKeys,
        direction: 'answer',
        fromActor: remoteId,
        toActor: data.to_actor,
        selfActor: selfId,
        kind: data.conn_kind,
        connId: data.conn_id,
        offerSig: data.offer_sig,
        expectOfferSig: offer.signature,
        sdp: data.sdp?.sdp,
        sdpSig: data.sdp_sig,
      });
      await checkWhoSigned(data, current);
      if (!current() || peerConnections.get(remoteId) !== entry) return;
      agreeKind(entry, verified.kind);
    }
    if (entry.pendingOffer !== offer) return;
    clearTimeout(offer.timer);
    try {
      await entry.pc.setRemoteDescription(new RTCSessionDescription(data.sdp));
    } catch (error) {
      if (entry.pendingOffer === offer) armOfferWatch(entry, 1500);
      throw error;
    }
    if (entry.pendingOffer === offer) clearOffer(entry);
    if (!linked(entry)) return;
    await flushIce(entry);
    if (!linked(entry)) return;
    giveRefusedTracksALane(entry);
    // The kind is agreed now, so this side's own tracks can go out, in an offer of their own.
    syncTracks(entry);
  }

  // A browser puts our picture on the lane the other's comes on. The Mac app takes nothing on that one, and answers so: our
  // picture then gets a lane of its own.
  function giveRefusedTracksALane(entry) {
    const offered = entry.pc.currentLocalDescription?.sdp.split(/^(?=m=)/m) ?? [];
    for (const lane of entry.pc.getTransceivers()) {
      const { track } = lane.sender;
      const stream = track && [...localStreams.values()].find((s) => s.getTracks().includes(track));
      if (!stream || lane.stopped || lane.currentDirection !== 'recvonly') continue;
      if (!offered.some((part) => part.includes(`a=mid:${lane.mid}\r\n`) && part.includes('a=sendrecv\r\n'))) continue;
      lane.sender.replaceTrack(null).catch(() => {});
      lane.direction = 'recvonly';
      const own = entry.pc.addTransceiver(track, { direction: 'sendonly', streams: [stream] });
      if (entry.sframe && !attachMediaTransform(own.sender, 'encrypt')) {
        entry.pc.removeTrack(own.sender);
        reportNotSent(track);
      }
    }
  }

  async function onRemoteIce(data) {
    const from = data.from_actor;
    if (!data.candidate) return;
    const entry = peerConnections.get(from);
    const session = data.from_session ?? null;
    const candidate = new RTCIceCandidate(data.candidate);
    if (!entry || entry.session !== session) {
      // An address can overtake the offer it belongs to. Thrown away, two people behind home routers may never find
      // each other, so it is kept for that connection. Only the newest visit counts, and there is a limit.
      if (earlyIce.get(from)?.session !== session) earlyIce.set(from, { session, candidates: [] });
      const { candidates } = earlyIce.get(from);
      if (candidates.length < 64) candidates.push(candidate);
      if (earlyIce.size > 32) earlyIce.delete(earlyIce.keys().next().value);
      return;
    }
    if (!entry.pc.remoteDescription) {
      entry.pendingIce.push(candidate);
      return;
    }
    await entry.pc.addIceCandidate(candidate).catch(() => {});
  }

  // The pass for the relay lasts ten minutes. One past half its life is replaced before the next connection is made or
  // mended, so a person who comes in late, or whose network drops, still gets through. If that fails, the old one stays.
  function freshWays() {
    if (ended) return;
    if (Date.now() >= waysGoodUntil) {
      waysGoodUntil = Date.now() + 10_000;
      const asked = api(`/rooms/${encodeURIComponent(roomId)}/ice-credentials`, null, 'GET').then((given) => {
        iceServers = given.ice_servers || iceServers;
        iceTransportPolicy = given.ice_transport_policy || 'all';
        waysGoodUntil = Date.now() + (Number(given.ttl_seconds) || 600) * 500;
      }).catch(() => {});
      askingForWays = Promise.race([asked, sleep(5000)]);
    }
    return askingForWays;
  }

  // No way through was found. Once per connection this asks for the last way in, which only a network that leaves one port
  // open needs; the server often has none to give.
  async function tryAnotherWay(entry) {
    if (!entry.askedLastWay) {
      entry.askedLastWay = true;
      const { ice_servers: more = [] } = await api(`/rooms/${encodeURIComponent(roomId)}/ice-credentials?last_way=1`, null, 'GET').catch(() => ({}));
      entry.lastWays = more;
    }
    await restartConnection(entry);
  }

  async function restartConnection(entry) {
    await freshWays();
    if (!canSignal(entry)) return;
    try {
      entry.pc.setConfiguration({ iceServers: [...iceServers, ...(entry.lastWays || [])], iceTransportPolicy });
      entry.pc.restartIce();
    } catch {}
  }

  function cannotReach(entry) {
    if (ended || entry.noWay || peerConnections.get(entry.remoteId) !== entry) return;
    entry.noWay = true;
    refreshPicture();
    if (!saidNoWay) toast(`Can't reach ${nameOfPeer(entry.remoteId)}`);
  }

  function onConnectionState(entry) {
    if (peerConnections.get(entry.remoteId) !== entry) return;
    const st = entry.pc.connectionState;
    if (!canSignal(entry) && (st === 'disconnected' || st === 'failed')) {
      forgetPerson(entry.remoteId);
      return;
    }
    // A computer that fell asleep never answers, so its connection fails only once, or not at all.
    if (entry.worked && (st === 'disconnected' || st === 'failed')) entry.goneTimer ??= setTimeout(() => cannotReach(entry), 12000);
    if (st === 'connected') {
      clearTimeout(entry.disconnectTimer);
      clearTimeout(entry.failedTimer);
      clearTimeout(entry.goneTimer);
      entry.goneTimer = null;
      entry.worked = true;
      entry.reached = true;
      entry.failedBefore = false;
      entry.noWay = false;
      entry.askedLastWay = false; // a way that worked and stopped is worth asking for again
      setStatus('live', 'Live');
      refreshPicture();
    } else if (st === 'disconnected') {
      setStatus('warn', 'Reconnecting');
      clearTimeout(entry.disconnectTimer);
      entry.disconnectTimer = setTimeout(() => {
        if (entry.pc.connectionState === 'disconnected') restartConnection(entry);
      }, 3000);
    } else if (st === 'failed') {
      setStatus('warn', 'Reconnecting');
      if (entry.failedBefore) cannotReach(entry);
      entry.failedBefore = true;
      tryAnotherWay(entry);
      // The connection closed for good if it has not come back: that person's cursor and drawings go.
      // A restart that works in time keeps them.
      clearTimeout(entry.failedTimer);
      entry.failedTimer = setTimeout(() => {
        if (entry.pc.connectionState === 'failed' && peerConnections.get(entry.remoteId) === entry) {
          dropPersonInk(entry.remoteId);
        }
      }, 10000);
    }
  }

  // The microphone track of this page, if it is open (live or muted).
  function micTrack() {
    return localStreams.get(VOICE_KEY)?.getAudioTracks()[0] || null;
  }

  // Press Voice: the first press opens the microphone (echo cancellation, noise suppression and
  // automatic level on) and turns it on; later presses mute and unmute the same track.
  async function toggleVoice() {
    if (ended || micOpening) return;
    resumeRemoteVoice();
    const mic = micTrack();
    if (mic) {
      setVoice(!mic.enabled);
      toast(mic.enabled ? 'Voice on' : 'Voice muted');
      return;
    }
    if (selfPeer?.acl_mode === 'view') {
      toast('View-only guests cannot talk in this room');
      return;
    }
    micOpening = true;
    try {
      await openMicrophone();
      setVoice(true);
      toast('Voice on');
    } catch (err) {
      setVoice(false);
      toast(micErrorText(err));
    } finally {
      micOpening = false;
    }
  }

  async function openMicrophone() {
    if (!navigator.mediaDevices || typeof navigator.mediaDevices.getUserMedia !== 'function') {
      throw Object.assign(new Error('no microphone API'), { name: 'NotSupportedError' });
    }
    await ensureRoomKeys();
    const stream = await navigator.mediaDevices.getUserMedia({
      audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true },
      video: false,
    });
    if (ended) {
      for (const t of stream.getTracks()) t.stop();
      throw Object.assign(new Error('room ended'), { name: 'AbortError' });
    }
    // The browser's own "stop sharing the microphone" ends the track: drop it like a stopped screen.
    stream.getAudioTracks()[0].addEventListener('ended', () => {
      if (localStreams.get(VOICE_KEY) !== stream) return;
      stopMicrophone();
      setVoice(false);
      toast('Microphone stopped');
    });
    localStreams.set(VOICE_KEY, stream);
    syncTracksAll();
  }

  function stopMicrophone() {
    const stream = localStreams.get(VOICE_KEY);
    if (!stream) return;
    localStreams.delete(VOICE_KEY);
    for (const t of stream.getTracks()) {
      try { t.stop(); } catch {}
    }
    syncTracksAll();
  }

  // Sets the microphone on or off, paints the button and tells the room (the Mac app's voice_state).
  function setVoice(on) {
    const mic = micTrack();
    if (mic) mic.enabled = on;
    voiceOn = Boolean(mic) && on;
    paintVoiceButtons();
    if (!ended) {
      api(`/rooms/${encodeURIComponent(roomId)}/signal`, {
        type: 'voice_state',
        payload: { presence: voiceOn ? 'speaking' : 'silent' },
      }).catch(() => {});
    }
  }

  function paintVoiceButtons() {
    for (const b of voiceButtons) {
      b.classList.toggle('is-active', voiceOn);
      b.setAttribute('aria-pressed', voiceOn ? 'true' : 'false');
    }
  }

  function micErrorText(err) {
    const name = err?.name || '';
    if (name === 'NotAllowedError' || name === 'SecurityError') return 'Microphone is blocked. Allow it for this page to talk.';
    if (name === 'NotFoundError' || name === 'OverconstrainedError') return 'No microphone found to talk with.';
    if (name === 'NotSupportedError') return "This browser can't open a microphone.";
    return 'The microphone could not start.';
  }

  // Other people's voices, one hidden audio element per remote audio track. The element is started
  // at once; if the browser refuses, the next press anywhere in the room starts it.
  function playRemoteVoice(track) {
    if (remoteVoice.has(track)) return;
    const el = document.createElement('audio');
    el.autoplay = true;
    el.setAttribute('playsinline', '');
    el.srcObject = new MediaStream([track]);
    document.body.appendChild(el);
    remoteVoice.set(track, el);
    track.addEventListener('ended', () => dropRemoteVoice(track));
    startRemoteVoice(el);
  }

  function startRemoteVoice(el) {
    const started = el.play?.();
    if (started && typeof started.catch === 'function') started.catch(() => {});
  }

  function resumeRemoteVoice() {
    for (const entry of peerConnections.values()) entry.resumeComputerSound?.();
    for (const el of remoteVoice.values()) {
      if (el.paused) startRemoteVoice(el);
    }
  }

  function dropRemoteVoice(track) {
    const el = remoteVoice.get(track);
    if (!el) return;
    remoteVoice.delete(track);
    el.srcObject = null;
    el.remove();
  }

  function onRemoteTrack(e, entry) {
    if (entry.sframe === true && !attachMediaTransform(e.receiver, 'decrypt')) {
      toast('This browser cannot open a screen or voice from someone in the room.');
      return;
    }
    if (e.track.kind === 'audio') {
      playRemoteVoice(e.track);
      return;
    }
    const named = e.streams?.[0];
    pictures.set(e.track, named?.id);
    named?.addEventListener('removetrack', noLongerSent);
    e.track.addEventListener('mute', () => arrived.delete(e.track)); // it came, and stopped: the mark is right again
    for (const what of ['ended', 'mute', 'unmute']) e.track.addEventListener(what, refreshPicture);
    noticeFirst(e.track);
    refreshPicture();
  }

  // Which picture is which screen: its stream carries the screen's id in what goes to the others (JOIN-A-ROOM.md). A browser
  // cannot give a stream an id itself, so it is written in just before the offer or answer is signed.
  function nameStreams(sdp) {
    let named = sdp;
    for (const [id, stream] of localStreams) named = named.split(stream.id).join(id);
    return named;
  }

  // Chrome can go on calling a picture muted that does arrive, always so after two offers crossed on a new connection. So the
  // picture itself decides: once one has come, the mark no longer hides it.
  const arrived = new WeakSet();
  function noticeFirst(track) {
    const look = Object.assign(document.createElement('video'), { muted: true, playsInline: true, srcObject: new MediaStream([track]) });
    look.onloadeddata = () => {
      look.srcObject = null;
      arrived.add(track);
      refreshPicture();
    };
    look.play().catch(() => {});
  }
  function noLongerSent({ track }) {
    arrived.delete(track);
    refreshPicture();
  }
  const sends = (track) => track.readyState === 'live' && (!track.muted || arrived.has(track));

  // The picture of one screen, from here or from whoever shares it. Older pages do not name theirs: when somebody sends one
  // picture and shares one screen, that is it.
  function pictureOf(surfaceId) {
    const own = localStreams.get(surfaceId);
    if (own) return own;
    let unnamed = null;
    for (const entry of peerConnections.values()) {
      const sent = entry.pc.getReceivers().map((r) => r.track).filter((t) => t?.kind === 'video' && sends(t));
      const track = sent.find((t) => pictures.get(t) === surfaceId);
      if (track) return new MediaStream([track]);
      const isTheirs = surfaces.get(surfaceId)?.owner_actor === entry.remoteId;
      if (isTheirs || !unnamed) unnamed = sent.find((t) => !surfaces.has(pictures.get(t))) ?? unnamed;
    }
    return unnamed && new MediaStream([unnamed]);
  }

  function showPicture(stream) {
    const [track] = stream.getVideoTracks();
    if (videoEl.srcObject?.getVideoTracks()[0] === track) return;
    videoEl.srcObject = stream;
    fallbackImg.style.display = 'none';
    emptyState.style.display = 'none';
    ensureVideoPlaying();
  }

  const nameOfPeer = (actorId) => roomPeers.get(actorId)?.display_name || actorId;
  // Nothing gets through to whoever shares this screen. The page keeps trying, but a picture that stands still
  // helps nobody: it says what the person can do.
  let saidNoWay = null; // the words that were there before
  function sayNoWay(actorId) {
    saidNoWay ??= [emptyTitle.textContent, emptySub.textContent];
    emptyTitle.textContent = `Can't reach ${nameOfPeer(actorId)}`;
    emptySub.textContent = peerConnections.get(actorId)?.reached
      ? 'Their computer may be asleep or offline. The picture comes back by itself.'
      : "One of your networks blocks the call. Try another one, like a phone's hotspot.";
    videoEl.srcObject = null;
    emptyState.style.display = '';
  }

  // The picture is the screen this page looks at. While that one is still on its way, the one before it stays, unless it is
  // no longer shared.
  function refreshPicture() {
    for (const [id, btn] of smallPictures) {
      const small = pictureOf(id);
      const video = btn.querySelector('video');
      if (small && video.srcObject?.getVideoTracks()[0] !== small.getVideoTracks()[0]) {
        video.srcObject = small;
        // WebKit can leave a visible preview without metadata when the two
        // streams arrive together. Reattach the same live track once.
        setTimeout(() => {
          if (ended || video.srcObject !== small || video.readyState !== 0) return;
          const [track] = small.getVideoTracks();
          if (track?.readyState !== 'live') return;
          video.srcObject = new MediaStream([track]);
          video.play().catch(() => {});
        }, 1500);
      }
    }
    const owner = surfaces.get(activeSurfaceId)?.owner_actor;
    if (peerConnections.get(owner)?.noWay) return sayNoWay(owner);
    if (saidNoWay) [emptyTitle.textContent, emptySub.textContent] = saidNoWay;
    saidNoWay = null;
    const stream = pictureOf(activeSurfaceId);
    if (stream) return showPicture(stream);
    const [now] = videoEl.srcObject?.getVideoTracks() ?? [];
    const isGone = seenSurfaces.has(pictures.get(now)) && !surfaces.has(pictures.get(now));
    if (now?.readyState === 'live' && activeSurfaceId && !isGone) return;
    videoEl.srcObject = null;
    emptyState.style.display = '';
  }

  // Someone else is in the room (or came back). Connect to a new page; for a known page, only
  // restart a connection that has failed, or that has got nowhere for a while: one opened while a house had
  // no internet found no way out, and never looks for one again by itself.
  function announcePeer(peer) {
    if (!peer || !peer.actor_id || peer.actor_id === selfId || removedPeople.has(peer.actor_id) || ended) return;
    const sid = peer.session_id ?? null;
    const initiator = selfId < peer.actor_id;
    const cur = peerConnections.get(peer.actor_id);
    if (cur && cur.session === sid && cur.pc.connectionState !== 'closed') {
      reconcileComputerSound(cur);
      const st = cur.pc.connectionState;
      const pending = cur.pendingOffer;
      if (pending) pending.retries = 0;
      if (st === 'failed' || st === 'disconnected' || (st !== 'connected' && performance.now() - cur.openedAt > 5000)) {
        restartConnection(cur).then(() => {
          if (pending && cur.pendingOffer === pending) armOfferWatch(cur, 300);
        });
      } else {
        armOfferWatch(cur, 300);
      }
      return;
    }
    // Only the initiator of a pair starts it; the other page waits for the offer.
    if (initiator) {
      queuePeerWork(peer.actor_id, sid, async (current) => {
        await freshWays();
        if (current()) entryFor(peer.actor_id, sid);
      });
    }
  }

  async function loadFallbackFrame(surfaceId) {
    if (!surfaceId || !token || ended) return;
    const res = await fetch(`${origin}/rooms/${encodeURIComponent(roomId)}/frames/${encodeURIComponent(surfaceId)}`, {
      headers: { authorization: `Bearer ${token}` },
      signal: roomRequests.signal,
    });
    if (res.status === 410) {
      enterEndedState();
      return;
    }
    if (!res.ok) return;
    let blob;
    const ct = String(res.headers.get('content-type') || '').toLowerCase();
    if (ct.includes('application/json')) {
      const json = await res.json();
      if (json.encrypted && json.envelope) {
        if (!roomKeys) return;
        const plainBytes = await decryptDataEnvelope({
          keys: roomKeys,
          roomId,
          envelope: json.envelope,
          expectedSurfaceId: surfaceId,
        });
        blob = new Blob([plainBytes], { type: json.envelope.content_type || 'image/jpeg' });
      } else {
        return;
      }
    } else {
      // In a room with a key, a picture that is not encrypted is not shown.
      if (roomKeys) return;
      blob = await res.blob();
    }
    if (lastFallbackBlobUrl) URL.revokeObjectURL(lastFallbackBlobUrl);
    lastFallbackBlobUrl = URL.createObjectURL(blob);
    fallbackImg.src = lastFallbackBlobUrl;
    fallbackImg.style.display = 'block';
    emptyState.style.display = 'none';
    setStatus('live', 'Live');
  }

  // Gate H4: Streaming SSE via fetch() + ReadableStream with Authorization: Bearer (zero ?token=)
  const ROOM_SILENT_MS = 40_000;
  window.addEventListener('online', () => sseAbort?.abort()); // the line from before the network went is dead too

  async function connectBearerEventStream(onEvent) {
    sseAbort = new AbortController();
    let silent = setTimeout(() => sseAbort?.abort(), ROOM_SILENT_MS);
    const res = await fetch(`${origin}/rooms/${encodeURIComponent(roomId)}/events`, {
      method: 'GET',
      headers: {
        accept: 'text/event-stream',
        authorization: `Bearer ${token}`,
      },
      signal: sseAbort.signal,
    }).finally(() => clearTimeout(silent));
    if (res.status === 410) {
      enterEndedState();
      return;
    }
    if (res.status === 403 || res.status === 404) {
      enterEndedState('This share is no longer available.');
      return;
    }
    if (res.status === 429) {
      enterEndedState('Ask the host for a spot, or try again once someone leaves.', {
        title: 'This room is full',
        status: 'Room full',
      });
      return;
    }
    if (!res.ok || !res.body) {
      throw new Error(`Unable to connect (${res.status})`);
    }
    const reader = res.body.getReader();
    const decoder = new TextDecoder();
    let buffer = '';
    while (!ended) {
      // The server says something every 15 seconds. A line that is silent for longer is dead, though the browser may
      // not notice for minutes, and this page would miss every offer: it is opened again.
      silent = setTimeout(() => sseAbort?.abort(), ROOM_SILENT_MS);
      const { done, value } = await reader.read().finally(() => clearTimeout(silent));
      if (done) break;
      buffer += decoder.decode(value, { stream: true });
      let idx;
      while ((idx = buffer.indexOf('\n\n')) !== -1) {
        const block = buffer.slice(0, idx);
        buffer = buffer.slice(idx + 2);
        let name = 'message';
        let dataStr = '';
        for (const line of block.split('\n')) {
          if (line.startsWith('event:')) name = line.slice(6).trim();
          else if (line.startsWith('data:')) dataStr += line.slice(5).trim();
        }
        if (dataStr) {
          try {
            await onEvent(name, JSON.parse(dataStr));
          } catch (err) {
            console.warn('xdive room event failed', name, err?.message || err);
          }
        }
      }
    }
  }

  // The pointer has left the browser, or the tab is hidden, while it was on the shared picture: the last place
  // inside goes out once as gone, so a friend's screen does not keep the cursor on the picture.
  function cursorLeftPicture() {
    if (!cursorShownInside) return;
    cursorShownInside = false;
    sendCursorEvent(cursorLastU, cursorLastV, true).catch(() => {});
  }
  document.documentElement.addEventListener('pointerleave', cursorLeftPicture);
  document.addEventListener('visibilitychange', () => { if (document.hidden) cursorLeftPicture(); });

  // Broadcast throttled pointer presence across the room (normalized to active stream)
  window.addEventListener('pointermove', (e) => {
    if (ended || isControlling || !activeSurfaceId || !selfPeer || selfPeer.acl_mode === 'view') return;
    const pos = viewportToNormalized(e.clientX, e.clientY);
    // Leaving the shared picture is sent once, before the throttle below, so it is never dropped.
    if (!pos.inside) {
      if (cursorShownInside) {
        cursorShownInside = false;
        const u = Math.min(1, Math.max(0, pos.u));
        const v = Math.min(1, Math.max(0, pos.v));
        sendCursorEvent(u, v, true).catch(() => {});
      }
      return;
    }
    cursorLastU = pos.u;
    cursorLastV = pos.v;
    const now = performance.now();
    if (now - lastCursorSentMs < 48) return;
    lastCursorSentMs = now;
    cursorShownInside = true;
    sendCursorEvent(pos.u, pos.v).catch(() => {});
  }, { passive: true });

  function controlModifiers(e) {
    return [
      e.metaKey && 'cmd', e.shiftKey && 'shift', e.altKey && 'option', e.ctrlKey && 'control',
    ].filter(Boolean);
  }

  stage.addEventListener('pointerdown', (e) => {
    if (!isControlling || heldControlPointer || !hasControlPicture()) return;
    const button = ['left', 'middle', 'right'][e.button];
    const { u, v, inside } = viewportToNormalized(e.clientX, e.clientY);
    if (!inside || !button) return;
    e.preventDefault();
    stage.focus({ preventScroll: true });
    stage.setPointerCapture(e.pointerId);
    lastControlMove = -Infinity;
    const modifiers = controlModifiers(e);
    heldControlPointer = { pointerId: e.pointerId, button, u, v, modifiers };
    sendControlEvent('control_mouse_down', { button, u, v, modifiers });
  });

  stage.addEventListener('pointermove', (e) => {
    if (!isControlling) return;
    const held = heldControlPointer;
    if (held && held.pointerId !== e.pointerId) return;
    const { u, v, inside } = viewportToNormalized(e.clientX, e.clientY);
    if (!inside && !held) return;
    const now = performance.now();
    if (now - lastControlMove < 1000 / 30) return;
    lastControlMove = now;
    const modifiers = controlModifiers(e);
    if (held) Object.assign(held, { u, v, modifiers });
    sendControlEvent(held ? 'control_mouse_drag' : 'control_mouse_move',
      { u, v, modifiers, ...(held && { button: held.button }) });
  });

  function releaseControlPointer(e) {
    const held = heldControlPointer;
    if (!held || held.pointerId !== e.pointerId) return;
    heldControlPointer = null;
    const atPointer = e.type === 'pointerup';
    const { u, v } = atPointer ? viewportToNormalized(e.clientX, e.clientY) : held;
    const modifiers = atPointer ? controlModifiers(e) : held.modifiers;
    sendControlEvent('control_mouse_up', { u, v, button: held.button, modifiers });
    if (!atPointer && stage.hasPointerCapture(held.pointerId)) stage.releasePointerCapture(held.pointerId);
  }
  for (const type of ['pointerup', 'pointercancel', 'lostpointercapture']) {
    stage.addEventListener(type, releaseControlPointer);
  }
  window.addEventListener('blur', () => {
    if (heldControlPointer) releaseControlPointer(heldControlPointer);
  });

  stage.addEventListener('contextmenu', (e) => {
    if (isControlling) e.preventDefault();
  });
  stage.addEventListener('wheel', (e) => {
    if (!isControlling) return;
    const { u, v, inside } = viewportToNormalized(e.clientX, e.clientY);
    if (!inside) return;
    e.preventDefault();
    const scale = [1, 16, stage.clientHeight][e.deltaMode] ?? 1;
    sendControlEvent('control_scroll', {
      u, v, dx: Math.round(-e.deltaX * scale), dy: Math.round(-e.deltaY * scale), modifiers: controlModifiers(e),
    });
  }, { passive: false });

  window.addEventListener('keydown', (e) => {
    if (!isControlling) return;
    if (e.key === 'Escape') {
      if (e.repeat) return;
      const now = performance.now();
      if (now - lastControlEscape <= 450) {
        e.preventDefault();
        e.stopImmediatePropagation();
        handBackControl();
        return;
      }
      lastControlEscape = now;
      if (e.target === stage) {
        e.preventDefault();
        sendControlEvent('control_key_tap', { key: 'escape' });
      }
      return;
    }
    if (e.target !== stage || e.isComposing) return;
    const modifiers = controlModifiers(e);
    const key = e.key.toLowerCase();
    if (['alt', 'control', 'meta', 'shift', 'dead', 'unidentified'].includes(key)) return;
    e.preventDefault();
    if ([...e.key].length === 1 && !e.metaKey && ((!e.ctrlKey && !e.altKey) || e.getModifierState('AltGraph'))) {
      sendControlEvent('control_text', { text: e.key });
    } else {
      const physical = e.code.match(/^(?:Key|Digit)([A-Z0-9])$/)?.[1]?.toLowerCase();
      sendControlEvent('control_key_tap', {
        key: (key === ' ' ? 'space' : key === 'delete' ? 'forwarddelete' : physical || key), modifiers,
      });
    }
  }, true);

  for (const button of controlButtons) button.onclick = () => toggleControl();

  if (btnPlayVideo) {
    btnPlayVideo.onclick = () => ensureVideoPlaying();
  }
  videoEl.addEventListener('playing', () => {
    if (btnPlayVideo) btnPlayVideo.hidden = true;
    paintControl();
  });

  // Bring your AI sheet wiring
  if (btnConnectAi) btnConnectAi.onclick = () => openAiPanel();
  if (btnDockMore) btnDockMore.onclick = () => openAiPanel();
  if (btnCloseAi) btnCloseAi.onclick = () => closeAiPanel();
  if (btnPullCursorDesktop) btnPullCursorDesktop.onclick = () => triggerPullCursor().catch(() => {});
  if (btnDockPullCursor) btnDockPullCursor.onclick = () => triggerPullCursor().catch(() => {});
  for (const b of voiceButtons) b.onclick = () => toggleVoice();
  // Any press in the room lets the browser start playing others' voices (iOS and Android need a press).
  for (const type of ['pointerdown', 'touchend', 'click', 'keydown']) {
    document.addEventListener(type, () => resumeRemoteVoice(), true);
  }
  for (const button of drawButtons) {
    button.onclick = () => {
      if (isControlling) return;
      showPenBar(!penBarOpen);
      bridge?.setInteractive(penBarOpen);
    };
  }
  if (aiModal) {
    aiModal.addEventListener('click', (e) => {
      if (e.target === aiModal) closeAiPanel();
    });
  }
  window.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && aiModal && !aiModal.hidden) closeAiPanel();
  });

  if (btnCopyAiInvite) {
    btnCopyAiInvite.onclick = () => {
      if (!roomId || !token || ended) return;
      copyText(buildAiData().invitePrompt)
        .then(() => {
          if (btnCopyAiInviteLabel) btnCopyAiInviteLabel.textContent = 'Copied';
          if (copyResetTimer) clearTimeout(copyResetTimer);
          copyResetTimer = setTimeout(() => {
            if (btnCopyAiInviteLabel) btnCopyAiInviteLabel.textContent = 'Copy AI invite';
            copyResetTimer = null;
          }, 1800);
        })
        .catch((e) => toast(e.message));
    };
  }
  if (btnToggleAiToken) {
    btnToggleAiToken.onclick = () => {
      aiTokenRevealed = !aiTokenRevealed;
      renderAiPanel();
    };
  }
  if (btnCopyAiToken) {
    btnCopyAiToken.onclick = () =>
      copyText(token).then(() => toast('Copied token')).catch((e) => toast(e.message));
  }
  if (btnCopyAiKey) {
    btnCopyAiKey.onclick = () =>
      copyText(e2eeKey).then(() => toast('Copied room key')).catch((e) => toast(e.message));
  }
  if (btnCopyAiCurl) {
    btnCopyAiCurl.onclick = () =>
      copyText(buildAiData().curlWithSecret).then(() => toast('Copied command')).catch((e) => toast(e.message));
  }
  if (btnCopyAiBridge) {
    btnCopyAiBridge.onclick = () =>
      copyText(buildAiData().bridgeJson).then(() => toast('Copied config')).catch((e) => toast(e.message));
  }

  // "Ana's screen", and the next one "Ana's screen 2". A browser's own name for it is a code, like "screen:-3:0".
  function nameOfShare(what) {
    const name = `${selfPeer.display_name || selfPeer.actor_id}'s ${{ window: 'window', browser: 'tab', camera: 'camera' }[what] ?? 'screen'}`;
    const taken = new Set([...surfaces.values()].map(({ title }) => title));
    let number = 1;
    while (taken.has(number > 1 ? `${name} ${number}` : name)) number += 1;
    return number > 1 ? `${name} ${number}` : name;
  }

  // The sound comes with a shared tab or screen where the browser can give it, as it is and not cleaned up like a voice.
  // This page plays the friends' voices, and a whole computer's sound has them in it: it is only asked for where the browser
  // can leave this page out, or everybody would hear themselves.
  function soundOfAShare() {
    const canLeaveUsOut = Boolean(navigator.mediaDevices.getSupportedConstraints?.().restrictOwnAudio);
    return {
      audio: { echoCancellation: false, noiseSuppression: false, autoGainControl: false, ...(canLeaveUsOut && { restrictOwnAudio: true }) },
      systemAudio: canLeaveUsOut ? 'include' : 'exclude',
    };
  }

  // Anyone who may share (not view-only) presses Share. The room key exists before the first
  // track is added, so the picture and the offer are encrypted and signed from the start.
  const canShareScreen = typeof navigator.mediaDevices?.getDisplayMedia === 'function'; // phones cannot: they have Camera
  btnShareSurface.onclick = async () => {
    try {
      await ensureRoomKeys();
      const stream = await navigator.mediaDevices.getDisplayMedia({
        video: { frameRate: { ideal: 60, max: 60 } },
        ...soundOfAShare(),
      });
      const track = stream.getVideoTracks()[0];
      const [sound] = stream.getAudioTracks();
      if (sound) sound.contentHint = 'music';
      const what = track.getSettings().displaySurface;
      const { title } = await share(stream, what === 'window' ? 'window' : 'display', what);
      toast(`Sharing ${title}${sound ? '' : ', without sound'}`);
    } catch (err) {
      if (err.name !== 'NotAllowedError') toast(err.message); // closing the browser's picker needs no answer
    }
  };

  // A screen, a window, a tab or a camera: one way for all, so pointing, drawing and following work on each.
  async function share(stream, kind, what) {
    const [track] = stream.getVideoTracks();
    const settings = track.getSettings();
    const surfaceId = `surf-${Math.random().toString(16).slice(2, 8)}`;
    const pub = await api(`/rooms/${encodeURIComponent(roomId)}/surfaces`, {
      surface_id: surfaceId,
      kind,
      title: nameOfShare(what),
      width: settings.width || 1920,
      height: settings.height || 1080,
      fps: settings.frameRate || 30,
      acl_mode: 'draw',
    }).catch((err) => {
      for (const each of stream.getTracks()) each.stop(); // nobody gets it, so nothing goes on being taken
      throw err;
    });
    localStreams.set(surfaceId, stream);
    track.addEventListener('ended', () => {
      stopLocalSurface(surfaceId);
    });
    surfaces.set(pub.surface.surface_id, pub.surface);
    surfacesChanged(worthLookingAt(pub.surface));
    // After the caller's own message: a track that could not be sent says so, and that must be the one left on screen.
    setTimeout(() => {
      syncTracksAll();
    });
    return pub.surface;
  }

  // The camera. A phone starts with the one at the back, to show what is in front of the person; a computer has one.
  const cameraButtons = [document.getElementById('btnDockCamera'), document.getElementById('btnCameraDesktop')];
  const btnFlipCamera = document.getElementById('btnFlipCamera');
  const isHandheld = matchMedia('(pointer: coarse)').matches;
  const myCamera = () => [...localStreams.keys()].find(isCamera);
  let cameraFacing = isHandheld ? 'environment' : 'user';
  let cameraIsOpening = false;
  for (const button of cameraButtons) button.onclick = () => useCamera(async () => (myCamera() ? stopLocalSurface(myCamera()) : share(await openCamera(), 'camera', 'camera')));
  btnFlipCamera.onclick = () => useCamera(turnCameraAround);

  async function useCamera(act) {
    if (cameraIsOpening) return;
    cameraIsOpening = true;
    try {
      await ensureRoomKeys();
      await act();
    } catch (err) {
      toast(cameraErrorText(err));
    } finally {
      cameraIsOpening = false;
      paintCamera();
    }
  }

  async function openCamera() {
    if (typeof navigator.mediaDevices?.getUserMedia !== 'function') throw Object.assign(new Error('no camera API'), { name: 'NotSupportedError' });
    const stream = await navigator.mediaDevices.getUserMedia({ audio: false, video: { facingMode: { ideal: cameraFacing }, width: { ideal: 1280 }, height: { ideal: 720 }, frameRate: { ideal: 30 } } });
    if (ended) {
      for (const track of stream.getTracks()) track.stop();
      throw new Error('This share has ended');
    }
    return stream;
  }

  // The other camera takes the place of this one: the same view for everybody, with its lines. A phone opens one at a time.
  async function turnCameraAround() {
    const id = myCamera();
    const stream = localStreams.get(id);
    if (!stream) return;
    const [before] = stream.getVideoTracks();
    before.stop();
    cameraFacing = cameraFacing === 'user' ? 'environment' : 'user';
    let after;
    try {
      [after] = (await openCamera()).getVideoTracks();
    } catch (err) {
      await stopLocalSurface(id);
      throw err;
    }
    if (localStreams.get(id) !== stream) return after.stop(); // turned off meanwhile
    stream.removeTrack(before);
    stream.addTrack(after);
    after.addEventListener('ended', () => stopLocalSurface(id));
    for (const { pc } of peerConnections.values()) {
      for (const sender of pc.getSenders()) if (sender.track === before) await sender.replaceTrack(after).catch(() => {});
    }
    syncTracksAll();
    refreshPicture();
  }

  function paintCamera() {
    const isOn = Boolean(myCamera());
    for (const button of cameraButtons) {
      button.classList.toggle('is-active', isOn);
      button.setAttribute('aria-pressed', String(isOn));
    }
    btnFlipCamera.hidden = !(isOn && isHandheld && activeSurfaceId === myCamera());
  }

  function cameraErrorText(err) {
    if (err?.name === 'NotAllowedError' || err?.name === 'SecurityError') return 'Camera is blocked. Allow it for this page to show it.';
    if (err?.name === 'NotFoundError' || err?.name === 'OverconstrainedError') return 'No camera found.';
    if (err?.name === 'NotSupportedError') return "This browser can't open a camera.";
    if (err?.name === 'NotReadableError') return 'Another app is using the camera.';
    return err?.message || 'The camera could not start.';
  }

  async function copyInvite(aclMode) {
    const rawName = prompt('Participant name:', 'guest');
    if (rawName === null) return;
    const peerName = rawName.trim() || 'guest';
    // The room key must exist before the invite leaves, so this page can sign and encrypt for the guest.
    await ensureRoomKeys();
    const slug = peerName.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 24) || 'guest';
    const actorId = `${slug}-${Math.random().toString(36).slice(2, 8)}`;
    const inv = await api(`/rooms/${encodeURIComponent(roomId)}/invite`, {
      actor_id: actorId,
      display_name: peerName,
      acl_mode: aclMode,
    });
    if (!inv.join_url) throw new Error(inv.guidance || 'Invite links need a public relay');
    const url = `${inv.join_url}&k=${encodeURIComponent(e2eeKey)}`;
    await copyText(url);
    toast(`Copied invite for ${peerName}`);
  }
  btnCopyDrawLink.onclick = () => copyInvite('draw').catch((e) => toast(e.message));
  btnCopyViewLink.onclick = () => copyInvite('view').catch((e) => toast(e.message));
  btnStopShare.onclick = async () => {
    try {
      await api(`/rooms/${encodeURIComponent(roomId)}`, null, 'DELETE');
      enterEndedState('You stopped sharing.');
    } catch (e) {
      toast(e.message);
    }
  };

  // The screen-layer bundle loads after this script; until it attaches, incoming strokes wait here.
  function waitForBridge() {
    return new Promise((resolve) => {
      const deadline = Date.now() + 20000;
      const tick = () => {
        if (attachScreenLayerBridge() || Date.now() > deadline) {
          resolve();
          return;
        }
        setTimeout(tick, 40);
      };
      tick();
    });
  }

  // Creates the room key on first need (sharing or inviting). The key then stays for this tab.
  async function ensureRoomKeys() {
    if (roomKeys) return roomKeys;
    if (!e2eeKey) e2eeKey = generateE2eeRootKey();
    roomKeys = await deriveRoomKeys(e2eeKey, roomId);
    writeRoomSession(roomId, token, e2eeKey, hostFingerprint, sharedPass);
    if (securityBadge) securityBadge.textContent = 'End-to-end encrypted';
    return roomKeys;
  }

  function removeRemoteSurface(surfaceId) {
    surfaces.delete(surfaceId);
    if (localStreams.has(surfaceId)) stopLocalTracks(surfaceId);
    surfacesChanged();
  }

  function stopLocalTracks(surfaceId) {
    const stream = localStreams.get(surfaceId);
    if (!stream) return;
    localStreams.delete(surfaceId);
    for (const t of stream.getTracks()) {
      try { t.stop(); } catch {}
    }
    syncTracksAll();
  }

  // This side's share ended (the browser's Stop sharing, or a remote removal): remove its tracks
  // from every connection, then tell the room so every page drops the screen.
  async function stopLocalSurface(surfaceId) {
    if (!localStreams.has(surfaceId)) return;
    stopLocalTracks(surfaceId);
    surfaces.delete(surfaceId);
    surfacesChanged();
    try {
      await api(`/rooms/${encodeURIComponent(roomId)}/surfaces/${encodeURIComponent(surfaceId)}`, null, 'DELETE');
    } catch {}
  }

  function present(id, session) {
    const peer = roomPeers.get(id);
    return !ended && peer && peer.stream_state !== 'gone' && (peer.session_id ?? null) === session;
  }

  // Both an announcement and a snapshot update the same roster. A stale row
  // cannot remove a current visit. Never compare the opaque ids numerically.
  // A clock adjustment and a delayed announcement look identical. Only a
  // fresh read can settle which visit the server still has. Keep its signals
  // in order without holding up departures or anybody else's messages.
  const visitChecks = new Map();
  function confirmVisit(id, session, previous) {
    if (visitChecks.get(id)?.session === session) return;
    const check = { session };
    visitChecks.set(id, check);
    check.done = api(`/rooms/${encodeURIComponent(roomId)}/snapshot`, null, 'GET').then(({ snapshot }) => {
      const known = roomPeers.get(id);
      if (ended || visitChecks.get(id) !== check || (known && known.session_id !== previous) || !snapshot?.peers) return;
      const live = snapshot.peers.find(p => p.actor_id === id);
      if (!live) {
        if (known) personLeft(known);
      } else if (acceptRoomPeer(live, true)) {
        renderPeerPresenceStrip();
        announcePeer(live);
      }
    }).catch(() => {}).finally(() => {
      if (visitChecks.get(id) === check) visitChecks.delete(id);
    });
  }

  function acceptRoomPeer(peer, confirmed = false) {
    const id = peer?.actor_id;
    if (!id || removedPeople.has(id)) return false;
    const previous = roomPeers.get(id);
    const session = peer.session_id ?? null;
    if (previous?.session_id && previous.session_id !== session) {
      if (!session) return false;
      // Legacy visits without a time still work. Once we have a timestamp,
      // ties and missing times need the same confirmation as a clock jump.
      if (!confirmed && id !== selfId && previous.joined_at != null &&
          (peer.joined_at == null || peer.joined_at <= previous.joined_at)) {
        confirmVisit(id, session, previous.session_id);
        return false;
      }
      peerWork.delete(id);
      earlyIce.delete(id);
      provedKeys.delete(id);
    }
    const entry = peerConnections.get(id);
    if (entry && entry.session !== session) closeEntry(entry);
    if (confirmed || session !== previous?.session_id) visitChecks.delete(id);
    if (previous && previous.session_id === session && previous.joined_at != null &&
        (peer.joined_at == null || peer.joined_at < previous.joined_at)) {
      peer = { ...peer, joined_at: previous.joined_at };
    }
    roomPeers.set(id, peer);
    return true;
  }

  // Everything the room knows right now: people, screens, and the drawings already on them.
  // Used on join and after every reconnect, so a page catches up without anyone doing anything.
  function applySnapshot(snap) {
    if (!snap || ended) return;
    const here = new Set((snap.peers || []).map(p => p?.actor_id));
    for (const [id, peer] of roomPeers) {
      if (id !== selfId && !here.has(id)) personLeft(peer);
    }
    const me = snap.peers?.find(p => p.actor_id === selfId);
    if (me) acceptRoomPeer(me);
    const accepted = (snap.peers || []).filter(p => p.actor_id !== selfId && acceptRoomPeer(p));
    const meInSnap = selfId ? roomPeers.get(selfId) : null;
    if (meInSnap) {
      selfPeer = meInSnap;
      applySelfAcl(meInSnap.acl_mode);
      if (meInSnap.acl_mode !== 'control' && controlApprovalState === 'granted') {
        setControlApproval('requestable');
      }
    }
    renderPeerPresenceStrip();
    surfaces.clear();
    for (const s of snap.surfaces || []) surfaces.set(s.surface_id, s);
    surfacesChanged(!surfaces.has(activeSurfaceId) && surfaces.has(snap.active_surface_id) ? snap.active_surface_id : null);
    for (const layers of Object.values(snap.layers || {})) {
      for (const layer of layers || []) {
        for (const item of layer.items || []) {
          handleIncomingOverlay({ ...item, actor_id: item.actor_id || layer.actor_id });
        }
      }
    }
    for (const peer of accepted) announcePeer(peer);
    refreshPicture();
  }

  // Someone closed the room. If the two of us are still connected, only their line to the server is gone: the call
  // goes on until our own connection ends too.
  function personLeft({ actor_id: actorId, session_id: session }) {
    if (visitChecks.get(actorId)?.session === session) visitChecks.delete(actorId);
    const peer = roomPeers.get(actorId);
    if (!peer || (peer.session_id ?? null) !== (session ?? null)) return;
    earlyIce.delete(actorId);
    const entry = peerConnections.get(actorId);
    if (entry?.pc.connectionState === 'connected') {
      // Invalidate waiting messages but keep the next exchange behind any
      // description already being applied on this same connection.
      const queue = peerWork.get(actorId);
      if (queue) queue.generation++;
      // Direct media can outlive the server stream. Only a new announcement
      // restores signaling, never a local change to the tracks.
      roomPeers.set(actorId, { ...peer, stream_state: 'gone' });
      reconcileComputerSound(entry);
      clearTimeout(entry.pendingOffer?.timer);
    }
    else forgetPerson(actorId);
  }

  function forgetPerson(actorId) {
    roomPeers.delete(actorId);
    peerWork.delete(actorId);
    earlyIce.delete(actorId);
    const entry = peerConnections.get(actorId);
    if (entry) closeEntry(entry);
    if (actorId === followed) followed = null;
    dropPersonInk(actorId);
    refreshPicture();
    renderPeerPresenceStrip();
  }

  // A removed person: their connection is closed, their picture, voice, cursor and drawings go, and
  // nothing they send is taken again.
  function dropRemovedPerson(actorId) {
    removedPeople.add(actorId);
    visitChecks.delete(actorId);
    forgetPerson(actorId);
  }

  const marksOf = (state, actorId) => (state.operations || []).filter((op) => op.madeBy === actorId);

  function takeCursorAway(actorId) {
    const cursors = { ...(bridge.getState().cursors || {}) };
    delete cursors[actorId];
    bridge.setState({ cursors });
  }

  // Cursor, drawings, and the stickers and items they placed on the board.
  function dropPersonInk(actorId) {
    if (!bridge) return;
    const st = bridge.getState();
    const marks = marksOf(st, actorId);
    const items = itemsMadeBy(st.items, actorId);
    withRemoteGuard(() => {
      for (const item of items) bridge.removeItem(item.id);
      takeCursorAway(actorId);
      for (const address of new Set(marks.map((op) => op.target.address))) {
        const refs = marks.filter((op) => op.target.address === address).map((op) => op.id);
        bridge.pushOperation({
          id: `removed:${actorId}:${address}:${Date.now()}`,
          target: { address },
          made_by: actorId,
          layer_path: `/actors/${actorId}`,
          created_at: new Date().toISOString(),
          tool_ref: 'tool:erase',
          body: { coordinate_sets: [], effects: { hide_refs: refs } },
        });
      }
    });
  }

  // Offers, answers and ICE from one visit run in arrival order. An ACL or presence event
  // is handled directly by the stream, even if this work is waiting on the relay or WebRTC.
  function queuePeerWork(actorId, session, run) {
    const check = visitChecks.get(actorId);
    if (check && check.session === session) {
      check.done.then(() => { if (present(actorId, session)) queuePeerWork(actorId, session, run); });
      return;
    }
    if (!present(actorId, session)) return;
    const queue = peerWork.get(actorId) ?? { tail: Promise.resolve(), generation: 0 };
    const generation = queue.generation;
    peerWork.set(actorId, queue);
    const current = () => peerWork.get(actorId) === queue && queue.generation === generation && present(actorId, session);
    const job = queue.tail.then(async () => {
      if (current()) await run(current);
    }).catch((err) => {
      if (current()) console.warn('xdive signal refused', err?.code || err?.message);
    });
    queue.tail = job;
    job.then(() => {
      if (peerWork.get(actorId) === queue && queue.tail === job) peerWork.delete(actorId);
    });
  }

  // At the start, and again when the host changes what this person may do (live or via snapshot after a break).
  function applySelfAcl(aclMode) {
    if (!selfPeer || !aclMode) return;
    if (selfPeer.acl_mode !== aclMode) {
      selfPeer = { ...selfPeer, acl_mode: aclMode };
    }
    if (selfPeer.actor_id) roomPeers.set(selfPeer.actor_id, selfPeer);
    showWhatIMayDo();
  }

  function updateDrawingInteractivity() {
    const mayDraw = !isControlling && selfPeer?.acl_mode !== 'view';
    bridge?.setInteractive(mayDraw);
    for (const button of drawButtons) button.disabled = !mayDraw;
  }

  function showWhatIMayDo() {
    const mayDraw = selfPeer.acl_mode !== 'view';
    bridge?.setState({ actor: selfPeer.actor_id, inkAccess: inkAccess() });
    updateDrawingInteractivity();
    for (const button of [btnDockPullCursor, btnPullCursorDesktop]) if (button) button.disabled = !mayDraw;
    btnShareSurface.style.display = mayDraw && canShareScreen ? '' : 'none';
    for (const button of cameraButtons) button.disabled = !mayDraw;
    aclBadge.textContent = `${selfPeer.display_name || selfPeer.actor_id} · ${selfPeer.acl_mode}`;
  }

  async function handleRoomEvent(eventName, data) {
    if (ended) return;
    if (eventName === 'room.revoked') {
      enterEndedState();
      return;
    }
    if (eventName === 'room.snapshot') {
      // The join response sets our session. Only the live stream can confirm it for sound.
      const verified = audioVisit && data?.peers?.some((peer) => peer?.actor_id === selfId && peer.session_id === audioVisit);
      if (!verified) setComputerSoundStream(null);
      applySnapshot(data);
      if (verified && !ended) setComputerSoundStream(sseAbort);
      if (!ended) setStatus('live', 'Live');
      return;
    }
    if (eventName === 'surface.published') {
      const { surface } = data;
      surfaces.set(surface.surface_id, surface);
      surfacesChanged(worthLookingAt(surface));
    } else if (eventName === 'surface.removed') {
      removeRemoteSurface(data.surface_id);
    } else if (eventName === 'peer.joined') {
      if (acceptRoomPeer(data?.peer)) {
        refreshPicture();
        renderPeerPresenceStrip();
        announcePeer(data.peer);
      }
    } else if (eventName === 'peer.left') {
      if (data?.actor_id && data.actor_id !== selfId) personLeft(data);
    } else if (eventName === 'acl.updated') {
      if (data?.actor_id) {
        if (data.actor_id === selfPeer?.actor_id) applyControlAcl(data);
        if (data.revoked) {
          dropRemovedPerson(data.actor_id);
          if (data.actor_id === selfId) paintControl();
        } else if (roomPeers.has(data.actor_id) && data.acl_mode) {
          roomPeers.set(data.actor_id, { ...roomPeers.get(data.actor_id), acl_mode: data.acl_mode });
          reconcileComputerSound(peerConnections.get(data.actor_id));
          if (data.actor_id === selfId && selfPeer) applySelfAcl(data.acl_mode);
        }
        renderPeerPresenceStrip();
      }
    } else if (eventName === 'cursor_handoff') {
      playCursorHandoff(data);
    } else if (eventName === 'webrtc.offer') {
      queuePeerWork(data.from_actor, data.from_session ?? null, async (current) => {
        await freshWays();
        if (current()) await onRemoteOffer(data, current);
      });
    } else if (eventName === 'webrtc.answer') {
      queuePeerWork(data.from_actor, data.from_session ?? null, (current) => onRemoteAnswer(data, current));
    } else if (eventName === 'webrtc.ice') {
      queuePeerWork(data.from_actor, data.from_session ?? null, () => onRemoteIce(data));
    } else if (eventName === 'overlay.event') {
      await handleIncomingOverlay(data);
    } else if (eventName === 'frame.updated') {
      if (data.surface_id === activeSurfaceId && !videoEl.srcObject) {
        await loadFallbackFrame(data.surface_id);
      }
    }
  }

  // Keeps the room's event stream open. A dropped network or a restart on the relay reconnects
  // with a short back-off; the new stream starts with a snapshot that brings the page up to date.
  async function runRoomEvents() {
    let wait = 250;
    while (!ended) {
      try {
        await connectBearerEventStream(handleRoomEvent);
      } catch {
        // Network lost or relay restarting: reconnect below.
      } finally {
        setComputerSoundStream(null);
      }
      if (ended) return;
      await sleep(wait);
      wait = Math.min(wait * 2, 4000);
    }
  }

  async function boot() {
    waitForBridge();
    if (!roomId || !token) {
      emptyTitle.textContent = 'Open an invite link to join';
      emptySub.textContent = 'Ask the host for a live share link.';
      setStatus('warn', 'Waiting');
      aclBadge.textContent = 'No link';
      return;
    }

    // If this tab inherited a shared-link visitor pass from sessionStorage (reload or Duplicate Tab),
    // claim exclusive ownership for this tab. If another living tab already holds it, start a fresh visit.
    const initialClaims = parseTokenClaims(token);
    if (!isSharedToken(token) && initialClaims?.via_actor && sharedPass) {
      const mine = await visitHolder.claim(roomId, tokenActorId(token));
      if (!mine) {
        token = sharedPass;
      }
    }

    selfId = tokenActorId(token);
    if (e2eeKey) {
      await ensureRoomKeys();
    } else if (securityBadge) {
      securityBadge.textContent = 'Encrypted in transit';
    }
    writeRoomSession(roomId, token, e2eeKey, hostFingerprint, sharedPass);
    myKey = await myKeyFor(hostFingerprint || `room:${roomId}`).catch(() => null);

    const joiningViaShared = isSharedToken(token);

    const visitId = joiningViaShared ? newVisitId() : null;
    const joinBody = joiningViaShared ? { visitor_pass: true, visit_id: visitId } : {};
    if (joiningViaShared && myKey) {
      const jti = String(parseTokenClaims(token)?.jti || '');
      try {
        joinBody.person_key = myKey.publicKey;
        joinBody.person_sig = await signAsPerson(myKey, 'join', [roomId, jti]);
      } catch {}
    }

    // Only the server's own no ends this. A network that is away for a moment, or a server that restarts, is asked again.
    let joined = null;
    for (let wait = 250; !joined; wait = Math.min(wait * 2, 4000)) {
      try {
        joined = await api(`/rooms/${encodeURIComponent(roomId)}/join`, joinBody);
        if (!joined.peer) throw new Error('the answer broke off');
      } catch (err) {
        joined = null;
        if (ended || (err.status && err.status < 500)) throw err;
        await sleep(wait);
        if (ended) return;
      }
    }
    if (joined.token) {
      token = joined.token;
      writeRoomSession(roomId, token, e2eeKey, hostFingerprint, sharedPass);
      await visitHolder.claim(roomId, joined.peer.actor_id);
    }
    selfPeer = joined.peer;
    audioVisit = joined.peer.session_id ?? null;
    selfId = selfPeer.actor_id || selfId;
    document.body.dataset.actorId = selfId;
    if (ended) return;
    hostId = joined.snapshot.host_actor;
    dataChannelCfg = joined.snapshot.transport?.data_channels || dataChannelCfg;
    iceServers = joined.snapshot.transport?.ice_servers || [];

    showWhatIMayDo();
    const isHost = Boolean(selfPeer.is_host || mode === 'host');
    if (btnVoiceDesktop) btnVoiceDesktop.style.display = '';
    document.getElementById('btnCameraDesktop').style.display = '';
    if (isHost) {
      btnCopyDrawLink.style.display = '';
      btnCopyViewLink.style.display = '';
      btnStopShare.style.display = '';
    }

    acceptRoomPeer(selfPeer);
    applySnapshot(joined.snapshot);
    // Join sets our session, even for an existing actor. Opening the stream then gets a
    // snapshot for that session and tells the other side to resend any offer sent since join.
    runRoomEvents();
    if (activeSurfaceId && !videoEl.srcObject) {
      loadFallbackFrame(activeSurfaceId).catch(() => {});
    }
    if (aiModal && !aiModal.hidden) renderAiPanel();
  }

  boot().catch((err) => {
    if (!ended) {
      if (err?.status === 429) {
        enterEndedState('Ask the host for a spot, or try again once someone leaves.', {
          title: 'This room is full',
          status: 'Room full',
        });
        return;
      }
      setStatus('ended', 'Unavailable');
      aclBadge.textContent = 'Closed';
      emptyTitle.textContent = err.message || 'Unable to join this share';
    }
  });
}

initViewer();
