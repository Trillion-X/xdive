# voice-local-server

Speaks the lines a caller asks for aloud on this Mac, in the voice the caller chose, with a speech model on this computer
(127.0.0.1:8179). Every client's `say` is spoken in every mode, dry-run included
(the caller's speak step). A caller works the same without it: the lines are then shown and not spoken.

Playback uses a native non-blocking **CoreAudio / AVFoundation** persistent service (`do-work/coreaudio_player.swift`,
configured in `read-data/playback.json`) or non-blocking chunked PCM streaming (`POST /v1/audio/speech/stream`) for
in-process mic-engine playback — never hard-requiring blocking `/usr/bin/afplay`.

- `GET /v1/audio/voices` answers `{"voices": [{"id", "name", "engine", "paid", "default", "sex"}]}`: the voices offered to agents whose engine runs here, the default first.
- `GET /v1/audio/playback` answers `{"backend", "held", "generation", "target_uid", "output_route", "output_latency_ms", "hold_resume"}`.
- `GET /v1/audio/devices` answers the outputs macOS has now, each with `device_uid`, `alive`, `system_muted`, `system_volume` (`null` when macOS doesn't say), `is_virtual` and `may_be_private`.
- `PUT /v1/audio/route` with `{"target_uid": "..." | null}` picks the output for every line from now on, `null` follows the Mac. The Mac's own setting is never changed.
- `POST /v1/audio/speech` with `{"input", "voice"?, "response_format"?: "wav"|"pcm", "stream"?: bool}` answers `audio/wav` or streamed `audio/pcm` (OpenAI request shape; `X-Voice` names the voice used).
- `POST /v1/audio/speech/stream` with `{"input", "voice"?, "response_format"?: "pcm"|"wav"}` streams non-blocking audio chunks directly to the caller.
- `POST /v1/audio/say` with `{"input", "voice"?, "speed"?, "volume"?, "while_listening"?, "target_uid"?, "user_pinned"?, "private_output"?}` plays the line on this Mac after every line asked before it, then answers `{"voice", "seconds", "sentences", "first_sound_after_seconds", "stopped", "backend", "output_latency_ms"}` and what became of it: `audible` with its `audible_reason`, `expected_frames`, `rendered_frames`, `silenced_frames`, `output_route`, `route_changed_mid_utterance`, `interrupted_by` and `error_code`. Ordinary speech follows the macOS default, including a virtual device. A private line can use a virtual device only with that exact output pinned. A line that has played on a device that may be in somebody's ear ends with `private_output_lost` when that device goes away. It never goes on in the room.
- `POST /v1/audio/ready` with the same line makes its sound and answers at once. The next `say` uses the prepared sound when the text, voice, and speed match. It keeps the newest eight, each for one saying.
- `POST /v1/audio/hold` pauses active playback at the current frame/sentence without dropping queued lines (PR #40 V4.1) and answers `{"held": true, "generation", "backend"}`.
- `POST /v1/audio/resume` resumes held playback from where it paused (PR #40 V4.1) and answers `{"held": false, "generation", "backend"}`.
- `POST /v1/audio/stop` stops the line playing, clears hold, bumps epoch `generation`, and drops the lines waiting.
- `GET /v1/audio/speed?path=speech.seat.NAME` answers `{"path", "speed"}`: the speed that path has now. Each seat's speed is its nearest explicit row in `~/.config/xdive/speech-speed.json` (read-only compat fallback to legacy `~/.config/freefall/speech-speed.json`), else its voice row's speed, else 1 (`serve.mjs` `speedAt`). Any positive speed: no ceiling or floor. A line is made at its natural pace and stretched with the pitch kept (`ffmpeg atempo`, chained for any factor), never resampled.

`do-work/xdive-voice` is the voice that ships inside xdive.app, for a Mac with no server of its own. It answers `voices`,
`speech`, `say`, `volume` and `stop` on the same address, with Kokoro's 28 US and UK voices through FluidAudio
(Apache-2.0, on the Neural Engine). The service starts it only when nothing else answers there and the voice was
downloaded in Settings > Voice, and it gives its memory back after five quiet minutes. Test it without sound:
`XDIVE_VOICE_PROGRAM=… XDIVE_VOICE_MODELS=… node --test test/xdive-voice.test.mjs`.

For this server, voices are rows, never a list in code. `--rows` is a command that prints a JSON array of
`{id, label, engine, speaker?, reference?, reference_text?, lang_code?, speed?, agents}`; only rows whose `agents` is
`"default"` or `"offered"` are spoken, and exactly one is `"default"` (spoken when a request names no voice). Adding a
voice is adding a row; rows are read again after 5 seconds. A client names its voice by id: an MCP client sets
`XDIVE_VOICE` (compat: `FREEFALL_VOICE`) in its server's environment; the app names each agent's voice with `voices.set`
(`{"agents": {name: voice id}}`, `"xdive"` — compat `"Freefall"` — for the planner), which wins over `XDIVE_VOICE`;
config `voice` speaks otherwise.

The speaking is the speech tool's own code: `--speech` is the folder holding `speak.mjs` and `speak.json` of the
generate-speech tool (Kokoro, Ming and their loudness), run with Node 22 or newer. One speech program stays loaded
while lines come and is closed after two idle minutes.

Start: `node serve.mjs --speech <folder holding speak.mjs> --rows "<command printing the rows>" [--port 8179] [--playback coreaudio|stream|mute]`. With `--place <tool place record>` instead of `--speech`, the folder is `tools/generate-speech/read-data` of the tree the record names (`{"place": {"at": ...}}`); when the record names another tree the server ends between requests, so the job that keeps it running starts it on the new one.
