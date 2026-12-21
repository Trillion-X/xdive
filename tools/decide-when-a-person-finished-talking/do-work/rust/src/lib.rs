//! `turn-detector` — Pure-Rust Predictive Turn, Earlybird-29M Streaming, Early Transcript,
//! Smart Turn v3.2 + Prosodic Fallback, SFX Hearing Detector, and Utterance Line-Join Engine.
//!
//! Canonical Rust implementation for `tools/decide-when-a-person-finished-talking/`.

pub mod config;
pub mod dsp;
pub mod early_transcript;
pub mod earlybird;
pub mod errors;
pub mod ffi;
pub mod line_join;
pub mod sfx_detector;
pub mod smart_turn;

pub use config::{
    deep_merge_json, EarlybirdConfig, EditRecipeCueConfig, ProsodicFallbackConfig,
    ProsodicWeights, SfxAudioConfig, SfxClassSpec, SfxHearingConfig, SfxModelRouteConfig,
    SmartTurnConfig, TurnDetectorsConfig,
};
pub use dsp::{
    db_of_pcm16, find_cached_hf_file, find_cached_hf_snapshot, log_mel, mel_filters, pcm16_to_f32,
    resample_linear, sigmoid, LogMelSpectrogram, HOP, MELS, N_BINS, N_FFT,
};
pub use early_transcript::{
    EarlyStats, EarlyTranscriber, EarlyTranscriberConfig, EarlyTranscriptDirective, WINDOW_MS,
};
pub use earlybird::{
    inspect_safetensors_header, EarlybirdModelRunner, EarlybirdOnnxRunner, EarlybirdOptions,
    EarlybirdRawStep, EarlybirdStats, EarlybirdStream, EarlybirdUpdate, FallbackTranscriber,
    SafetensorsHeaderInfo, ScoredWord,
};
pub use errors::{Result, TurnDetectorError, TurnDetectorErrorCode};
pub use line_join::LineJoin;
pub use sfx_detector::{
    build_edit_recipe_sfx_cues, detect_sfx_in_wav, format_utc_iso8601, read_wav_mono_float,
    score_against_hand_marks, EditRecipeSfxCue, EditRecipeSfxDocument, HandMark, HandMarkScore,
    SfxFrameDetector, SfxHearingRow,
};
pub use smart_turn::{
    discover_ort_dylib, ensure_ort_initialized, OnnxTurnRunner, OrtSmartTurnRunner,
    SmartTurnOptions, SmartTurnResult, SmartTurnScorer, SmartTurnStats, Turn, TurnScorer,
};

#[cfg(test)]
mod tests {
    use super::*;
    use std::f32::consts::PI;
    use std::ffi::{CStr, CString};
    use std::sync::Arc;

    const RATE_16K: u32 = 16_000;
    const RATE_24K: u32 = 24_000;

    fn sine_f32(seconds: f32, amp: f32, hz: f32, rate: u32) -> Vec<f32> {
        let n = (seconds * rate as f32) as usize;
        (0..n)
            .map(|i| amp * (2.0 * PI * hz * (i as f32) / (rate as f32)).sin())
            .collect()
    }

    fn falling_turn(trailing_quiet_ms: usize) -> Vec<f32> {
        let mut out = sine_f32(0.8, 0.25, 180.0, RATE_16K);
        out.extend(sine_f32(0.24, 0.05, 140.0, RATE_16K));
        out.resize(out.len() + trailing_quiet_ms * (RATE_16K as usize) / 1000, 0.0);
        out
    }

    fn rising_abrupt_turn(trailing_quiet_ms: usize) -> Vec<f32> {
        let mut out = sine_f32(0.7, 0.08, 180.0, RATE_16K);
        out.extend(sine_f32(0.24, 0.28, 320.0, RATE_16K));
        out.resize(out.len() + trailing_quiet_ms * (RATE_16K as usize) / 1000, 0.0);
        out
    }

    fn f32_to_pcm16(samples: &[f32]) -> Vec<u8> {
        let mut out = Vec::with_capacity(samples.len() * 2);
        for &s in samples {
            let v = (s * 32767.0).round().clamp(-32768.0, 32767.0) as i16;
            out.extend_from_slice(&v.to_le_bytes());
        }
        out
    }

    fn pcm_voiced(ms: usize, rate: u32) -> Vec<u8> {
        let pairs = (rate as usize) * ms / 1000 / 2;
        let mut out = Vec::with_capacity(pairs * 4);
        for _ in 0..pairs {
            out.extend_from_slice(&[0x00, 0x10, 0x00, 0xF0]);
        }
        out
    }

    fn pcm_quiet(ms: usize, rate: u32) -> Vec<u8> {
        vec![0u8; (rate as usize) * ms / 1000 * 2]
    }

    fn pcm_tone(ms: usize, dbfs: f64, rate: u32, hz: f64) -> Vec<u8> {
        let amp = 32768.0 * 10_f64.powf(dbfs / 20.0) * 2_f64.sqrt();
        let n = (rate as usize) * ms / 1000;
        let mut out = Vec::with_capacity(n * 2);
        for i in 0..n {
            let t = (i as f64) / (rate as f64);
            let s = (amp * (2.0 * std::f64::consts::PI * hz * t).sin())
                .round()
                .clamp(-32768.0, 32767.0) as i16;
            out.extend_from_slice(&s.to_le_bytes());
        }
        out
    }

    #[test]
    fn whisper_log_mel_shape_and_finiteness_matches_python() {
        let filters = mel_filters(RATE_16K);
        assert_eq!(filters.len(), 80);
        assert_eq!(filters[0].len(), 201);
        let x = sine_f32(8.0, 0.2, 220.0, RATE_16K);
        let mel = log_mel(&x, &filters).unwrap();
        assert_eq!(mel.mels, 80);
        assert_eq!(mel.frames, 800);
        assert_eq!(mel.data.len(), 80 * 800);
        assert!(mel.data.iter().all(|v| v.is_finite()));
    }

    #[test]
    fn smart_turn_prosodic_fallback_onnx_hook_and_strict_mode() {
        let mut scorer = SmartTurnScorer::new(SmartTurnOptions {
            model_path: Some("/nonexistent/smart-turn.onnx".into()),
            allow_fallback: true,
            ..Default::default()
        })
        .unwrap();
        assert_eq!(scorer.backend, "prosodic_fallback");
        assert!(scorer.fallback_reason.is_some());

        // Silence -> incomplete
        let r_sil = scorer.score_samples(&vec![0.0_f32; RATE_16K as usize]).unwrap();
        assert!(!r_sil.finished);

        // Active speech with 0 ms quiet -> incomplete
        let r_active = scorer.score_samples(&falling_turn(0)).unwrap();
        assert!(!r_active.finished);

        // Abrupt rising-energy cutoff -> incomplete
        let r_abrupt = scorer.score_samples(&rising_abrupt_turn(80)).unwrap();
        assert!(!r_abrupt.finished);

        // Falling prosody + 240 ms quiet -> finished
        let r_done = scorer.score_samples(&falling_turn(240)).unwrap();
        assert!(r_done.finished);
        assert!(r_done.probability > r_abrupt.probability);

        // Determinism
        let r_done2 = scorer.score_samples(&falling_turn(240)).unwrap();
        assert!((r_done.probability - r_done2.probability).abs() < 1e-9);
        assert_eq!(scorer.stats.calls, 5);

        // PCM16 + 24 kHz resampling path
        let s16 = falling_turn(240);
        let pcm16 = f32_to_pcm16(&s16);
        assert!(scorer.score_pcm16(&pcm16, Some(RATE_16K)).unwrap().finished);
        let s24 = resample_linear(&s16, RATE_16K, RATE_24K).unwrap();
        let pcm24 = f32_to_pcm16(&s24);
        assert!(scorer.score_pcm16(&pcm24, Some(RATE_24K)).unwrap().finished);

        // Strict mode fails closed when model is absent
        let strict_err = SmartTurnScorer::new(SmartTurnOptions {
            model_path: Some("/nonexistent/smart-turn.onnx".into()),
            allow_fallback: false,
            ..Default::default()
        });
        assert!(strict_err.is_err());

        // Pluggable OnnxTurnRunner hook (Pattern 81)
        struct MockOnnx;
        impl OnnxTurnRunner for MockOnnx {
            fn infer_log_mel(&self, _data: &[f32], mels: usize, frames: usize) -> Result<f64> {
                assert_eq!(mels, 80);
                assert_eq!(frames, 800);
                Ok(0.93)
            }
        }
        let mut turn = Turn::from_config(None, None, true, None, Some(Arc::new(MockOnnx))).unwrap();
        let res = turn.score_samples(&falling_turn(240)).unwrap();
        assert_eq!(res.backend, "onnx");
        assert!(res.finished);
        assert!((res.probability - 0.93).abs() < 1e-6);

        // P1 regressions: Turn::from_entry_json requires "revision", and Turn::with_detector accepts any Box<dyn TurnScorer>
        let missing_rev = serde_json::json!({
            "model": "x/y",
            "file": "m.onnx",
            "rate": 16000,
            "seconds": 8.0,
            "finished_above": 0.5,
            "ask_after_quiet_ms": [200]
        });
        assert_eq!(
            Turn::from_entry_json(&missing_rev, 200, true, None)
                .err()
                .unwrap()
                .code,
            TurnDetectorErrorCode::IncompleteTurnEntry
        );
        let custom_turn = Turn::with_detector(Box::new(SmartTurnScorer::from_defaults_fallback().unwrap()));
        assert_eq!(custom_turn.rate(), 16_000);
    }

    #[test]
    fn earlybird_80ms_chunking_and_confidence_stability_commits() {
        struct MockFallback {
            step: usize,
        }
        impl FallbackTranscriber for MockFallback {
            fn transcribe(&mut self, _all: &[f32], _rate: u32) -> Result<EarlybirdRawStep> {
                self.step += 1;
                if self.step == 1 {
                    Ok(EarlybirdRawStep {
                        time_s: 0.08,
                        text: "open".into(),
                        words: vec![ScoredWord { word: "open".into(), confidence: 0.60 }],
                        guess: vec![ScoredWord { word: "notes".into(), confidence: 0.50 }],
                    })
                } else {
                    Ok(EarlybirdRawStep {
                        time_s: (self.step as f64) * 0.08,
                        text: "open notes".into(),
                        words: vec![
                            ScoredWord { word: "open".into(), confidence: 0.92 },
                            ScoredWord { word: "notes".into(), confidence: 0.89 },
                        ],
                        guess: vec![],
                    })
                }
            }
        }

        let update_count = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let commit_count = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let u_cnt = update_count.clone();
        let c_cnt = commit_count.clone();

        let mut stream = EarlybirdStream::new(EarlybirdOptions {
            fallback_transcriber: Some(Box::new(MockFallback { step: 0 })),
            on_update: Some(Box::new(move |_| {
                u_cnt.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            })),
            on_commit: Some(Box::new(move |_| {
                c_cnt.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            })),
            ..Default::default()
        })
        .unwrap();

        // Feed 3 * 80 ms = 3840 samples at 16 kHz
        let updates = stream.feed(&vec![0.1_f32; 1280 * 3]).unwrap();
        assert_eq!(updates.len(), 3);
        assert!(!updates[0].committed); // low conf
        assert!(!updates[1].committed); // first stable step (need 2)
        assert!(updates[2].committed); // second stable step + conf >= 0.78
        assert_eq!(updates[2].committed_text.as_deref(), Some("open notes"));
        assert_eq!(stream.stats.early_commits, 1);
        assert_eq!(update_count.load(std::sync::atomic::Ordering::SeqCst), 3);
        assert_eq!(commit_count.load(std::sync::atomic::Ordering::SeqCst), 1);

        // Safetensors header inspector regression check
        let dir = tempfile::tempdir().unwrap();
        let st_path = dir.path().join("mini.safetensors");
        let hdr = br#"{"__metadata__":{"format":"pt"},"w":{"dtype":"F32","shape":[1],"data_offsets":[0,4]}}"#;
        let mut raw = (hdr.len() as u64).to_le_bytes().to_vec();
        raw.extend_from_slice(hdr);
        raw.extend_from_slice(&[0u8; 4]);
        std::fs::write(&st_path, &raw).unwrap();
        let info = inspect_safetensors_header(&st_path).unwrap();
        assert_eq!(info.tensor_count, 1);
    }

    #[test]
    fn early_transcriber_pause_trigger_and_soft_last_word_discard() {
        let cfg = EarlyTranscriberConfig {
            rate: RATE_24K,
            after_min_db: -55.0,
            ..Default::default()
        };
        let mut et = EarlyTranscriber::new(cfg.clone(), None, None).unwrap();
        let mut full = Vec::new();
        let step = (RATE_24K as usize) * 2 / 50; // 20 ms
        let mut started = false;
        for chunk in [pcm_voiced(600, RATE_24K), pcm_quiet(400, RATE_24K)] {
            for piece in chunk.chunks(step) {
                full.extend_from_slice(piece);
                if let EarlyTranscriptDirective::StartSpeculative { .. } =
                    et.feed(piece, &full).unwrap()
                {
                    started = true;
                    et.complete_speculative("search for jev".into());
                }
            }
        }
        assert!(started);
        assert_eq!(et.stats.started, 1);
        assert_eq!(et.take().unwrap().as_deref(), Some("search for jev"));
        assert_eq!(et.stats.used, 1);

        // Soft last word (-50 dBFS > -55 after_min_db) discards in-flight early transcript
        let mut et2 = EarlyTranscriber::new(cfg.clone(), None, None).unwrap();
        let mut full2 = Vec::new();
        let mut started2 = 0;
        for chunk in [
            pcm_quiet(300, RATE_24K),
            pcm_tone(800, -30.0, RATE_24K, 200.0),
            pcm_quiet(400, RATE_24K),
            pcm_tone(500, -50.0, RATE_24K, 200.0),
            pcm_quiet(300, RATE_24K),
        ] {
            for piece in chunk.chunks(step) {
                full2.extend_from_slice(piece);
                if let EarlyTranscriptDirective::StartSpeculative { .. } =
                    et2.feed(piece, &full2).unwrap()
                {
                    started2 += 1;
                }
            }
        }
        assert_eq!(started2, 1);
        // Late completion of superseded run must be ignored
        assert!(et2.complete_speculative("incomplete".into()).is_none());
        assert!(et2.take().unwrap().is_none());
        assert_eq!(et2.stats.discarded, 1);

        // Turn-detector-driven early trigger before pause_ms + Earlybird stream commit integration
        let scorer = SmartTurnScorer::from_defaults_fallback().unwrap();
        let cfg_turn = EarlyTranscriberConfig {
            rate: RATE_16K,
            pause_ms: 800,
            require_turn_finished: true,
            ..Default::default()
        };
        let mut et_turn = EarlyTranscriber::new(cfg_turn, Some(Box::new(scorer)), None).unwrap();
        let turn_pcm = f32_to_pcm16(&falling_turn(260));
        let step16 = (RATE_16K as usize) * 2 / 50;
        let mut full3 = Vec::new();
        let mut triggered_by_turn = false;
        for piece in turn_pcm.chunks(step16) {
            full3.extend_from_slice(piece);
            if let EarlyTranscriptDirective::StartSpeculative { .. } =
                et_turn.feed(piece, &full3).unwrap()
            {
                triggered_by_turn = true;
                et_turn.complete_speculative("turn done early".into());
            }
        }
        assert!(triggered_by_turn);
        assert_eq!(et_turn.stats.turn_triggers, 1);
        assert_eq!(et_turn.take().unwrap().as_deref(), Some("turn done early"));

        // P1 regression: chunk containing BOTH an Earlybird commit AND resumed speech MUST return Discarded (never CommittedEarly)
        struct AlwaysCommitFallback;
        impl FallbackTranscriber for AlwaysCommitFallback {
            fn transcribe(&mut self, _all: &[f32], _rate: u32) -> Result<EarlybirdRawStep> {
                Ok(EarlybirdRawStep {
                    time_s: 0.16,
                    text: "partial words".into(),
                    words: vec![
                        ScoredWord { word: "partial".into(), confidence: 0.95 },
                        ScoredWord { word: "words".into(), confidence: 0.95 },
                    ],
                    guess: vec![],
                })
            }
        }
        let stream = EarlybirdStream::new(EarlybirdOptions {
            entry_override: Some(serde_json::json!({ "stable_steps_to_commit": 1 })),
            fallback_transcriber: Some(Box::new(AlwaysCommitFallback)),
            ..Default::default()
        })
        .unwrap();
        let cfg_eb = EarlyTranscriberConfig {
            rate: RATE_16K,
            pause_ms: 120,
            ..Default::default()
        };
        let mut et_eb = EarlyTranscriber::new(cfg_eb, None, Some(stream)).unwrap();
        let mut full_eb = Vec::new();
        let voiced = pcm_voiced(200, RATE_16K);
        full_eb.extend_from_slice(&voiced);
        let _ = et_eb.feed(&voiced, &full_eb).unwrap();
        let quiet = pcm_quiet(200, RATE_16K);
        full_eb.extend_from_slice(&quiet);
        let d_commit = et_eb.feed(&quiet, &full_eb).unwrap();
        assert!(matches!(d_commit, EarlyTranscriptDirective::CommittedEarly { .. }));
        // Now speaker resumes talking in a 160 ms voiced chunk (which also ticks Earlybird!)
        let resume = pcm_voiced(160, RATE_16K);
        full_eb.extend_from_slice(&resume);
        let d_resume = et_eb.feed(&resume, &full_eb).unwrap();
        assert_eq!(d_resume, EarlyTranscriptDirective::Discarded);
    }

    #[test]
    fn sfx_wav_end_to_end_and_ffi_error_guards() {
        // Synthesize a valid 16-bit mono WAV with quiet floor + two bursts
        let sr = 16_000u32;
        let total = 16_000usize; // 1.0 s
        let mut samples = vec![0.002_f32; total];
        for i in 3200..3520 {
            let env = if i == 3240 { 0.9 } else { 0.4 };
            samples[i] = if i % 3 == 0 { env } else { -env * 0.7 };
        }
        for i in 9600..9920 {
            let env = if i == 9640 { 0.85 } else { 0.35 };
            samples[i] = env * (2.0 * PI * 600.0 * (i as f32) / (sr as f32)).sin();
        }
        let pcm = f32_to_pcm16(&samples);
        let dir = tempfile::tempdir().unwrap();
        let wav_path = dir.path().join("test_sfx.wav");
        let mut wav = Vec::new();
        let data_len = pcm.len() as u32;
        wav.extend_from_slice(b"RIFF");
        wav.extend_from_slice(&(36 + data_len).to_le_bytes());
        wav.extend_from_slice(b"WAVE");
        wav.extend_from_slice(b"fmt ");
        wav.extend_from_slice(&16u32.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes()); // PCM
        wav.extend_from_slice(&1u16.to_le_bytes()); // mono
        wav.extend_from_slice(&sr.to_le_bytes());
        wav.extend_from_slice(&(sr * 2).to_le_bytes());
        wav.extend_from_slice(&2u16.to_le_bytes());
        wav.extend_from_slice(&16u16.to_le_bytes());
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&data_len.to_le_bytes());
        wav.extend_from_slice(&pcm);
        std::fs::write(&wav_path, &wav).unwrap();

        let (events, latencies) = detect_sfx_in_wav(&wav_path, None).unwrap();
        assert!(events.len() >= 2);
        assert!(!latencies.is_empty());

        // Pattern 12 NaN guard
        let mut scorer = SmartTurnScorer::from_defaults_fallback().unwrap();
        assert!(scorer.score_samples(&[0.0, f32::NAN, 0.1]).is_err());

        // FFI null pointer guard
        let null_ptr = unsafe { ffi::turn_detector_score_samples_json(std::ptr::null()) };
        let null_resp = unsafe { CStr::from_ptr(null_ptr).to_str().unwrap().to_string() };
        unsafe { ffi::turn_detector_free_string(null_ptr) };
        let v: serde_json::Value = serde_json::from_str(&null_resp).unwrap();
        assert_eq!(v["ok"], false);
    }

    #[test]
    fn sfx_detector_wav_recipe_provenance_hand_marks_and_line_join() {
        let mut det = SfxFrameDetector::from_default_or_path(None).unwrap();
        // Prime baseline with quiet frames
        for i in 0..5 {
            assert!(det.process_frame(&vec![0.002_f32; 320], (i * 20) as f64).is_none());
        }
        // High-energy high-ZCR clap/chime transient
        let clap: Vec<f32> = (0..320)
            .map(|i| {
                let env = if i == 40 { 0.9 } else { 0.35 };
                if i % 3 == 0 { env } else { -env * 0.7 }
            })
            .collect();
        let hit = det.process_frame(&clap, 200.0).expect("should detect SFX onset");
        assert_eq!(hit.row_kind, "hearing_sfx");
        assert!(hit.detect_ms < 5.0);

        let score = score_against_hand_marks(
            &[hit.clone()],
            &[HandMark {
                at_ms: 210.0,
                sfx_kind: hit.sfx_kind.clone(),
            }],
            None,
            None,
        )
        .unwrap();
        assert_eq!(score.matched, 1);
        assert_eq!(score.kind_matched, 1);
        assert_eq!(score.precision, 1.0);
        assert_eq!(score.recall, 1.0);
        assert_eq!(score.tolerance_ms, 60.0);

        // Recipe + .made-from.json provenance (UTC ISO-8601 "made_at")
        let dir = tempfile::tempdir().unwrap();
        let recipe_path = dir.path().join("cues.json");
        let doc = build_edit_recipe_sfx_cues(&[hit], dir.path().join("clip.wav"), Some(&recipe_path), None).unwrap();
        assert_eq!(doc.cue_count, 1);
        assert!(recipe_path.is_file());
        let prov_path = dir.path().join("cues.json.made-from.json");
        assert!(prov_path.is_file());
        let prov_val: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&prov_path).unwrap()).unwrap();
        let made_at = prov_val["made_at"].as_str().expect("made_at must be ISO-8601 string");
        assert!(made_at.ends_with('Z') && made_at.contains('T'));

        // Leading NaN in SFX frame must not poison zero-crossing detector
        let mut nan_frame = vec![0.0_f32; 320];
        nan_frame[0] = f32::NAN;
        assert!(det.process_frame(&nan_frame, 500.0).is_none());

        // P1 FFI regressions: rate=0 fails closed & bad policy_path fails closed (never swallowed)
        let bad_rate_req = CString::new(r#"{"samples":[0.1,0.2],"rate":0}"#).unwrap();
        let bad_rate_ptr = unsafe { ffi::turn_detector_log_mel_shape_json(bad_rate_req.as_ptr()) };
        let bad_rate_out = unsafe { CStr::from_ptr(bad_rate_ptr).to_str().unwrap().to_string() };
        unsafe { ffi::turn_detector_free_string(bad_rate_ptr) };
        assert_eq!(serde_json::from_str::<serde_json::Value>(&bad_rate_out).unwrap()["ok"], false);

        let bad_pol_req = CString::new(r#"{"events":[],"hand_marks":[],"policy_path":"/nonexistent/sfx.json"}"#).unwrap();
        let bad_pol_ptr = unsafe { ffi::turn_detector_sfx_score_marks_json(bad_pol_req.as_ptr()) };
        let bad_pol_out = unsafe { CStr::from_ptr(bad_pol_ptr).to_str().unwrap().to_string() };
        unsafe { ffi::turn_detector_free_string(bad_pol_ptr) };
        assert_eq!(serde_json::from_str::<serde_json::Value>(&bad_pol_out).unwrap()["ok"], false);

        // LineJoin parity
        let mut lj = LineJoin::new(2.5).unwrap();
        assert_eq!(lj.join("hello", b"a"), ("hello".into(), b"a".to_vec()));
        lj.hold("And what I think", b"11".to_vec(), 10.0);
        assert!((lj.wait_s(11.0).unwrap() - 1.5).abs() < 1e-9);
        assert_eq!(lj.wait_s(13.0), Some(0.0));
        assert_eq!(
            lj.join("is this", b"22"),
            ("And what I think is this".into(), b"1122".to_vec())
        );
        assert_eq!(lj.wait_s(13.0), None);

        // FFI smoke
        let req = CString::new(
            r#"{"window_s":2.5,"held_text":"Wait","held_at_s":10.0,"next_text":"a second","query_at_s":11.0}"#,
        )
        .unwrap();
        let ptr = unsafe { ffi::turn_detector_line_join_json(req.as_ptr()) };
        let out = unsafe { CStr::from_ptr(ptr).to_str().unwrap().to_string() };
        unsafe { ffi::turn_detector_free_string(ptr) };
        let val: serde_json::Value = serde_json::from_str(&out).unwrap();
        assert_eq!(val["ok"], true);
        assert_eq!(val["joined_text"], "Wait a second");
    }
}
