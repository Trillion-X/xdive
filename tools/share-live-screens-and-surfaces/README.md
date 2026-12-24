# tools/share-live-screens-and-surfaces/

Global zero-config, zero-knowledge end-to-end encrypted live screen & multi-surface sharing for any two computers anywhere on Earth — **direct WebRTC P2P over UDP with ephemeral RFC 8489 TURN/TLS-443 fallback**, open-DATA transport ladder, fragment-only `#t=&k=` E2EE, `<500 ms` instant revocation (`410 Gone`), infinite switchable surfaces, fail-closed `view / draw / control` ACLs, universal human/AI actor parity, and pixel-locked remote drawing straight onto the host's desktop.

Zero external npm/pip dependencies. Zero mandatory vendor lock-in. 100% Tier-1 permissive (`Apache-2.0` / `MIT`).

## Architecture

1. **Open-DATA Global Reachability Ladder (`read-data/share-transports.json` + `do-work/reachability_ladder.mjs`):**
   - Zero closed transport enums: add or reorder routes in `read-data/share-transports.json` (`schema: "trillion.share-transports.v1"`) with zero code changes.
   - Fail-closed `classifyOriginReachScope(url)` classifies `127.0.0.0/8`, `::1`, `localhost`, `0.0.0.0` as `loopback` (hard refusal for remote sharing), RFC1918/link-local as `lan`, plaintext public `http://` as refused, and public `https://` as `global`.
   - Decide-Once probe cache probes once on startup/network change/TTL expiry, never on every UI read.
2. **Zero-Knowledge Fragment E2EE & Anti-Leak (`do-work/e2ee_crypto.mjs` + `do-work/sframe_worker.mjs`):**
   - Join URL format: `https://<relay>/r/<room_id>#t=<cap_token>&k=<256bit_e2ee_key>`.
   - Viewer strips `#...` synchronously via `history.replaceState` on tick 0 and sends `#t` exclusively in `Authorization: Bearer` headers over `fetch()` streaming SSE. `?token=` and `?k=` query parameters are rejected fail-closed with `HTTP 400 TOKEN_QUERY_FORBIDDEN`.
   - Domain-separated HKDF-SHA256 subkeys (`salt = room_id`): `k_media` (RFC 9605 SFrame via `RTCRtpScriptTransform`), `k_data` (AES-256-GCM for DataChannels and encrypted fallback frames), and `k_sdp_sign` (HMAC-SHA256 signing every offer and answer: room, both actors, direction, connection kind, connection id, the offer answered and the exact SDP, so a relay cannot change any of them).
3. **Stateless Zero-Knowledge Signaling Room (`do-work/signal_server.mjs` + `do-work/surface_room.mjs`):**
   - Defaults to `PORT=0` locally (ephemeral OS port — never collides with `:8788`), or explicit `XDIVE_SIGNAL_PORT=8791` for managed systemd deployments.
   - Instant revocation via `DELETE /rooms/:id`: broadcasts `room.revoked`, closes all SSE streams immediately, and tombstones the room (`410 Gone` on all subsequent joins/reads/events).
   - Full human/AI/MCP parity: `GET /rooms/:id/snapshot`, `POST /rooms/:id/input`, `POST /rooms/:id/draw`, `POST/GET /rooms/:id/frames/:surfaceId`, and `GET /rooms/:id/ice-credentials` (600s ephemeral RFC 8489 TURN credentials via `do-work/turn_credentials.mjs`).
4. **Turnkey Self-Hosting (`deploy/Caddyfile`, `deploy/eturnal.yml`, `deploy/README.md`):**
   - Independent `Apache-2.0` Caddy + `eturnal` deployment recipe with zero vendor lock-in.

## Joining from your own program

[JOIN-A-ROOM.md](JOIN-A-ROOM.md) says everything a page, an app, an AI or a device needs to join a room.

## Quickstart

```bash
# Local ephemeral signaling room (PORT=0, zero port collision)
node do-work/signal_server.mjs \
  --host 127.0.0.1 --port 0 \
  --create-room --host-actor host --peer-actor guest --peer-acl draw

# Managed / self-hosted production mode behind HTTPS proxy
XDIVE_SIGNAL_HOST=127.0.0.1 XDIVE_SIGNAL_PORT=8791 \
XDIVE_SIGNAL_PUBLIC_URL=https://join.goxdive.com \
node do-work/signal_server.mjs
```

## Running Tests

```bash
node --test test/*.test.mjs
python3 -m unittest discover -s test -p 'test_*.py' -v
```
