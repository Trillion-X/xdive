# `@trillion/xdive-embed`

Drop-in, zero-dependency B2B embeddable `xdive` live overlay SDK for web, desktop, and mobile WebView products (starting with **Ethos School of Tennis** and external B2B SaaS apps).

## 5-Line Quickstart

```js
import { mountXdiveLayer } from '@trillion/xdive-embed';

const layer = mountXdiveLayer({
  container: document.body,
  transport: 'tailscale_p2p', // 'local_only' | 'tailscale_p2p' | 'cloud_sync' | 'hybrid_failover'
  roomId: 'room:ethos-court-1',
  secret: process.env.ROOM_HMAC_SECRET,
  actors: [
    { actorId: 'coach:jibran', actorKind: 'person', label: 'Coach Jibran', color: '#22c55e' },
    { actorId: 'ai:biomech', actorKind: 'ai', label: 'Swing AI', color: '#f59e0b' },
  ],
});
```

## What You Get Out of the Box

- **Non-blocking transparent overlay**: Mounts a `pointer-events: none` canvas + card layer above your existing app so every button, video scrubber, and form in the host product remains 100% clickable. Only inline `Allow / Stop` approval pills opt into `pointer-events: auto`.
- **60fps Cubic Bézier Actor Cursors**: Smooth C1-continuous cubic Bézier interpolation (`evaluateCubicBezier`, `buildCursorBezierCurve`, `CursorInterpolator`) with fading pointer trails and speaking aura rings.
- **Live Floating Cards & Spatial Annotations (`pinCard`)**: Pin structured cards, swing-plane vectors, contact-point circles, or highlights to any `(x, y)` coordinate with optional expiry.
- **$N \times N$ Per-Actor Visibility Filtering (`setActorVisibility`)**: Directed per-viewer, per-target visibility matrix (`setActorVisibility(viewerId, targetId, visible)` or shorthand `setActorVisibility(targetId, visible)`), plus instant `dissolveActor(actorId)`.
- **Inline `Allow / Stop` Approval Gate (`requestApproval`)**: Fail-closed confirmation hook for any actor (person, AI, script — identical rule for all actors). Unmount or timeout always resolves to `'stop'`.
- **Voice & Gesture Event Bus (`emitVoiceState`, `emitGesture`, `on`)**: Synchronizes tiny structured voice state/cues (`speaking`, `listening`, `cue`, `muted`) and dispatches local gesture events while **blocking raw audio, video frames, and heavy inference payloads** (`stt`, `tts`, `vision`, `local_llm` stay `execution: "local_device"`).

## Hybrid Sync Transports

| Mode | Relay Needed? | Inference COGS | When to Use |
|---|---|---|---|
| `local_only` | No | $0 | Offline / strict on-device privacy (zero network egress). |
| `tailscale_p2p` | No | $0 | Direct peer mesh over Tailscale (`100.64.0.0/10`, `*.ts.net`, `fd7a:115c:a1e0::/48`) or RFC1918 LAN with HMAC capability tokens. |
| `cloud_sync` | Optional | Tiny delta rows only | Async Locket-style live layers & remote teams without Tailscale. Provider-agnostic: plug in `HttpRelayStoreAdapter`, `PostgresRelayStoreAdapter` (Elestio or self-hosted Postgres), or `InMemoryCloudStoreAdapter`. |
| `hybrid_failover` | Only on P2P outage | $0 on P2P primary | Prefers `tailscale_p2p`, fails over seamlessly to `cloud_sync` when P2P peers drop, and auto-recovers when local mesh returns. |

## Ethos School of Tennis Example

See [`examples/ethos-live-coaching.mjs`](./examples/ethos-live-coaching.mjs) for a full working session where a coach and a local biomechanics AI drop live swing-plane annotations, contact-point markers, approval-gated drill changes, and voice cues onto a student's screen over Tailscale P2P (with optional cloud failover).
