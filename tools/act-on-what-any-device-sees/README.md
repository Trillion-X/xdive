# act-on-what-any-device-sees

Programs that act on what any of the person's devices sees or hears, live and in the background. A device is always a row `{ id, kind, sense, ...facts }`. How each kind gives a picture or a sound is a row of `tools/look-at-screen/read-data/device-senses.json`, so any device works with any other: this Mac's screen, a camera through the app's camera relay, an iPhone by Continuity Camera, a recording in Files played at its own pace, and any kind someone adds as a row. Frames come from `tools/look-at-screen/do-work/frames_from_devices.py`, and every frame is masked by the one resident secret masker before any model here sees it. No program takes a window.

## Files

| Path | What it is |
|---|---|
| `do-work/classify.py` | `tool:name-what-each-device-sees-live`. Every frame of every device gets one of the person's own labels. The scoring model is a small image-and-words model (open_clip, `settings.json` `classify`). |
| `do-work/steer-a-stream.py` | `tool:steer-a-live-stream-by-voice-or-head`. Start, stop and switch a stream by voice or by turning the head:<br>- Words come from a local speech model (faster-whisper `tiny.en`) over overlapping pieces of the listening row.<br>- Head turns come from the face landmarker.<br>- A switch shows the device whose own `words` were heard.<br>- Only the device shown and the one watched are read each turn.<br>- One ffmpeg encoder writes the stream, one part per live stretch with `{part}`. |
| `do-work/teach.py` | `tool:teach-the-next-step-from-a-camera`. The camera's view of the work, straightened onto the target picture (four corners from `tool:calibrate-a-camera-frame`, or the whole frame), is compared cell by cell in CIE Lab; the furthest cell is said as the next step with its place and change (`settings.json` `teach`). |
| `do-work/gestures.py` | `tool:act-on-a-deliberate-gesture-while-looking`. A deliberate gesture (held, scored, made while the eyes are on the screen) becomes one request to `tool:click-on-this-macs-screen` at the fingertip. It is a dry run unless the request says act.<br>- Both hands are watched (`settings.json` `gestures.hands`), and the hand making a deliberate gesture is the one read (`hand_to_read`), so a hand holding something does not hide it.<br>- The answer counts the gestures seen and where the eyes were (`gestures_seen`, `gaze_seen`), so a run with no decision says why. |
| `do-work/common.py` | What the three share: the device frames, the settings row, model files kept once by BLAKE3 in the person's cache folder (`MODEL_CACHE`, else `~/Library/Caches/<cache_name>`), p50/p95 and the answer line. |
| `read-data/settings.json` | Each use's model, thresholds and commands, as DATA. |
| `what-this-tool-does-and-how-to-run-it.json` | The three tool rows. |
| `test/act-on-what-any-device-sees.test.mjs` | Covers:<br>- model rows are named by BLAKE3 and no command names a person's device;<br>- gaze reads both eyes the same way across the picture;<br>- a hand holding a microphone does not hide the other hand's deliberate gesture;<br>- a request with no device rows is refused before anything starts;<br>- teaching says the furthest cell in the settings' words. |

## Measured

All runs were on this M5 Max, Dec 17 2026, in the work place `dev/use-cases-on-any-device`.

- **Labels** (run 1797512999, 7:45 AM CST), on two device rows at once: the Mac screen and the iPhone forehand recording in Files (`1f:8928e10c…`).
  - 66 masked frames in 25 s, 2.63 frames a second.
  - Per frame, from taken to labelled: p50 604 ms, p95 770 ms. Of that, masking took p50 244 ms (two pictures, one a full Retina screen) and the model p50 84 ms, p95 179 ms.
  - Load 13 s, peak memory 1.69 GB (torch on the GPU).
- **Stream steering** (run 1797512987, 8:17 AM CST), on the Mac screen and the court recording.
  - Commands were spoken into a recording row: "switch to the screen", "switch to the court", "stop", "start", "switch to the screen".
  - All six commands heard. From the end of the words to the stream changing: p50 298 ms, p95 592 ms. Speech model p50 203 ms.
  - 71 frames sent in two parts (3.6 s and 3.5 s). Peak memory 1.46 GB, load 2.7 s.
- **Head turns** (run 1797512987, 11:54 AM CST), on a talking-to-camera recording in Files (`1f:2776fba1…`, 1080p, from 232 s), found by the Files visual index and read as byte ranges.
  - The head turned 22.6° and the stream switched to the Mac screen. From the frame that completed the turn to the stream changing: 122 ms.
  - 64 frames sent. Peak memory 740 MB, load 0.82 s.
- **Gestures and gaze** (run 1797512995, 11:57 AM CST), on the same recording from 139.5 s, where the speaker raises a finger while holding a microphone in the other hand.
  - One deliberate Pointing_Up (score 0.815, eyes on the screen) became one rehearsed click. From the frame to the decision: 71 ms.
  - 325 frames. Per frame p50 82 ms, p95 144 ms; both models together p50 21.9 ms. Peak memory 724 MB, load 1.1 s.
  - With one hand watched, the run before it saw only the microphone hand ("None" in all 315 scored frames) and missed the gesture.
- **Earlier gestures run** (8:09 AM CST), on the court recording: 113 frames, per frame p50 71 ms. No hand or face was in that stretch.

## Eyes and a word: "that one" (V42)

`do-work/look-and-say-that-one.py` joins the gaze to speech. When the words heard include "that one" while the eyes are on
the screen, the smallest element under the gaze point is chosen.

- Gaze: `gestures.py` `gaze_of` (MediaPipe face landmarks, the iris between each eye's corners), kept as the gaze tool
  (see `read-data/gaze-candidates.json` for the six candidates and why none was measured).
- Calibration: the command runs it itself (five marks, centre and four insets, `settings.json` `that_one.calibration`).
  The affine fit and its mean error in points are kept in the person's cache folder (`gaze-calibration.json`).
- Speech: `steer-a-stream.py` `Ears`, the same speech model and overlapping pieces; a phrase matches as adjacent words
  (`common.py` `heard_all`; single words match as before).
- Target: the screen as `tool:drive-the-screen`'s look reads it (`lookAtTheScreen`), element centre and size.

One command (from this folder's parent `do-work`):
`python3 -I look-and-say-that-one.py` (optional request file: `{"seconds": 600, "calibrate": true}`).

Its first run prints one `look_at` line per calibration mark, a `gaze_point` line every 0.5 s and one `that_one` line per
phrase. A run with no face in the camera stops at the first mark with "no face was seen". Measured Dec 17 2026 at 11:38 PM
CST: the camera frame `/tmp/v42-cam.jpg` showed a ceiling and a doorway, no face, and the command stopped as above.
