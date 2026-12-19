//! Native Rust speaker attribution kernel for `know-who-is-in-this`.
//!
//! Pure, vectorized L2-normalized dot-product scoring over enrolled speaker prints,
//! driven entirely by DATA rules (`read-data/voice-rules.json`). Supports arbitrary
//! room policies (`owner_only`, `enrolled_people`, `anyone`, `open_when_empty`)
//! with structured, explainable JSON attribution receipts and poisoned-vector scrubbing.

use serde::{Deserialize, Serialize};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct VoiceRules {
    pub room_policy: String,
    pub open_when_empty: bool,
    pub shortest_seconds: f64,
    pub person_at_least: f64,
    pub sure_by: f64,
    pub maybe_at_least: f64,
    pub same_unknown_at_least: f64,
    pub same_in_piece_at_least: f64,
    pub new_voice_shortest_seconds: f64,
    pub adapt_guard_floor: f64,
    pub adapt_other_reject: f64,
    pub adapt_duplicate_at_least: f64,
    pub adapt_max_rolling: usize,
    pub allowed_adapt_provenances: Vec<String>,
}

impl Default for VoiceRules {
    fn default() -> Self {
        Self {
            room_policy: "owner_only".to_string(),
            open_when_empty: true,
            shortest_seconds: 1.0,
            person_at_least: 0.54,
            sure_by: 0.05,
            maybe_at_least: 0.45,
            same_unknown_at_least: 0.58,
            same_in_piece_at_least: 0.58,
            new_voice_shortest_seconds: 2.5,
            adapt_guard_floor: 0.50,
            adapt_other_reject: 0.72,
            adapt_duplicate_at_least: 0.94,
            adapt_max_rolling: 12,
            allowed_adapt_provenances: vec![
                "live_mic".to_string(),
                "push_to_talk".to_string(),
                "that_was_me".to_string(),
            ],
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct VoicePrint {
    pub person: String,
    pub name: String,
    #[serde(default)]
    pub me: bool,
    #[serde(default)]
    pub samples: Vec<Vec<f64>>,
    #[serde(default)]
    pub enrolled_samples_count: Option<usize>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct CandidateScore {
    pub id: String,
    pub name: String,
    pub score: f64,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct AttributionReceipt {
    pub decision: String,
    pub admitted: bool,
    pub speaker_id: Option<String>,
    pub speaker_name: Option<String>,
    pub is_me: bool,
    pub score: Option<f64>,
    pub threshold: f64,
    pub margin: Option<f64>,
    pub recoverable: bool,
    pub reason: String,
    pub room_policy: String,
    pub candidates: Vec<CandidateScore>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct AttributeRequest {
    pub vector: Option<Vec<f64>>,
    #[serde(default)]
    pub prints: Vec<VoicePrint>,
    #[serde(default)]
    pub rules: VoiceRules,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ScrubRequest {
    pub samples: Vec<Vec<f64>>,
    pub enrolled_samples_count: usize,
    #[serde(default = "default_adapt_floor")]
    pub adapt_guard_floor: f64,
}

fn default_adapt_floor() -> f64 {
    0.50
}

#[derive(Debug, Clone, Serialize)]
pub struct ScrubReceipt {
    pub kept_samples: Vec<Vec<f64>>,
    pub kept_count: usize,
    pub enrolled_samples_count: usize,
    pub removed_indices: Vec<usize>,
    pub removed_scores: Vec<f64>,
    pub changed: bool,
}

#[derive(Debug, Clone, Deserialize)]
pub struct AdaptGuardRequest {
    pub candidate: Vec<f64>,
    #[serde(default)]
    pub enrolled_samples: Vec<Vec<f64>>,
    #[serde(default)]
    pub all_owner_samples: Vec<Vec<f64>>,
    #[serde(default)]
    pub other_samples: Vec<Vec<f64>>,
    #[serde(default)]
    pub provenance: String,
    #[serde(default)]
    pub rules: VoiceRules,
}

#[derive(Debug, Clone, Serialize)]
pub struct AdaptGuardReceipt {
    pub allowed: bool,
    pub reason: String,
    pub owner_score: f64,
    pub enrolled_score: f64,
    pub other_score: f64,
}

#[inline]
pub fn dot_f64(a: &[f64], b: &[f64]) -> f64 {
    let n = a.len().min(b.len());
    let mut s0 = 0.0f64;
    let mut s1 = 0.0f64;
    let mut s2 = 0.0f64;
    let mut s3 = 0.0f64;
    let mut i = 0;
    while i + 4 <= n {
        s0 += a[i] * b[i];
        s1 += a[i + 1] * b[i + 1];
        s2 += a[i + 2] * b[i + 2];
        s3 += a[i + 3] * b[i + 3];
        i += 4;
    }
    let mut total = (s0 + s1) + (s2 + s3);
    while i < n {
        total += a[i] * b[i];
        i += 1;
    }
    total
}

pub fn normalize_unit(values: &[f64]) -> Option<Vec<f64>> {
    if values.is_empty() || !values.iter().all(|v| v.is_finite()) {
        return None;
    }
    let norm = dot_f64(values, values).sqrt();
    if !norm.is_finite() || norm <= 1e-12 {
        return None;
    }
    Some(values.iter().map(|&v| v / norm).collect())
}

pub fn unit_centroid(samples: &[Vec<f64>]) -> Option<Vec<f64>> {
    let first = samples.first()?;
    if first.is_empty() {
        return None;
    }
    let dim = first.len();
    let mut acc = vec![0.0f64; dim];
    let mut count = 0usize;
    for s in samples {
        if s.len() != dim {
            continue;
        }
        for (a, &x) in acc.iter_mut().zip(s.iter()) {
            *a += x;
        }
        count += 1;
    }
    if count == 0 {
        return None;
    }
    normalize_unit(&acc)
}

#[inline]
fn round4(v: f64) -> f64 {
    (v * 10_000.0).round() / 10_000.0
}

fn score_against_person(vec: &[f64], person: &VoicePrint) -> f64 {
    if person.samples.is_empty() {
        return -1.0;
    }
    let mut best = -1.0f64;
    for s in &person.samples {
        if s.len() == vec.len() {
            let d = dot_f64(vec, s);
            if d > best {
                best = d;
            }
        }
    }
    // Also score against the consented enrolled centroid (suppresses single-clip variance on AirPods/room mics).
    let ec = person
        .enrolled_samples_count
        .unwrap_or(person.samples.len())
        .min(person.samples.len());
    if ec >= 2 {
        if let Some(centroid) = unit_centroid(&person.samples[..ec]) {
            if centroid.len() == vec.len() {
                let c_score = dot_f64(vec, &centroid);
                if c_score > best {
                    best = c_score;
                }
            }
        }
    }
    best
}

pub fn attribute(req: &AttributeRequest) -> AttributionReceipt {
    let rules = &req.rules;
    let policy = rules.room_policy.trim().to_ascii_lowercase();
    let policy_str = if policy.is_empty() {
        "owner_only".to_string()
    } else {
        policy
    };

    if req.vector.is_none() {
        return AttributionReceipt {
            decision: "short".to_string(),
            admitted: false,
            speaker_id: None,
            speaker_name: None,
            is_me: false,
            score: None,
            threshold: round4(rules.person_at_least),
            margin: None,
            recoverable: false,
            reason: "too_short".to_string(),
            room_policy: policy_str,
            candidates: Vec::new(),
        };
    }

    let unit_vec = match req.vector.as_deref().and_then(normalize_unit) {
        Some(v) => v,
        None => {
            return AttributionReceipt {
                decision: "short".to_string(),
                admitted: false,
                speaker_id: None,
                speaker_name: None,
                is_me: false,
                score: None,
                threshold: round4(rules.person_at_least),
                margin: None,
                recoverable: false,
                reason: "invalid_vector".to_string(),
                room_policy: policy_str,
                candidates: Vec::new(),
            };
        }
    };

    // Room policy: open when empty prints (zero friction on Day 1) or room set to "anyone".
    if req.prints.is_empty() {
        let open = rules.open_when_empty || policy_str == "anyone" || policy_str == "open_when_empty";
        return AttributionReceipt {
            decision: if open { "open" } else { "other" }.to_string(),
            admitted: open,
            speaker_id: None,
            speaker_name: None,
            is_me: false,
            score: None,
            threshold: round4(rules.person_at_least),
            margin: None,
            recoverable: !open,
            reason: if open {
                "empty_prints_open"
            } else {
                "no_prints_enrolled"
            }
            .to_string(),
            room_policy: policy_str,
            candidates: Vec::new(),
        };
    }

    let mut ranked: Vec<(f64, &VoicePrint)> = req
        .prints
        .iter()
        .map(|p| (score_against_person(&unit_vec, p), p))
        .collect();
    ranked.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap_or(std::cmp::Ordering::Equal));

    let (best_score, best) = ranked[0];
    let second_score = ranked.get(1).map(|x| x.0);
    let margin = second_score.map(|s| best_score - s);
    let close: Vec<&VoicePrint> = ranked[1..]
        .iter()
        .filter(|(other_s, _)| (best_score - *other_s) < rules.sure_by)
        .map(|(_, p)| *p)
        .collect();

    if best_score >= rules.person_at_least && close.is_empty() {
        let is_me = best.me;
        let (decision, admitted, reason, recoverable) = match policy_str.as_str() {
            "anyone" => (
                if is_me { "me" } else { "enrolled" },
                true,
                if is_me { "matched_owner" } else { "matched_enrolled_open_room" },
                false,
            ),
            "enrolled_people" => (
                if is_me { "me" } else { "enrolled" },
                true,
                if is_me { "matched_owner" } else { "matched_enrolled" },
                false,
            ),
            // "owner_only" / "open_when_empty" (prints non-empty) / default
            _ => {
                if is_me {
                    ("me", true, "matched_owner", false)
                } else {
                    ("other", false, "other_enrolled_person", false)
                }
            }
        };
        return AttributionReceipt {
            decision: decision.to_string(),
            admitted,
            speaker_id: Some(best.person.clone()),
            speaker_name: Some(best.name.clone()),
            is_me,
            score: Some(round4(best_score)),
            threshold: round4(rules.person_at_least),
            margin: margin.map(round4),
            recoverable,
            reason: reason.to_string(),
            room_policy: policy_str,
            candidates: vec![CandidateScore {
                id: best.person.clone(),
                name: best.name.clone(),
                score: round4(best_score),
            }],
        };
    }

    let maybe: Vec<CandidateScore> = if best_score >= rules.maybe_at_least {
        let mut list = vec![CandidateScore {
            id: best.person.clone(),
            name: best.name.clone(),
            score: round4(best_score),
        }];
        for p in &close {
            let s = ranked
                .iter()
                .find(|(_, rp)| rp.person == p.person)
                .map(|(sc, _)| *sc)
                .unwrap_or(-1.0);
            list.push(CandidateScore {
                id: p.person.clone(),
                name: p.name.clone(),
                score: round4(s),
            });
        }
        list
    } else {
        Vec::new()
    };

    if policy_str == "anyone" {
        return AttributionReceipt {
            decision: "open".to_string(),
            admitted: true,
            speaker_id: None,
            speaker_name: None,
            is_me: false,
            score: Some(round4(best_score)),
            threshold: round4(rules.person_at_least),
            margin: margin.map(round4),
            recoverable: false,
            reason: "room_open".to_string(),
            room_policy: policy_str,
            candidates: maybe,
        };
    }

    if !maybe.is_empty() {
        return AttributionReceipt {
            decision: "unsure".to_string(),
            admitted: false,
            speaker_id: None,
            speaker_name: None,
            is_me: false,
            score: Some(round4(best_score)),
            threshold: round4(rules.person_at_least),
            margin: margin.map(round4),
            recoverable: true,
            reason: if !close.is_empty() {
                "ambiguous_speakers"
            } else {
                "below_threshold_maybe"
            }
            .to_string(),
            room_policy: policy_str,
            candidates: maybe,
        };
    }

    AttributionReceipt {
        decision: "other".to_string(),
        admitted: false,
        speaker_id: None,
        speaker_name: None,
        is_me: false,
        score: Some(round4(best_score)),
        threshold: round4(rules.person_at_least),
        margin: margin.map(round4),
        recoverable: true,
        reason: "below_threshold".to_string(),
        room_policy: policy_str,
        candidates: Vec::new(),
    }
}

pub fn scrub_adapted(req: &ScrubRequest) -> ScrubReceipt {
    let total = req.samples.len();
    let ec = req.enrolled_samples_count.min(total);
    if ec == 0 || ec >= total {
        return ScrubReceipt {
            kept_samples: req.samples.clone(),
            kept_count: total,
            enrolled_samples_count: ec,
            removed_indices: Vec::new(),
            removed_scores: Vec::new(),
            changed: false,
        };
    }
    let enrolled = &req.samples[..ec];
    let centroid = unit_centroid(enrolled);
    let mut kept = enrolled.to_vec();
    let mut removed_indices = Vec::new();
    let mut removed_scores = Vec::new();

    for (offset, v) in req.samples[ec..].iter().enumerate() {
        let max_e = enrolled
            .iter()
            .filter(|e| e.len() == v.len())
            .map(|e| dot_f64(v, e))
            .fold(-1.0f64, f64::max);
        let c_sim = centroid
            .as_ref()
            .filter(|c| c.len() == v.len())
            .map(|c| dot_f64(v, c))
            .unwrap_or(-1.0);
        let best = max_e.max(c_sim);
        if best >= req.adapt_guard_floor {
            kept.push(v.clone());
        } else {
            removed_indices.push(ec + offset);
            removed_scores.push(round4(best));
        }
    }

    let changed = !removed_indices.is_empty();
    let kept_count = kept.len();
    ScrubReceipt {
        kept_samples: kept,
        kept_count,
        enrolled_samples_count: ec,
        removed_indices,
        removed_scores,
        changed,
    }
}

pub fn check_adapt_guard(req: &AdaptGuardRequest) -> AdaptGuardReceipt {
    let rules = &req.rules;
    let prov = req.provenance.trim().to_ascii_lowercase();
    let allowed_prov = rules
        .allowed_adapt_provenances
        .iter()
        .any(|p| p.trim().to_ascii_lowercase() == prov);
    if !allowed_prov {
        return AdaptGuardReceipt {
            allowed: false,
            reason: "invalid_provenance".to_string(),
            owner_score: -1.0,
            enrolled_score: -1.0,
            other_score: -1.0,
        };
    }

    let cand = match normalize_unit(&req.candidate) {
        Some(v) => v,
        None => {
            return AdaptGuardReceipt {
                allowed: false,
                reason: "invalid_vector".to_string(),
                owner_score: -1.0,
                enrolled_score: -1.0,
                other_score: -1.0,
            };
        }
    };

    let max_other = req
        .other_samples
        .iter()
        .filter(|s| s.len() == cand.len())
        .map(|s| dot_f64(&cand, s))
        .fold(-1.0f64, f64::max);

    let max_enrolled = req
        .enrolled_samples
        .iter()
        .filter(|s| s.len() == cand.len())
        .map(|s| dot_f64(&cand, s))
        .fold(-1.0f64, f64::max);
    let centroid_score = unit_centroid(&req.enrolled_samples)
        .filter(|c| c.len() == cand.len())
        .map(|c| dot_f64(&cand, &c))
        .unwrap_or(-1.0);
    let enrolled_score = max_enrolled.max(centroid_score);

    let best_all_owner = req
        .all_owner_samples
        .iter()
        .filter(|s| s.len() == cand.len())
        .map(|s| dot_f64(&cand, s))
        .fold(-1.0f64, f64::max)
        .max(enrolled_score);

    if max_other >= rules.adapt_other_reject {
        return AdaptGuardReceipt {
            allowed: false,
            reason: "matches_other_person".to_string(),
            owner_score: round4(best_all_owner),
            enrolled_score: round4(enrolled_score),
            other_score: round4(max_other),
        };
    }
    if req.enrolled_samples.is_empty() || enrolled_score < rules.adapt_guard_floor {
        return AdaptGuardReceipt {
            allowed: false,
            reason: "below_owner_floor".to_string(),
            owner_score: round4(best_all_owner),
            enrolled_score: round4(enrolled_score),
            other_score: round4(max_other),
        };
    }
    if !req.other_samples.is_empty() && (enrolled_score - max_other) < rules.sure_by {
        return AdaptGuardReceipt {
            allowed: false,
            reason: "ambiguous_with_other".to_string(),
            owner_score: round4(best_all_owner),
            enrolled_score: round4(enrolled_score),
            other_score: round4(max_other),
        };
    }
    if best_all_owner >= rules.adapt_duplicate_at_least {
        return AdaptGuardReceipt {
            allowed: false,
            reason: "already_covered".to_string(),
            owner_score: round4(best_all_owner),
            enrolled_score: round4(enrolled_score),
            other_score: round4(max_other),
        };
    }

    AdaptGuardReceipt {
        allowed: true,
        reason: "ok".to_string(),
        owner_score: round4(best_all_owner),
        enrolled_score: round4(enrolled_score),
        other_score: round4(max_other),
    }
}

// ------------------------------------------------------------------ C ABI JSON FFI

fn to_c_string(json: String) -> *mut c_char {
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"error\":\"nul_byte\"}").unwrap())
        .into_raw()
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `speaker_attribution_free_string`.
#[no_mangle]
pub unsafe extern "C" fn speaker_attribution_attribute_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"error\":\"invalid_utf8\"}".to_string()),
    };
    match serde_json::from_str::<AttributeRequest>(raw) {
        Ok(req) => to_c_string(serde_json::to_string(&attribute(&req)).unwrap_or_else(|_| "{}".to_string())),
        Err(e) => to_c_string(serde_json::json!({ "error": e.to_string() }).to_string()),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `speaker_attribution_free_string`.
#[no_mangle]
pub unsafe extern "C" fn speaker_attribution_scrub_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"error\":\"invalid_utf8\"}".to_string()),
    };
    match serde_json::from_str::<ScrubRequest>(raw) {
        Ok(req) => to_c_string(serde_json::to_string(&scrub_adapted(&req)).unwrap_or_else(|_| "{}".to_string())),
        Err(e) => to_c_string(serde_json::json!({ "error": e.to_string() }).to_string()),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `speaker_attribution_free_string`.
#[no_mangle]
pub unsafe extern "C" fn speaker_attribution_adapt_guard_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"error\":\"invalid_utf8\"}".to_string()),
    };
    match serde_json::from_str::<AdaptGuardRequest>(raw) {
        Ok(req) => to_c_string(serde_json::to_string(&check_adapt_guard(&req)).unwrap_or_else(|_| "{}".to_string())),
        Err(e) => to_c_string(serde_json::json!({ "error": e.to_string() }).to_string()),
    }
}

/// # Safety
/// `ptr` must be a pointer returned by one of the `speaker_attribution_*_json` functions (or null).
#[no_mangle]
pub unsafe extern "C" fn speaker_attribution_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn unit_mix(pairs: &[(usize, f64)]) -> Vec<f64> {
        let mut v = vec![0.0; 256];
        for &(i, x) in pairs {
            v[i] = x;
        }
        normalize_unit(&v).unwrap()
    }

    fn sample_prints() -> Vec<VoicePrint> {
        vec![
            VoicePrint {
                person: "jibran-akhtar".to_string(),
                name: "Jibran Akhtar".to_string(),
                me: true,
                samples: vec![unit_mix(&[(0, 1.0)])],
                enrolled_samples_count: Some(1),
            },
            VoicePrint {
                person: "alec".to_string(),
                name: "Alec".to_string(),
                me: false,
                samples: vec![unit_mix(&[(1, 1.0)])],
                enrolled_samples_count: Some(1),
            },
        ]
    }

    #[test]
    fn owner_scoring_06094_passes_calibrated_threshold_while_other_rejected() {
        // Real live measurement: 0.6094 studio / AirPods score passes calibrated 0.54 threshold!
        let jibran_live = unit_mix(&[(0, 0.6094), (2, 0.7929)]);
        let r = attribute(&AttributeRequest {
            vector: Some(jibran_live),
            prints: sample_prints(),
            rules: VoiceRules::default(),
        });
        assert_eq!(r.decision, "me");
        assert!(r.admitted);
        assert!(r.is_me);
        assert_eq!(r.speaker_id.as_deref(), Some("jibran-akhtar"));

        // Unrelated voice (0.35 cosine) rejected as "other" with recoverable=true
        let tv_voice = unit_mix(&[(0, 0.35), (3, 0.9367)]);
        let r_tv = attribute(&AttributeRequest {
            vector: Some(tv_voice),
            prints: sample_prints(),
            rules: VoiceRules::default(),
        });
        assert_eq!(r_tv.decision, "other");
        assert!(!r_tv.admitted);
        assert!(r_tv.recoverable);
    }

    #[test]
    fn room_policy_supports_multiplayer_enrolled_people_and_anyone_and_empty_open() {
        let alec_voice = unit_mix(&[(1, 0.85), (4, 0.5268)]);

        // owner_only rejects Alec
        let r_solo = attribute(&AttributeRequest {
            vector: Some(alec_voice.clone()),
            prints: sample_prints(),
            rules: VoiceRules {
                room_policy: "owner_only".to_string(),
                ..VoiceRules::default()
            },
        });
        assert_eq!(r_solo.decision, "other");
        assert!(!r_solo.admitted);

        // enrolled_people admits Alec with full identity attribution!
        let r_multi = attribute(&AttributeRequest {
            vector: Some(alec_voice),
            prints: sample_prints(),
            rules: VoiceRules {
                room_policy: "enrolled_people".to_string(),
                ..VoiceRules::default()
            },
        });
        assert_eq!(r_multi.decision, "enrolled");
        assert!(r_multi.admitted);
        assert_eq!(r_multi.speaker_id.as_deref(), Some("alec"));
        assert!(!r_multi.is_me);

        // Empty prints with open_when_empty=true admits immediately (Day-1 zero friction)
        let r_empty = attribute(&AttributeRequest {
            vector: Some(unit_mix(&[(7, 1.0)])),
            prints: Vec::new(),
            rules: VoiceRules::default(),
        });
        assert_eq!(r_empty.decision, "open");
        assert!(r_empty.admitted);
    }

    #[test]
    fn scrub_removes_poisoned_adapted_vectors_and_preserves_enrolled() {
        let e0 = unit_mix(&[(0, 1.0)]);
        let e1 = unit_mix(&[(0, 0.95), (4, 0.312)]);
        let poison = unit_mix(&[(0, 0.19), (5, 0.9818)]);
        let valid_airpods = unit_mix(&[(0, 0.62), (6, 0.7846)]);
        let res = scrub_adapted(&ScrubRequest {
            samples: vec![e0, e1, poison, valid_airpods],
            enrolled_samples_count: 2,
            adapt_guard_floor: 0.50,
        });
        assert!(res.changed);
        assert_eq!(res.enrolled_samples_count, 2);
        assert_eq!(res.kept_count, 3);
        assert_eq!(res.removed_indices, vec![2]);
    }
}
