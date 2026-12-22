//! Dual-clock `ClauseBoundaryFsm` + Pattern 65 Speculative Taint & Rollback Ledger.
//!
//! Separates two clocks that naive voice pipelines conflate:
//! 1. **Aggressive Speculative Clause Clock (`[200, 350, 500, 700] ms`):**
//!    Guarded by Freefall `after_margin_db: 6.0` noise-floor check + Smart Turn `>= 0.50`
//!    + early WeSpeaker owner check (`>= 180 ms`, sticky score `>= 0.45` per `utterance_epoch`)
//!    + `TtsEchoTracker` echo clear + incomplete-word hold.
//!    Dispatches ONLY safe side-effect classes tagged with Pattern 65 taint (`speculative_early_clause`).
//! 2. **Patient Turn-Release Clock (`silence_floor_ms: 600`, `hangover_ms: 950`, `p_turn >= 0.72`):**
//!    Protects natural human breathing and eliminates the `voice-line` 328/378 early-cut bug.
//!
//! **Pattern 65 Guarantees:**
//! - `irreversible_mutation` is **hard-blocked** under `speculative_early_clause` taint.
//! - `rollback_speculative_clause` cancels the child `TurnCancelToken`, drops staged mutations
//!   or executes inverse `rollback_ops` within `<= 32 ms`.
//! - `reconcile_final_commit` deduplicates already-dispatched clauses so `FinalCommit`
//!   **never double-executes**!

#[derive(Debug, Default)]
struct CancelInner {
    cancelled: AtomicBool,
    reason: Mutex<Option<String>>,
    children: Mutex<Vec<Arc<CancelInner>>>,
}

#[derive(Debug, Clone, Default)]
pub struct TurnCancelToken {
    inner: Arc<CancelInner>,
}

impl TurnCancelToken {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn child_token(&self) -> Self {
        let child = Arc::new(CancelInner::default());
        if self.is_cancelled() {
            child.cancelled.store(true, Ordering::Release);
            if let (Ok(pr), Ok(mut cr)) = (self.inner.reason.lock(), child.reason.lock()) {
                *cr = pr.clone();
            }
        }
        if let Ok(mut children) = self.inner.children.lock() {
            children.push(Arc::clone(&child));
        }
        Self { inner: child }
    }

    pub fn cancel(&self, reason: impl Into<String>) {
        let r = reason.into();
        if let Ok(mut slot) = self.inner.reason.lock() {
            if slot.is_none() {
                *slot = Some(r.clone());
            }
        }
        self.inner.cancelled.store(true, Ordering::Release);
        if let Ok(children) = self.inner.children.lock() {
            for ch in children.iter() {
                if let Ok(mut slot) = ch.reason.lock() {
                    if slot.is_none() {
                        *slot = Some(r.clone());
                    }
                }
                ch.cancelled.store(true, Ordering::Release);
            }
        }
    }

    pub fn is_cancelled(&self) -> bool {
        self.inner.cancelled.load(Ordering::Acquire)
    }

    pub fn reason(&self) -> Option<String> {
        self.inner.reason.lock().ok().and_then(|g| g.clone())
    }
}

use crate::voice::turn_pipeline::AiInterruptionModePolicy;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fmt;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

pub const SPECULATIVE_TAINT_TAG: &str = "speculative_early_clause";
pub const DEFAULT_AFTER_MARGIN_DB: f64 = 6.0;
pub const DEFAULT_SILENCE_FLOOR_MS: u64 = 600;
pub const DEFAULT_HANGOVER_MS: u64 = 950;
pub const DEFAULT_ROLLBACK_BUDGET_MS: u64 = 32;
pub const DEFAULT_CLAUSE_SMART_TURN_THRESHOLD: f32 = 0.50;
pub const DEFAULT_TURN_RELEASE_SMART_TURN_THRESHOLD: f32 = 0.72;
pub const DEFAULT_MIN_OWNER_VERIFY_MS: u64 = 180;
pub const DEFAULT_STICKY_OWNER_SCORE: f64 = 0.45;
pub const DEFAULT_EARLY_PAUSE_TICKS_MS: [u64; 4] = [200, 350, 500, 700];
pub const DEFAULT_OWNER_BARGE_IN_BUDGET_MS: u64 = 250;
pub const DEFAULT_INTERJECTION_FADE_OUT_MS: u64 = 55;

/// Structured mid-sentence interjection opportunity emitted when the active open-DATA
/// `AiInterruptionModePolicy` permits interjections (`allow_mid_sentence_interjection == true`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AiInterjectionReady {
    pub mode: String,
    pub max_interjection_words: usize,
    pub trigger_kinds: Vec<String>,
    pub partial_transcript: String,
    pub quiet_ms: u64,
    pub owner_barge_in_budget_ms: u64,
    pub fade_out_ms: u64,
}

/// Side-effect classification matrix for speculative early-pause dispatch (CSSOT §4.2).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SideEffectClass {
    KvPrewarm,
    ReadonlyPrefetch,
    ReversibleUiDraft,
    ConfirmHeldMutation,
    IrreversibleMutation,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpeculativePolicyVerdict {
    AllowAtEarlyPause,
    AllowWithRollbackHandle,
    StageAndCommitOnFinal,
    BlockedUnderSpeculativeTaint,
}

impl SideEffectClass {
    pub fn policy_verdict(&self, taint_sources: &[String]) -> SpeculativePolicyVerdict {
        let tainted = taint_sources.iter().any(|t| t == SPECULATIVE_TAINT_TAG);
        match self {
            SideEffectClass::KvPrewarm | SideEffectClass::ReadonlyPrefetch => {
                SpeculativePolicyVerdict::AllowAtEarlyPause
            }
            SideEffectClass::ReversibleUiDraft => {
                SpeculativePolicyVerdict::AllowWithRollbackHandle
            }
            SideEffectClass::ConfirmHeldMutation => {
                if tainted {
                    SpeculativePolicyVerdict::StageAndCommitOnFinal
                } else {
                    SpeculativePolicyVerdict::AllowAtEarlyPause
                }
            }
            SideEffectClass::IrreversibleMutation => {
                if tainted {
                    SpeculativePolicyVerdict::BlockedUnderSpeculativeTaint
                } else {
                    SpeculativePolicyVerdict::AllowAtEarlyPause
                }
            }
        }
    }

    pub fn is_blocked_under_taint(&self, taint_sources: &[String]) -> bool {
        self.policy_verdict(taint_sources) == SpeculativePolicyVerdict::BlockedUnderSpeculativeTaint
    }
}

/// Hard-gate check enforcing Pattern 65 taint refusal on irreversible mutations.
pub fn guard_action_under_taint(
    side_effect_class: SideEffectClass,
    taint_sources: &[String],
) -> Result<SpeculativePolicyVerdict, String> {
    let verdict = side_effect_class.policy_verdict(taint_sources);
    if verdict == SpeculativePolicyVerdict::BlockedUnderSpeculativeTaint {
        return Err(format!(
            "blocked {side_effect_class:?}: irreversible_mutation refused under taint '{SPECULATIVE_TAINT_TAG}'"
        ));
    }
    Ok(verdict)
}

/// Completeness classification returned by `TurnReleaseProfile::evaluate_clause_completeness`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ClauseCompleteness {
    /// Trailing conjunction/hesitation/comma/ellipsis — pre-warm KV only, DO NOT dispatch action.
    IncompleteHold { reason: String },
    /// Informational or partial query safe for read-only prefetch / KV pre-warm.
    PrefetchOnly { reason: String },
    /// Complete actionable clause eligible for speculative policy check.
    ActionableClause { side_effect_class: SideEffectClass },
    /// Self-correction / negation trigger ("wait", "no", "actually", "second one") — rollback!
    SelfCorrection { matched_phrase: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ClauseFsmState {
    Idle,
    Speaking,
    MicroPause,
    BargeInHold,
    VerifyOwnerAndEcho,
    ClauseCandidate,
    SpeculativeDispatched,
    RollbackAndRedirect,
    FinalCommit,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpeculativeState {
    InFlight,
    Completed,
    Staged,
    Committed,
    Superseded,
    RolledBack,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SpeculativeWaitOutcome {
    Ready(Result<String, String>),
    Cancelled,
    TimedOut,
}

/// Shared bounded-wait handle populated when a live speculative runner finishes or is cancelled.
#[derive(Clone, Default)]
pub struct SpeculativeResultHandle {
    inner: Arc<(Mutex<Option<Result<String, String>>>, Condvar)>,
}

impl fmt::Debug for SpeculativeResultHandle {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let state = match self.inner.0.try_lock() {
            Ok(g) => match g.as_ref() {
                Some(Ok(_)) => "ready_ok",
                Some(Err(_)) => "ready_err",
                None => "pending",
            },
            Err(_) => "locked",
        };
        f.debug_struct("SpeculativeResultHandle")
            .field("state", &state)
            .finish()
    }
}

impl SpeculativeResultHandle {
    pub fn new() -> Self {
        Self::default()
    }

    /// Store the first completion outcome and wake all waiters immediately.
    pub fn complete(&self, result: Result<String, String>) {
        let (lock, cvar) = &*self.inner;
        let mut g = lock.lock().unwrap_or_else(|e| e.into_inner());
        if g.is_none() {
            *g = Some(result);
            cvar.notify_all();
        }
    }

    pub fn try_get(&self) -> Option<Result<String, String>> {
        let (lock, _) = &*self.inner;
        lock.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Wait up to `timeout` for completion, polling `cancel_token` and `barge_in_cancel`
    /// every `<= 25 ms` so barge-in aborts cleanly.
    pub fn wait_bounded(
        &self,
        timeout: Duration,
        cancel_token: &TurnCancelToken,
        barge_in_cancel: &AtomicBool,
    ) -> SpeculativeWaitOutcome {
        let deadline = Instant::now() + timeout;
        let poll_slice = Duration::from_millis(25);
        let (lock, cvar) = &*self.inner;
        let mut g = lock.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            if cancel_token.is_cancelled() || barge_in_cancel.load(Ordering::Acquire) {
                return SpeculativeWaitOutcome::Cancelled;
            }
            if let Some(res) = g.clone() {
                return SpeculativeWaitOutcome::Ready(res);
            }
            let now = Instant::now();
            if now >= deadline {
                return SpeculativeWaitOutcome::TimedOut;
            }
            let wait_for = deadline.saturating_duration_since(now).min(poll_slice);
            let (guard, _) = cvar
                .wait_timeout(g, wait_for)
                .unwrap_or_else(|e| e.into_inner());
            g = guard;
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EarlyPauseDedupDecision {
    /// No overlapping receipt exists for this epoch — safe to dispatch `text`.
    Dispatch { text: String },
    /// Exact match or shorter flicker of an already-tracked receipt — skip dispatching.
    SkipAlreadyCovered { clause_id: String },
    /// Strict prefix extension of an active in-flight or staged receipt — earlier receipt
    /// was cancelled and marked `Superseded` cleanly so `text` can replace it with zero overlap.
    SupersededAndDispatch {
        superseded_clause_id: String,
        text: String,
    },
    /// Strict prefix extension of an already-completed (or committed) receipt — defer to
    /// `FinalCommit` so the continuation delta runs without re-executing the completed prefix.
    DeferExtensionToFinal { clause_id: String },
}

#[derive(Debug, Clone)]
pub struct SpeculativeClauseReceipt {
    pub clause_id: String,
    pub utterance_epoch: u64,
    pub audio_start_sample: u64,
    pub audio_end_sample: u64,
    pub text: String,
    pub engine_id: String,
    pub side_effect_class: SideEffectClass,
    pub cancel_token: TurnCancelToken,
    pub taint_tag: String,
    pub rollback_ops: Vec<Value>,
    pub state: SpeculativeState,
    pub execution_started: bool,
    pub result_handle: SpeculativeResultHandle,
}

impl SpeculativeClauseReceipt {
    pub fn taint_sources(&self) -> Vec<String> {
        if self.state == SpeculativeState::Committed || self.taint_tag.is_empty() {
            Vec::new()
        } else {
            vec![self.taint_tag.clone()]
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RollbackOutcome {
    pub clause_id: String,
    pub reason: String,
    pub rollback_ms: f64,
    pub executed_rollback_ops: Vec<Value>,
    pub was_staged_dropped: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PromotionOutcome {
    pub promoted_clause_ids: Vec<String>,
    pub released_staged_ids: Vec<String>,
    pub rolled_back: Vec<RollbackOutcome>,
    pub remaining_delta_text: String,
    pub taint_cleared: bool,
    pub double_exec_prevented: usize,
}

/// Gate snapshot supplied at each `EarlyPauseTick`.
#[derive(Debug, Clone, Copy)]
pub struct EarlyPauseGates {
    pub quiet_ms: u64,
    pub speech_ms: u64,
    /// Post-speech RMS level in dBFS.
    pub after_db: f64,
    /// Noise floor frozen at speech onset (dBFS) per Freefall `early.py`.
    pub frozen_noise_db: f64,
    /// Smart Turn v3.2 probability in `[0.0, 1.0]`.
    pub smart_turn_prob: f32,
    /// Early WeSpeaker owner verification result.
    pub owner_verified: bool,
    pub owner_score: Option<f64>,
    /// True if `TtsEchoTracker` flagged echo bleed or lexical match.
    pub echo_detected: bool,
    /// True if native streaming engine emitted `<EOU>`.
    pub native_eou: bool,
    /// Stable word steps from predictive sidecar (Earlybird-29M).
    pub predictive_stable_steps: u8,
}

/// Dual-clock decision output from `ClauseBoundaryFsm::evaluate_early_pause`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum ClauseFsmAction {
    /// Stay silent / keep listening (noise spike, short speech, echo, or non-owner).
    Hold { reason: String },
    /// Trailing incomplete word/comma — trigger zero-side-effect `kv_prewarm` only.
    KvPrewarmOnly { reason: String },
    /// Safe to dispatch speculatively with Pattern 65 taint.
    DispatchSpeculative {
        side_effect_class: SideEffectClass,
        verdict: SpeculativePolicyVerdict,
        taint_tag: String,
    },
    /// Hard-blocked irreversible mutation under speculative taint.
    BlockedIrreversible { reason: String },
    /// Self-correction detected — cancel & roll back active speculative clauses.
    RollbackAndRedirect { matched_phrase: String },
    /// Patient turn-release clock satisfied (`quiet >= silence_floor_ms` AND (`p_turn >= 0.72` OR `quiet >= hangover_ms`)).
    ReleaseTurn {
        quiet_ms: u64,
        smart_turn_prob: f32,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClauseFsmConfig {
    pub early_pause_ticks_ms: Vec<u64>,
    pub after_margin_db: f64,
    pub clause_smart_turn_threshold: f32,
    pub turn_release_smart_turn_threshold: f32,
    pub silence_floor_ms: u64,
    pub hangover_ms: u64,
    pub min_owner_verify_ms: u64,
    pub sticky_owner_score: f64,
    pub rollback_budget_ms: u64,
    #[serde(default)]
    pub ai_interruption_mode: Option<AiInterruptionModePolicy>,
}

impl Default for ClauseFsmConfig {
    fn default() -> Self {
        Self {
            early_pause_ticks_ms: DEFAULT_EARLY_PAUSE_TICKS_MS.to_vec(),
            after_margin_db: DEFAULT_AFTER_MARGIN_DB,
            clause_smart_turn_threshold: DEFAULT_CLAUSE_SMART_TURN_THRESHOLD,
            turn_release_smart_turn_threshold: DEFAULT_TURN_RELEASE_SMART_TURN_THRESHOLD,
            silence_floor_ms: DEFAULT_SILENCE_FLOOR_MS,
            hangover_ms: DEFAULT_HANGOVER_MS,
            min_owner_verify_ms: DEFAULT_MIN_OWNER_VERIFY_MS,
            sticky_owner_score: DEFAULT_STICKY_OWNER_SCORE,
            rollback_budget_ms: DEFAULT_ROLLBACK_BUDGET_MS,
            ai_interruption_mode: None,
        }
    }
}

/// Dual-clock Clause-Boundary Finite State Machine.
pub struct ClauseBoundaryFsm {
    pub config: ClauseFsmConfig,
    pub state: ClauseFsmState,
    pub utterance_epoch: u64,
    pub sticky_owner_verified: bool,
    pub sticky_owner_score: Option<f64>,
}

impl Default for ClauseBoundaryFsm {
    fn default() -> Self {
        Self::new(ClauseFsmConfig::default())
    }
}

impl ClauseBoundaryFsm {
    pub fn new(config: ClauseFsmConfig) -> Self {
        Self {
            config,
            state: ClauseFsmState::Idle,
            utterance_epoch: 0,
            sticky_owner_verified: false,
            sticky_owner_score: None,
        }
    }

    pub fn on_speech_start(&mut self, utterance_epoch: u64, during_tts: bool) {
        self.utterance_epoch = utterance_epoch;
        self.sticky_owner_verified = false;
        self.sticky_owner_score = None;
        self.state = if during_tts {
            ClauseFsmState::BargeInHold
        } else {
            ClauseFsmState::Speaking
        };
    }

    pub fn on_owner_verified_barge_in(&mut self, score: Option<f64>) {
        if let Some(s) = score {
            if s >= self.config.sticky_owner_score {
                self.sticky_owner_verified = true;
                self.sticky_owner_score = Some(s);
            }
        }
        self.state = ClauseFsmState::Speaking;
    }

    pub fn on_speech_resumed(&mut self) {
        self.state = ClauseFsmState::Speaking;
    }

    /// Evaluate one early-pause tick through all dual-clock gates in strict safety order.
    pub fn evaluate_early_pause(
        &mut self,
        gates: EarlyPauseGates,
        completeness: ClauseCompleteness,
    ) -> ClauseFsmAction {
        // 1. Freefall `early.py` frozen noise-floor discard rule (`after_margin_db: 6.0`).
        if gates.after_db > gates.frozen_noise_db + self.config.after_margin_db {
            self.state = ClauseFsmState::Speaking;
            return ClauseFsmAction::Hold {
                reason: format!(
                    "after_db_exceeds_margin ({:.1} > {:.1} + {:.1})",
                    gates.after_db, gates.frozen_noise_db, self.config.after_margin_db
                ),
            };
        }

        // 2. Echo suppression MUST never be bypassed on the fast path.
        if gates.echo_detected {
            self.state = ClauseFsmState::Speaking;
            return ClauseFsmAction::Hold {
                reason: "tts_echo_detected".to_string(),
            };
        }

        // 3. Early owner verification (>= 180 ms) with sticky per-utterance_epoch cache (>= 0.45).
        if gates.speech_ms < self.config.min_owner_verify_ms {
            return ClauseFsmAction::Hold {
                reason: format!(
                    "speech_below_min_owner_verify_ms ({} < {})",
                    gates.speech_ms, self.config.min_owner_verify_ms
                ),
            };
        }
        if gates.owner_verified {
            if let Some(score) = gates.owner_score {
                if score >= self.config.sticky_owner_score {
                    self.sticky_owner_verified = true;
                    self.sticky_owner_score = Some(score);
                }
            }
        }
        let owner_ok = gates.owner_verified || self.sticky_owner_verified;
        if !owner_ok {
            self.state = ClauseFsmState::Speaking;
            return ClauseFsmAction::Hold {
                reason: "owner_voiceprint_not_verified".to_string(),
            };
        }

        // 4. Patient Turn-Release Clock: protected by `silence_floor_ms: 600` (fixes 328/378 early-cut bug!).
        let patient_release = gates.quiet_ms >= self.config.silence_floor_ms
            && (gates.smart_turn_prob >= self.config.turn_release_smart_turn_threshold
                || gates.quiet_ms >= self.config.hangover_ms);
        if patient_release {
            self.state = ClauseFsmState::FinalCommit;
            return ClauseFsmAction::ReleaseTurn {
                quiet_ms: gates.quiet_ms,
                smart_turn_prob: gates.smart_turn_prob,
            };
        }

        // 5. Aggressive Speculative Clause Clock (`[200, 350, 500, 700] ms`).
        let min_tick = self
            .config
            .early_pause_ticks_ms
            .first()
            .copied()
            .unwrap_or(200);
        if gates.quiet_ms < min_tick {
            return ClauseFsmAction::Hold {
                reason: format!("quiet_below_first_tick ({} < {})", gates.quiet_ms, min_tick),
            };
        }
        self.state = ClauseFsmState::MicroPause;

        let trigger_ready = gates.smart_turn_prob >= self.config.clause_smart_turn_threshold
            || gates.native_eou
            || gates.predictive_stable_steps >= 2;
        if !trigger_ready {
            return ClauseFsmAction::Hold {
                reason: format!(
                    "smart_turn_below_clause_threshold ({:.3} < {:.3})",
                    gates.smart_turn_prob, self.config.clause_smart_turn_threshold
                ),
            };
        }

        self.state = ClauseFsmState::ClauseCandidate;

        // 6. Completeness & Pattern 65 taint policy matrix.
        match completeness {
            ClauseCompleteness::SelfCorrection { matched_phrase } => {
                self.state = ClauseFsmState::RollbackAndRedirect;
                ClauseFsmAction::RollbackAndRedirect { matched_phrase }
            }
            ClauseCompleteness::IncompleteHold { reason } => {
                self.state = ClauseFsmState::Speaking;
                ClauseFsmAction::KvPrewarmOnly { reason }
            }
            ClauseCompleteness::PrefetchOnly { reason } => {
                self.state = ClauseFsmState::SpeculativeDispatched;
                ClauseFsmAction::DispatchSpeculative {
                    side_effect_class: SideEffectClass::ReadonlyPrefetch,
                    verdict: SpeculativePolicyVerdict::AllowAtEarlyPause,
                    taint_tag: SPECULATIVE_TAINT_TAG.to_string(),
                }
                .with_note_discarded(reason)
            }
            ClauseCompleteness::ActionableClause { side_effect_class } => {
                let taint = vec![SPECULATIVE_TAINT_TAG.to_string()];
                match guard_action_under_taint(side_effect_class, &taint) {
                    Ok(verdict) => {
                        self.state = ClauseFsmState::SpeculativeDispatched;
                        ClauseFsmAction::DispatchSpeculative {
                            side_effect_class,
                            verdict,
                            taint_tag: SPECULATIVE_TAINT_TAG.to_string(),
                        }
                    }
                    Err(reason) => {
                        self.state = ClauseFsmState::Speaking;
                        ClauseFsmAction::BlockedIrreversible { reason }
                    }
                }
            }
        }
    }

    pub fn reset(&mut self) {
        self.state = ClauseFsmState::Idle;
        self.sticky_owner_verified = false;
        self.sticky_owner_score = None;
    }

    /// Hot-swap the active open-DATA AI interruption mode policy without restarting the session.
    pub fn set_ai_interruption_mode(&mut self, policy: AiInterruptionModePolicy) {
        self.config.ai_interruption_mode = Some(policy);
    }

    /// Evaluate whether the AI is allowed to emit a mid-sentence interjection opportunity at this
    /// pause tick under the active open-DATA `AiInterruptionModePolicy`.
    /// - In `polite` mode (`allow_mid_sentence_interjection == false`), ALWAYS returns `None`.
    /// - In `watchful`, `banter`, or any custom open-DATA mode with `allow_mid_sentence_interjection == true`,
    ///   gates on noise-floor margin, echo suppression, owner verification, non-empty partial transcript,
    ///   and `quiet_ms >= policy.min_pause_ms`, preserving `<250 ms` owner barge-in + `55 ms` fade-out.
    pub fn evaluate_ai_interjection(
        &self,
        gates: EarlyPauseGates,
        partial_transcript: &str,
    ) -> Option<AiInterjectionReady> {
        let policy = self.config.ai_interruption_mode.as_ref()?;
        if !policy.allow_mid_sentence_interjection {
            return None;
        }
        let trimmed = partial_transcript.trim();
        if trimmed.is_empty() {
            return None;
        }
        if gates.after_db > gates.frozen_noise_db + self.config.after_margin_db {
            return None;
        }
        if gates.echo_detected {
            return None;
        }
        if gates.speech_ms < self.config.min_owner_verify_ms {
            return None;
        }
        if !(gates.owner_verified || self.sticky_owner_verified) {
            return None;
        }
        if gates.quiet_ms < policy.min_pause_ms {
            return None;
        }
        Some(AiInterjectionReady {
            mode: policy.id.clone(),
            max_interjection_words: policy.max_interjection_words,
            trigger_kinds: policy.trigger_kinds.clone(),
            partial_transcript: trimmed.to_string(),
            quiet_ms: gates.quiet_ms,
            owner_barge_in_budget_ms: DEFAULT_OWNER_BARGE_IN_BUDGET_MS,
            fade_out_ms: DEFAULT_INTERJECTION_FADE_OUT_MS,
        })
    }
}

impl ClauseFsmAction {
    #[inline]
    fn with_note_discarded(self, _reason: String) -> Self {
        self
    }
}

/// Per-session ledger tracking speculative clause receipts, Pattern 65 taint promotion,
/// `<= 32 ms` rollback on self-correction, and zero double-execution deduplication on `FinalCommit`.
pub struct SessionSpeculativeLedger {
    root_cancel: TurnCancelToken,
    receipts: Vec<SpeculativeClauseReceipt>,
    next_seq: u64,
    pub rollback_budget_ms: u64,
}

impl SessionSpeculativeLedger {
    pub fn new(root_cancel: TurnCancelToken) -> Self {
        Self {
            root_cancel,
            receipts: Vec::new(),
            next_seq: 1,
            rollback_budget_ms: DEFAULT_ROLLBACK_BUDGET_MS,
        }
    }

    /// Record and gate a speculative clause dispatch. Refuses `IrreversibleMutation` under taint.
    #[allow(clippy::too_many_arguments)]
    pub fn dispatch_speculative_clause(
        &mut self,
        utterance_epoch: u64,
        audio_start_sample: u64,
        audio_end_sample: u64,
        text: &str,
        engine_id: &str,
        side_effect_class: SideEffectClass,
        rollback_ops: Vec<Value>,
    ) -> Result<SpeculativeClauseReceipt, String> {
        let taint_sources = vec![SPECULATIVE_TAINT_TAG.to_string()];
        let verdict = guard_action_under_taint(side_effect_class, &taint_sources)?;
        let clause_id = format!("turn_{utterance_epoch}_c{}", self.next_seq);
        self.next_seq += 1;
        let state = if verdict == SpeculativePolicyVerdict::StageAndCommitOnFinal {
            SpeculativeState::Staged
        } else {
            SpeculativeState::InFlight
        };
        let receipt = SpeculativeClauseReceipt {
            clause_id,
            utterance_epoch,
            audio_start_sample,
            audio_end_sample,
            text: text.trim().to_string(),
            engine_id: engine_id.to_string(),
            side_effect_class,
            cancel_token: self.root_cancel.child_token(),
            taint_tag: SPECULATIVE_TAINT_TAG.to_string(),
            rollback_ops,
            state,
            execution_started: false,
            result_handle: SpeculativeResultHandle::new(),
        };
        self.receipts.push(receipt.clone());
        Ok(receipt)
    }

    /// Record that live speculative execution actually started for `clause_id`.
    /// Only receipts with `execution_started == true` may consume prefix tokens on `FinalCommit`.
    pub fn mark_execution_started(&mut self, clause_id: &str) -> bool {
        let Some(rec) = self.receipts.iter_mut().find(|r| r.clause_id == clause_id) else {
            return false;
        };
        if rec.state != SpeculativeState::InFlight || rec.cancel_token.is_cancelled() {
            return false;
        }
        rec.execution_started = true;
        true
    }

    /// Revert `execution_started` if launching the speculative worker failed so `FinalCommit`
    /// runs the full command normally instead of silently dropping it.
    pub fn mark_execution_failed(&mut self, clause_id: &str, err: String) {
        if let Some(rec) = self.receipts.iter_mut().find(|r| r.clause_id == clause_id) {
            rec.execution_started = false;
            rec.result_handle.complete(Err(err));
        }
    }

    /// Record completion of a live speculative runner and wake any `FinalCommit` waiter.
    pub fn mark_completed(&mut self, clause_id: &str, result: Result<String, String>) {
        if let Some(rec) = self.receipts.iter_mut().find(|r| r.clause_id == clause_id) {
            rec.result_handle.complete(result);
            if rec.state == SpeculativeState::InFlight {
                rec.state = SpeculativeState::Completed;
            }
        }
    }

    /// Deduplicate consecutive early-pause hypotheses against receipts in `utterance_epoch`
    /// so overlapping cumulative prefixes never execute in parallel.
    pub fn evaluate_early_pause_dedup(
        &mut self,
        utterance_epoch: u64,
        hyp_text: &str,
        will_execute_live: bool,
    ) -> EarlyPauseDedupDecision {
        let norm_hyp = normalize_tokens(hyp_text);
        if norm_hyp.is_empty() {
            return EarlyPauseDedupDecision::SkipAlreadyCovered {
                clause_id: String::new(),
            };
        }

        // First check exact matches or shorter flickers across active/committed receipts.
        for rec in &self.receipts {
            if rec.utterance_epoch != utterance_epoch {
                continue;
            }
            if !matches!(
                rec.state,
                SpeculativeState::InFlight
                    | SpeculativeState::Completed
                    | SpeculativeState::Staged
                    | SpeculativeState::Committed
            ) {
                continue;
            }
            let norm_rec = normalize_tokens(&rec.text);
            if norm_rec == norm_hyp
                || (norm_hyp.len() < norm_rec.len()
                    && norm_rec[..norm_hyp.len()] == norm_hyp[..])
            {
                return EarlyPauseDedupDecision::SkipAlreadyCovered {
                    clause_id: rec.clause_id.clone(),
                };
            }
        }

        // Next check strict prefix extensions (cumulative audio grew from tick 1 -> tick 2).
        let ext_idx = self.receipts.iter().position(|rec| {
            if rec.utterance_epoch != utterance_epoch {
                return false;
            }
            if !matches!(
                rec.state,
                SpeculativeState::InFlight
                    | SpeculativeState::Completed
                    | SpeculativeState::Staged
                    | SpeculativeState::Committed
            ) {
                return false;
            }
            let norm_rec = normalize_tokens(&rec.text);
            !norm_rec.is_empty()
                && norm_hyp.len() > norm_rec.len()
                && norm_hyp[..norm_rec.len()] == norm_rec[..]
        });

        if let Some(idx) = ext_idx {
            let state = self.receipts[idx].state;
            let clause_id = self.receipts[idx].clause_id.clone();
            match state {
                SpeculativeState::Completed | SpeculativeState::Committed => {
                    return EarlyPauseDedupDecision::DeferExtensionToFinal { clause_id };
                }
                SpeculativeState::InFlight => {
                    if !will_execute_live {
                        return EarlyPauseDedupDecision::DeferExtensionToFinal { clause_id };
                    }
                    let rec = &mut self.receipts[idx];
                    rec.cancel_token.cancel("superseded_by_extension");
                    rec.result_handle
                        .complete(Err("superseded_by_extension".to_string()));
                    rec.state = SpeculativeState::Superseded;
                    return EarlyPauseDedupDecision::SupersededAndDispatch {
                        superseded_clause_id: clause_id,
                        text: hyp_text.trim().to_string(),
                    };
                }
                SpeculativeState::Staged => {
                    let rec = &mut self.receipts[idx];
                    rec.cancel_token.cancel("superseded_by_extension");
                    rec.result_handle
                        .complete(Err("superseded_by_extension".to_string()));
                    rec.state = SpeculativeState::Superseded;
                    return EarlyPauseDedupDecision::SupersededAndDispatch {
                        superseded_clause_id: clause_id,
                        text: hyp_text.trim().to_string(),
                    };
                }
                SpeculativeState::Superseded | SpeculativeState::RolledBack => {}
            }
        }

        EarlyPauseDedupDecision::Dispatch {
            text: hyp_text.trim().to_string(),
        }
    }

    pub fn active_receipts(&self) -> Vec<&SpeculativeClauseReceipt> {
        self.receipts
            .iter()
            .filter(|r| {
                matches!(
                    r.state,
                    SpeculativeState::InFlight
                        | SpeculativeState::Completed
                        | SpeculativeState::Staged
                )
            })
            .collect()
    }

    pub fn active_epochs(&self) -> Vec<u64> {
        let mut epochs: Vec<u64> = self
            .receipts
            .iter()
            .filter(|r| {
                matches!(
                    r.state,
                    SpeculativeState::InFlight
                        | SpeculativeState::Completed
                        | SpeculativeState::Staged
                )
            })
            .map(|r| r.utterance_epoch)
            .collect();
        epochs.sort_unstable();
        epochs.dedup();
        epochs
    }

    pub fn get(&self, clause_id: &str) -> Option<&SpeculativeClauseReceipt> {
        self.receipts.iter().find(|r| r.clause_id == clause_id)
    }

    /// Promote a verified speculative clause to `Committed`, clearing `speculative_early_clause` taint.
    pub fn promote_speculative_clause(&mut self, clause_id: &str) -> Result<SpeculativeClauseReceipt, String> {
        let Some(rec) = self.receipts.iter_mut().find(|r| r.clause_id == clause_id) else {
            return Err(format!("speculative clause '{clause_id}' not found"));
        };
        if rec.state == SpeculativeState::RolledBack || rec.state == SpeculativeState::Superseded {
            return Err(format!("cannot promote {:?} clause '{clause_id}'", rec.state));
        }
        rec.state = SpeculativeState::Committed;
        rec.taint_tag.clear();
        Ok(rec.clone())
    }

    /// Cancel child `TurnCancelToken`, drop staged mutation OR return inverse `rollback_ops`,
    /// and transition clause to `RolledBack` within `rollback_budget_ms` (32 ms).
    pub fn rollback_speculative_clause(
        &mut self,
        clause_id: &str,
        reason: &str,
    ) -> Result<RollbackOutcome, String> {
        let t0 = Instant::now();
        let Some(rec) = self.receipts.iter_mut().find(|r| r.clause_id == clause_id) else {
            return Err(format!("speculative clause '{clause_id}' not found"));
        };
        rec.cancel_token.cancel(reason);
        rec.result_handle.complete(Err(reason.to_string()));
        let was_staged_dropped = rec.state == SpeculativeState::Staged;
        let executed_rollback_ops = if was_staged_dropped {
            Vec::new()
        } else {
            rec.rollback_ops.clone()
        };
        rec.state = SpeculativeState::RolledBack;
        Ok(RollbackOutcome {
            clause_id: rec.clause_id.clone(),
            reason: reason.to_string(),
            rollback_ms: t0.elapsed().as_secs_f64() * 1000.0,
            executed_rollback_ops,
            was_staged_dropped,
        })
    }

    /// Roll back all active speculative clauses for an `utterance_epoch` (e.g. on self-correction).
    pub fn rollback_epoch(&mut self, utterance_epoch: u64, reason: &str) -> Vec<RollbackOutcome> {
        let ids: Vec<String> = self
            .receipts
            .iter()
            .filter(|r| {
                r.utterance_epoch == utterance_epoch
                    && matches!(
                        r.state,
                        SpeculativeState::InFlight
                            | SpeculativeState::Completed
                            | SpeculativeState::Staged
                    )
            })
            .map(|r| r.clause_id.clone())
            .collect();
        let mut outcomes = Vec::with_capacity(ids.len());
        for id in ids {
            if let Ok(out) = self.rollback_speculative_clause(&id, reason) {
                outcomes.push(out);
            }
        }
        outcomes
    }

    /// Reconcile an authoritative `FinalCommit` transcript against active speculative receipts:
    /// - Skips `Superseded`, `RolledBack`, and `Committed` receipts cleanly.
    /// - If `correction_phrases` match anywhere in the delta after a speculative clause, OR if
    ///   the final text disagrees with the speculative clause prefix, **roll back** cleanly.
    /// - Only receipts that ACTUALLY started live execution (`execution_started == true`, i.e.,
    ///   `InFlight` or `Completed`) consume prefix tokens and are promoted on `FinalCommit`.
    /// - `Staged` (and unstarted) receipts NEVER consume prefix tokens or suppress `FinalCommit`
    ///   dispatch — they release their staged hold so `FinalCommit` executes the full command!
    pub fn reconcile_final_commit(
        &mut self,
        utterance_epoch: u64,
        final_text: &str,
        correction_phrases: &[String],
    ) -> PromotionOutcome {
        let norm_final = normalize_tokens(final_text);
        let candidate_ids: Vec<String> = self
            .receipts
            .iter()
            .filter(|r| {
                r.utterance_epoch == utterance_epoch
                    && matches!(
                        r.state,
                        SpeculativeState::InFlight
                            | SpeculativeState::Completed
                            | SpeculativeState::Staged
                    )
            })
            .map(|r| r.clause_id.clone())
            .collect();

        let mut promoted_clause_ids = Vec::new();
        let mut released_staged_ids = Vec::new();
        let mut rolled_back = Vec::new();
        let mut consumed_tokens = 0usize;
        let mut double_exec_prevented = 0usize;

        for cid in candidate_ids {
            let Some(rec) = self.receipts.iter().find(|r| r.clause_id == cid).cloned() else {
                continue;
            };
            let norm_clause = normalize_tokens(&rec.text);
            let remaining_after = norm_final.get(consumed_tokens..).unwrap_or(&[]);
            let prefix_matches = !norm_clause.is_empty()
                && remaining_after.len() >= norm_clause.len()
                && remaining_after[..norm_clause.len()] == norm_clause[..];

            let delta_after_clause = if prefix_matches {
                remaining_after[norm_clause.len()..].join(" ")
            } else {
                final_text.to_lowercase()
            };

            let has_correction = correction_phrases
                .iter()
                .any(|p| contains_phrase(&delta_after_clause, p));

            if prefix_matches && !has_correction {
                let was_staged = rec.state == SpeculativeState::Staged;
                if rec.execution_started
                    && matches!(
                        rec.state,
                        SpeculativeState::InFlight | SpeculativeState::Completed
                    )
                {
                    if self.promote_speculative_clause(&cid).is_ok() {
                        promoted_clause_ids.push(cid);
                        consumed_tokens += norm_clause.len();
                        double_exec_prevented += 1;
                    }
                } else {
                    // Staged (ConfirmHeldMutation) or unstarted receipt: clear taint and release
                    // WITHOUT consuming prefix tokens so FinalCommit executes the full command!
                    if self.promote_speculative_clause(&cid).is_ok() && was_staged {
                        released_staged_ids.push(cid);
                    }
                }
            } else {
                let reason = if has_correction {
                    "speculative_self_correction".to_string()
                } else {
                    "final_transcript_mismatch".to_string()
                };
                if let Ok(rb) = self.rollback_speculative_clause(&cid, &reason) {
                    rolled_back.push(rb);
                }
            }
        }

        // Extract remaining raw delta text after `consumed_tokens` normalized words.
        let remaining_delta_text = slice_after_n_words(final_text, consumed_tokens);
        let taint_cleared = self.receipts.iter().filter(|r| r.utterance_epoch == utterance_epoch).all(
            |r| {
                !matches!(
                    r.state,
                    SpeculativeState::InFlight
                        | SpeculativeState::Completed
                        | SpeculativeState::Staged
                )
            },
        );

        PromotionOutcome {
            promoted_clause_ids,
            released_staged_ids,
            rolled_back,
            remaining_delta_text,
            taint_cleared,
            double_exec_prevented,
        }
    }
}

pub fn normalize_tokens(text: &str) -> Vec<String> {
    text.to_lowercase()
        .split_whitespace()
        .map(|w| {
            w.trim_matches(|c: char| !c.is_alphanumeric() && c != '\'')
                .to_string()
        })
        .filter(|w| !w.is_empty())
        .collect()
}

pub fn contains_phrase(lower_text: &str, phrase: &str) -> bool {
    let p = phrase
        .trim()
        .to_lowercase()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    if p.is_empty() {
        return false;
    }
    let cleaned = lower_text
        .trim()
        .to_lowercase()
        .replace(|c: char| !c.is_alphanumeric() && c != '\'' && c != ' ', " ")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    let hay = format!(" {cleaned} ");
    let needle = format!(" {p} ");
    hay.contains(&needle)
}

fn slice_after_n_words(text: &str, n: usize) -> String {
    if n == 0 {
        return text.trim().to_string();
    }
    let base_ptr = text.as_ptr() as usize;
    let mut skipped = 0usize;
    for part in text.split_whitespace() {
        let cleaned = part.trim_matches(|c: char| !c.is_alphanumeric() && c != '\'');
        if !cleaned.is_empty() {
            skipped += 1;
            if skipped == n {
                let pos = (part.as_ptr() as usize) - base_ptr;
                let rest = &text[pos + part.len()..];
                return rest
                    .trim_start_matches(|c: char| c.is_whitespace() || c == ',' || c == ';')
                    .trim()
                    .to_string();
            }
        }
    }
    String::new()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn default_correction_phrases() -> Vec<String> {
        [
            "wait", "no", "nope", "actually", "instead", "not that", "scratch that",
            "cancel that", "oops", "i meant", "second one", "third one", "undo",
        ]
        .into_iter()
        .map(String::from)
        .collect()
    }

    #[test]
    fn dual_clock_speculation_rollback_zero_double_exec_and_irreversible_block() {
        let mut fsm = ClauseBoundaryFsm::default();
        fsm.on_speech_start(42, false);

        // 1. Freefall after_margin_db=6.0 rejects noise spike above frozen floor.
        let noise_spike = fsm.evaluate_early_pause(
            EarlyPauseGates {
                quiet_ms: 250,
                speech_ms: 400,
                after_db: -45.0,
                frozen_noise_db: -55.0, // -45 > -55 + 6
                smart_turn_prob: 0.85,
                owner_verified: true,
                owner_score: Some(0.55),
                echo_detected: false,
                native_eou: false,
                predictive_stable_steps: 0,
            },
            ClauseCompleteness::ActionableClause {
                side_effect_class: SideEffectClass::ReversibleUiDraft,
            },
        );
        assert!(matches!(noise_spike, ClauseFsmAction::Hold { .. }));

        // 2. Echo or non-owner causes 0 speculative dispatches.
        let echo_hold = fsm.evaluate_early_pause(
            EarlyPauseGates {
                quiet_ms: 250,
                speech_ms: 400,
                after_db: -56.0,
                frozen_noise_db: -55.0,
                smart_turn_prob: 0.85,
                owner_verified: true,
                owner_score: Some(0.40),
                echo_detected: true,
                native_eou: false,
                predictive_stable_steps: 0,
            },
            ClauseCompleteness::ActionableClause {
                side_effect_class: SideEffectClass::ReversibleUiDraft,
            },
        );
        assert!(matches!(echo_hold, ClauseFsmAction::Hold { .. }));

        // 3. Incomplete trailing clause holds action and requests KvPrewarmOnly at ~250 ms.
        let hold = fsm.evaluate_early_pause(
            EarlyPauseGates {
                quiet_ms: 250,
                speech_ms: 400,
                after_db: -56.0,
                frozen_noise_db: -55.0,
                smart_turn_prob: 0.62,
                owner_verified: true,
                owner_score: Some(0.52), // sticky >= 0.45 cached!
                echo_detected: false,
                native_eou: false,
                predictive_stable_steps: 0,
            },
            ClauseCompleteness::IncompleteHold {
                reason: "trailing_word:to".to_string(),
            },
        );
        assert!(matches!(hold, ClauseFsmAction::KvPrewarmOnly { .. }));
        assert!(fsm.sticky_owner_verified);

        // 4. Complete clause at ~250 ms dispatches with Pattern 65 taint (even with sticky owner cache!).
        let disp = fsm.evaluate_early_pause(
            EarlyPauseGates {
                quiet_ms: 250,
                speech_ms: 600,
                after_db: -56.0,
                frozen_noise_db: -55.0,
                smart_turn_prob: 0.62,
                owner_verified: false, // sticky cache from step 3 keeps it verified!
                owner_score: None,
                echo_detected: false,
                native_eou: false,
                predictive_stable_steps: 0,
            },
            ClauseCompleteness::ActionableClause {
                side_effect_class: SideEffectClass::ReversibleUiDraft,
            },
        );
        assert!(matches!(
            disp,
            ClauseFsmAction::DispatchSpeculative {
                side_effect_class: SideEffectClass::ReversibleUiDraft,
                verdict: SpeculativePolicyVerdict::AllowWithRollbackHandle,
                ref taint_tag,
            } if taint_tag == SPECULATIVE_TAINT_TAG
        ));

        // 5. Hard-block irreversible_mutation under speculative_early_clause taint!
        let blocked = fsm.evaluate_early_pause(
            EarlyPauseGates {
                quiet_ms: 300,
                speech_ms: 600,
                after_db: -56.0,
                frozen_noise_db: -55.0,
                smart_turn_prob: 0.65,
                owner_verified: true,
                owner_score: Some(0.55),
                echo_detected: false,
                native_eou: false,
                predictive_stable_steps: 0,
            },
            ClauseCompleteness::ActionableClause {
                side_effect_class: SideEffectClass::IrreversibleMutation,
            },
        );
        assert!(matches!(blocked, ClauseFsmAction::BlockedIrreversible { .. }));

        // 6. Patient turn-release clock enforces silence_floor_ms=600 and releases at 650 ms w/ p>=0.72.
        let rel = fsm.evaluate_early_pause(
            EarlyPauseGates {
                quiet_ms: 650,
                speech_ms: 900,
                after_db: -58.0,
                frozen_noise_db: -55.0,
                smart_turn_prob: 0.80,
                owner_verified: true,
                owner_score: Some(0.55),
                echo_detected: false,
                native_eou: false,
                predictive_stable_steps: 0,
            },
            ClauseCompleteness::ActionableClause {
                side_effect_class: SideEffectClass::ReadonlyPrefetch,
            },
        );
        assert!(matches!(rel, ClauseFsmAction::ReleaseTurn { quiet_ms: 650, .. }));

        // 7. Ledger: irreversible_mutation refused under taint; rollback on "wait, no, click the second one" <= 32 ms!
        let root = TurnCancelToken::new();
        let mut ledger = SessionSpeculativeLedger::new(root.clone());
        assert!(ledger
            .dispatch_speculative_clause(
                42,
                0,
                8_000,
                "delete the project folder",
                "parakeet-tdt-0.6b-v3",
                SideEffectClass::IrreversibleMutation,
                vec![],
            )
            .is_err());

        let r1 = ledger
            .dispatch_speculative_clause(
                42,
                0,
                8_000,
                "highlight the first button",
                "parakeet-tdt-0.6b-v3",
                SideEffectClass::ReversibleUiDraft,
                vec![json!({"op": "clear_highlight", "target": "first_button"})],
            )
            .unwrap();
        assert!(!r1.cancel_token.is_cancelled());

        let outcome_rb = ledger.reconcile_final_commit(
            42,
            "highlight the first button, wait, no, click the second one",
            &default_correction_phrases(),
        );
        assert_eq!(outcome_rb.rolled_back.len(), 1);
        assert!(
            outcome_rb.rolled_back[0].rollback_ms <= 32.0,
            "rollback exceeded 32 ms budget: {:.3} ms",
            outcome_rb.rolled_back[0].rollback_ms
        );
        assert_eq!(outcome_rb.rolled_back[0].executed_rollback_ops.len(), 1);
        assert!(ledger.get(&r1.clause_id).unwrap().cancel_token.is_cancelled());
        assert_eq!(outcome_rb.double_exec_prevented, 0);

        // 8. Staged ConfirmHeldMutation MUST NOT consume prefix tokens or suppress FinalCommit!
        let r2 = ledger
            .dispatch_speculative_clause(
                43,
                0,
                8_000,
                "open Safari",
                "parakeet-ultra",
                SideEffectClass::ConfirmHeldMutation,
                vec![],
            )
            .unwrap();
        assert_eq!(r2.state, SpeculativeState::Staged);
        assert!(!r2.execution_started);
        let outcome_ok = ledger.reconcile_final_commit(
            43,
            "Open Safari, and check the localhost tab.",
            &default_correction_phrases(),
        );
        assert!(outcome_ok.promoted_clause_ids.is_empty());
        assert_eq!(outcome_ok.released_staged_ids, vec![r2.clause_id]);
        assert_eq!(outcome_ok.double_exec_prevented, 0);
        assert!(outcome_ok.taint_cleared);
        assert_eq!(
            outcome_ok.remaining_delta_text,
            "Open Safari, and check the localhost tab."
        );
    }

    #[test]
    fn early_pause_dedup_supersedes_inflight_and_defers_completed_extensions() {
        let root = TurnCancelToken::new();
        let mut ledger = SessionSpeculativeLedger::new(root);

        // Case A: Tick 1 is InFlight -> Tick 2 strict extension cancels & supersedes Tick 1 cleanly.
        assert_eq!(
            ledger.evaluate_early_pause_dedup(10, "check the status", true),
            EarlyPauseDedupDecision::Dispatch {
                text: "check the status".to_string()
            }
        );
        let c1 = ledger
            .dispatch_speculative_clause(
                10,
                0,
                8_000,
                "check the status",
                "parakeet-ultra",
                SideEffectClass::ReadonlyPrefetch,
                vec![],
            )
            .unwrap();
        assert!(ledger.mark_execution_started(&c1.clause_id));

        // Exact repeat is skipped.
        assert_eq!(
            ledger.evaluate_early_pause_dedup(10, "Check the status.", true),
            EarlyPauseDedupDecision::SkipAlreadyCovered {
                clause_id: c1.clause_id.clone()
            }
        );

        // Cumulative prefix extension supersedes c1 immediately (<= 1 ms cancel) with zero overlap!
        let t_sup = Instant::now();
        assert_eq!(
            ledger.evaluate_early_pause_dedup(10, "check the status of redis", true),
            EarlyPauseDedupDecision::SupersededAndDispatch {
                superseded_clause_id: c1.clause_id.clone(),
                text: "check the status of redis".to_string(),
            }
        );
        assert!(t_sup.elapsed() <= Duration::from_millis(5));
        assert!(ledger.get(&c1.clause_id).unwrap().cancel_token.is_cancelled());
        assert_eq!(ledger.get(&c1.clause_id).unwrap().state, SpeculativeState::Superseded);

        let c2 = ledger
            .dispatch_speculative_clause(
                10,
                0,
                16_000,
                "check the status of redis",
                "parakeet-ultra",
                SideEffectClass::ReadonlyPrefetch,
                vec![],
            )
            .unwrap();
        assert!(ledger.mark_execution_started(&c2.clause_id));

        // FinalCommit skips Superseded c1 (ZERO spurious rollback!) and promotes c2!
        let promo_a = ledger.reconcile_final_commit(
            10,
            "check the status of redis",
            &default_correction_phrases(),
        );
        assert!(promo_a.rolled_back.is_empty());
        assert_eq!(promo_a.promoted_clause_ids, vec![c2.clause_id]);
        assert_eq!(promo_a.double_exec_prevented, 1);
        assert!(promo_a.remaining_delta_text.is_empty());
        assert!(promo_a.taint_cleared);

        // Case B: Tick 1 already Completed -> Tick 2 extension defers cleanly to FinalCommit delta!
        let c3 = ledger
            .dispatch_speculative_clause(
                11,
                0,
                8_000,
                "check the status",
                "parakeet-ultra",
                SideEffectClass::ReadonlyPrefetch,
                vec![],
            )
            .unwrap();
        assert!(ledger.mark_execution_started(&c3.clause_id));
        ledger.mark_completed(&c3.clause_id, Ok("status ok".to_string()));
        assert_eq!(
            ledger.evaluate_early_pause_dedup(11, "check the status of redis", true),
            EarlyPauseDedupDecision::DeferExtensionToFinal {
                clause_id: c3.clause_id.clone()
            }
        );
        assert!(!ledger.get(&c3.clause_id).unwrap().cancel_token.is_cancelled());
        let promo_b = ledger.reconcile_final_commit(
            11,
            "check the status of redis",
            &default_correction_phrases(),
        );
        assert!(promo_b.rolled_back.is_empty());
        assert_eq!(promo_b.promoted_clause_ids, vec![c3.clause_id]);
        assert_eq!(promo_b.remaining_delta_text, "of redis");
        assert_eq!(promo_b.double_exec_prevented, 1);
        assert!(promo_b.taint_cleared);
    }

    #[test]
    fn speculative_result_handle_wait_bounded_delivers_and_cancels_promptly() {
        let handle = SpeculativeResultHandle::new();
        let tok = TurnCancelToken::new();
        let barge = AtomicBool::new(false);

        // Completes from another thread and wakes immediately.
        let h_bg = handle.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(15));
            h_bg.complete(Ok("all clear".to_string()));
        });
        assert_eq!(
            handle.wait_bounded(Duration::from_secs(2), &tok, &barge),
            SpeculativeWaitOutcome::Ready(Ok("all clear".to_string()))
        );

        // Barge-in / cancel token aborts within <= 50 ms even on a 15 s wait.
        let pending = SpeculativeResultHandle::new();
        let tok2 = TurnCancelToken::new();
        let barge2 = Arc::new(AtomicBool::new(false));
        let tok_bg = tok2.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(10));
            tok_bg.cancel("barge_in");
        });
        let t0 = Instant::now();
        assert_eq!(
            pending.wait_bounded(Duration::from_secs(15), &tok2, &barge2),
            SpeculativeWaitOutcome::Cancelled
        );
        assert!(t0.elapsed() <= Duration::from_millis(150));

        // Timeout fires cleanly.
        let pending2 = SpeculativeResultHandle::new();
        let tok3 = TurnCancelToken::new();
        assert_eq!(
            pending2.wait_bounded(Duration::from_millis(30), &tok3, &barge2),
            SpeculativeWaitOutcome::TimedOut
        );
    }

    #[test]
    fn slice_after_n_words_handles_repeated_words_and_whitespace_phrases() {
        assert_eq!(
            slice_after_n_words("open the app and open the file", 4),
            "open the file"
        );
        assert_eq!(
            slice_after_n_words("open the app and open the file", 5),
            "the file"
        );
        assert!(contains_phrase("wait   no\tscratch  that please", "scratch that"));
        assert!(!contains_phrase("open the app", "scratch that"));
    }

    #[test]
    fn ai_interruption_mode_gates_polite_vs_banter_and_custom_open_data_mode() {
        let mut fsm = ClauseBoundaryFsm::default();
        fsm.on_speech_start(7, false);
        let gates = EarlyPauseGates {
            quiet_ms: 240,
            speech_ms: 420,
            after_db: -58.0,
            frozen_noise_db: -55.0,
            smart_turn_prob: 0.45,
            owner_verified: true,
            owner_score: Some(0.62),
            echo_detected: false,
            native_eou: false,
            predictive_stable_steps: 0,
        };

        // 1. Polite mode: ZERO mid-sentence interjections guaranteed even on long pause!
        fsm.set_ai_interruption_mode(AiInterruptionModePolicy::polite_fallback());
        let mut long_pause = gates;
        long_pause.quiet_ms = 900;
        assert!(fsm.evaluate_ai_interjection(long_pause, "I think we should run rm -rf").is_none());

        // 2. Watchful mode: waits until 350 ms; fires at >= 350 ms with 12-word cap & safety triggers.
        fsm.set_ai_interruption_mode(AiInterruptionModePolicy::watchful_fallback());
        assert!(fsm.evaluate_ai_interjection(gates, "Wait let me delete the database").is_none());
        let mut watchful_pause = gates;
        watchful_pause.quiet_ms = 360;
        let w = fsm
            .evaluate_ai_interjection(watchful_pause, "Wait let me delete the database")
            .expect("watchful mode should emit interjection ready at 360 ms");
        assert_eq!(w.mode, "watchful");
        assert_eq!(w.max_interjection_words, 12);
        assert_eq!(w.owner_barge_in_budget_ms, 250);
        assert_eq!(w.fade_out_ms, 55);
        assert!(w.trigger_kinds.contains(&"safety_alert".to_string()));

        // 3. Banter mode: fires at >= 200 ms with 10-word cap & playful pushback triggers.
        fsm.set_ai_interruption_mode(AiInterruptionModePolicy::banter_fallback());
        let b = fsm
            .evaluate_ai_interjection(gates, "Tabs are definitely better than spaces")
            .expect("banter mode should emit interjection ready at 240 ms");
        assert_eq!(b.mode, "banter");
        assert_eq!(b.max_interjection_words, 10);
        assert!(b.trigger_kinds.contains(&"conversational_banter".to_string()));

        // 4. Custom open-DATA mode ("coach_strict") works with zero closed enum changes!
        fsm.set_ai_interruption_mode(AiInterruptionModePolicy {
            id: "coach_strict".to_string(),
            label: "Coach Strict".to_string(),
            description: "Quick form corrections.".to_string(),
            allow_mid_sentence_interjection: true,
            min_pause_ms: 150,
            max_interjection_words: 6,
            trigger_kinds: vec!["form_error".to_string()],
        });
        let c = fsm
            .evaluate_ai_interjection(gates, "Keep going with that slide")
            .expect("custom open-DATA mode should emit interjection ready");
        assert_eq!(c.mode, "coach_strict");
        assert_eq!(c.max_interjection_words, 6);
        assert_eq!(c.trigger_kinds, vec!["form_error"]);
    }
}
