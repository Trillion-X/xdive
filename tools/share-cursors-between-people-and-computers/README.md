# share-cursors-between-people-and-computers

Cursor rows for a person and for the AIs: one row per pointer. A pointer is a fingertip from the Mac camera (`do-work/fingers.py`, MediaPipe gesture landmarks; pinch = click; a pinch over an AI cursor grabs it) or an AI's pointer written by the act path. Each row names its owner (`actor`, `actor_kind`), its source, its computer, its position in top-left screen points, its colour and label, whether it is pinched, its click count and which person's cursor holds it.

## Files

| File | Purpose |
|---|---|
| `do-work/rows.py` | The row store (SQLite, `CURSOR_ROWS_FILE`, else `~/.freefall/cursors.sqlite`): put, read, the newest live person row, and a person holding an AI row. |
| `do-work/fingers.py` | The camera tracker: one row per fingertip, pinch = click, grab. The overlay is passed in by the caller. |
| `do-work/sync.py` | Sender and receiver. One named thing per person per computer (`cursor-rows:<person>:<computer>`), identity `1f:` + BLAKE3 of its bytes, replaced on each change; the receiver refuses bytes that do not hash to the named identity. |
| `do-work/cli.py` | `read`, `target`, `send`, `receive`. |
| `do-work/space_layer.py` | Universal Actor Space Layer store (`SpaceLayer`, `LayerItem`, `LayerGrant`), fail-closed `space-members`-aligned ACL gate, lens filtering (`filter_layers`), and BLAKE3 content-addressed LWW snapshot sync (`export_space_layer_snapshot`, `merge_space_layer_snapshot`). |
| `do-work/gesture_tracker.py` | Palm-normalized velocity-adaptive gesture tracker (`PalmNormalizedTracker`), dwell `PoseGate`, 9-point `AffineGazeCalibrator` (ported from MIT `gesture-pilot`), and per-profile `GestureBindingTable`. |
| `do-work/sync_transports.mjs` | Zero-dependency Browser + Node hybrid sync transport layer (`local_only`, `tailscale_p2p`, `cloud_sync`, `hybrid_failover`) with Tailscale CGNAT/MagicDNS/LAN address validation, HMAC capability tokens & envelopes, local heavy-compute leak guard, and provider-agnostic cloud store adapters (InMemory, HTTP Relay, Postgres/Elestio). |
| `do-work/sync_transports.py` | Wire-compatible Python hybrid sync transport layer sharing `read-data/sync-policies.json` and canonical HMAC envelopes with `sync_transports.mjs`. |
| `do-work/point/` | Generic fast pointer lane (`dexter.py`, `gestures.py`, `wire.py`, `__init__.py`): strict protocol-106 msgpack wire codec (`Rect`, `decode`, `WireError`), pure step-row gesture classifier (`Gesture`, `Lane`, `classify`, `to_px`), and `DexterPointer` streaming client with URL/cleartext safety, loopback proxy bypass, frame guard hook, and command-line dispatch. |
| `read-data/settings.json` | The gesture model (by its BLAKE3 name), camera, pinch thresholds, and the person label as data (`person.name` null until a person row supplies it, then `name_missing_label`: "you"). |
| `read-data/default-gestures.json` | Pure DATA default gesture-to-action bindings overridable per actor profile. |
| `read-data/sync-policies.json` | Pure DATA hybrid transport & local heavy-compute policy (`stt`, `tts`, `vision`, `local_llm` strictly `execution: "local_device"`). |
| `show/embed-sdk/` | Drop-in B2B embeddable `@trillion/xdive-embed` SDK (`xdive-embed.mjs`, `xdive-embed.d.ts`, `package.json`, `README.md`, and `examples/ethos-live-coaching.mjs`) with non-blocking `pointer-events: none` canvas, 60fps cubic Bézier cursors, floating cards, $N \times N$ actor visibility filtering, inline `Allow / Stop` approval gate, and voice/gesture event bus. |
| `what-this-tool-does-and-how-to-run-it.json` | The tool rows. |

## Hybrid Sync & Local Heavy Compute (V80-19)

- **Local Heavy Compute by Default**: `stt`, `tts`, `vision`, and `local_llm` are locked to `execution: "local_device"` in `read-data/sync-policies.json`. Only tiny signed structured layer deltas (`add_layer`, `update_cursor`, `pin_card`, `voice_state`, `dissolve_actor`) traverse sync transports.
- **Transport A (`tailscale_p2p`)**: Zero-relay, zero-COGS peer mesh over Tailscale (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`, `*.ts.net`), RFC1918 LAN, or loopback with HMAC-SHA256 room capability tokens and per-peer RTT tracking.
- **Transport B (`cloud_sync`)**: Optional provider-agnostic signed snapshot & delta relay (`InMemoryCloudStoreAdapter`, `HttpRelayStoreAdapter`, `PostgresRelayStoreAdapter` for Elestio Postgres or any self-hosted Postgres).
- **Hybrid Failover (`hybrid_failover`)**: Runs on zero-COGS `tailscale_p2p` by default, fails over seamlessly to `cloud_sync` if local mesh peers drop, and auto-recovers when P2P peers return.
- **Drop-In B2B Embed SDK (`show/embed-sdk/xdive-embed.mjs`)**: Embeds `xdive` into any web/desktop/mobile-webview app (see `show/embed-sdk/examples/ethos-live-coaching.mjs` for the Ethos School of Tennis live swing-plane coaching integration).

## Transport: what is built and what is not

- Built: the sender writes the person's rows of this computer as one document; the receiver takes it by identity from a source and keeps the rows as remote rows (`<computer>|<row id>`).
- Source here is a directory. Through the engine the same two calls travel as pinned engine calls. The engine route for a registry tool is the open decision of the person who owns the tools. Until it is decided, the proof runs two processes on one Mac with separate stores and one outbox between them.
- The person's name is not in data: `person.name` stays null. The name belongs in the signed-in person's own row (V26 People enrolment finding, recorded in `read-data/settings.json` `person._finding`).

## Measured

The proof runs are in the scratch clone `.git/scratch/v50/tool-registry` and recorded in the calendar row `record:calendar-task:voice-plan:v50-finger-shared-and-infinite-cursors`.
