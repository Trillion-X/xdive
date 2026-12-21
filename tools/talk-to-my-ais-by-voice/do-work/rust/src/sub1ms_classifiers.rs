//! Zero-extra-dependency sub-1ms CPU turn feature extractors, slop lexical linear classifier,
//! zero-copy mmap safetensors WordPiece embedder, and Tier-2 escalation payload helpers.
//!
//! Full Rust port of `server/sub1ms_classifiers.py`:
//! - Exact 22-feature `extract_slop_features` + 16-feature `extract_turn_features`.
//! - Pure-Rust TF-IDF (word 1..3 + char_wb 3..5) + 22 voice-law features `SlopLinearModel`
//!   loading `read-data/models/slop_lexical_linear.json` (sub-0.3 ms inference!).
//! - Zero-copy `memmap2` `ZeroDepPotion32M` reading `tokenizer.json` + `model.safetensors`
//!   (F32 and IEEE-754 F16 supported natively!).
//! - Tier-2 Splash escalation request builder & response parser.

use crate::error::VoiceDeskError;
use memmap2::Mmap;
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::fs::File;
use std::path::Path;
use std::sync::OnceLock;
use std::time::Instant;

struct FeatureRegexes {
    url: Regex,
    time: Regex,
    emdash: Regex,
    list: Regex,
    colon_reveal: Regex,
    numbering: Regex,
    makers_leak: Regex,
    third_person_jibran: Regex,
    ai_filler: Regex,
    hedge: Regex,
    contraction: Regex,
    casual_short: Regex,
    word_alnum: Regex,
    sentence_end: Regex,
    formal_uncontracted: Regex,
    period_end: Regex,
    wake_start: Regex,
    wake_any: Regex,
    imperative_start: Regex,
    audience: Regex,
    monologue: Regex,
    interrupt_hard: Regex,
    stop_imperative: Regex,
    you_your: Regex,
    i_me: Regex,
    can_you: Regex,
    narrative_stop: Regex,
    word_token: Regex,
    basic_wordpiece: Regex,
}

fn regexes() -> &'static FeatureRegexes {
    static RE: OnceLock<FeatureRegexes> = OnceLock::new();
    RE.get_or_init(|| FeatureRegexes {
        url: Regex::new(r"https?://\S+").unwrap(),
        time: Regex::new(r"\b\d{1,2}:\d{2}\b").unwrap(),
        emdash: Regex::new(r"—|\s–\s|\s--\s").unwrap(),
        list: Regex::new(r"(?m)(^|\n)\s*([-•*]|\d+[.)])\s").unwrap(),
        colon_reveal: Regex::new(r#"(^|[.!?\n]\s*)[A-Za-z0-9'"(),\-\s]{2,42}:\s"#).unwrap(),
        numbering: Regex::new(r"(?im)(^|\n)\s*(\d+[.)](\s|$)|#\d+\b|step \d+\b)").unwrap(),
        makers_leak: Regex::new(
            r"(?i)\b(this|that|the|a|new|old|earlier|previous|latest|final|updated|revised)\s+(version|draft|render|re-?cut|re-?edit|script|clip|recording|footage|prompt|batch)\b|\b(voice-?over|b-?roll|a-?roll|stock clip)\b",
        )
        .unwrap(),
        third_person_jibran: Regex::new(r"(?i)\bjibran(\s+akhtar)?\b").unwrap(),
        ai_filler: Regex::new(
            r"(?i)\b(furthermore|moreover|additionally|in conclusion|delve|tapestry|landscape|leverage|cutting-edge|unlock|seamless|seamlessly|elevate|comprehensive|paradigm|robust|streamline|synergy|it'?s worth noting|i believe it is|quite inexpensive|i will let you know|please let me know if|hope this helps|thank you for reaching out|happy to help|feel free to|certainly|absolutely)\b",
        )
        .unwrap(),
        hedge: Regex::new(
            r"(?i)\b(perhaps|arguably|potentially|might consider|it seems that|may vary|generally speaking|somewhat|relatively|fairly|could potentially|in many cases)\b",
        )
        .unwrap(),
        contraction: Regex::new(
            r"(?i)\b(i'm|i'll|don't|can't|won't|it's|that's|we're|you're|didn't|isn't|let's|gonna|wanna|kinda|lyk|tbh|lol|rn|im|dont|cant|ill)\b",
        )
        .unwrap(),
        casual_short: Regex::new(
            r"(?i)\b(yeah|yep|nah|hey|yo|bro|haha|lol|omg|btw|idk|tbh|gonna|wanna|super|pretty sure|sounds good)\b",
        )
        .unwrap(),
        word_alnum: Regex::new(r"[A-Za-z0-9']+").unwrap(),
        sentence_end: Regex::new(r"[.!?]+").unwrap(),
        formal_uncontracted: Regex::new(
            r"(?i)\b(i am|i will|do not|cannot|it is|that is|we are|you are)\b",
        )
        .unwrap(),
        period_end: Regex::new(r"\.\s*$").unwrap(),
        wake_start: Regex::new(r"(?i)^\s*(hey\s+|yo\s+|ok(ay)?\s+)?(xdive|assistant)\b").unwrap(),
        wake_any: Regex::new(r"(?i)\b(xdive|assistant)\b").unwrap(),
        imperative_start: Regex::new(
            r"(?i)^\s*(hey\s+xdive[\s,]+|xdive[\s,]+|can you\s+|could you\s+|please\s+)?(open|close|scroll|click|switch|pull up|check|search|find|type|paste|copy|run|mute|zoom|minimize|maximize|move|navigate|read|summarize|grab|set|draft|go back|look at|pause|play|take a screenshot)\b",
        )
        .unwrap(),
        audience: Regex::new(
            r"(?i)\b(chat|guys|everybody|everyone|viewers|folks|stream|livestream|comments|subscribe|like button|superchat|twitch|youtube|watch closely|watching|shoutout|drop a|welcome back|welcome in|audience|replay|pinned link)\b",
        )
        .unwrap(),
        monologue: Regex::new(
            r"(?i)\b(hmm+|uh+|take (one|two|three|four|five|\d+)|let me think|to myself|rehearse|rolling camera|b-?roll|a-?roll|honestly|i wonder|i thought|i used to|man i|good grief|my coffee|my notebook|redo that|one more time|talking straight to camera|wait a second|wait a minute)\b",
        )
        .unwrap(),
        interrupt_hard: Regex::new(
            r"(?i)\b(abort|halt|freeze|barge in|shut it down|shut up|kill that|kill the|cut it off|back off|don'?t click|do not click|don'?t send|do not send|don'?t run|do not run|don'?t touch|don'?t push|don'?t submit|do not submit|don'?t confirm|don'?t overwrite|don'?t publish|don'?t archive|don'?t close)\b",
        )
        .unwrap(),
        stop_imperative: Regex::new(
            r"(?i)(^\s*(whoa\s+|wait\s+|hold on[\s,]+|no[\s,]+|hey[\s,]+|xdive[\s,]+)*(stop|cancel|abort|freeze|halt|quit|hold it|hold everything)\b)|\b(cancel that|cancel everything|cancel the|stop talking|stop right now|stop right there|stop everything|stop executing|stop running|stop clicking|right now!|immediately!)\b",
        )
        .unwrap(),
        you_your: Regex::new(r"(?i)\b(you|your)\b").unwrap(),
        i_me: Regex::new(r"(?i)\b(i|i'm|my|myself)\b").unwrap(),
        can_you: Regex::new(r"(?i)\b(can|could) you\b").unwrap(),
        narrative_stop: Regex::new(r"(?i)\b(to stop|said stop|stopped|stopping)\b").unwrap(),
        word_token: Regex::new(r"\b\w\w+\b").unwrap(),
        basic_wordpiece: Regex::new(r"[a-z0-9]+|[^\s\w]").unwrap(),
    })
}

/// Exact 22-element voice-law slop feature vector matching `sub1ms_classifiers.py`.
pub fn extract_slop_features(text: &str) -> [f32; 22] {
    let re = regexes();
    let t = text.trim();
    let t_no_url_1 = re.url.replace_all(t, "");
    let t_no_url = re.time.replace_all(&t_no_url_1, "");
    let words: Vec<&str> = re.word_alnum.find_iter(t).map(|m| m.as_str()).collect();
    let n_words = words.len().max(1) as f64;
    let n_chars = t.chars().count().max(1) as f64;

    let caps_start = if t.chars().next().map(|c| c.is_uppercase()).unwrap_or(false) {
        1.0
    } else {
        0.0
    };
    let period_end = if re.period_end.is_match(t) { 1.0 } else { 0.0 };
    let em_dash = re.emdash.find_iter(t).count() as f64;
    let colon_cnt = t_no_url.matches(':').count() as f64;
    let colon_reveal = if re.colon_reveal.is_match(&t_no_url) {
        1.0
    } else {
        0.0
    };
    let semicolon_cnt = t.matches(';').count() as f64;
    let excl_cnt = t.matches('!').count() as f64;
    let newlines = t.matches('\n').count() as f64;
    let has_list = if re.list.is_match(t) { 1.0 } else { 0.0 };
    let has_num = if re.numbering.is_match(t) { 1.0 } else { 0.0 };
    let makers_leak = re.makers_leak.find_iter(t).count() as f64;
    let third_jibran = re.third_person_jibran.find_iter(t).count() as f64;
    let ai_filler = re.ai_filler.find_iter(t).count() as f64;
    let hedge = re.hedge.find_iter(t).count() as f64;
    let contractions = (re.contraction.find_iter(t).count() as f64) / n_words;
    let casual = (re.casual_short.find_iter(t).count() as f64) / n_words;
    let avg_word_len =
        (words.iter().map(|w| w.chars().count()).sum::<usize>() as f64) / n_words;
    let upper_ratio = (t.chars().filter(|c| c.is_uppercase()).count() as f64) / n_chars;
    let punct_ratio = (t
        .chars()
        .filter(|c| matches!(c, '.' | ',' | ';' | ':' | '!' | '?' | '—' | '-'))
        .count() as f64)
        / n_chars;
    let log_len = n_chars.ln_1p();
    let sentences = re.sentence_end.find_iter(t).count().max(1) as f64;
    let words_per_sent = n_words / sentences;
    let formal_uncontracted = (re.formal_uncontracted.find_iter(t).count() as f64) / n_words;

    [
        caps_start as f32,
        period_end as f32,
        em_dash as f32,
        colon_cnt as f32,
        colon_reveal as f32,
        semicolon_cnt as f32,
        excl_cnt as f32,
        newlines as f32,
        has_list as f32,
        has_num as f32,
        makers_leak as f32,
        third_jibran as f32,
        ai_filler as f32,
        hedge as f32,
        contractions as f32,
        casual as f32,
        avg_word_len as f32,
        upper_ratio as f32,
        punct_ratio as f32,
        log_len as f32,
        words_per_sent as f32,
        formal_uncontracted as f32,
    ]
}

/// Exact 16-element turn classification feature vector matching `sub1ms_classifiers.py`.
pub fn extract_turn_features(text: &str) -> [f32; 16] {
    let re = regexes();
    let t = text.trim();
    let words_cnt = re.word_alnum.find_iter(t).count();
    let n_words = words_cnt.max(1) as f64;

    let wake_start = if re.wake_start.is_match(t) { 1.0 } else { 0.0 };
    let wake_any = if re.wake_any.is_match(t) { 1.0 } else { 0.0 };
    let wake_mid = if wake_any > 0.0 && wake_start == 0.0 {
        1.0
    } else {
        0.0
    };
    let imp_start = if re.imperative_start.is_match(t) {
        1.0
    } else {
        0.0
    };
    let aud_cnt = re.audience.find_iter(t).count() as f64;
    let mono_cnt = re.monologue.find_iter(t).count() as f64;
    let int_hard = re.interrupt_hard.find_iter(t).count() as f64;
    let stop_imp = re.stop_imperative.find_iter(t).count() as f64;
    let excl = t.matches('!').count() as f64;
    let qmark = t.matches('?').count() as f64;
    let ellipsis = if t.contains("...") { 1.0 } else { 0.0 };
    let has_you = (re.you_your.find_iter(t).count() as f64) / n_words;
    let has_i_me = (re.i_me.find_iter(t).count() as f64) / n_words;
    let has_can_you = if re.can_you.is_match(t) { 1.0 } else { 0.0 };
    let narrative_stop = if re.narrative_stop.is_match(t) {
        1.0
    } else {
        0.0
    };
    let log_words = (n_words).ln_1p();

    [
        wake_start as f32,
        wake_any as f32,
        wake_mid as f32,
        imp_start as f32,
        aud_cnt as f32,
        mono_cnt as f32,
        int_hard as f32,
        stop_imp as f32,
        excl as f32,
        qmark as f32,
        ellipsis as f32,
        has_you as f32,
        has_i_me as f32,
        has_can_you as f32,
        narrative_stop as f32,
        log_words as f32,
    ]
}

#[derive(Debug, Clone, Deserialize)]
pub struct SlopLinearModel {
    #[serde(default = "default_word_ngram")]
    pub word_ngram_range: [usize; 2],
    #[serde(default = "default_char_ngram")]
    pub char_ngram_range: [usize; 2],
    #[serde(default = "default_true")]
    pub word_sublinear_tf: bool,
    #[serde(default = "default_true")]
    pub char_sublinear_tf: bool,
    pub word_weights: HashMap<String, f64>,
    pub word_idf: HashMap<String, f64>,
    pub char_weights: HashMap<String, f64>,
    pub char_idf: HashMap<String, f64>,
    pub struct_mean: Vec<f64>,
    pub struct_scale: Vec<f64>,
    pub struct_weights: Vec<f64>,
    pub intercept: f64,
    #[serde(default = "default_slop_threshold")]
    pub threshold: f64,
}

fn default_word_ngram() -> [usize; 2] { [1, 3] }
fn default_char_ngram() -> [usize; 2] { [3, 5] }
fn default_true() -> bool { true }
fn default_slop_threshold() -> f64 { 0.55 }

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SlopScore {
    pub is_slop: bool,
    pub prob: f64,
    pub latency_ms: f64,
    pub threshold: f64,
}

fn tfidf_dot(
    counts: &HashMap<String, usize>,
    idf: &HashMap<String, f64>,
    weights: &HashMap<String, f64>,
    sublinear: bool,
) -> f64 {
    if counts.is_empty() {
        return 0.0;
    }
    let mut sq_norm = 0.0f64;
    let mut dot = 0.0f64;
    for (tok, &c) in counts {
        let Some(&iv) = idf.get(tok) else {
            continue;
        };
        let tf = if sublinear {
            1.0 + (c as f64).ln()
        } else {
            c as f64
        };
        let val = tf * iv;
        sq_norm += val * val;
        if let Some(&w) = weights.get(tok) {
            dot += val * w;
        }
    }
    if sq_norm <= 0.0 {
        0.0
    } else {
        dot / sq_norm.sqrt()
    }
}

impl SlopLinearModel {
    pub fn load_from_path(path: impl AsRef<Path>) -> Result<Self, VoiceDeskError> {
        let raw = std::fs::read_to_string(path.as_ref()).map_err(|e| VoiceDeskError::Io {
            message: format!("failed to read {}: {e}", path.as_ref().display()),
        })?;
        serde_json::from_str(&raw).map_err(|e| VoiceDeskError::InvalidJson {
            message: e.to_string(),
        })
    }

    pub fn score(&self, text: &str, threshold_override: Option<f64>) -> SlopScore {
        let t0 = Instant::now();
        let re = regexes();
        let low = text.to_lowercase();

        let wtoks: Vec<&str> = re.word_token.find_iter(&low).map(|m| m.as_str()).collect();
        let mut w_counts: HashMap<String, usize> = HashMap::new();
        let [w_min, w_max] = self.word_ngram_range;
        for n in w_min..=w_max {
            if n == 0 || wtoks.len() < n {
                continue;
            }
            for i in 0..=(wtoks.len() - n) {
                let gram = wtoks[i..i + n].join(" ");
                *w_counts.entry(gram).or_insert(0) += 1;
            }
        }

        let mut c_counts: HashMap<String, usize> = HashMap::new();
        let [c_min, c_max] = self.char_ngram_range;
        for word in low.split_whitespace() {
            let padded = format!(" {word} ");
            let chars: Vec<char> = padded.chars().collect();
            for n in c_min..=c_max {
                if n == 0 || chars.len() < n {
                    continue;
                }
                for i in 0..=(chars.len() - n) {
                    let gram: String = chars[i..i + n].iter().collect();
                    *c_counts.entry(gram).or_insert(0) += 1;
                }
            }
        }

        let mut z = self.intercept;
        z += tfidf_dot(&w_counts, &self.word_idf, &self.word_weights, self.word_sublinear_tf);
        z += tfidf_dot(&c_counts, &self.char_idf, &self.char_weights, self.char_sublinear_tf);

        let sf = extract_slop_features(text);
        for (i, &val) in sf.iter().enumerate() {
            if i < self.struct_mean.len()
                && i < self.struct_scale.len()
                && i < self.struct_weights.len()
            {
                let scale = if self.struct_scale[i] == 0.0 {
                    1.0
                } else {
                    self.struct_scale[i]
                };
                let norm_v = ((val as f64) - self.struct_mean[i]) / scale;
                z += norm_v * self.struct_weights[i];
            }
        }

        let prob = 1.0 / (1.0 + (-z.clamp(-30.0, 30.0)).exp());
        let thr = threshold_override.unwrap_or(self.threshold);
        SlopScore {
            is_slop: prob >= thr,
            prob,
            latency_ms: t0.elapsed().as_secs_f64() * 1000.0,
            threshold: thr,
        }
    }
}

/// IEEE-754 binary16 -> f32 conversion (zero extra crates).
fn f16_to_f32(bits: u16) -> f32 {
    let sign = ((bits & 0x8000) as u32) << 16;
    let exp = ((bits >> 10) & 0x1F) as u32;
    let frac = (bits & 0x03FF) as u32;
    let out_bits = if exp == 0 {
        if frac == 0 {
            sign
        } else {
            let mut m = frac;
            let mut e = 127 - 14;
            while (m & 0x0400) == 0 {
                m <<= 1;
                e -= 1;
            }
            m &= 0x03FF;
            sign | (e << 23) | (m << 13)
        }
    } else if exp == 31 {
        sign | 0x7F80_0000 | (frac << 13)
    } else {
        sign | ((exp + (127 - 15)) << 23) | (frac << 13)
    };
    f32::from_bits(out_bits)
}

/// Zero-copy mmap Potion-32M static embedder + WordPiece tokenizer.
pub struct ZeroDepPotion32M {
    pub vocab: HashMap<String, usize>,
    pub unk_id: usize,
    mmap: Mmap,
    data_offset: usize,
    pub rows: usize,
    pub dim: usize,
    is_f16: bool,
}

impl ZeroDepPotion32M {
    pub fn load(snapshot_dir: impl AsRef<Path>) -> Result<Self, VoiceDeskError> {
        let dir = snapshot_dir.as_ref();
        let tok_raw = std::fs::read_to_string(dir.join("tokenizer.json")).map_err(|e| {
            VoiceDeskError::Io {
                message: format!("read tokenizer.json: {e}"),
            }
        })?;
        let tok_val: Value = serde_json::from_str(&tok_raw).map_err(|e| {
            VoiceDeskError::InvalidJson {
                message: e.to_string(),
            }
        })?;
        let mut vocab = HashMap::new();
        if let Some(map) = tok_val
            .get("model")
            .and_then(|m| m.get("vocab"))
            .and_then(|v| v.as_object())
        {
            for (k, v) in map {
                if let Some(id) = v.as_u64() {
                    vocab.insert(k.clone(), id as usize);
                }
            }
        }
        let unk_id = *vocab.get("[UNK]").unwrap_or(&100);

        let st_file = File::open(dir.join("model.safetensors")).map_err(|e| VoiceDeskError::Io {
            message: format!("open model.safetensors: {e}"),
        })?;
        let mmap = unsafe { Mmap::map(&st_file) }.map_err(|e| VoiceDeskError::Io {
            message: format!("mmap model.safetensors: {e}"),
        })?;
        if mmap.len() < 8 {
            return Err(VoiceDeskError::InvalidConfig {
                field: "model.safetensors".to_string(),
                reason: "file too short".to_string(),
            });
        }
        let hdr_len_u64 = u64::from_le_bytes(mmap[0..8].try_into().map_err(|_| {
            VoiceDeskError::InvalidConfig {
                field: "model.safetensors".to_string(),
                reason: "header slice mismatch".to_string(),
            }
        })?);
        let hdr_len = usize::try_from(hdr_len_u64).map_err(|_| VoiceDeskError::InvalidConfig {
            field: "model.safetensors".to_string(),
            reason: "header length exceeds address space".to_string(),
        })?;
        let hdr_end = 8usize
            .checked_add(hdr_len)
            .ok_or_else(|| VoiceDeskError::InvalidConfig {
                field: "model.safetensors".to_string(),
                reason: "header length overflow".to_string(),
            })?;
        if hdr_end > mmap.len() {
            return Err(VoiceDeskError::InvalidConfig {
                field: "model.safetensors".to_string(),
                reason: "invalid header length".to_string(),
            });
        }
        let hdr: Value = serde_json::from_slice(&mmap[8..hdr_end]).map_err(|e| {
            VoiceDeskError::InvalidJson {
                message: e.to_string(),
            }
        })?;
        let emb_meta = hdr
            .get("embeddings")
            .ok_or_else(|| VoiceDeskError::InvalidConfig {
                field: "embeddings".to_string(),
                reason: "missing embeddings tensor in safetensors".to_string(),
            })?;
        let is_f16 = emb_meta.get("dtype").and_then(|v| v.as_str()) == Some("F16");
        let start_u64 = emb_meta
            .get("data_offsets")
            .and_then(|v| v.get(0))
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        let start = usize::try_from(start_u64).map_err(|_| VoiceDeskError::InvalidConfig {
            field: "embeddings.data_offsets".to_string(),
            reason: "data offset exceeds address space".to_string(),
        })?;
        let data_offset = hdr_end
            .checked_add(start)
            .ok_or_else(|| VoiceDeskError::InvalidConfig {
                field: "embeddings.data_offsets".to_string(),
                reason: "data_offset overflow".to_string(),
            })?;
        if data_offset > mmap.len() {
            return Err(VoiceDeskError::InvalidConfig {
                field: "embeddings.data_offsets".to_string(),
                reason: "data_offset beyond end of safetensors file".to_string(),
            });
        }
        let rows_u64 = emb_meta
            .get("shape")
            .and_then(|v| v.get(0))
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        let dim_u64 = emb_meta
            .get("shape")
            .and_then(|v| v.get(1))
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        let rows = usize::try_from(rows_u64).map_err(|_| VoiceDeskError::InvalidConfig {
            field: "embeddings.shape[0]".to_string(),
            reason: "rows exceeds address space".to_string(),
        })?;
        let dim = usize::try_from(dim_u64).map_err(|_| VoiceDeskError::InvalidConfig {
            field: "embeddings.shape[1]".to_string(),
            reason: "dim exceeds address space".to_string(),
        })?;

        Ok(Self {
            vocab,
            unk_id,
            mmap,
            data_offset,
            rows,
            dim,
            is_f16,
        })
    }

    pub fn tokenize(&self, text: &str) -> Vec<usize> {
        let re = regexes();
        let low = text.to_lowercase();
        let mut ids = Vec::new();
        for m in re.basic_wordpiece.find_iter(&low) {
            let tok = m.as_str();
            if let Some(&id) = self.vocab.get(tok) {
                ids.push(id);
                continue;
            }
            let chars: Vec<char> = tok.chars().collect();
            let n = chars.len();
            let mut start = 0usize;
            let mut sub_ids = Vec::new();
            let mut bad = false;
            while start < n {
                let mut end = n;
                let mut found = None;
                while start < end {
                    let sub: String = chars[start..end].iter().collect();
                    let piece = if start == 0 { sub } else { format!("##{sub}") };
                    if let Some(&vid) = self.vocab.get(&piece) {
                        found = Some(vid);
                        break;
                    }
                    end -= 1;
                }
                if let Some(vid) = found {
                    sub_ids.push(vid);
                    start = end;
                } else {
                    bad = true;
                    break;
                }
            }
            if bad {
                ids.push(self.unk_id);
            } else {
                ids.extend(sub_ids);
            }
        }
        ids
    }

    fn read_row(&self, id: usize, dst: &mut [f32]) {
        if id >= self.rows || self.dim == 0 || dst.len() < self.dim {
            return;
        }
        let elem_bytes: usize = if self.is_f16 { 2 } else { 4 };
        let Some(row_bytes) = self.dim.checked_mul(elem_bytes) else {
            return;
        };
        let Some(row_offset) = id.checked_mul(row_bytes) else {
            return;
        };
        let Some(base) = self.data_offset.checked_add(row_offset) else {
            return;
        };
        let Some(end) = base.checked_add(row_bytes) else {
            return;
        };
        if end > self.mmap.len() {
            return;
        }
        if self.is_f16 {
            for j in 0..self.dim {
                let o = base + j * 2;
                let bits = u16::from_le_bytes([self.mmap[o], self.mmap[o + 1]]);
                dst[j] += f16_to_f32(bits);
            }
        } else {
            for j in 0..self.dim {
                let o = base + j * 4;
                let v = f32::from_le_bytes([
                    self.mmap[o],
                    self.mmap[o + 1],
                    self.mmap[o + 2],
                    self.mmap[o + 3],
                ]);
                dst[j] += v;
            }
        }
    }

    pub fn encode_mean_prefix(&self, text: &str) -> Vec<f32> {
        let ids = self.tokenize(text);
        if ids.is_empty() || self.dim == 0 {
            return vec![0.0; self.dim * 2];
        }
        let mut mean_v = vec![0.0f32; self.dim];
        for &id in &ids {
            self.read_row(id, &mut mean_v);
        }
        let inv = 1.0 / (ids.len() as f32);
        for x in &mut mean_v {
            *x *= inv;
        }
        let n = mean_v.iter().map(|x| x * x).sum::<f32>().sqrt();
        if n > 1e-8 {
            for x in &mut mean_v {
                *x /= n;
            }
        }

        let pref_cnt = ids.len().min(6);
        let mut pref_v = vec![0.0f32; self.dim];
        for &id in &ids[..pref_cnt] {
            self.read_row(id, &mut pref_v);
        }
        let pinv = 1.0 / (pref_cnt as f32);
        for x in &mut pref_v {
            *x *= pinv;
        }
        let pn = pref_v.iter().map(|x| x * x).sum::<f32>().sqrt();
        if pn > 1e-8 {
            for x in &mut pref_v {
                *x /= pn;
            }
        }

        mean_v.extend(pref_v);
        mean_v
    }
}

/// Build the Tier-2 Splash escalation JSON request body (model & options open DATA, never hardcoded).
pub fn build_splash_escalation_request(
    text: &str,
    model: &str,
    extra_body: Option<&Value>,
) -> Value {
    let mut body = json!({
        "model": model,
        "max_tokens": 12,
        "temperature": 0.0,
        "messages": [
            {
                "role": "system",
                "content": "Classify the spoken line into exactly one token: answer_now, real_work, or stay_quiet. Reply with only that single token."
            },
            {"role": "user", "content": text}
        ]
    });
    if let Some(extra) = extra_body.and_then(|v| v.as_object()) {
        if let Some(obj) = body.as_object_mut() {
            for (k, v) in extra {
                obj.insert(k.clone(), v.clone());
            }
        }
    } else if let Some(obj) = body.as_object_mut() {
        obj.insert(
            "chat_template_kwargs".to_string(),
            json!({"enable_thinking": false}),
        );
        obj.insert("reasoning_effort".to_string(), Value::String("low".to_string()));
    }
    body
}

pub fn parse_splash_escalation_response(resp: &Value) -> Option<&'static str> {
    let content = resp
        .get("choices")?
        .get(0)?
        .get("message")?
        .get("content")?
        .as_str()?
        .trim()
        .to_lowercase();
    if content.contains("stay_quiet") {
        Some("stay_quiet")
    } else if content.contains("answer") {
        Some("answer now")
    } else if content.contains("real") {
        Some("real work")
    } else {
        None
    }
}

/// Pure-Rust softmax + margin turn classifier (`sub1ms_classifiers.py` `classify_turn` parity).
#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct TurnLinearModel {
    pub labels: Vec<String>,
    /// Matrix `[num_classes][feature_dim]`
    pub weights: Vec<Vec<f64>>,
    pub bias: Vec<f64>,
    #[serde(default)]
    pub feature_mean: Vec<f64>,
    #[serde(default)]
    pub feature_scale: Vec<f64>,
    #[serde(default = "default_turn_model_ref")]
    pub model_ref: String,
    #[serde(default = "default_min_margin")]
    pub min_margin: f64,
}

fn default_turn_model_ref() -> String {
    "sub1ms-turn-linear".to_string()
}

fn default_min_margin() -> f64 {
    0.15
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TurnClassification {
    pub label: String,
    pub confidence: f64,
    pub margin: f64,
    pub confident: bool,
    pub probs: HashMap<String, f64>,
    pub latency_ms: f64,
    pub model_ref: String,
}

impl TurnLinearModel {
    pub fn load_from_path(path: impl AsRef<Path>) -> Result<Self, VoiceDeskError> {
        let raw = std::fs::read_to_string(path.as_ref()).map_err(|e| VoiceDeskError::Io {
            message: format!("failed to read turn model {}: {e}", path.as_ref().display()),
        })?;
        let model: Self = serde_json::from_str(&raw).map_err(|e| VoiceDeskError::InvalidJson {
            message: e.to_string(),
        })?;
        model.validate()?;
        Ok(model)
    }

    pub fn validate(&self) -> Result<(), VoiceDeskError> {
        if self.labels.is_empty()
            || self.weights.len() != self.labels.len()
            || self.bias.len() != self.labels.len()
        {
            return Err(VoiceDeskError::InvalidConfig {
                field: "turn_model".to_string(),
                reason: "labels, weights, and bias must be non-empty and matching length".to_string(),
            });
        }
        Ok(())
    }

    /// Classify a turn using optional Potion32M embeddings concatenated with the 16 lexical turn features.
    pub fn classify_turn(
        &self,
        text: &str,
        encoder: Option<&ZeroDepPotion32M>,
    ) -> TurnClassification {
        let t0 = Instant::now();
        let mut x: Vec<f64> = Vec::new();
        if let Some(enc) = encoder {
            x.extend(enc.encode_mean_prefix(text).into_iter().map(|v| v as f64));
        }
        let lexical = extract_turn_features(text);
        x.extend(lexical.iter().map(|&v| v as f64));

        // Optional z-score scaling for the lexical tail or full vector
        if self.feature_mean.len() == x.len() && self.feature_scale.len() == x.len() {
            for i in 0..x.len() {
                let s = self.feature_scale[i];
                if s.is_finite() && s.abs() > 1e-9 {
                    x[i] = (x[i] - self.feature_mean[i]) / s;
                }
            }
        }

        let mut logits = Vec::with_capacity(self.labels.len());
        for (c, w_row) in self.weights.iter().enumerate() {
            let mut acc = self.bias[c];
            for (&w, &xi) in w_row.iter().zip(x.iter()) {
                acc += w * xi;
            }
            logits.push(acc);
        }

        let max_l = logits
            .iter()
            .copied()
            .fold(f64::NEG_INFINITY, f64::max);
        let exps: Vec<f64> = logits.iter().map(|&l| (l - max_l).exp()).collect();
        let sum_exp: f64 = exps.iter().sum::<f64>().max(1e-12);
        let probs_vec: Vec<f64> = exps.into_iter().map(|e| e / sum_exp).collect();

        let mut ranked: Vec<(usize, f64)> = probs_vec.iter().copied().enumerate().collect();
        ranked.sort_by(|a, b| b.1.total_cmp(&a.1));

        let (top_idx, top_p) = ranked.first().copied().unwrap_or((0, 0.0));
        let second_p = ranked.get(1).map(|x| x.1).unwrap_or(0.0);
        let margin = (top_p - second_p).max(0.0);

        let mut probs = HashMap::new();
        for (i, lbl) in self.labels.iter().enumerate() {
            probs.insert(lbl.clone(), (probs_vec[i] * 1_000_000.0).round() / 1_000_000.0);
        }

        let latency_ms = (t0.elapsed().as_secs_f64() * 1000.0 * 1000.0).round() / 1000.0;
        TurnClassification {
            label: self.labels[top_idx].clone(),
            confidence: (top_p * 1_000_000.0).round() / 1_000_000.0,
            margin: (margin * 1_000_000.0).round() / 1_000_000.0,
            confident: margin >= self.min_margin,
            probs,
            latency_ms,
            model_ref: self.model_ref.clone(),
        }
    }
}

/// Concrete Tier-2 synchronous HTTP escalation to a local/configured OpenAI-compatible Splash endpoint.
/// Enforces bounded timeout, zero redirects, and single-token verdict parsing.
pub fn escalate_turn_splash(
    text: &str,
    url: &str,
    model: &str,
    timeout_s: f64,
    extra_body: Option<&Value>,
) -> Result<Option<&'static str>, VoiceDeskError> {
    use std::io::{Read, Write};
    use std::net::{TcpStream, ToSocketAddrs};
    use std::time::Duration;

    let rest = url.trim().strip_prefix("http://").ok_or_else(|| {
        VoiceDeskError::InvalidConfig {
            field: "url".to_string(),
            reason: "escalate_turn_splash expects an http:// endpoint URL".to_string(),
        }
    })?;
    let (authority, path) = match rest.find('/') {
        Some(idx) => (&rest[..idx], &rest[idx..]),
        None => (rest, "/v1/chat/completions"),
    };
    if authority.is_empty() || authority.contains('@') {
        return Err(VoiceDeskError::InvalidConfig {
            field: "url".to_string(),
            reason: "invalid authority".to_string(),
        });
    }
    let addr_str = if authority.contains(':') && !authority.ends_with(']') {
        authority.to_string()
    } else {
        format!("{authority}:80")
    };
    let sock_addr = addr_str
        .to_socket_addrs()
        .map_err(|e| VoiceDeskError::Io {
            message: format!("resolve {addr_str}: {e}"),
        })?
        .next()
        .ok_or_else(|| VoiceDeskError::Io {
            message: format!("no socket address for {addr_str}"),
        })?;

    let clamped_s = if timeout_s.is_finite() {
        timeout_s.clamp(0.1, 30.0)
    } else {
        3.0
    };
    let timeout = Duration::from_secs_f64(clamped_s);

    let body = serde_json::to_vec(&build_splash_escalation_request(text, model, extra_body))
        .map_err(|e| VoiceDeskError::InvalidJson {
            message: e.to_string(),
        })?;
    let req_head = format!(
        "POST {path} HTTP/1.1\r\nHost: {authority}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    let mut req_buf = Vec::with_capacity(req_head.len() + body.len());
    req_buf.extend_from_slice(req_head.as_bytes());
    req_buf.extend_from_slice(&body);

    let mut stream = TcpStream::connect_timeout(&sock_addr, timeout.min(Duration::from_secs(3)))
        .map_err(|e| VoiceDeskError::Io {
            message: format!("connect {addr_str}: {e}"),
        })?;
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));
    stream.write_all(&req_buf).map_err(|e| VoiceDeskError::Io {
        message: format!("write splash request: {e}"),
    })?;
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).map_err(|e| VoiceDeskError::Io {
        message: format!("read splash response: {e}"),
    })?;
    let Some(hdr_end) = raw.windows(4).position(|w| w == b"\r\n\r\n") else {
        return Err(VoiceDeskError::Io {
            message: "malformed HTTP response from splash endpoint".to_string(),
        });
    };
    let head = String::from_utf8_lossy(&raw[..hdr_end]);
    let status = head
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(0);
    if !(200..300).contains(&status) {
        return Err(VoiceDeskError::Io {
            message: format!("splash endpoint returned HTTP {status}"),
        });
    }
    let parsed: Value =
        serde_json::from_slice(&raw[hdr_end + 4..]).map_err(|e| VoiceDeskError::InvalidJson {
            message: e.to_string(),
        })?;
    Ok(parse_splash_escalation_response(&parsed))
}
