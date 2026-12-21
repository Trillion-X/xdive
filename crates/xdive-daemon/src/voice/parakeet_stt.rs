//! Pure-Rust local Parakeet TDT 0.6B v3 ONNX Speech-to-Text engine (`ort`).
//!
//! Prefers the compact **636 MB INT8** model installed at:
//! - `~/Library/Application Support/xdive/models/parakeet-tdt-0.6b-v3-int8/`
//!   (`encoder-model.int8.onnx` + `decoder_joint-model.int8.onnx` + `vocab.txt`)
//! and falls back to the 2.37 GB FP32 HuggingFace cache (`istupakov/parakeet-tdt-0.6b-v3-onnx`).
//!
//! Uses pre-allocated reusable `DecoderScratch` buffers + zero-clone `TensorRef::from_array_view`
//! on every TDT decoder step, plus static CoreML duration buckets (`[2s, 4s, 8s, 12s]`).

use crate::voice::audio_capture::pcm16_to_f32;
use crate::voice::kaldi_fbank::compute_nemo_mel_128;
use ort::execution_providers::CoreMLExecutionProvider;
use ort::session::Session;
use ort::value::{Tensor, TensorRef};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Instant;

const TDT_DURATIONS: [usize; 5] = [0, 1, 2, 3, 4];
const DECODER_LAYERS: usize = 2;
const DECODER_HIDDEN: usize = 640;
const ENCODER_DIM: usize = 1024;
const MAX_SYMBOLS_PER_STEP: usize = 10;

/// Static CoreML encoder bucket lengths (ms) to prevent dynamic-shape recompilations.
pub const COREML_STATIC_BUCKETS_MS: [u32; 4] = [2000, 4000, 8000, 12000];

/// Select the smallest static CoreML duration bucket `>= audio_ms` (clamped to `12000 ms`).
#[inline]
pub fn select_static_bucket_ms(audio_ms: u32) -> u32 {
    for &b in &COREML_STATIC_BUCKETS_MS {
        if audio_ms <= b {
            return b;
        }
    }
    *COREML_STATIC_BUCKETS_MS.last().unwrap()
}

/// Pre-allocated reusable decoder step scratch buffers (zero per-step heap clones!).
struct DecoderScratch {
    frame_vec: [f32; ENCODER_DIM],
    state_1: Vec<f32>,
    state_2: Vec<f32>,
    target_buf: [i32; 1],
    target_len_buf: [i32; 1],
}

impl DecoderScratch {
    fn new() -> Self {
        Self {
            frame_vec: [0.0_f32; ENCODER_DIM],
            state_1: vec![0.0_f32; DECODER_LAYERS * DECODER_HIDDEN],
            state_2: vec![0.0_f32; DECODER_LAYERS * DECODER_HIDDEN],
            target_buf: [0_i32; 1],
            target_len_buf: [1_i32; 1],
        }
    }

    fn reset(&mut self, blank_id: i32) {
        self.frame_vec.fill(0.0);
        self.state_1.fill(0.0);
        self.state_2.fill(0.0);
        self.target_buf[0] = blank_id;
        self.target_len_buf[0] = 1;
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SttResult {
    pub text: String,
    pub latency_ms: f64,
    pub audio_duration_ms: u64,
    pub engine: String,
    pub token_count: usize,
}

pub struct ParakeetSttEngine {
    encoder: Mutex<Session>,
    decoder_joint: Mutex<Session>,
    scratch: Mutex<DecoderScratch>,
    vocab: Vec<String>,
    blank_id: i32,
    pub model_dir: PathBuf,
    pub quantization: String,
    pub encoder_provider: String,
}

impl ParakeetSttEngine {
    /// Discover Parakeet TDT ONNX model directory, **preferring 636 MB INT8 over 2.37 GB FP32**.
    pub fn discover_dir() -> Option<PathBuf> {
        if let Ok(env_dir) = std::env::var("XDIVE_PARAKEET_ONNX_DIR") {
            let p = PathBuf::from(env_dir.trim());
            if is_valid_parakeet_dir(&p) {
                return Some(p);
            }
        }
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/tmp"));

        // 1. Prefer compact 636 MB INT8 ONNX model installed in Application Support.
        let int8_dir = home
            .join("Library")
            .join("Application Support")
            .join("xdive")
            .join("models")
            .join("parakeet-tdt-0.6b-v3-int8");
        if is_valid_parakeet_dir(&int8_dir) {
            return Some(int8_dir);
        }

        // 2. Fallback to HuggingFace FP32 cache snapshot.
        let snaps_root = home
            .join(".cache")
            .join("huggingface")
            .join("hub")
            .join("models--istupakov--parakeet-tdt-0.6b-v3-onnx")
            .join("snapshots");
        if let Ok(rd) = fs::read_dir(&snaps_root) {
            let mut dirs: Vec<PathBuf> = rd
                .flatten()
                .map(|e| e.path())
                .filter(|p| is_valid_parakeet_dir(p))
                .collect();
            dirs.sort();
            if let Some(latest) = dirs.pop() {
                return Some(latest);
            }
        }
        None
    }

    pub fn load(model_dir: &Path) -> Result<Self, String> {
        let (enc_path, dec_path, quantization) = resolve_model_files(model_dir)
            .ok_or_else(|| format!("no valid parakeet ONNX files in {}", model_dir.display()))?;
        let vocab_path = model_dir.join("vocab.txt");

        let (vocab, blank_id) = load_vocab(&vocab_path)?;

        // Prefer static-bucketed CoreML EP when opted in, with clean fallback to multi-threaded CPU EP.
        let prefer_coreml = std::env::var("XDIVE_PARAKEET_COREML")
            .map(|v| v != "0")
            .unwrap_or(false);

        let (encoder, encoder_provider) = if prefer_coreml {
            match Session::builder()
                .and_then(|b| {
                    b.with_execution_providers([CoreMLExecutionProvider::default().build()])
                })
                .and_then(|b| b.commit_from_file(&enc_path))
            {
                Ok(sess) => (sess, "coreml".to_string()),
                Err(_) => {
                    let sess = Session::builder()
                        .map_err(|e| format!("parakeet encoder builder: {e}"))?
                        .with_intra_threads(4)
                        .map_err(|e| format!("parakeet encoder threads: {e}"))?
                        .commit_from_file(&enc_path)
                        .map_err(|e| format!("parakeet encoder load: {e}"))?;
                    (sess, "cpu".to_string())
                }
            }
        } else {
            let sess = Session::builder()
                .map_err(|e| format!("parakeet encoder builder: {e}"))?
                .with_intra_threads(4)
                .map_err(|e| format!("parakeet encoder threads: {e}"))?
                .commit_from_file(&enc_path)
                .map_err(|e| format!("parakeet encoder load: {e}"))?;
            (sess, "cpu".to_string())
        };

        let decoder_joint = Session::builder()
            .map_err(|e| format!("parakeet decoder builder: {e}"))?
            .with_intra_threads(2)
            .map_err(|e| format!("parakeet decoder threads: {e}"))?
            .commit_from_file(&dec_path)
            .map_err(|e| format!("parakeet decoder load: {e}"))?;

        Ok(Self {
            encoder: Mutex::new(encoder),
            decoder_joint: Mutex::new(decoder_joint),
            scratch: Mutex::new(DecoderScratch::new()),
            vocab,
            blank_id,
            model_dir: model_dir.to_path_buf(),
            quantization,
            encoder_provider,
        })
    }

    pub fn vocab_len(&self) -> usize {
        self.vocab.len()
    }

    /// Transcribe 16 kHz mono PCM16 audio via Parakeet TDT 0.6B v3 ONNX (INT8 preferred, zero per-step clones).
    pub fn transcribe_16k(&self, pcm_16k: &[i16]) -> Result<SttResult, String> {
        let t0 = Instant::now();
        let audio_duration_ms = ((pcm_16k.len() as u64) * 1000) / 16_000;
        let engine_label = format!(
            "parakeet-tdt-v3-{}:{}",
            self.quantization, self.encoder_provider
        );
        if pcm_16k.len() < 1600 {
            return Ok(SttResult {
                text: String::new(),
                latency_ms: t0.elapsed().as_secs_f64() * 1000.0,
                audio_duration_ms,
                engine: engine_label,
                token_count: 0,
            });
        }

        // Pad to static CoreML bucket boundary only when running under CoreML EP to avoid shape churn.
        let samples_f32 = if self.encoder_provider == "coreml" {
            let bucket_ms = select_static_bucket_ms(audio_duration_ms as u32);
            let target_samples = ((bucket_ms as usize) * 16_000) / 1000;
            let mut v = pcm16_to_f32(pcm_16k);
            if v.len() < target_samples {
                v.resize(target_samples, 0.0);
            }
            v
        } else {
            pcm16_to_f32(pcm_16k)
        };
        let (n_frames, mel_data) = compute_nemo_mel_128(&samples_f32);
        if n_frames == 0 {
            return Ok(SttResult {
                text: String::new(),
                latency_ms: t0.elapsed().as_secs_f64() * 1000.0,
                audio_duration_ms,
                engine: engine_label,
                token_count: 0,
            });
        }

        // 1. Run conformer encoder: [1, 128, n_frames] -> [1, 1024, enc_frames]
        let (enc_data, enc_frames, enc_len) = {
            let audio_tensor = Tensor::<f32>::from_array(([1usize, 128usize, n_frames], mel_data))
                .map_err(|e| format!("parakeet mel tensor: {e}"))?;
            let len_tensor = Tensor::<i64>::from_array(([1usize], vec![n_frames as i64]))
                .map_err(|e| format!("parakeet len tensor: {e}"))?;

            let mut enc = self
                .encoder
                .lock()
                .map_err(|_| "parakeet encoder lock poisoned".to_string())?;
            let outputs = enc
                .run(ort::inputs! {
                    "audio_signal" => audio_tensor,
                    "length" => len_tensor,
                })
                .map_err(|e| format!("parakeet encoder run: {e}"))?;

            let (enc_shape, enc_slice) = outputs["outputs"]
                .try_extract_tensor::<f32>()
                .map_err(|e| format!("parakeet encoder outputs extract: {e}"))?;
            let (_, enc_lens) = outputs["encoded_lengths"]
                .try_extract_tensor::<i64>()
                .map_err(|e| format!("parakeet encoded_lengths extract: {e}"))?;

            let dims: Vec<usize> = enc_shape.iter().map(|&d| d as usize).collect();
            if dims.len() != 3 || dims[1] != ENCODER_DIM {
                return Err(format!("unexpected parakeet encoder output shape: {dims:?}"));
            }
            let total_t = dims[2];
            let valid_t =
                (enc_lens.first().copied().unwrap_or(total_t as i64) as usize).min(total_t);
            (enc_slice.to_vec(), total_t, valid_t)
        };

        // 2. Greedy TDT decoding over encoder frames 0..enc_len with zero per-step heap clones.
        let vocab_size = self.vocab.len();
        let mut emitted: Vec<usize> = Vec::with_capacity(64);
        let mut scratch = self
            .scratch
            .lock()
            .map_err(|_| "parakeet scratch lock poisoned".to_string())?;
        scratch.reset(self.blank_id);

        let mut dec = self
            .decoder_joint
            .lock()
            .map_err(|_| "parakeet decoder lock poisoned".to_string())?;

        let mut t = 0usize;
        while t < enc_len {
            // Slice encoder_outputs[0, :, t] into pre-allocated [1, 1024, 1] buffer.
            for c in 0..ENCODER_DIM {
                scratch.frame_vec[c] = enc_data[c * enc_frames + t];
            }

            let mut emitted_at_t = 0usize;
            loop {
                let (token_id, step, next_s1_copy, next_s2_copy) = {
                    let enc_step = TensorRef::<f32>::from_array_view((
                        [1usize, ENCODER_DIM, 1usize],
                        &scratch.frame_vec[..],
                    ))
                    .map_err(|e| format!("parakeet dec enc_step: {e}"))?;
                    let targets = TensorRef::<i32>::from_array_view((
                        [1usize, 1usize],
                        &scratch.target_buf[..],
                    ))
                    .map_err(|e| format!("parakeet dec targets: {e}"))?;
                    let target_len = TensorRef::<i32>::from_array_view((
                        [1usize],
                        &scratch.target_len_buf[..],
                    ))
                    .map_err(|e| format!("parakeet dec target_length: {e}"))?;
                    let s1 = TensorRef::<f32>::from_array_view((
                        [DECODER_LAYERS, 1usize, DECODER_HIDDEN],
                        &scratch.state_1[..],
                    ))
                    .map_err(|e| format!("parakeet dec state1: {e}"))?;
                    let s2 = TensorRef::<f32>::from_array_view((
                        [DECODER_LAYERS, 1usize, DECODER_HIDDEN],
                        &scratch.state_2[..],
                    ))
                    .map_err(|e| format!("parakeet dec state2: {e}"))?;

                    let outputs = dec
                        .run(ort::inputs! {
                            "encoder_outputs" => enc_step,
                            "targets" => targets,
                            "target_length" => target_len,
                            "input_states_1" => s1,
                            "input_states_2" => s2,
                        })
                        .map_err(|e| format!("parakeet decoder run: {e}"))?;

                    let (_, logits) = outputs["outputs"]
                        .try_extract_tensor::<f32>()
                        .map_err(|e| format!("parakeet dec logits: {e}"))?;
                    if logits.len() < vocab_size + TDT_DURATIONS.len() {
                        return Err(format!("parakeet logits too short: {}", logits.len()));
                    }

                    let token_id = argmax(&logits[..vocab_size]);
                    let dur_idx = argmax(&logits[vocab_size..vocab_size + TDT_DURATIONS.len()]);
                    let step = TDT_DURATIONS[dur_idx];

                    let (s1_opt, s2_opt) = if token_id as i32 != self.blank_id {
                        let (_, ns1) = outputs["output_states_1"]
                            .try_extract_tensor::<f32>()
                            .map_err(|e| format!("parakeet dec out_s1: {e}"))?;
                        let (_, ns2) = outputs["output_states_2"]
                            .try_extract_tensor::<f32>()
                            .map_err(|e| format!("parakeet dec out_s2: {e}"))?;
                        (Some(ns1.to_vec()), Some(ns2.to_vec()))
                    } else {
                        (None, None)
                    };
                    (token_id, step, s1_opt, s2_opt)
                };

                if token_id as i32 != self.blank_id {
                    emitted.push(token_id);
                    scratch.target_buf[0] = token_id as i32;
                    if let Some(ns1) = next_s1_copy {
                        if ns1.len() == scratch.state_1.len() {
                            scratch.state_1.copy_from_slice(&ns1);
                        }
                    }
                    if let Some(ns2) = next_s2_copy {
                        if ns2.len() == scratch.state_2.len() {
                            scratch.state_2.copy_from_slice(&ns2);
                        }
                    }
                    emitted_at_t += 1;
                    if step > 0 {
                        t += step;
                        break;
                    }
                    if emitted_at_t >= MAX_SYMBOLS_PER_STEP {
                        t += 1;
                        break;
                    }
                } else {
                    t += step.max(1);
                    break;
                }
            }
        }

        let text = decode_tokens(&self.vocab, &emitted);
        Ok(SttResult {
            text,
            latency_ms: t0.elapsed().as_secs_f64() * 1000.0,
            audio_duration_ms,
            engine: engine_label,
            token_count: emitted.len(),
        })
    }
}

fn resolve_model_files(dir: &Path) -> Option<(PathBuf, PathBuf, String)> {
    if !dir.join("vocab.txt").is_file() {
        return None;
    }
    let int8_enc = dir.join("encoder-model.int8.onnx");
    let int8_dec = dir.join("decoder_joint-model.int8.onnx");
    if int8_enc.is_file() && int8_dec.is_file() {
        return Some((int8_enc, int8_dec, "int8".to_string()));
    }
    let fp32_enc = dir.join("encoder-model.onnx");
    let fp32_dec = dir.join("decoder_joint-model.onnx");
    if fp32_enc.is_file() && fp32_dec.is_file() {
        return Some((fp32_enc, fp32_dec, "fp32".to_string()));
    }
    None
}

fn is_valid_parakeet_dir(dir: &Path) -> bool {
    resolve_model_files(dir).is_some()
}

fn load_vocab(path: &Path) -> Result<(Vec<String>, i32), String> {
    let raw = fs::read_to_string(path).map_err(|e| format!("read vocab {}: {e}", path.display()))?;
    let mut pairs: Vec<(usize, String)> = Vec::with_capacity(8200);
    let mut blank_id: Option<i32> = None;

    for (line_idx, line) in raw.lines().enumerate() {
        if line.is_empty() {
            continue;
        }
        if let Some((tok, id_str)) = line.rsplit_once(' ') {
            if let Ok(id) = id_str.trim().parse::<usize>() {
                if tok == "<blk>" {
                    blank_id = Some(id as i32);
                }
                pairs.push((id, tok.to_string()));
                continue;
            }
        }
        if line == "<blk>" {
            blank_id = Some(line_idx as i32);
        }
        pairs.push((line_idx, line.to_string()));
    }

    if pairs.is_empty() {
        return Err("parakeet vocab.txt is empty".to_string());
    }
    let max_id = pairs.iter().map(|(id, _)| *id).max().unwrap_or(0);
    let mut vocab = vec![String::new(); max_id + 1];
    for (id, tok) in pairs {
        vocab[id] = tok;
    }
    let blank = blank_id.unwrap_or((vocab.len() - 1) as i32);
    Ok((vocab, blank))
}

fn argmax(slice: &[f32]) -> usize {
    let mut best_idx = 0usize;
    let mut best_val = f32::NEG_INFINITY;
    for (i, &v) in slice.iter().enumerate() {
        if v > best_val {
            best_val = v;
            best_idx = i;
        }
    }
    best_idx
}

fn decode_tokens(vocab: &[String], ids: &[usize]) -> String {
    let mut raw = String::new();
    for &id in ids {
        let Some(tok) = vocab.get(id) else { continue };
        if tok.is_empty()
            || tok == "<blk>"
            || tok == "<unk>"
            || tok == "<pad>"
            || (tok.starts_with("<|") && tok.ends_with("|>"))
        {
            continue;
        }
        raw.push_str(tok);
    }
    raw.replace('▁', " ").trim().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sentencepiece_decode_strips_specials_and_normalizes_spaces() {
        let vocab = vec![
            "<unk>".to_string(),
            "<|endoftext|>".to_string(),
            "▁hello".to_string(),
            "▁world".to_string(),
            "!".to_string(),
            "<blk>".to_string(),
        ];
        assert_eq!(decode_tokens(&vocab, &[2, 3, 4, 5, 1]), "hello world!");
    }

    #[test]
    fn static_coreml_buckets_and_int8_preferred_discovery() {
        assert_eq!(select_static_bucket_ms(500), 2000);
        assert_eq!(select_static_bucket_ms(2000), 2000);
        assert_eq!(select_static_bucket_ms(2500), 4000);
        assert_eq!(select_static_bucket_ms(7900), 8000);
        assert_eq!(select_static_bucket_ms(9000), 12000);
        assert_eq!(select_static_bucket_ms(30000), 12000);

        // On this Mac, discover_dir() must prefer the 636 MB INT8 dir over 2.37 GB FP32 cache.
        if let Some(dir) = ParakeetSttEngine::discover_dir() {
            if dir.to_string_lossy().contains("parakeet-tdt-0.6b-v3-int8") {
                let (_, _, q) = resolve_model_files(&dir).unwrap();
                assert_eq!(q, "int8");
            }
        }
    }
}
