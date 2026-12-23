// tools/share-live-screens-and-surfaces/show/viewer.js
//
// Thin, zero-knowledge, cross-device transport bridge connecting the canonical
// `screen-layer-host` (addressed-marks, infinite layers, 52 board items, stickers,
// A2UI surfaces, cursors) to an xdive Live Share room.
// - Reads `#t` (capability token) and `#k` (256-bit E2EE root key) from location.hash
//   on tick 0 and IMMEDIATELY strips the fragment via `history.replaceState` (Gate H4).
// - Sends `#t` exclusively in `Authorization: Bearer` headers over `fetch()` and
//   `fetch()` ReadableStream SSE (NEVER in `?token=` query parameters).
// - Verifies SDP DTLS fingerprint MAC (`k_sdp_mac`) before `setRemoteDescription()` (Gate H5).
// - Attaches RFC 9605 SFrame transform (`sframe_worker.mjs`) via `RTCRtpScriptTransform`
//   (with legacy `createEncodedStreams()` fallback) and AES-256-GCM (`k_data`) on
//   DataChannels, encrypted fallback frames, and relayed `screen-layer-host` events.
// - Syncs `screen-layer-host` events bidirectionally over encrypted DataChannels +
//   `POST /rooms/:id/draw` + `GET /rooms/:id/events` SSE + `POST /rooms/:id/input`.
// - Stops immediately on `room.revoked` / HTTP `410 Gone` and shows "This share has ended" (Gate H7).

import {
  E2EE_SUITE,
  deriveRoomKeys,
  decryptDataEnvelope,
  encryptDataEnvelope,
  generateE2eeRootKey,
  parseJoinFragment,
  signSdpOfferOrAnswer,
  verifySdpOfferOrAnswer,
} from '/assets/e2ee_crypto.mjs';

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
    mode: frag.mode,
  };
}

function initViewer() {
  if (typeof document === 'undefined' || !document.getElementById('stage')) return;

  const secrets = extractRoomAndFragmentSecrets(window.location, window.history);
  const roomId = secrets.roomId;
  const cleanPathname = window.location.pathname;
  let token = secrets.token;
  let e2eeKey = secrets.e2eeKey;
  const mode = secrets.mode;
  const origin = window.location.origin;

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
  const btnDockDraw = document.getElementById('btnDockDraw');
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
  let sseAbort = null;
  let ended = false;
  let surfaces = new Map();
  let activeSurfaceId = null;
  let iceServers = [];
  let iceTransportPolicy = 'all';
  let dataChannelCfg = {
    cursors: { label: 'xdive-cursors', ordered: false, maxRetransmits: 0 },
    control: { label: 'xdive-control', ordered: true },
  };
  let lastCursorSentMs = 0;
  let dataSeq = 0;
  let lastFallbackBlobUrl = null;
  let aiTokenRevealed = false;
  let copyResetTimer = null;
  let voiceActive = false;
  let mobileDrawOpen = false;
  let activeHandoffAnimations = [];
  const seenHandoffIds = new Set();
  const roomPeers = new Map();

  const peerConnections = new Map();
  const localStreams = new Map();

  function peerInitials(peer) {
    const raw = String(peer?.display_name || peer?.actor_id || '?').trim();
    return raw.slice(0, 1).toUpperCase();
  }

  function peerToneClass(peer) {
    if (selfPeer && peer.actor_id === selfPeer.actor_id) return 'is-accent';
    let h = 0;
    const s = String(peer?.actor_id || '');
    for (let i = 0; i < s.length; i += 1) h = (h * 31 + s.charCodeAt(i)) >>> 0;
    return h % 3 === 0 ? 'is-ink' : h % 3 === 1 ? 'is-accent' : '';
  }

  function renderPeerPresenceStrip() {
    if (!peerPresenceStrip) return;
    peerPresenceStrip.innerHTML = '';
    const list = [...roomPeers.values()];
    if (list.length === 0) {
      peerPresenceStrip.setAttribute('aria-label', 'No active peers');
      return;
    }
    const maxVisible = 3;
    const visible = list.slice(0, maxVisible);
    for (const peer of visible) {
      const av = document.createElement('span');
      av.className = `peer-avatar ${peerToneClass(peer)}`.trim();
      av.textContent = peerInitials(peer);
      const label = peer.display_name || peer.actor_id;
      const role = peer.actor_kind || 'participant';
      av.title = `${label} (${role})`;
      av.setAttribute('aria-label', `${label}, ${role}`);
      av.dataset.peerId = peer.actor_id;
      peerPresenceStrip.appendChild(av);
    }
    const overflow = list.length - maxVisible;
    if (overflow > 0) {
      const more = document.createElement('span');
      more.className = 'peer-avatar is-overflow';
      more.textContent = `+${overflow}`;
      more.title = `${overflow} more in room`;
      more.setAttribute('aria-label', `${overflow} more active peers`);
      peerPresenceStrip.appendChild(more);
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

    const label = String(event.label || event.peer_id || event.actor_id || 'Cursor').slice(0, 18);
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
          try { conn.controlDc.send(wire); } catch {}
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
    const rect = stage.getBoundingClientRect();
    const { w: sw, h: sh } = currentStreamDims();
    const fit = computeContainedRect(rect.width, rect.height, sw, sh);
    const rawU = (vx - fit.offsetX) / fit.renderW;
    const rawV = (vy - fit.offsetY) / fit.renderH;
    return {
      u: Math.max(0, Math.min(1, rawU)),
      v: Math.max(0, Math.min(1, rawV)),
      inside: rawU >= 0 && rawU <= 1 && rawV >= 0 && rawV <= 1,
    };
  }

  function normalizedToViewport(u, v) {
    const rect = stage.getBoundingClientRect();
    const { w: sw, h: sh } = currentStreamDims();
    const fit = computeContainedRect(rect.width, rect.height, sw, sh);
    return { x: fit.offsetX + u * fit.renderW, y: fit.offsetY + v * fit.renderH, fit };
  }

  function enterEndedState(detail = 'The host stopped sharing or revoked this link.') {
    if (ended) return;
    ended = true;
    if (bridgeUnsub) {
      try { bridgeUnsub(); } catch {}
      bridgeUnsub = null;
    }
    if (bridge) {
      try { bridge.setInteractive(false); } catch {}
    }
    if (sseAbort) {
      try { sseAbort.abort(); } catch {}
      sseAbort = null;
    }
    for (const conn of peerConnections.values()) {
      try { conn.cursorDc?.close(); } catch {}
      try { conn.controlDc?.close(); } catch {}
      try { conn.pc.close(); } catch {}
    }
    peerConnections.clear();
    for (const stream of localStreams.values()) {
      for (const t of stream.getTracks()) {
        try { t.stop(); } catch {}
      }
    }
    localStreams.clear();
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
    seenHandoffIds.clear();
    cancelHandoffAnimations();
    renderPeerPresenceStrip();
    if (surfaceSwitcher) {
      surfaceSwitcher.innerHTML = '';
      surfaceSwitcher.dataset.single = 'true';
    }
    if (btnDockPullCursor) btnDockPullCursor.disabled = true;
    if (btnPullCursorDesktop) btnPullCursorDesktop.disabled = true;
    token = '';
    e2eeKey = '';
    roomKeys = null;
    clearAiPanelSecrets();

    setStatus('ended', 'Ended');
    aclBadge.textContent = 'Closed';
    emptyState.style.display = 'flex';
    emptyTitle.textContent = 'This share has ended';
    emptySub.textContent = detail;
  }

  async function api(path, body = null, method = 'POST') {
    const res = await fetch(`${origin}${path}`, {
      method,
      headers: {
        'content-type': 'application/json',
        authorization: `Bearer ${token}`,
      },
      body: body !== null ? JSON.stringify(body) : undefined,
    });
    if (res.status === 410) {
      enterEndedState();
      throw new Error('This share has ended');
    }
    const json = await res.json();
    if (!res.ok) throw new Error(json.error || `Request failed (${res.status})`);
    return json;
  }

  async function sealChannelMessage(obj) {
    if (!roomKeys) return JSON.stringify(obj);
    dataSeq += 1;
    const env = await encryptDataEnvelope({
      keys: roomKeys,
      roomId,
      surfaceId: activeSurfaceId || '*',
      actorId: selfPeer?.actor_id || 'peer',
      seq: dataSeq,
      plaintext: obj,
    });
    return JSON.stringify({ encrypted: true, envelope: env });
  }

  async function openChannelMessage(rawData) {
    const parsed = JSON.parse(rawData);
    if (parsed.encrypted && parsed.envelope) {
      if (!roomKeys) throw new Error('Missing encryption key');
      return decryptDataEnvelope({
        keys: roomKeys,
        roomId,
        envelope: parsed.envelope,
        asJson: true,
      });
    }
    return parsed;
  }

  async function sendScreenLayerEvent(eventType, payload) {
    if (ended || !activeSurfaceId || !token || !selfPeer) return;
    if (selfPeer.acl_mode === 'view') return;

    const msg = {
      channel: 'sl',
      event_type: eventType,
      payload,
      actor_id: selfPeer.actor_id,
      surface_id: activeSurfaceId,
      ts: Date.now(),
    };

    const wire = await sealChannelMessage(msg);
    let sentViaDirect = false;
    for (const conn of peerConnections.values()) {
      const dc = conn.controlDc;
      if (dc && dc.readyState === 'open') {
        dc.send(wire);
        sentViaDirect = true;
      }
    }

    if (roomKeys) {
      dataSeq += 1;
      const env = await encryptDataEnvelope({
        keys: roomKeys,
        roomId,
        surfaceId: activeSurfaceId,
        actorId: selfPeer.actor_id,
        seq: dataSeq,
        plaintext: msg,
      });
      api(`/rooms/${encodeURIComponent(roomId)}/draw`, {
        surface_id: activeSurfaceId,
        kind: 'sl_event',
        e2ee_envelope: env,
      }).catch((err) => {
        if (!sentViaDirect) toast(err.message);
      });
    } else if (!sentViaDirect && eventType === 'mark:operation' && payload?.operation) {
      const op = payload.operation;
      const hideRefs = op?.body?.effects?.hide_refs;
      if (Array.isArray(hideRefs) && hideRefs.length > 0) {
        api(`/rooms/${encodeURIComponent(roomId)}/draw`, {
          surface_id: activeSurfaceId,
          kind: 'erase',
          item_id: String(hideRefs[0]),
        }).catch(() => {});
      }
    }
  }

  async function sendCursorEvent(u, v) {
    if (ended || !activeSurfaceId || !token || !selfPeer || selfPeer.acl_mode === 'view') return;
    const payload = { kind: 'cursor', u, v, surface_id: activeSurfaceId, actor_id: selfPeer.actor_id };
    let sentViaDirect = false;
    const wire = await sealChannelMessage({ type: 'overlay.event', event: payload });
    for (const conn of peerConnections.values()) {
      if (conn.cursorDc && conn.cursorDc.readyState === 'open') {
        conn.cursorDc.send(wire);
        sentViaDirect = true;
      }
    }
    if (!sentViaDirect) {
      api(`/rooms/${encodeURIComponent(roomId)}/draw`, payload).catch(() => {});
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
    if (!bridge || !msg || msg.channel !== 'sl') return;
    if (selfPeer && msg.actor_id === selfPeer.actor_id) return;
    const { event_type: type, payload = {} } = msg;
    withRemoteGuard(() => {
      if (type === 'mark:operation' && payload.operation) {
        bridge.pushOperation(payload.operation);
      } else if (type === 'mark:style' && payload.style) {
        bridge.pushStyle(payload.style);
      } else if (type === 'mark:tool' && payload.tool) {
        bridge.pushTool(payload.tool);
      } else if ((type === 'item:put' || type === 'sticker:placed') && payload.item) {
        bridge.putItem(payload.item);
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
    if (!bridge || !ev || !ev.actor_id) return;
    if (selfPeer && ev.actor_id === selfPeer.actor_id && ev.kind !== 'cursor') return;
    const m = ev.mapped || ev;
    const kind = String(ev.kind || '').toLowerCase();

    withRemoteGuard(() => {
      if (kind === 'cursor' || kind === 'pointer') {
        if (selfPeer && ev.actor_id === selfPeer.actor_id && ev.source !== 'handoff') return;
        const pt = normalizedToViewport(m.u ?? 0.5, m.v ?? 0.5);
        bridge.pushCursor({
          actor_id: ev.actor_id,
          x: pt.x,
          y: pt.y,
          label: ev.label || ev.actor_id,
          updated_at: Date.now(),
        });
        return;
      }

      const layerPath = `/actors/${ev.actor_id}`;
      const currentTarget = bridge.getState()?.target || { address: 'screen:primary' };
      const baseOp = {
        id: ev.item_id || `remote:${ev.actor_id}:${Date.now()}`,
        target: currentTarget,
        made_by: ev.actor_id,
        layer_path: layerPath,
        created_at: new Date().toISOString(),
      };

      if (kind === 'clear') {
        const st = bridge.getState();
        const refs = (st.operations || [])
          .filter((op) => op.made_by === ev.actor_id)
          .map((op) => op.id);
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
        bridge.pushOperation({
          ...baseOp,
          id: `erase:${ev.item_id}:${Date.now()}`,
          tool_ref: 'tool:erase',
          body: { coordinate_sets: [], effects: { hide_refs: [ev.item_id] } },
        });
        return;
      }

      let points = [];
      let toolRef = 'tool:draw';
      let closed = false;
      if (kind === 'stroke' && Array.isArray(ev.points || m.points)) {
        const rawPts = ev.points || m.points;
        points = rawPts.map((p) => {
          const u = Array.isArray(p) ? p[0] : p.u;
          const v = Array.isArray(p) ? p[1] : p.v;
          const c = normalizedToViewport(u, v);
          return { values: [c.x, c.y] };
        });
      } else if (kind === 'arrow' || kind === 'line') {
        const p1 = normalizedToViewport(ev.u1 ?? m.u1 ?? 0, ev.v1 ?? m.v1 ?? 0);
        const p2 = normalizedToViewport(ev.u2 ?? m.u2 ?? 0, ev.v2 ?? m.v2 ?? 0);
        points = [{ values: [p1.x, p1.y] }, { values: [p2.x, p2.y] }];
        toolRef = kind === 'arrow' ? 'tool:arrow' : 'tool:line';
      } else if (kind === 'circle') {
        const c = normalizedToViewport(m.u ?? 0.5, m.v ?? 0.5);
        const r = (ev.radius_norm || 0.04) * Math.min(c.fit.renderW, c.fit.renderH);
        for (let i = 0; i <= 24; i += 1) {
          const a = (i / 24) * Math.PI * 2;
          points.push({ values: [c.x + Math.cos(a) * r, c.y + Math.sin(a) * r] });
        }
        closed = true;
      } else if (kind === 'box') {
        const p1 = normalizedToViewport(m.u ?? 0, m.v ?? 0);
        const p2 = normalizedToViewport((m.u ?? 0) + (ev.w_norm ?? 0.1), (m.v ?? 0) + (ev.h_norm ?? 0.1));
        points = [
          { values: [p1.x, p1.y] },
          { values: [p2.x, p1.y] },
          { values: [p2.x, p2.y] },
          { values: [p1.x, p2.y] },
        ];
        closed = true;
      }

      if (points.length >= 2) {
        bridge.pushOperation({
          ...baseOp,
          tool_ref: toolRef,
          style_ref: 'style:ink-accent',
          body: {
            coordinate_sets: [{ id: 'path:0', closed, points }],
            style: { stroke: ev.color || '#ff1d1d', stroke_width: ev.width || 3, glow: false },
            effects: {},
          },
        });
      }
    });
  }

  async function handleIncomingOverlay(ev) {
    if (!ev) return;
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
          applyRemoteSlEvent(decrypted);
        } else if (decrypted?.type === 'overlay.event' && decrypted.event) {
          applyStandardOverlayToBridge({ ...decrypted.event, actor_id: ev.actor_id });
        }
      } catch {}
      return;
    }
    applyStandardOverlayToBridge(ev);
  }

  function attachScreenLayerBridge() {
    if (!window.xdiveLayerBridge || bridge) return false;
    bridge = window.xdiveLayerBridge;

    // Restore clean URL once screen-layer-host has consumed ?offline=1
    if (injectedOfflineFlag) {
      window.history.replaceState(null, '', cleanPathname);
    }

    bridgeUnsub = bridge.onEvent((ev) => {
      if (!ev || applyingRemote > 0 || ended) return;
      if (SYNC_BRIDGE_EVENTS.has(ev.type)) {
        sendScreenLayerEvent(ev.type, ev.payload || {}).catch(() => {});
      } else if (ev.type === 'screen:action' && selfPeer?.acl_mode === 'control') {
        api(`/rooms/${encodeURIComponent(roomId)}/input`, {
          surface_id: activeSurfaceId,
          kind: 'action',
          payload: ev.payload || {},
        }).catch(() => {});
      } else if (ev.type === 'toolbar:done') {
        toast('Overlay paused');
      }
    });

    if (selfPeer) {
      bridge.setInteractive(selfPeer.acl_mode !== 'view');
    } else {
      bridge.setInteractive(true);
    }
    return true;
  }

  function renderSurfaceSwitcher() {
    surfaceSwitcher.innerHTML = '';
    const hasMultiple = surfaces.size > 1;
    surfaceSwitcher.dataset.single = hasMultiple ? 'false' : 'true';
    if (!hasMultiple) return;
    for (const s of surfaces.values()) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = 'surface-btn' + (s.surface_id === activeSurfaceId ? ' active' : '');
      btn.textContent = s.title;
      btn.onclick = async () => {
        activeSurfaceId = s.surface_id;
        renderSurfaceSwitcher();
        if (aiModal && !aiModal.hidden) renderAiPanel();
        if (localStreams.has(s.surface_id)) {
          videoEl.srcObject = localStreams.get(s.surface_id);
          fallbackImg.style.display = 'none';
          emptyState.style.display = 'none';
          ensureVideoPlaying();
        } else if (!videoEl.srcObject) {
          loadFallbackFrame(s.surface_id).catch(() => {});
        }
        try {
          await api(`/rooms/${encodeURIComponent(roomId)}/switch`, { surface_id: s.surface_id });
        } catch (err) {
          toast(err.message);
        }
      };
      surfaceSwitcher.appendChild(btn);
    }
  }

  function ensureMediaWorker() {
    if (!e2eeKey || typeof Worker === 'undefined') return null;
    if (!sframeWorker) {
      sframeWorker = new Worker('/assets/sframe_worker.mjs', { type: 'module' });
      sframeWorker.postMessage({ type: 'configure', room_id: roomId, root_key: e2eeKey, key_id: 0 });
    }
    return sframeWorker;
  }

  function attachMediaTransform(target, operation) {
    if (!e2eeKey || !target) return;
    const worker = ensureMediaWorker();
    if (!worker) return;
    if (typeof RTCRtpScriptTransform !== 'undefined' && 'transform' in target) {
      target.transform = new RTCRtpScriptTransform(worker, {
        operation,
        room_id: roomId,
        root_key: e2eeKey,
        key_id: 0,
      });
      return;
    }
    if (typeof target.createEncodedStreams === 'function') {
      try {
        const { readable, writable } = target.createEncodedStreams();
        worker.postMessage({ type: 'pipe', operation, readable, writable }, [readable, writable]);
        return;
      } catch {
        // Honest status fallback below
      }
    }
    if (securityBadge) securityBadge.textContent = 'Encrypted frames only';
  }

  function wireDataChannel(dc, peerId) {
    dc.onmessage = async (msg) => {
      try {
        const parsed = await openChannelMessage(msg.data);
        if (parsed?.channel === 'sl') {
          applyRemoteSlEvent(parsed);
        } else if (parsed?.type === 'cursor_handoff' && parsed.handoff) {
          playCursorHandoff(parsed.handoff);
        } else if (parsed?.type === 'overlay.event' && parsed.event) {
          applyStandardOverlayToBridge({ ...parsed.event, actor_id: parsed.event.actor_id || peerId });
        }
      } catch {}
    };
  }

  function createPeerConnection(remoteActorId, isOfferer) {
    const pc = new RTCPeerConnection({ iceServers, iceTransportPolicy });
    const entry = { pc, cursorDc: null, controlDc: null, restartedOnce: false };
    peerConnections.set(remoteActorId, entry);

    pc.onicecandidate = (e) => {
      if (e.candidate) {
        api(`/rooms/${encodeURIComponent(roomId)}/ice`, {
          to_actor: remoteActorId,
          candidate: e.candidate,
        }).catch(() => {});
      }
    };

    pc.onconnectionstatechange = () => {
      if (ended) return;
      if (pc.connectionState === 'connected') {
        setStatus('live', 'Live');
      } else if (pc.connectionState === 'disconnected') {
        setStatus('warn', 'Reconnecting');
        if (activeSurfaceId && !videoEl.srcObject) {
          loadFallbackFrame(activeSurfaceId).catch(() => {});
        }
      } else if (pc.connectionState === 'failed') {
        setStatus('warn', 'Fallback');
        if (activeSurfaceId) {
          loadFallbackFrame(activeSurfaceId).catch(() => {});
        }
        if (isOfferer && !entry.restartedOnce && typeof pc.restartIce === 'function') {
          entry.restartedOnce = true;
          try { pc.restartIce(); } catch {}
        }
      }
    };

    pc.ontrack = (e) => {
      if (e.receiver) attachMediaTransform(e.receiver, 'decrypt');
      const stream = (e.streams && e.streams[0]) || (e.track ? new MediaStream([e.track]) : null);
      if (stream) {
        videoEl.srcObject = stream;
        fallbackImg.style.display = 'none';
        emptyState.style.display = 'none';
        ensureVideoPlaying();
      }
    };

    pc.ondatachannel = (e) => {
      if (e.channel.label === dataChannelCfg.cursors.label) entry.cursorDc = e.channel;
      else entry.controlDc = e.channel;
      wireDataChannel(e.channel, remoteActorId);
    };

    if (isOfferer) {
      entry.cursorDc = pc.createDataChannel(dataChannelCfg.cursors.label, {
        ordered: Boolean(dataChannelCfg.cursors.ordered),
        maxRetransmits: dataChannelCfg.cursors.maxRetransmits ?? 0,
      });
      entry.controlDc = pc.createDataChannel(dataChannelCfg.control.label, {
        ordered: true,
      });
      wireDataChannel(entry.cursorDc, remoteActorId);
      wireDataChannel(entry.controlDc, remoteActorId);
      for (const stream of localStreams.values()) {
        for (const track of stream.getTracks()) {
          const sender = pc.addTrack(track, stream);
          attachMediaTransform(sender, 'encrypt');
        }
      }
    }
    return entry;
  }

  async function callPeer(remoteActorId) {
    const entry = createPeerConnection(remoteActorId, true);
    const offer = await entry.pc.createOffer();
    await entry.pc.setLocalDescription(offer);
    const mac = roomKeys
      ? (await signSdpOfferOrAnswer({ keys: roomKeys, roomId, fromActor: selfPeer.actor_id, sdp: offer })).sdp_mac
      : null;
    await api(`/rooms/${encodeURIComponent(roomId)}/offer`, {
      to_actor: remoteActorId,
      surface_id: activeSurfaceId,
      sdp: offer,
      sdp_mac: mac,
      e2ee_suite: roomKeys ? E2EE_SUITE : null,
    });
  }

  async function loadFallbackFrame(surfaceId) {
    if (!surfaceId || !token || ended) return;
    const res = await fetch(`${origin}/rooms/${encodeURIComponent(roomId)}/frames/${encodeURIComponent(surfaceId)}`, {
      headers: { authorization: `Bearer ${token}` },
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
  async function connectBearerEventStream(onEvent) {
    sseAbort = new AbortController();
    const res = await fetch(`${origin}/rooms/${encodeURIComponent(roomId)}/events`, {
      method: 'GET',
      headers: {
        accept: 'text/event-stream',
        authorization: `Bearer ${token}`,
      },
      signal: sseAbort.signal,
    });
    if (res.status === 410) {
      enterEndedState();
      return;
    }
    if (!res.ok || !res.body) {
      throw new Error(`Unable to connect (${res.status})`);
    }
    const reader = res.body.getReader();
    const decoder = new TextDecoder();
    let buffer = '';
    while (!ended) {
      const { done, value } = await reader.read();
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
          } catch {}
        }
      }
    }
  }

  // Broadcast throttled pointer presence across the room (normalized to active stream)
  window.addEventListener('pointermove', (e) => {
    if (ended || !activeSurfaceId || !selfPeer || selfPeer.acl_mode === 'view') return;
    const now = performance.now();
    if (now - lastCursorSentMs < 48) return;
    lastCursorSentMs = now;
    const pos = viewportToNormalized(e.clientX, e.clientY);
    if (pos.inside) {
      sendCursorEvent(pos.u, pos.v).catch(() => {});
    }
  }, { passive: true });

  if (btnPlayVideo) {
    btnPlayVideo.onclick = () => ensureVideoPlaying();
  }
  videoEl.addEventListener('playing', () => {
    if (btnPlayVideo) btnPlayVideo.hidden = true;
  });

  // Bring your AI sheet wiring
  if (btnConnectAi) btnConnectAi.onclick = () => openAiPanel();
  if (btnDockMore) btnDockMore.onclick = () => openAiPanel();
  if (btnCloseAi) btnCloseAi.onclick = () => closeAiPanel();
  if (btnPullCursorDesktop) btnPullCursorDesktop.onclick = () => triggerPullCursor().catch(() => {});
  if (btnDockPullCursor) btnDockPullCursor.onclick = () => triggerPullCursor().catch(() => {});
  if (btnDockVoice) {
    btnDockVoice.onclick = () => {
      voiceActive = !voiceActive;
      btnDockVoice.classList.toggle('is-active', voiceActive);
      btnDockVoice.setAttribute('aria-pressed', voiceActive ? 'true' : 'false');
      toast(voiceActive ? 'Voice steer active' : 'Voice muted');
    };
  }
  if (btnDockDraw) {
    btnDockDraw.onclick = () => {
      mobileDrawOpen = !mobileDrawOpen;
      document.body.classList.toggle('mobile-draw-open', mobileDrawOpen);
      btnDockDraw.classList.toggle('is-active', mobileDrawOpen);
      btnDockDraw.setAttribute('aria-pressed', mobileDrawOpen ? 'true' : 'false');
      if (bridge && selfPeer?.acl_mode !== 'view') {
        bridge.setInteractive(mobileDrawOpen);
      }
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

  btnShareSurface.onclick = async () => {
    try {
      if (!navigator.mediaDevices || typeof navigator.mediaDevices.getDisplayMedia !== 'function') {
        throw new Error('Screen sharing is not supported in this browser');
      }
      const stream = await navigator.mediaDevices.getDisplayMedia({
        video: { frameRate: { ideal: 60, max: 60 } },
        audio: false,
      });
      const track = stream.getVideoTracks()[0];
      const settings = track.getSettings();
      const surfaceId = `surf-${Math.random().toString(16).slice(2, 8)}`;
      localStreams.set(surfaceId, stream);
      const pub = await api(`/rooms/${encodeURIComponent(roomId)}/surfaces`, {
        surface_id: surfaceId,
        kind: settings.displaySurface === 'window' ? 'window' : 'display',
        title: track.label || `Shared Screen ${surfaces.size + 1}`,
        width: settings.width || 1920,
        height: settings.height || 1080,
        fps: settings.frameRate || 30,
        acl_mode: 'draw',
      });
      surfaces.set(pub.surface.surface_id, pub.surface);
      activeSurfaceId = pub.surface.surface_id;
      videoEl.srcObject = stream;
      emptyState.style.display = 'none';
      ensureVideoPlaying();
      renderSurfaceSwitcher();
      if (aiModal && !aiModal.hidden) renderAiPanel();
      for (const [peerId] of peerConnections.entries()) {
        await callPeer(peerId);
      }
      toast(`Sharing ${pub.surface.title}`);
    } catch (err) {
      toast(err.message);
    }
  };

  async function copyInvite(aclMode) {
    const rawName = prompt('Participant name:', 'guest');
    if (rawName === null) return;
    const peerName = rawName.trim() || 'guest';
    const inv = await api(`/rooms/${encodeURIComponent(roomId)}/invite`, {
      actor_id: peerName,
      acl_mode: aclMode,
    });
    const shareKey = e2eeKey || generateE2eeRootKey();
    e2eeKey = shareKey;
    const url = inv.join_url.includes('#')
      ? `${inv.join_url}&k=${encodeURIComponent(shareKey)}`
      : `${inv.join_url}#t=${encodeURIComponent(inv.token)}&k=${encodeURIComponent(shareKey)}`;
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

  async function boot() {
    if (!attachScreenLayerBridge()) {
      await new Promise((resolve) => {
        if (document.readyState === 'complete') return resolve();
        document.addEventListener('DOMContentLoaded', resolve, { once: true });
        setTimeout(resolve, 120);
      });
      attachScreenLayerBridge();
    }

    if (!roomId || !token) {
      emptyTitle.textContent = 'Open an invite link to join';
      emptySub.textContent = 'Ask the host for a live share link.';
      setStatus('warn', 'Waiting');
      aclBadge.textContent = 'No link';
      return;
    }

    if (e2eeKey) {
      roomKeys = await deriveRoomKeys(e2eeKey, roomId);
      if (securityBadge) securityBadge.textContent = 'End-to-end encrypted';
    } else if (securityBadge) {
      securityBadge.textContent = 'Encrypted in transit';
    }

    const joined = await api(`/rooms/${encodeURIComponent(roomId)}/join`, {});
    selfPeer = joined.peer;
    dataChannelCfg = joined.snapshot.transport?.data_channels || dataChannelCfg;
    roomPeers.clear();
    for (const p of joined.snapshot.peers || []) {
      if (p && p.actor_id) roomPeers.set(p.actor_id, p);
    }
    if (selfPeer?.actor_id) roomPeers.set(selfPeer.actor_id, selfPeer);
    renderPeerPresenceStrip();

    if (bridge) {
      bridge.setState({ actor: selfPeer.actor_id });
      const canInteract = selfPeer.acl_mode !== 'view';
      bridge.setInteractive(canInteract);
      if (btnDockDraw) btnDockDraw.disabled = !canInteract;
      if (btnDockPullCursor) btnDockPullCursor.disabled = !canInteract;
      if (btnPullCursorDesktop) btnPullCursorDesktop.disabled = !canInteract;
    }

    try {
      const creds = await api(`/rooms/${encodeURIComponent(roomId)}/ice-credentials`, null, 'GET');
      iceServers = creds.ice_servers || joined.snapshot.transport?.ice_servers || [];
      iceTransportPolicy = creds.ice_transport_policy || 'all';
    } catch {
      iceServers = joined.snapshot.transport?.ice_servers || [];
      iceTransportPolicy = 'all';
    }

    setStatus('live', 'Live');
    aclBadge.textContent = `${selfPeer.actor_id} · ${selfPeer.acl_mode}`;
    if (selfPeer.is_host || mode === 'host') {
      btnShareSurface.style.display = '';
      btnCopyDrawLink.style.display = '';
      btnCopyViewLink.style.display = '';
      btnStopShare.style.display = '';
    }

    for (const s of joined.snapshot.surfaces || []) surfaces.set(s.surface_id, s);
    activeSurfaceId = joined.snapshot.active_surface_id || surfaces.keys().next().value || null;
    renderSurfaceSwitcher();
    if (aiModal && !aiModal.hidden) renderAiPanel();

    if (activeSurfaceId && !videoEl.srcObject) {
      loadFallbackFrame(activeSurfaceId).catch(() => {});
    }

    await connectBearerEventStream(async (eventName, data) => {
      if (eventName === 'room.revoked') {
        enterEndedState();
        return;
      }
      if (eventName === 'surface.published') {
        const { surface } = data;
        surfaces.set(surface.surface_id, surface);
        if (!activeSurfaceId) activeSurfaceId = surface.surface_id;
        renderSurfaceSwitcher();
        if (aiModal && !aiModal.hidden) renderAiPanel();
      } else if (eventName === 'surface.removed') {
        surfaces.delete(data.surface_id);
        renderSurfaceSwitcher();
        if (aiModal && !aiModal.hidden) renderAiPanel();
      } else if (eventName === 'room.snapshot') {
        if (Array.isArray(data?.peers)) {
          roomPeers.clear();
          for (const p of data.peers) {
            if (p && p.actor_id) roomPeers.set(p.actor_id, p);
          }
          renderPeerPresenceStrip();
        }
      } else if (eventName === 'peer.joined') {
        if (data?.peer?.actor_id) {
          roomPeers.set(data.peer.actor_id, data.peer);
          renderPeerPresenceStrip();
        }
        if (selfPeer.is_host && localStreams.size > 0) {
          await callPeer(data.peer.actor_id);
        }
      } else if (eventName === 'acl.updated') {
        if (data?.actor_id) {
          if (data.revoked) {
            roomPeers.delete(data.actor_id);
          } else if (roomPeers.has(data.actor_id) && data.acl_mode) {
            roomPeers.set(data.actor_id, { ...roomPeers.get(data.actor_id), acl_mode: data.acl_mode });
          }
          renderPeerPresenceStrip();
        }
      } else if (eventName === 'cursor_handoff') {
        playCursorHandoff(data);
      } else if (eventName === 'webrtc.offer') {
        if (roomKeys) {
          // Gate H5: Verify DTLS fingerprint MAC BEFORE setRemoteDescription
          await verifySdpOfferOrAnswer({
            keys: roomKeys,
            roomId,
            fromActor: data.from_actor,
            sdp: data.sdp,
            sdpMac: data.sdp_mac,
          });
        }
        const entry = createPeerConnection(data.from_actor, false);
        await entry.pc.setRemoteDescription(new RTCSessionDescription(data.sdp));
        const answer = await entry.pc.createAnswer();
        await entry.pc.setLocalDescription(answer);
        const mac = roomKeys
          ? (await signSdpOfferOrAnswer({ keys: roomKeys, roomId, fromActor: selfPeer.actor_id, sdp: answer })).sdp_mac
          : null;
        await api(`/rooms/${encodeURIComponent(roomId)}/answer`, {
          to_actor: data.from_actor,
          sdp: answer,
          sdp_mac: mac,
          e2ee_suite: roomKeys ? E2EE_SUITE : null,
        });
      } else if (eventName === 'webrtc.answer') {
        if (roomKeys) {
          await verifySdpOfferOrAnswer({
            keys: roomKeys,
            roomId,
            fromActor: data.from_actor,
            sdp: data.sdp,
            sdpMac: data.sdp_mac,
          });
        }
        const entry = peerConnections.get(data.from_actor);
        if (entry) await entry.pc.setRemoteDescription(new RTCSessionDescription(data.sdp));
      } else if (eventName === 'webrtc.ice') {
        const entry = peerConnections.get(data.from_actor);
        if (entry && data.candidate) {
          await entry.pc.addIceCandidate(new RTCIceCandidate(data.candidate)).catch(() => {});
        }
      } else if (eventName === 'overlay.event') {
        await handleIncomingOverlay(data);
      } else if (eventName === 'frame.updated') {
        if (data.surface_id === activeSurfaceId && !videoEl.srcObject) {
          await loadFallbackFrame(data.surface_id);
        }
      }
    });
  }

  boot().catch((err) => {
    if (!ended) {
      setStatus('ended', 'Unavailable');
      aclBadge.textContent = 'Closed';
      emptyTitle.textContent = err.message || 'Unable to join this share';
    }
  });
}

initViewer();
