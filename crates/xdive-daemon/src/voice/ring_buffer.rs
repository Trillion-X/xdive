//! Zero-copy power-of-two `AudioRingBuffer` (`262,144 × i16` = 16.384 s @ 16 kHz = 512 KB).
//!
//! Replaces `Vec::drain(..drop_n)` O(n) memmoves and per-frame heap churn in `audio_capture.rs`
//! with a single contiguous heap-allocated slice, an atomic monotonic write cursor, and 5
//! independent read cursors (`Silero`, `SmartTurn`, `SpeakerGate`, `PrimaryStt`, `EarlybirdSidecar`).
//!
//! Post-init operations (`push`, `slices_from`, `trailing_slices`, `rewind_preroll_300ms`,
//! `cursor_unread_slices`, `advance_cursor`, `reset`) perform **zero heap allocations**.

use std::sync::atomic::{AtomicU64, Ordering};

/// Default ring capacity: `2^18 = 262,144` mono `i16` samples (16.384 s @ 16 kHz, 512 KB).
pub const RING_CAPACITY_SAMPLES: usize = 262_144;
/// Bitmask for `RING_CAPACITY_SAMPLES` (`RING_CAPACITY_SAMPLES - 1`).
pub const RING_MASK: usize = RING_CAPACITY_SAMPLES - 1;
/// 300 ms pre-roll rewind at 16 kHz (`4,800` samples).
pub const PRE_ROLL_300MS_SAMPLES: usize = 4_800;
/// 8.0 s Smart Turn trailing window at 16 kHz (`128,000` samples).
pub const SMART_TURN_WINDOW_SAMPLES: usize = 128_000;
/// Number of independent reader cursors tracked by `AudioRingBuffer`.
pub const NUM_RING_CURSORS: usize = 5;

/// The 5 independent lock-free / zero-copy consumer cursors.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(usize)]
pub enum RingCursorKind {
    /// 512-sample (32 ms) Silero VAD frame reader.
    Silero = 0,
    /// Trailing 128,000-sample (8.0 s) Smart Turn v3.2 pause-tick reader.
    SmartTurn = 1,
    /// Continuous `[utterance_start .. current]` (>= 180 ms) WeSpeaker owner verifier.
    SpeakerGate = 2,
    /// Primary STT `[clause_start .. current]` (or incremental chunk delta) reader.
    PrimaryStt = 3,
    /// Optional 80 ms (1,280-sample) predictive sidecar reader (e.g. Earlybird-29M).
    EarlybirdSidecar = 4,
}

/// Fixed power-of-two circular PCM16 buffer with zero-copy `(head, tail)` slice views.
pub struct AudioRingBuffer {
    buf: Box<[i16]>,
    capacity: usize,
    mask: usize,
    write_idx: AtomicU64,
    cursors: [u64; NUM_RING_CURSORS],
}

impl Default for AudioRingBuffer {
    fn default() -> Self {
        Self::new()
    }
}

impl AudioRingBuffer {
    /// Allocate a 262,144-sample (512 KB) ring buffer once on the heap.
    pub fn new() -> Self {
        Self {
            buf: vec![0_i16; RING_CAPACITY_SAMPLES].into_boxed_slice(),
            capacity: RING_CAPACITY_SAMPLES,
            mask: RING_MASK,
            write_idx: AtomicU64::new(0),
            cursors: [0; NUM_RING_CURSORS],
        }
    }

    /// Allocate a custom power-of-two capacity ring buffer (useful for deterministic wraparound tests).
    pub fn with_capacity_pow2(capacity: usize) -> Result<Self, &'static str> {
        if capacity == 0 || !capacity.is_power_of_two() {
            return Err("AudioRingBuffer capacity must be a non-zero power of two");
        }
        Ok(Self {
            buf: vec![0_i16; capacity].into_boxed_slice(),
            capacity,
            mask: capacity - 1,
            write_idx: AtomicU64::new(0),
            cursors: [0; NUM_RING_CURSORS],
        })
    }

    #[inline]
    pub fn capacity(&self) -> usize {
        self.capacity
    }

    #[inline]
    pub fn mask(&self) -> usize {
        self.mask
    }

    /// Monotonic total number of samples ever pushed since init/reset.
    #[inline]
    pub fn write_cursor(&self) -> u64 {
        self.write_idx.load(Ordering::Acquire)
    }

    /// Oldest sample index still retained inside the circular backing store.
    #[inline]
    pub fn oldest_available_sample(&self) -> u64 {
        self.write_cursor().saturating_sub(self.capacity as u64)
    }

    /// Number of valid samples currently retained (`<= capacity`).
    #[inline]
    pub fn available_len(&self) -> usize {
        let w = self.write_cursor();
        (w.min(self.capacity as u64)) as usize
    }

    /// Raw pointer to the backing buffer (for allocation/stability verification in tests).
    #[inline]
    pub fn backing_ptr(&self) -> *const i16 {
        self.buf.as_ptr()
    }

    /// Push mono `i16` PCM samples with wraparound in at most two `copy_from_slice` calls.
    /// Zero heap allocations. Returns the new monotonic write cursor.
    #[inline]
    pub fn push(&mut self, samples: &[i16]) -> u64 {
        if samples.is_empty() {
            return self.write_cursor();
        }
        let w = self.write_idx.load(Ordering::Relaxed);
        let (src, start_w) = if samples.len() > self.capacity {
            let skip = samples.len() - self.capacity;
            (&samples[skip..], w + skip as u64)
        } else {
            (samples, w)
        };
        let n = src.len();
        let pos = (start_w as usize) & self.mask;
        let first = (self.capacity - pos).min(n);
        self.buf[pos..pos + first].copy_from_slice(&src[..first]);
        let rem = n - first;
        if rem > 0 {
            self.buf[..rem].copy_from_slice(&src[first..]);
        }
        let new_w = w + samples.len() as u64;
        self.write_idx.store(new_w, Ordering::Release);
        new_w
    }

    /// Return zero-copy `(head, tail)` slices covering `[start_sample, end_sample)`.
    ///
    /// Automatically clamps `start_sample` to `oldest_available_sample()` and `end_sample`
    /// to `write_cursor()`. If the range does not wrap, `tail` is empty.
    /// Zero heap allocations.
    #[inline]
    pub fn slices_from(&self, start_sample: u64, end_sample: u64) -> (&[i16], &[i16]) {
        let w = self.write_cursor();
        let oldest = w.saturating_sub(self.capacity as u64);
        let start = start_sample.max(oldest).min(w);
        let end = end_sample.min(w);
        if start >= end {
            return (&[], &[]);
        }
        let len = (end - start) as usize;
        let start_idx = (start as usize) & self.mask;
        let first = (self.capacity - start_idx).min(len);
        let head = &self.buf[start_idx..start_idx + first];
        let rem = len - first;
        let tail = if rem > 0 { &self.buf[..rem] } else { &[] };
        (head, tail)
    }

    /// Return zero-copy `(head, tail)` slices for the trailing `max_samples` pushed into the ring.
    /// Zero heap allocations.
    #[inline]
    pub fn trailing_slices(&self, max_samples: usize) -> (&[i16], &[i16]) {
        let w = self.write_cursor();
        let take = (max_samples as u64).min(self.capacity as u64).min(w);
        self.slices_from(w - take, w)
    }

    /// O(1) 300 ms pre-roll rewind (`4,800` samples @ 16 kHz), clamped to oldest available sample.
    #[inline]
    pub fn rewind_preroll_300ms(&self, speech_onset_sample: u64) -> u64 {
        let w = self.write_cursor();
        let oldest = w.saturating_sub(self.capacity as u64);
        speech_onset_sample
            .min(w)
            .saturating_sub(PRE_ROLL_300MS_SAMPLES as u64)
            .max(oldest)
    }

    /// O(1) arbitrary pre-roll rewind in samples, clamped to oldest available sample.
    #[inline]
    pub fn rewind_samples(&self, anchor_sample: u64, preroll_samples: usize) -> u64 {
        let w = self.write_cursor();
        let oldest = w.saturating_sub(self.capacity as u64);
        anchor_sample
            .min(w)
            .saturating_sub(preroll_samples as u64)
            .max(oldest)
    }

    #[inline]
    pub fn cursor(&self, kind: RingCursorKind) -> u64 {
        self.cursors[kind as usize]
    }

    #[inline]
    pub fn set_cursor(&mut self, kind: RingCursorKind, pos: u64) {
        let oldest = self.oldest_available_sample();
        let w = self.write_cursor();
        self.cursors[kind as usize] = pos.clamp(oldest, w);
    }

    /// Advance a consumer cursor by `delta`, clamped to `write_cursor()`. Returns new cursor.
    #[inline]
    pub fn advance_cursor(&mut self, kind: RingCursorKind, delta: u64) -> u64 {
        let oldest = self.oldest_available_sample();
        let w = self.write_cursor();
        let next = self.cursors[kind as usize]
            .max(oldest)
            .saturating_add(delta)
            .min(w);
        self.cursors[kind as usize] = next;
        next
    }

    /// Return zero-copy unread `(head, tail)` slices for the given consumer cursor.
    #[inline]
    pub fn cursor_unread_slices(&self, kind: RingCursorKind) -> (&[i16], &[i16]) {
        let w = self.write_cursor();
        let start = self.cursors[kind as usize];
        self.slices_from(start, w)
    }

    /// Copy `[start_sample, end_sample)` into caller-owned reusable `out` buffer (clearing `out` first).
    /// Performs zero allocations when `out.capacity() >= end - start`.
    #[inline]
    pub fn copy_range_into(&self, start_sample: u64, end_sample: u64, out: &mut Vec<i16>) {
        out.clear();
        let (head, tail) = self.slices_from(start_sample, end_sample);
        out.extend_from_slice(head);
        if !tail.is_empty() {
            out.extend_from_slice(tail);
        }
    }

    /// Copy `[start_sample, end_sample)` into a freshly allocated `Vec<i16>`.
    pub fn copy_range_vec(&self, start_sample: u64, end_sample: u64) -> Vec<i16> {
        let (head, tail) = self.slices_from(start_sample, end_sample);
        let mut out = Vec::with_capacity(head.len() + tail.len());
        out.extend_from_slice(head);
        if !tail.is_empty() {
            out.extend_from_slice(tail);
        }
        out
    }

    /// Compute linear RMS over `(head, tail)` zero-copy slices without allocating.
    #[inline]
    pub fn range_rms_linear(&self, start_sample: u64, end_sample: u64) -> f64 {
        let (head, tail) = self.slices_from(start_sample, end_sample);
        let total = head.len() + tail.len();
        if total == 0 {
            return 0.0;
        }
        let mut acc = 0.0_f64;
        for &s in head.iter().chain(tail.iter()) {
            let v = (s as f64) / 32768.0;
            acc += v * v;
        }
        (acc / total as f64).sqrt()
    }

    /// Reset write cursor and all 5 consumer cursors to zero without reallocating.
    pub fn reset(&mut self) {
        self.write_idx.store(0, Ordering::Release);
        self.cursors = [0; NUM_RING_CURSORS];
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wraparound_zero_copy_slices_and_preroll_rewind() {
        // Test 1: default ring buffer constants (262,144 × i16 = 512 KB, power of two).
        let mut big = AudioRingBuffer::new();
        assert_eq!(big.capacity(), 262_144);
        assert!(big.capacity().is_power_of_two());
        assert_eq!(big.capacity() * std::mem::size_of::<i16>(), 524_288);
        let ptr_before = big.backing_ptr();

        // Push 16,000 samples (1 s) and verify O(1) 300 ms pre-roll rewind = 4,800 samples.
        let onset_chunk = vec![7_i16; 10_000];
        big.push(&onset_chunk);
        assert_eq!(big.rewind_preroll_300ms(10_000), 10_000 - PRE_ROLL_300MS_SAMPLES as u64);
        assert_eq!(big.rewind_preroll_300ms(2_000), 0);

        // Drive past capacity to force full wraparound across the 262,144 boundary.
        let block = vec![42_i16; 4_096];
        for _ in 0..64 {
            big.push(&block);
        }
        assert_eq!(big.backing_ptr(), ptr_before, "backing buffer must never reallocate");
        assert!(big.write_cursor() > big.capacity() as u64);

        // Verify zero-copy (head, tail) wraparound slices on a small 16-sample ring.
        let mut ring = AudioRingBuffer::with_capacity_pow2(16).unwrap();
        let first: Vec<i16> = (0..12).collect();
        ring.push(&first);
        ring.set_cursor(RingCursorKind::Silero, 8);
        ring.set_cursor(RingCursorKind::SmartTurn, 4);
        ring.set_cursor(RingCursorKind::SpeakerGate, 6);
        ring.set_cursor(RingCursorKind::PrimaryStt, 10);
        ring.set_cursor(RingCursorKind::EarlybirdSidecar, 11);

        // Wrap past index 16: push [12..20]. Backing holds [16,17,18,19, 4,5,6,7, 8,9,10,11, 12,13,14,15].
        let second: Vec<i16> = (12..20).collect();
        ring.push(&second);
        assert_eq!(ring.write_cursor(), 20);
        assert_eq!(ring.oldest_available_sample(), 4);

        // Wrapped read [10, 20): head = [10,11,12,13,14,15], tail = [16,17,18,19].
        let (head, tail) = ring.slices_from(10, 20);
        assert_eq!(head, &[10, 11, 12, 13, 14, 15]);
        assert_eq!(tail, &[16, 17, 18, 19]);

        // Verify 5 independent cursors did not interfere with each other.
        let (s_h, s_t) = ring.cursor_unread_slices(RingCursorKind::Silero);
        assert_eq!([s_h, s_t].concat(), (8..20).collect::<Vec<i16>>());
        let (p_h, p_t) = ring.cursor_unread_slices(RingCursorKind::PrimaryStt);
        assert_eq!([p_h, p_t].concat(), (10..20).collect::<Vec<i16>>());
        let (e_h, e_t) = ring.cursor_unread_slices(RingCursorKind::EarlybirdSidecar);
        assert_eq!([e_h, e_t].concat(), (11..20).collect::<Vec<i16>>());
        let (st_h, st_t) = ring.cursor_unread_slices(RingCursorKind::SmartTurn);
        assert_eq!([st_h, st_t].concat(), (4..20).collect::<Vec<i16>>());
        let (sg_h, sg_t) = ring.cursor_unread_slices(RingCursorKind::SpeakerGate);
        assert_eq!([sg_h, sg_t].concat(), (6..20).collect::<Vec<i16>>());

        // Advance one cursor without moving any other.
        assert_eq!(ring.advance_cursor(RingCursorKind::Silero, 4), 12);
        assert_eq!(ring.cursor(RingCursorKind::PrimaryStt), 10);

        // Trailing slice wraps cleanly with zero copies into reusable scratch buffer.
        let (tr_h, tr_t) = ring.trailing_slices(6);
        assert_eq!(tr_h, &[14, 15]);
        assert_eq!(tr_t, &[16, 17, 18, 19]);

        // copy_range_into reuses caller buffer with zero reallocation.
        let mut scratch = Vec::with_capacity(32);
        let scratch_ptr = scratch.as_ptr();
        ring.copy_range_into(10, 20, &mut scratch);
        assert_eq!(scratch, (10..20).collect::<Vec<i16>>());
        assert_eq!(scratch.as_ptr(), scratch_ptr);

        // Pushing > capacity retains only the newest `capacity` samples cleanly.
        let huge: Vec<i16> = (100..124).collect();
        ring.push(&huge);
        assert_eq!(ring.write_cursor(), 44);
        assert_eq!(ring.oldest_available_sample(), 28);
        let (lh, lt) = ring.trailing_slices(16);
        assert_eq!([lh, lt].concat(), (108..124).collect::<Vec<i16>>());
    }
}
