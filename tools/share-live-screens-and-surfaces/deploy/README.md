# Self-Hosting `share-live-screens-and-surfaces` (100% Free-Trillion Independent)

Run your own global, zero-knowledge, end-to-end encrypted live screen sharing relay and TURN server using strictly Tier-1 permissive OSS (`Apache-2.0` / `MIT`) — zero dependency on `join.goxdive.com`, Cloudflare, Tailscale, or any database.

## Stack

- **Signaling & Viewer Host:** `do-work/signal_server.mjs` (Node.js >= 20 built-ins, zero npm dependencies, bound to `127.0.0.1:8791`).
- **HTTPS / SSE Edge Proxy:** [Caddy](https://caddyserver.com/) (`Apache-2.0`, `deploy/Caddyfile`) with automatic ACME TLS and `flush_interval -1` for zero-buffering SSE.
- **STUN / TURN / TLS-443 Relay:** [eturnal](https://eturnal.net/) (`Apache-2.0`, `deploy/eturnal.yml`) using ephemeral 600-second RFC 8489 HMAC-SHA1 credentials minted by `do-work/turn_credentials.mjs`.

## 1. DNS Records

Point two `A`/`AAAA` records at your server IP:
- `join.example.com` → your VPS IP (HTTPS signaling + viewer)
- `turn.example.com` → your VPS IP (STUN/TURN UDP/TCP `3478` + TLS `5349`/`443`)

## 2. Generate Shared TURN Secret

Generate a random 32-byte secret and store it in your server's secret manager (never commit it):

```bash
export TURN_SHARED_SECRET="$(openssl rand -hex 32)"
export ETURNAL_SECRET="$TURN_SHARED_SECRET"
```

## 3. Run `signal_server.mjs` on Port `8791`

```bash
XDIVE_SIGNAL_HOST=127.0.0.1 \
XDIVE_SIGNAL_PORT=8791 \
XDIVE_SIGNAL_PUBLIC_URL=https://join.example.com \
XDIVE_TURN_URLS="turns:turn.example.com:443?transport=tcp,turn:turn.example.com:3478?transport=udp" \
TURN_SHARED_SECRET="$TURN_SHARED_SECRET" \
node do-work/signal_server.mjs
```

Everyone who can reach your server may open a room on it. To open rooms only for people you vouch for, set `XDIVE_ROOM_PASS_KEYS` and `XDIVE_ROOM_PASS_FROM` (see `do-work/room_pass.mjs`). Joining a room never needs a pass.

## 4. Start Caddy + eturnal

```bash
SHARE_DOMAIN=join.example.com SIGNAL_UPSTREAM=127.0.0.1:8791 caddy run --config deploy/Caddyfile
eturnalctl foreground # using deploy/eturnal.yml
```

## 5. Point Clients at Your Relay (Zero Code Change)

Set `XDIVE_CUSTOM_RELAY_URL=https://join.example.com` or select **Custom self-hosted HTTPS relay** in `read-data/share-transports.json`.

## 6. Verify Live Endpoints

```bash
curl -fsS https://join.example.com/healthz
# Expected: {"ok":true,"schema_version":"surface-policies-v2",...}

# Verify query-string tokens are rejected fail-closed (HTTP 400 TOKEN_QUERY_FORBIDDEN):
curl -i "https://join.example.com/healthz?token=should-fail"
```
