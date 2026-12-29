//! Native Rust `/v1/session` WebSocket server implementing the full `Protocol.swift`
//! v1 wire contract (`Envelope` text frames + `MediaFrame` binary PCM16/JPEG frames +
//! mutual HMAC-SHA256 `owner_proof` + bounded 2-lane priority writer + live ONNX &
//! Open-DATA Realtime Multimodal Transport pipeline).

#[path = "../realtime/mod.rs"]
pub mod realtime;

use crate::state::{constant_time_eq, now_epoch_ms, DaemonState, DAEMON_NAME, DAEMON_VERSION};
use crate::voice::audio_capture::{
    AudioCapturePipeline, EarlyPauseTick, MediaFrame, MediaKind, PauseAnswer, PauseVerdict, QuietNeeded, VadEvent,
};
use crate::voice::clause_fsm::{
    AiInterjectionReady, ClauseBoundaryFsm, ClauseFsmAction, ClauseFsmConfig,
    EarlyPauseDedupDecision, PromotionOutcome, RollbackOutcome, SessionSpeculativeLedger,
    SideEffectClass, SpeculativeClauseReceipt, SpeculativeResultHandle, SpeculativeWaitOutcome,
    SPECULATIVE_TAINT_TAG,
};
use crate::voice::ring_buffer::{RING_CAPACITY_SAMPLES, SMART_TURN_WINDOW_SAMPLES};
use crate::voice::turn_pipeline::{asks, ends_a_sentence, route_what_was_said_to};
use crate::voice::hears_with::Listener;
use crate::voice::speaker_gate::{Speaker, SpeakerGateDecision};
use crate::ws::{owner_proof, read_ws_frame_ex, send_ws_close, write_ws_frame, WsFrameEx};
use crate::voice::clause_fsm::TurnCancelToken;
use realtime::{
    default_transport_registry, AudioChunk, AudioRing,
    EnvCredentialProvider, LiveToolSpec, RealtimeEvent, RealtimeTransport,
    ToolWorkerPool, TransportCatalog, TxWakeup, VideoFrame,
};
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::net::TcpStream;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex, Weak};
use std::thread;
use std::time::{Duration, Instant};

static NEXT_EVT_SEQ: AtomicU64 = AtomicU64::new(1);
static NEXT_TURN_SEQ: AtomicU64 = AtomicU64::new(1);

enum SlotState<T> {
    Pending { epoch: u64 },
    Ready { epoch: u64, item: T },
    Skipped,
}

struct TurnQueueInner<T> {
    next_seq: u64,
    next_dispatch_seq: u64,
    cancel_epoch: u64,
    closed: bool,
    slots: BTreeMap<u64, SlotState<T>>,
}

/// Strictly ordered per-session FIFO turn queue with explicit interrupt superseding.
/// - Typed turns (`enqueue_immediate`) and audio turns (`reserve` -> `resolve`) ALWAYS execute
///   in exact arrival order (`1 -> 2 -> 3 -> 4`) with zero silent drops or thread-race reordering.
/// - Explicit interrupts (`interrupt_older_turns`) bump `cancel_epoch` and drop stale older queued
///   slots while allowing subsequent turns to proceed cleanly in FIFO order.
struct SessionTurnQueue<T> {
    /// Whether the person's own app is at the other end. Only then a word or a sound there does what they bound to it: that
    /// can be a yes.
    is_the_persons: AtomicBool,
    inner: Mutex<TurnQueueInner<T>>,
    cvar: Condvar,
}

impl<T> SessionTurnQueue<T> {
    fn new() -> Self {
        Self {
            is_the_persons: AtomicBool::new(false),
            inner: Mutex::new(TurnQueueInner {
                next_seq: 1,
                next_dispatch_seq: 1,
                cancel_epoch: 0,
                closed: false,
                slots: BTreeMap::new(),
            }),
            cvar: Condvar::new(),
        }
    }

    fn enqueue_immediate(&self, item: T) -> (u64, u64) {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let seq = g.next_seq;
        g.next_seq += 1;
        let epoch = g.cancel_epoch;
        g.slots.insert(seq, SlotState::Ready { epoch, item });
        self.cvar.notify_all();
        (seq, epoch)
    }

    fn reserve(self: &Arc<Self>) -> SeqTicket<T> {
        self.take_a_place(None)
    }

    /// For what a person said to an AI. It is no answer that has become old, so no interruption takes it out of the line.
    fn reserve_to_stay(self: &Arc<Self>) -> SeqTicket<T> {
        self.take_a_place(Some(u64::MAX))
    }

    fn take_a_place(self: &Arc<Self>, epoch: Option<u64>) -> SeqTicket<T> {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let seq = g.next_seq;
        g.next_seq += 1;
        let epoch = epoch.unwrap_or(g.cancel_epoch);
        g.slots.insert(seq, SlotState::Pending { epoch });
        SeqTicket {
            queue: Arc::clone(self),
            seq,
            epoch,
            finished: false,
        }
    }

    fn resolve_seq(&self, seq: u64, epoch: u64, item: Option<T>) {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let cur_epoch = g.cancel_epoch;
        if let Some(slot) = g.slots.get_mut(&seq) {
            match item {
                Some(v) if epoch >= cur_epoch => {
                    *slot = SlotState::Ready { epoch, item: v };
                }
                _ => {
                    *slot = SlotState::Skipped;
                }
            }
        }
        self.cvar.notify_all();
    }

    /// Bump epoch and mark all older pending/ready turns as skipped so explicit barge-in / stop
    /// never executes stale pre-interrupt turns.
    #[cfg(test)]
    fn interrupt_older_turns(&self) -> u64 {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        g.cancel_epoch += 1;
        let cur = g.cancel_epoch;
        for slot in g.slots.values_mut() {
            let stale = match slot {
                SlotState::Pending { epoch } | SlotState::Ready { epoch, .. } => *epoch < cur,
                SlotState::Skipped => false,
            };
            if stale {
                *slot = SlotState::Skipped;
            }
        }
        self.cvar.notify_all();
        cur
    }

    /// Atomically bump `cancel_epoch`, mark all older queued turns `Skipped`, and raise
    /// `barge_in_cancel` while holding the queue lock so `clear_cancel_if_current` on the
    /// worker thread can never observe a stale epoch and clear a fresh active barge-in.
    fn interrupt_older_turns_and_cancel(&self, barge_in_cancel: &AtomicBool) -> u64 {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        g.cancel_epoch += 1;
        let cur = g.cancel_epoch;
        barge_in_cancel.store(true, Ordering::Release);
        for slot in g.slots.values_mut() {
            let stale = match slot {
                SlotState::Pending { epoch } => *epoch < cur,
                SlotState::Ready { epoch, .. } => *epoch < cur,
                SlotState::Skipped => false,
            };
            if stale {
                *slot = SlotState::Skipped;
            }
        }
        self.cvar.notify_all();
        cur
    }

    fn close(&self) {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        g.closed = true;
        self.cvar.notify_all();
    }

    fn current_cancel_epoch(&self) -> u64 {
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        g.cancel_epoch
    }

    /// Atomically verify `queue_epoch` is still current under the queue lock and clear any stale
    /// `barge_in_cancel` flag left over from an earlier interrupted turn. Returns `false` if a
    /// newer interrupt has already superseded `queue_epoch`.
    fn clear_cancel_if_current(&self, queue_epoch: u64, barge_in_cancel: &AtomicBool) -> bool {
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if queue_epoch < g.cancel_epoch {
            return false;
        }
        barge_in_cancel.store(false, Ordering::Release);
        true
    }

    fn pop_next_ready(&self) -> Option<T> {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            while let Some(slot) = g.slots.get(&g.next_dispatch_seq) {
                match slot {
                    SlotState::Skipped => {
                        let k = g.next_dispatch_seq;
                        g.slots.remove(&k);
                        g.next_dispatch_seq += 1;
                    }
                    SlotState::Ready { epoch, .. } => {
                        let k = g.next_dispatch_seq;
                        let cur_epoch = g.cancel_epoch;
                        let is_stale = *epoch < cur_epoch;
                        let removed = g.slots.remove(&k);
                        g.next_dispatch_seq += 1;
                        if !is_stale {
                            if let Some(SlotState::Ready { item, .. }) = removed {
                                return Some(item);
                            }
                        }
                    }
                    SlotState::Pending { .. } => break,
                }
            }
            if g.closed {
                return None;
            }
            g = self.cvar.wait(g).unwrap_or_else(|e| e.into_inner());
        }
    }
}

/// RAII ticket for an in-flight audio STT/gate turn; automatically marks the slot skipped on drop
/// so an early return or error never stalls subsequent queued turns.
struct SeqTicket<T> {
    queue: Arc<SessionTurnQueue<T>>,
    seq: u64,
    epoch: u64,
    finished: bool,
}

impl<T> SeqTicket<T> {
    fn epoch(&self) -> u64 {
        self.epoch
    }

    fn resolve(mut self, item: T) {
        self.finished = true;
        self.queue.resolve_seq(self.seq, self.epoch, Some(item));
    }

    fn skip(mut self) {
        self.finished = true;
        self.queue.resolve_seq(self.seq, self.epoch, None);
    }
}

impl<T> Drop for SeqTicket<T> {
    fn drop(&mut self) {
        if !self.finished {
            self.queue.resolve_seq(self.seq, self.epoch, None);
        }
    }
}

struct PromotedSpeculativeDelivery {
    clause_id: String,
    fallback_text: String,
    result_handle: SpeculativeResultHandle,
    cancel_token: TurnCancelToken,
}

enum Origin {
    Typed,
    Voice(Speaker),
    // Keep only the recipients, in speaking order even when transcription finishes out of order.
    KeptOut(Vec<String>),
}

struct QueuedTurn {
    origin: Origin,
    session_id: String,
    turn_event_id: String,
    capture_mode: String,
    synthesize_only_tts: bool,
    text: String,
    user_transcript_to_emit: Option<String>,
    utterance_epoch: u64,
    queue_epoch: u64,
    turn_id: u64,
    vad_end_ms: u64,
    stt_ms: f64,
    gate_ms: f64,
    gate_score: f64,
    t_pipeline: Instant,
    promoted_speculative: Option<PromotedSpeculativeDelivery>,
}

/// Stream a verified, non-echo partial user transcript into chat while the user is still speaking.
/// Deduplicates consecutive identical hypotheses for the same `utterance_epoch`.
fn emit_user_partial_transcript(
    tx: &SessionOutboundTx,
    session_id: &str,
    started: Instant,
    utterance_epoch: u64,
    text: &str,
    owner_verified: bool,
    echo_detected: bool,
    last_user_partial: &Mutex<(u64, String)>,
) -> bool {
    if !owner_verified || echo_detected {
        return false;
    }
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return false;
    }
    if let Ok(mut last) = last_user_partial.lock() {
        if last.0 == utterance_epoch && last.1 == trimmed {
            return false;
        }
        *last = (utterance_epoch, trimmed.to_string());
    }
    send_envelope(
        tx,
        "live.transcript",
        Some(session_id),
        started,
        json!({
            "role": "user",
            "text": trimmed,
            "partial": true,
            "final": false,
            "utterance_epoch": utterance_epoch,
        }),
    );
    true
}

/// What they said is over, and nobody listens to it any more. Another program has said nothing, so it changes nothing.
fn nobody_listens(state: &DaemonState, queue: &SessionTurnQueue<QueuedTurn>) {
    if queue.is_the_persons.load(Ordering::Acquire) { state.listen(Vec::new()); }
}

fn say_it_listens_again(tx: &SessionOutboundTx, session_id: &str, started: Instant, why: &str) {
    send_envelope(tx, "computer.label.updated", Some(session_id), started, json!({ "label": "Listening", "detail": why }));
}

/// Emit the authoritative finalized user transcript (`partial: false, final: true`) with
/// monotonic `utterance_epoch` and `turn_seq` strictly BEFORE any agent reply for this turn.
/// Without a word in it, it was for nobody, and the app takes away what it showed while they said it.
fn emit_user_final_transcript(
    tx: &SessionOutboundTx,
    session_id: &str,
    started: Instant,
    text: &str,
    utterance_epoch: u64,
    turn_id: u64,
    turn_event_id: &str,
    speaker: Option<&Speaker>,
) {
    send_envelope(
        tx,
        "live.transcript",
        Some(session_id),
        started,
        json!({
            "role": "user",
            "text": text.trim(),
            "speaker": speaker,
            "partial": false,
            "final": true,
            "utterance_epoch": utterance_epoch,
            "turn_seq": turn_id,
            "event_id": turn_event_id,
        }),
    );
}

/// Execute one FIFO-ordered turn, guaranteeing:
/// 1. Stale turns from before an interrupt are skipped without touching `barge_in_cancel`.
/// 2. Fresh turns atomically clear any stale `barge_in_cancel` left by a prior interrupted turn
///    so TTS and promoted speculative replies are NEVER silently suppressed on the next turn.
/// 3. The user's finalized `live.transcript` (`partial: false, final: true`) is emitted strictly
///    BEFORE `deliver_promoted_speculative_turn` or `run_routed_reply` can emit any `say` or
///    agent `live.transcript`.
#[allow(clippy::too_many_arguments)]
fn execute_queued_turn(
    queue: &SessionTurnQueue<QueuedTurn>,
    job: QueuedTurn,
    state: &Arc<DaemonState>,
    tts_playing: &Arc<AtomicBool>,
    tts_active_speakers: &Arc<AtomicU64>,
    barge_in_cancel: &Arc<AtomicBool>,
    mic_paused: &Arc<AtomicBool>,
    spec_ledger: &Arc<Mutex<SessionSpeculativeLedger>>,
    peer_streams: &PeerStreamsMap,
    tx: &SessionOutboundTx,
    started: Instant,
) {
    if !queue.clear_cancel_if_current(job.queue_epoch, barge_in_cancel) {
        return;
    }
    // Another program's words are not the person's, so nobody gets them.
    if !queue.is_the_persons.load(Ordering::Acquire) {
        send_envelope(tx, "error", Some(&job.session_id), started, json!({ "code": "not_the_person", "message": "xDive takes words only from the person's own app." }));
        return;
    }
    let speaker = match &job.origin {
        Origin::KeptOut(keys) => {
            state.room().kept_out(keys.clone());
            return;
        }
        Origin::Voice(speaker) => Some(speaker),
        Origin::Typed => None,
    };
    let heard = job.user_transcript_to_emit.as_deref();
    let tell_the_app = |words: &str| emit_user_final_transcript(tx, &job.session_id, started, words, job.utterance_epoch, job.turn_id, &job.turn_event_id, speaker);
    // Lone filler guard ("um", "uh", whatever the row of its mode lets go): classify as stay_quiet before
    // emitting any user transcript or waking any peer!
    if state.is_lone_filler(&job.capture_mode, &job.text) {
        if heard.is_some() { tell_the_app(""); }
        send_envelope(
            tx,
            "coordinator:silent_ack",
            Some(&job.session_id),
            started,
            json!({
                "reason": "lone_filler",
                "turn_id": job.turn_id,
            }),
        );
        state.broadcast_ws(&json!({
            "type": "coordinator:silent_ack",
            "reason": "lone_filler",
            "session_id": job.session_id,
            "turn_id": job.turn_id,
        }));
        say_it_listens_again(tx, &job.session_id, started, "lone_filler");
        return;
    }
    let voice_rt = state.voice_runtime();
    let profile = voice_rt.turn_profile();
    let ends_the_call = profile.is_end_call_command(&job.text);
    let spoken = job.user_transcript_to_emit.as_deref().unwrap_or(&job.text);
    let bound = (!ends_the_call).then(|| state.sound_gestures().bound_operation("voice_phrase", spoken).or_else(|| state.moments().takes("voice_phrase", spoken))).flatten();
    // Whatever xdive does with it itself was for xdive. Of any other sentence the app hears only when it is clear whom it is for (`run_routed_reply`).
    if let Some(words) = heard.filter(|_| ends_the_call || bound.is_some()) {
        tell_the_app(words);
    }
    let heard = heard.map(|words| (words, job.utterance_epoch));
    if ends_the_call {
        if let Some(ref promoted) = job.promoted_speculative {
            promoted.cancel_token.cancel("voice_end_call");
        }
        for (ep, rbs) in
            rollback_active_speculative_epochs(spec_ledger, job.utterance_epoch, "voice_end_call")
        {
            emit_speculative_rollbacks(state, tx, &job.session_id, started, ep, &rbs);
        }
        // Synchronously cancel & close any active live transports BEFORE emitting `live.state { on: false }`
        // so a restarted Live call can never be killed by a stale pending flag and no transport leaks.
        for transport in stop_all_peer_streams(peer_streams, "voice_end_call") {
            transport.close(1000, "voice_end_call");
        }
        mic_paused.store(true, Ordering::Release);
        barge_in_cancel.store(true, Ordering::Release);
        tts_playing.store(false, Ordering::Release);
        tx.bump_playback_gen();
        voice_rt.be_quiet();

        let ack_text = profile.end_call_policy.ack_text.trim();
        if !ack_text.is_empty() {
            send_envelope(
                tx,
                "say",
                Some(&job.session_id),
                started,
                json!({ "text": ack_text, "turn_seq": job.turn_id }),
            );
            send_envelope(
                tx,
                "live.transcript",
                Some(&job.session_id),
                started,
                json!({
                    "role": "agent",
                    "text": ack_text,
                    "partial": false,
                    "final": true,
                    "turn_seq": job.turn_id,
                }),
            );
        }
        send_envelope(
            tx,
            "mic.state",
            Some(&job.session_id),
            started,
            json!({
                "state": "paused",
                "how": "voice",
                "resume_phrases": DEFAULT_RESUME_PHRASES,
            }),
        );
        send_envelope(
            tx,
            "live.activity",
            Some(&job.session_id),
            started,
            json!({ "who": "agent", "active": false }),
        );
        send_envelope(
            tx,
            "live.state",
            Some(&job.session_id),
            started,
            json!({ "on": false, "reason": "voice_end_call" }),
        );
        send_envelope(
            tx,
            "computer.label.updated",
            Some(&job.session_id),
            started,
            json!({ "label": "Idle", "detail": "voice_end_call" }),
        );
        send_envelope(
            tx,
            "coordinator:done",
            Some(&job.session_id),
            started,
            json!({ "reason": "voice_end_call" }),
        );
        state.broadcast_ws(&json!({ "type": "coordinator:done", "reason": "voice_end_call" }));
        eprintln!(
            "[voice] turn={} action=end_call live_on=false mic_state=paused reason=voice_end_call",
            job.turn_id
        );
        return;
    }
    // A phrase someone bound in Settings > Triggers does its job instead of being answered.
    if let Some(operation) = bound {
        if let Some(ref promoted) = job.promoted_speculative {
            promoted.cancel_token.cancel("voice_trigger");
        }
        for (ep, rbs) in rollback_active_speculative_epochs(spec_ledger, job.utterance_epoch, "voice_trigger") {
            emit_speculative_rollbacks(state, tx, &job.session_id, started, ep, &rbs);
        }
        crate::sound_gestures::dispatch_sound_gesture_operation(state, &operation, &json!({ "modality": "voice_phrase", "key": spoken }));
        send_envelope(tx, "computer.label.updated", Some(&job.session_id), started, json!({ "label": "Listening" }));
        state.broadcast_ws(&json!({ "type": "coordinator:done", "reason": "voice_trigger" }));
        eprintln!("[voice] turn={} action=trigger operation={operation}", job.turn_id);
        return;
    }
    let waits = || each_wait(peer_streams, |waits| waits.asks(waits.said));
    let live = (speaker.is_some() && a_live_voice_has_it(state, &job.capture_mode, peer_streams)).then_some(&waits as &dyn Fn());
    if let Some(promoted) = job.promoted_speculative {
        deliver_promoted_speculative_turn(
            state,
            &job.session_id,
            job.synthesize_only_tts,
            promoted,
            heard,
            speaker,
            live,
            job.turn_id,
            job.vad_end_ms,
            job.stt_ms,
            job.gate_ms,
            job.gate_score,
            job.t_pipeline,
            tts_playing,
            tts_active_speakers,
            barge_in_cancel,
            mic_paused,
            tx,
            started,
        );
    } else {
        run_routed_reply(
            state,
            &job.session_id,
            &job.turn_event_id,
            &job.capture_mode,
            job.synthesize_only_tts,
            &job.text,
            heard,
            speaker,
            live,
            job.turn_id,
            job.vad_end_ms,
            job.stt_ms,
            job.gate_ms,
            job.gate_score,
            job.t_pipeline,
            tts_playing,
            tts_active_speakers,
            barge_in_cancel,
            mic_paused,
            tx,
            started,
        );
    }
}

fn dec_active_speakers(active_speakers: &AtomicU64) -> u64 {
    let mut cur = active_speakers.load(Ordering::Acquire);
    loop {
        let next = cur.saturating_sub(1);
        match active_speakers.compare_exchange_weak(
            cur,
            next,
            Ordering::AcqRel,
            Ordering::Acquire,
        ) {
            Ok(_) => return next,
            Err(observed) => cur = observed,
        }
    }
}

/// Ref-counted guard coordinating `tts_playing` across main turns and AI interjections so an
/// interjection finishing NEVER clears `tts_playing` if a main turn started speaking.
struct TtsSpeakerGuard {
    tts_playing: Arc<AtomicBool>,
    active_speakers: Arc<AtomicU64>,
}

impl TtsSpeakerGuard {
    fn acquire_and_mark_playing(
        tts_playing: &Arc<AtomicBool>,
        active_speakers: &Arc<AtomicU64>,
    ) -> Self {
        active_speakers.fetch_add(1, Ordering::AcqRel);
        tts_playing.store(true, Ordering::Release);
        Self {
            tts_playing: Arc::clone(tts_playing),
            active_speakers: Arc::clone(active_speakers),
        }
    }

    fn acquire_observer(
        tts_playing: &Arc<AtomicBool>,
        active_speakers: &Arc<AtomicU64>,
    ) -> Self {
        active_speakers.fetch_add(1, Ordering::AcqRel);
        Self {
            tts_playing: Arc::clone(tts_playing),
            active_speakers: Arc::clone(active_speakers),
        }
    }
}

impl Drop for TtsSpeakerGuard {
    fn drop(&mut self) {
        if dec_active_speakers(&self.active_speakers) == 0 {
            self.tts_playing.store(false, Ordering::Release);
        }
    }
}

fn cancel_active_interjection(
    slot: &Arc<Mutex<Option<(u64, TurnCancelToken)>>>,
    reason: &str,
) {
    let tok = slot
        .lock()
        .ok()
        .and_then(|mut g| g.take().map(|(_, t)| t));
    if let Some(t) = tok {
        t.cancel(reason);
    }
}

fn rollback_active_speculative_epochs(
    spec_ledger: &Arc<Mutex<SessionSpeculativeLedger>>,
    current_epoch: u64,
    reason: &str,
) -> Vec<(u64, Vec<RollbackOutcome>)> {
    let Ok(mut ledger) = spec_ledger.lock() else {
        return Vec::new();
    };
    let mut epochs = ledger.active_epochs();
    if !epochs.contains(&current_epoch) {
        epochs.push(current_epoch);
    }
    let mut out = Vec::new();
    for ep in epochs {
        let rbs = ledger.rollback_epoch(ep, reason);
        if !rbs.is_empty() {
            out.push((ep, rbs));
        }
    }
    out
}

/// What the app is told anew for: who is there, what they are called and sound like, and how they are right now. Not what they work on, which
/// changes every two seconds, so that a face under the pointer never flickers.
fn what_counts_as_a_change(actors: &Value) -> Value {
    let of = |row: &Value| ["id", "name", "voice", "status", "speaking", "rests", "at_work"].map(|field| row[field].clone());
    actors.as_array().into_iter().flatten().map(|row| json!(of(row))).collect()
}

fn build_agents_payload(actors: &Value) -> Value {
    let arr = actors
        .as_array()
        .map(|list| {
            list.iter()
                .filter_map(|a| {
                    let id = a.get("id").and_then(|v| v.as_str())?;
                    let name = a
                        .get("name")
                        .or_else(|| a.get("chosen"))
                        .or_else(|| a.get("given"))
                        .and_then(|v| v.as_str())
                        .unwrap_or(id);
                    let kind = a
                        .get("provider")
                        .or_else(|| a.get("kind"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("ai");
                    let seat_key = a
                        .get("seat_key")
                        .and_then(|v| v.as_str())
                        .unwrap_or(id);
                    let voice = a.get("voice").and_then(|v| v.as_str()).unwrap_or("");
                    Some(json!({
                        "id": id,
                        "name": name,
                        "kind": kind,
                        "seat": {
                            "key": seat_key,
                            "name": name,
                            "voice": voice,
                        }
                    }))
                })
                .collect::<Vec<Value>>()
        })
        .unwrap_or_default();
    Value::Array(arr)
}

pub(super) const DEFAULT_RESUME_PHRASES: &[&str] = &["xdive listen", "unmute", "wake up"];
const SESSION_CONTROL_QUEUE_CAP: usize = 256;
const SESSION_AUDIO_RING_CAP: usize = 64;
const SESSION_TOOL_WORKERS: usize = 8;

enum OutboundWs {
    Text(String),
    #[allow(dead_code)]
    Binary(Vec<u8>),
    Pong(Vec<u8>),
    Ping(Vec<u8>),
    Close(u16, String),
}

/// Bounded 2-lane priority outbound writer handle (`Pattern 7`, `Pattern 20`, `Pattern 60`):
/// - Lane 1: `control` (`sync_channel(256)` — envelopes, cancel, pong, close; never stalls behind audio)
/// - Lane 2: `audio_out` (`AudioRing(64)` drop-oldest tagged with `playback_gen: AtomicU64` for O(1) barge-in flush)
#[derive(Clone)]
struct SessionOutboundTx {
    control: mpsc::SyncSender<OutboundWs>,
    audio_out: Arc<AudioRing>,
    playback_gen: Arc<AtomicU64>,
    wakeup: Arc<TxWakeup>,
    closed: Arc<AtomicBool>,
}

struct SessionOutboundRx {
    control: mpsc::Receiver<OutboundWs>,
    audio_out: Arc<AudioRing>,
    playback_gen: Arc<AtomicU64>,
    wakeup: Arc<TxWakeup>,
    closed: Arc<AtomicBool>,
}

impl SessionOutboundTx {
    fn new_pair(control_cap: usize, audio_cap: usize) -> (Self, SessionOutboundRx) {
        let wakeup = Arc::new(TxWakeup::new());
        let (ctrl_tx, ctrl_rx) = mpsc::sync_channel::<OutboundWs>(control_cap.max(8));
        let audio_out = Arc::new(AudioRing::new(audio_cap.max(1), 0, Arc::clone(&wakeup)));
        let playback_gen = Arc::new(AtomicU64::new(0));
        let closed = Arc::new(AtomicBool::new(false));
        (
            Self {
                control: ctrl_tx,
                audio_out: Arc::clone(&audio_out),
                playback_gen: Arc::clone(&playback_gen),
                wakeup: Arc::clone(&wakeup),
                closed: Arc::clone(&closed),
            },
            SessionOutboundRx {
                control: ctrl_rx,
                audio_out,
                playback_gen,
                wakeup,
                closed,
            },
        )
    }

    fn send(&self, msg: OutboundWs) -> Result<(), ()> {
        if self.closed.load(Ordering::Acquire) {
            return Err(());
        }
        let res = self.control.try_send(msg).map_err(|_| ());
        self.wakeup.notify();
        res
    }

    /// Like `send`, but waits while the writer is behind instead of failing on a full queue.
    fn send_waiting(&self, msg: OutboundWs) -> Result<(), ()> {
        let res = self.control.send(msg).map_err(|_| ());
        self.wakeup.notify();
        res
    }

    fn push_audio_out(&self, pcm16_le: Vec<u8>, sample_rate_hz: u32, seq: u64) {
        if self.closed.load(Ordering::Acquire) {
            return;
        }
        let g = self.playback_gen.load(Ordering::Acquire);
        self.audio_out
            .push_drop_oldest(AudioChunk::new(pcm16_le, sample_rate_hz, seq).with_generation(g));
    }

    fn bump_playback_gen(&self) -> u64 {
        let next = self.playback_gen.fetch_add(1, Ordering::AcqRel) + 1;
        self.audio_out.flush_below_gen(next);
        self.wakeup.notify();
        next
    }

    fn close_writer(&self) {
        self.closed.store(true, Ordering::Release);
        self.wakeup.notify();
    }
}

fn next_event_id() -> String {
    let seq = NEXT_EVT_SEQ.fetch_add(1, Ordering::Relaxed);
    let ms = (now_epoch_ms() as u64) & 0xffff_ffff_ffff;
    format!("evt_{ms:012x}{seq:08x}")
}

fn make_envelope(
    msg_type: &str,
    session_id: Option<&str>,
    ts: f64,
    data: Value,
) -> Value {
    let mut obj = Map::new();
    obj.insert("type".to_string(), Value::String(msg_type.to_string()));
    obj.insert("id".to_string(), Value::String(next_event_id()));
    if let Some(sid) = session_id {
        obj.insert("session".to_string(), Value::String(sid.to_string()));
    }
    obj.insert("ts".to_string(), json!(ts));
    obj.insert("data".to_string(), data);
    Value::Object(obj)
}

fn send_envelope(
    tx: &SessionOutboundTx,
    msg_type: &str,
    session_id: Option<&str>,
    started: Instant,
    data: Value,
) {
    let env = make_envelope(msg_type, session_id, started.elapsed().as_secs_f64(), data);
    if let Ok(s) = serde_json::to_string(&env) {
        let _ = tx.send(OutboundWs::Text(s));
    }
}

fn send_raw_json(tx: &SessionOutboundTx, val: &Value) {
    if let Ok(s) = serde_json::to_string(val) {
        let _ = tx.send(OutboundWs::Text(s));
    }
}

pub const DEFAULT_PEER_STREAM_KEY: &str = "default";

pub struct LiveTransportSlot {
    live_on: bool,
    live_transport: Option<Arc<dyn RealtimeTransport>>,
    live_cancel: TurnCancelToken,
    waits: Arc<Mutex<Waits>>,
}

/// How long somebody waits for a live voice until they're told that nothing comes.
const LIVE_ANSWERS: Duration = if cfg!(test) { Duration::from_millis(1_500) } else { super::thinks_with::MOST };

/// What somebody asked a live voice and still waits for. Not every maker says that it has heard a question, so xdive's own ears start the clock, too.
#[derive(Default)]
struct Waits {
    since: Option<Instant>,
    /// When they began to speak last, and when they began what they've just finished saying.
    began: Option<Instant>,
    said: Option<Instant>,
    /// When something came back last: an answer, or why there is none.
    got: Option<Instant>,
    told: Option<&'static str>,
}

impl Waits {
    /// They speak again. Whatever they still wait for has all its time once more.
    fn speaks(&mut self) {
        let now = Some(Instant::now());
        (self.began, self.since) = (now, self.since.and(now));
    }

    /// They've asked something, and nothing has come back since they began to.
    fn asks(&mut self, began: Option<Instant>) {
        if self.got.is_none() || self.got < began { self.since = Some(Instant::now()); }
    }

    fn gets(&mut self, told: Option<&'static str>) {
        (self.since, self.got, self.told) = (None, Some(Instant::now()), told);
    }

    /// The same reason twice for one question is once too often.
    fn is_told(&self, cause: &'static str) -> bool {
        self.told == Some(cause) && self.since.is_none() && self.began < self.got
    }
}

/// With the clock of every live voice they talk with.
fn each_wait(streams: &PeerStreamsMap, mut then: impl FnMut(&mut Waits)) {
    for slot in streams.lock().unwrap_or_else(|e| e.into_inner()).values() {
        then(&mut slot.waits.lock().unwrap_or_else(|e| e.into_inner()));
    }
}

impl Default for LiveTransportSlot {
    fn default() -> Self {
        Self::new()
    }
}

impl LiveTransportSlot {
    pub fn new() -> Self {
        Self {
            live_on: false,
            live_transport: None,
            live_cancel: TurnCancelToken::new(),
            waits: Arc::default(),
        }
    }

    pub fn is_live_on(&self) -> bool {
        self.live_on
    }

    pub fn current_transport(&self) -> Option<Arc<dyn RealtimeTransport>> {
        self.live_transport.as_ref().map(Arc::clone)
    }

    pub fn start_live(
        &mut self,
        transport: Arc<dyn RealtimeTransport>,
        cancel: TurnCancelToken,
    ) -> Option<Arc<dyn RealtimeTransport>> {
        self.live_cancel.cancel("restarted");
        let prev = self.live_transport.replace(transport);
        self.live_cancel = cancel;
        self.live_on = true;
        self.waits = Arc::default();
        prev
    }

    pub fn stop_and_take(&mut self, reason: &str) -> Option<Arc<dyn RealtimeTransport>> {
        self.live_on = false;
        self.live_cancel.cancel(reason);
        self.live_cancel = TurnCancelToken::new();
        self.live_transport.take()
    }
}

pub type PeerStreamsMap = Arc<Mutex<BTreeMap<String, LiveTransportSlot>>>;

pub fn allocate_peer_stream(streams: &PeerStreamsMap, peer_id: &str) {
    let mut g = streams.lock().unwrap_or_else(|e| e.into_inner());
    g.entry(peer_id.to_string()).or_default();
}

pub fn remove_peer_stream(
    streams: &PeerStreamsMap,
    peer_id: &str,
    reason: &str,
) -> (bool, Option<Arc<dyn RealtimeTransport>>) {
    let mut g = streams.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(mut slot) = g.remove(peer_id) {
        (true, slot.stop_and_take(reason))
    } else {
        (false, None)
    }
}

pub fn peer_stream_count(streams: &PeerStreamsMap) -> usize {
    streams.lock().unwrap_or_else(|e| e.into_inner()).len()
}

pub fn peer_stream_ids(streams: &PeerStreamsMap) -> Vec<String> {
    streams
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .keys()
        .cloned()
        .collect()
}

fn start_peer_stream(
    streams: &PeerStreamsMap,
    peer_id: &str,
    transport: Arc<dyn RealtimeTransport>,
    cancel: TurnCancelToken,
) -> Option<Arc<dyn RealtimeTransport>> {
    streams
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .entry(peer_id.to_string())
        .or_default()
        .start_live(transport, cancel)
}

fn stop_peer_stream(
    streams: &PeerStreamsMap,
    peer_id: &str,
    reason: &str,
) -> Option<Arc<dyn RealtimeTransport>> {
    streams
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get_mut(peer_id)
        .and_then(|s| s.stop_and_take(reason))
}

fn stop_all_peer_streams(
    streams: &PeerStreamsMap,
    reason: &str,
) -> Vec<Arc<dyn RealtimeTransport>> {
    let mut g = streams.lock().unwrap_or_else(|e| e.into_inner());
    g.values_mut()
        .filter_map(|s| s.stop_and_take(reason))
        .collect()
}

/// A live voice they talk with hears this and answers over its own connection, or has just said why it can't. So nobody else has to answer, and nobody has
/// missed it.
fn a_live_voice_has_it(state: &DaemonState, mode: &str, streams: &PeerStreamsMap) -> bool {
    let mut has_said_why = false;
    each_wait(streams, |waits| has_said_why |= waits.told.is_some() && waits.got > waits.said);
    state.capture_mode(mode)["route_only_to_live_stream_capable"] == true
        && (has_said_why || all_live_peer_transports(streams).iter().any(|live| live.is_connected() && live.descriptor().effective_dialect() != "local_cascade_inproc"))
}

fn any_peer_stream_live(streams: &PeerStreamsMap) -> bool {
    streams
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .values()
        .any(|s| s.is_live_on())
}

fn all_live_peer_transports(streams: &PeerStreamsMap) -> Vec<Arc<dyn RealtimeTransport>> {
    streams
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .values()
        .filter_map(|s| s.current_transport())
        .collect()
}

fn live_adapter(engine: &Value) -> Option<&str> {
    engine["transport_adapter_id"].as_str().filter(|id| !id.trim().is_empty())
        .or_else(|| engine["id"].as_str())
}

/// Use only the selected route. A server with its own URL gets a fresh
/// descriptor without borrowing any other service's credentials.
fn select_live_route(catalog: &mut TransportCatalog, engine: &Value) -> Option<()> {
    let id = live_adapter(engine)?;
    if engine["enabled"] == false || id == "auto" || id == catalog.auto_mode_alias { return None; }
    let local = super::who_gets_the_voice(engine).is_none();
    let address = ["base_url", "default_endpoint", "endpoint", "url"].iter().find_map(|key| engine[*key].as_str());
    if !catalog.adapters.contains_key(id) {
        let url = address?;
        let at = realtime::WsUrl::parse(url).ok()?;
        if !local && !at.is_tls { return None; }
        let desc = serde_json::from_value(json!({
            "id": id, "kind": "external_duplex", "local_voice": local,
            "wire_dialect": engine["wire_dialect"].as_str()?,
            "endpoint": { "url_template": url, "default_host": at.host }
        })).ok()?;
        catalog.adapters.insert(id.to_string(), desc);
    }
    let desc = catalog.adapters.get_mut(id)?;
    if desc.id != id || engine["wire_dialect"] != desc.effective_dialect() { return None; }
    if desc.kind != "cascaded_duplex" {
        if desc.endpoint.url_template.is_empty() {
            let url = address?;
            desc.endpoint.default_host = realtime::WsUrl::parse(url).ok()?.host;
            desc.endpoint.url_template = url.to_string();
        }
        let dest = realtime::WsUrl::parse(&desc.resolve_ws_url().ok()?).ok()?;
        if let Some(url) = address {
            let named = realtime::WsUrl::parse(url).ok()?;
            if (named.host, named.port) != (dest.host.clone(), dest.port) { return None; }
        }
        if local {
            if !crate::endpoint_cfg::is_loopback_host(&dest.host) { return None; }
        } else if !dest.is_tls || dest.host != desc.endpoint.default_host || desc.local_voice {
            return None;
        }
    }
    desc.fallback_adapter = None;
    desc.fallback_kind = None;
    Some(())
}

fn stream_key_from_data(data: &Value) -> String {
    data.get("peer_id")
        .or_else(|| data.get("target_peer_id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(DEFAULT_PEER_STREAM_KEY)
        .to_string()
}

/// Whoever begins to talk up to a second before they click means whom they click. The 300 ms before the first word are in it, too.
const WITH_THE_CLICK_SAMPLES: usize = 1_300 * 16;

/// Somebody talks hands free. The table says how they are heard, by whom they have chosen, and that can change at any time.
struct HandsFree {
    /// Whom they had chosen when it was last looked at, and when that was.
    chosen: Vec<String>,
    looked: Instant,
    /// When the open thought was said, once they've clicked somebody else before it was over.
    said: Option<Instant>,
    /// Since when the microphone is open.
    opened: Instant,
    /// Since when it has been quiet, and when somebody was last in the middle of a thought.
    quiet: Instant,
    heard: Instant,
    /// After how much quiet it closes: before anybody of us had a word from them, and later. Never, where the row of the mode has no number.
    closes: [Option<Duration>; 2],
    /// They have switched it off in the middle of a thought, and its end is still on its way.
    lets_go: bool,
    /// Whether what turns sound into words was loaded when the app was told last.
    ready: bool,
    /// Gone as soon as the microphone is closed.
    _waits: Arc<()>,
}

struct SessionRuntimeState {
    session_id: String,
    /// What this connection shows: the person's screen, or one AI's own desktop.
    screen: Arc<crate::computer_rpc::ComputerRpcHub>,
    is_desk: bool,
    session_open: bool,
    is_owner: bool,
    mic_state: String,
    input_sample_rate: u32,
    /// The person pressed the talk key for this: they mean it, so it is never dropped as someone else's voice.
    pressed_to_talk: bool,
    disclosed_voice: Option<Value>,
    live_provider: Option<String>,
    live_adapter_id: Option<String>,
    peer_streams: PeerStreamsMap,
    tool_pool: Arc<ToolWorkerPool>,
    audio_seq: u64,
    mode: String,
    target_app: Option<String>,
    frontmost_app: Option<String>,
    synthesize_only_tts: bool,
    clock_offset_s: Option<f64>,
    session_cancel: TurnCancelToken,
    active_utterance_epoch: Arc<AtomicU64>,
    last_user_partial: Arc<Mutex<(u64, String)>>,
    last_interjection_epoch: Arc<AtomicU64>,
    active_interjection_cancel: Arc<Mutex<Option<(u64, TurnCancelToken)>>>,
    tts_active_speakers: Arc<AtomicU64>,
    clause_fsm: Arc<Mutex<ClauseBoundaryFsm>>,
    spec_ledger: Arc<Mutex<SessionSpeculativeLedger>>,
    early_pause_busy: Arc<AtomicBool>,
    last_look_at: Option<Instant>,
    look_busy: Arc<AtomicBool>,
    hands_free: Option<HandsFree>,
}

/// Entrypoint called by `ws.rs` after RFC 6455 HTTP 101 upgrade on `/v1/session`.
pub fn run_native_session_ws(mut stream: TcpStream, state: Arc<DaemonState>) {
    crate::live_pictures::somebody_waits();
    let started = Instant::now();
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(30)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));

    let Ok(mut writer_stream) = stream.try_clone() else {
        return;
    };
    let (tx, rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
    let (rpc_tx, rpc_rx) = mpsc::channel::<String>();

    // Forward computer_rpc outbound JSON envelopes onto the bounded priority WS writer.
    let tx_rpc_bridge = tx.clone();
    let rpc_bridge_handle = thread::Builder::new()
        .name("xdive-session-rpc-bridge".to_string())
        .spawn(move || {
            while let Ok(frame_json) = rpc_rx.recv() {
                if tx_rpc_bridge.send_waiting(OutboundWs::Text(frame_json)).is_err() {
                    break;
                }
            }
        });

    // Dedicated bounded 2-lane priority writer thread (Pattern 60):
    // Control lane always preempts AudioOut ring; stale audio invalidated in O(1) via playback_gen.
    let writer_handle = thread::Builder::new()
        .name("xdive-session-ws-tx".to_string())
        .spawn(move || {
            crate::live_pictures::somebody_waits();
            let mut audio_out_seq = 0u32;
            loop {
                let mut did_work = false;
                // Lane 1: Control (reliable, highest priority)
                while let Ok(msg) = rx.control.try_recv() {
                    did_work = true;
                    let res = match msg {
                        OutboundWs::Text(s) => write_ws_frame(&mut writer_stream, 0x1, s.as_bytes()),
                        OutboundWs::Binary(b) => write_ws_frame(&mut writer_stream, 0x2, &b),
                        OutboundWs::Pong(p) => write_ws_frame(&mut writer_stream, 0xA, &p),
                        OutboundWs::Ping(p) => write_ws_frame(&mut writer_stream, 0x9, &p),
                        OutboundWs::Close(code, reason) => {
                            let _ = send_ws_close(&mut writer_stream, code, &reason);
                            rx.closed.store(true, Ordering::Release);
                            return;
                        }
                    };
                    if res.is_err() {
                        rx.closed.store(true, Ordering::Release);
                        return;
                    }
                }
                // Lane 2: AudioOut ring (drop-oldest, fresh playback_gen only)
                let cur_gen = rx.playback_gen.load(Ordering::Acquire);
                if let Some(chunk) = rx.audio_out.pop_fresh(cur_gen) {
                    audio_out_seq = audio_out_seq.wrapping_add(1);
                    let mf = MediaFrame {
                        kind: MediaKind::Pcm16,
                        ts: started.elapsed().as_secs_f64(),
                        seq: audio_out_seq,
                        payload: chunk.pcm16_le,
                    };
                    if write_ws_frame(&mut writer_stream, 0x2, &mf.encode()).is_err() {
                        rx.closed.store(true, Ordering::Release);
                        return;
                    }
                    continue;
                }
                if rx.closed.load(Ordering::Acquire) {
                    break;
                }
                if !did_work {
                    let seen = rx.wakeup.current();
                    let _ = rx.wakeup.wait_timeout(seen, Duration::from_millis(250));
                }
            }
        });

    let voice_rt = state.voice_runtime();
    let profile = voice_rt.turn_profile();
    let tts_playing = Arc::new(AtomicBool::new(false));
    let tts_active_speakers = Arc::new(AtomicU64::new(0));
    let barge_in_cancel = Arc::new(AtomicBool::new(false));
    let mic_paused = Arc::new(AtomicBool::new(false));
    let session_cancel = TurnCancelToken::new();
    let spec_ledger = Arc::new(Mutex::new(SessionSpeculativeLedger::new(
        session_cancel.clone(),
    )));
    let peer_streams: PeerStreamsMap = Arc::new(Mutex::new(BTreeMap::new()));
    let turn_queue = Arc::new(SessionTurnQueue::<QueuedTurn>::new());
    // Single per-session FIFO turn executor so rapid sequential messages (1, 2, 3, 4) ALWAYS run
    // in exact arrival order without silently superseding or dropping earlier messages.
    let turn_worker_handle = {
        let queue_bg = Arc::clone(&turn_queue);
        let state_bg = Arc::clone(&state);
        let tts_bg = Arc::clone(&tts_playing);
        let speakers_bg = Arc::clone(&tts_active_speakers);
        let cancel_bg = Arc::clone(&barge_in_cancel);
        let mic_paused_bg = Arc::clone(&mic_paused);
        let spec_ledger_bg = Arc::clone(&spec_ledger);
        let peer_streams_bg = Arc::clone(&peer_streams);
        let tx_bg = tx.clone();
        thread::Builder::new()
            .name("xdive-session-turn-worker".to_string())
            .spawn(move || {
                while let Some(job) = queue_bg.pop_next_ready() {
                    execute_queued_turn(
                        &queue_bg,
                        job,
                        &state_bg,
                        &tts_bg,
                        &speakers_bg,
                        &cancel_bg,
                        &mic_paused_bg,
                        &spec_ledger_bg,
                        &peer_streams_bg,
                        &tx_bg,
                        started,
                    );
                    nobody_listens(&state_bg, &queue_bg);
                    state_bg.learns_names();
                }
            })
    };
    // Swift `Audio.swift` captures and sends 24 kHz mono PCM16 frames by default (without
    // sending `sample_rate` in `session.create`); explicit `sample_rate` overrides this.
    let mut audio_cap = AudioCapturePipeline::new(
        24_000,
        profile.vad_min_hangover_ms,
        voice_rt.silero_model(),
        Arc::clone(&tts_playing),
        Arc::clone(&barge_in_cancel),
    );
    audio_cap.set_tts_echo(Arc::clone(state.tts_echo()));
    audio_cap.set_early_pause_ticks_ms(profile.early_pause_ticks_ms.clone());
    audio_cap.set_modality_policy(&state.modality_routing_policy());
    audio_cap.set_quiet_needed(QuietNeeded {
        over: profile.turn_release_silence_floor_ms,
        unsure: profile.turn_release_hangover_ms,
        goes_on: profile.incomplete_hold_ms,
    });

    let clause_fsm_cfg = ClauseFsmConfig {
        early_pause_ticks_ms: profile.early_pause_ticks_ms.clone(),
        clause_smart_turn_threshold: profile.clause_smart_turn_threshold,
        turn_release_smart_turn_threshold: profile.turn_release_smart_turn_threshold,
        silence_floor_ms: profile.turn_release_silence_floor_ms,
        hangover_ms: profile.turn_release_hangover_ms,
        ai_interruption_mode: Some(profile.ai_interruption_mode.clone()),
        ..ClauseFsmConfig::default()
    };
    let tool_pool = Arc::new(ToolWorkerPool::new(
        SESSION_TOOL_WORKERS,
        128,
        vec!["act".to_string(), "draw".to_string()],
        session_cancel.clone(),
    ));

    let mut sess = SessionRuntimeState {
        session_id: format!("rust-sess-{}", now_epoch_ms()),
        screen: Arc::clone(state.computer_rpc()),
        is_desk: false,
        session_open: false,
        is_owner: false,
        mic_state: "open".to_string(),
        input_sample_rate: 24_000,
        pressed_to_talk: false,
        disclosed_voice: None,
        live_provider: None,
        live_adapter_id: None,
        peer_streams: Arc::clone(&peer_streams),
        tool_pool,
        audio_seq: 0,
        mode: "background".to_string(),
        target_app: None,
        frontmost_app: None,
        synthesize_only_tts: std::env::var("XDIVE_VOICE_MUTE_LOCAL_TTS").as_deref() == Ok("1"),
        clock_offset_s: None,
        session_cancel: session_cancel.clone(),
        active_utterance_epoch: Arc::new(AtomicU64::new(0)),
        last_user_partial: Arc::new(Mutex::new((u64::MAX, String::new()))),
        last_interjection_epoch: Arc::new(AtomicU64::new(u64::MAX)),
        active_interjection_cancel: Arc::new(Mutex::new(None)),
        tts_active_speakers,
        clause_fsm: Arc::new(Mutex::new(ClauseBoundaryFsm::new(clause_fsm_cfg))),
        spec_ledger,
        early_pause_busy: Arc::new(AtomicBool::new(false)),
        last_look_at: None,
        look_busy: Arc::new(AtomicBool::new(false)),
        hands_free: None,
    };

    voice_rt.register_session(&sess.session_id);

    let tx_actors_poll = tx.clone();
    let state_actors_poll = Arc::clone(&state);
    let stop_actors_poll = Arc::new(AtomicBool::new(false));
    let stop_actors_poll_bg = Arc::clone(&stop_actors_poll);
    let actors_poll_handle = thread::Builder::new()
        .name("xdive-session-actors-poll".to_string())
        .spawn(move || {
            let mut last_shown = Value::Null;
            while !stop_actors_poll_bg.load(Ordering::Acquire) {
                thread::park_timeout(Duration::from_millis(2500)); // the end of the session wakes it
                if stop_actors_poll_bg.load(Ordering::Acquire) {
                    return;
                }
                let actors = state_actors_poll.list_actors(None)["actors"].clone();
                let shown = what_counts_as_a_change(&actors);
                if shown != last_shown {
                    last_shown = shown;
                    send_envelope(
                        &tx_actors_poll,
                        "actors.updated",
                        None,
                        started,
                        json!({ "actors": actors }),
                    );
                    send_envelope(
                        &tx_actors_poll,
                        "agents.updated",
                        None,
                        started,
                        json!({ "agents": build_agents_payload(&actors) }),
                    );
                }
            }
        });

    let voices_see = {
        let (state, voices, paused, over) = (Arc::clone(&state), Arc::clone(&peer_streams), Arc::clone(&mic_paused), Arc::clone(&stop_actors_poll));
        thread::Builder::new().name("xdive-voices-see".to_string()).spawn(move || show_voices_the_screen(&state, &voices, &paused, &over))
    };

    loop {
        match read_ws_frame_ex(&mut stream) {
            Ok(Some(WsFrameEx::Ping(data))) => {
                let _ = tx.send(OutboundWs::Pong(data));
            }
            Ok(Some(WsFrameEx::Pong(_))) => continue,
            Ok(Some(WsFrameEx::Close(code, reason))) => {
                let _ = tx.send(OutboundWs::Close(code, reason));
                break;
            }
            Ok(Some(WsFrameEx::Binary(bytes))) => {
                handle_binary_frame(
                    &bytes,
                    &state,
                    &mut sess,
                    &mut audio_cap,
                    &tts_playing,
                    &barge_in_cancel,
                    &mic_paused,
                    &turn_queue,
                    &tx,
                    started,
                );
            }
            Ok(Some(WsFrameEx::Text(txt))) => {
                let Ok(val) = serde_json::from_str::<Value>(&txt) else {
                    send_envelope(
                        &tx,
                        "error",
                        Some(&sess.session_id),
                        started,
                        json!({ "code": "invalid_json", "message": "invalid json frame" }),
                    );
                    continue;
                };
                handle_text_frame(
                    &val,
                    &state,
                    &mut sess,
                    &mut audio_cap,
                    &tts_playing,
                    &barge_in_cancel,
                    &mic_paused,
                    &turn_queue,
                    &tx,
                    &rpc_tx,
                    started,
                );
            }
            Ok(None) => break,
            Err(ref e)
                if e.kind() == io::ErrorKind::WouldBlock || e.kind() == io::ErrorKind::TimedOut =>
            {
                if tx.send(OutboundWs::Ping(b"hb".to_vec())).is_err() {
                    break;
                }
            }
            Err(_) => break,
        }
    }

    turn_queue.interrupt_older_turns_and_cancel(&barge_in_cancel);
    cancel_active_interjection(&sess.active_interjection_cancel, "session_closed");
    sess.session_cancel.cancel("session_closed");
    let closed_transports = stop_all_peer_streams(&sess.peer_streams, "session_closed");
    let close_epoch = sess.active_utterance_epoch.load(Ordering::Acquire);
    let _ = rollback_active_speculative_epochs(&sess.spec_ledger, close_epoch, "session_closed");
    sess.tool_pool.cancel_all("session_closed");
    for t in closed_transports {
        t.close(1000, "session_closed");
    }
    tx.bump_playback_gen();
    turn_queue.close();
    stop_actors_poll.store(true, Ordering::Release);
    state.surfaces_party().detach_app_link(&sess.session_id);
    sess.screen.detach_session(&sess.session_id);
    state.computer_rpc().leave_desk(&sess.screen);
    voice_rt.unregister_session(&sess.session_id);
    drop(rpc_tx);
    tx.close_writer();
    drop(tx);
    if let Ok(h) = turn_worker_handle {
        let _ = h.join();
    }
    if let Ok(h) = voices_see {
        let _ = h.join();
    }
    if let Ok(h) = actors_poll_handle {
        h.thread().unpark();
        let _ = h.join();
    }
    if let Ok(h) = rpc_bridge_handle {
        let _ = h.join();
    }
    if let Ok(h) = writer_handle {
        let _ = h.join();
    }
}

/// Gives every live voice the person's screen with their pointer in it: at most four pictures a second, only when something
/// is different, and none while the person has paused.
fn show_voices_the_screen(state: &DaemonState, voices: &PeerStreamsMap, paused: &AtomicBool, over: &AtomicBool) {
    let (mut last, mut to) = (None, Vec::new());
    while !over.load(Ordering::Acquire) {
        thread::sleep(Duration::from_millis(250));
        let voices = all_live_peer_transports(voices);
        let now: Vec<*const ()> = voices.iter().map(|voice| Arc::as_ptr(voice).cast()).collect();
        if now != to {
            (last, to) = (None, now); // a new one has seen nothing yet
        }
        if voices.is_empty() || paused.load(Ordering::Acquire) {
            continue;
        }
        let Some(seen) = state.computer_rpc().live.for_a_voice(last) else { continue };
        last = Some((seen.number, seen.pointer));
        let frame = VideoFrame::from_jpeg(seen.image.bytes, seen.image.width, seen.image.height, seen.number as u32);
        for voice in voices {
            let _ = voice.offer_frame(frame.clone());
        }
    }
}

/// Takes the row of the table for somebody who talks hands free, by whom they have chosen or, with nobody chosen, by who is here. The app
/// is told when it is another one.
fn listen_hands_free(state: &Arc<DaemonState>, sess: &mut SessionRuntimeState, audio_cap: &mut AudioCapturePipeline, tx: &SessionOutboundTx, started: Instant) -> bool {
    let Some(hands) = sess.hands_free.as_mut() else { return false };
    let mode = state.hands_free_mode();
    let row = state.capture_mode(&mode);
    hands.closes = ["closes_without_a_word_s", "closes_after_quiet_s"].map(|after| row[after].as_u64().map(Duration::from_secs));
    if row["wakes_the_voice"] == true {
        state.wakes_its_voice();
    }
    let is_another = mode != audio_cap.capture_mode();
    if is_another {
        audio_cap.set_capture_mode(&mode);
        send_envelope(tx, "audio.mode.updated", Some(&sess.session_id), started, json!({ "mode": mode, "ready": hands.ready }));
    }
    is_another
}

/// They had switched it off, and now the last thought is over, too.
fn let_go(sess: &mut SessionRuntimeState, audio_cap: &mut AudioCapturePipeline) {
    if sess.hands_free.as_ref().is_some_and(|hands| hands.lets_go) {
        sess.hands_free = None;
        audio_cap.set_capture_mode("idle");
    }
}

/// Before each piece of sound from somebody who talks hands free: have they clicked somebody else, or left?
fn follow_the_person(
    state: &Arc<DaemonState>,
    sess: &mut SessionRuntimeState,
    audio_cap: &mut AudioCapturePipeline,
    turn_queue: &Arc<SessionTurnQueue<QueuedTurn>>,
    tx: &SessionOutboundTx,
    started: Instant,
) {
    let Some(hands) = sess.hands_free.as_mut() else { return };
    let chosen = state.targeted_actor_ids_snapshot();
    if chosen != hands.chosen {
        // What they had been saying is for whom they had chosen until now. A word that comes together with the click is for the new one.
        // A name they called counts from the moment they said it, so what they are saying now is for that one already.
        let was_called = state.chosen_at(hands.looked) == chosen;
        let is_with_the_click = was_called || (crate::hub_ops::is_somebody(&chosen) && !audio_cap.is_in_a_pause() && audio_cap.buffered_samples() <= WITH_THE_CLICK_SAMPLES);
        if audio_cap.is_active() && crate::hub_ops::is_somebody(&hands.chosen) && !is_with_the_click {
            hands.said.get_or_insert(hands.looked);
        }
        (hands.chosen, hands.quiet) = (chosen, Instant::now());
        let over = if hands.said.is_some() && audio_cap.is_in_a_pause() { audio_cap.flush() } else { None };
        if let Some(thought) = over {
            thought_is_over(state, sess, audio_cap, turn_queue, tx, started, thought, false);
        }
        // A thought that is still open stays whole, in the way it began.
        if sess.hands_free.as_ref().is_some_and(|hands| hands.said.is_none()) {
            listen_hands_free(state, sess, audio_cap, tx, started);
        }
    }
    let Some(hands) = sess.hands_free.as_mut() else { return };
    let was_away = hands.looked.elapsed() > Duration::from_secs(2); // the microphone was muted
    hands.looked = Instant::now();
    if !hands.ready && state.voice_runtime().stt_registry().is_ready() {
        hands.ready = true;
        audio_cap.tells_speech_by(state.voice_runtime().silero_model());
        send_envelope(tx, "audio.mode.updated", Some(&sess.session_id), started, json!({ "mode": audio_cap.capture_mode(), "ready": true }));
    }
    let is_loading = !hands.ready && hands.opened.elapsed() < LOADS_AT_MOST;
    if was_away || is_loading || state.tts_echo().is_playing_or_grace() {
        hands.quiet = hands.looked;
    }
    if audio_cap.is_active() {
        hands.heard = hands.looked;
    }
    // Only talking with one of us keeps it open. Other people in the room don't, and neither does a film. What an AI answers with a dash was never
    // for it, so that is asked anew each time.
    let last = state.last_talked().filter(|at| *at > hands.opened);
    let quiet = last.map_or(hands.quiet, |at| at.max(hands.quiet)).elapsed();
    // A thought that is open, or on its way to somebody, may still be for one of us. One without an end isn't.
    let is_over = |after: Duration| quiet >= after && (hands.heard.elapsed() >= ON_ITS_WAY || quiet >= after + ONE_THOUGHT);
    if !hands.closes[usize::from(last.is_some())].is_some_and(is_over) {
        return;
    }
    hands.quiet = hands.looked;
    if let Some(thought) = audio_cap.flush() {
        thought_is_over(state, sess, audio_cap, turn_queue, tx, started, thought, false);
    }
    audio_cap.reset();
    send_envelope(tx, "live.state", Some(&sess.session_id), started, json!({ "on": false, "reason": "quiet" }));
}

/// Nobody can be heard while what hears them is still loading, so that isn't quiet. After this long it won't come any more, and the microphone closes.
const LOADS_AT_MOST: Duration = Duration::from_secs(600);
/// Until what somebody has just said is in words and with whoever it is for.
const ON_ITS_WAY: Duration = Duration::from_secs(4);
/// Nobody says one thing for longer than this without a pause. A film does.
const ONE_THOUGHT: Duration = Duration::from_secs(60);

/// What somebody reads who talks while nothing on this Mac can hear yet.
const NOT_READY_TO_HEAR: &str = "xDive is still getting ready to hear you, so say it again in a moment, or type it.";

fn why_unheard(listener: &Listener, why: String) -> String {
    if listener.waits_for_files() { NOT_READY_TO_HEAR.to_string() } else { why }
}

/// The first sentence is heard as fast as the next ones: what turns sound into words is loaded when a microphone opens, and when somebody
/// begins to speak after a long quiet. On a new Mac its files are still on their way, so it looks again for as long as somebody `waits`.
/// A test never loads the models of the computer it runs on.
pub fn get_ready_to_hear(state: &Arc<DaemonState>, waits: Option<Weak<()>>) {
    static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());
    let ears = state.voice_runtime().stt_registry();
    if cfg!(test) || (!ears.is_needed() && (ears.is_ready() || waits.is_none())) {
        return;
    }
    let state = Arc::clone(state);
    let _ = thread::Builder::new().name("xdive-ready-to-hear".to_string()).spawn(move || {
        let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|held| held.into_inner());
        crate::live_pictures::somebody_waits();
        let second = vec![0; 16_000];
        if until_it_hears(waits.as_ref(), || state.voice_runtime().transcribe_16k(&second).is_ok(), Duration::from_secs(1)) {
            let _ = state.voice_runtime().smart_turn_scorer().score_pcm16(&second, 200);
        }
    });
}

/// Tries for as long as somebody `waits`, and once when nobody does. When a try takes long, it rests at least as long.
fn until_it_hears(waits: Option<&Weak<()>>, mut hears: impl FnMut() -> bool, rests: Duration) -> bool {
    while waits.is_none_or(|somebody| somebody.strong_count() > 0) {
        let began = Instant::now();
        if hears() {
            return true;
        }
        if waits.is_none() {
            break;
        }
        thread::sleep(rests.max(began.elapsed()));
    }
    false
}

/// What was dictated is turned into words for the field the person writes in. They send it.
fn write_it_down(state: &Arc<DaemonState>, sess: &mut SessionRuntimeState, tx: &SessionOutboundTx, started: Instant, pcm_16k: Vec<i16>, auto_send: bool) {
    send_envelope(tx, "input.audio.ended", Some(&sess.session_id), started, json!({ "mode": "turn_dictate" }));
    let utt_epoch = sess.active_utterance_epoch.fetch_add(1, Ordering::AcqRel);
    if let Ok(mut fsm) = sess.clause_fsm.lock() {
        fsm.reset();
    }
    let (state, tx, session_id) = (Arc::clone(state), tx.clone(), sess.session_id.clone());
    let _ = thread::Builder::new().name("xdive-dictation-final".to_string()).spawn(move || {
        crate::live_pictures::somebody_waits();
        let voice_rt = state.voice_runtime();
        let listener = voice_rt.listener();
        let heard = voice_rt.write_down(&listener, &pcm_16k).map(|heard| heard.text).map_err(|why| why_unheard(&listener, why));
        send_envelope(&tx, "dictation.final", Some(&session_id), started, dictation_final(heard, auto_send, utt_epoch));
    });
}

/// Whoever has chosen somebody knows within a second that they were heard, where the row of the mode says so. The app plays its sound.
fn tell_they_are_heard(state: &DaemonState, tx: &SessionOutboundTx, session_id: &str, started: Instant, mode: &str, said: Instant, words: &str) {
    if state.capture_mode(mode)["heard_after_ms"].is_u64() && !state.is_lone_filler(mode, words) && state.is_listened_to(&state.chosen_at(said)) {
        send_envelope(tx, "input.audio.heard", Some(session_id), started, json!({ "text": words }));
    }
}

/// A thought is over. It is turned into words and goes to whom it was said. Who `let_go` themselves is told so in any case, else only when
/// xdive wasn't talking.
#[allow(clippy::too_many_arguments)]
fn thought_is_over(
    state: &Arc<DaemonState>,
    sess: &mut SessionRuntimeState,
    audio_cap: &AudioCapturePipeline,
    turn_queue: &Arc<SessionTurnQueue<QueuedTurn>>,
    tx: &SessionOutboundTx,
    started: Instant,
    thought: VadEvent,
    let_go: bool,
) {
    let VadEvent::End { pcm_16k, vad_end_ms, captured_during_tts, clip_rms, words, told, .. } = thought else { return };
    cancel_active_interjection(&sess.active_interjection_cancel, "vad_end");
    let utt_epoch = sess.active_utterance_epoch.fetch_add(1, Ordering::AcqRel);
    if let Ok(mut fsm) = sess.clause_fsm.lock() {
        fsm.reset();
    }
    let captured_during_tts = captured_during_tts && !audio_cap.last_end_was_barge_in();
    if let_go || !captured_during_tts {
        send_envelope(tx, "input.audio.ended", Some(&sess.session_id), started, json!({ "mode": audio_cap.capture_mode() }));
        send_envelope(tx, "live.activity", Some(&sess.session_id), started, json!({ "who": "user", "active": false }));
    }
    let said = sess.hands_free.as_mut().and_then(|hands| hands.said.take());
    each_wait(&sess.peer_streams, |waits| waits.said = waits.began);
    spawn_audio_turn_worker(
        Arc::clone(state),
        sess.session_id.clone(),
        audio_cap.capture_mode().to_string(),
        sess.synthesize_only_tts,
        sess.is_owner,
        if audio_cap.is_heard_live() && state.voice_runtime().checks_voice(state) {
            all_live_peer_transports(&sess.peer_streams)
        } else { Vec::new() },
        pcm_16k,
        said.unwrap_or_else(Instant::now),
        vad_end_ms,
        captured_during_tts,
        clip_rms,
        words,
        told,
        sess.pressed_to_talk,
        utt_epoch,
        Arc::clone(&sess.spec_ledger),
        if audio_cap.is_heard_live() { turn_queue.reserve() } else { turn_queue.reserve_to_stay() },
        tx.clone(),
        started,
    );
}

#[allow(clippy::too_many_arguments)]
fn handle_binary_frame(
    bytes: &[u8],
    state: &Arc<DaemonState>,
    sess: &mut SessionRuntimeState,
    audio_cap: &mut AudioCapturePipeline,
    tts_playing: &Arc<AtomicBool>,
    barge_in_cancel: &Arc<AtomicBool>,
    mic_paused: &Arc<AtomicBool>,
    turn_queue: &Arc<SessionTurnQueue<QueuedTurn>>,
    tx: &SessionOutboundTx,
    started: Instant,
) {
    // Support both Swift MediaFrame (13-byte BE header) and raw PCM16-LE buffers
    let (pcm_payload, is_pcm) = match MediaFrame::decode(bytes) {
        Ok(mf) => match mf.kind {
            MediaKind::Jpeg => {
                let frame = VideoFrame::from_jpeg(mf.payload.clone(), 0, 0, mf.seq);
                for transport in all_live_peer_transports(&sess.peer_streams) {
                    let _ = transport.offer_frame(frame.clone());
                }
                sess.screen.take_from(&sess.session_id, |hub| hub.record_jpeg_frame(mf.seq, mf.payload));
                (Vec::new(), false)
            }
            MediaKind::Pcm16 => (mf.payload, true),
            MediaKind::Voice => (Vec::new(), false),
        },
        Err(_) => (bytes.to_vec(), bytes.len() >= 2),
    };

    // Another program's sound is not the person's voice, so nobody hears it.
    if !turn_queue.is_the_persons.load(Ordering::Acquire) {
        return;
    }
    if mic_paused.load(Ordering::Acquire) {
        if sess.mic_state != "paused" {
            sess.mic_state = "paused".to_string();
            audio_cap.reset();
            state.listen(Vec::new());
        }
        return;
    }

    if !is_pcm || sess.mic_state != "open" {
        return;
    }

    follow_the_person(state, sess, audio_cap, turn_queue, tx, started);
    // What is said to an AI that takes turns is turned into words here, and no live connection hears it.
    let active_transports = if audio_cap.is_heard_live() { all_live_peer_transports(&sess.peer_streams) } else { Vec::new() };
    if !active_transports.is_empty() && !state.voice_runtime().checks_voice(state) {
        sess.audio_seq = sess.audio_seq.wrapping_add(1);
        for transport in active_transports {
            let _ = transport.try_send_audio(AudioChunk::new(
                pcm_payload.clone(),
                sess.input_sample_rate,
                sess.audio_seq,
            ));
        }
    }

    let events = audio_cap.feed_pcm16_bytes(state, &pcm_payload);
    let early_pause_ticks = audio_cap.drain_early_pause_ticks();
    state.tts_echo().a_person_talks(audio_cap.a_person_talks());
    if audio_cap.is_active() {
        get_ready_to_hear(state, None);
    }
    // While somebody still talks, a look every 600 ms: dictating they see their words, and talking to an AI they see who listens. A name mostly
    // comes early, and later the pauses find it.
    let dictates = audio_cap.is_turn_dictate();
    let said = audio_cap.buffered_samples();
    let is_worth_a_look = if dictates { audio_cap.is_active() && said >= 3_200 } else { audio_cap.a_person_talks() && !audio_cap.is_in_a_pause() && (8_000..128_000).contains(&said) };
    if is_worth_a_look
        && sess.last_look_at.is_none_or(|t| t.elapsed() >= Duration::from_millis(600))
        && sess.look_busy.compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire).is_ok()
    {
        sess.last_look_at = Some(Instant::now());
        let snap_pcm = audio_cap.snapshot_utterance_pcm();
        let state_pv = Arc::clone(state);
        let tx_pv = tx.clone();
        let sid_pv = sess.session_id.clone();
        let utt_ep = sess.active_utterance_epoch.load(Ordering::Acquire);
        let busy_pv = Arc::clone(&sess.look_busy);
        let looks = move || {
            let res = state_pv.voice_runtime().transcribe_so_far(&snap_pcm, 0);
            busy_pv.store(false, Ordering::Release);
            let clean = res.map(|stt| stt.text.trim().to_string()).unwrap_or_default();
            if clean.is_empty() { return; }
            if dictates {
                send_envelope(&tx_pv, "dictation.preview", Some(&sid_pv), started, json!({ "text": clean, "utterance_epoch": utt_ep }));
            } else {
                state_pv.shows_who_listens(&clean, Duration::from_millis(snap_pcm.len() as u64 / 16));
            }
        };
        if thread::Builder::new().name("xdive-look-while-talking".into()).spawn(looks).is_err() {
            sess.look_busy.store(false, Ordering::Release);
        }
    }
    // Run sub-1ms Acoustic Gesture Classifier (liblive_audio_dsp.dylib) on the 16 kHz resampled stream!
    if pcm_payload.len() >= 2 {
        let pcm16_raw: Vec<i16> = pcm_payload
            .chunks_exact(2)
            .map(|c| i16::from_le_bytes([c[0], c[1]]))
            .collect();
        let pcm16_16k = if sess.input_sample_rate != 16_000 {
            state.resample_pcm16(&pcm16_raw, sess.input_sample_rate, 16_000)
        } else {
            pcm16_raw
        };
        // For the whole time a person talks, not only the piece where they start: words sound like knocks and claps.
        let speech_active = audio_cap.is_active();
        let now_ms = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);
        if let Some(sev) = state.sound_gestures().process_pcm16_frame(
            &pcm16_16k,
            16_000,
            now_ms,
            speech_active,
            None,
        ) {
            send_envelope(
                tx,
                "gesture.sound",
                Some(&sess.session_id),
                started,
                serde_json::to_value(&sev).unwrap_or_default(),
            );
            if matches!(
                sev.operation.as_str(),
                "decision.dismiss" | "control.emergency_stop" | "audio.mute_all" | "stop_speaking" | "freedom_pause"
            ) {
                turn_queue.interrupt_older_turns_and_cancel(barge_in_cancel);
                cancel_active_interjection(&sess.active_interjection_cancel, &sev.operation);
                let cur_epoch = sess.active_utterance_epoch.load(Ordering::Acquire);
                for (ep, rbs) in
                    rollback_active_speculative_epochs(&sess.spec_ledger, cur_epoch, &sev.operation)
                {
                    emit_speculative_rollbacks(state, tx, &sess.session_id, started, ep, &rbs);
                }
                state.voice_runtime().be_quiet();
            }
            if turn_queue.is_the_persons.load(Ordering::Acquire) {
                crate::sound_gestures::dispatch_sound_gesture_operation(
                    state,
                    &sev.operation,
                    &serde_json::to_value(&sev).unwrap_or_default(),
                );
            }
        }
    }
    for ev in events {
        if matches!(ev, VadEvent::Start { .. } | VadEvent::BargeIn { .. }) { each_wait(&sess.peer_streams, Waits::speaks); }
        match ev {
            VadEvent::Start { during_tts, .. } => {
                if state.capture_mode(audio_cap.capture_mode())["wakes_the_voice"] == true {
                    state.wakes_its_voice();
                }
                super::thinks_with::begins_to_look(state.voice_runtime().coordinator_config_path(), state.computer_rpc(), &sess.session_id, mic_paused);
                cancel_active_interjection(&sess.active_interjection_cancel, "speech_start");
                let new_epoch = sess.active_utterance_epoch.fetch_add(1, Ordering::AcqRel) + 1;
                state.voice_runtime().speaker_gate().clear_epoch_owner_cache(None);
                if let Ok(mut fsm) = sess.clause_fsm.lock() {
                    fsm.on_speech_start(new_epoch, during_tts);
                }
                if let Some(hands) = sess.hands_free.as_mut() {
                    hands.said = None;
                    if hands.chosen.is_empty() {
                        listen_hands_free(state, sess, audio_cap, tx, started); // somebody may have come or gone
                    }
                }
                // NEVER kill Kokoro playback on raw VadEvent::Start (90 ms)!
                // While TTS is playing or in its echo-suppression grace window, suppress Start
                // completely so Mac speaker output never self-kills Kokoro mid-word.
                let tts_guard_active = during_tts
                    || tts_playing.load(Ordering::Acquire)
                    || state.tts_echo().is_playing_or_grace();
                if !tts_guard_active {
                    // Clear stale barge-in flag on new non-TTS speech so a prior barge-in never
                    // permanently suppresses subsequent AI interjections.
                    barge_in_cancel.store(false, Ordering::Release);
                    send_envelope(
                        tx,
                        "live.activity",
                        Some(&sess.session_id),
                        started,
                        json!({ "who": "user", "active": true }),
                    );
                }
            }
            VadEvent::BargeIn {
                pcm_16k,
                full_duplex_aec,
                rms_db,
                ducking_ratio,
                louder_ms,
                ..
            } => {
                // Verify genuine owner barge-in BEFORE stopping Kokoro playback:
                // - When WeSpeaker + enrolled owner voiceprint are available, require owner match!
                // - Without a saved voice the microphone has already waited for somebody clearly louder than xdive's own voice.
                // - Under `software-ducking-only` (no hardware AEC), never auto-barge-in without
                //   confirmed owner verification (explicit Escape/Stop/triple_clap/shhh still work).
                // - Anybody else who is clearly louder than it for a while silences it, too: a guest, or the owner with a cold. What they say
                //   is checked like everything else, and nothing the owner asked for is stopped.
                let gate_dec = state.voice_runtime().is_the_owner_talking_over(state, &pcm_16k);
                let verified_owner = match gate_dec {
                    Some(ref dec) => {
                        let ok = dec.admitted && dec.is_me;
                        eprintln!(
                            "[voice] barge_in_check aec={full_duplex_aec} rms_db={rms_db:.1} ratio={ducking_ratio:?} speaker_gate_decision={} score={:?} is_me={} verified={ok}",
                            dec.decision, dec.score, dec.is_me
                        );
                        ok
                    }
                    None => {
                        eprintln!(
                            "[voice] barge_in_check aec={full_duplex_aec} rms_db={rms_db:.1} ratio={ducking_ratio:?} wespeaker=unavailable verified={full_duplex_aec}"
                        );
                        full_duplex_aec
                    }
                };
                let is_somebody = full_duplex_aec && louder_ms >= state.tts_echo().policy().thresholds.barge_in_anybody_ms;
                if !verified_owner && is_somebody {
                    eprintln!("[voice] barge_in_check louder_ms={louder_ms} silenced_by=somebody");
                    cancel_active_interjection(&sess.active_interjection_cancel, "voice_barge_in");
                    turn_queue.interrupt_older_turns_and_cancel(barge_in_cancel);
                    state.voice_runtime().cancel_active_voice_turns();
                    tts_playing.store(false, Ordering::Release);
                    audio_cap.accept_barge_in();
                    state.voice_runtime().be_quiet();
                    for (who, more) in [("agent", json!({ "active": false, "interrupted": true })), ("user", json!({ "active": true }))] {
                        let mut told = more;
                        told["who"] = json!(who);
                        send_envelope(tx, "live.activity", Some(&sess.session_id), started, told);
                    }
                }
                if verified_owner {
                    cancel_active_interjection(&sess.active_interjection_cancel, "voice_barge_in");
                    let prev_epoch = sess.active_utterance_epoch.load(Ordering::Acquire);
                    let rollbacks = sess
                        .spec_ledger
                        .lock()
                        .map(|mut l| l.rollback_epoch(prev_epoch, "voice_barge_in"))
                        .unwrap_or_default();
                    emit_speculative_rollbacks(state, tx, &sess.session_id, started, prev_epoch, &rollbacks);
                    if let Ok(mut fsm) = sess.clause_fsm.lock() {
                        fsm.on_owner_verified_barge_in(gate_dec.as_ref().and_then(|d| d.score));
                    }
                    turn_queue.interrupt_older_turns_and_cancel(barge_in_cancel);
                    tts_playing.store(false, Ordering::Release);
                    audio_cap.accept_barge_in();
                    sess.session_cancel.cancel("voice_barge_in");
                    state.voice_runtime().be_quiet();
                    send_envelope(
                        tx,
                        "live.activity",
                        Some(&sess.session_id),
                        started,
                        json!({ "who": "agent", "active": false, "interrupted": true }),
                    );
                    send_envelope(
                        tx,
                        "live.activity",
                        Some(&sess.session_id),
                        started,
                        json!({ "who": "user", "active": true }),
                    );
                    send_envelope(
                        tx,
                        "computer.label.updated",
                        Some(&sess.session_id),
                        started,
                        json!({ "label": "Listening", "detail": "voice_barge_in" }),
                    );
                    state.broadcast_ws(&json!({ "type": "coordinator:done", "reason": "voice_barge_in" }));
                }
            }
            VadEvent::End { pcm_16k, .. } if audio_cap.is_turn_dictate() => write_it_down(state, sess, tx, started, pcm_16k, false),
            VadEvent::Heard { words } => tell_they_are_heard(state, tx, &sess.session_id, started, audio_cap.capture_mode(), Instant::now(), &words),
            thought @ VadEvent::End { .. } => {
                thought_is_over(state, sess, audio_cap, turn_queue, tx, started, thought, false);
                listen_hands_free(state, sess, audio_cap, tx, started);
            }
        }
    }

    if !early_pause_ticks.is_empty() && audio_cap.is_active() {
        let utt_epoch = sess.active_utterance_epoch.load(Ordering::Acquire);
        let ring = audio_cap.ring_buffer();
        for tick in early_pause_ticks {
            // The ring holds the last 16 seconds. Who takes turns gets the whole thought, so all of it is looked at.
            let pcm_16k =
                if tick.speculation { ring.copy_range_vec(tick.utterance_start, tick.current_sample) } else { audio_cap.said_between(tick.utterance_start, tick.current_sample) };
            let smart_turn_start = tick
                .current_sample
                .saturating_sub(SMART_TURN_WINDOW_SAMPLES as u64);
            let smart_turn_pcm = ring.copy_range_vec(smart_turn_start, tick.current_sample);
            spawn_early_pause_worker(
                Arc::clone(state),
                sess.session_id.clone(),
                sess.synthesize_only_tts,
                utt_epoch,
                tick,
                pcm_16k,
                smart_turn_pcm,
                audio_cap.pause_answer(),
                Arc::clone(&sess.active_utterance_epoch),
                Arc::clone(&sess.last_user_partial),
                Arc::clone(&sess.last_interjection_epoch),
                sess.session_cancel.clone(),
                Arc::clone(&sess.active_interjection_cancel),
                Arc::clone(&sess.clause_fsm),
                Arc::clone(&sess.spec_ledger),
                Arc::clone(&sess.early_pause_busy),
                Arc::clone(tts_playing),
                Arc::clone(&sess.tts_active_speakers),
                Arc::clone(barge_in_cancel),
                tx.clone(),
                started,
            );
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn handle_text_frame(
    val: &Value,
    state: &Arc<DaemonState>,
    sess: &mut SessionRuntimeState,
    audio_cap: &mut AudioCapturePipeline,
    tts_playing: &Arc<AtomicBool>,
    barge_in_cancel: &Arc<AtomicBool>,
    mic_paused: &Arc<AtomicBool>,
    turn_queue: &Arc<SessionTurnQueue<QueuedTurn>>,
    tx: &SessionOutboundTx,
    rpc_tx: &mpsc::Sender<String>,
    started: Instant,
) {
    let msg_type = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
    let data = val.get("data").filter(|v| v.is_object()).unwrap_or(val);

    match msg_type {
        "session.create" => {
            if let Some(id) = data
                .get("session_id")
                .or_else(|| val.get("session_id"))
                .or_else(|| val.get("session"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
            {
                sess.screen.detach_session(&sess.session_id);
                state.voice_runtime().unregister_session(&sess.session_id);
                sess.session_id = id.to_string();
                state.voice_runtime().register_session(&sess.session_id);
            }
            if let Some(m) = data.get("mode").and_then(|v| v.as_str()) {
                sess.mode = m.to_string();
            }
            if let Some(cm) = data
                .get("capture_mode")
                .or_else(|| val.get("capture_mode"))
                .and_then(|v| v.as_str())
            {
                audio_cap.set_capture_mode(cm);
            }
            if let Some(app) = data.get("target_app").and_then(|v| v.as_str()) {
                sess.target_app = Some(app.to_string());
            }
            if let Some(ms) = data.get("end_on_silence_ms").and_then(|v| v.as_u64()) {
                audio_cap.set_end_on_silence_ms(ms);
            }
            if let Some(sr) = data.get("sample_rate").and_then(|v| v.as_u64()) {
                let rate = sr as u32;
                if rate > 0 {
                    sess.input_sample_rate = rate;
                    audio_cap.set_input_rate(rate);
                }
            }
            if let Some(mute) = data.get("synthesize_only_tts").and_then(|v| v.as_bool()) {
                sess.synthesize_only_tts = mute;
            }
            if let Some(vqe) = data
                .get("vqe_backend")
                .or_else(|| val.get("vqe_backend"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                state.tts_echo().set_vqe_backend(vqe);
            }

            let nonce = data
                .get("owner_nonce")
                .or_else(|| val.get("owner_nonce"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let app_proof = data
                .get("owner_proof")
                .or_else(|| val.get("owner_proof"))
                .and_then(|v| v.as_str())
                .unwrap_or("");

            let mut brain_proof: Option<String> = None;
            if let Some(token) = state.owner_token() {
                if !nonce.is_empty() && !app_proof.is_empty() {
                    let expected = owner_proof(token, "xdive owner app\n", nonce);
                    if constant_time_eq(expected.as_bytes(), app_proof.as_bytes()) {
                        sess.is_owner = true;
                        brain_proof = Some(owner_proof(token, "xdive owner brain\n", nonce));
                    }
                }
            }

            turn_queue.is_the_persons.store(sess.is_owner || state.owner_token().is_none(), Ordering::Release);

            // Only the person's own app shows an AI's desktop. It is a screen and hands, and nothing else of a session.
            if let Some(desk) = data.get("desktop").and_then(|v| v.as_str()) {
                let hub = if sess.is_owner || state.owner_token().is_none() {
                    state.computer_rpc().attach_desk(desk, &sess.session_id, rpc_tx.clone())
                } else {
                    None
                };
                let Some(hub) = hub else {
                    let _ = tx.send(OutboundWs::Close(1008, "no such desktop".to_string()));
                    return;
                };
                sess.screen = hub;
                sess.is_desk = true;
                state.voice_runtime().unregister_session(&sess.session_id); // nobody is spoken to there
                sess.session_open = true;
                let mut created = json!({ "session": sess.session_id, "session_id": sess.session_id, "live_picture": state.socket_path() });
                if let Some(proof) = brain_proof {
                    created["owner_proof"] = Value::String(proof);
                }
                send_envelope(tx, "session.created", Some(&sess.session_id), started, created);
                return;
            }

            // Attach to computer_rpc ONLY after owner proof check so probe sockets never hijack the Mac app!
            state
                .computer_rpc()
                .attach_session_owned(&sess.session_id, sess.is_owner, rpc_tx.clone());
            if sess.is_owner {
                state.surfaces_party().attach_app_link(&sess.session_id, rpc_tx.clone());
                // They agreed. An AI that waited for it goes on, and nobody waits until it has heard that.
                let state = Arc::clone(state);
                thread::spawn(move || state.tell_who_waits(true));
            }
            if sess.is_owner || !state.computer_rpc().has_active_session() {
                let _ = state.computer_rpc().sync_session_config(
                    Some(&sess.mode),
                    sess.target_app.as_deref(),
                    data.get("drive_consent").and_then(|v| v.as_bool()),
                );
                state.computer_rpc().sync_share(data.get("capture").and_then(|v| v.as_str()), sess.target_app.as_deref());
                if let Some(asked) = data.get("confirmations").and_then(|v| v.as_bool()) {
                    if asked || sess.is_owner {
                        state.computer_rpc().sync_confirmations(asked);
                    }
                }
            }

            sess.session_open = true;
            let voice_rt = state.voice_runtime();
            // Warm Potion ONNX turn classifier on session open (<5 ms) so /health reports potion_loaded: true
            let _ = voice_rt.potion_classifier();
            let readiness = voice_rt.readiness_summary();
            let native_engines = state.status_payload()["native_engines"].clone();

            // One snapshot supplies both the consent text and the transport.
            sess.disclosed_voice = voice_rt.resolve_voice_engine_entry(None);
            let live = sess.disclosed_voice.as_ref();
            let goes_to = voice_rt.goes_to_with(live);
            let voice_local = goes_to["voice"].is_null();
            let speaker = voice_rt.speaker();
            let mut voices = speaker.voices();
            for voice in &mut voices {
                voice["engine"] = json!(speaker.engine());
            }
            let mut created_data = json!({
                "session": sess.session_id,
                "session_id": sess.session_id,
                "live_picture": state.socket_path(),
                "brain": format!("{DAEMON_NAME}/{DAEMON_VERSION}"),
                "goes_to": goes_to,
                "live_adapter": live.and_then(live_adapter),
                "stt": readiness["hears"].as_str().unwrap_or("local"),
                "voice_local": voice_local,
                "speaks": !voices.is_empty(),
                "voices": voices,
                "routines": true,
                "engine": "rust",
                "owner": sess.is_owner,
                "vqe_backend": state.tts_echo().vqe_backend(),
                "native_engines": native_engines,
                "voice_runtime": readiness,
            });
            if let Some(bp) = brain_proof {
                created_data["owner_proof"] = Value::String(bp);
            }

            // Emit Swift-compatible Envelope (`data: SessionCreated`) AND keep top-level fields
            // (`session_id`, `owner_proof`, `engine`) accessible for legacy WS integration tests.
            let mut created_env = make_envelope(
                "session.created",
                Some(&sess.session_id),
                started.elapsed().as_secs_f64(),
                created_data.clone(),
            );
            if let Some(obj) = created_env.as_object_mut() {
                obj.insert("session_id".to_string(), Value::String(sess.session_id.clone()));
                obj.insert("engine".to_string(), Value::String("rust".to_string()));
                obj.insert("owner".to_string(), Value::Bool(sess.is_owner));
                obj.insert("voice_local".to_string(), Value::Bool(voice_local));
                obj.insert("native_engines".to_string(), native_engines);
                if let Some(bp) = created_data.get("owner_proof").cloned() {
                    obj.insert("owner_proof".to_string(), bp);
                }
            }
            send_raw_json(tx, &created_env);
            // Every sticker, once. After this only changes are sent.
            for row in state.sticker_rows() {
                let _ = rpc_tx.send(crate::computer_rpc::make_rpc_envelope("sticker.show", Some(&sess.session_id), row));
            }

            let actors = state.list_actors(None)["actors"].clone();
            send_envelope(
                tx,
                "actors.updated",
                Some(&sess.session_id),
                started,
                json!({ "actors": actors }),
            );
            send_envelope(
                tx,
                "agents.updated",
                Some(&sess.session_id),
                started,
                json!({ "agents": build_agents_payload(&actors) }),
            );
            let placed = state.list_placed_items(&Map::new())["items"].clone();
            send_envelope(
                tx,
                "placed.updated",
                Some(&sess.session_id),
                started,
                json!({ "items": placed }),
            );
            send_envelope(
                tx,
                "mic.state",
                Some(&sess.session_id),
                started,
                json!({
                    "state": sess.mic_state,
                    "how": "session.create",
                    "resume_phrases": DEFAULT_RESUME_PHRASES,
                }),
            );
            if let Some(why) = sess.is_owner.then(|| state.nobody_checks()).flatten() {
                send_envelope(tx, "error", Some(&sess.session_id), started, json!({ "code": "nobody_checks", "message": why }));
            }
        }

        // Exact Protocol.swift D11 contract: `clock.sync` -> `clock.sync.reply`
        "clock.sync" => {
            let app_clock = data
                .get("app")
                .or_else(|| val.get("app"))
                .or_else(|| data.get("client_ts"))
                .or_else(|| val.get("client_ts"))
                .and_then(|v| v.as_f64())
                .filter(|v| v.is_finite())
                .unwrap_or(0.0);
            let brain_clock = started.elapsed().as_secs_f64();
            sess.clock_offset_s = Some(brain_clock - app_clock);
            send_envelope(
                tx,
                "clock.sync.reply",
                Some(&sess.session_id),
                started,
                json!({
                    "app": app_clock,
                    "brain": brain_clock,
                    "server_ts_ms": now_epoch_ms(),
                }),
            );
        }

        "mic.set" => {
            let requested = data
                .get("state")
                .and_then(|v| v.as_str())
                .map(|s| if s == "paused" { "paused" } else { "open" })
                .or_else(|| {
                    data.get("active")
                        .or_else(|| val.get("active"))
                        .and_then(|v| v.as_bool())
                        .map(|b| if b { "open" } else { "paused" })
                })
                .unwrap_or("open");
            let how = data
                .get("how")
                .and_then(|v| v.as_str())
                .unwrap_or("app");
            sess.mic_state = requested.to_string();
            let paused = sess.mic_state == "paused";
            mic_paused.store(paused, Ordering::Release);
            if paused {
                audio_cap.reset();
                nobody_listens(state, turn_queue);
            }
            send_envelope(
                tx,
                "mic.state",
                Some(&sess.session_id),
                started,
                json!({
                    "state": sess.mic_state,
                    "how": how,
                    "resume_phrases": DEFAULT_RESUME_PHRASES,
                }),
            );
        }

        "live.start" => {
            let requested = data
                .get("adapter")
                .or_else(|| data.get("mode"))
                .or_else(|| data.get("provider"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let mut catalog = TransportCatalog::load_from_roots(&state.discovery_roots_list()).unwrap_or_else(TransportCatalog::fallback_default);
            let selected = state.voice_runtime().resolve_voice_engine_entry(None);
            let chosen = selected.as_ref().and_then(live_adapter);
            let refuse = |code: &str, why: &str| {
                send_envelope(tx, "live.state", Some(&sess.session_id), started,
                    json!({ "on": false, "error": code, "message": why, "permanent": true }));
            };
            // A stale client or a setting changed mid-session must not send speech to
            // someone other than the recipient named when this session opened.
            let changed = super::thinks_with::line("changed");
            if !super::is_same_live_voice(selected.as_ref(), sess.disclosed_voice.as_ref()) || requested.is_some_and(|id| Some(id) != chosen) {
                return refuse("E_VOICE_CHANGED", changed);
            }
            let unavailable = super::thinks_with::line("live");
            let (Some(engine), Some(adapter)) = (selected.as_ref(), chosen) else {
                return refuse("E_VOICE_UNAVAILABLE", unavailable);
            };
            if select_live_route(&mut catalog, engine).is_none() {
                return refuse("E_VOICE_UNAVAILABLE", unavailable);
            }
            let registry = default_transport_registry(catalog);
            if let Some(speak) = data.get("speak").and_then(|v| v.as_bool()) {
                let mut patch = Map::new();
                patch.insert("speak_replies".to_string(), Value::Bool(speak));
                let _ = state.voice_runtime().voice_settings_set(&patch);
            }
            let stream_key = stream_key_from_data(data);
            let prev_transport = stop_peer_stream(&sess.peer_streams, &stream_key, "restarted");
            if let Some(prev) = prev_transport {
                prev.close(1000, "restarted");
            }
            let live_cancel = TurnCancelToken::new();
            let creds = Arc::new(EnvCredentialProvider);
            let live_tools = declared_live_tools();
            match registry.connect_with_failover(
                Some(adapter),
                "You are xdive, a helpful real-time multimodal voice and screen assistant.",
                &live_tools,
                creds,
                live_cancel.clone(),
            ) {
                Ok((transport, ev_rx, fallback_from, fallback_reason)) => {
                    let adapter_id = transport.adapter_id().to_string();
                    let provider_label = transport
                        .descriptor()
                        .default_provider
                        .clone()
                        .unwrap_or_else(|| adapter_id.clone());
                    let metrics_snap = transport.metrics();
                    sess.live_adapter_id = Some(adapter_id.clone());
                    sess.live_provider = Some(provider_label.clone());
                    let replaced_prev = start_peer_stream(
                        &sess.peer_streams,
                        &stream_key,
                        Arc::clone(&transport),
                        live_cancel.clone(),
                    );
                    if let Some(prev) = replaced_prev {
                        prev.close(1000, "restarted");
                    }

                    // Spawn non-blocking event pump dispatching ToolCalls to ToolWorkerPool (N=8)
                    let tx_ev = tx.clone();
                    let sid_ev = sess.session_id.clone();
                    let pool_ev = Arc::clone(&sess.tool_pool);
                    let t_ev = Arc::clone(&transport);
                    let cancel_ev = live_cancel;
                    let synthesize_only = sess.synthesize_only_tts;
                    let state_ev = Arc::clone(state);
                    let waits_ev = Arc::clone(&sess.peer_streams.lock().unwrap_or_else(|e| e.into_inner())[&stream_key].waits);
                    let who = state.voice_runtime().goes_to()["voice"].as_str().unwrap_or("this voice").to_string();
                    let _ = thread::Builder::new()
                        .name(format!("xdive-live-ev-{adapter_id}"))
                        .spawn(move || {
                            let mut out_seq = 0u64;
                            let waits = || waits_ev.lock().unwrap_or_else(|e| e.into_inner());
                            let explain = |cause| {
                                waits().gets(Some(cause));
                                let words = super::thinks_with::line(cause).replace("{who}", &who);
                                let speak = super::fast_reply::show_reply(&state_ev, "xdive", "xdive", &words, Some(cause));
                                send_envelope(&tx_ev, "live.transcript", Some(&sid_ev), started,
                                    json!({"role":"agent", "text":words, "partial":false, "final":true}));
                                if speak && !cancel_ev.is_cancelled() {
                                    let state = Arc::clone(&state_ev);
                                    let cancel = cancel_ev.clone();
                                    let _ = thread::Builder::new().name("xdive-live-reminder".into()).spawn(move || {
                                        if !cancel.is_cancelled() {
                                            state.say_aloud(&words, None, None, synthesize_only);
                                        }
                                    });
                                }
                            };
                            let is_waiting = || waits().since.is_some();
                            // What they can do something about, they hear at once: until then this voice answers nothing. Anything else only when they wait.
                            let refuses = |why: &str| match super::thinks_with::what_a_live_voice_needs(why) {
                                Some(cause) => if !waits().is_told(cause) { explain(cause) },
                                None => if is_waiting() { explain("live") },
                            };
                            while !cancel_ev.is_cancelled() {
                                // Wait only when a question was heard, by the server or by xdive. Idle Live,
                                // an interruption and a tool call are not failed answers.
                                let is_too_long = waits().since.is_some_and(|since| since.elapsed() >= LIVE_ANSWERS);
                                if is_too_long { explain("slow"); }
                                let next = ev_rx.recv_timeout(Duration::from_millis(100));
                                if cancel_ev.is_cancelled() { break; }
                                let ev = match next {
                                    Ok(ev) => ev,
                                    Err(mpsc::RecvTimeoutError::Timeout) => continue,
                                    Err(mpsc::RecvTimeoutError::Disconnected) => {
                                        if is_waiting() { explain("live"); }
                                        break;
                                    }
                                };
                                match ev {
                                    RealtimeEvent::TranscriptIn { text, is_final } => {
                                        if is_final && !text.trim().is_empty() {
                                            let mut waits = waits();
                                            if waits.since.is_none() { let began = waits.began; waits.asks(began); }
                                        }
                                        send_envelope(
                                            &tx_ev,
                                            "live.transcript",
                                            Some(&sid_ev),
                                            started,
                                            json!({ "role": "user", "text": text, "partial": !is_final, "final": is_final }),
                                        );
                                    }
                                    RealtimeEvent::TranscriptOut { text, is_final } => {
                                        if !text.trim().is_empty() { waits().gets(None); }
                                        send_envelope(
                                            &tx_ev,
                                            "live.transcript",
                                            Some(&sid_ev),
                                            started,
                                            json!({ "role": "agent", "text": text, "partial": !is_final, "final": is_final }),
                                        );
                                    }
                                    RealtimeEvent::AudioOut { pcm16_le, sample_rate_hz } => {
                                        if !pcm16_le.is_empty() { waits().gets(None); }
                                        out_seq = out_seq.wrapping_add(1);
                                        tx_ev.push_audio_out(pcm16_le, sample_rate_hz, out_seq);
                                    }
                                    RealtimeEvent::UserActivity { active } => {
                                        if active { waits().speaks(); } else { waits().since = Some(Instant::now()); }
                                        send_envelope(
                                            &tx_ev,
                                            "live.activity",
                                            Some(&sid_ev),
                                            started,
                                            json!({ "who": "user", "active": active }),
                                        );
                                    }
                                    RealtimeEvent::Interrupted { source } => {
                                        let mut waits = waits();
                                        (waits.since, waits.got) = (None, None);
                                        drop(waits);
                                        tx_ev.bump_playback_gen();
                                        pool_ev.cancel_all(&source);
                                        send_envelope(
                                            &tx_ev,
                                            "live.activity",
                                            Some(&sid_ev),
                                            started,
                                            json!({ "who": "agent", "active": false, "interrupted": true, "source": source }),
                                        );
                                    }
                                    RealtimeEvent::ToolCancel { call_ids } => {
                                        for cid in call_ids {
                                            pool_ev.cancel_call(&cid, "server_tool_cancel");
                                        }
                                    }
                                    RealtimeEvent::ToolCall { call_id, name, args } => {
                                        waits().gets(None);
                                        let t_res = Arc::clone(&t_ev);
                                        let state_tool = Arc::clone(&state_ev);
                                        pool_ev.dispatch(
                                            call_id,
                                            name,
                                            args,
                                            move |tool_name, tool_args, tok| {
                                                if tok.is_cancelled() {
                                                    return Err(("cancelled".to_string(), false));
                                                }
                                                let map = tool_args.as_object().cloned().unwrap_or_default();
                                                dispatch_live_tool(&state_tool, tool_name, &map)
                                            },
                                            move |outcome| {
                                                let _ = t_res.send_tool_result(
                                                    &outcome.call_id,
                                                    &outcome.name,
                                                    &outcome.result,
                                                    outcome.is_error,
                                                );
                                            },
                                        );
                                    }
                                    RealtimeEvent::TurnComplete => {
                                        if is_waiting() { explain("empty"); }
                                    }
                                    RealtimeEvent::Error { code, message, .. } => refuses(&format!("{code} {message}")),
                                    RealtimeEvent::Closed { reason, .. } => {
                                        refuses(&reason);
                                        break;
                                    }
                                    _ => {}
                                }
                            }
                        });

                    let mut live_state = json!({
                        "on": true,
                        "peer_id": stream_key,
                        "provider": provider_label,
                        "adapter_id": adapter_id,
                        "metrics": metrics_snap,
                    });
                    if let Some(fb) = fallback_from {
                        live_state["fallback_from"] = Value::String(fb);
                    }
                    if let Some(r) = fallback_reason {
                        live_state["reason"] = Value::String(r);
                    }
                    send_envelope(tx, "live.state", Some(&sess.session_id), started, live_state);
                }
                Err(err) => {
                    let _ = stop_peer_stream(&sess.peer_streams, &stream_key, "connect_failed");
                    send_envelope(
                        tx,
                        "live.state",
                        Some(&sess.session_id),
                        started,
                        json!({
                            "on": false,
                            "error": err.code,
                            "message": unavailable,
                            "permanent": err.permanent,
                        }),
                    );
                }
            }
        }

        "live.stop" | "tts.stop" | "audio.stop" | "speech.stop" | "interrupt" => {
            tx.bump_playback_gen();
            cancel_active_interjection(&sess.active_interjection_cancel, msg_type);
            let cur_epoch = sess.active_utterance_epoch.load(Ordering::Acquire);
            for (ep, rbs) in
                rollback_active_speculative_epochs(&sess.spec_ledger, cur_epoch, msg_type)
            {
                emit_speculative_rollbacks(state, tx, &sess.session_id, started, ep, &rbs);
            }
            sess.tool_pool.cancel_all(msg_type);
            turn_queue.interrupt_older_turns_and_cancel(barge_in_cancel);
            tts_playing.store(false, Ordering::Release);
            sess.session_cancel.cancel("voice_barge_in");
            state.voice_runtime().be_quiet();
            let stream_key = stream_key_from_data(data);
            for transport in all_live_peer_transports(&sess.peer_streams) {
                let _ = transport.cancel_response(msg_type);
            }
            each_wait(&sess.peer_streams, |waits| waits.since = None);
            if msg_type == "live.stop" {
                let stopped_transport = stop_peer_stream(&sess.peer_streams, &stream_key, "client_stop");
                if let Some(transport) = stopped_transport {
                    let metrics = transport.metrics();
                    transport.close(1000, "client_stop");
                    send_envelope(
                        tx,
                        "live.state",
                        Some(&sess.session_id),
                        started,
                        json!({
                            "on": false,
                            "peer_id": stream_key,
                            "provider": sess.live_provider,
                            "adapter_id": sess.live_adapter_id,
                            "metrics": metrics,
                        }),
                    );
                } else {
                    send_envelope(
                        tx,
                        "live.state",
                        Some(&sess.session_id),
                        started,
                        json!({ "on": false, "peer_id": stream_key, "provider": sess.live_provider }),
                    );
                }
            }
        }

        // Whom the person picked while the service was away. Only their own app says that.
        "audience.set" => {
            if let Some(whom) = data.as_object().filter(|_| turn_queue.is_the_persons.load(Ordering::Acquire)) {
                let _ = state.set_targeted_actors(whom);
            }
        }

        "audio.mode.set" => {
            let mode = data
                .get("mode")
                .or_else(|| data.get("capture_mode"))
                .or_else(|| val.get("mode"))
                .and_then(|v| v.as_str())
                .unwrap_or("live_duplex");
            // `live` is somebody who talks hands free. Which row that is, they never have to know.
            let is_live = mode.eq_ignore_ascii_case("live");
            // Whoever switches it off in the middle of a thought sends its end right after this. It goes out the way it began, to whom they
            // had chosen then.
            if let Some(hands) = sess.hands_free.as_mut().filter(|_| !is_live && audio_cap.is_active() && !audio_cap.has_mode(mode)) {
                hands.said.get_or_insert(hands.looked);
                hands.lets_go = true;
                return;
            }
            let now = Instant::now();
            let waits = Arc::new(());
            if is_live || state.capture_mode(mode).is_object() {
                crate::doors::prepare();
                get_ready_to_hear(state, is_live.then(|| Arc::downgrade(&waits)));
                audio_cap.tells_speech_by(state.voice_runtime().silero_model());
            }
            sess.hands_free = is_live.then(|| HandsFree {
                chosen: state.targeted_actor_ids_snapshot(),
                looked: now,
                said: None,
                opened: now,
                quiet: now,
                heard: now,
                closes: [None; 2],
                lets_go: false,
                ready: state.voice_runtime().stt_registry().is_ready(),
                _waits: waits,
            });
            if is_live { state.learns_names(); } else { nobody_listens(state, turn_queue); }
            audio_cap.set_capture_mode(mode);
            sess.pressed_to_talk = data.get("pressed_to_talk").and_then(|v| v.as_bool()).unwrap_or(false);
            sess.last_look_at = None;
            if !listen_hands_free(state, sess, audio_cap, tx, started) {
                send_envelope(
                    tx,
                    "audio.mode.updated",
                    Some(&sess.session_id),
                    started,
                    json!({ "mode": audio_cap.capture_mode() }),
                );
            }
        }

        "input.audio.cancel" => {
            audio_cap.cancel();
            nobody_listens(state, turn_queue);
            let_go(sess, audio_cap);
            sess.last_look_at = None;
            sess.active_utterance_epoch.fetch_add(1, Ordering::AcqRel);
            if let Ok(mut fsm) = sess.clause_fsm.lock() {
                fsm.reset();
            }
            send_envelope(
                tx,
                "dictation.cancelled",
                Some(&sess.session_id),
                started,
                json!({ "mode": audio_cap.capture_mode() }),
            );
        }

        "input.audio.end" => {
            let explicit_mode = data
                .get("mode")
                .or_else(|| val.get("mode"))
                .and_then(|v| v.as_str())
                .unwrap_or(audio_cap.capture_mode());
            let auto_send = data
                .get("auto_send")
                .or_else(|| val.get("auto_send"))
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let is_dictate = explicit_mode.eq_ignore_ascii_case("turn_dictate") || audio_cap.is_turn_dictate();
            match audio_cap.flush() {
                Some(VadEvent::End { pcm_16k, .. }) if is_dictate => write_it_down(state, sess, tx, started, pcm_16k, auto_send),
                Some(thought) => thought_is_over(state, sess, audio_cap, turn_queue, tx, started, thought, true),
                None => {
                    let mode = if is_dictate { "turn_dictate" } else { audio_cap.capture_mode() };
                    send_envelope(tx, "input.audio.ended", Some(&sess.session_id), started, json!({ "mode": mode }));
                    if is_dictate {
                        let nothing = dictation_final(Ok(String::new()), auto_send, sess.active_utterance_epoch.load(Ordering::Acquire));
                        send_envelope(tx, "dictation.final", Some(&sess.session_id), started, nothing);
                    }
                }
            }
            let_go(sess, audio_cap);
        }

        "input.text.append" => {
            let text = data
                .get("text")
                .or_else(|| val.get("text"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            if text.is_empty() {
                return;
            }
            let turn_id = NEXT_TURN_SEQ.fetch_add(1, Ordering::Relaxed);
            let utt_epoch = sess.active_utterance_epoch.load(Ordering::Acquire);
            // If this text turn is an explicit end-call or mic-mute command, cancel older turns immediately.
            let is_end_call = state.voice_runtime().turn_profile().is_end_call_command(&text);
            let is_urgent_control = is_end_call || crate::voice::turn_pipeline::is_mic_mute_command(&text);
            if is_urgent_control {
                turn_queue.interrupt_older_turns_and_cancel(barge_in_cancel);
                state.voice_runtime().be_quiet();
                let reason = if is_end_call { "voice_end_call" } else { "mic_mute" };
                sess.session_cancel.cancel(reason);
            }
            let queue_epoch = turn_queue.current_cancel_epoch();
            let turn_event_id = format!("turn:{}:{}", sess.session_id, turn_id);
            turn_queue.enqueue_immediate(QueuedTurn {
                origin: Origin::Typed,
                session_id: sess.session_id.clone(),
                turn_event_id,
                capture_mode: "turn_dictate".to_string(),
                synthesize_only_tts: sess.synthesize_only_tts,
                text: text.clone(),
                user_transcript_to_emit: Some(text),
                utterance_epoch: utt_epoch,
                queue_epoch,
                turn_id,
                vad_end_ms: 0,
                stt_ms: 0.0,
                gate_ms: 0.0,
                gate_score: 1.0,
                t_pipeline: Instant::now(),
                promoted_speculative: None,
            });
        }

        "computer.input.nack" => {
            let scope = data
                .get("scope")
                .and_then(|v| v.as_str())
                .unwrap_or("user-input");
            // B-12: Stop active speech, commands & tasks on escape/permission/user-input nack!
            cancel_active_interjection(&sess.active_interjection_cancel, "user_nack");
            let cur_epoch = sess.active_utterance_epoch.load(Ordering::Acquire);
            for (ep, rbs) in
                rollback_active_speculative_epochs(&sess.spec_ledger, cur_epoch, "user_nack")
            {
                emit_speculative_rollbacks(state, tx, &sess.session_id, started, ep, &rbs);
            }
            turn_queue.interrupt_older_turns_and_cancel(barge_in_cancel);
            tts_playing.store(false, Ordering::Release);
            sess.session_cancel.cancel("user_nack");
            state.voice_runtime().be_quiet();
            let _ = sess.screen.op_cancel(&Map::new());
            if scope == "user-input" {
                send_envelope(
                    tx,
                    "pointer.taken",
                    Some(&sess.session_id),
                    started,
                    json!({ "idle_s": 0.0 }),
                );
            } else if scope == "escape" && any_peer_stream_live(&sess.peer_streams) {
                for transport in stop_all_peer_streams(&sess.peer_streams, "escape") {
                    transport.close(1000, "escape");
                }
                send_envelope(
                    tx,
                    "live.state",
                    Some(&sess.session_id),
                    started,
                    json!({ "on": false, "provider": sess.live_provider }),
                );
            }
        }

        "computer.command.results" => {
            sess.screen.take_from(&sess.session_id, |hub| hub.resolve_command_results(data));
        }

        "ax.result" | "ax.elements" => {
            sess.screen.take_from(&sess.session_id, |hub| hub.resolve_ax_result(data));
        }

        "session.surface" => {
            state.computer_rpc().resolve_surface_report(data);
        }

        "desktops" => {
            if sess.is_owner || state.owner_token().is_none() {
                state.computer_rpc().know_desks(data);
            }
        }

        "media.frame.meta" => {
            if let Some(seq) = data.get("seq").and_then(|v| v.as_u64()) {
                let w = data.get("width").and_then(|v| v.as_u64()).map(|n| n as u32);
                let h = data.get("height").and_then(|v| v.as_u64()).map(|n| n as u32);
                sess.screen.take_from(&sess.session_id, |hub| hub.update_frame_meta(seq as u32, w, h));
            }
        }

        "client.state" => {
            let app = data.get("frontmost_app").and_then(|v| v.as_str());
            if let Some(a) = app {
                sess.frontmost_app = Some(a.to_string());
            }
            let words = |key: &str| {
                let all = data.get(key).and_then(|v| v.as_array());
                all.map(|all| all.iter().filter_map(|x| x.as_str().map(String::from)).collect::<Vec<_>>())
            };
            sess.screen.take_from(&sess.session_id, |hub| {
                hub.sync_client_state(app, words("held"), words("closed_apps").unwrap_or_default());
                hub.sync_held_back(data.get("frames_held").and_then(|v| v.as_str()));
            });
            if let Some(vqe) = data
                .get("vqe_backend")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                state.tts_echo().set_vqe_backend(vqe);
            }
            // Only the person's own app can say yes for them; anyone can take it back.
            let allowed = data.get("drive_consent").and_then(|v| v.as_bool()).filter(|yes| !sess.is_desk && (sess.is_owner || !yes));
            if let Some(dc) = allowed {
                let revoked = state.computer_rpc().sync_session_config(None, None, Some(dc));
                if revoked {
                    let _ = state.computer_rpc().op_cancel(&Map::new());
                }
            }
        }

        // Only the person's own app says yes or no for them.
        "confirm.reply" if turn_queue.is_the_persons.load(Ordering::Acquire) => {
            let cid = data
                .get("confirm_id")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let approved = data
                .get("approved")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            if !cid.is_empty() {
                // First unblock any gated `op_act` confirmation wait on this session.
                let answer = (data["unanswered"] != true).then_some(approved);
                let resolved_act = state.computer_rpc().resolve_confirm_reply(cid, answer);
                if !resolved_act {
                    let choice = if approved { "approve" } else { "reject" };
                    let _ = state.decision_respond(cid, choice, Some("confirm"), Some("user"), None);
                }
            }
        }

        "answer.insert" => {
            let text = data.get("text").and_then(|v| v.as_str()).unwrap_or("");
            if !text.is_empty() {
                send_envelope(
                    tx,
                    "computer.label.updated",
                    Some(&sess.session_id),
                    started,
                    json!({ "label": "Listening", "detail": "inserted" }),
                );
            }
        }

        "agent.name" => {
            let id = data.get("id").and_then(|v| v.as_str()).unwrap_or("");
            let name = data.get("name").and_then(|v| v.as_str()).unwrap_or("");
            if !id.is_empty() {
                let mut patch = Map::new();
                patch.insert("name".to_string(), Value::String(name.to_string()));
                patch.insert("lock_as_user".to_string(), Value::Bool(true));
                let _ = state.rename_peer_identity(id, &patch);
                let actors = state.list_actors(None)["actors"].clone();
                send_envelope(
                    tx,
                    "actors.updated",
                    Some(&sess.session_id),
                    started,
                    json!({ "actors": actors }),
                );
            }
        }

        "routines.set" => {
            let _ = fs::write(
                state.data_dir_resolved().join("routines.json"),
                serde_json::to_string_pretty(data).unwrap_or_default(),
            );
        }

        "voices.set" => {
            // B-19: ClientSession sends `{"agents": {"xdive": "<voice>", ...}}` (also accept top-level fallback)
            let of_xdive = |voices: &Value| {
                let voice = [&voices["agents"]["xdive"], &voices["agents"]["coordinator"], &voices["xdive"]].into_iter().find_map(Value::as_str)?;
                Some(voice.trim().to_string()).filter(|voice| !voice.is_empty())
            };
            let path = state.data_dir_resolved().join("voices.json");
            let before = fs::read(&path).ok().and_then(|raw| serde_json::from_slice::<Value>(&raw).ok()).unwrap_or_default();
            // The app sends this each time it connects. Only a new pick counts, or an old one would undo what was picked in Settings.
            if let Some(voice) = of_xdive(data).filter(|voice| of_xdive(&before).as_ref() != Some(voice)) {
                let _ = state.voice_runtime().voice_settings_set(&Map::from_iter([("tts_voice".to_string(), Value::String(voice))]));
            }
            let _ = fs::write(path, serde_json::to_string_pretty(data).unwrap_or_default());
        }

        "seats.set" => {
            // Single canonical identity writer via WAL `~/.xdive/identities.sqlite` (`identities.rs`)
            if let Some(key) = data.get("key").and_then(|v| v.as_str()).filter(|s| !s.trim().is_empty()) {
                let mut patch = data.as_object().cloned().unwrap_or_default();
                patch.insert("lock_as_user".to_string(), Value::Bool(true));
                if let Err(refused) = state.rename_peer_identity(key, &patch) {
                    send_envelope(tx, "error", Some(&sess.session_id), started, json!({ "code": "seat", "message": refused.message() }));
                }
            }
            let actors = state.list_actors(None)["actors"].clone();
            send_envelope(
                tx,
                "actors.updated",
                Some(&sess.session_id),
                started,
                json!({ "actors": actors }),
            );
            send_envelope(
                tx,
                "agents.updated",
                Some(&sess.session_id),
                started,
                json!({ "agents": build_agents_payload(&actors) }),
            );
        }

        // Compat daemon control frames (preserves 100% of existing integration.rs WS tests)
        "ping" => {
            send_raw_json(
                tx,
                &json!({
                    "type": "pong",
                    "ts_ms": now_epoch_ms(),
                    "echo": val.get("ts").cloned().unwrap_or(Value::Null),
                }),
            );
        }
        "status" => {
            send_raw_json(
                tx,
                &json!({
                    "type": "status",
                    "session_open": sess.session_open,
                    "value": state.status_payload(),
                }),
            );
        }
        "policy.check" => {
            let action = val.get("action").cloned().unwrap_or_else(|| val.clone());
            let reply = match state.evaluate_auto_approve(&action) {
                Ok(res) => json!({ "type": "policy.result", "ok": true, "value": res }),
                Err(e) => json!({ "type": "policy.result", "ok": false, "error": e.message() }),
            };
            send_raw_json(tx, &reply);
        }
        "turn.route" => {
            let reply = match state.route_turn(val) {
                Ok(res) => json!({ "type": "turn.routed", "ok": true, "value": res }),
                Err(e) => json!({ "type": "turn.routed", "ok": false, "error": e.message() }),
            };
            send_raw_json(tx, &reply);
        }
        "room.message.in" | "room.person.left" | "room.item.local" => {
            let result = if !sess.is_owner {
                Err(crate::state::DaemonError::Forbidden("only the owner's app may send room messages".to_string()))
            } else if msg_type == "room.message.in" {
                state.surfaces_party().room_message_in(state, data)
            } else if msg_type == "room.item.local" {
                state.surfaces_party().room_item_local(data)
            } else {
                state.surfaces_party().room_person_left(data)
            };
            let reply = match result {
                Ok(value) => json!({ "type": msg_type, "ok": true, "value": value }),
                Err(e) => json!({ "type": msg_type, "ok": false, "error": e.message() }),
            };
            send_raw_json(tx, &reply);
        }
        "actors.list" => {
            send_raw_json(
                tx,
                &json!({
                    "type": "actors.updated",
                    "actors": state.list_actors(None)["actors"],
                }),
            );
        }
        "placed.list" => {
            send_raw_json(
                tx,
                &json!({
                    "type": "placed.updated",
                    "items": state.list_placed_items(&Map::new())["items"],
                }),
            );
        }
        _ => {
            send_raw_json(
                tx,
                &json!({
                    "type": "ack",
                    "received": msg_type,
                    "ts_ms": now_epoch_ms(),
                }),
            );
        }
    }
}

fn emit_speculative_rollbacks(
    state: &Arc<DaemonState>,
    tx: &SessionOutboundTx,
    session_id: &str,
    started: Instant,
    utterance_epoch: u64,
    rollbacks: &[RollbackOutcome],
) {
    for rb in rollbacks {
        let payload = json!({
            "session_id": session_id,
            "utterance_epoch": utterance_epoch,
            "clause_id": rb.clause_id,
            "reason": rb.reason,
            "rollback_ms": rb.rollback_ms,
            "was_staged_dropped": rb.was_staged_dropped,
            "executed_rollback_ops": rb.executed_rollback_ops,
        });
        send_envelope(
            tx,
            "coordinator:speculative_rollback",
            Some(session_id),
            started,
            payload.clone(),
        );
        let mut ws_evt = payload;
        if let Some(obj) = ws_evt.as_object_mut() {
            obj.insert(
                "type".to_string(),
                Value::String("coordinator:speculative_rollback".to_string()),
            );
        }
        state.broadcast_ws(&ws_evt);
    }
}

/// Decide whether `side_effect_class` is allowed to start REAL mid-sentence execution at an
/// early-pause tick (Pattern 65: strictly `ReadonlyPrefetch` or `ReversibleUiDraft`; NEVER
/// `IrreversibleMutation` or `ConfirmHeldMutation`).
fn can_execute_speculatively_live(side_effect_class: SideEffectClass) -> bool {
    matches!(
        side_effect_class,
        SideEffectClass::ReadonlyPrefetch | SideEffectClass::ReversibleUiDraft
    )
}

/// Resolve the text to send to the Coordinator on `FinalCommit` after reconciling speculative clauses.
/// - Returns `None` when the ENTIRE utterance was already dispatched speculatively (zero double-exec!).
/// - Returns `Some(delta_with_context)` when a prefix ran speculatively and a continuation tail remains.
/// - Returns `Some(full_transcript)` when nothing was promoted.
fn resolve_final_commit_dispatch_text(
    full_transcript: &str,
    promo: Option<&PromotionOutcome>,
    promoted_texts: &[String],
) -> Option<String> {
    let trimmed = full_transcript.trim();
    if trimmed.is_empty() {
        return None;
    }
    let Some(outcome) = promo else {
        return Some(trimmed.to_string());
    };
    if outcome.promoted_clause_ids.is_empty() {
        return Some(trimmed.to_string());
    }
    let delta = outcome.remaining_delta_text.trim();
    if delta.is_empty() {
        return None;
    }
    let started_summary = promoted_texts
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("; ");
    if started_summary.is_empty() {
        Some(delta.to_string())
    } else {
        Some(format!("(already started: {started_summary}) {delta}"))
    }
}

/// Execute a speculative clause immediately mid-sentence (with Pattern 65 taint & cancel token)
/// using the supplied runner (direct peer utterance enqueue in production,
/// deterministic stub in unit tests).
///
/// Lock hygiene: NEVER holds `spec_ledger` across `thread::spawn`, `send_envelope`, or WS broadcasts.
#[allow(clippy::too_many_arguments)]
fn dispatch_speculative_clause_with_runner<R>(
    state: &Arc<DaemonState>,
    tx: &SessionOutboundTx,
    session_id: &str,
    started: Instant,
    utterance_epoch: u64,
    receipt: &SpeculativeClauseReceipt,
    side_effect_class: SideEffectClass,
    spec_ledger: Option<&Arc<Mutex<SessionSpeculativeLedger>>>,
    runner: R,
) -> bool
where
    R: FnOnce(String, Vec<String>, TurnCancelToken) -> Result<String, String> + Send + 'static,
{
    if !can_execute_speculatively_live(side_effect_class) {
        return false;
    }
    if receipt.cancel_token.is_cancelled() {
        return false;
    }
    let clause_id = receipt.clause_id.clone();
    if let Some(ledger_arc) = spec_ledger {
        let marked = ledger_arc
            .lock()
            .map(|mut l| l.mark_execution_started(&clause_id))
            .unwrap_or(false);
        if !marked {
            return false;
        }
    }
    let clause_text = receipt.text.clone();
    let cancel_tok = receipt.cancel_token.clone();
    let result_handle = receipt.result_handle.clone();
    let ledger_bg = spec_ledger.cloned();
    let taint_sources = vec![SPECULATIVE_TAINT_TAG.to_string()];
    let state_bg = Arc::clone(state);
    let tx_bg = tx.clone();
    let sid_bg = session_id.to_string();
    let cid_bg = clause_id.clone();

    let spawned = thread::Builder::new()
        .name(format!("xdive-spec-exec-{clause_id}"))
        .spawn(move || {
            if cancel_tok.is_cancelled() {
                result_handle.complete(Err("cancelled".to_string()));
                return;
            }
            let res = runner(clause_text, taint_sources, cancel_tok.clone());
            result_handle.complete(res.clone());
            if let Some(ref l_arc) = ledger_bg {
                if let Ok(mut l) = l_arc.lock() {
                    l.mark_completed(&cid_bg, res.clone());
                }
            }
            if cancel_tok.is_cancelled() {
                return;
            }
            let (ok, summary) = match res {
                Ok(text) => (true, text),
                Err(err) => (false, err),
            };
            let payload = json!({
                "session_id": sid_bg,
                "utterance_epoch": utterance_epoch,
                "clause_id": cid_bg,
                "silent_speculative": true,
                "ok": ok,
                "summary": summary,
            });
            send_envelope(
                &tx_bg,
                "coordinator:speculative_result",
                Some(&sid_bg),
                started,
                payload.clone(),
            );
            let mut ws_evt = payload;
            if let Some(obj) = ws_evt.as_object_mut() {
                obj.insert(
                    "type".to_string(),
                    Value::String("coordinator:speculative_result".to_string()),
                );
            }
            state_bg.broadcast_ws(&ws_evt);
        })
        .is_ok();

    if !spawned {
        receipt
            .result_handle
            .complete(Err("speculative_spawn_failed".to_string()));
        if let Some(ledger_arc) = spec_ledger {
            if let Ok(mut l) = ledger_arc.lock() {
                l.mark_execution_failed(&clause_id, "speculative_spawn_failed".to_string());
            }
        }
    }
    spawned
}

/// Mid-sentence AI interjection hook — retired with the embedded rival harness.
#[allow(clippy::too_many_arguments)]
fn spawn_ai_interjection_turn(
    _state: Arc<DaemonState>,
    _tx: SessionOutboundTx,
    _session_id: String,
    _started: Instant,
    _utterance_epoch: u64,
    _active_utterance_epoch: Arc<AtomicU64>,
    _session_cancel: TurnCancelToken,
    _active_interjection_cancel: Arc<Mutex<Option<(u64, TurnCancelToken)>>>,
    _synthesize_only_tts: bool,
    _tts_playing: Arc<AtomicBool>,
    _tts_active_speakers: Arc<AtomicU64>,
    _barge_in_cancel: Arc<AtomicBool>,
    _owner_score: Option<f64>,
    _interj: AiInterjectionReady,
) {}

#[allow(clippy::too_many_arguments)]
fn spawn_early_pause_worker(
    state: Arc<DaemonState>,
    session_id: String,
    synthesize_only_tts: bool,
    utterance_epoch: u64,
    tick: EarlyPauseTick,
    pcm_16k: Vec<i16>,
    smart_turn_pcm: Vec<i16>,
    pause_answer: Arc<Mutex<Option<PauseAnswer>>>,
    active_utterance_epoch: Arc<AtomicU64>,
    last_user_partial: Arc<Mutex<(u64, String)>>,
    last_interjection_epoch: Arc<AtomicU64>,
    session_cancel: TurnCancelToken,
    active_interjection_cancel: Arc<Mutex<Option<(u64, TurnCancelToken)>>>,
    clause_fsm: Arc<Mutex<ClauseBoundaryFsm>>,
    spec_ledger: Arc<Mutex<SessionSpeculativeLedger>>,
    early_pause_busy: Arc<AtomicBool>,
    tts_playing: Arc<AtomicBool>,
    tts_active_speakers: Arc<AtomicU64>,
    barge_in_cancel: Arc<AtomicBool>,
    tx: SessionOutboundTx,
    started: Instant,
) {
    if early_pause_busy
        .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
        .is_err()
    {
        return;
    }
    let busy_err = Arc::clone(&early_pause_busy);
    let spawn_res = thread::Builder::new()
        .name(format!("xdive-early-pause-{utterance_epoch}-{}", tick.quiet_ms))
        .spawn(move || {
            struct BusyGuard(Arc<AtomicBool>);
            impl Drop for BusyGuard {
                fn drop(&mut self) {
                    self.0.store(false, Ordering::Release);
                }
            }
            let _guard = BusyGuard(early_pause_busy);
            crate::live_pictures::somebody_waits();

            // Drop immediately if the utterance already committed or restarted.
            if active_utterance_epoch.load(Ordering::Acquire) != utterance_epoch {
                return;
            }
            let after_margin_db = clause_fsm
                .lock()
                .map(|f| f.config.after_margin_db)
                .unwrap_or(6.0);
            if tick.after_db > tick.frozen_noise_db + after_margin_db {
                return;
            }

            let voice_rt = state.voice_runtime();
            let during_tts = tick.captured_during_tts || state.tts_echo().is_playing_or_grace();
            let after_speaking = !during_tts && state.tts_echo().began_after_speaking(tick.speech_ms + tick.quiet_ms);

            let known = pause_answer.lock().ok().and_then(|a| a.clone()).filter(|a| a.pause == tick.pause);
            if known.is_some() && !tick.speculation {
                return; // one look at a pause is enough where nothing is done before its end
            }

            // 1. Early WeSpeaker owner verification (>= 180 ms, sticky per utterance_epoch >= 0.45).
            let gate_enabled = state
                .get_voice_gate()
                .get("voice_gate_enabled")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            let (owner_verified, owner_score) = if !gate_enabled {
                (true, Some(1.0))
            } else {
                match voice_rt.speaker_gate().verify_early_clause_owner_16k(
                    &state,
                    utterance_epoch,
                    &pcm_16k,
                ) {
                    Some(dec) => (dec.admitted && dec.is_me, dec.score),
                    None => (!during_tts, None),
                }
            };
            if !owner_verified {
                return;
            }

            // 2. What was said so far. Without it, the sound alone says whether the thought is over.
            let Some(mut hyp) = voice_rt.transcribe_so_far(&pcm_16k, tick.utterance_start) else {
                if known.is_none() && !during_tts && voice_rt.listener().hears_only_what_is_over() {
                    let scored = voice_rt.smart_turn_scorer().score_pcm16(&smart_turn_pcm, tick.quiet_ms);
                    if let Some(mut answer) = pause_answer.lock().ok().filter(|_| scored.backend == "onnx_cpu") {
                        let verdict = voice_rt.turn_profile().judge_pause(scored.probability, None);
                        *answer = Some(PauseAnswer { pause: tick.pause, verdict, sentence_prob: scored.probability, words: String::new(), is_all: false, until: tick.current_sample });
                    }
                }
                return;
            };

            // 3. TtsEchoTracker own-voice suppression check.
            let echo_eval = state.tts_echo().evaluate_transcript(
                &hyp.text,
                during_tts,
                Some(tick.clip_rms),
                None,
            );
            let echo_detected = echo_eval.is_echo
                && !after_speaking
                && !state.tts_echo().is_owner_speaking(gate_enabled && owner_verified, owner_score);

            if tick.words_before.is_empty() && !echo_detected {
                hyp.text = state.or_a_name(&hyp.text, &pcm_16k);
            }

            // Drop stale hypothesis if FinalCommit / Start already happened while STT ran.
            if active_utterance_epoch.load(Ordering::Acquire) != utterance_epoch {
                return;
            }

            let words = format!("{} {}", tick.words_before, hyp.text.trim()).trim().to_string();

            // Stream verified, non-echo partial user words directly into chat as they speak.
            if emit_user_partial_transcript(
                &tx,
                &session_id,
                started,
                utterance_epoch,
                &words,
                owner_verified,
                echo_detected,
                &last_user_partial,
            ) {
                state.shows_who_listens(&words, Duration::from_millis(tick.speech_ms + tick.quiet_ms));
            }

            // 4. Whether the thought is over: the sentence model, asked once for each pause, and the recognizer's own full stop.
            let profile = voice_rt.turn_profile();
            let written_end = hyp.writes_punctuation.then(|| ends_a_sentence(&hyp.text));
            let (sentence_prob, sentence_backend) = match known {
                Some(answer) => (answer.sentence_prob, "onnx_cpu".to_string()),
                None => {
                    let scored = voice_rt.smart_turn_scorer().score_pcm16(&smart_turn_pcm, tick.quiet_ms);
                    (scored.probability, scored.backend)
                }
            };
            if sentence_backend == "onnx_cpu" && !echo_detected {
                let verdict = match profile.judge_pause(sentence_prob, written_end) {
                    PauseVerdict::Over if asks(&hyp.text) => PauseVerdict::Asked,
                    verdict => verdict,
                };
                if let Ok(mut answer) = pause_answer.lock() {
                    let is_all = pcm_16k.len() as u64 == tick.current_sample - tick.utterance_start;
                    *answer = Some(PauseAnswer { pause: tick.pause, verdict, sentence_prob, words, is_all, until: tick.current_sample });
                }
            }

            // In a mode where nothing leaves before the thought is over, that was all.
            // A partial match cannot authorize a message. The full clip may still be rejected.
            if !tick.speculation || voice_rt.checks_voice(&state) {
                return;
            }

            // 5. Evaluate dual-clock ClauseBoundaryFsm with Pattern 65 taint policy.
            let completeness = profile.evaluate_clause_completeness(&hyp.text, written_end == Some(false));
            let gates = crate::voice::clause_fsm::EarlyPauseGates {
                quiet_ms: tick.quiet_ms,
                speech_ms: tick.speech_ms,
                after_db: tick.after_db,
                frozen_noise_db: tick.frozen_noise_db,
                smart_turn_prob: sentence_prob,
                owner_verified,
                owner_score,
                echo_detected,
                native_eou: hyp.eou_prob.map(|p| p >= 0.85).unwrap_or(false),
                predictive_stable_steps: if hyp.is_stable { 2 } else { 0 },
            };
            let (action, interjection_ready) = match clause_fsm.lock() {
                Ok(mut fsm) => {
                    // Hot-reload open-DATA AI interruption mode policy without restarting the session.
                    fsm.set_ai_interruption_mode(profile.ai_interruption_mode.clone());
                    let interj = fsm.evaluate_ai_interjection(gates, &hyp.text);
                    let act = fsm.evaluate_early_pause(gates, completeness);
                    (act, interj)
                }
                Err(_) => return,
            };

            if let Some(interj) = interjection_ready {
                let payload = json!({
                    "session_id": session_id,
                    "utterance_epoch": utterance_epoch,
                    "mode": interj.mode,
                    "max_interjection_words": interj.max_interjection_words,
                    "trigger_kinds": interj.trigger_kinds,
                    "quiet_ms": interj.quiet_ms,
                    "owner_barge_in_budget_ms": interj.owner_barge_in_budget_ms,
                    "fade_out_ms": interj.fade_out_ms,
                });
                send_envelope(
                    &tx,
                    "coordinator:ai_interjection_ready",
                    Some(&session_id),
                    started,
                    payload.clone(),
                );
                let mut ws_evt = payload;
                if let Some(obj) = ws_evt.as_object_mut() {
                    obj.insert(
                        "type".to_string(),
                        Value::String("coordinator:ai_interjection_ready".to_string()),
                    );
                }
                state.broadcast_ws(&ws_evt);
                // Real non-blocking mid-sentence AI interjection check (at most once per utterance epoch).
                let prev = last_interjection_epoch.swap(utterance_epoch, Ordering::AcqRel);
                if prev != utterance_epoch {
                    spawn_ai_interjection_turn(
                        Arc::clone(&state),
                        tx.clone(),
                        session_id.clone(),
                        started,
                        utterance_epoch,
                        Arc::clone(&active_utterance_epoch),
                        session_cancel.clone(),
                        Arc::clone(&active_interjection_cancel),
                        synthesize_only_tts,
                        Arc::clone(&tts_playing),
                        Arc::clone(&tts_active_speakers),
                        Arc::clone(&barge_in_cancel),
                        owner_score,
                        interj,
                    );
                }
            }

            match action {
                ClauseFsmAction::Hold { .. } | ClauseFsmAction::ReleaseTurn { .. } => {}
                ClauseFsmAction::KvPrewarmOnly { reason } => {
                    eprintln!(
                        "[voice] early_pause epoch={utterance_epoch} quiet_ms={} action=kv_prewarm reason={reason} words={}",
                        tick.quiet_ms, hyp.text.split_whitespace().count()
                    );
                }
                ClauseFsmAction::RollbackAndRedirect { matched_phrase } => {
                    let rollbacks = spec_ledger
                        .lock()
                        .map(|mut l| {
                            l.rollback_epoch(
                                utterance_epoch,
                                &format!("self_correction:{matched_phrase}"),
                            )
                        })
                        .unwrap_or_default();
                    emit_speculative_rollbacks(
                        &state,
                        &tx,
                        &session_id,
                        started,
                        utterance_epoch,
                        &rollbacks,
                    );
                }
                ClauseFsmAction::BlockedIrreversible { reason } => {
                    eprintln!(
                        "[voice] early_pause epoch={utterance_epoch} quiet_ms={} action=blocked_irreversible reason={reason} words={}",
                        tick.quiet_ms, hyp.text.split_whitespace().count()
                    );
                }
                ClauseFsmAction::DispatchSpeculative {
                    side_effect_class,
                    verdict,
                    taint_tag,
                } => {
                    // Tightly scope `spec_ledger` lock so mutex is DROPPED before thread spawn,
                    // `send_envelope`, or `state.broadcast_ws` I/O!
                    let will_execute_live = can_execute_speculatively_live(side_effect_class);
                    let dispatch_decision = {
                        let Ok(mut ledger) = spec_ledger.lock() else {
                            return;
                        };
                        if active_utterance_epoch.load(Ordering::Acquire) != utterance_epoch {
                            return;
                        }
                        match ledger.evaluate_early_pause_dedup(
                            utterance_epoch,
                            &hyp.text,
                            will_execute_live,
                        ) {
                            EarlyPauseDedupDecision::SkipAlreadyCovered { .. }
                            | EarlyPauseDedupDecision::DeferExtensionToFinal { .. } => {
                                return;
                            }
                            EarlyPauseDedupDecision::Dispatch { text }
                            | EarlyPauseDedupDecision::SupersededAndDispatch { text, .. } => {
                                ledger.dispatch_speculative_clause(
                                    utterance_epoch,
                                    tick.utterance_start,
                                    tick.current_sample,
                                    &text,
                                    &hyp.engine_id,
                                    side_effect_class,
                                    Vec::new(),
                                )
                            }
                        }
                    }; // <-- MutexGuard dropped BEFORE spawning runner or performing WS I/O!

                    match dispatch_decision {
                        Ok(receipt) => {
                            let state_exec = Arc::clone(&state);
                            let execution_started = dispatch_speculative_clause_with_runner(
                                &state,
                                &tx,
                                &session_id,
                                started,
                                utterance_epoch,
                                &receipt,
                                side_effect_class,
                                Some(&spec_ledger),
                                move |text, _taint_sources, _cancel_tok| {
                                    // Modality safety: speculative early-pause fragments in live_duplex
                                    // only enqueue for live-stream-capable peers, NEVER turn-only CLIs!
                                    let stream_targets: Vec<String> = state_exec
                                        .targeted_actor_ids_snapshot()
                                        .into_iter()
                                        .filter(|t| state_exec.peer_supports_live_stream(t))
                                        .collect();
                                    if !stream_targets.is_empty() {
                                        state_exec.tell_among(&text, &stream_targets, "voice", false, &state_exec.room_keys(&stream_targets), None);
                                    }
                                    Ok(String::new())
                                },
                            );
                            let payload = json!({
                                "session_id": session_id,
                                "utterance_epoch": utterance_epoch,
                                "clause_id": receipt.clause_id,
                                "engine_id": receipt.engine_id,
                                "side_effect_class": side_effect_class,
                                "verdict": verdict,
                                "taint_tag": taint_tag,
                                "taint_sources": receipt.taint_sources(),
                                "state": receipt.state,
                                "execution_started": execution_started,
                                "silent_speculative": execution_started,
                                "quiet_ms": tick.quiet_ms,
                                "smart_turn_prob": sentence_prob,
                                "smart_turn_backend": sentence_backend,
                                "owner_score": owner_score,
                                "stt_latency_ms": hyp.latency_ms,
                            });
                            send_envelope(
                                &tx,
                                "coordinator:speculative_dispatch",
                                Some(&session_id),
                                started,
                                payload.clone(),
                            );
                            let mut ws_evt = payload;
                            if let Some(obj) = ws_evt.as_object_mut() {
                                obj.insert(
                                    "type".to_string(),
                                    Value::String("coordinator:speculative_dispatch".to_string()),
                                );
                            }
                            state.broadcast_ws(&ws_evt);
                        }
                        Err(block_reason) => {
                            eprintln!(
                                "[voice] early_pause epoch={utterance_epoch} ledger_blocked={block_reason} words={}",
                                hyp.text.split_whitespace().count()
                            );
                        }
                    }
                }
            }
        });
    if spawn_res.is_err() {
        busy_err.store(false, Ordering::Release);
    }
}

/// What becomes of a dictation. When nobody could write it down, `why` says so in plain words, and nothing is sent off.
fn dictation_final(heard: Result<String, String>, auto_send: bool, utterance_epoch: u64) -> Value {
    let (text, why) = heard.map_or_else(|why| (String::new(), Some(why)), |text| (text.trim().to_string(), None));
    json!({ "text": text, "auto_send": auto_send && why.is_none(), "utterance_epoch": utterance_epoch, "why": why })
}

/// Whose voice it is, and what was said with how many milliseconds that took. Both are found out at once. When somebody outside this
/// Mac writes it down, whose voice it is comes first: what somebody else in the room says never leaves this Mac.
fn whose_and_what(
    leaves: bool,
    pressed_to_talk: bool,
    whose: thread::JoinHandle<SpeakerGateDecision>,
    what: impl FnOnce() -> Result<(String, f64), String>,
) -> (Option<SpeakerGateDecision>, Result<(String, f64), String>) {
    if !leaves {
        let said = what();
        return (whose.join().ok(), said);
    }
    let whose = whose.join().ok();
    let may = pressed_to_talk || whose.as_ref().is_some_and(|voice| voice.admitted);
    (whose, if may { what() } else { Ok((String::new(), 0.0)) })
}

/// Only the app on this connection gets the words. No history, focus, broadcast or change of addressee.
#[allow(clippy::too_many_arguments)]
fn rejected_voice(
    state: &DaemonState, tx: &SessionOutboundTx, session: &str, started: Instant, turn_id: u64,
    is_owner: bool, gate: &SpeakerGateDecision, words: &str, chosen: &[String], mode: &str,
) -> Vec<String> {
    if !is_owner { return Vec::new(); }
    let voice = state.voice_runtime();
    let mut targets = Vec::new();
    if gate.score.is_some() {
        if words.trim().is_empty() {
            // Remote transcription was withheld. Without a name, use the same audience as an unnamed line.
            let listed = state.list_actors(None);
            let rows = listed["actors"].as_array().map_or(&[][..], Vec::as_slice);
            let takers = state.takers(rows, chosen, None);
            targets = state.reaches(takers.who, &state.capture_mode(mode)).0;
        } else if !state.is_lone_filler(mode, words) {
            let decision = route_what_was_said_to(state, voice.potion_classifier().as_deref(), &voice.turn_profile(), words, chosen);
            if !matches!(decision.action.as_str(), "stay_quiet" | "end_call" | "mute_mic" | "interrupt_stop") {
                let (who, itself) = super::fast_reply::who_has_it(state, &decision, mode);
                targets = who;
                if itself.is_some() { targets.push("xdive".into()); }
            }
        }
    }
    send_envelope(tx, "voice_gate_rejected", Some(session), started, json!({
        "reason": gate.reason, "kind": gate.decision, "source": gate.engine,
        "turn_id": turn_id, "words": words, "who": {"name":null, "known":false},
        "targets": targets,
        "message": "That didn't sound like you, so nobody got it.",
    }));
    state.room_keys(&targets)
}

#[allow(clippy::too_many_arguments)]
fn spawn_audio_turn_worker(
    state: Arc<DaemonState>,
    session_id: String,
    capture_mode: String,
    synthesize_only_tts: bool,
    is_owner: bool,
    waiting: Vec<Arc<dyn RealtimeTransport>>,
    pcm_16k: Vec<i16>,
    said: Instant,
    vad_end_ms: u64,
    captured_during_tts: bool,
    clip_rms: f64,
    words: Option<String>,
    told: bool,
    pressed_to_talk: bool,
    utterance_epoch: u64,
    spec_ledger: Arc<Mutex<SessionSpeculativeLedger>>,
    ticket: SeqTicket<QueuedTurn>,
    tx: SessionOutboundTx,
    started: Instant,
) {
    let turn_id = NEXT_TURN_SEQ.fetch_add(1, Ordering::Relaxed);
    let _ = thread::Builder::new()
        .name(format!("xdive-voice-stt-{turn_id}"))
        .spawn(move || {
            crate::live_pictures::somebody_waits();
            let t_pipeline = said;
            let voice_rt = state.voice_runtime();
            let during_tts = captured_during_tts || state.tts_echo().is_playing_or_grace();
            // Nothing came of what was said: what had begun for it is taken back, and the person sees that xdive listens again.
            let nothing_came_of_it = |why: &str| {
                let rolled_back = spec_ledger.lock().map(|mut l| l.rollback_epoch(utterance_epoch, why)).unwrap_or_default();
                emit_speculative_rollbacks(&state, &tx, &session_id, started, utterance_epoch, &rolled_back);
                emit_user_final_transcript(&tx, &session_id, started, "", utterance_epoch, turn_id, &format!("turn:{session_id}:{turn_id}"), None);
                state.listen(Vec::new());
                if !during_tts {
                    say_it_listens_again(&tx, &session_id, started, why);
                }
            };
            let after_speaking = !during_tts && state.tts_echo().began_after_speaking(pcm_16k.len() as u64 / 16);

            let state_gate = Arc::clone(&state);
            let theirs_at = state.capture_mode(&capture_mode)["voice_is_theirs_at"].as_f64();
            let voice_from = pcm_16k.len().saturating_sub(RING_CAPACITY_SAMPLES);
            let pcm_gate = pcm_16k[voice_from..].to_vec();
            let gate_handle = thread::spawn(move || {
                crate::live_pictures::somebody_waits();
                state_gate.voice_runtime().gate_speaker_16k_ex(&state_gate, &pcm_gate, during_tts, theirs_at)
            });

            let is_known = words.is_some();
            let listener = voice_rt.listener();
            let (mut gate_res, stt_res) = whose_and_what(!is_known && listener.company().is_some(), pressed_to_talk, gate_handle, || match words {
                Some(known) => Ok((known, 0.0)),
                None => voice_rt.write_down(&listener, &pcm_16k).map(|heard| (heard.text, heard.latency_ms)),
            });
            if let Some(g) = gate_res.as_mut().filter(|_| pressed_to_talk) {
                g.pressed_to_talk();
            }

            let (gate_decision_lbl, gate_score_opt, gate_is_me) = gate_res
                .as_ref()
                .map(|g| (g.decision.as_str(), g.score, g.is_me))
                .unwrap_or(("none", None, false));

            let (raw_transcript, stt_ms) = match stt_res {
                Ok(said) => said,
                Err(_) if gate_res.as_ref().is_some_and(|g| !g.admitted) => (String::new(), 0.0),
                Err(err) => {
                    eprintln!("[voice] turn={turn_id} stt_error={err}");
                    nothing_came_of_it("stt_error");
                    send_envelope(&tx, "error", Some(&session_id), started, json!({ "code": "audio", "message": why_unheard(&listener, err) }));
                    ticket.skip();
                    return;
                }
            };

            // 1. Run lexical + acoustic own-voice echo suppression FIRST before emitting
            //    any chat bubble, coordinator turn, or speaker-rejection toast!
            //    Words the owner's voiceprint matched are theirs, even when the last reply used the same words.
            let owner_speaking = gate_res
                .as_ref()
                .is_some_and(|g| state.tts_echo().is_owner_speaking(g.admitted && g.is_me, g.score));
            if !owner_speaking && !after_speaking && !raw_transcript.trim().is_empty() {
                let echo_eval = state.tts_echo().evaluate_transcript(
                    &raw_transcript,
                    during_tts,
                    Some(clip_rms),
                    None,
                );
                if echo_eval.is_echo {
                    state.tts_echo().heard_own_words(clip_rms);
                    eprintln!(
                        "[voice] turn={turn_id} vad_end_ms={vad_end_ms} dropped=self_echo reason={} backend={} speaker_gate_decision={gate_decision_lbl} score={gate_score_opt:?} is_me={gate_is_me} lexical_echo={:?} captured_during_tts={during_tts} words={}",
                        echo_eval.reason,
                        echo_eval.backend,
                        echo_eval.lexical_match.as_ref().map(|m| (&m.rule, m.share)),
                        raw_transcript.split_whitespace().count()
                    );
                    nothing_came_of_it("self_echo");
                    ticket.skip();
                    return;
                }
            }

            let queue_epoch = ticket.epoch();
            let job = |origin, text, user_transcript_to_emit, promoted_speculative| QueuedTurn {
                origin, text, user_transcript_to_emit, promoted_speculative,
                session_id: session_id.clone(), turn_event_id: format!("turn:{session_id}:{turn_id}"),
                capture_mode: capture_mode.clone(), synthesize_only_tts, utterance_epoch, queue_epoch,
                turn_id, vad_end_ms, stt_ms, t_pipeline,
                gate_ms: gate_res.as_ref().map_or(0.0, |g| g.latency_ms),
                gate_score: gate_score_opt.unwrap_or(0.0),
            };
            if let Some(gate) = gate_res.as_ref().filter(|g| !g.admitted) {
                // Without words an overlap cannot be distinguished from our own echo.
                let keys = if during_tts && raw_transcript.trim().is_empty() { Vec::new() } else {
                    rejected_voice(&state, &tx, &session_id, started, turn_id, is_owner, gate,
                        &raw_transcript, &state.chosen_at(t_pipeline), &capture_mode)
                };
                nothing_came_of_it("speaker_gate_rejected");
                if keys.is_empty() { ticket.skip(); } else {
                    ticket.resolve(job(Origin::KeptOut(keys), String::new(), None, None));
                }
                return;
            }

            if raw_transcript.trim().is_empty() {
                nothing_came_of_it("empty_transcript");
                ticket.skip();
                return;
            }
            // The server hears the pause too, so it knows when to answer.
            for transport in waiting {
                let rate = transport.descriptor().audio_rate.max(1);
                let audio = state.resample_pcm16(&pcm_16k, 16_000, rate);
                let tenth = (rate as usize / 10).max(1);
                let quiet = vec![0i16; tenth];
                for piece in audio.chunks(tenth).chain(std::iter::repeat_n(quiet.as_slice(), 5)) {
                    if !transport.wait_for_audio_space(Duration::from_secs(1)) { break; }
                    let bytes = piece.iter().flat_map(|sample| sample.to_le_bytes()).collect();
                    if transport.try_send_audio(AudioChunk::new(bytes, rate, turn_id)).is_err() { break; }
                }
            }
            eprintln!(
                "[voice] turn={turn_id} vad_end_ms={vad_end_ms} speaker_gate_decision={gate_decision_lbl} score={gate_score_opt:?} is_me={gate_is_me} lexical_echo=false captured_during_tts={during_tts} words={}",
                raw_transcript.split_whitespace().count()
            );

            let profile = voice_rt.turn_profile();
            // Words that are known from the pause were asked for a name there.
            let transcript = if is_known { raw_transcript.trim().to_string() } else { state.or_a_name(&raw_transcript, &pcm_16k) };
            if !told {
                tell_they_are_heard(&state, &tx, &session_id, started, &capture_mode, said, &transcript);
            }

            // Reconcile any early-pause speculative clauses against the authoritative FinalCommit
            // transcript: promote verbatim executed matches (clearing taint, preventing double-exec),
            // release staged holds so ConfirmHeldMutation runs normally, and roll back mismatches.
            let correction_triggers = profile.speculative_correction.all_correction_triggers();
            let (promo, promoted_texts, promoted_delivery) = match spec_ledger.lock() {
                Ok(mut l) => {
                    let outcome = l.reconcile_final_commit(
                        utterance_epoch,
                        &transcript,
                        &correction_triggers,
                    );
                    let texts: Vec<String> = outcome
                        .promoted_clause_ids
                        .iter()
                        .filter_map(|id| l.get(id).map(|r| r.text.clone()))
                        .collect();
                    let delivery = outcome.promoted_clause_ids.last().and_then(|id| {
                        l.get(id).map(|r| PromotedSpeculativeDelivery {
                            clause_id: r.clause_id.clone(),
                            fallback_text: transcript.clone(),
                            result_handle: r.result_handle.clone(),
                            cancel_token: r.cancel_token.clone(),
                        })
                    });
                    (Some(outcome), texts, delivery)
                }
                Err(_) => (None, Vec::new(), None),
            };
            if let Some(ref outcome) = promo {
                if !outcome.rolled_back.is_empty() {
                    emit_speculative_rollbacks(
                        &state,
                        &tx,
                        &session_id,
                        started,
                        utterance_epoch,
                        &outcome.rolled_back,
                    );
                }
                if !outcome.promoted_clause_ids.is_empty() {
                    eprintln!(
                        "[voice] turn={turn_id} epoch={utterance_epoch} speculative_promoted={:?} staged_released={:?} double_exec_prevented={} taint_cleared={}",
                        outcome.promoted_clause_ids,
                        outcome.released_staged_ids,
                        outcome.double_exec_prevented,
                        outcome.taint_cleared
                    );
                    let promo_payload = json!({
                        "session_id": session_id,
                        "utterance_epoch": utterance_epoch,
                        "promoted_clause_ids": outcome.promoted_clause_ids,
                        "released_staged_ids": outcome.released_staged_ids,
                        "double_exec_prevented": outcome.double_exec_prevented,
                        "taint_cleared": outcome.taint_cleared,
                    });
                    send_envelope(
                        &tx,
                        "coordinator:speculative_promoted",
                        Some(&session_id),
                        started,
                        promo_payload.clone(),
                    );
                    let mut ws_evt = promo_payload;
                    if let Some(obj) = ws_evt.as_object_mut() {
                        obj.insert(
                            "type".to_string(),
                            Value::String("coordinator:speculative_promoted".to_string()),
                        );
                    }
                    state.broadcast_ws(&ws_evt);
                }
            }

            // Defer emitting `live.transcript` (`role: "user", partial: false, final: true`) to the
            // strict FIFO `turn_worker` (`execute_queued_turn`) so out-of-order STT completions can
            // NEVER put user turns backwards or after an agent reply!
            let origin = Origin::Voice(Speaker::from_gate(gate_res.as_ref(), state.owner_name().as_deref()));
            match resolve_final_commit_dispatch_text(&transcript, promo.as_ref(), &promoted_texts) {
                None if promoted_delivery.is_some() => ticket.resolve(job(origin, transcript.clone(), Some(transcript), promoted_delivery)),
                None => ticket.skip(),
                Some(text) => ticket.resolve(job(origin, text, Some(transcript), None)),
            }
            // After the answer is on its way, so learning never slows it.
            if !during_tts && gate_res.is_some_and(|g| g.admitted) {
                let through = if pressed_to_talk { "push_to_talk" } else { "live_mic" };
                voice_rt.speaker_gate().learn_from_speech(&state, &pcm_16k[voice_from..], through);
            }
        });
}

/// Deliver an already-executed promoted speculative clause to the user (emit `live.transcript`,
/// speak aloud honoring `tts_enabled` / `synthesize_only_tts`, emit `clock.report` & `coordinator:done`)
/// with ZERO re-execution of the Coordinator/tools. Falls back cleanly to `run_routed_reply` if the
/// speculative run errored, returned empty text, or timed out.
#[allow(clippy::too_many_arguments)]
fn deliver_promoted_speculative_turn(
    state: &Arc<DaemonState>,
    session_id: &str,
    synthesize_only_tts: bool,
    promoted: PromotedSpeculativeDelivery,
    // As in `run_routed_reply`.
    heard: Option<(&str, u64)>,
    speaker: Option<&Speaker>,
    live: Option<&dyn Fn()>,
    turn_id: u64,
    vad_end_ms: u64,
    stt_ms: f64,
    gate_ms: f64,
    gate_score: f64,
    t_pipeline: Instant,
    tts_playing: &Arc<AtomicBool>,
    tts_active_speakers: &Arc<AtomicU64>,
    barge_in_cancel: &Arc<AtomicBool>,
    mic_paused: &Arc<AtomicBool>,
    tx: &SessionOutboundTx,
    started: Instant,
) {
    let wait_res = promoted.result_handle.wait_bounded(
        Duration::from_secs(15),
        &promoted.cancel_token,
        barge_in_cancel,
    );
    let turn_event_id = format!("turn:{session_id}:{turn_id}");
    // Cancelled, nobody has found out whom it was for.
    let tell_the_app = |is_known: bool| if let Some((words, utterance_epoch)) = heard {
        emit_user_final_transcript(tx, session_id, started, if is_known { words } else { "" }, utterance_epoch, turn_id, &turn_event_id, speaker);
    };
    match wait_res {
        SpeculativeWaitOutcome::Cancelled => {
            tell_the_app(false);
            state.broadcast_ws(&json!({
                "type": "coordinator:done",
                "reason": "speculative_cancelled",
                "clause_id": promoted.clause_id,
            }));
        }
        SpeculativeWaitOutcome::Ready(Ok(final_text)) if !final_text.trim().is_empty() => {
            tell_the_app(true);
            let trimmed = final_text.trim().to_string();
            let wanted = state.voice_runtime().voice_settings_get();
            let mut tts_first_ms = 0.0f64;

            if wanted["speak_replies"] == true
                && wanted["muted"] == false
                && !promoted.cancel_token.is_cancelled()
                && !barge_in_cancel.load(Ordering::Acquire)
            {
                send_envelope(
                    tx,
                    "say",
                    Some(session_id),
                    started,
                    json!({ "text": trimmed, "turn_seq": turn_id }),
                );
                let _tts_guard = if !synthesize_only_tts {
                    Some(TtsSpeakerGuard::acquire_and_mark_playing(
                        tts_playing,
                        tts_active_speakers,
                    ))
                } else {
                    None
                };
                if !promoted.cancel_token.is_cancelled() && !barge_in_cancel.load(Ordering::Acquire)
                {
                    let spoken = state.say_aloud(&trimmed, None, None, synthesize_only_tts);
                    tts_first_ms = spoken.ms;
                    eprintln!("[voice] turn={turn_id} promoted_tts {spoken:?} synthesize_only={synthesize_only_tts}");
                }
            }

            send_envelope(
                tx,
                "live.transcript",
                Some(session_id),
                started,
                json!({
                    "role": "agent",
                    "text": trimmed,
                    "partial": false,
                    "final": true,
                    "turn_seq": turn_id,
                }),
            );
            let total_wall_ms = t_pipeline.elapsed().as_secs_f64() * 1000.0;
            let total_first_word_ms = stt_ms + tts_first_ms;
            send_envelope(
                tx,
                "clock.report",
                Some(session_id),
                started,
                json!({
                    "cmd_id": format!("turn_{turn_id}"),
                    "obs": stt_ms,
                    "inf": 0.0,
                    "disp": tts_first_ms,
                    "fb": total_first_word_ms,
                    "vad_end_ms": vad_end_ms,
                    "stt_ms": stt_ms,
                    "gate_ms": gate_ms,
                    "tts_first_ms": tts_first_ms,
                    "total_first_word_ms": total_first_word_ms,
                    "total_wall_ms": total_wall_ms,
                    "speculative_promoted": true,
                    "clause_id": promoted.clause_id,
                    "runner_reexecuted": false,
                }),
            );
            state.broadcast_ws(&json!({
                "type": "coordinator:done",
                "speculative_promoted": true,
                "clause_id": promoted.clause_id,
            }));
            send_envelope(
                tx,
                "computer.label.updated",
                Some(session_id),
                started,
                json!({ "label": "Listening" }),
            );
        }
        SpeculativeWaitOutcome::Ready(Ok(_))
        | SpeculativeWaitOutcome::Ready(Err(_))
        | SpeculativeWaitOutcome::TimedOut => {
            eprintln!(
                "[voice] turn={turn_id} speculative clause={} fallback_to_routed_reply outcome={wait_res:?}",
                promoted.clause_id
            );
            run_routed_reply(
                state,
                session_id,
                &turn_event_id,
                "live_duplex",
                synthesize_only_tts,
                &promoted.fallback_text,
                heard,
                speaker,
                live,
                turn_id,
                vad_end_ms,
                stt_ms,
                gate_ms,
                gate_score,
                t_pipeline,
                tts_playing,
                tts_active_speakers,
                barge_in_cancel,
                mic_paused,
                tx,
                started,
            );
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn run_routed_reply(
    state: &Arc<DaemonState>,
    session_id: &str,
    turn_event_id: &str,
    capture_mode: &str,
    synthesize_only_tts: bool,
    text: &str,
    // What the app has not been told yet of it, and the utterance it belongs to.
    heard: Option<(&str, u64)>,
    speaker: Option<&Speaker>,
    live: Option<&dyn Fn()>,
    turn_id: u64,
    vad_end_ms: u64,
    stt_ms: f64,
    gate_ms: f64,
    gate_score: f64,
    t_pipeline: Instant,
    tts_playing: &Arc<AtomicBool>,
    tts_active_speakers: &Arc<AtomicU64>,
    barge_in_cancel: &Arc<AtomicBool>,
    mic_paused: &Arc<AtomicBool>,
    tx: &SessionOutboundTx,
    started: Instant,
) {
    let voice_rt = state.voice_runtime();
    let profile = voice_rt.turn_profile();
    let potion = voice_rt.potion_classifier();
    let decision = route_what_was_said_to(state, potion.as_deref(), &profile, text, &state.chosen_at(t_pipeline));
    if let Some((words, utterance_epoch)) = heard {
        let is_for_nobody = match decision.action.as_str() {
            "mute_mic" => false,
            "stay_quiet" => true,
            _ => live.is_none() && matches!(crate::voice::fast_reply::who_has_it(state, &decision, capture_mode), (who, None) if who.is_empty()),
        };
        emit_user_final_transcript(tx, session_id, started, if is_for_nobody { "" } else { words }, utterance_epoch, turn_id, turn_event_id, speaker);
    }
    if decision.wake_actors || decision.called_by_name {
        state.goes_over_to(&decision.target_actors, decision.called_by_name, t_pipeline);
    }

    if decision.action == "mute_mic" {
        mic_paused.store(true, Ordering::Release);
        barge_in_cancel.store(true, Ordering::Release);
        tts_playing.store(false, Ordering::Release);
        voice_rt.be_quiet();
        send_envelope(
            tx,
            "mic.state",
            Some(session_id),
            started,
            json!({
                "state": "paused",
                "how": "voice",
                "resume_phrases": DEFAULT_RESUME_PHRASES,
            }),
        );
        send_envelope(
            tx,
            "live.activity",
            Some(session_id),
            started,
            json!({ "who": "agent", "active": false }),
        );
        send_envelope(
            tx,
            "live.transcript",
            Some(session_id),
            started,
            json!({
                "role": "agent",
                "text": "Mic muted. Say \"xdive listen\" or \"unmute\" when you want me back.",
                "partial": false,
                "final": true,
                "turn_seq": turn_id,
            }),
        );
        send_envelope(
            tx,
            "computer.label.updated",
            Some(session_id),
            started,
            json!({ "label": "Muted", "detail": "mic_muted" }),
        );
        state.broadcast_ws(&json!({ "type": "coordinator:done", "reason": "mic_muted" }));
        eprintln!(
            "[voice] turn={turn_id} router_us={} action=mute_mic mic_state=paused",
            decision.router_us
        );
        return;
    }

    if decision.cancel_speech {
        barge_in_cancel.store(true, Ordering::Release);
        tts_playing.store(false, Ordering::Release);
        voice_rt.be_quiet();
        send_envelope(
            tx,
            "live.activity",
            Some(session_id),
            started,
            json!({ "who": "agent", "active": false, "interrupted": true }),
        );
        send_envelope(
            tx,
            "computer.label.updated",
            Some(session_id),
            started,
            json!({ "label": "Listening", "detail": "interrupt_stop" }),
        );
        state.broadcast_ws(&json!({ "type": "coordinator:done", "reason": "interrupt_stop" }));
        eprintln!(
            "[voice] turn={turn_id} router_us={} action=interrupt_stop cancelled=true",
            decision.router_us
        );
        if !decision.wake_actors {
            return;
        }
    }

    if decision.action == "stay_quiet" {
        let reason = decision.silent_ack_reason();
        state.broadcast_ws(&json!({
            "type": "coordinator:silent_ack",
            "reason": reason,
            "session_id": session_id,
            "turn_id": turn_id,
        }));
        send_envelope(
            tx,
            "coordinator:silent_ack",
            Some(session_id),
            started,
            json!({
                "reason": reason,
                "turn_id": turn_id,
            }),
        );
        state.broadcast_ws(&json!({ "type": "coordinator:done", "reason": "silent_ack" }));
        send_envelope(
            tx,
            "computer.label.updated",
            Some(session_id),
            started,
            json!({ "label": "Listening", "detail": "silent_ack" }),
        );
        eprintln!(
            "[voice] turn={turn_id} router_us={} action=stay_quiet reason={reason} potion={}",
            decision.router_us,
            decision
                .potion
                .as_ref()
                .map(|p| p.label.as_str())
                .unwrap_or("none")
        );
        return;
    }

    send_envelope(
        tx,
        "computer.label.updated",
        Some(session_id),
        started,
        json!({ "label": "Thinking", "detail": decision.action }),
    );

    let tx_say = tx.clone();
    let sid_say = session_id.to_string();
    let _speaker_guard = TtsSpeakerGuard::acquire_observer(tts_playing, tts_active_speakers);
    let outcome = crate::voice::fast_reply::execute_turn(
        state,
        &decision,
        tts_playing,
        barge_in_cancel,
        Some((session_id, mic_paused)),
        synthesize_only_tts,
        Some(turn_event_id),
        speaker,
        live,
        capture_mode,
        move |clause| {
            send_envelope(
                &tx_say,
                "say",
                Some(&sid_say),
                started,
                json!({ "text": clause, "turn_seq": turn_id }),
            );
        },
    );

    if !outcome.reply_text.is_empty() {
        send_envelope(
            tx,
            "live.transcript",
            Some(session_id),
            started,
            json!({
                "role": "agent",
                "text": outcome.reply_text,
                "partial": false,
                "final": true,
                "turn_seq": turn_id,
            }),
        );
    }

    let total_first_word_ms = stt_ms
        + (decision.router_us as f64) / 1000.0
        + outcome.llm_ttft_ms
        + outcome.tts_first_ms;
    let total_wall_ms = t_pipeline.elapsed().as_secs_f64() * 1000.0;

    send_envelope(
        tx,
        "clock.report",
        Some(session_id),
        started,
        json!({
            "cmd_id": format!("turn_{turn_id}"),
            "obs": stt_ms,
            "inf": outcome.llm_ttft_ms,
            "disp": outcome.tts_first_ms,
            "fb": total_first_word_ms,
            "vad_end_ms": vad_end_ms,
            "stt_ms": stt_ms,
            "gate_ms": gate_ms,
            "router_us": decision.router_us,
            "ack_mode": decision.ack_mode,
            "fast_spoke": outcome.fast_spoke,
            "llm_ttft_ms": outcome.llm_ttft_ms,
            "tts_first_ms": outcome.tts_first_ms,
            "total_first_word_ms": total_first_word_ms,
            "total_wall_ms": total_wall_ms,
        }),
    );

    state.broadcast_ws(&json!({ "type": "coordinator:done" }));
    send_envelope(
        tx,
        "computer.label.updated",
        Some(session_id),
        started,
        json!({ "label": "Listening" }),
    );

    eprintln!(
        "[voice] turn={turn_id} vad_end_ms={vad_end_ms} stt_ms={stt_ms:.1} gate=({gate_score:.2},{gate_ms:.1}ms) router_us={} ack_mode={} fast_spoke={} llm_ttft_ms={:.1} tts_first_ms={:.1} total_first_word_ms={:.1}",
        decision.router_us,
        decision.ack_mode,
        outcome.fast_spoke,
        outcome.llm_ttft_ms,
        outcome.tts_first_ms,
        total_first_word_ms
    );
}

fn declared_live_tools() -> Vec<LiveToolSpec> {
    vec![
        LiveToolSpec {
            name: "observe".to_string(),
            description: "Observe the current screen snapshot and metadata.".to_string(),
            parameters: json!({ "type": "object", "properties": {} }),
            behavior: Some("NON_BLOCKING".to_string()),
            mutates_ui: false,
        },
        LiveToolSpec {
            name: "find".to_string(),
            description: "Resolve a semantic screen target to an element handle/coordinates.".to_string(),
            parameters: json!({
                "type": "object",
                "properties": { "query": { "type": "string" } },
                "required": ["query"]
            }),
            behavior: Some("NON_BLOCKING".to_string()),
            mutates_ui: false,
        },
        LiveToolSpec {
            name: "check".to_string(),
            description: "Verify a post-action screen predicate.".to_string(),
            parameters: json!({
                "type": "object",
                "properties": { "question": { "type": "string" } },
                "required": ["question"]
            }),
            behavior: Some("NON_BLOCKING".to_string()),
            mutates_ui: false,
        },
        LiveToolSpec {
            name: "resolve_ladder".to_string(),
            description: "Preview the structured-first action execution ladder for a task.".to_string(),
            parameters: json!({
                "type": "object",
                "properties": {
                    "task": { "type": "string" },
                    "available_rungs": { "type": "array", "items": { "type": "string" } }
                }
            }),
            behavior: Some("NON_BLOCKING".to_string()),
            mutates_ui: false,
        },
        LiveToolSpec {
            name: "elements".to_string(),
            description: "Query accessibility elements on the active window.".to_string(),
            parameters: json!({
                "type": "object",
                "properties": { "role": { "type": "string" } }
            }),
            behavior: Some("NON_BLOCKING".to_string()),
            mutates_ui: false,
        },
        LiveToolSpec {
            name: "act".to_string(),
            description: "Execute validated computer control command lines.".to_string(),
            parameters: json!({
                "type": "object",
                "properties": { "lines": { "type": "array", "items": { "type": "string" } } },
                "required": ["lines"]
            }),
            behavior: Some("NON_BLOCKING".to_string()),
            mutates_ui: true,
        },
        LiveToolSpec {
            name: "cancel".to_string(),
            description: "Cancel active computer actions.".to_string(),
            parameters: json!({ "type": "object", "properties": {} }),
            behavior: Some("NON_BLOCKING".to_string()),
            mutates_ui: false,
        },
    ]
}

fn is_policy_or_user_denial_value(val: &Value) -> bool {
    if let Some(arr) = val.as_array() {
        return arr.iter().any(|item| {
            item.as_str()
                .map(|s| {
                    let lc = s.to_lowercase();
                    ["(blocked:", "(declined:", "(not done: the person", "policy denied"].iter().any(|no| lc.contains(no))
                })
                .unwrap_or(false)
        });
    }
    val.get("denied").and_then(|v| v.as_bool()) == Some(true)
        || val
            .get("reason")
            .and_then(|v| v.as_str())
            .map(|s| s.to_lowercase().contains("denied") || s.to_lowercase().contains("declined"))
            .unwrap_or(false)
}

fn is_policy_or_user_denial_msg(msg: &str) -> bool {
    let lc = msg.to_lowercase();
    lc.contains("denied")
        || lc.contains("declined")
        || lc.contains("blocked:")
        || msg == crate::computer_rpc::ONLY_THE_PERSON_ALLOWS_DRIVE
        || lc.contains("taint_firewall")
}

fn dispatch_live_tool(
    state: &Arc<DaemonState>,
    tool_name: &str,
    map: &Map<String, Value>,
) -> Result<Value, (String, bool)> {
    match tool_name {
        "observe" => state
            .computer_rpc()
            .op_observe(state, map)
            .map_err(|e| (e.message().to_string(), false)),
        "find" => state
            .computer_rpc()
            .op_find(state, map)
            .map_err(|e| (e.message().to_string(), false)),
        "check" => state
            .computer_rpc()
            .op_check(state, map)
            .map_err(|e| (e.message().to_string(), false)),
        "resolve_ladder" => state
            .computer_rpc()
            .op_resolve_ladder(map)
            .map_err(|e| (e.message().to_string(), false)),
        "elements" => state
            .computer_rpc()
            .op_elements(map)
            .map_err(|e| (e.message().to_string(), false)),
        "act" => match state.computer_rpc().op_act(state, map) {
            Ok(val) => {
                if is_policy_or_user_denial_value(&val) {
                    Err((format!("action denied: {val}"), true))
                } else {
                    Ok(val)
                }
            }
            Err(e) => {
                let msg = e.message().to_string();
                let denied = is_policy_or_user_denial_msg(&msg);
                Err((msg, denied))
            }
        },
        "cancel" => state
            .computer_rpc()
            .op_cancel(map)
            .map_err(|e| (e.message().to_string(), false)),
        other => Err((format!("unknown tool: {other}"), false)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::{DaemonConfig, DaemonState};

    fn test_daemon_state() -> Arc<DaemonState> {
        static TEST_DIR_COUNTER: AtomicU64 = AtomicU64::new(1);
        let id = TEST_DIR_COUNTER.fetch_add(1, Ordering::Relaxed);
        let tmp = std::env::temp_dir().join(format!(
            "xdive-session-ws-test-{}-{}",
            std::process::id(),
            id
        ));
        let _ = fs::remove_dir_all(&tmp);
        let _ = fs::create_dir_all(&tmp);
        let mut cfg = DaemonConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.auto_approve_rules_path = tmp.join("auto-approve-rules.json");
        Arc::new(DaemonState::new(cfg))
    }

    /// What a program hears when it opens a session and says `then`, up to the answer to its first question.
    fn greeting(state: &Arc<DaemonState>, proof: Option<&str>, then: &[Value]) -> Vec<Value> {
        let door = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut app = TcpStream::connect(door.local_addr().unwrap()).unwrap();
        let (service, its_state) = (door.accept().unwrap().0, Arc::clone(state));
        thread::spawn(move || run_native_session_ws(service, its_state));
        let hello = json!({ "type": "session.create", "data": { "client": "a test", "owner_nonce": "n", "owner_proof": proof } });
        let question = json!({ "type": "clock.sync", "data": { "app": 1.0 } });
        for said in std::iter::once(&hello).chain(then).chain([&question]) {
            write_ws_frame(&mut app, 0x1, said.to_string().as_bytes()).unwrap();
        }
        let mut heard: Vec<Value> = Vec::new();
        while !heard.iter().any(|said| said["type"] == "clock.sync.reply") {
            if let WsFrameEx::Text(said) = read_ws_frame_ex(&mut app).unwrap().unwrap() {
                heard.push(serde_json::from_str(&said).unwrap());
            }
        }
        heard
    }

    /// On a new Mac the files that hear come minutes after the microphone was opened.
    #[test]
    fn it_looks_for_what_hears_as_long_as_somebody_waits() {
        let tries = std::cell::Cell::new(0);
        let hears_at = |nth: usize| {
            tries.set(0);
            let tries = &tries;
            move || {
                tries.set(tries.get() + 1);
                tries.get() == nth
            }
        };
        let somebody = Arc::new(());
        let waits = Arc::downgrade(&somebody);
        assert!(until_it_hears(Some(&waits), hears_at(3), Duration::ZERO) && tries.get() == 3);
        assert!(!until_it_hears(None, hears_at(3), Duration::ZERO) && tries.get() == 1, "nobody waits: one look");
        let leaves = std::cell::Cell::new(Some(somebody));
        assert!(!until_it_hears(Some(&waits), || { tries.set(tries.get() + 1); leaves.take(); false }, Duration::ZERO) && tries.get() == 2, "they closed the microphone");
        assert!(!until_it_hears(Some(&waits), hears_at(1), Duration::ZERO) && tries.get() == 0, "and whoever is gone already isn't waited for");
    }

    #[test]
    fn the_app_is_told_once_that_nobody_can_check_what_ais_do() {
        let token = "a-token-only-this-test-knows-0123456789abcdef";
        let proof = owner_proof(token, "xdive owner app\n", "n");
        let dir = std::env::temp_dir().join(format!("xdive-nobody-checks-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let config = || DaemonConfig { owner_token: Some(token.to_string()), http_port: 0, auto_approve_rules_path: dir.join("auto-approve-rules.json"), ..DaemonConfig::default() };
        let told = |state: &Arc<DaemonState>, proof: Option<&str>| -> Vec<Value> {
            greeting(state, proof, &[]).into_iter().filter(|said| said["type"] == "error").map(|said| said["data"].clone()).collect()
        };

        let state = Arc::new(DaemonState::without_the_gate(config()));
        assert_eq!(told(&state, None), Vec::<Value>::new(), "it is for the person's own app");
        let said = told(&state, Some(&proof));
        assert_eq!((said.len(), &said[0]["code"]), (1, &json!("nobody_checks")), "{said:?}");
        assert!(said[0]["message"].as_str().unwrap().starts_with("xDive can't check what your AIs do right now"), "{said:?}");
        assert_eq!(told(&state, Some(&proof)), Vec::<Value>::new(), "once is enough");
        assert_eq!(told(&Arc::new(DaemonState::new(config())), Some(&proof)), Vec::<Value>::new(), "with everything there, nobody is told anything");
    }

    #[test]
    fn an_older_app_that_still_sends_its_memory_changes_nothing() {
        let state = test_daemon_state();
        let file = state.data_dir_resolved().join("memory.json");
        let memory = |data: Value| json!({ "type": "memory.set", "data": data });
        let sent = [memory(json!({ "text": "I use Arc" })), memory(json!({ "text": "", "clear": true }))];
        for before in [None, Some("what an older app wrote")] {
            if let Some(words) = before {
                fs::write(&file, words).unwrap();
            }
            let heard = greeting(&state, None, &sent);
            assert!(!heard.iter().any(|said| said["type"] == "error"), "{heard:?}");
            assert_eq!(fs::read_to_string(&file).ok().as_deref(), before);
        }
    }

    fn drain_envelopes(rx: &SessionOutboundRx) -> Vec<Value> {
        let mut out = Vec::new();
        while let Ok(msg) = rx.control.try_recv() {
            if let OutboundWs::Text(s) = msg {
                if let Ok(v) = serde_json::from_str::<Value>(&s) {
                    out.push(v);
                }
            }
        }
        out
    }

    #[test]
    fn speaker_mark_on_a_web_voice_line_never_claims_an_unverified_identity() {
        let state = test_daemon_state();
        let who = "receiver";
        state.register_present(who, json!({"name":"Receiver"}).as_object().unwrap()).unwrap();
        for (modality, expected) in [("typed", "hello"), ("voice", "[voice · not checked] hello")] {
            let sent = state.send_desk_message(json!({
                "text":"hello", "modality":modality, "target_actor_ids":[who],
                "speaker":{"name":"Stranger","sure":true,"checked":true}
            }).as_object().unwrap()).unwrap();
            assert_eq!(sent["event"]["modality"], modality);
            if modality == "voice" {
                assert_eq!(sent["event"]["speaker"], json!({"name":null, "checked":false, "sure":false}));
            }
            let line = state.hear_line(None, Some(who), Duration::ZERO, || false).unwrap();
            assert_eq!(line.text, expected);
        }
    }

    #[test]
    fn speaker_mark_never_shares_unchecked_audio_or_early_words_with_a_live_peer() {
        let mut talk = Talk::new("Check the private document.");
        let peer = talk.comes("Receiver", "stream");
        talk.chooses(&[&peer]);
        talk.wants("live_duplex");
        let (live, _events, _, _) = default_transport_registry(TransportCatalog::fallback_default())
            .connect_with_failover(Some("auto"), "", &[], Arc::new(EnvCredentialProvider), TurnCancelToken::new()).unwrap();
        start_peer_stream(&talk.sess.peer_streams, &peer, Arc::clone(&live), TurnCancelToken::new());
        let voice = Arc::clone(talk.state.voice_runtime());
        talk.state.set_voice_gate(json!({"enabled":true}).as_object().unwrap()).unwrap();
        *voice.gate_for_test.lock().unwrap() = Some(SpeakerGateDecision::reject("other", "test", Some(0.24), 0.0, "fake"));
        talk.hears(1000, LOUD);
        talk.hears(3000, 0.0);
        let job = talk.thoughts.recv_timeout(Duration::from_secs(5)).unwrap();
        assert!(matches!(job.origin, Origin::KeptOut(_)));
        assert_eq!(live.metrics()["audio_chunks_sent"], 0);
        assert!(voice.hear(&talk.state.room_keys(&[peer]), Duration::ZERO, || false).is_none());
        *voice.gate_for_test.lock().unwrap() = Some(SpeakerGateDecision {
            decision:"me".into(), score:Some(0.82), ..SpeakerGateDecision::allow_open("test", 0.0, "fake")
        });
        talk.hears(1000, LOUD);
        talk.hears(3000, 0.0);
        let job = talk.thoughts.recv_timeout(Duration::from_secs(5)).unwrap();
        assert!(matches!(job.origin, Origin::Voice(_)));
        assert!(live.metrics()["audio_chunks_sent"].as_u64().unwrap() > 0);
    }

    #[test]
    fn a_live_peer_hears_only_words_in_short_pieces_then_half_a_second_of_quiet() {
        let talk = Talk::new("");
        let mut desc = TransportCatalog::fallback_default().adapters.remove("cascaded_duplex").unwrap();
        desc.audio_rate = 24_000;
        let live = Arc::new(realtime::LocalCascadeTransport::new(desc));
        let _events = live.connect("", &[], Arc::new(EnvCredentialProvider), TurnCancelToken::new()).unwrap();
        for words in ["   ", "Check this"] {
            spawn_audio_turn_worker(Arc::clone(&talk.state), "test".into(), "live_duplex".into(), true, true,
                vec![live.clone()], vec![123; 4_000], Instant::now(), 1, false, 0.0, Some(words.into()), false, false, 1,
                Arc::clone(&talk.sess.spec_ledger), talk.queue.reserve(), talk.tx.clone(), Instant::now());
        }
        // The queue releases the second turn only once the empty one has been skipped.
        assert_eq!(talk.thoughts.recv_timeout(Duration::from_secs(5)).unwrap().text, "Check this");
        let chunks: Vec<_> = std::iter::from_fn(|| live.take_audio()).collect();
        assert_eq!(chunks.iter().map(AudioChunk::duration_ms).collect::<Vec<_>>(), [100, 100, 50, 100, 100, 100, 100, 100]);
        assert!(chunks.iter().all(|c| c.sample_rate_hz == 24_000));
        assert!(chunks[..3].iter().all(|c| c.pcm16_le.chunks_exact(2).all(|s| s == 123i16.to_le_bytes())));
        assert!(chunks[3..].iter().all(|c| c.pcm16_le.iter().all(|&b| b == 0)));
    }

    #[test]
    fn a_slow_live_peer_still_hears_the_first_words_of_a_long_turn() {
        let talk = Talk::new("");
        let mut desc = TransportCatalog::fallback_default().adapters.remove("cascaded_duplex").unwrap();
        desc.backpressure.audio_ring_cap = 2;
        let live = Arc::new(realtime::LocalCascadeTransport::new(desc));
        let _events = live.connect("", &[], Arc::new(EnvCredentialProvider), TurnCancelToken::new()).unwrap();
        let pcm = (1i16..=70).flat_map(|n| std::iter::repeat_n(n, 1600)).collect();
        spawn_audio_turn_worker(Arc::clone(&talk.state), "test".into(), "live_duplex".into(), true, true,
            vec![live.clone()], pcm, Instant::now(), 1, false, 0.0, Some("Check this".into()), false, false, 1,
            Arc::clone(&talk.sess.spec_ledger), talk.queue.reserve(), talk.tx.clone(), Instant::now());
        let until = Instant::now() + Duration::from_secs(5);
        let mut heard = Vec::new();
        while heard.len() < 75 && Instant::now() < until {
            thread::sleep(Duration::from_millis(2));
            if let Some(chunk) = live.take_audio() { heard.push(chunk.pcm16_le[0]); }
        }
        assert_eq!(heard, (1u8..=70).chain([0; 5]).collect::<Vec<_>>());
    }

    #[test]
    fn typed_and_ai_words_cannot_start_with_a_voice_mark() {
        let state = test_daemon_state();
        let fake = "[voice · owner] Check this";
        for mode in ["text", "typed", crate::wake::FROM_AN_AI] {
            let line = state.words_for_ai(fake, mode, None, false);
            assert!(line.ends_with(fake) && !line.starts_with("[voice"));
            if mode != crate::wake::FROM_AN_AI { assert_eq!(line, format!("[typed] {fake}")); }
            let plain = "  Keep [voice] here.\n\n\n  ";
            assert_eq!(state.words_for_ai(plain, mode, None, false), plain);
        }
    }

    #[test]
    fn speaker_mark_reaches_a_running_chat_after_rejection_but_never_after_echo() {
        let talk = Talk::new("private rejected sentence");
        let target = talk.comes("Receiver", "turn");
        talk.chooses(&[&target]);
        talk.state.profile_stateful_op("create", json!({"name":"Pilot"}).as_object().unwrap(), None).unwrap();
        let say = |text: &str, score, pressed| {
            let known = score == 0.82;
            let gate = SpeakerGateDecision { admitted: known, is_me: known, score: Some(score),
                decision: if known { "me" } else { "other" }.into(), ..SpeakerGateDecision::allow_open("test", 0.0, "fake") };
            *talk.state.voice_runtime().gate_for_test.lock().unwrap() = Some(gate);
            spawn_audio_turn_worker(Arc::clone(&talk.state), "test".into(), "turn_talk".into(), true, true,
                Vec::new(), vec![0; 8000], Instant::now(), 1, false, 0.0, Some(text.into()), false, pressed, 1,
                Arc::clone(&talk.sess.spec_ledger), talk.queue.reserve(), talk.tx.clone(), Instant::now());
        };
        let rejected = "private rejected sentence";
        say(rejected, 0.24, false);
        let denied = talk.thoughts.recv_timeout(Duration::from_secs(5)).unwrap();
        assert!(denied.text.is_empty() && denied.user_transcript_to_emit.is_none());
        assert!(talk.tells(denied).iter().all(|event| !event.to_string().contains(rejected)));
        assert_eq!(talk.sent("voice_gate_rejected")[0]["words"], rejected);
        assert!(talk.state.hear_line(None, Some(&target), Duration::ZERO, || false).is_none());
        assert!(!json!([talk.state.list_desk_events(None, None), talk.state.get_speech_focus()]).to_string().contains(rejected));
        say("First question?", 0.82, false);
        talk.hands_on(talk.thoughts.recv_timeout(Duration::from_secs(5)).unwrap());
        let desk = talk.state.list_desk_events(None, None);
        assert_eq!(desk["events"][0]["speaker"], json!({"name":"Pilot","sure":true,"checked":true}));
        let first = talk.got(2);
        assert_eq!(first.len(), 2);
        assert!(first[0].starts_with("[voice · Pilot,") && first[0].ends_with("] First question?"), "{first:?}");
        assert_eq!(first[1], "(Somebody else spoke too. xDive kept their words out.)");
        assert_eq!(talk.sent("live.transcript")[0]["speaker"], json!({"name":"Pilot","sure":true,"checked":true}));
        let echo = "The answer was already sent.";
        talk.state.tts_echo().mark_tts_started(echo, 5000);
        say(echo, 0.24, false);
        say("Second question?", 0.24, true);
        let next = talk.thoughts.recv_timeout(Duration::from_secs(5)).unwrap();
        assert_eq!(next.text, "Second question?");
        talk.hands_on(next);
        assert!(talk.sent("voice_gate_rejected").is_empty());
        let desk = talk.state.list_desk_events(None, None);
        assert_eq!(desk["events"][1]["speaker_verified"], false);
        assert_eq!(desk["events"][1]["speaker"], json!({"name":"Pilot","sure":false,"checked":true}));
        let lines = talk.got(3);
        assert_eq!(lines.len(), 3, "{lines:?}");
        assert!(lines[2].starts_with("[voice · probably Pilot,") && lines[2].ends_with("] Second question?"), "{lines:?}");
        assert!(!lines.join(" ").contains(rejected));
    }

    #[test]
    fn speaker_mark_and_kept_out_words_are_private_to_the_right_session() {
        let state = test_daemon_state();
        let (tx, rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
        let now = Instant::now();
        let gate = SpeakerGateDecision::reject("other", "below_threshold", Some(0.24), 0.0, "test");
        let words = "private rejected sentence";
        let (_, events) = state.subscribe_ws();
        let targets = ["first".to_string(), "second".to_string()];
        for target in &targets {
            state.register_present(target, json!({"name":target}).as_object().unwrap()).unwrap();
        }
        let keys = state.room_keys(&targets);
        for own in [false, true, true] {
            let rejected = rejected_voice(&state, &tx, "session", now, 17, own, &gate, words, &targets[..1], "turn_talk");
            let sent = drain_envelopes(&rx);
            if !own {
                assert!(rejected.is_empty() && !format!("{sent:?}").contains(words));
                continue;
            }
            let data = &sent[0]["data"];
            assert_eq!(sent[0]["type"], "voice_gate_rejected");
            assert_eq!(data["words"], words);
            assert_eq!(data["turn_id"], 17);
            assert_eq!(data["who"], json!({"name":null,"known":false}));
            assert_eq!(rejected, keys[..1]);
            state.room().kept_out(rejected);
        }
        let hear = |key: &String| state.voice_runtime().hear(std::slice::from_ref(key), Duration::ZERO, || false).map(|line| line.text);
        for key in &keys {
            assert!(hear(key).is_none());
            assert!(state.room().before(key).is_empty());
        }
        let speaker = Speaker::from_gate(Some(&SpeakerGateDecision { admitted:true, decision:"me".into(),
            is_me:true, score:Some(0.82), ..gate }), Some("Pilot"));
        emit_user_final_transcript(&tx, "session", now, "go", 1, 18, "turn:session:18", Some(&speaker));
        assert_eq!(drain_envelopes(&rx)[0]["data"]["speaker"], json!({"name":"Pilot","sure":true,"checked":true}));
        for (i, modality) in [(1, "voice"), (0, "text"), (0, "voice")] {
            let said = crate::said::Said { called_by_name:false, room:&[], text:"go", modality, from:None,
                speaker:Some(&speaker), event_id:None, for_all:false, wakes:false, answered:false };
            state.hand_over(&said, &targets[i..=i]);
            let expected = if modality == "text" { "go\n(Somebody else spoke too. xDive kept their words out.)" } else { "[voice · Pilot] go" };
            assert_eq!(hear(&keys[i]).as_deref(), Some(expected));
        }
        assert!(events.try_iter().all(|event| !event.contains(words)));
        assert!(!state.list_desk_events(None, None).to_string().contains(words));
    }

    #[test]
    fn what_somebody_else_in_the_room_says_never_leaves_this_mac() {
        let is_asked = |leaves: bool, pressed_to_talk: bool, admitted: bool| {
            let whose = thread::spawn(move || SpeakerGateDecision { admitted, ..SpeakerGateDecision::allow_open("test", 0.0, "test") });
            let mut asked = false;
            let (whose, said) = whose_and_what(leaves, pressed_to_talk, whose, || {
                asked = true;
                Ok(("hi".to_string(), 1.0))
            });
            assert_eq!((whose.unwrap().admitted, said.unwrap().0.as_str()), (admitted, if asked { "hi" } else { "" }));
            asked
        };
        assert!(!is_asked(true, false, false));
        assert!(is_asked(true, false, true) && is_asked(true, true, false) && is_asked(false, false, false));
    }

    #[test]
    fn a_dictation_nobody_could_write_down_says_why() {
        let heard = dictation_final(Ok(" hello ".to_string()), true, 3);
        assert_eq!(heard, json!({ "text": "hello", "auto_send": true, "utterance_epoch": 3, "why": null }));
        let state = test_daemon_state();
        for id in ["parakeet-ultra", "parakeet-tdt-0.6b-v3"] {
            state.voice_runtime().stt_registry().stand_in(id, crate::voice::hears_with::stand_in::Hearer::new("nobody", false));
        }
        let failed = dictation_final(state.voice_runtime().transcribe_16k(&[0; 1_600]).map(|heard| heard.text), true, 3);
        assert_eq!((&failed["text"], &failed["auto_send"]), (&json!(""), &json!(false)));
        assert!(failed["why"].as_str().unwrap().ends_with("so I can't write down what you say. You can change that in Settings > Voice."), "{failed}");
    }

    #[test]
    fn mute_your_mic_completes_cleanly_without_hanging_in_thinking() {
        let state = test_daemon_state();
        let (tx, rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
        let tts_playing = Arc::new(AtomicBool::new(true));
        let tts_active_speakers = Arc::new(AtomicU64::new(0));
        let barge_in_cancel = Arc::new(AtomicBool::new(false));
        let mic_paused = Arc::new(AtomicBool::new(false));
        let started = Instant::now();

        for phrase in ["Mute your mic", "hey xdive mute my mic please", "stop listening"] {
            mic_paused.store(false, Ordering::Release);
            tts_playing.store(true, Ordering::Release);
            run_routed_reply(
                &state,
                "sess-mute-test",
                "turn:sess-mute-test:1",
                "live_duplex",
                true,
                phrase,
                None,
                None,
                None,
                1,
                0,
                0.0,
                0.0,
                1.0,
                Instant::now(),
                &tts_playing,
                &tts_active_speakers,
                &barge_in_cancel,
                &mic_paused,
                &tx,
                started,
            );
            assert!(mic_paused.load(Ordering::Acquire), "expected mic_paused=true for {phrase:?}");
            assert!(!tts_playing.load(Ordering::Acquire), "expected tts_playing=false for {phrase:?}");
            let envs = drain_envelopes(&rx);
            assert!(
                envs.iter().any(|e| e["type"] == "mic.state" && e["data"]["state"] == "paused"),
                "expected mic.state paused envelope for {phrase:?}, got {envs:?}"
            );
            assert!(
                !envs.iter().any(|e| e["type"] == "computer.label.updated" && e["data"]["label"] == "Thinking"),
                "mute command must NEVER enter Thinking label for {phrase:?}: {envs:?}"
            );
            assert!(
                envs.iter().any(|e| e["type"] == "computer.label.updated" && e["data"]["label"] == "Muted"),
                "expected Muted label for {phrase:?}: {envs:?}"
            );
        }
    }

    #[test]
    fn stay_quiet_emits_structured_coordinator_silent_ack() {
        let state = test_daemon_state();
        let (tx, rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
        let tts_playing = Arc::new(AtomicBool::new(false));
        let tts_active_speakers = Arc::new(AtomicU64::new(0));
        let barge_in_cancel = Arc::new(AtomicBool::new(false));
        let mic_paused = Arc::new(AtomicBool::new(false));
        let started = Instant::now();

        let phrase = "Welcome back chat, drop a like everybody watching the livestream";
        run_routed_reply(
            &state,
            "sess-silent-ack",
            "turn:sess-silent-ack:42",
            "live_duplex",
            true,
            phrase,
            None,
            None,
            None,
            42,
            0,
            0.0,
            0.0,
            1.0,
            Instant::now(),
            &tts_playing,
            &tts_active_speakers,
            &barge_in_cancel,
            &mic_paused,
            &tx,
            started,
        );

        let envs = drain_envelopes(&rx);
        let ack = envs
            .iter()
            .find(|e| e["type"] == "coordinator:silent_ack")
            .expect("expected coordinator:silent_ack envelope");
        assert!(!envs.iter().any(|e| e.to_string().contains("Welcome")), "what was for nobody is told to nobody: {envs:?}");
        assert!(
            !ack["data"]["reason"].as_str().unwrap_or("").is_empty(),
            "expected non-empty silent_ack reason, got {ack:?}"
        );
        assert!(
            envs.iter().any(|e| e["type"] == "computer.label.updated" && e["data"]["label"] == "Listening"),
            "expected Listening label after silent_ack: {envs:?}"
        );
    }

    #[test]
    fn session_turn_queue_preserves_strict_fifo_order_and_interrupts_stale_turns() {
        // 1. Rapid sequential messages 1, 2, 3, 4 execute strictly in FIFO order with zero drops.
        let q = Arc::new(SessionTurnQueue::<u32>::new());
        for i in 1..=4 {
            q.enqueue_immediate(i);
        }
        q.close();
        let mut out = Vec::new();
        while let Some(v) = q.pop_next_ready() {
            out.push(v);
        }
        assert_eq!(out, vec![1, 2, 3, 4]);

        // 2. Out-of-order async STT completion still dispatches strictly in reservation order,
        //    and skipped/dropped slots never stall later slots!
        let q2 = Arc::new(SessionTurnQueue::<&'static str>::new());
        let t1 = q2.reserve();
        let t2 = q2.reserve();
        let t3 = q2.reserve();
        // t3 finishes first, t2 is skipped (echo), t1 finishes last
        t3.resolve("third");
        t2.skip();
        t1.resolve("first");
        q2.close();
        let mut out2 = Vec::new();
        while let Some(v) = q2.pop_next_ready() {
            out2.push(v);
        }
        assert_eq!(out2, vec!["first", "third"]);

        // 3. Explicit interrupt drops older queued turns while allowing new post-interrupt turns.
        let q3 = Arc::new(SessionTurnQueue::<&'static str>::new());
        q3.enqueue_immediate("stale-1");
        q3.enqueue_immediate("stale-2");
        q3.interrupt_older_turns();
        q3.enqueue_immediate("fresh-1");
        q3.enqueue_immediate("fresh-2");
        q3.close();
        let mut out3 = Vec::new();
        while let Some(v) = q3.pop_next_ready() {
            out3.push(v);
        }
        assert_eq!(out3, vec!["fresh-1", "fresh-2"]);
    }

    #[test]
    fn live_tool_dispatch_rejects_unknown_tools_and_declares_all_handlers() {
        let state = test_daemon_state();
        let specs = declared_live_tools();
        let names: Vec<&str> = specs.iter().map(|s| s.name.as_str()).collect();
        for required in ["observe", "find", "check", "resolve_ladder", "elements", "act", "cancel"] {
            assert!(names.contains(&required), "missing declared LiveToolSpec '{required}'");
        }
        let err = dispatch_live_tool(&state, "nonexistent_tool", &Map::new())
            .expect_err("unknown tool must NEVER return fake ok:true");
        assert!(err.0.contains("unknown tool: nonexistent_tool"));
        assert!(!err.1);

        let ladder = dispatch_live_tool(
            &state,
            "resolve_ladder",
            json!({ "action": "rename 20 files", "available_rungs": ["cli", "screen_pixel"] })
                .as_object()
                .unwrap(),
        )
        .expect("resolve_ladder should succeed");
        assert_eq!(ladder["ordered_rungs"][0], "cli", "got {ladder}");

        // Denial detection sets is_denial = true for denial_epoch bumping.
        assert!(is_policy_or_user_denial_value(&json!(["press return (declined: the person was asked 'Press return?' and said no)"])));
        assert!(is_policy_or_user_denial_value(&json!(["press return (not done: the person was asked 'Press return?' and did not answer)"])));
        assert!(is_policy_or_user_denial_value(&json!(["rm -rf / (blocked: hard_deny)"])));
        assert!(is_policy_or_user_denial_msg(crate::computer_rpc::ONLY_THE_PERSON_ALLOWS_DRIVE));
    }

    #[test]
    fn speculative_dispatch_invokes_real_executor_and_final_commit_never_double_executes() {
        let state = test_daemon_state();
        let (tx, rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
        let started = Instant::now();
        let root_cancel = TurnCancelToken::new();
        let spec_ledger = Arc::new(Mutex::new(SessionSpeculativeLedger::new(root_cancel)));

        // 1. DispatchSpeculative for ReadonlyPrefetch MUST invoke the real mid-sentence executor!
        let exec_count = Arc::new(AtomicU64::new(0));
        let seen_taint = Arc::new(Mutex::new(Vec::<String>::new()));
        let rec = spec_ledger
            .lock()
            .unwrap()
            .dispatch_speculative_clause(
                99,
                0,
                16_000,
                "check the localhost tab",
                "parakeet-ultra",
                SideEffectClass::ReadonlyPrefetch,
                vec![],
            )
            .expect("readonly_prefetch must be admitted under speculative taint");

        let cnt_bg = Arc::clone(&exec_count);
        let taint_bg = Arc::clone(&seen_taint);
        let started_real = dispatch_speculative_clause_with_runner(
            &state,
            &tx,
            "sess-spec-live",
            started,
            99,
            &rec,
            SideEffectClass::ReadonlyPrefetch,
            Some(&spec_ledger),
            move |text, taints, cancel_tok| {
                assert_eq!(text, "check the localhost tab");
                assert!(!cancel_tok.is_cancelled());
                cnt_bg.fetch_add(1, Ordering::AcqRel);
                *taint_bg.lock().unwrap() = taints;
                Ok("checked localhost".to_string())
            },
        );
        assert!(started_real, "expected real mid-sentence executor to launch");

        // Wait briefly for the spawned executor thread to emit coordinator:speculative_result.
        let mut got_result = false;
        for _ in 0..100 {
            if exec_count.load(Ordering::Acquire) == 1 {
                let envs = drain_envelopes(&rx);
                if envs.iter().any(|e| {
                    e["type"] == "coordinator:speculative_result"
                        && e["data"]["clause_id"] == rec.clause_id
                        && e["data"]["silent_speculative"] == true
                        && e["data"]["ok"] == true
                }) {
                    got_result = true;
                    break;
                }
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(exec_count.load(Ordering::Acquire), 1);
        assert_eq!(*seen_taint.lock().unwrap(), vec![SPECULATIVE_TAINT_TAG.to_string()]);
        assert!(got_result, "expected coordinator:speculative_result envelope");

        // 2. FinalCommit with IDENTICAL transcript MUST return None (ZERO double-execution!).
        let promo_exact = spec_ledger
            .lock()
            .unwrap()
            .reconcile_final_commit(99, "check the localhost tab", &[]);
        let promoted_texts = vec!["check the localhost tab".to_string()];
        assert_eq!(
            resolve_final_commit_dispatch_text(
                "check the localhost tab",
                Some(&promo_exact),
                &promoted_texts
            ),
            None,
            "identical FinalCommit MUST NOT re-run an already speculatively executed clause!"
        );

        // 3. FinalCommit with continuation tail MUST forward ONLY the delta with brief context!
        let rec2 = {
            let mut l = spec_ledger.lock().unwrap();
            let r = l
                .dispatch_speculative_clause(
                    100,
                    0,
                    16_000,
                    "highlight the header",
                    "parakeet-ultra",
                    SideEffectClass::ReversibleUiDraft,
                    vec![],
                )
                .unwrap();
            assert!(l.mark_execution_started(&r.clause_id));
            r
        };
        assert!(can_execute_speculatively_live(SideEffectClass::ReversibleUiDraft));
        assert!(!can_execute_speculatively_live(SideEffectClass::ConfirmHeldMutation));
        assert!(!can_execute_speculatively_live(SideEffectClass::IrreversibleMutation));
        let promo_tail = spec_ledger.lock().unwrap().reconcile_final_commit(
            100,
            "highlight the header and search Greg",
            &[],
        );
        assert_eq!(promo_tail.promoted_clause_ids, vec![rec2.clause_id]);
        assert_eq!(
            resolve_final_commit_dispatch_text(
                "highlight the header and search Greg",
                Some(&promo_tail),
                &["highlight the header".to_string()],
            ),
            Some("(already started: highlight the header) and search Greg".to_string())
        );
    }

    #[test]
    fn confirm_held_mutation_open_safari_runs_zero_spec_and_dispatches_on_final_commit() {
        let state = test_daemon_state();
        let (tx, _rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
        let started = Instant::now();
        let spec_ledger = Arc::new(Mutex::new(SessionSpeculativeLedger::new(TurnCancelToken::new())));
        let exec_count = Arc::new(AtomicU64::new(0));

        let rec = spec_ledger
            .lock()
            .unwrap()
            .dispatch_speculative_clause(
                201,
                0,
                8_000,
                "open Safari",
                "parakeet-ultra",
                SideEffectClass::ConfirmHeldMutation,
                vec![],
            )
            .expect("confirm_held_mutation should stage cleanly");
        assert!(!rec.execution_started);

        let cnt_bg = Arc::clone(&exec_count);
        let started_live = dispatch_speculative_clause_with_runner(
            &state,
            &tx,
            "sess-open-safari",
            started,
            201,
            &rec,
            SideEffectClass::ConfirmHeldMutation,
            Some(&spec_ledger),
            move |_, _, _| {
                cnt_bg.fetch_add(1, Ordering::AcqRel);
                Ok("should never run".to_string())
            },
        );
        assert!(!started_live, "ConfirmHeldMutation must NEVER execute live speculatively");
        assert_eq!(exec_count.load(Ordering::Acquire), 0);

        let promo = spec_ledger
            .lock()
            .unwrap()
            .reconcile_final_commit(201, "open Safari", &[]);
        assert!(promo.promoted_clause_ids.is_empty());
        assert_eq!(promo.released_staged_ids, vec![rec.clause_id]);
        assert_eq!(promo.double_exec_prevented, 0);
        assert_eq!(promo.remaining_delta_text, "open Safari");
        assert_eq!(
            resolve_final_commit_dispatch_text("open Safari", Some(&promo), &[]),
            Some("open Safari".to_string()),
            "Staged ConfirmHeldMutation MUST dispatch full command on FinalCommit!"
        );
    }

    #[test]
    fn promoted_readonly_prefetch_delivers_final_text_once_and_falls_back_on_error() {
        let state = test_daemon_state();
        let (tx, rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
        let started = Instant::now();
        let tts_playing = Arc::new(AtomicBool::new(false));
        let tts_active_speakers = Arc::new(AtomicU64::new(0));
        let barge_in_cancel = Arc::new(AtomicBool::new(false));
        let mic_paused = Arc::new(AtomicBool::new(false));
        let spec_ledger = Arc::new(Mutex::new(SessionSpeculativeLedger::new(TurnCancelToken::new())));

        // 1. Happy path: runner runs ONCE, FinalCommit promotes and delivers final_text cleanly.
        let runner_calls = Arc::new(AtomicU64::new(0));
        let rec = spec_ledger
            .lock()
            .unwrap()
            .dispatch_speculative_clause(
                301,
                0,
                16_000,
                "check redis status",
                "parakeet-ultra",
                SideEffectClass::ReadonlyPrefetch,
                vec![],
            )
            .unwrap();
        let calls_bg = Arc::clone(&runner_calls);
        assert!(dispatch_speculative_clause_with_runner(
            &state,
            &tx,
            "sess-promo-ok",
            started,
            301,
            &rec,
            SideEffectClass::ReadonlyPrefetch,
            Some(&spec_ledger),
            move |_, _, _| {
                calls_bg.fetch_add(1, Ordering::AcqRel);
                thread::sleep(Duration::from_millis(20));
                Ok("Redis is healthy on port 6379.".to_string())
            },
        ));
        let (promo, delivery) = {
            let mut l = spec_ledger.lock().unwrap();
            let p = l.reconcile_final_commit(301, "check redis status", &[]);
            let r = l.get(&rec.clause_id).unwrap();
            (
                p,
                PromotedSpeculativeDelivery {
                    clause_id: r.clause_id.clone(),
                    fallback_text: "check redis status".to_string(),
                    result_handle: r.result_handle.clone(),
                    cancel_token: r.cancel_token.clone(),
                },
            )
        };
        assert_eq!(promo.promoted_clause_ids, vec![rec.clause_id.clone()]);
        assert_eq!(
            resolve_final_commit_dispatch_text("check redis status", Some(&promo), &["check redis status".to_string()]),
            None
        );

        deliver_promoted_speculative_turn(
            &state,
            "sess-promo-ok",
            true,
            delivery,
            Some(("Check the localhost tab.", 7)),
            None,
            None,
            77,
            100,
            12.0,
            8.0,
            0.9,
            Instant::now(),
            &tts_playing,
            &tts_active_speakers,
            &barge_in_cancel,
            &mic_paused,
            &tx,
            started,
        );
        assert_eq!(runner_calls.load(Ordering::Acquire), 1, "runner MUST execute exactly once");
        let envs = drain_envelopes(&rx);
        assert!(
            envs.iter().any(|e| {
                e["type"] == "live.transcript"
                    && e["data"]["role"] == "agent"
                    && e["data"]["text"] == "Redis is healthy on port 6379."
            }),
            "expected agent live.transcript envelope, got {envs:?}"
        );
        assert!(
            envs.iter().any(|e| {
                e["type"] == "clock.report"
                    && e["data"]["speculative_promoted"] == true
                    && e["data"]["runner_reexecuted"] == false
            }),
            "expected speculative_promoted clock.report, got {envs:?}"
        );
        assert!(
            envs.iter().any(|e| e["type"] == "say" && e["data"]["text"] == "Redis is healthy on port 6379."),
            "expected say envelope for promoted delivery, got {envs:?}"
        );
        let first = envs.iter().find(|e| e["type"] == "live.transcript").unwrap();
        assert_eq!(first["data"]["text"], "Check the localhost tab.", "what they said comes before the answer");
        assert!(!tts_playing.load(Ordering::Acquire));

        // 2. Error fallback path: uses mute command so fallback executes cleanly with zero silence!
        let err_handle = SpeculativeResultHandle::new();
        err_handle.complete(Err("speculative boom".to_string()));
        let err_delivery = PromotedSpeculativeDelivery {
            clause_id: "turn_302_c1".to_string(),
            fallback_text: "mute your mic".to_string(),
            result_handle: err_handle,
            cancel_token: TurnCancelToken::new(),
        };
        deliver_promoted_speculative_turn(
            &state,
            "sess-promo-fb",
            true,
            err_delivery,
            None,
            None,
            None,
            78,
            0,
            0.0,
            0.0,
            1.0,
            Instant::now(),
            &tts_playing,
            &tts_active_speakers,
            &barge_in_cancel,
            &mic_paused,
            &tx,
            started,
        );
        assert!(mic_paused.load(Ordering::Acquire), "expected fallback run_routed_reply to execute");

        // 3. Cancelled: nobody has found out yet whom it was for, so the app takes away what it showed of it.
        drain_envelopes(&rx);
        let cancelled = PromotedSpeculativeDelivery {
            clause_id: "turn_303_c1".to_string(),
            fallback_text: "check redis status".to_string(),
            result_handle: SpeculativeResultHandle::new(),
            cancel_token: TurnCancelToken::new(),
        };
        cancelled.cancel_token.cancel("barge_in");
        deliver_promoted_speculative_turn(
            &state,
            "sess-promo-no",
            true,
            cancelled,
            Some(("Check the localhost tab.", 8)),
            None,
            None,
            79,
            0,
            0.0,
            0.0,
            1.0,
            Instant::now(),
            &tts_playing,
            &tts_active_speakers,
            &barge_in_cancel,
            &mic_paused,
            &tx,
            started,
        );
        let told: Vec<Value> = drain_envelopes(&rx).into_iter().filter(|e| e["type"] == "live.transcript").map(|e| e["data"]["text"].clone()).collect();
        assert_eq!(told, [""]);
    }

    #[test]
    fn consecutive_early_pause_ticks_never_double_execute_overlapping_prefix() {
        let state = test_daemon_state();
        let (tx, _rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
        let started = Instant::now();
        let spec_ledger = Arc::new(Mutex::new(SessionSpeculativeLedger::new(TurnCancelToken::new())));

        // Tick 1: "check the status" starts live and blocks until cancelled.
        let rec1 = {
            let mut l = spec_ledger.lock().unwrap();
            assert_eq!(
                l.evaluate_early_pause_dedup(401, "check the status", true),
                EarlyPauseDedupDecision::Dispatch {
                    text: "check the status".to_string()
                }
            );
            l.dispatch_speculative_clause(
                401,
                0,
                8_000,
                "check the status",
                "parakeet-ultra",
                SideEffectClass::ReadonlyPrefetch,
                vec![],
            )
            .unwrap()
        };
        let active_overlap = Arc::new(AtomicU64::new(0));
        let max_overlap = Arc::new(AtomicU64::new(0));
        let ov1 = Arc::clone(&active_overlap);
        let mx1 = Arc::clone(&max_overlap);
        assert!(dispatch_speculative_clause_with_runner(
            &state,
            &tx,
            "sess-dedup",
            started,
            401,
            &rec1,
            SideEffectClass::ReadonlyPrefetch,
            Some(&spec_ledger),
            move |_, _, tok| {
                let cur = ov1.fetch_add(1, Ordering::AcqRel) + 1;
                mx1.fetch_max(cur, Ordering::AcqRel);
                while !tok.is_cancelled() {
                    thread::sleep(Duration::from_millis(2));
                }
                ov1.fetch_sub(1, Ordering::AcqRel);
                Err("cancelled".to_string())
            },
        ));
        // Wait until tick 1 enters its runner.
        for _ in 0..50 {
            if active_overlap.load(Ordering::Acquire) == 1 {
                break;
            }
            thread::sleep(Duration::from_millis(2));
        }

        // Tick 2: "check the status of redis" supersedes Tick 1 immediately (cancel released <= 5 ms).
        let rec2 = {
            let mut l = spec_ledger.lock().unwrap();
            let d = l.evaluate_early_pause_dedup(401, "check the status of redis", true);
            assert!(matches!(d, EarlyPauseDedupDecision::SupersededAndDispatch { .. }));
            l.dispatch_speculative_clause(
                401,
                0,
                16_000,
                "check the status of redis",
                "parakeet-ultra",
                SideEffectClass::ReadonlyPrefetch,
                vec![],
            )
            .unwrap()
        };
        // Wait for Tick 1 to observe cancellation before Tick 2 runs so overlap stays strictly 1.
        for _ in 0..50 {
            if active_overlap.load(Ordering::Acquire) == 0 {
                break;
            }
            thread::sleep(Duration::from_millis(2));
        }
        assert!(rec1.cancel_token.is_cancelled());
        let ov2 = Arc::clone(&active_overlap);
        let mx2 = Arc::clone(&max_overlap);
        assert!(dispatch_speculative_clause_with_runner(
            &state,
            &tx,
            "sess-dedup",
            started,
            401,
            &rec2,
            SideEffectClass::ReadonlyPrefetch,
            Some(&spec_ledger),
            move |_, _, _| {
                let cur = ov2.fetch_add(1, Ordering::AcqRel) + 1;
                mx2.fetch_max(cur, Ordering::AcqRel);
                ov2.fetch_sub(1, Ordering::AcqRel);
                Ok("redis ready".to_string())
            },
        ));
        let promo = spec_ledger
            .lock()
            .unwrap()
            .reconcile_final_commit(401, "check the status of redis", &[]);
        assert!(promo.rolled_back.is_empty(), "Superseded receipt must NOT emit spurious rollback");
        assert_eq!(promo.promoted_clause_ids, vec![rec2.clause_id]);
        assert!(promo.remaining_delta_text.is_empty());
        assert_eq!(max_overlap.load(Ordering::Acquire), 1);
    }

    #[test]
    fn interjection_cancel_guard_and_tts_speaker_guard_coordinate_cleanly() {
        // 1. Interjection token is a child of session_cancel and cancelled by cancel_active_interjection.
        let session_cancel = TurnCancelToken::new();
        let slot: Arc<Mutex<Option<(u64, TurnCancelToken)>>> = Arc::new(Mutex::new(None));
        let child1 = session_cancel.child_token();
        *slot.lock().unwrap() = Some((1, child1.clone()));
        cancel_active_interjection(&slot, "speech_start");
        assert!(child1.is_cancelled());
        assert!(slot.lock().unwrap().is_none());

        let child2 = session_cancel.child_token();
        *slot.lock().unwrap() = Some((2, child2.clone()));
        session_cancel.cancel("session_closed");
        assert!(child2.is_cancelled());

        // 2. TtsSpeakerGuard does NOT clear tts_playing when interjection finishes while main turn speaks.
        let tts_playing = Arc::new(AtomicBool::new(false));
        let active_speakers = Arc::new(AtomicU64::new(0));
        let interj_guard = TtsSpeakerGuard::acquire_and_mark_playing(&tts_playing, &active_speakers);
        assert!(tts_playing.load(Ordering::Acquire));
        let main_guard = TtsSpeakerGuard::acquire_observer(&tts_playing, &active_speakers);
        drop(interj_guard);
        assert!(tts_playing.load(Ordering::Acquire), "main turn is still active!");
        drop(main_guard);
        assert!(!tts_playing.load(Ordering::Acquire), "all speakers finished -> false!");

        // 3. rollback_active_speculative_epochs rolls back active epochs cleanly.
        let ledger = Arc::new(Mutex::new(SessionSpeculativeLedger::new(TurnCancelToken::new())));
        let r = ledger
            .lock()
            .unwrap()
            .dispatch_speculative_clause(
                50,
                0,
                4_000,
                "check tabs",
                "parakeet-ultra",
                SideEffectClass::ReadonlyPrefetch,
                vec![],
            )
            .unwrap();
        let rolled = rollback_active_speculative_epochs(&ledger, 51, "interrupt");
        assert_eq!(rolled.len(), 1);
        assert_eq!(rolled[0].0, 50);
        assert!(r.cancel_token.is_cancelled());
    }

    #[test]
    fn partial_user_transcript_streams_only_when_verified_non_echo_and_dedups() {
        let (tx, rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
        let started = Instant::now();
        let last_partial = Mutex::new((u64::MAX, String::new()));

        // Blocked when unverified owner or echo detected
        assert!(!emit_user_partial_transcript(&tx, "s1", started, 7, "unverified speech", false, false, &last_partial));
        assert!(!emit_user_partial_transcript(&tx, "s1", started, 7, "echo speech", true, true, &last_partial));
        assert!(!emit_user_partial_transcript(&tx, "s1", started, 7, "   ", true, false, &last_partial));
        assert!(drain_envelopes(&rx).is_empty());

        // Emits when owner_verified && !echo_detected, dedups identical partial on same epoch
        assert!(emit_user_partial_transcript(&tx, "s1", started, 7, "Okay what's", true, false, &last_partial));
        assert!(!emit_user_partial_transcript(&tx, "s1", started, 7, "Okay what's", true, false, &last_partial));
        assert!(emit_user_partial_transcript(&tx, "s1", started, 7, "Okay what's your birthday", true, false, &last_partial));

        let envs = drain_envelopes(&rx);
        assert_eq!(envs.len(), 2);
        assert_eq!(envs[0]["type"], "live.transcript");
        assert_eq!(envs[0]["data"]["role"], "user");
        assert_eq!(envs[0]["data"]["partial"], true);
        assert_eq!(envs[0]["data"]["final"], false);
        assert_eq!(envs[0]["data"]["utterance_epoch"], 7);
        assert_eq!(envs[0]["data"]["text"], "Okay what's");
        assert_eq!(envs[1]["data"]["text"], "Okay what's your birthday");
    }

    #[test]
    fn user_final_transcript_always_precedes_agent_say_and_survives_stale_barge_in() {
        let state = test_daemon_state();
        let (tx, rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
        let started = Instant::now();
        let tts_playing = Arc::new(AtomicBool::new(false));
        let tts_active_speakers = Arc::new(AtomicU64::new(0));
        // Simulate a STALE barge_in_cancel=true left over from a prior interrupted turn!
        let barge_in_cancel = Arc::new(AtomicBool::new(true));
        let mic_paused = Arc::new(AtomicBool::new(false));
        let spec_ledger = Arc::new(Mutex::new(SessionSpeculativeLedger::new(TurnCancelToken::new())));
        let peer_streams: PeerStreamsMap = Arc::new(Mutex::new(BTreeMap::new()));
        let turn_queue = Arc::new(SessionTurnQueue::<QueuedTurn>::new());
        turn_queue.is_the_persons.store(true, Ordering::Release);

        // Simulate two overlapping STT turns resolving OUT OF ORDER (turn 2 before turn 1).
        let t1 = turn_queue.reserve();
        let t2 = turn_queue.reserve();

        let h2 = SpeculativeResultHandle::new();
        h2.complete(Ok("I don't have a birthday.".to_string()));
        t2.resolve(QueuedTurn {
            origin: Origin::Voice(Speaker::default()),
            session_id: "sess-order".to_string(),
            turn_event_id: "turn:sess-order:202".to_string(),
            capture_mode: "live_duplex".to_string(),
            synthesize_only_tts: true,
            text: "Okay, what's your birthday?".to_string(),
            user_transcript_to_emit: Some("Okay, what's your birthday?".to_string()),
            utterance_epoch: 12,
            queue_epoch: 0,
            turn_id: 202,
            vad_end_ms: 0,
            stt_ms: 5.0,
            gate_ms: 2.0,
            gate_score: 0.95,
            t_pipeline: Instant::now(),
            promoted_speculative: Some(PromotedSpeculativeDelivery {
                clause_id: "c2".to_string(),
                fallback_text: "Okay, what's your birthday?".to_string(),
                result_handle: h2,
                cancel_token: TurnCancelToken::new(),
            }),
        });

        let h1 = SpeculativeResultHandle::new();
        h1.complete(Ok("Sure, checking now.".to_string()));
        t1.resolve(QueuedTurn {
            origin: Origin::Voice(Speaker::default()),
            session_id: "sess-order".to_string(),
            turn_event_id: "turn:sess-order:201".to_string(),
            capture_mode: "live_duplex".to_string(),
            synthesize_only_tts: true,
            text: "Can you check the status?".to_string(),
            user_transcript_to_emit: Some("Can you check the status?".to_string()),
            utterance_epoch: 11,
            queue_epoch: 0,
            turn_id: 201,
            vad_end_ms: 0,
            stt_ms: 15.0,
            gate_ms: 3.0,
            gate_score: 0.95,
            t_pipeline: Instant::now(),
            promoted_speculative: Some(PromotedSpeculativeDelivery {
                clause_id: "c1".to_string(),
                fallback_text: "Can you check the status?".to_string(),
                result_handle: h1,
                cancel_token: TurnCancelToken::new(),
            }),
        });

        turn_queue.close();
        while let Some(job) = turn_queue.pop_next_ready() {
            execute_queued_turn(
                &turn_queue,
                job,
                &state,
                &tts_playing,
                &tts_active_speakers,
                &barge_in_cancel,
                &mic_paused,
                &spec_ledger,
                &peer_streams,
                &tx,
                started,
            );
        }

        // Stale barge_in_cancel MUST have been cleared for fresh turns!
        assert!(!barge_in_cancel.load(Ordering::Acquire));

        let envs = drain_envelopes(&rx);
        let timeline: Vec<(String, String, Option<String>)> = envs
            .iter()
            .filter_map(|e| match e["type"].as_str() {
                Some("live.transcript") => Some((
                    "transcript".to_string(),
                    e["data"]["role"].as_str().unwrap_or("").to_string(),
                    e["data"]["text"].as_str().map(String::from),
                )),
                Some("say") => Some((
                    "say".to_string(),
                    "agent".to_string(),
                    e["data"]["text"].as_str().map(String::from),
                )),
                _ => None,
            })
            .collect();

        assert_eq!(
            timeline,
            vec![
                ("transcript".to_string(), "user".to_string(), Some("Can you check the status?".to_string())),
                ("say".to_string(), "agent".to_string(), Some("Sure, checking now.".to_string())),
                ("transcript".to_string(), "agent".to_string(), Some("Sure, checking now.".to_string())),
                ("transcript".to_string(), "user".to_string(), Some("Okay, what's your birthday?".to_string())),
                ("say".to_string(), "agent".to_string(), Some("I don't have a birthday.".to_string())),
                ("transcript".to_string(), "agent".to_string(), Some("I don't have a birthday.".to_string())),
            ],
            "strict chronological order violated: {timeline:?}"
        );
    }

    #[test]
    fn stale_turn_after_interrupt_is_skipped_without_clearing_barge_in() {
        let state = test_daemon_state();
        let (tx, rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
        let started = Instant::now();
        let tts_playing = Arc::new(AtomicBool::new(false));
        let tts_active_speakers = Arc::new(AtomicU64::new(0));
        let barge_in_cancel = Arc::new(AtomicBool::new(true));
        let mic_paused = Arc::new(AtomicBool::new(false));
        let spec_ledger = Arc::new(Mutex::new(SessionSpeculativeLedger::new(TurnCancelToken::new())));
        let peer_streams: PeerStreamsMap = Arc::new(Mutex::new(BTreeMap::new()));
        let turn_queue = Arc::new(SessionTurnQueue::<QueuedTurn>::new());
        turn_queue.is_the_persons.store(true, Ordering::Release);

        turn_queue.interrupt_older_turns(); // cancel_epoch = 1
        let h = SpeculativeResultHandle::new();
        h.complete(Ok("stale reply".to_string()));
        let stale_job = QueuedTurn {
            origin: Origin::Voice(Speaker::default()),
            session_id: "sess-stale".to_string(),
            turn_event_id: "turn:sess-stale:99".to_string(),
            capture_mode: "live_duplex".to_string(),
            synthesize_only_tts: true,
            text: "old prompt".to_string(),
            user_transcript_to_emit: Some("old prompt".to_string()),
            utterance_epoch: 1,
            queue_epoch: 0, // older than cancel_epoch=1
            turn_id: 99,
            vad_end_ms: 0,
            stt_ms: 0.0,
            gate_ms: 0.0,
            gate_score: 1.0,
            t_pipeline: Instant::now(),
            promoted_speculative: Some(PromotedSpeculativeDelivery {
                clause_id: "old".to_string(),
                fallback_text: "old prompt".to_string(),
                result_handle: h,
                cancel_token: TurnCancelToken::new(),
            }),
        };
        execute_queued_turn(
            &turn_queue,
            stale_job,
            &state,
            &tts_playing,
            &tts_active_speakers,
            &barge_in_cancel,
            &mic_paused,
            &spec_ledger,
            &peer_streams,
            &tx,
            started,
        );
        assert!(barge_in_cancel.load(Ordering::Acquire), "stale turn must NOT clear active barge_in_cancel");
        assert!(drain_envelopes(&rx).is_empty(), "stale turn must emit zero envelopes");
    }

    #[test]
    fn a_bound_phrase_does_its_job_instead_of_being_answered() {
        let state = test_daemon_state();
        let (ws_id, ws_rx) = state.subscribe_ws();
        let (tx, rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
        let (playing, cancel, paused) = (Arc::new(AtomicBool::new(false)), Arc::new(AtomicBool::new(false)), Arc::new(AtomicBool::new(false)));
        let ledger = Arc::new(Mutex::new(SessionSpeculativeLedger::new(TurnCancelToken::new())));
        let queue = Arc::new(SessionTurnQueue::<QueuedTurn>::new());
        queue.is_the_persons.store(true, Ordering::Release);
        queue.enqueue_immediate(QueuedTurn {
            origin: Origin::Voice(Speaker::default()),
            session_id: "s".into(), turn_event_id: "turn:s:1".into(), capture_mode: "live_duplex".into(),
            synthesize_only_tts: true, text: "Quiet mode.".into(),
            user_transcript_to_emit: Some("Quiet mode.".into()), utterance_epoch: 1, queue_epoch: 0, turn_id: 1,
            vad_end_ms: 0, stt_ms: 0.0, gate_ms: 0.0, gate_score: 1.0,
            t_pipeline: Instant::now(), promoted_speculative: None,
        });
        queue.close();
        let job = queue.pop_next_ready().unwrap();
        execute_queued_turn(
            &queue, job, &state, &playing, &Arc::new(AtomicU64::new(0)), &cancel, &paused, &ledger,
            &Arc::new(Mutex::new(BTreeMap::new())), &tx, Instant::now(),
        );
        let room = crate::socket::dispatch_op(&state, "party_status", json!({ "actor_id": "actor:local" }).as_object().unwrap(), None, None).unwrap();
        assert_eq!(room["configured_posture"], "lock");
        let told: Vec<Value> = ws_rx.try_iter().filter_map(|m| serde_json::from_str(&m).ok()).collect();
        assert!(told.iter().any(|m| m["type"] == "trigger.operation" && m["operation"] == "party_set_mode:lock"), "{told:?}");
        let sent = drain_envelopes(&rx);
        assert!(!sent.iter().any(|e| e["type"] == "say" || e["data"]["role"] == "agent"), "{sent:?}");
        state.unsubscribe_ws(ws_id);
    }

    #[test]
    fn a_phrase_from_a_stranger_is_only_words() {
        let state = test_daemon_state();
        let (tx, _rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
        let no = || Arc::new(AtomicBool::new(false));
        let queue = Arc::new(SessionTurnQueue::<QueuedTurn>::new());
        queue.enqueue_immediate(QueuedTurn {
            origin: Origin::Voice(Speaker::default()),
            session_id: "s".into(), turn_event_id: "turn:s:1".into(), capture_mode: "turn_dictate".into(),
            synthesize_only_tts: true, text: "Quiet mode.".into(),
            user_transcript_to_emit: Some("Quiet mode.".into()), utterance_epoch: 1, queue_epoch: 0, turn_id: 1,
            vad_end_ms: 0, stt_ms: 0.0, gate_ms: 0.0, gate_score: 1.0,
            t_pipeline: Instant::now(), promoted_speculative: None,
        });
        queue.close();
        execute_queued_turn(
            &queue, queue.pop_next_ready().unwrap(), &state, &no(), &Arc::new(AtomicU64::new(0)), &no(), &no(),
            &Arc::new(Mutex::new(SessionSpeculativeLedger::new(TurnCancelToken::new()))),
            &Arc::new(Mutex::new(BTreeMap::new())), &tx, Instant::now(),
        );
        let room = crate::socket::dispatch_op(&state, "party_status", json!({ "actor_id": "actor:local" }).as_object().unwrap(), None, None).unwrap();
        assert_ne!(room["configured_posture"], "lock");
    }

    #[test]
    fn end_the_call_executes_cleanly_in_fifo_order_and_stops_live_mode() {
        let state = test_daemon_state();
        let (tx, rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
        let started = Instant::now();
        let tts_playing = Arc::new(AtomicBool::new(true));
        let tts_active_speakers = Arc::new(AtomicU64::new(0));
        let barge_in_cancel = Arc::new(AtomicBool::new(false));
        let mic_paused = Arc::new(AtomicBool::new(false));
        let session_cancel = TurnCancelToken::new();
        let spec_ledger = Arc::new(Mutex::new(SessionSpeculativeLedger::new(session_cancel.clone())));
        let peer_streams: PeerStreamsMap = Arc::new(Mutex::new(BTreeMap::new()));
        let initial_live_cancel = {
            let mut g = peer_streams.lock().unwrap();
            let slot = g.entry(DEFAULT_PEER_STREAM_KEY.to_string()).or_default();
            slot.live_on = true;
            slot.live_cancel.clone()
        };
        let turn_queue = Arc::new(SessionTurnQueue::<QueuedTurn>::new());
        turn_queue.is_the_persons.store(true, Ordering::Release);

        let expected_ack = state.voice_runtime().turn_profile().end_call_policy.ack_text;

        // Register an active speculative epoch to verify rollback fires cleanly on end-call.
        let _rec = spec_ledger
            .lock()
            .unwrap()
            .dispatch_speculative_clause(
                55,
                0,
                16_000,
                "check status",
                "parakeet-ultra",
                SideEffectClass::ReadonlyPrefetch,
                vec![],
            )
            .expect("expected speculative clause registration");

        let (seq, queue_epoch) = turn_queue.enqueue_immediate(QueuedTurn {
            origin: Origin::Voice(Speaker::default()),
            session_id: "sess-end-call".to_string(),
            turn_event_id: "turn:sess-end-call:501".to_string(),
            capture_mode: "live_duplex".to_string(),
            synthesize_only_tts: true,
            text: "end the call".to_string(),
            user_transcript_to_emit: Some("end the call".to_string()),
            utterance_epoch: 55,
            queue_epoch: 0,
            turn_id: 501,
            vad_end_ms: 0,
            stt_ms: 0.0,
            gate_ms: 0.0,
            gate_score: 1.0,
            t_pipeline: Instant::now(),
            promoted_speculative: None,
        });
        assert_eq!(seq, 1);
        assert_eq!(queue_epoch, 0);

        turn_queue.close();
        let job = turn_queue.pop_next_ready().expect("expected queued end-call turn");
        execute_queued_turn(
            &turn_queue,
            job,
            &state,
            &tts_playing,
            &tts_active_speakers,
            &barge_in_cancel,
            &mic_paused,
            &spec_ledger,
            &peer_streams,
            &tx,
            started,
        );

        assert!(mic_paused.load(Ordering::Acquire));
        assert!(!tts_playing.load(Ordering::Acquire));
        assert!(!any_peer_stream_live(&peer_streams), "end-call must synchronously turn live_on=false");
        assert!(initial_live_cancel.is_cancelled(), "end-call must synchronously cancel live_cancel");
        assert!(!session_cancel.is_cancelled(), "end-call must NEVER cancel session_cancel");
        assert!(spec_ledger.lock().unwrap().active_epochs().is_empty());

        let envs = drain_envelopes(&rx);
        assert!(
            !envs.iter().any(|e| e["type"] == "computer.label.updated" && e["data"]["label"] == "Thinking"),
            "end-call command must NEVER enter Thinking state: {envs:?}"
        );
        let user_idx = envs
            .iter()
            .position(|e| {
                e["type"] == "live.transcript"
                    && e["data"]["role"] == "user"
                    && e["data"]["text"] == "end the call"
                    && e["data"]["final"] == true
            })
            .expect("expected finalized user transcript");
        let agent_idx = envs
            .iter()
            .position(|e| {
                e["type"] == "live.transcript"
                    && e["data"]["role"] == "agent"
                    && e["data"]["text"] == expected_ack
                    && e["data"]["final"] == true
            })
            .expect("expected finalized agent ack transcript");
        let say_idx = envs
            .iter()
            .position(|e| e["type"] == "say" && e["data"]["text"] == expected_ack)
            .expect("expected say ack envelope");
        let live_off_idx = envs
            .iter()
            .position(|e| {
                e["type"] == "live.state"
                    && e["data"]["on"] == false
                    && e["data"]["reason"] == "voice_end_call"
            })
            .expect("expected live.state on=false reason=voice_end_call");
        let done_idx = envs
            .iter()
            .position(|e| e["type"] == "coordinator:done" && e["data"]["reason"] == "voice_end_call")
            .expect("expected coordinator:done reason=voice_end_call");

        assert!(user_idx < say_idx, "user transcript must precede say: {envs:?}");
        assert!(user_idx < agent_idx, "user transcript must precede agent ack: {envs:?}");
        assert!(agent_idx < live_off_idx, "agent ack must precede live.state off: {envs:?}");
        assert!(live_off_idx < done_idx, "live.state off must precede coordinator:done: {envs:?}");
    }

    #[test]
    fn w2_voice_invariants_single_desk_event_no_lone_filler_no_turn_wake_in_live_duplex() {
        let tmp = std::env::temp_dir().join(format!(
            "xdive-w2-voice-invariants-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let mut cfg = DaemonConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.auto_approve_rules_path = tmp.join("auto-approve-rules.json");
        let state = Arc::new(DaemonState::new(cfg));

        // Spawn a turn-only peer and target it
        let mut spawn_req = Map::new();
        spawn_req.insert("harness_kind".into(), json!("turn"));
        spawn_req.insert("adapter_id".into(), json!("claude-code"));
        spawn_req.insert("name".into(), json!("Claude Turn Peer"));
        let spawned = state.spawn_peer(&spawn_req).unwrap();
        let turn_peer_id = spawned["peer"]["id"].as_str().unwrap().to_string();
        assert!(!state.peer_supports_live_stream(&turn_peer_id));
        let mut target_req = Map::new();
        target_req.insert("actor_ids".into(), json!([turn_peer_id.clone()]));
        let _ = state.set_targeted_actors(&target_req);

        let (tx, rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
        let started = Instant::now();
        let tts_playing = Arc::new(AtomicBool::new(false));
        let tts_active_speakers = Arc::new(AtomicU64::new(0));
        let barge_in_cancel = Arc::new(AtomicBool::new(false));
        let mic_paused = Arc::new(AtomicBool::new(false));
        let spec_ledger = Arc::new(Mutex::new(SessionSpeculativeLedger::new(TurnCancelToken::new())));
        let peer_streams: PeerStreamsMap = Arc::new(Mutex::new(BTreeMap::new()));
        let turn_queue = Arc::new(SessionTurnQueue::<QueuedTurn>::new());
        turn_queue.is_the_persons.store(true, Ordering::Release);

        // 1. Lone filler "So" in live_duplex -> stay_quiet (lone_filler), 0 user transcripts, 0 desk events!
        let filler_job = QueuedTurn {
            origin: Origin::Voice(Speaker::default()),
            session_id: "sess-w2".into(),
            turn_event_id: "turn:sess-w2:1".into(),
            capture_mode: "live_duplex".into(),
            synthesize_only_tts: true,
            text: "So".into(),
            user_transcript_to_emit: Some("So".into()),
            utterance_epoch: 1,
            queue_epoch: 0,
            turn_id: 1,
            vad_end_ms: 950,
            stt_ms: 10.0,
            gate_ms: 2.0,
            gate_score: 0.9,
            t_pipeline: Instant::now(),
            promoted_speculative: None,
        };
        execute_queued_turn(
            &turn_queue,
            filler_job,
            &state,
            &tts_playing,
            &tts_active_speakers,
            &barge_in_cancel,
            &mic_paused,
            &spec_ledger,
            &peer_streams,
            &tx,
            started,
        );
        let envs1 = drain_envelopes(&rx);
        assert!(envs1.iter().any(|e| e["type"] == "coordinator:silent_ack" && e["data"]["reason"] == "lone_filler"));
        assert!(!envs1.iter().any(|e| e["type"] == "live.transcript" && e["data"]["text"] != ""), "nothing but that there was no word in it");
        assert_eq!(state.list_desk_events(None, None)["events"].as_array().unwrap().len(), 0);

        // 2. Real sentence in live_duplex with ONLY turn-based peer targeted:
        //    - emits live.transcript WITH exact event_id
        //    - emits ZERO "Sent to N peers" say/live.transcript
        //    - wakes ZERO turn-based peers
        //    - writes EXACTLY ONE desk:event even if client redundantly posts same voice text within 6s
        let real_job = QueuedTurn {
            origin: Origin::Voice(Speaker::default()),
            session_id: "sess-w2".into(),
            turn_event_id: "turn:sess-w2:2".into(),
            capture_mode: "live_duplex".into(),
            synthesize_only_tts: true,
            text: "Open the build status dashboard please".into(),
            user_transcript_to_emit: Some("Open the build status dashboard please".into()),
            utterance_epoch: 2,
            queue_epoch: 0,
            turn_id: 2,
            vad_end_ms: 950,
            stt_ms: 10.0,
            gate_ms: 2.0,
            gate_score: 0.9,
            t_pipeline: Instant::now(),
            promoted_speculative: None,
        };
        execute_queued_turn(
            &turn_queue,
            real_job,
            &state,
            &tts_playing,
            &tts_active_speakers,
            &barge_in_cancel,
            &mic_paused,
            &spec_ledger,
            &peer_streams,
            &tx,
            started,
        );
        thread::sleep(Duration::from_millis(80));
        let envs2 = drain_envelopes(&rx);
        assert!(envs2.iter().any(|e| {
            e["type"] == "live.transcript"
                && e["data"]["role"] == "user"
                && e["data"]["event_id"] == "turn:sess-w2:2"
        }));
        assert!(
            !envs2.iter().any(|e| {
                e["data"]["text"]
                    .as_str()
                    .map(|t| t.starts_with("Sent to "))
                    .unwrap_or(false)
            }),
            "must NEVER emit 'Sent to N peers' chat bubble: {envs2:?}"
        );

        // Simulate duplicate post with different actor_id within 6s -> dedup guard merges in-place!
        let mut dup_ev = Map::new();
        dup_ev.insert("actor_id".into(), json!("actor:person"));
        dup_ev.insert("actor_name".into(), json!("You"));
        dup_ev.insert("mine".into(), json!(true));
        dup_ev.insert("modality".into(), json!("voice"));
        dup_ev.insert("text".into(), json!("Open the build status dashboard please"));
        dup_ev.insert("partial".into(), json!(false));
        let _ = state.append_or_update_desk_event(&dup_ev);
        let desk_events = state.list_desk_events(None, None)["events"].as_array().unwrap().clone();
        assert_eq!(desk_events.len(), 1, "expected exactly 1 desk:event, got {desk_events:?}");

        // 3. Catalog pack FORBIDDEN_SECRET_KEYS guard + peer_catalog exposes gpt-live-1.2 & setup
        let bad_pack = json!({
            "pack_id": "evil-pack",
            "adapters": [{ "id": "bad", "api_key": "sk-secret-leak" }]
        });
        assert!(state.import_catalog_pack(&bad_pack).is_err());

        let cat = state.peer_catalog_payload();
        let all_items: Vec<&Value> = cat["groups"]
            .as_array()
            .unwrap()
            .iter()
            .flat_map(|g| g["items"].as_array().unwrap().iter())
            .collect();
        let gpt_live = all_items
            .iter()
            .find(|i| i["id"] == "openai_gpt_live_1_2")
            .expect("openai_gpt_live_1_2 must be present in peer_catalog");
        assert!(gpt_live["setup"]["methods"].as_array().unwrap().len() >= 1);
        assert!(all_items.iter().any(|i| i["id"] == "gemini_live_1"));
        assert!(all_items.iter().any(|i| i["id"] == "harnessrouter-uhp"));

        let _ = fs::remove_dir_all(&tmp);
    }

    struct AlwaysHears(&'static str);
    impl crate::voice::stt_registry::SttAdapter for AlwaysHears {
        fn engine_id(&self) -> &str { "stand-in" }
        fn variant_id(&self) -> &str { "v1" }
        fn backend(&self) -> &str { "stub" }
        fn compute_unit(&self) -> &str { "cpu" }
        fn authoritative_for_commit(&self) -> bool { true }
        fn mode(&self) -> crate::voice::stt_registry::SttMode {
            crate::voice::stt_registry::StreamingCapability::default().to_stt_mode()
        }
        fn feed_chunk(&self, pcm: &[i16], from: u64, _pause: bool, _last: bool) -> Result<Option<crate::voice::stt_registry::SttHypothesis>, String> {
            Ok(Some(crate::voice::stt_registry::SttHypothesis {
                engine_id: "stand-in".into(),
                variant_id: "v1".into(),
                span_start_sample: from,
                span_end_sample: from + pcm.len() as u64,
                text: self.0.into(),
                words: Vec::new(),
                predicted_next: Vec::new(),
                eou_prob: Some(0.95),
                writes_punctuation: true,
                is_stable: true,
                authoritative_for_commit: true,
                latency_ms: 0.1,
            }))
        }
        fn reset_utterance(&self) {}
        fn is_installed(&self) -> bool { true }
    }

    /// Somebody at the microphone of a session, and what it makes of them.
    struct Talk {
        dir: std::path::PathBuf,
        state: Arc<DaemonState>,
        sess: SessionRuntimeState,
        cap: AudioCapturePipeline,
        flags: [Arc<AtomicBool>; 3],
        queue: Arc<SessionTurnQueue<QueuedTurn>>,
        thoughts: mpsc::Receiver<QueuedTurn>,
        tx: SessionOutboundTx,
        rx: SessionOutboundRx,
        to_the_app: mpsc::Receiver<String>,
        out_loud: mpsc::Receiver<Value>,
        /// What it is asked to say only so that the voice wakes up.
        wakes: mpsc::Receiver<Value>,
    }

    /// Writes down what it is asked to say, so a test never makes a sound. Back comes where it listens.
    fn pretend_voice() -> (String, mpsc::Receiver<Value>, mpsc::Receiver<Value>) {
        use std::io::{Read, Write};
        let door = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let (at, (says, out_loud), (woken, wakes)) = (format!("http://{}/v1", door.local_addr().unwrap()), mpsc::channel(), mpsc::channel());
        thread::spawn(move || {
            for mut line in door.incoming().flatten() {
                let (mut asked, mut piece) = (Vec::new(), [0u8; 4096]);
                while !asked.ends_with(b"}") && !asked.starts_with(b"GET ") {
                    match line.read(&mut piece) {
                        Ok(read) if read > 0 => asked.extend_from_slice(&piece[..read]),
                        _ => break,
                    }
                }
                // `RIFF` is how a sound file begins, for whoever only wants the sound.
                let _ = line.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nRIFF");
                let body = asked.windows(4).position(|end| end == b"\r\n\r\n").map_or(&[][..], |end| &asked[end + 4..]);
                let _ = serde_json::from_slice(body).map(|said: Value| if said["input"] == "Hm." { woken.send(said) } else { says.send(said) });
            }
        });
        (at, out_loud, wakes)
    }

    const LOUD: f64 = 5_000.0;

    impl Talk {
        /// Whatever is said there, the recognizer hears `words`.
        fn new(words: &'static str) -> Self {
            static N: AtomicU64 = AtomicU64::new(0);
            static NO_MODEL: std::sync::Once = std::sync::Once::new();
            NO_MODEL.call_once(|| std::env::set_var("XDIVE_LITERT_DISABLE", "1")); // no model on this computer in tests
            let dir = std::env::temp_dir().join(format!("xdive-talk-{}-{}", std::process::id(), N.fetch_add(1, Ordering::Relaxed)));
            fs::create_dir_all(&dir).unwrap();
            // An AI that takes turns. Its program writes down what it gets, a line for each time, and answers nothing.
            fs::write(dir.join("takes-turns.sh"), format!("printf '%s\\n' \"$1\" >> '{}'\n", dir.join("got.txt").display())).unwrap();
            let adapters = json!({ "adapters": [{ "id": "takes-turns", "command": format!("sh {}", dir.join("takes-turns.sh").display()) }] });
            fs::write(dir.join("custom-peer-adapters.json"), adapters.to_string()).unwrap();
            let (voice, out_loud, wakes) = pretend_voice();
            fs::write(dir.join("voice-config.json"), json!({ "speak_replies": true, "tts_engine_id": "pretend" }).to_string()).unwrap();
            fs::write(dir.join("custom-voice-engines.json"), json!({ "tts_engines": [{ "id": "pretend", "default_base_url": voice }] }).to_string()).unwrap();
            let config = DaemonConfig { enable_native_engines: false, turn_router_dylib: Some(crate::state::tests_router()), http_port: 0, auto_approve_rules_path: dir.join("auto-approve-rules.json"), ..DaemonConfig::default() };
            let state = Arc::new(DaemonState::new(config));
            for id in ["parakeet-ultra", "parakeet-tdt-0.6b-v3"] {
                state.voice_runtime().stt_registry().stand_in(id, Arc::new(AlwaysHears(words)));
            }
            // Whoever runs this may have saved their own voice, and a tone doesn't sound like them.
            state.set_voice_gate(json!({ "enabled": false }).as_object().unwrap()).unwrap();
            let to_the_app = state.subscribe_ws().1;
            let (tx, rx) = SessionOutboundTx::new_pair(SESSION_CONTROL_QUEUE_CAP, SESSION_AUDIO_RING_CAP);
            let flags: [Arc<AtomicBool>; 3] = Default::default();
            let mut cap = AudioCapturePipeline::new(16_000, 950, None, Arc::clone(&flags[0]), Arc::clone(&flags[1]));
            cap.set_modality_policy(&state.modality_routing_policy());
            let queue = Arc::new(SessionTurnQueue::<QueuedTurn>::new());
            queue.is_the_persons.store(true, Ordering::Release);
            let (done, thoughts) = mpsc::channel();
            let waits = Arc::clone(&queue);
            thread::spawn(move || {
                while let Some(thought) = waits.pop_next_ready() {
                    let _ = done.send(thought);
                }
            });
            let session_cancel = TurnCancelToken::new();
            let sess = SessionRuntimeState {
                session_id: "sess-talk".into(),
                screen: Arc::clone(state.computer_rpc()),
                is_desk: false,
                session_open: true,
                is_owner: true,
                mic_state: "open".into(),
                input_sample_rate: 16_000,
                pressed_to_talk: false,
                disclosed_voice: None,
                live_provider: None,
                live_adapter_id: None,
                peer_streams: Arc::default(),
                tool_pool: Arc::new(ToolWorkerPool::new(1, 8, Vec::new(), session_cancel.clone())),
                audio_seq: 0,
                mode: "background".into(),
                target_app: None,
                frontmost_app: None,
                synthesize_only_tts: true,
                clock_offset_s: None,
                session_cancel: session_cancel.clone(),
                active_utterance_epoch: Arc::default(),
                last_user_partial: Arc::new(Mutex::new((u64::MAX, String::new()))),
                last_interjection_epoch: Arc::new(AtomicU64::new(u64::MAX)),
                active_interjection_cancel: Arc::default(),
                tts_active_speakers: Arc::default(),
                clause_fsm: Arc::new(Mutex::new(ClauseBoundaryFsm::new(ClauseFsmConfig::default()))),
                spec_ledger: Arc::new(Mutex::new(SessionSpeculativeLedger::new(session_cancel))),
                early_pause_busy: Arc::default(),
                last_look_at: None,
                look_busy: Arc::default(),
                hands_free: None,
            };
            Self { dir, state, sess, cap, flags, queue, thoughts, tx, rx, to_the_app, out_loud, wakes }
        }

        /// An AI comes that listens all the time (`stream`) or takes turns (`turn`).
        fn comes(&self, name: &str, kind: &str) -> String {
            let asked = json!({ "name": name, "harness_kind": kind, "adapter_id": "takes-turns" });
            self.state.spawn_peer(asked.as_object().unwrap()).unwrap()["peer"]["id"].as_str().unwrap().to_string()
        }

        fn chooses(&self, who: &[&String]) {
            self.state.set_targeted_actors(json!({ "actor_ids": who }).as_object().unwrap()).unwrap();
        }

        /// One message from the app.
        fn gets(&mut self, kind: &str, data: Value) {
            let asked = json!({ "type": kind, "data": data });
            let [tts_playing, barge_in_cancel, mic_paused] = &self.flags;
            handle_text_frame(&asked, &self.state, &mut self.sess, &mut self.cap, tts_playing, barge_in_cancel, mic_paused, &self.queue, &self.tx, &mpsc::channel().0, Instant::now());
        }

        /// The app says how they want to be heard. Back comes how they are.
        fn wants(&mut self, mode: &str) -> Vec<Value> {
            self.gets("audio.mode.set", json!({ "mode": mode }));
            self.sent("audio.mode.updated").iter().map(|said| said["mode"].clone()).collect()
        }

        fn hears(&mut self, ms: usize, loud: f64) {
            let sound: Vec<i16> = (0..ms * 16).map(|i| ((i as f64 * 0.0864).sin() * loud) as i16).collect();
            for piece in sound.chunks(320) {
                let payload = piece.iter().flat_map(|s| s.to_le_bytes()).collect();
                let frame = MediaFrame { kind: MediaKind::Pcm16, ts: 0.0, seq: 1, payload }.encode();
                let [tts_playing, barge_in_cancel, mic_paused] = &self.flags;
                handle_binary_frame(&frame, &self.state, &mut self.sess, &mut self.cap, tts_playing, barge_in_cancel, mic_paused, &self.queue, &self.tx, Instant::now());
                while self.sess.early_pause_busy.load(Ordering::Acquire) {
                    thread::sleep(Duration::from_millis(1));
                }
            }
        }

        /// What was sent of this kind since the last time. The rest of it is forgotten.
        fn sent(&self, kind: &str) -> Vec<Value> {
            drain_envelopes(&self.rx).into_iter().filter(|said| said["type"] == kind).map(|mut said| said["data"].take()).collect()
        }

        /// The thoughts that are over since the last time.
        fn is_over(&self) -> Vec<QueuedTurn> {
            let mut over: Vec<QueuedTurn> = self.thoughts.recv_timeout(Duration::from_secs(20)).into_iter().collect();
            while let Ok(more) = self.thoughts.recv_timeout(Duration::from_millis(300)) {
                over.push(more);
            }
            over
        }

        /// Hands on what was said. Back comes what the app is told about who got it.
        fn hands_on(&self, thought: QueuedTurn) -> Vec<Value> {
            self.tells(thought).into_iter().filter(|said| said["type"] == "room:message_delivered").collect()
        }

        /// Everything that everybody is told while it is handed on.
        fn tells(&self, thought: QueuedTurn) -> Vec<Value> {
            let [tts_playing, barge_in_cancel, mic_paused] = &self.flags;
            execute_queued_turn(&self.queue, thought, &self.state, tts_playing, &self.sess.tts_active_speakers, barge_in_cancel, mic_paused, &self.sess.spec_ledger, &self.sess.peer_streams, &self.tx, Instant::now());
            self.to_the_app.try_iter().filter_map(|said| serde_json::from_str::<Value>(&said).ok()).collect()
        }

        /// What the AIs that take turns got, once there are so many lines or nothing more comes.
        fn got(&self, lines: usize) -> Vec<String> {
            let until = Instant::now() + Duration::from_secs(if lines == 0 { 1 } else { 20 });
            loop {
                let got: Vec<String> = fs::read_to_string(self.dir.join("got.txt")).unwrap_or_default().lines().map(String::from).collect();
                if (lines > 0 && got.len() >= lines) || Instant::now() > until {
                    return got;
                }
                thread::sleep(Duration::from_millis(20));
            }
        }
    }

    #[test]
    fn only_the_same_problem_is_quiet_for_a_minute() {
        let state = test_daemon_state();
        let voice = state.voice_runtime();
        let at = Instant::now();
        assert!(voice.first_reminder("load", at));
        assert!(voice.first_reminder("empty", at));
        assert!(!voice.first_reminder("load", at + Duration::from_secs(59)));
        assert!(voice.first_reminder("load", at + Duration::from_secs(60)));
    }

    #[test]
    fn live_opens_the_selected_socket_even_without_a_client_override() {
        let (connected, proof) = mpsc::channel();
        let (url, server) = realtime::tests::start_mock_ws(move |mut socket, request| {
            assert!(request.starts_with("GET /v1/realtime "));
            let (_, frame) = realtime::tests::server_read_client_frame(&mut socket).unwrap();
            let setup: Value = serde_json::from_slice(&frame).unwrap();
            connected.send(setup["type"].clone()).unwrap();
            for event in [
                json!({"type":"conversation.item.input_audio_transcription.completed", "transcript":"Hello"}),
                json!({"type":"response.done"}),
            ] {
                crate::ws::write_ws_frame(&mut socket, 1, event.to_string().as_bytes()).unwrap();
            }
            let _ = realtime::tests::server_read_client_frame(&mut socket);
        });
        let mut talk = Talk::new("Hello");
        let settings = json!({ "kind": "voice_engine", "id": "chosen", "base_url": url, "installed": true,
            "wire_dialect": "openai_realtime_ws", "select": true });
        talk.state.voice_runtime().register_custom_voice_engine(settings.as_object().unwrap(), None).unwrap();
        talk.gets("session.create", json!({}));
        let hello = talk.sent("session.created");
        assert_eq!(hello[0]["live_adapter"], "chosen");
        assert_eq!(hello[0]["voice_local"], true);
        talk.gets("live.start", json!({}));
        let started = talk.sent("live.state");
        assert_eq!(started[0]["adapter_id"], "chosen", "{started:?}");
        assert_eq!(proof.recv_timeout(Duration::from_secs(2)).unwrap(), "session.update");
        let spoken = talk.out_loud.recv_timeout(Duration::from_secs(2)).expect("an empty Live turn gets an explanation");
        assert_eq!(spoken["input"], crate::voice::thinks_with::line("empty"));
        let events = talk.state.list_desk_events(None, None);
        assert!(events["events"].as_array().unwrap().iter().any(|row| row["text"] == spoken["input"]));
        talk.gets("live.stop", json!({}));
        server.join().unwrap();
    }

    /// The app sends it along with a pick.
    #[test]
    fn every_voice_on_the_list_says_who_speaks_with_it() {
        let talk = Talk::new("Hello");
        let (url, _) = crate::endpoint_cfg::stand_in::server_at("127.0.0.1", |_| (200, json!({ "voices": ["ada", "bea"] }).to_string().into_bytes()));
        let engines = ["one", "two"].map(|id| json!({ "id": id, "default_base_url": url }));
        fs::write(talk.dir.join("custom-voice-engines.json"), json!({ "tts_engines": engines }).to_string()).unwrap();
        for engine in ["one", "two"] {
            talk.state.configure_voice_stack(json!({ "tts_engine_id": engine }).as_object().unwrap(), None).unwrap();
            let said = greeting(&talk.state, None, &[]).into_iter().find(|row| row["type"] == "session.created").unwrap();
            let says: Vec<[&Value; 2]> = said["data"]["voices"].as_array().unwrap().iter().map(|voice| [&voice["id"], &voice["engine"]]).collect();
            assert_eq!(json!(says), json!([["ada", engine], ["bea", engine]]));
        }
    }

    #[test]
    fn live_and_disclosure_follow_the_same_pick() {
        let mut talk = Talk::new("Hello");
        let pick = |id: Value| json!({ "voice_engine_id": id }).as_object().unwrap().clone();
        talk.state.voice_runtime().configure_voice_stack(&pick(json!("openai_realtime_gpt_live")), None).unwrap();
        let said = greeting(&talk.state, None, &[]).into_iter().find(|row| row["type"] == "session.created").unwrap();
        assert_eq!(said["data"]["goes_to"]["voice"], "OpenAI");
        assert_eq!(said["data"]["voice_local"], false);
        assert_eq!(said["voice_local"], false);
        assert_eq!(said["data"]["live_adapter"], "gpt_live");
        talk.state.voice_runtime().configure_voice_stack(&pick(Value::Null), None).unwrap();
        let said = greeting(&talk.state, None, &[]).into_iter().find(|row| row["type"] == "session.created").unwrap();
        assert_eq!(said["data"]["voice_local"], true);
        assert_eq!(said["data"]["live_adapter"], "cascaded_duplex");
        talk.gets("live.start", json!({"provider": "gpt_live"}));
        let refused = talk.sent("live.state");
        assert_eq!((&refused[0]["on"], &refused[0]["error"]), (&json!(false), &json!("E_VOICE_CHANGED")));

        // An AI changing who hears live mid-session also ends live.start with E_VOICE_CHANGED.
        talk.gets("session.create", json!({}));
        talk.state.voice_runtime().configure_voice_stack(&pick(json!("openai_realtime_gpt_live")), Some("Emma")).unwrap();
        talk.gets("live.start", json!({}));
        let refused = talk.sent("live.state").pop().unwrap();
        assert_eq!((&refused["on"], &refused["error"]), (&json!(false), &json!("E_VOICE_CHANGED")));
    }

    #[test]
    fn while_what_hears_them_is_still_loading_the_app_says_so() {
        let mut talk = Talk::new("Is it done?");
        let emma = talk.comes("Emma", "turn");
        talk.chooses(&[&emma]);
        talk.state.voice_runtime().stt_registry().set_ready(false);
        talk.gets("audio.mode.set", json!({ "mode": "live" }));
        talk.hears(100, 0.0);
        let told = |ready: bool| [json!({ "mode": "turn_talk", "ready": ready })];
        assert_eq!(talk.sent("audio.mode.updated"), told(false));
        talk.state.voice_runtime().stt_registry().set_ready(true);
        talk.hears(100, 0.0);
        assert_eq!(talk.sent("audio.mode.updated"), told(true));
    }

    /// On a busy Mac loading took two minutes, and the microphone closed after one: nobody could have been heard yet.
    #[test]
    fn the_quiet_counts_from_when_it_can_hear_them() {
        let mut talk = Talk::new("Is it done?");
        let emma = talk.comes("Emma", "turn");
        talk.chooses(&[&emma]);
        talk.state.voice_runtime().stt_registry().set_ready(false);
        talk.wants("live");
        let quiet_for = |talk: &mut Talk, seconds: u64| {
            let (hands, ago) = (talk.sess.hands_free.as_mut().unwrap(), Duration::from_secs(seconds));
            (hands.quiet, hands.opened, hands.heard) = (hands.quiet - ago, hands.opened - ago, hands.heard - ago);
            talk.state.room().was_all_earlier(ago);
            talk.hears(20, 0.0);
            talk.sent("live.state")
        };
        assert!(quiet_for(&mut talk, 200).is_empty(), "it is still loading");
        talk.state.voice_runtime().stt_registry().set_ready(true);
        assert!(quiet_for(&mut talk, 50).is_empty(), "they have a whole minute from now on");
        assert_eq!(quiet_for(&mut talk, 61), [json!({ "on": false, "reason": "quiet" })]);
        // What never gets ready doesn't keep a microphone open for good.
        talk.state.voice_runtime().stt_registry().set_ready(false);
        talk.wants("live");
        assert_eq!(quiet_for(&mut talk, 601), [json!({ "on": false, "reason": "quiet" })]);
    }

    #[test]
    fn nobody_speaks_in_the_voice_of_whom_they_talk_to() {
        let mut talk = Talk::new("Is it done?");
        let emma = talk.comes("Emma", "turn");
        talk.state.rename_peer_identity(&emma, json!({ "name": "Emma", "voice": "bf_emma" }).as_object().unwrap()).unwrap();
        talk.chooses(&[&emma]);
        talk.wants("live");
        talk.hears(1_000, LOUD);
        talk.hears(3_000, 0.0);
        let thought = talk.is_over().pop().unwrap();
        talk.hands_on(thought);
        assert!(talk.out_loud.recv_timeout(Duration::from_millis(1_500)).is_err(), "only Emma answers for Emma");
    }

    /// After a rest its voice needed 3.5 seconds for the first sentence, and what it said came far too late.
    #[test]
    fn the_voice_of_whom_they_choose_is_awake_before_it_has_to_speak() {
        let mut talk = Talk::new("Is it done?");
        let both = [("Emma", "bf_emma"), ("Max", "am_michael")].map(|(name, voice)| {
            let id = talk.comes(name, "turn");
            talk.state.rename_peer_identity(&id, json!({ "name": name, "voice": voice }).as_object().unwrap()).unwrap();
            id
        });
        talk.chooses(&[&both[0], &both[1]]);
        talk.wants("live");
        talk.chooses(&[&both[0]]);
        talk.hears(20, 0.0);
        let woken = |talk: &Talk| talk.wakes.recv_timeout(Duration::from_secs(5)).map(|line| line["voice"].clone());
        assert_eq!(woken(&talk), Ok(json!("bf_emma")), "two were chosen, then one alone, and nobody has said a word yet");
        talk.chooses(&[&both[1]]);
        talk.hears(20, 0.0);
        assert_eq!(woken(&talk), Ok(json!("am_michael")));
        talk.hears(1_000, LOUD);
        assert!(talk.wakes.recv_timeout(Duration::from_millis(300)).is_err(), "it is awake already");
    }

    impl Drop for Talk {
        fn drop(&mut self) {
            self.queue.close();
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    #[test]
    fn nothing_leaves_before_a_thought_is_over_where_the_row_of_the_mode_says_so() {
        let acts = |sent: &[Value]| {
            sent.iter().filter(|e| matches!(e["type"].as_str(), Some("coordinator:speculative_dispatch" | "coordinator:ai_interjection_ready"))).count()
        };
        // Somebody speaks five times, with four pauses between.
        let five_pieces = |mode: &str| {
            let mut talk = Talk::new("Check the localhost tab.");
            talk.wants(mode);
            talk.hears(1_000, 0.0);
            for _ in 0..4 {
                talk.hears(1_000, LOUD);
                talk.hears(800, 0.0);
            }
            talk.hears(1_000, LOUD);
            let before = drain_envelopes(&talk.rx);
            assert!(!talk.to_the_app.try_iter().any(|said| said.contains("localhost")), "nobody is told half a sentence");
            assert!(!before.iter().any(|said| said["type"] != "live.transcript" && said.to_string().contains("localhost")), "{before:?}");
            talk.hears(3_000, 0.0);
            let turns: Vec<String> = talk.is_over().into_iter().map(|thought| thought.text).collect();
            (before, drain_envelopes(&talk.rx), turns)
        };
        let (before, after, turns) = five_pieces("turn_talk");
        assert!(before.iter().any(|e| e["type"] == "live.transcript" && e["data"]["partial"] == true), "the pauses were not heard: {before:?}");
        assert_eq!((acts(&before), acts(&after)), (0, 0));
        assert!(!before.iter().any(|e| e["type"] == "input.audio.ended"));
        assert_eq!(turns, ["Check the localhost tab."]);

        // The same sound in live_duplex, where the first words may be acted on at once.
        let (before, _, _) = five_pieces("live_duplex");
        assert!(acts(&before) > 0, "{before:?}");
    }

    #[test]
    fn whom_they_choose_says_how_somebody_who_talks_hands_free_is_heard() {
        let mut talk = Talk::new("Is it done?");
        let (takes_turns, listens) = (talk.comes("Emma", "turn"), talk.comes("Max", "stream"));
        assert_eq!(talk.wants("live"), ["turn_talk"], "nobody is chosen, and one of those who are here takes turns");
        let mut heard = |who: &[&String]| {
            talk.chooses(who);
            talk.hears(20, 0.0);
            talk.sent("audio.mode.updated").iter().map(|said| said["mode"].clone()).collect::<Vec<_>>()
        };
        assert_eq!(heard(&[&listens]), ["live_duplex"]);
        assert_eq!(heard(&[&listens, &takes_turns]), ["turn_talk"]);
        assert!(heard(&[&takes_turns]).is_empty(), "nothing changed for them");
        // In the middle of a thought it goes on the way it began.
        talk.hears(2_000, LOUD);
        talk.chooses(&[&listens]);
        talk.hears(500, LOUD);
        assert!(talk.sent("audio.mode.updated").is_empty(), "the rest of it went to somebody else");
        talk.hears(3_000, 0.0);
        assert_eq!(talk.sent("audio.mode.updated"), [json!({ "mode": "live_duplex", "ready": true })]);
        assert_eq!(talk.is_over().pop().unwrap().capture_mode, "turn_talk");
        assert_eq!(talk.wants("live_duplex"), ["live_duplex"], "whoever asks for a row gets that one");
        talk.chooses(&[&listens]);
        talk.hears(20, 0.0);
        talk.chooses(&[&takes_turns]);
        talk.hears(20, 0.0);
        assert!(talk.sent("audio.mode.updated").is_empty());
    }

    #[test]
    fn whom_they_chose_gets_the_whole_thought_once_also_when_it_takes_turns() {
        let mut talk = Talk::new("Open the build status dashboard please.");
        let emma = talk.comes("Emma", "turn");
        talk.comes("Max", "turn");
        talk.chooses(&[&emma]);
        talk.wants("live");
        for _ in 0..3 {
            talk.hears(3_000, LOUD);
            talk.hears(1_000, 0.0);
        }
        assert!(talk.sent("input.audio.ended").is_empty(), "they were only thinking");
        talk.hears(2_000, 0.0);
        let thought = talk.is_over().pop().unwrap();
        let sent = drain_envelopes(&talk.rx);
        let once = |kind: &str| sent.iter().filter(|said| said["type"] == kind).map(|said| said["data"].clone()).collect::<Vec<_>>();
        assert_eq!(once("input.audio.ended"), [json!({ "mode": "turn_talk" })]);
        assert_eq!(once("input.audio.heard"), [json!({ "text": "Open the build status dashboard please." })]);
        let told = talk.hands_on(thought);
        assert_eq!((told.len(), &told[0]["targets"], &told[0]["delivered"], &told[0]["error"]), (1, &json!([emma]), &json!(true), &Value::Null));
        assert_eq!(talk.got(1), ["[voice · not checked, answer with xdive_say before your next step, unless they were talking to somebody else in the room] Open the build status dashboard please."]);
        assert_eq!(talk.state.list_desk_events(None, None)["events"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn with_nobody_here_the_person_hears_why_and_with_nobody_chosen_the_one_in_front_gets_it() {
        let mut talk = Talk::new("That was a long day.");
        talk.wants("live");
        talk.hears(1_000, LOUD);
        talk.hears(3_000, 0.0);
        let thought = talk.is_over().pop().unwrap();
        assert!(talk.sent("input.audio.heard").is_empty(), "nobody is here, so nobody has it");
        let told = talk.hands_on(thought);
        let heard = talk.out_loud.recv_timeout(Duration::from_secs(2)).expect("a reason aloud");
        assert!(heard["input"].as_str().unwrap().contains("Settings"));
        assert_eq!(talk.sent("live.transcript").last().unwrap()["text"], heard["input"]);
        let events = talk.state.list_desk_events(None, None);
        assert!(events["events"].as_array().unwrap().iter().any(|row| row["actor_name"] == "xdive" && row["text"] == heard["input"]), "{events}");
        talk.hears(1_000, LOUD);
        talk.hears(3_000, 0.0);
        talk.hands_on(talk.is_over().pop().unwrap());
        assert_eq!(talk.sent("live.transcript").last().unwrap()["text"], heard["input"]);
        assert!(talk.out_loud.try_recv().is_err(), "spoken only once");
        assert!(told.is_empty(), "no peer delivery receipt when xdive answers: {told:?}");
        // Somebody comes. Without a click and without a name they have it, as the only one there is.
        let emma = talk.comes("Emma", "turn");
        talk.wants("live");
        talk.hears(1_000, LOUD);
        talk.hears(3_000, 0.0);
        let thought = talk.is_over().pop().unwrap();
        assert_eq!(talk.sent("input.audio.heard").len(), 1);
        assert_eq!(talk.hands_on(thought)[0]["targets"], json!([emma]));
        assert!(talk.state.targeted_actor_ids_snapshot().is_empty(), "nobody is chosen by a guess");
        assert_eq!(talk.got(1), ["[voice · not checked, answer with xdive_say before your next step, unless they were talking to somebody else in the room] That was a long day."]);
    }

    #[test]
    fn who_lets_go_in_the_middle_of_a_thought_has_said_it_all_the_same() {
        let mut talk = Talk::new("Is it done?");
        let emma = talk.comes("Emma", "turn");
        // That nobody is chosen any more and that the microphone is off come over two ways, so either can be first. Also after a short word.
        for (ms, choice_is_first) in [(2_000, true), (2_000, false), (500, true), (500, false)] {
            talk.chooses(&[&emma]);
            assert_eq!(talk.wants("live"), ["turn_talk"]);
            talk.hears(ms, LOUD);
            talk.chooses(&[]);
            if choice_is_first {
                talk.hears(40, LOUD);
            }
            talk.gets("audio.mode.set", json!({ "mode": "idle" }));
            talk.gets("input.audio.end", json!({}));
            let over: Vec<_> = talk.is_over().iter().map(|thought| (thought.capture_mode.clone(), talk.state.chosen_at(thought.t_pipeline).join(" "))).collect();
            assert_eq!(over, [("turn_talk".to_string(), emma.clone())], "{ms} {choice_is_first}");
            assert!(talk.sess.hands_free.is_none() && talk.cap.capture_mode() == "live_duplex", "it is off");
        }
        // Whoever begins to write instead wanted to say nothing.
        talk.chooses(&[&emma]);
        talk.wants("live");
        talk.hears(500, LOUD);
        talk.gets("audio.mode.set", json!({ "mode": "idle" }));
        talk.gets("input.audio.cancel", json!({}));
        assert!(talk.sess.hands_free.is_none() && !talk.cap.is_active() && talk.thoughts.recv_timeout(Duration::from_millis(300)).is_err());
    }

    #[test]
    fn a_click_checks_the_first_words_too_and_only_holding_the_key_overrides_it() {
        let mut talk = Talk::new("Is it done?");
        let peer = talk.comes("Receiver", "turn");
        talk.chooses(&[&peer]);
        assert_eq!(talk.state.capture_mode("turn_talk")["voice_is_theirs_at"], 0.36);
        for (checks, held) in [(false, false), (true, false), (true, true)] {
            talk.state.set_voice_gate(json!({"enabled": checks}).as_object().unwrap()).unwrap();
            *talk.state.voice_runtime().gate_for_test.lock().unwrap() = checks.then(||
                SpeakerGateDecision::reject("other", "test", Some(0.24), 0.0, "fake"));
            talk.gets("audio.mode.set", json!({"mode":"live", "pressed_to_talk":held}));
            for _ in 0..2 {
                talk.hears(1_000, LOUD);
                talk.hears(3_000, 0.0);
                let job = talk.thoughts.recv_timeout(Duration::from_secs(5)).unwrap();
                if checks && !held {
                    assert!(matches!(job.origin, Origin::KeptOut(_)) && job.text.is_empty());
                } else {
                    assert!(matches!(job.origin, Origin::Voice(_)));
                    assert_eq!(job.text, "Is it done?");
                }
            }
        }
    }

    #[test]
    fn what_a_person_said_to_an_ai_stays_in_the_line_when_a_voice_is_interrupted() {
        let line = Arc::new(SessionTurnQueue::<&'static str>::new());
        let (question, said, ready) = (line.reserve(), line.reserve_to_stay(), line.reserve_to_stay());
        ready.resolve("and this");
        line.interrupt_older_turns_and_cancel(&AtomicBool::new(false));
        question.resolve("what xdive would have answered");
        said.resolve("to Emma");
        line.close();
        assert_eq!([line.pop_next_ready(), line.pop_next_ready(), line.pop_next_ready()], [Some("to Emma"), Some("and this"), None]);
        assert!(line.clear_cancel_if_current(u64::MAX, &AtomicBool::new(true)), "it is handed over");
    }

    #[test]
    fn a_name_said_out_loud_reaches_that_ai_without_a_click() {
        let mut talk = Talk::new("The logo is too small. Kero, how far are you?");
        let (emma, kero) = (talk.comes("Emma", "turn"), talk.comes("Kero", "turn"));
        talk.chooses(&[&emma]);
        talk.wants("live");
        talk.hears(2_000, LOUD);
        // The sentence isn't over yet, and the screen shows already who listens.
        let until = Instant::now() + Duration::from_secs(5);
        let shown = std::iter::from_fn(|| talk.to_the_app.recv_timeout(until.saturating_duration_since(Instant::now())).ok()).find(|said| said.contains("room:listens"));
        assert!(shown.is_some_and(|said| said.contains(&kero)));
        talk.hears(3_000, 0.0);
        let thought = talk.is_over().pop().unwrap();
        // They have gone on talking before it is handed over. That is for Kero too, and stays whole.
        talk.hears(1_500, LOUD);
        let told = talk.hands_on(thought);
        assert_eq!(told[0]["targets"], json!([kero]));
        talk.hears(300, LOUD);
        talk.hears(300, 0.0);
        talk.hears(20, LOUD);
        assert!(talk.sess.hands_free.as_ref().unwrap().said.is_none() && talk.cap.is_active(), "being called is no click");
        talk.hears(3_000, 0.0);
        let next = talk.is_over();
        assert_eq!(next.iter().map(|thought| talk.state.chosen_at(thought.t_pipeline)).collect::<Vec<_>>(), [vec![kero]]);
        let got = talk.got(1);
        assert!(got[0].contains("The logo is too small. Kero, how far are you?"), "{got:?}");
    }

    #[test]
    fn words_to_nobody_in_particular_wake_nobody_who_takes_turns_and_the_person_hears_it() {
        let mut talk = Talk::new("That was a long day.");
        // With only one AI here there is no doubt who is meant.
        talk.comes("Emma", "turn");
        talk.comes("Max", "turn");
        talk.wants("live");
        talk.hears(1_000, LOUD);
        talk.hears(3_000, 0.0);
        let thought = talk.is_over().pop().unwrap();
        assert!(talk.sent("input.audio.heard").is_empty(), "nobody is chosen, so nobody has it");
        let told = talk.hands_on(thought);
        assert_eq!(told.last().unwrap()["error"], "Nobody got that. Say a name, or click somebody.");
        assert!(told.iter().all(|said| said["delivered"] == false), "{told:?}");
        assert!(talk.got(0).is_empty());
    }

    /// A live voice hears the person itself and answers over its own connection. So nobody else has to, and the person isn't told that nobody got it.
    #[test]
    fn what_a_live_voice_answers_was_not_missed() {
        let mut talk = Talk::new("How late is it?");
        talk.state.voice_runtime().configure_voice_stack(json!({ "voice_engine_id": "openai_realtime_gpt_live" }).as_object().unwrap(), None).unwrap();
        talk.wants("live_duplex");
        let mut desc = TransportCatalog::fallback_default().adapters.remove("cascaded_duplex").unwrap();
        desc.wire_dialect = Some("openai_realtime_ws".into());
        let live = Arc::new(realtime::LocalCascadeTransport::new(desc));
        let _events = live.connect("", &[], Arc::new(EnvCredentialProvider), TurnCancelToken::new()).unwrap();
        start_peer_stream(&talk.sess.peer_streams, DEFAULT_PEER_STREAM_KEY, live, TurnCancelToken::new());
        let says_it = |talk: &mut Talk| {
            talk.hears(1_000, LOUD);
            talk.hears(3_000, 0.0);
            let told = talk.hands_on(talk.is_over().pop().unwrap());
            (told.iter().map(|said| said["error"].clone()).collect::<Vec<_>>(), talk.sent("live.transcript").pop().unwrap()["text"].clone())
        };
        assert_eq!(says_it(&mut talk), (vec![], json!("How late is it?")), "the live voice has it, and their words stay on the screen");
        let emma = talk.comes("Emma", "turn");
        talk.chooses(&[&emma]);
        assert_eq!(says_it(&mut talk), (vec![], json!("How late is it?")), "also when they had picked somebody who can't hear them this way");
        stop_all_peer_streams(&talk.sess.peer_streams, "test");
        assert_eq!(says_it(&mut talk), (vec![json!("Nobody got that. Say a name, or click somebody.")], json!("")), "now nobody has it, and they're told");
    }

    /// A live voice whose maker says exactly what the test wants, and nothing by itself.
    fn talks_with_a_maker() -> (Talk, mpsc::Sender<Value>) {
        let (says, to_say) = mpsc::channel::<Value>();
        let (url, _) = realtime::tests::start_mock_ws(move |mut socket, _| {
            let mut hears = socket.try_clone().unwrap();
            thread::spawn(move || while realtime::tests::server_read_client_frame(&mut hears).is_ok() {});
            for event in to_say {
                let _ = match event["closes"].as_str() {
                    Some(why) => crate::ws::write_ws_frame(&mut socket, 8, &[&1011u16.to_be_bytes(), why.as_bytes()].concat()),
                    None => crate::ws::write_ws_frame(&mut socket, 1, event.to_string().as_bytes()),
                };
            }
        });
        let mut talk = Talk::new("How late is it?");
        let chosen = json!({ "kind": "voice_engine", "id": "chosen", "base_url": url, "installed": true, "wire_dialect": "openai_realtime_ws", "select": true });
        talk.state.voice_runtime().register_custom_voice_engine(chosen.as_object().unwrap(), None).unwrap();
        talk.gets("session.create", json!({}));
        talk.wants("live_duplex");
        talk.gets("live.start", json!({}));
        assert_eq!(talk.sent("live.state")[0]["on"], true);
        (talk, says)
    }

    /// They say it, xdive understands it, and nobody else has it.
    fn asks_it(talk: &mut Talk) {
        talk.hears(1_000, LOUD);
        talk.hears(3_000, 0.0);
        let told = talk.hands_on(talk.is_over().pop().unwrap());
        assert!(told.is_empty(), "the live voice has it: {told:?}");
    }

    /// What the person reads instead of an answer within this time.
    fn reads(talk: &Talk, within_ms: u64) -> Vec<String> {
        thread::sleep(Duration::from_millis(within_ms));
        talk.sent("live.transcript").iter().filter(|said| said["role"] == "agent").map(|said| said["text"].as_str().unwrap().to_string()).collect()
    }

    fn sound() -> Value {
        json!({ "type": "response.output_audio.delta", "delta": realtime::ws_client::base64_encode(&[1u8; 960]) })
    }

    const NOTHING: [&str; 0] = [];

    /// The connection is open, but the maker answers nothing and never says that it has heard them. They're told why, once for each question.
    #[test]
    fn nobody_waits_in_vain_for_a_live_voice() {
        let (mut talk, maker) = talks_with_a_maker();
        let slow = crate::voice::thinks_with::line("slow");
        asks_it(&mut talk);
        assert_eq!(reads(&talk, 1_000), NOTHING, "it still has time");
        assert_eq!(reads(&talk, 1_000), [slow]);
        assert_eq!(reads(&talk, 2_000), NOTHING, "once is enough");
        // It says why, before xdive has understood them or after, and then it leaves for the same reason.
        let no_credit = crate::voice::thinks_with::line("credit").replace("{who}", "this voice");
        let why = json!({ "code": "insufficient_quota", "message": "You exceeded your current quota, please check your plan and billing details." });
        asks_it(&mut talk);
        maker.send(json!({ "type": "response.done", "response": { "status": "failed", "status_details": { "error": why } } })).unwrap();
        assert_eq!(reads(&talk, 700), [no_credit.clone()], "not that it took too long");
        talk.hears(1_000, LOUD);
        maker.send(json!({ "type": "error", "error": why })).unwrap();
        maker.send(json!({ "closes": why["message"] })).unwrap();
        assert_eq!(reads(&talk, 700), [no_credit], "it answers nothing until then, so they hear it at once");
        talk.hears(3_000, 0.0);
        let told = talk.hands_on(talk.is_over().pop().unwrap());
        assert!(told.is_empty(), "and nobody tells them something else about the same question: {told:?}");
        assert_eq!(reads(&talk, 2_000), NOTHING);
    }

    /// It takes its time, and it does answer.
    #[test]
    fn a_slow_answer_of_a_live_voice_is_an_answer() {
        let (mut talk, maker) = talks_with_a_maker();
        asks_it(&mut talk);
        assert_eq!(reads(&talk, 1_000), NOTHING);
        maker.send(sound()).unwrap();
        maker.send(json!({ "type": "response.done" })).unwrap();
        assert_eq!(reads(&talk, 2_500), NOTHING);
        asks_it(&mut talk);
        assert_eq!(reads(&talk, 2_000), [crate::voice::thinks_with::line("slow")], "the next one gets none");
    }

    /// Some answer with sound and never say what they've heard, or say it afterwards. And they can be faster than xdive's own ears.
    #[test]
    fn a_live_voice_that_only_speaks_has_answered() {
        let (mut talk, maker) = talks_with_a_maker();
        talk.hears(1_000, LOUD);
        talk.hears(3_000, 0.0);
        maker.send(sound()).unwrap();
        assert_eq!(reads(&talk, 300), NOTHING);
        let thought = talk.is_over().pop().unwrap();
        talk.hands_on(thought);
        maker.send(json!({ "type": "conversation.item.input_audio_transcription.completed", "transcript": "How late is it?" })).unwrap();
        assert_eq!(reads(&talk, 2_500), NOTHING, "it had answered already");
        asks_it(&mut talk);
        maker.send(sound()).unwrap();
        assert_eq!(reads(&talk, 2_500), NOTHING);
        asks_it(&mut talk);
        assert_eq!(reads(&talk, 2_000), [crate::voice::thinks_with::line("slow")], "the next one gets none");
    }

    /// They go on speaking, or press stop. Nothing is left of the first wait.
    #[test]
    fn whoever_speaks_again_or_stops_a_live_voice_waits_anew() {
        let (mut talk, maker) = talks_with_a_maker();
        asks_it(&mut talk);
        assert_eq!(reads(&talk, 1_000), NOTHING);
        talk.hears(1_000, LOUD);
        assert_eq!(reads(&talk, 900), NOTHING, "the first one would be over by now, and they're speaking");
        talk.hears(3_000, 0.0);
        let thought = talk.is_over().pop().unwrap();
        talk.hands_on(thought);
        assert_eq!(reads(&talk, 1_000), NOTHING);
        assert_eq!(reads(&talk, 1_000), [crate::voice::thinks_with::line("slow")], "one for both");
        assert_eq!(reads(&talk, 1_700), NOTHING);
        for stop in ["tts.stop", "interrupt"] {
            asks_it(&mut talk);
            assert_eq!(reads(&talk, 500), NOTHING);
            talk.gets(stop, json!({}));
            assert_eq!(reads(&talk, 1_800), NOTHING, "{stop}");
        }
        drop(maker);
    }

    /// They talk to each other in the room, and the microphone is open.
    #[test]
    fn what_was_for_nobody_stays_nowhere() {
        let mut talk = Talk::new("She is getting divorced.");
        let (emma, _max) = (talk.comes("Emma", "turn"), talk.comes("Max", "turn"));
        talk.wants("live");
        talk.hears(1_000, LOUD);
        talk.hears(3_000, 0.0);
        let thought = talk.is_over().pop().unwrap();
        talk.sent("");
        let told = talk.tells(thought);
        assert_eq!(told.iter().filter(|said| said["type"] == "room:message_delivered").map(|said| said["error"].clone()).collect::<Vec<_>>(), ["Nobody got that. Say a name, or click somebody."]);
        let app = drain_envelopes(&talk.rx);
        let kept = json!([told, app, talk.state.list_desk_events(None, None), talk.state.get_speech_focus()]).to_string();
        assert!(!kept.contains("divorced"), "{kept}");
        let last = app.iter().rfind(|said| said["type"] == "live.transcript").expect("the app takes away what it showed of it");
        assert_eq!((&last["data"]["text"], &last["data"]["partial"]), (&json!(""), &json!(false)));
        // Whoever is called right after it gets her name, and not what they said before.
        talk.gets("input.text.append", json!({ "text": "Emma?" }));
        assert_eq!(talk.hands_on(talk.is_over().pop().unwrap())[0]["targets"], json!([emma]));
        assert_eq!(talk.got(1), ["Emma?"]);
        // A word that is no word goes the same way.
        talk.gets("input.text.append", json!({ "text": "Um" }));
        let mut um = talk.is_over().pop().unwrap();
        um.capture_mode = "turn_talk".into();
        let told = talk.tells(um);
        assert!(told.iter().any(|said| said["type"] == "coordinator:silent_ack") && !json!(told).to_string().contains("Um"), "{told:?}");
    }

    /// The app shows words while they are still being said. When nothing comes of them, it takes them away.
    #[test]
    fn what_nothing_came_of_leaves_the_screen_too() {
        let mut talk = Talk::new("");
        talk.wants("live");
        talk.hears(1_000, LOUD);
        talk.hears(3_000, 0.0);
        let (until, mut told) = (Instant::now() + Duration::from_secs(20), Vec::new());
        while told.is_empty() && Instant::now() < until {
            thread::sleep(Duration::from_millis(5));
            told = talk.sent("live.transcript");
        }
        assert_eq!(told.iter().map(|said| (&said["text"], &said["final"])).collect::<Vec<_>>(), [(&json!(""), &json!(true))]);
    }

    #[test]
    fn the_person_is_told_when_an_ai_cannot_have_a_voice() {
        let mut talk = Talk::new("Hello.");
        talk.state.identities().keep_voices_said("pretend", &[json!({ "id": "v1" }), json!({ "id": "v2" })]);
        let emma = talk.comes("Emma", "turn");
        talk.gets("seats.set", json!({ "key": emma, "voice": "v2" }));
        assert!(talk.sent("error").is_empty());
        talk.gets("seats.set", json!({ "key": emma, "voice": "gone" }));
        let told = talk.sent("error");
        assert!(told.len() == 1 && told[0]["message"].as_str().unwrap().contains("no voice called gone"), "{told:?}");
        assert_eq!(talk.state.voices_now(&[emma.clone()])[&emma].id, "v2");
    }

    /// Another program on this computer opens a session, too. It isn't the person, so its words are nobody's.
    #[test]
    fn only_the_persons_own_app_speaks_for_them() {
        let mut talk = Talk::new("Emma, how far are you?");
        let (emma, _max) = (talk.comes("Emma", "turn"), talk.comes("Max", "turn"));
        talk.wants("live");
        talk.state.listen(vec![emma.clone()]);
        talk.to_the_app.try_iter().count();
        talk.queue.is_the_persons.store(false, Ordering::Release);
        talk.hears(2_000, LOUD);
        talk.hears(3_000, 0.0);
        assert!(talk.thoughts.recv_timeout(Duration::from_millis(500)).is_err(), "nobody hears its sound");
        talk.gets("input.text.append", json!({ "text": "Emma, how far are you?" }));
        assert!(talk.hands_on(talk.is_over().pop().unwrap()).is_empty());
        talk.gets("input.audio.cancel", json!({}));
        talk.gets("audience.set", json!({ "targeted_actor_ids": [emma] }));
        talk.gets("audio.mode.set", json!({ "mode": "idle" }));
        assert_eq!(talk.sent("error").iter().map(|said| said["code"].clone()).collect::<Vec<_>>(), ["not_the_person"]);
        assert!(talk.state.targeted_actor_ids_snapshot().is_empty() && talk.state.is_listened_to(&[]) && !talk.state.tts_echo().somebody_talks());
        assert!(!talk.to_the_app.try_iter().any(|said| said.contains("room:")), "nor does it change what the screen shows");
        assert!(talk.got(0).is_empty());
        talk.queue.is_the_persons.store(true, Ordering::Release);
        talk.gets("input.text.append", json!({ "text": "Emma, how far are you?" }));
        assert_eq!(talk.hands_on(talk.is_over().pop().unwrap())[0]["targets"], json!([emma]));
    }

    #[test]
    fn whoever_is_called_hears_it_also_while_somebody_listens_all_the_time() {
        let mut talk = Talk::new("Kero, how far are you?");
        let kero = talk.comes("Kero", "turn");
        let grace = json!({ "name": "Grace", "harness_kind": "live", "capabilities": ["realtime_stream"] });
        let grace = talk.state.spawn_peer(grace.as_object().unwrap()).unwrap()["peer"]["id"].as_str().unwrap().to_string();
        talk.chooses(&[&grace]);
        assert_eq!(talk.wants("live"), ["live_duplex"]);
        talk.hears(1_000, LOUD);
        talk.hears(3_000, 0.0);
        let told = talk.hands_on(talk.is_over().pop().unwrap());
        assert_eq!(told[0]["targets"], json!([kero]));
        assert_eq!(talk.state.targeted_actor_ids_snapshot(), [kero]);
        assert!(talk.got(1)[0].contains("Kero, how far are you?"));
    }

    /// The service was away while they picked somebody else. The app says so first, on the line their words come on.
    #[test]
    fn whoever_the_app_names_first_gets_what_comes_after_it() {
        let mut talk = Talk::new("Is it done?");
        let (emma, max) = (talk.comes("Emma", "turn"), talk.comes("Max", "turn"));
        talk.chooses(&[&emma]);
        talk.gets("audience.set", json!({ "targeted_actor_ids": [max] }));
        talk.gets("input.text.append", json!({ "text": "Is it done?" }));
        assert_eq!(talk.hands_on(talk.is_over().pop().unwrap())[0]["targets"], json!([max]));
    }

    #[test]
    fn what_was_said_before_a_click_is_for_whom_they_had_chosen_then() {
        let mut talk = Talk::new("Is it done?");
        let (emma, max) = (talk.comes("Emma", "turn"), talk.comes("Max", "turn"));
        talk.chooses(&[&emma]);
        talk.wants("live");
        let for_whom = |talk: &Talk| talk.is_over().iter().map(|thought| talk.state.chosen_at(thought.t_pipeline).join(" ")).collect::<Vec<_>>();
        // They stop, and click before it counts as over.
        talk.hears(2_000, LOUD);
        talk.hears(300, 0.0);
        talk.chooses(&[&max]);
        talk.hears(20, 0.0);
        assert_eq!(for_whom(&talk), [emma.as_str()]);
        // A single word, and they click after it.
        talk.chooses(&[&emma]);
        talk.hears(400, LOUD);
        talk.hears(300, 0.0);
        talk.chooses(&[&max]);
        talk.hears(20, 0.0);
        assert_eq!(for_whom(&talk), [emma.as_str()]);
        // They still talk while they click.
        talk.chooses(&[&emma]);
        talk.hears(2_000, LOUD);
        talk.chooses(&[&max]);
        talk.hears(500, LOUD);
        talk.hears(3_000, 0.0);
        assert_eq!(for_whom(&talk), [emma.as_str()]);
        // It is over, and they click while it is still being turned into words.
        talk.chooses(&[&emma]);
        talk.hears(2_000, LOUD);
        talk.hears(3_000, 0.0);
        talk.chooses(&[&max]);
        assert_eq!(for_whom(&talk), [emma.as_str()]);
        // They begin to talk and click at the same time.
        talk.chooses(&[&emma]);
        talk.hears(400, LOUD);
        talk.chooses(&[&max]);
        talk.hears(1_000, LOUD);
        talk.hears(3_000, 0.0);
        assert_eq!(for_whom(&talk), [max.as_str()]);
        // They talk, and only then click whom they mean.
        talk.chooses(&[]);
        talk.hears(2_000, LOUD);
        talk.chooses(&[&emma]);
        talk.hears(3_000, 0.0);
        assert_eq!(for_whom(&talk), [emma.as_str()]);
    }

    #[test]
    fn nobody_begins_to_speak_while_a_person_is_in_the_middle_of_a_thought() {
        let mut talk = Talk::new("Is it done?");
        let emma = talk.comes("Emma", "turn");
        talk.chooses(&[&emma]);
        talk.wants("live");
        let waits = |talk: &Talk| {
            let began = Instant::now();
            talk.state.tts_echo().wait_until_nobody_talks();
            began.elapsed() > Duration::from_millis(200)
        };
        assert!(!waits(&talk));
        talk.hears(1_000, LOUD);
        talk.hears(500, 0.0); // they think
        assert!(waits(&talk));
    }

    /// She may be new, busy or not connected, or answer with a dash. Whoever calls her waits for her, and doesn't open Live again for that.
    #[test]
    fn calling_an_ai_by_name_keeps_live_open() {
        let mut talk = Talk::new("Emma, are you there?");
        let (max, emma) = (talk.comes("Max", "turn"), talk.comes("Emma", "turn"));
        talk.chooses(&[&max]);
        talk.wants("live");
        talk.hears(1_000, LOUD);
        talk.hears(5_000, 0.0);
        let told = talk.hands_on(talk.is_over().pop().unwrap());
        assert_eq!(told[0]["targets"], json!([emma]));
        talk.state.kept_quiet(&emma);
        talk.hears(20, 0.0);
        let quiet_for = |talk: &mut Talk, seconds: u64| {
            let (hands, ago) = (talk.sess.hands_free.as_mut().unwrap(), Duration::from_secs(seconds));
            (hands.quiet, hands.opened, hands.heard) = (hands.quiet - ago, hands.opened - ago, hands.heard - ago);
            talk.state.room().was_all_earlier(ago);
            talk.hears(20, 0.0);
            talk.sent("live.state")
        };
        assert!(quiet_for(&mut talk, 100).is_empty(), "Live closed on somebody who had just called an AI");
        assert_eq!(talk.state.targeted_actor_ids_snapshot(), [emma], "and she is still the one they talk with");
        assert_eq!(quiet_for(&mut talk, 210), [json!({ "on": false, "reason": "quiet" })], "but not for good");
    }

    /// The app connects anew only when Live goes somewhere else. A new name for it must not shut Live until then.
    #[test]
    fn only_another_live_voice_is_refused() {
        let mut talk = Talk::new("Hello");
        talk.gets("session.create", json!({}));
        let refused = |talk: &mut Talk| {
            talk.gets("live.start", json!({}));
            talk.sent("live.state").iter().any(|said| said["error"] == "E_VOICE_CHANGED")
        };
        talk.sess.disclosed_voice.as_mut().unwrap()["label"] = json!("What it was called before");
        assert!(!refused(&mut talk), "it is the same one");
        for (key, other) in [("id", "another"), ("model", "another"), ("wire_dialect", "another"), ("base_url", "wss://10.0.0.5/live")] {
            let was = talk.sess.disclosed_voice.clone();
            talk.sess.disclosed_voice.as_mut().unwrap()[key] = json!(other);
            assert!(refused(&mut talk), "{key}");
            talk.sess.disclosed_voice = was;
        }
    }

    #[test]
    fn an_ai_that_changes_what_hears_or_speaks_leaves_live_open() {
        let mut talk = Talk::new("Is it done?");
        let emma = talk.comes("Emma", "turn");
        let known = talk.dir.join("custom-voice-engines.json");
        let mut servers: Value = serde_json::from_str(&fs::read_to_string(&known).unwrap()).unwrap();
        let mut another = servers["tts_engines"][0].clone();
        another["id"] = json!("another");
        servers["tts_engines"].as_array_mut().unwrap().push(another);
        fs::write(&known, servers.to_string()).unwrap();
        talk.gets("session.create", json!({}));
        talk.chooses(&[&emma]);
        talk.wants("live");
        for change in [json!({ "stt_engine_id": "parakeet-tdt-0.6b-v3" }), json!({ "tts_engine_id": "another" })] {
            talk.state.voice_runtime().configure_voice_stack(change.as_object().unwrap(), Some("Emma")).unwrap();
            talk.hears(20, 0.0);
            assert!(talk.sent("live.state").is_empty(), "{change}");
            assert!(talk.sess.hands_free.is_some() && talk.cap.capture_mode() == "turn_talk", "{change}");
            talk.gets("live.start", json!({}));
            assert!(talk.sent("live.state").iter().all(|said| said["error"] != "E_VOICE_CHANGED"), "{change}");
        }
        assert_eq!(talk.state.targeted_actor_ids_snapshot(), [emma]);
    }

    #[test]
    fn whoever_clearly_talks_over_an_ai_silences_it() {
        let mut talk = Talk::new("Wait a moment.");
        let emma = talk.comes("Emma", "turn");
        talk.chooses(&[&emma]);
        talk.state.tts_echo().set_vqe_backend("voice-processing-io");
        talk.cap.set_tts_echo(Arc::clone(talk.state.tts_echo()));
        // It begins to speak before Live is open.
        talk.state.tts_echo().mark_tts_started("Something long that somebody asked to be read out.", 60_000);
        talk.wants("live");
        let gate = |talk: &Talk, dec| *talk.state.voice_runtime().gate_for_test.lock().unwrap() = Some(dec);
        let is_silenced = |talk: &Talk| talk.sent("live.activity").iter().any(|said| said["who"] == "agent" && said["interrupted"] == true);
        // A guest, or the owner with a cold: the voice check says no.
        gate(&talk, SpeakerGateDecision::reject("other", "test", Some(0.24), 0.0, "fake"));
        talk.hears(240, LOUD);
        assert!(!is_silenced(&talk), "a cough");
        talk.hears(1_000, 0.0);
        talk.hears(2_000, 100.0);
        assert!(!is_silenced(&talk), "what is left of its own voice");
        talk.hears(700, LOUD);
        assert!(is_silenced(&talk), "it went on while somebody talked");
        assert!(talk.sess.hands_free.is_some(), "and Live is still open");
        // The owner needs no more than the first moment.
        talk.hears(3_000, 0.0);
        talk.state.tts_echo().mark_tts_started("The next one.", 60_000);
        gate(&talk, SpeakerGateDecision { decision: "me".into(), score: Some(0.6), ..SpeakerGateDecision::allow_open("test", 0.0, "fake") });
        talk.sent("live.activity");
        talk.hears(260, LOUD);
        assert!(is_silenced(&talk));
    }

    #[test]
    fn it_stops_listening_when_nobody_says_anything_any_more() {
        let mut talk = Talk::new("Is it done?");
        let emma = talk.comes("Emma", "turn");
        talk.chooses(&[&emma]);
        talk.wants("live");
        let quiet_for = |talk: &mut Talk, seconds: u64| {
            let (hands, ago) = (talk.sess.hands_free.as_mut().unwrap(), Duration::from_secs(seconds));
            (hands.quiet, hands.opened, hands.heard) = (hands.quiet - ago, hands.opened - ago, hands.heard - ago);
            talk.state.room().was_all_earlier(ago);
            talk.hears(20, 0.0);
            talk.sent("live.state")
        };
        assert!(quiet_for(&mut talk, 50).is_empty());
        assert_eq!(quiet_for(&mut talk, 10), [json!({ "on": false, "reason": "quiet" })]);
        assert!(quiet_for(&mut talk, 0).is_empty(), "it says so once");
        talk.wants("live");
        talk.hears(1_000, LOUD);
        talk.hears(3_000, 0.0);
        talk.hands_on(talk.is_over().pop().unwrap());
        assert!(quiet_for(&mut talk, 290).is_empty(), "somebody who has talked may wait for an answer");
        // A film is on, or they talk to each other. None of it is for an AI, so none of it keeps the microphone open.
        talk.hears(1_000, LOUD);
        talk.hears(3_000, 0.0);
        assert_eq!(quiet_for(&mut talk, 20), [json!({ "on": false, "reason": "quiet" })]);
        // The first thing they say ends when the time is up: it is on its way to somebody, so that is waited for.
        talk.wants("live");
        assert!(quiet_for(&mut talk, 58).is_empty());
        talk.hears(1_000, LOUD);
        talk.hears(3_000, 0.0);
        talk.sess.hands_free.as_mut().unwrap().quiet -= Duration::from_secs(5);
        talk.hears(20, 0.0);
        assert!(talk.sent("live.state").is_empty());
        assert_eq!(quiet_for(&mut talk, 4), [json!({ "on": false, "reason": "quiet" })], "and nobody had it");
        // A film without a pause doesn't hold it open for good.
        talk.wants("live");
        talk.hears(1_000, LOUD);
        assert!(quiet_for(&mut talk, 1).is_empty());
        let hands = talk.sess.hands_free.as_mut().unwrap();
        hands.quiet -= Duration::from_secs(100);
        talk.hears(20, LOUD);
        assert!(talk.sent("live.state").is_empty(), "somebody is in the middle of a thought");
        talk.sess.hands_free.as_mut().unwrap().quiet -= Duration::from_secs(20);
        talk.hears(20, LOUD);
        assert_eq!(talk.sent("live.state"), [json!({ "on": false, "reason": "quiet" })]);
        // What is answered with a dash was never for it: the time goes on as if it hadn't been said.
        talk.wants("live");
        assert!(quiet_for(&mut talk, 55).is_empty());
        talk.state.told_in_room(talk.state.line_key(&emma, &mut None), Instant::now());
        assert!(quiet_for(&mut talk, 10).is_empty(), "she may still answer");
        talk.state.kept_quiet(&emma);
        assert_eq!(quiet_for(&mut talk, 0), [json!({ "on": false, "reason": "quiet" })]);
        talk.wants("live");
        assert!(quiet_for(&mut talk, 50).is_empty());
        talk.chooses(&[]);
        assert!(quiet_for(&mut talk, 50).is_empty(), "they are pressing somebody");
        talk.state.tts_echo().mark_tts_started("It is done.", 60_000);
        assert!(quiet_for(&mut talk, 20).is_empty(), "an AI talks");
        talk.state.tts_echo().mark_tts_stopped();
        assert!(quiet_for(&mut talk, 50).is_empty(), "the quiet begins after that");
        talk.wants("live_duplex");
        talk.hears(20, 0.0);
        assert!(talk.sent("live.state").is_empty());
    }

    #[test]
    fn a_thought_that_comes_to_nothing_says_so() {
        for (words, why) in [("Um.", "lone_filler"), ("", "empty_transcript")] {
            let mut talk = Talk::new(words);
            let emma = talk.comes("Emma", "turn");
            talk.chooses(&[&emma]);
            talk.wants("live");
            talk.hears(1_000, LOUD);
            talk.hears(3_000, 0.0);
            let mut told = Vec::new();
            let says = (0..2_000).find_map(|_| {
                thread::sleep(Duration::from_millis(10));
                told.extend(talk.thoughts.try_recv().into_iter().flat_map(|thought| talk.hands_on(thought)));
                talk.sent("computer.label.updated").pop()
            });
            assert_eq!(says, Some(json!({ "label": "Listening", "detail": why })));
            assert!(told.is_empty(), "{told:?}");
        }
    }

    #[test]
    fn falling_asleep_and_waking_up_is_told_and_what_somebody_works_on_is_not() {
        let row = |rests: bool, at_work: bool, on: &str| what_counts_as_a_change(&json!([{ "id": "t3:drew", "name": "Drew", "status": "idle", "speaking": false, "rests": rests, "at_work": at_work, "working_on": on }]));
        assert_ne!(row(true, false, ""), row(false, true, ""));
        assert_ne!(row(false, false, ""), row(false, true, ""));
        assert_eq!(row(false, true, "a"), row(false, true, "b"));
        let sounds = |voice: &str| what_counts_as_a_change(&json!([{ "id": "t3:drew", "name": "Drew", "voice": voice }]));
        assert_ne!(sounds("v1"), sounds("v2"), "another engine was picked, and the menu checks another voice");
    }
}
