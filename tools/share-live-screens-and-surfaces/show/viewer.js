// tools/share-live-screens-and-surfaces/show/viewer.js
//
// Zero-install, zero-knowledge, zero-jargon browser client for xdive Live Share.
// - Reads `#t` (capability token) and `#k` (256-bit E2EE root key) from location.hash
//   on tick 0 and IMMEDIATELY strips the fragment via `history.replaceState` (Gate H4).
// - Sends `#t` exclusively in `Authorization: Bearer` headers over `fetch()` and
//   `fetch()` ReadableStream SSE (NEVER in `?token=` query parameters).
// - Verifies SDP DTLS fingerprint MAC (`k_sdp_mac`) before `setRemoteDescription()` (Gate H5).
// - Attaches RFC 9605 SFrame transform (`sframe_worker.mjs`) via `RTCRtpScriptTransform`
//   and AES-256-GCM (`k_data`) on DataChannels and encrypted fallback frames.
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
  let token = secrets.token;
  let e2eeKey = secrets.e2eeKey;
  const mode = secrets.mode;
  const origin = window.location.origin;

  const statusDot = document.getElementById('statusDot');
  const statusBadge = document.getElementById('statusBadge');
  const aclBadge = document.getElementById('aclBadge');
  const securityBadge = document.getElementById('securityBadge');
  const surfaceSwitcher = document.getElementById('surfaceSwitcher');
  const layerChips = document.getElementById('layerChips');
  const stage = document.getElementById('stage');
  const videoEl = document.getElementById('remoteVideo');
  const fallbackImg = document.getElementById('fallbackImg');
  const canvas = document.getElementById('overlayCanvas');
  const ctx = canvas.getContext('2d');
  const emptyState = document.getElementById('emptyState');
  const emptyTitle = document.getElementById('emptyTitle');
  const emptySub = document.getElementById('emptySub');
  const colorPicker = document.getElementById('colorPicker');
  const btnShareSurface = document.getElementById('btnShareSurface');
  const btnCopyDrawLink = document.getElementById('btnCopyDrawLink');
  const btnCopyViewLink = document.getElementById('btnCopyViewLink');
  const btnStopShare = document.getElementById('btnStopShare');
  const btnClearOwn = document.getElementById('btnClearOwn');
  const toastEl = document.getElementById('toast');

  let selfPeer = null;
  let roomKeys = null;
  let sframeWorker = null;
  let sseAbort = null;
  let ended = false;
  let surfaces = new Map();
  let activeSurfaceId = null;
  let layersBySurface = new Map();
  let iceServers = [];
  let dataChannelCfg = {
    cursors: { label: 'xdive-cursors', ordered: false, maxRetransmits: 0 },
    control: { label: 'xdive-control', ordered: true },
  };
  let activeTool = 'stroke';
  let drawing = false;
  let strokePoints = [];
  let dragStart = null;
  let lastCursorSentMs = 0;
  let dataSeq = 0;
  let lastFallbackBlobUrl = null;

  const peerConnections = new Map();
  const localStreams = new Map();

  function toast(msg) {
    toastEl.textContent = msg;
    toastEl.classList.add('show');
    clearTimeout(toast._t);
    toast._t = setTimeout(() => toastEl.classList.remove('show'), 2200);
  }

  function enterEndedState(detail = 'The host stopped sharing or revoked this link.') {
    if (ended) return;
    ended = true;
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
    fallbackImg.removeAttribute('src');
    fallbackImg.style.display = 'none';
    layersBySurface.clear();
    surfaces.clear();
    token = '';
    e2eeKey = '';
    roomKeys = null;

    statusDot.className = 'dot ended';
    statusBadge.textContent = 'Ended';
    aclBadge.textContent = 'Closed';
    emptyState.style.display = 'flex';
    emptyTitle.textContent = 'This share has ended';
    emptySub.textContent = detail;
    renderCanvas();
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

  function viewerToNormalized(vx, vy) {
    const rect = canvas.getBoundingClientRect();
    const { w: sw, h: sh } = currentStreamDims();
    const fit = computeContainedRect(rect.width, rect.height, sw, sh);
    const rawU = (vx - fit.offsetX) / fit.renderW;
    const rawV = (vy - fit.offsetY) / fit.renderH;
    const inside = rawU >= 0 && rawU <= 1 && rawV >= 0 && rawV <= 1;
    return {
      u: Math.max(0, Math.min(1, rawU)),
      v: Math.max(0, Math.min(1, rawV)),
      inside,
      fit,
    };
  }

  function normalizedToCanvas(u, v) {
    const rect = canvas.getBoundingClientRect();
    const { w: sw, h: sh } = currentStreamDims();
    const fit = computeContainedRect(rect.width, rect.height, sw, sh);
    return { x: fit.offsetX + u * fit.renderW, y: fit.offsetY + v * fit.renderH, fit };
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

  async function sendOverlayEvent(event, { preferCursorChannel = false } = {}) {
    if (ended) return;
    const payload = { ...event, surface_id: activeSurfaceId };
    let sentViaDirect = false;
    const wire = await sealChannelMessage({ type: 'overlay.event', event: payload });
    for (const conn of peerConnections.values()) {
      const dc = preferCursorChannel ? conn.cursorDc : conn.controlDc;
      if (dc && dc.readyState === 'open') {
        dc.send(wire);
        sentViaDirect = true;
      }
    }
    if (!preferCursorChannel || !sentViaDirect) {
      api(`/rooms/${encodeURIComponent(roomId)}/draw`, payload).catch((err) => {
        if (!preferCursorChannel) toast(err.message);
      });
    }
  }

  function ensureActorLayer(surfaceId, actorId) {
    if (!layersBySurface.has(surfaceId)) layersBySurface.set(surfaceId, new Map());
    const map = layersBySurface.get(surfaceId);
    if (!map.has(actorId)) map.set(actorId, { visible: true, cursor: null, items: [] });
    return map.get(actorId);
  }

  function applyIncomingOverlay(ev) {
    if (!ev || !ev.surface_id || !ev.actor_id) return;
    const layer = ensureActorLayer(ev.surface_id, ev.actor_id);
    if (ev.kind === 'cursor' || ev.kind === 'pointer') {
      layer.cursor = ev;
    } else if (ev.kind === 'clear') {
      layer.items = [];
    } else if (ev.kind === 'erase') {
      layer.items = layer.items.filter((it) => it.item_id !== ev.item_id);
    } else {
      layer.items = [...layer.items.filter((it) => it.item_id !== ev.item_id), ev];
    }
    renderLayerChips();
    renderCanvas();
  }

  function renderSurfaceSwitcher() {
    surfaceSwitcher.innerHTML = '';
    for (const s of surfaces.values()) {
      const btn = document.createElement('button');
      btn.className = 'pill' + (s.surface_id === activeSurfaceId ? ' active' : '');
      btn.textContent = s.title;
      btn.onclick = async () => {
        activeSurfaceId = s.surface_id;
        renderSurfaceSwitcher();
        renderLayerChips();
        renderCanvas();
        if (localStreams.has(s.surface_id)) {
          videoEl.srcObject = localStreams.get(s.surface_id);
          emptyState.style.display = 'none';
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

  function renderLayerChips() {
    layerChips.innerHTML = '';
    const map = layersBySurface.get(activeSurfaceId);
    if (!map) return;
    for (const [actorId, layer] of map.entries()) {
      const chip = document.createElement('button');
      chip.className = 'pill' + (layer.visible ? ' active' : '');
      chip.textContent = `${layer.visible ? 'Visible' : 'Hidden'}: ${actorId}`;
      chip.onclick = () => {
        layer.visible = !layer.visible;
        renderLayerChips();
        renderCanvas();
        api(`/rooms/${encodeURIComponent(roomId)}/layer-visibility`, {
          surface_id: activeSurfaceId,
          target_actor_id: actorId,
          visible: layer.visible,
        }).catch(() => {});
      };
      layerChips.appendChild(chip);
    }
  }

  function resizeCanvas() {
    const rect = stage.getBoundingClientRect();
    const dpr = window.devicePixelRatio || 1;
    canvas.width = Math.max(1, Math.round(rect.width * dpr));
    canvas.height = Math.max(1, Math.round(rect.height * dpr));
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    renderCanvas();
  }

  function drawItem(ev) {
    const color = ev.color || '#00e5ff';
    ctx.save();
    ctx.strokeStyle = color;
    ctx.fillStyle = color;
    ctx.lineCap = 'round';
    ctx.lineJoin = 'round';
    ctx.lineWidth = ev.width || 4;
    const m = ev.mapped || ev;

    if (ev.kind === 'stroke' && Array.isArray(m.points || ev.points)) {
      const pts = ev.points || m.points;
      if (pts.length >= 2) {
        ctx.beginPath();
        pts.forEach((p, idx) => {
          const u = Array.isArray(p) ? p[0] : p.u;
          const v = Array.isArray(p) ? p[1] : p.v;
          const c = normalizedToCanvas(u, v);
          if (idx === 0) ctx.moveTo(c.x, c.y);
          else ctx.lineTo(c.x, c.y);
        });
        ctx.stroke();
      }
    } else if (ev.kind === 'circle') {
      const c = normalizedToCanvas(m.u, m.v);
      const r = (ev.radius_norm || 0.04) * Math.min(c.fit.renderW, c.fit.renderH);
      ctx.beginPath();
      ctx.arc(c.x, c.y, r, 0, Math.PI * 2);
      ctx.stroke();
    } else if (ev.kind === 'arrow') {
      const p1 = normalizedToCanvas(ev.u1 ?? m.u1, ev.v1 ?? m.v1);
      const p2 = normalizedToCanvas(ev.u2 ?? m.u2, ev.v2 ?? m.v2);
      ctx.beginPath();
      ctx.moveTo(p1.x, p1.y);
      ctx.lineTo(p2.x, p2.y);
      ctx.stroke();
      const ang = Math.atan2(p2.y - p1.y, p2.x - p1.x);
      const head = 14;
      ctx.beginPath();
      ctx.moveTo(p2.x, p2.y);
      ctx.lineTo(p2.x - head * Math.cos(ang - 0.5), p2.y - head * Math.sin(ang - 0.5));
      ctx.lineTo(p2.x - head * Math.cos(ang + 0.5), p2.y - head * Math.sin(ang + 0.5));
      ctx.closePath();
      ctx.fill();
    }
    ctx.restore();
  }

  function renderCanvas() {
    const rect = canvas.getBoundingClientRect();
    ctx.clearRect(0, 0, rect.width, rect.height);
    const map = layersBySurface.get(activeSurfaceId);
    if (map) {
      for (const [actorId, layer] of map.entries()) {
        if (!layer.visible) continue;
        for (const item of layer.items) drawItem(item);
        if (layer.cursor) {
          const m = layer.cursor.mapped || layer.cursor;
          const c = normalizedToCanvas(m.u, m.v);
          ctx.save();
          ctx.fillStyle = layer.cursor.color || '#00e5ff';
          ctx.shadowColor = ctx.fillStyle;
          ctx.shadowBlur = 12;
          ctx.beginPath();
          ctx.arc(c.x, c.y, 7, 0, Math.PI * 2);
          ctx.fill();
          ctx.shadowBlur = 0;
          ctx.font = '600 11px -apple-system, sans-serif';
          ctx.fillStyle = '#ffffff';
          ctx.fillText(actorId, c.x + 11, c.y + 4);
          ctx.restore();
        }
      }
    }
    if (drawing && activeTool === 'stroke' && strokePoints.length >= 2) {
      drawItem({ kind: 'stroke', points: strokePoints, color: colorPicker.value, width: 4 });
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
    if (!e2eeKey) return;
    const worker = ensureMediaWorker();
    if (!worker) return;
    if (typeof RTCRtpScriptTransform !== 'undefined' && target && 'transform' in target) {
      target.transform = new RTCRtpScriptTransform(worker, {
        operation,
        room_id: roomId,
        root_key: e2eeKey,
        key_id: 0,
      });
    }
  }

  function wireDataChannel(dc, peerId) {
    dc.onmessage = async (msg) => {
      try {
        const parsed = await openChannelMessage(msg.data);
        if (parsed.type === 'overlay.event') {
          applyIncomingOverlay({ ...parsed.event, actor_id: parsed.event.actor_id || peerId });
        }
      } catch {}
    };
  }

  function createPeerConnection(remoteActorId, isOfferer) {
    const pc = new RTCPeerConnection({ iceServers });
    const entry = { pc, cursorDc: null, controlDc: null };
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
      if (pc.connectionState === 'connected') {
        statusDot.className = 'dot live';
        statusBadge.textContent = 'Live';
      }
    };

    pc.ontrack = (e) => {
      if (e.receiver) attachMediaTransform(e.receiver, 'decrypt');
      if (e.streams && e.streams[0]) {
        videoEl.srcObject = e.streams[0];
        fallbackImg.style.display = 'none';
        emptyState.style.display = 'none';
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
    statusDot.className = 'dot live';
    statusBadge.textContent = 'Live';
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

  canvas.addEventListener('pointermove', (e) => {
    if (ended || !activeSurfaceId) return;
    const rect = canvas.getBoundingClientRect();
    const pos = viewerToNormalized(e.clientX - rect.left, e.clientY - rect.top);
    if (!pos.inside) return;

    const now = performance.now();
    if (now - lastCursorSentMs >= 16) {
      lastCursorSentMs = now;
      if (selfPeer && selfPeer.acl_mode !== 'view') {
        sendOverlayEvent({ kind: 'cursor', u: pos.u, v: pos.v, color: colorPicker.value }, { preferCursorChannel: true });
      }
    }
    if (drawing && activeTool === 'stroke') {
      strokePoints.push([pos.u, pos.v]);
      if (strokePoints.length > 48) strokePoints.shift();
      renderCanvas();
    }
  });

  canvas.addEventListener('pointerdown', (e) => {
    if (ended || !activeSurfaceId || !selfPeer || selfPeer.acl_mode === 'view') {
      if (selfPeer?.acl_mode === 'view') toast('View-only mode: drawing is disabled');
      return;
    }
    const rect = canvas.getBoundingClientRect();
    const pos = viewerToNormalized(e.clientX - rect.left, e.clientY - rect.top);
    if (!pos.inside) return;
    drawing = true;
    dragStart = pos;
    strokePoints = [[pos.u, pos.v]];
    canvas.setPointerCapture(e.pointerId);
  });

  canvas.addEventListener('pointerup', (e) => {
    if (!drawing) return;
    drawing = false;
    const rect = canvas.getBoundingClientRect();
    const end = viewerToNormalized(e.clientX - rect.left, e.clientY - rect.top);
    const color = colorPicker.value;
    if (activeTool === 'stroke' && strokePoints.length >= 2) {
      sendOverlayEvent({ kind: 'stroke', points: strokePoints, color, width: 4 });
    } else if (activeTool === 'circle' && dragStart) {
      const dx = end.u - dragStart.u;
      const dy = end.v - dragStart.v;
      const radius = Math.max(0.02, Math.hypot(dx, dy));
      sendOverlayEvent({ kind: 'circle', u: dragStart.u, v: dragStart.v, radius_norm: radius, color });
    } else if (activeTool === 'arrow' && dragStart) {
      sendOverlayEvent({ kind: 'arrow', u1: dragStart.u, v1: dragStart.v, u2: end.u, v2: end.v, color, width: 4 });
    }
    strokePoints = [];
    dragStart = null;
    renderCanvas();
  });

  document.querySelectorAll('[data-tool]').forEach((btn) => {
    btn.onclick = () => {
      document.querySelectorAll('[data-tool]').forEach((b) => b.classList.remove('active'));
      btn.classList.add('active');
      activeTool = btn.dataset.tool;
    };
  });

  btnClearOwn.onclick = () => {
    if (!activeSurfaceId) return;
    sendOverlayEvent({ kind: 'clear' });
  };

  btnShareSurface.onclick = async () => {
    try {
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
      renderSurfaceSwitcher();
      for (const [peerId] of peerConnections.entries()) {
        await callPeer(peerId);
      }
      toast(`Sharing ${pub.surface.title}`);
    } catch (err) {
      toast(err.message);
    }
  };

  async function copyInvite(aclMode) {
    const peerName = prompt(`Participant name:`, 'guest') || 'guest';
    const inv = await api(`/rooms/${encodeURIComponent(roomId)}/invite`, {
      actor_id: peerName,
      acl_mode: aclMode,
    });
    const shareKey = e2eeKey || generateE2eeRootKey();
    e2eeKey = shareKey;
    const url = inv.join_url.includes('#') ? `${inv.join_url}&k=${encodeURIComponent(shareKey)}` : `${inv.join_url}#t=${encodeURIComponent(inv.token)}&k=${encodeURIComponent(shareKey)}`;
    await navigator.clipboard.writeText(url);
    toast(`Copied invite link for ${peerName}`);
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
    if (!roomId || !token) {
      emptyTitle.textContent = 'Open an invite link to join';
      emptySub.textContent = 'Ask the host for a live share link.';
      statusBadge.textContent = 'Waiting';
      aclBadge.textContent = 'No link';
      return;
    }

    if (e2eeKey) {
      roomKeys = await deriveRoomKeys(e2eeKey, roomId);
      securityBadge.textContent = 'End-to-end encrypted';
    } else {
      securityBadge.textContent = 'Encrypted in transit';
    }

    const joined = await api(`/rooms/${encodeURIComponent(roomId)}/join`, {});
    selfPeer = joined.peer;
    dataChannelCfg = joined.snapshot.transport?.data_channels || dataChannelCfg;

    try {
      const creds = await api(`/rooms/${encodeURIComponent(roomId)}/ice-credentials`, null, 'GET');
      iceServers = creds.ice_servers || joined.snapshot.transport?.ice_servers || [];
    } catch {
      iceServers = joined.snapshot.transport?.ice_servers || [];
    }

    statusDot.className = 'dot live';
    statusBadge.textContent = 'Live';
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
      } else if (eventName === 'surface.removed') {
        surfaces.delete(data.surface_id);
        renderSurfaceSwitcher();
      } else if (eventName === 'peer.joined') {
        if (selfPeer.is_host && localStreams.size > 0) {
          await callPeer(data.peer.actor_id);
        }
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
        applyIncomingOverlay(data);
      } else if (eventName === 'frame.updated') {
        if (data.surface_id === activeSurfaceId && !videoEl.srcObject) {
          await loadFallbackFrame(data.surface_id);
        }
      }
    });
  }

  window.addEventListener('resize', resizeCanvas);
  resizeCanvas();
  boot().catch((err) => {
    if (!ended) {
      statusDot.className = 'dot ended';
      statusBadge.textContent = 'Unavailable';
      aclBadge.textContent = 'Closed';
      emptyTitle.textContent = err.message || 'Unable to join this share';
    }
  });
}

initViewer();
