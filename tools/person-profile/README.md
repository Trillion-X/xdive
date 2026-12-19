# tools/person-profile/

Open 10-Facet Multimodal Actor Profiles & Deterministic Availability Scheduler.

Every actor (human, coworker, friend, AI, service, or any other actor) shares ONE canonical open DATA profile schema — `actor_kind` is a recorded fact, never a second system. Holds all 10 composable facets (`identity`, `trigger_bindings`, `naming_and_presence`, `cold_start_dispatch`, `spatial_chrome`, `chimes_and_audio`, `schedules`, `safety_and_privacy`, `memory_scope`, `inheritance`) alongside multimodal calibration fields (`voice_signature`, `silent_speech_model_ref`, `face_gaze_calibration`, `gesture_bindings`, `talk_shortcut`, `completed_calibrations`).

## Files

| File | Purpose |
|---|---|
| `what-this-tool-does-and-how-to-run-it.json` | Canonical Trillion tool card (`tool:person-profile`). |
| `read-data/profile-schema.json` | Pure DATA schema, 10-facet definitions, availability priority/policies, returnable setup definitions, default gesture bindings, and local TTS engine configs. |
| `read-data/starter-packs.json` | Zero-setup turn-1 starter base profile and composable context overlays (`work`, `focus`, `quiet`, `cafe`, `streaming`). |
| `do-work/python/person_profile/resolver.py` | Python 10-facet inheritance resolver (`resolve_profile`), cold-start policy evaluator, and portable export/import with integrity digests. |
| `do-work/python/person_profile/schedules.py` | Deterministic availability schedule evaluator (`evaluate_availability`) supporting overlapping windows, timezones, recurrences, date ranges, context flags, and auto-overlays. |
| `do-work/person-profile.mjs` | Pure ESM module + CLI entrypoint (`create`, `update-calibration`, `set-gesture`, `list-setups`, `validate`, `tts-config`, `resolve`, `evaluate-schedules`, `export-portable`, `import-portable`). |
| `part.json` | Declares public module entrypoints. |
