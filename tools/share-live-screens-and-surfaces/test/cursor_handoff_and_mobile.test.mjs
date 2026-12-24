// tools/share-live-screens-and-surfaces/test/cursor_handoff_and_mobile.test.mjs
//
// Verification suite for Wave 4B:
// - REVOKED_HTML Warm Paper / Ink / Brand Red adaptive theme (zero #0b0e14, zero em-dashes)
// - Standard-mode remote guest cursor dot rendering in compiled screen-layer-host.js
// - cursor_handoff real-time SSE relay via POST /rooms/:id/handoff & POST /rooms/:id/signal
//   with idempotent dedupe, ACL enforcement, Gate H4 ?token= rejection, and 410 revocation
// - Open-DATA PeerPresenceStrip (max 3 avatars + +N), L083 thumb-zone mobile dock,
//   520 ms edge-portal choreography, navigator.vibrate, prefers-reduced-motion fallback,
//   zero closed vendor names, zero em-dashes.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createSignalServer } from '../do-work/signal_server.mjs';

async function openBearerSse(eventsUrl, token) {
  const ac = new AbortController();
  const res = await fetch(eventsUrl, {
    headers: { authorization: `Bearer ${token}`, accept: 'text/event-stream' },
    signal: ac.signal,
  });
  assert.equal(res.status, 200);
  const reader = res.body.getReader();
  const decoder = new TextDecoder();
  const events = [];
  let buffer = '';
  const waiters = [];

  (async () => {
    try {
      while (true) {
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
            const ev = { event: name, data: JSON.parse(dataStr) };
            events.push(ev);
            for (let i = waiters.length - 1; i >= 0; i -= 1) {
              if (waiters[i].pred(ev)) {
                waiters[i].resolve(ev);
                waiters.splice(i, 1);
              }
            }
          }
        }
      }
    } catch {}
  })();

  return {
    events,
    abort: () => ac.abort(),
    waitFor(pred, timeoutMs = 4000) {
      const existing = events.find(pred);
      if (existing) return Promise.resolve(existing);
      return new Promise((resolve, reject) => {
        const t = setTimeout(() => reject(new Error('timed out waiting for SSE event')), timeoutMs);
        waiters.push({
          pred,
          resolve: (ev) => {
            clearTimeout(t);
            resolve(ev);
          },
        });
      });
    },
  };
}

test('REVOKED_HTML uses Warm Paper / Ink / Brand Red adaptive theme with zero #0b0e14 and zero em-dashes', async () => {
  const signal = createSignalServer();
  const { url } = await signal.listen({ host: '127.0.0.1', port: 0 });
  try {
    const createRes = await fetch(`${url}/rooms`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ host_actor: 'host-mac' }),
    });
    const { room_id, host_token } = await createRes.json();
    const delRes = await fetch(`${url}/rooms/${room_id}`, {
      method: 'DELETE',
      headers: { authorization: `Bearer ${host_token}` },
    });
    assert.equal(delRes.status, 200);

    const htmlRes = await fetch(`${url}/r/${room_id}`);
    assert.equal(htmlRes.status, 410);
    const html = await htmlRes.text();
    assert.match(html, /This share has ended/);
    assert.match(html, /#f4f0e8/i);
    assert.match(html, /#fffdf8/i);
    assert.match(html, /#191919/i);
    assert.match(html, /#ff1d1d/i);
    assert.match(html, /prefers-color-scheme:\s*dark/i);
    assert.equal(html.includes('#0b0e14'), false);
    assert.equal(html.includes('\u2014'), false, 'REVOKED_HTML must contain zero em-dashes');
  } finally {
    await signal.close();
  }
});

test('cursor_handoff relay: /handoff & /signal SSE fan-out, dedupe, ACL, Gate H4, and 410 revocation', async () => {
  const signal = createSignalServer();
  const { url } = await signal.listen({ host: '127.0.0.1', port: 0 });
  const streams = [];
  try {
    const createRes = await fetch(`${url}/rooms`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        host_actor: 'host-mac',
        invites: [
          { actor_id: 'phone-peer', actor_kind: 'person', computer_id: 'iphone-web', acl_mode: 'draw' },
          { actor_id: 'viewer-only', actor_kind: 'person', acl_mode: 'view' },
        ],
      }),
    });
    assert.equal(createRes.status, 201);
    const { room_id, host_token, invites } = await createRes.json();
    const phoneToken = invites['phone-peer'].token;
    const viewToken = invites['viewer-only'].token;

    // Gate H4: reject ?token= on /handoff and /signal
    for (const bad of [
      `${url}/rooms/${room_id}/handoff?token=${encodeURIComponent(phoneToken)}`,
      `${url}/rooms/${room_id}/signal?token=${encodeURIComponent(phoneToken)}`,
    ]) {
      const r = await fetch(bad, { method: 'POST' });
      assert.equal(r.status, 400);
      assert.equal((await r.json()).code, 'TOKEN_QUERY_FORBIDDEN');
    }

    const hostSse = await openBearerSse(`${url}/rooms/${room_id}/events`, host_token);
    const phoneSse = await openBearerSse(`${url}/rooms/${room_id}/events`, phoneToken);
    streams.push(hostSse, phoneSse);
    await hostSse.waitFor((e) => e.event === 'room.snapshot');
    await phoneSse.waitFor((e) => e.event === 'room.snapshot');

    // View-only peer refused cursor_handoff fail-closed
    const viewRefused = await fetch(`${url}/rooms/${room_id}/handoff`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${viewToken}` },
      body: JSON.stringify({ from_edge: 'right', to_edge: 'left', normalized_y: 0.42 }),
    });
    assert.equal(viewRefused.status, 403);
    assert.equal((await viewRefused.json()).code, 'ACL_CURSOR_REFUSED');

    // Host dispatches cursor_handoff via POST /rooms/:id/handoff
    const r1 = await fetch(`${url}/rooms/${room_id}/handoff`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${host_token}` },
      body: JSON.stringify({
        handoff_id: 'hoff-test-001',
        from_device_id: 'host-mac',
        to_device_id: 'iphone-web',
        from_edge: 'right',
        to_edge: 'left',
        normalized_y: 0.42,
        velocity_pt_s: 1420,
        cursor_skin_id: 'default',
        peer_id: 'host-mac',
      }),
    });
    assert.equal(r1.status, 200);
    const j1 = await r1.json();
    assert.equal(j1.ok, true);
    assert.equal(j1.duplicate, false);
    assert.equal(j1.delivered, 2);

    const gotHandoff = await phoneSse.waitFor((e) => e.event === 'cursor_handoff' && e.data.handoff_id === 'hoff-test-001');
    assert.equal(gotHandoff.data.from_edge, 'right');
    assert.equal(gotHandoff.data.to_edge, 'left');
    assert.equal(gotHandoff.data.normalized_y, 0.42);
    assert.equal(gotHandoff.data.velocity_pt_s, 1420);
    assert.equal(gotHandoff.data.peer_id, 'host-mac');

    // Duplicate handoff_id is idempotently dropped
    const rDup = await fetch(`${url}/rooms/${room_id}/handoff`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${host_token}` },
      body: JSON.stringify({ handoff_id: 'hoff-test-001', from_edge: 'right', to_edge: 'left' }),
    });
    assert.equal(rDup.status, 200);
    const jDup = await rDup.json();
    assert.equal(jDup.duplicate, true);
    assert.equal(jDup.delivered, 0);

    // Relay via POST /rooms/:id/signal with type=cursor_handoff
    const rSig = await fetch(`${url}/rooms/${room_id}/signal`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${phoneToken}` },
      body: JSON.stringify({
        type: 'cursor_handoff',
        payload: {
          handoff_id: 'hoff-test-002',
          from_edge: 'left',
          to_edge: 'right',
          normalized_y: 0.6,
          velocity_pt_s: 980,
        },
      }),
    });
    assert.equal(rSig.status, 200);
    const jSig = await rSig.json();
    assert.equal(jSig.signal, 'cursor_handoff');
    assert.equal(jSig.delivered, 2);
    const hostGotBack = await hostSse.waitFor((e) => e.event === 'cursor_handoff' && e.data.handoff_id === 'hoff-test-002');
    assert.equal(hostGotBack.data.actor_id, 'phone-peer');
    assert.equal(hostGotBack.data.to_edge, 'right');

    // GET /rooms/:id/handoff returns history
    const rHist = await fetch(`${url}/rooms/${room_id}/handoff`, {
      headers: { authorization: `Bearer ${phoneToken}` },
    });
    assert.equal(rHist.status, 200);
    const jHist = await rHist.json();
    assert.equal(jHist.handoffs.length, 2);
    assert.equal(jHist.last_cursor_handoff.handoff_id, 'hoff-test-002');

    // Revocation tombstones /handoff & /signal with 410 Gone
    await fetch(`${url}/rooms/${room_id}`, {
      method: 'DELETE',
      headers: { authorization: `Bearer ${host_token}` },
    });
    const rGone1 = await fetch(`${url}/rooms/${room_id}/handoff`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${host_token}` },
      body: JSON.stringify({ handoff_id: 'hoff-after-revoke' }),
    });
    const rGone2 = await fetch(`${url}/rooms/${room_id}/signal`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${host_token}` },
      body: JSON.stringify({ type: 'cursor_handoff' }),
    });
    assert.equal(rGone1.status, 410);
    assert.equal(rGone2.status, 410);
  } finally {
    for (const s of streams) s.abort();
    await signal.close();
  }
});

test('screen-layer-host renders remote guest cursors in standard mode (data-actor-cursor)', () => {
  const src = readFileSync(new URL('../show/screen-layer-host.js', import.meta.url), 'utf8');
  assert.match(src, /data-actor-cursor/);
  assert.match(src, /data-actor-arm/);
});

test('viewer.html & viewer.js include PeerPresenceStrip, mobile thumb dock, cursor_handoff choreography, zero vendor names & zero em-dashes', () => {
  const html = readFileSync(new URL('../show/viewer.html', import.meta.url), 'utf8');
  const js = readFileSync(new URL('../show/viewer.js', import.meta.url), 'utf8');

  // Structure & choreography hooks
  assert.match(html, /id="peerPresenceStrip"/);
  assert.match(html, /id="mobileDock"/);
  assert.match(html, /id="btnDockVoice"/);
  assert.match(html, /id="btnDockDraw"/);
  assert.match(html, /id="btnDockPullCursor"/);
  assert.match(html, /id="btnDockMore"/);
  assert.match(html, /id="handoffPortal"/);
  assert.match(html, /height:\s*44px/);
  assert.match(html, /100dvh/);
  assert.match(html, /playsinline/);

  assert.match(js, /navigator\.vibrate\(\[12,\s*22,\s*18\]\)/);
  assert.match(js, /prefers-reduced-motion:\s*reduce/);
  assert.match(js, /duration:\s*520/);
  assert.match(js, /duration:\s*220/);
  assert.match(js, /\/handoff/);
  assert.match(js, /cursor_handoff/);
  assert.match(js, /maxVisible\s*=.*8 : 3;/);

  // Zero em-dashes and zero closed vendor names in viewer.html
  assert.equal(html.includes('\u2014'), false, 'viewer.html must contain zero em-dashes');
  assert.equal(js.includes('\u2014'), false, 'viewer.js must contain zero em-dashes');
  for (const vendor of [/\bClaude\b/, /\bChatGPT\b/, /\bCodex\b/, /\bGemini\b/, /\bOpenAI\b/]) {
    assert.equal(vendor.test(html), false, `viewer.html must not hardcode vendor name ${vendor}`);
  }
});
