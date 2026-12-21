//! 30-60 Hz local changed-frame ring buffer, perceptual diff & keyframe picker,
//! duplex cloud bridge, and bounded `FrameRing` (port of `ring_buffer.py` & `ring.py`).
//!
//! Architecture patterns enforced:
//! - Pattern 1: Structured Error Taxonomy (`CaptureError`)
//! - Pattern 5: Single `RingBufferConfig` struct with defaults, bounds, and `validate()`
//! - Pattern 12: Ingress Data Integrity Guards (NaN/Infinity, dimension, buffer size checks)
//! - Pattern 30: Bounded `VecDeque` ring buffer with exact frame count AND RAM byte cap

use crate::display_surfaces::DisplayGeometry;
use crate::errors::{require_finite, CaptureError, CaptureErrorCode};
use crate::{
    decide_click_retry, measure_change_bytes, select_resolution, CapturePolicyData,
    ClickRetryRequest, RawDiffResult, ResolutionSpec, RetryDecision, SelectResolutionRequest,
};
use base64::Engine;
use image::codecs::jpeg::JpegEncoder;
use image::ExtendedColorType;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

pub const PRIORITY_UNCHANGED: i8 = -1;
pub const PRIORITY_HEARTBEAT: i8 = 0;
pub const PRIORITY_BASELINE_REVERT: i8 = 1;
pub const PRIORITY_CHANGE: i8 = 2;

/// Default hard RAM cap for buffered local frames (64 MiB).
pub const DEFAULT_MAX_RAM_BYTES: usize = 64 * 1024 * 1024;
/// Maximum thumbnail pixel budget to prevent overflow/OOM (4M pixels).
pub const MAX_THUMB_PIXELS: usize = 4_194_304;
/// Grace window waiting for `captured` metadata after JPEG arrival (`ring.py`).
pub const META_GRACE_S: f64 = 0.05;

/// Normalized 0..1000 bounding box for changed regions.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct NormalizedBox {
    pub x1: f64,
    pub y1: f64,
    pub x2: f64,
    pub y2: f64,
}

impl NormalizedBox {
    pub fn as_array(&self) -> [f64; 4] {
        [self.x1, self.y1, self.x2, self.y2]
    }
}

/// Dual-metric visual change measurement between two local thumbnails.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ChangeMetrics {
    pub mean_diff: f64,
    pub peak_diff: f64,
    pub changed_fraction: f64,
    pub changed_pixels: u32,
    pub changed: bool,
    pub changed_box: Option<NormalizedBox>,
    pub dhash: u64,
    pub dhash_hamming: u32,
}

impl From<RawDiffResult> for ChangeMetrics {
    fn from(r: RawDiffResult) -> Self {
        let changed_box = if r.has_box != 0 {
            Some(NormalizedBox {
                x1: r.box_x1,
                y1: r.box_y1,
                x2: r.box_x2,
                y2: r.box_y2,
            })
        } else {
            None
        };
        Self {
            mean_diff: r.mean_diff,
            peak_diff: r.peak_diff,
            changed_fraction: r.changed_fraction,
            changed_pixels: r.changed_pixels,
            changed: r.changed != 0,
            changed_box,
            dhash: r.dhash_curr,
            dhash_hamming: r.dhash_hamming,
        }
    }
}

/// Bilinear downsample an 8-bit grayscale image to `(dst_w, dst_h)` (zero external deps).
pub fn resize_grayscale_bilinear(
    src: &[u8],
    src_w: usize,
    src_h: usize,
    dst_w: usize,
    dst_h: usize,
) -> Result<Vec<u8>, CaptureError> {
    if src_w == 0 || src_h == 0 || dst_w == 0 || dst_h == 0 {
        return Err(CaptureError::new(
            CaptureErrorCode::InvalidDimensions,
            "invalid_dimensions",
            format!("dimensions must be > 0, got src={src_w}x{src_h} dst={dst_w}x{dst_h}"),
        ));
    }
    let expected = src_w.checked_mul(src_h).ok_or_else(|| {
        CaptureError::new(
            CaptureErrorCode::InvalidDimensions,
            "dimension_overflow",
            "source dimensions overflow usize",
        )
    })?;
    if src.len() != expected {
        return Err(CaptureError::new(
            CaptureErrorCode::PixelBufferMismatch,
            "pixel_buffer_mismatch",
            format!("expected {expected} grayscale bytes, got {}", src.len()),
        ));
    }
    let dst_total = dst_w.checked_mul(dst_h).ok_or_else(|| {
        CaptureError::new(
            CaptureErrorCode::InvalidDimensions,
            "dimension_overflow",
            "destination dimensions overflow usize",
        )
    })?;
    if dst_total > MAX_THUMB_PIXELS {
        return Err(CaptureError::new(
            CaptureErrorCode::InvalidDimensions,
            "thumb_pixel_budget_exceeded",
            format!("destination pixels {dst_total} exceed max {MAX_THUMB_PIXELS}"),
        ));
    }
    if src_w == dst_w && src_h == dst_h {
        return Ok(src.to_vec());
    }
    let mut out = vec![0u8; dst_total];
    let x_ratio = (src_w as f64) / (dst_w as f64);
    let y_ratio = (src_h as f64) / (dst_h as f64);
    for dy in 0..dst_h {
        let sy = ((dy as f64 + 0.5) * y_ratio - 0.5).clamp(0.0, (src_h - 1) as f64);
        let y0 = sy.floor() as usize;
        let y1 = (y0 + 1).min(src_h - 1);
        let fy = sy - (y0 as f64);
        let row0 = y0 * src_w;
        let row1 = y1 * src_w;
        for dx in 0..dst_w {
            let sx = ((dx as f64 + 0.5) * x_ratio - 0.5).clamp(0.0, (src_w - 1) as f64);
            let x0 = sx.floor() as usize;
            let x1 = (x0 + 1).min(src_w - 1);
            let fx = sx - (x0 as f64);
            let p00 = src[row0 + x0] as f64;
            let p10 = src[row0 + x1] as f64;
            let p01 = src[row1 + x0] as f64;
            let p11 = src[row1 + x1] as f64;
            let top = p00 + (p10 - p00) * fx;
            let bot = p01 + (p11 - p01) * fx;
            let val = (top + (bot - top) * fy).round().clamp(0.0, 255.0);
            out[dy * dst_w + dx] = val as u8;
        }
    }
    Ok(out)
}

/// Downscale an 8-bit grayscale frame so its longest edge is `<= max_edge` (port of `gate.py#downscale`).
pub fn downscale_grayscale(
    src: &[u8],
    src_w: usize,
    src_h: usize,
    max_edge: usize,
) -> Result<(Vec<u8>, usize, usize), CaptureError> {
    if src_w == 0 || src_h == 0 || max_edge == 0 {
        return Err(CaptureError::new(
            CaptureErrorCode::InvalidDimensions,
            "invalid_dimensions",
            format!("downscale requires positive dims and max_edge, got {src_w}x{src_h} max_edge={max_edge}"),
        ));
    }
    let longest = src_w.max(src_h);
    if longest <= max_edge {
        let expected = src_w.checked_mul(src_h).ok_or_else(|| {
            CaptureError::new(
                CaptureErrorCode::InvalidDimensions,
                "dimension_overflow",
                "source dimensions overflow usize",
            )
        })?;
        if src.len() != expected {
            return Err(CaptureError::new(
                CaptureErrorCode::PixelBufferMismatch,
                "pixel_buffer_mismatch",
                format!("expected {expected} grayscale bytes, got {}", src.len()),
            ));
        }
        return Ok((src.to_vec(), src_w, src_h));
    }
    let ratio = (max_edge as f64) / (longest as f64);
    let dst_w = ((src_w as f64 * ratio).round() as usize).max(1);
    let dst_h = ((src_h as f64 * ratio).round() as usize).max(1);
    let resized = resize_grayscale_bilinear(src, src_w, src_h, dst_w, dst_h)?;
    Ok((resized, dst_w, dst_h))
}

/// Pure-Rust baseline JPEG encoder for 8-bit grayscale frames (port of `gate.py#encode_jpeg`).
pub fn encode_jpeg_grayscale(
    pixels: &[u8],
    width: usize,
    height: usize,
    jpeg_quality: u8,
) -> Result<Vec<u8>, CaptureError> {
    let expected = width.checked_mul(height).ok_or_else(|| {
        CaptureError::new(
            CaptureErrorCode::InvalidDimensions,
            "dimension_overflow",
            "jpeg dimensions overflow usize",
        )
    })?;
    if width == 0 || height == 0 || width > u32::MAX as usize || height > u32::MAX as usize {
        return Err(CaptureError::new(
            CaptureErrorCode::InvalidDimensions,
            "invalid_jpeg_dimensions",
            format!("invalid JPEG dimensions {width}x{height}"),
        ));
    }
    if pixels.len() != expected {
        return Err(CaptureError::new(
            CaptureErrorCode::PixelBufferMismatch,
            "pixel_buffer_mismatch",
            format!("expected {expected} grayscale bytes for JPEG encode, got {}", pixels.len()),
        ));
    }
    let quality = jpeg_quality.clamp(1, 100);
    let mut out = Vec::new();
    let mut encoder = JpegEncoder::new_with_quality(&mut out, quality);
    encoder
        .encode(pixels, width as u32, height as u32, ExtendedColorType::L8)
        .map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::SerializationError,
                "jpeg_encode_failed",
                format!("JPEG encode failed: {e}"),
            )
        })?;
    Ok(out)
}

/// Pattern 5: Single validated configuration struct for `ChangedFrameRingBuffer`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RingBufferConfig {
    #[serde(default = "default_min_sample_hz")]
    pub min_sample_hz: f64,
    #[serde(default = "default_sample_hz")]
    pub sample_hz: f64,
    #[serde(default = "default_max_sample_hz")]
    pub max_sample_hz: f64,
    #[serde(default = "default_cloud_min_fps")]
    pub cloud_min_fps: f64,
    #[serde(default = "default_cloud_fps")]
    pub cloud_fps: f64,
    #[serde(default = "default_cloud_max_fps")]
    pub cloud_max_fps: f64,
    #[serde(default = "default_capacity")]
    pub capacity_frames: usize,
    #[serde(default = "default_max_ram_bytes")]
    pub max_ram_bytes: usize,
    #[serde(default = "default_thumb_size")]
    pub thumb_size: [usize; 2],
    #[serde(default = "default_mean_threshold")]
    pub change_threshold_mean: f64,
    #[serde(default = "default_peak_threshold")]
    pub change_threshold_peak: f64,
    #[serde(default = "default_min_changed_fraction")]
    pub changed_pixel_fraction_min: f64,
    #[serde(default = "default_min_event_gap_ms")]
    pub min_event_gap_ms: f64,
    #[serde(default = "default_max_coalesce_window_ms")]
    pub max_coalesce_window_ms: f64,
    #[serde(default = "default_baseline_settle_s")]
    pub baseline_settle_s: f64,
    #[serde(default = "default_heartbeat_s")]
    pub heartbeat_s: f64,
    #[serde(default = "default_max_pending_keyframes")]
    pub max_pending_keyframes: usize,
    #[serde(default = "default_norm_min")]
    pub norm_min: f64,
    #[serde(default = "default_norm_max")]
    pub norm_max: f64,
}

fn default_min_sample_hz() -> f64 { 30.0 }
fn default_sample_hz() -> f64 { 30.0 }
fn default_max_sample_hz() -> f64 { 60.0 }
fn default_cloud_min_fps() -> f64 { 1.0 }
fn default_cloud_fps() -> f64 { 2.0 }
fn default_cloud_max_fps() -> f64 { 2.0 }
fn default_capacity() -> usize { 180 }
fn default_max_ram_bytes() -> usize { DEFAULT_MAX_RAM_BYTES }
fn default_thumb_size() -> [usize; 2] { [96, 60] }
fn default_mean_threshold() -> f64 { 1.5 }
fn default_peak_threshold() -> f64 { 18.0 }
fn default_min_changed_fraction() -> f64 { 0.0005 }
fn default_min_event_gap_ms() -> f64 { 50.0 }
fn default_max_coalesce_window_ms() -> f64 { 180.0 }
fn default_baseline_settle_s() -> f64 { 1.0 }
fn default_heartbeat_s() -> f64 { 2.0 }
fn default_max_pending_keyframes() -> usize { 32 }
fn default_norm_min() -> f64 { 0.0 }
fn default_norm_max() -> f64 { 1000.0 }

impl Default for RingBufferConfig {
    fn default() -> Self {
        Self {
            min_sample_hz: default_min_sample_hz(),
            sample_hz: default_sample_hz(),
            max_sample_hz: default_max_sample_hz(),
            cloud_min_fps: default_cloud_min_fps(),
            cloud_fps: default_cloud_fps(),
            cloud_max_fps: default_cloud_max_fps(),
            capacity_frames: default_capacity(),
            max_ram_bytes: default_max_ram_bytes(),
            thumb_size: default_thumb_size(),
            change_threshold_mean: default_mean_threshold(),
            change_threshold_peak: default_peak_threshold(),
            changed_pixel_fraction_min: default_min_changed_fraction(),
            min_event_gap_ms: default_min_event_gap_ms(),
            max_coalesce_window_ms: default_max_coalesce_window_ms(),
            baseline_settle_s: default_baseline_settle_s(),
            heartbeat_s: default_heartbeat_s(),
            max_pending_keyframes: default_max_pending_keyframes(),
            norm_min: default_norm_min(),
            norm_max: default_norm_max(),
        }
    }
}

impl RingBufferConfig {
    /// Pattern 5: Boot-time bounds validation for all ring buffer tunables.
    pub fn validate(&self) -> Result<(), CaptureError> {
        require_finite(self.min_sample_hz, "min_sample_hz")?;
        require_finite(self.sample_hz, "sample_hz")?;
        require_finite(self.max_sample_hz, "max_sample_hz")?;
        if self.min_sample_hz <= 0.0 || self.min_sample_hz > self.max_sample_hz {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidConfig,
                "invalid_sample_hz_bounds",
                format!(
                    "sample_hz bounds [{}, {}] invalid",
                    self.min_sample_hz, self.max_sample_hz
                ),
            ));
        }
        if self.sample_hz < self.min_sample_hz || self.sample_hz > self.max_sample_hz {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidConfig,
                "sample_hz_out_of_range",
                format!(
                    "sample_hz={} outside supported [{}, {}] Hz range",
                    self.sample_hz, self.min_sample_hz, self.max_sample_hz
                ),
            ));
        }

        require_finite(self.cloud_min_fps, "cloud_min_fps")?;
        require_finite(self.cloud_fps, "cloud_fps")?;
        require_finite(self.cloud_max_fps, "cloud_max_fps")?;
        if self.cloud_min_fps <= 0.0 || self.cloud_min_fps > self.cloud_max_fps {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidConfig,
                "invalid_cloud_fps_bounds",
                format!(
                    "cloud_fps bounds [{}, {}] invalid",
                    self.cloud_min_fps, self.cloud_max_fps
                ),
            ));
        }
        if self.cloud_fps < self.cloud_min_fps || self.cloud_fps > self.cloud_max_fps {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidConfig,
                "cloud_fps_out_of_range",
                format!(
                    "cloud_fps={} outside supported [{}, {}] FPS range",
                    self.cloud_fps, self.cloud_min_fps, self.cloud_max_fps
                ),
            ));
        }

        if self.capacity_frames < 1 {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidConfig,
                "invalid_capacity",
                format!("capacity_frames must be >= 1, got {}", self.capacity_frames),
            ));
        }
        if self.max_ram_bytes < 1024 {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidConfig,
                "invalid_max_ram_bytes",
                format!("max_ram_bytes must be >= 1024, got {}", self.max_ram_bytes),
            ));
        }
        if self.thumb_size[0] == 0 || self.thumb_size[1] == 0 {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidDimensions,
                "invalid_thumb_size",
                format!(
                    "thumb_size must be positive, got {}x{}",
                    self.thumb_size[0], self.thumb_size[1]
                ),
            ));
        }
        match self.thumb_size[0].checked_mul(self.thumb_size[1]) {
            Some(px) if px <= MAX_THUMB_PIXELS => {}
            _ => {
                return Err(CaptureError::new(
                    CaptureErrorCode::InvalidDimensions,
                    "thumb_size_overflow",
                    format!(
                        "thumb_size {}x{} exceeds pixel budget {MAX_THUMB_PIXELS}",
                        self.thumb_size[0], self.thumb_size[1]
                    ),
                ));
            }
        }
        if self.max_pending_keyframes < 1 {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidConfig,
                "invalid_max_pending_keyframes",
                "max_pending_keyframes must be >= 1",
            ));
        }
        require_finite(self.change_threshold_mean, "change_threshold_mean")?;
        require_finite(self.change_threshold_peak, "change_threshold_peak")?;
        require_finite(self.changed_pixel_fraction_min, "changed_pixel_fraction_min")?;
        require_finite(self.min_event_gap_ms, "min_event_gap_ms")?;
        require_finite(self.max_coalesce_window_ms, "max_coalesce_window_ms")?;
        require_finite(self.baseline_settle_s, "baseline_settle_s")?;
        require_finite(self.heartbeat_s, "heartbeat_s")?;
        require_finite(self.norm_min, "norm_min")?;
        require_finite(self.norm_max, "norm_max")?;
        if self.norm_max <= self.norm_min {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidRange,
                "invalid_norm_range",
                format!("norm range [{}, {}] invalid", self.norm_min, self.norm_max),
            ));
        }
        if self.min_event_gap_ms < 0.0
            || self.max_coalesce_window_ms < 0.0
            || self.baseline_settle_s < 0.0
            || self.heartbeat_s <= 0.0
        {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidConfig,
                "invalid_timing_bounds",
                "timing thresholds must be non-negative (and heartbeat_s > 0)",
            ));
        }
        Ok(())
    }
}

/// One frame observed by the local 30-60 Hz ring buffer (lazy JPEG encode).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BufferedFrame {
    pub seq: u64,
    pub t: f64,
    pub width: usize,
    pub height: usize,
    /// Optional raw payload bytes (grayscale or pre-encoded bytes) held lazily until emit.
    #[serde(skip_serializing_if = "Vec::is_empty", default)]
    pub raw_bytes: Vec<u8>,
    /// Thumbnail grayscale bytes used for O(1) change comparisons.
    #[serde(skip_serializing_if = "Vec::is_empty", default)]
    pub thumb_bytes: Vec<u8>,
    pub metrics: ChangeMetrics,
    pub reason: String,
    pub priority: i8,
    pub display: Option<DisplayGeometry>,
    pub resolution_tier: String,
    #[serde(default)]
    pub meta: BTreeMap<String, serde_json::Value>,
}

impl BufferedFrame {
    /// Approximate memory footprint in bytes for Pattern 30 RAM cap accounting.
    pub fn approx_bytes(&self) -> usize {
        self.raw_bytes.len() + self.thumb_bytes.len() + 256
    }

    /// Lazily downscale (to `max_edge`) and pure-Rust JPEG-encode this buffered frame into an `EmittedFrame`
    /// (full parity with `ring_buffer.py#BufferedFrame.to_frame`).
    pub fn to_emitted_frame(
        &self,
        max_edge: Option<usize>,
        jpeg_quality: u8,
        emitted_t: Option<f64>,
    ) -> Result<EmittedFrame, CaptureError> {
        let (img_bytes, out_w, out_h) = match max_edge {
            Some(edge) => downscale_grayscale(&self.raw_bytes, self.width, self.height, edge)?,
            None => (self.raw_bytes.clone(), self.width, self.height),
        };
        let jpeg = encode_jpeg_grayscale(&img_bytes, out_w, out_h, jpeg_quality)?;
        let mut meta = self.meta.clone();
        meta.insert("captured_t".into(), serde_json::json!(self.t));
        meta.insert("ring_seq".into(), serde_json::json!(self.seq));
        meta.insert("reason".into(), serde_json::json!(self.reason));
        meta.insert("priority".into(), serde_json::json!(self.priority));
        meta.insert(
            "resolution_tier".into(),
            serde_json::json!(self.resolution_tier),
        );
        meta.insert("mean_diff".into(), serde_json::json!(self.metrics.mean_diff));
        meta.insert("peak_diff".into(), serde_json::json!(self.metrics.peak_diff));
        meta.insert(
            "changed_fraction".into(),
            serde_json::json!(self.metrics.changed_fraction),
        );
        if let Some(b) = self.metrics.changed_box {
            meta.insert("changed_box".into(), serde_json::json!(b.as_array()));
        }
        if let Some(et) = emitted_t {
            let lat_ms = ((et - self.t).max(0.0) * 1000.0 * 100.0).round() / 100.0;
            meta.insert("emitted_t".into(), serde_json::json!(et));
            meta.insert("dispatch_latency_ms".into(), serde_json::json!(lat_ms));
        }
        Ok(EmittedFrame {
            jpeg,
            width: out_w,
            height: out_h,
            t: self.t,
            seq: self.seq,
            display: self.display.clone(),
            changed: self.priority >= PRIORITY_BASELINE_REVERT,
            diff: (self.metrics.mean_diff * 100.0).round() / 100.0,
            label: String::new(),
            meta,
        })
    }
}

/// Emitted JPEG-encoded frame matching `types.py#Frame` for `FrameRing` and cloud dispatch.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EmittedFrame {
    #[serde(default, alias = "payload")]
    pub jpeg: Vec<u8>,
    pub width: usize,
    pub height: usize,
    pub t: f64,
    pub seq: u64,
    pub display: Option<DisplayGeometry>,
    pub changed: bool,
    pub diff: f64,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub meta: BTreeMap<String, serde_json::Value>,
}

impl EmittedFrame {
    pub fn mime(&self) -> &'static str {
        "image/jpeg"
    }

    pub fn b64(&self) -> String {
        base64::engine::general_purpose::STANDARD.encode(&self.jpeg)
    }

    pub fn data_url(&self) -> String {
        format!("data:{};base64,{}", self.mime(), self.b64())
    }
}

/// Cumulative counters for `ChangedFrameRingBuffer`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RingBufferStats {
    pub ingested: u64,
    pub changed_events: u64,
    pub coalesced: u64,
    pub baseline_reverts: u64,
    pub heartbeats: u64,
    pub keyframes_queued: u64,
    pub keyframes_emitted: u64,
    pub dropped_keyframes: u64,
    pub ram_evictions: u64,
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct BurstScore(u32, f64, f64);

impl BurstScore {
    fn ge(&self, other: &Self) -> bool {
        if self.0 != other.0 {
            return self.0 > other.0;
        }
        if (self.1 - other.1).abs() > f64::EPSILON {
            return self.1 > other.1;
        }
        self.2 >= other.2
    }
}

/// 30-60 Hz local changed-frame ring buffer and 1-2 FPS duplex cloud keyframe picker.
pub struct ChangedFrameRingBuffer {
    config: RingBufferConfig,
    ring: VecDeque<BufferedFrame>,
    ring_bytes: usize,
    pending: Vec<BufferedFrame>,
    seq: u64,
    last_thumb: Option<Vec<u8>>,
    baseline_thumb: Option<Vec<u8>>,
    steady_since_t: Option<f64>,
    active_burst_start_t: Option<f64>,
    burst_anchor_thumb: Option<Vec<u8>>,
    burst_peak_score: Option<BurstScore>,
    last_cloud_emit_t: Option<f64>,
    pub stats: RingBufferStats,
}

impl ChangedFrameRingBuffer {
    pub fn new(config: RingBufferConfig) -> Result<Self, CaptureError> {
        config.validate()?;
        let cap = config.capacity_frames;
        Ok(Self {
            config,
            ring: VecDeque::with_capacity(cap),
            ring_bytes: 0,
            pending: Vec::new(),
            seq: 0,
            last_thumb: None,
            baseline_thumb: None,
            steady_since_t: None,
            active_burst_start_t: None,
            burst_anchor_thumb: None,
            burst_peak_score: None,
            last_cloud_emit_t: None,
            stats: RingBufferStats::default(),
        })
    }

    pub fn config(&self) -> &RingBufferConfig {
        &self.config
    }

    pub fn sample_period_s(&self) -> f64 {
        1.0 / self.config.sample_hz
    }

    pub fn cloud_interval_s(&self) -> f64 {
        1.0 / self.config.cloud_fps
    }

    pub fn current_ram_bytes(&self) -> usize {
        self.ring_bytes
    }

    pub fn len(&self) -> usize {
        self.ring.len()
    }

    pub fn is_empty(&self) -> bool {
        self.ring.is_empty()
    }

    pub fn reset(&mut self) {
        self.ring.clear();
        self.ring_bytes = 0;
        self.pending.clear();
        self.seq = 0;
        self.last_thumb = None;
        self.baseline_thumb = None;
        self.steady_since_t = None;
        self.active_burst_start_t = None;
        self.burst_anchor_thumb = None;
        self.burst_peak_score = None;
        self.last_cloud_emit_t = None;
        self.stats = RingBufferStats::default();
    }

    fn push_ring_bounded(&mut self, entry: BufferedFrame) {
        let entry_bytes = entry.approx_bytes();
        while self.ring.len() >= self.config.capacity_frames {
            if let Some(evicted) = self.ring.pop_front() {
                self.ring_bytes = self.ring_bytes.saturating_sub(evicted.approx_bytes());
            }
        }
        while !self.ring.is_empty() && self.ring_bytes + entry_bytes > self.config.max_ram_bytes {
            if let Some(evicted) = self.ring.pop_front() {
                self.ring_bytes = self.ring_bytes.saturating_sub(evicted.approx_bytes());
                self.stats.ram_evictions += 1;
            }
        }
        self.ring_bytes += entry_bytes;
        self.ring.push_back(entry);
    }

    fn measure_thumbs(&self, prev: Option<&[u8]>, curr: &[u8]) -> ChangeMetrics {
        let raw = measure_change_bytes(
            prev,
            curr,
            self.config.thumb_size[0],
            self.config.thumb_size[1],
            self.config.change_threshold_mean,
            self.config.change_threshold_peak,
            self.config.changed_pixel_fraction_min,
            self.config.norm_min,
            self.config.norm_max,
        );
        ChangeMetrics::from(raw)
    }

    fn is_same_as_baseline(&self, thumb: &[u8]) -> bool {
        let Some(ref base) = self.baseline_thumb else {
            return false;
        };
        !self.measure_thumbs(Some(base), thumb).changed
    }

    fn burst_score(&self, entry: &BufferedFrame) -> BurstScore {
        let m = match self.burst_anchor_thumb {
            None => entry.metrics.clone(),
            Some(ref anchor) => self.measure_thumbs(Some(anchor), &entry.thumb_bytes),
        };
        BurstScore(m.changed_pixels, m.peak_diff, m.mean_diff)
    }

    fn enqueue(&mut self, entry: BufferedFrame, pre_thumb: Option<Vec<u8>>) {
        if entry.priority == PRIORITY_BASELINE_REVERT {
            for idx in (0..self.pending.len()).rev() {
                if self.pending[idx].priority == PRIORITY_BASELINE_REVERT {
                    self.pending[idx] = entry;
                    self.stats.coalesced += 1;
                    return;
                }
            }
        }

        if let Some(prev) = self.pending.last() {
            if prev.priority == entry.priority
                && prev.reason != "initial"
                && entry.reason != "initial"
            {
                let gap_ms = (entry.t - prev.t) * 1000.0;
                let burst_start = self.active_burst_start_t.unwrap_or(prev.t);
                let burst_span_ms = (entry.t - burst_start) * 1000.0;
                if gap_ms >= 0.0
                    && gap_ms < self.config.min_event_gap_ms
                    && burst_span_ms <= self.config.max_coalesce_window_ms
                {
                    let prev_score = self
                        .burst_peak_score
                        .unwrap_or_else(|| self.burst_score(prev));
                    let curr_score = self.burst_score(&entry);
                    if curr_score.ge(&prev_score) {
                        if let Some(slot) = self.pending.last_mut() {
                            *slot = entry;
                        }
                        self.burst_peak_score = Some(curr_score);
                    }
                    self.stats.coalesced += 1;
                    return;
                }
            }
        }

        if self.pending.len() >= self.config.max_pending_keyframes {
            let drop_idx = self
                .pending
                .iter()
                .position(|item| item.priority < entry.priority)
                .unwrap_or(0);
            self.pending.remove(drop_idx);
            self.stats.dropped_keyframes += 1;
        }

        if entry.reason != "initial" {
            self.active_burst_start_t = Some(entry.t);
            self.burst_anchor_thumb = pre_thumb;
            self.burst_peak_score = Some(self.burst_score(&entry));
        }
        self.pending.push(entry);
        self.stats.keyframes_queued += 1;
    }

    /// Ingest one local 8-bit grayscale frame captured at 30-60 Hz.
    #[allow(clippy::too_many_arguments)]
    pub fn ingest_grayscale(
        &mut self,
        gray_pixels: &[u8],
        width: usize,
        height: usize,
        t: f64,
        display: Option<DisplayGeometry>,
        resolution_tier: &str,
        meta: BTreeMap<String, serde_json::Value>,
    ) -> Result<BufferedFrame, CaptureError> {
        require_finite(t, "timestamp t")?;
        let thumb = resize_grayscale_bilinear(
            gray_pixels,
            width,
            height,
            self.config.thumb_size[0],
            self.config.thumb_size[1],
        )?;

        self.seq += 1;
        self.stats.ingested += 1;
        let pre_thumb = self.last_thumb.clone();
        let is_first = pre_thumb.is_none();
        let metrics = self.measure_thumbs(pre_thumb.as_deref(), &thumb);

        if is_first {
            self.last_thumb = Some(thumb.clone());
            self.baseline_thumb = Some(thumb.clone());
            self.steady_since_t = Some(t);
            let entry = BufferedFrame {
                seq: self.seq,
                t,
                width,
                height,
                raw_bytes: gray_pixels.to_vec(),
                thumb_bytes: thumb,
                metrics,
                reason: "initial".to_string(),
                priority: PRIORITY_CHANGE,
                display,
                resolution_tier: resolution_tier.to_string(),
                meta,
            };
            self.push_ring_bounded(entry.clone());
            self.enqueue(entry.clone(), None);
            return Ok(entry);
        }

        if !metrics.changed {
            match self.steady_since_t {
                None => self.steady_since_t = Some(t),
                Some(since) if (t - since) >= self.config.baseline_settle_s => {
                    self.baseline_thumb = Some(thumb.clone());
                }
                _ => {}
            }
            let entry = BufferedFrame {
                seq: self.seq,
                t,
                width,
                height,
                raw_bytes: gray_pixels.to_vec(),
                thumb_bytes: thumb,
                metrics,
                reason: "unchanged".to_string(),
                priority: PRIORITY_UNCHANGED,
                display,
                resolution_tier: resolution_tier.to_string(),
                meta,
            };
            self.push_ring_bounded(entry.clone());
            return Ok(entry);
        }

        self.last_thumb = Some(thumb.clone());
        self.steady_since_t = Some(t);
        let (reason, priority) = if self.is_same_as_baseline(&thumb) {
            self.stats.baseline_reverts += 1;
            ("baseline_revert".to_string(), PRIORITY_BASELINE_REVERT)
        } else {
            self.stats.changed_events += 1;
            ("change".to_string(), PRIORITY_CHANGE)
        };

        let entry = BufferedFrame {
            seq: self.seq,
            t,
            width,
            height,
            raw_bytes: gray_pixels.to_vec(),
            thumb_bytes: thumb,
            metrics,
            reason,
            priority,
            display,
            resolution_tier: resolution_tier.to_string(),
            meta,
        };
        self.push_ring_bounded(entry.clone());
        self.enqueue(entry.clone(), pre_thumb);
        Ok(entry)
    }

    pub fn recent_frames(&self, n: usize) -> Vec<BufferedFrame> {
        if n == 0 {
            return Vec::new();
        }
        let skip = self.ring.len().saturating_sub(n);
        self.ring.iter().skip(skip).cloned().collect()
    }

    pub fn pending_count(&self) -> usize {
        self.pending.len()
    }

    pub fn pending_keyframes(&self) -> Vec<BufferedFrame> {
        let mut out = self.pending.clone();
        out.sort_by(|a, b| {
            b.priority
                .cmp(&a.priority)
                .then_with(|| a.t.total_cmp(&b.t))
                .then_with(|| a.seq.cmp(&b.seq))
        });
        out
    }

    fn pop_best(&mut self) -> Option<BufferedFrame> {
        if self.pending.is_empty() {
            return None;
        }
        let mut best_idx = 0usize;
        for i in 1..self.pending.len() {
            if self.pending[i].priority > self.pending[best_idx].priority {
                best_idx = i;
            }
        }
        let chosen = self.pending.remove(best_idx);
        if chosen.priority >= PRIORITY_CHANGE {
            let ct = chosen.t;
            self.pending
                .retain(|item| !(item.priority < PRIORITY_CHANGE && item.t <= ct));
        }
        Some(chosen)
    }

    /// Pop the next keyframe due for a 1-2 FPS duplex cloud model at timestamp `now`.
    pub fn next_cloud_frame(
        &mut self,
        now: f64,
        allow_heartbeat: bool,
    ) -> Result<Option<BufferedFrame>, CaptureError> {
        require_finite(now, "now")?;
        if let Some(last_t) = self.last_cloud_emit_t {
            if (now - last_t) < self.cloud_interval_s() - 1e-9 {
                return Ok(None);
            }
        }

        let chosen = match self.pop_best() {
            Some(c) => c,
            None => {
                let heartbeat_due = allow_heartbeat
                    && !self.ring.is_empty()
                    && match self.last_cloud_emit_t {
                        None => true,
                        Some(last_t) => (now - last_t) >= self.config.heartbeat_s - 1e-9,
                    };
                if heartbeat_due {
                    let newest = self.ring.back().expect("ring non-empty").clone();
                    self.stats.heartbeats += 1;
                    BufferedFrame {
                        reason: "heartbeat".to_string(),
                        priority: PRIORITY_HEARTBEAT,
                        ..newest
                    }
                } else {
                    return Ok(None);
                }
            }
        };

        self.last_cloud_emit_t = Some(now);
        self.stats.keyframes_emitted += 1;
        Ok(Some(chosen))
    }

    /// Drain queued keyframes in priority-FIFO order without cloud FPS pacing.
    pub fn drain_keyframes(&mut self, max_items: Option<usize>) -> Vec<BufferedFrame> {
        let limit = max_items.unwrap_or(self.pending.len());
        let mut picked = Vec::with_capacity(limit.min(self.pending.len()));
        while picked.len() < limit {
            match self.pop_best() {
                Some(item) => {
                    self.stats.keyframes_emitted += 1;
                    picked.push(item);
                }
                None => break,
            }
        }
        picked
    }

    /// Emit the next due cloud keyframe and push it into an existing `FrameRing`.
    pub fn push_due_to_ring(
        &mut self,
        ring: &FrameRing,
        now: f64,
        max_edge: Option<usize>,
        jpeg_quality: u8,
        allow_heartbeat: bool,
    ) -> Result<Option<EmittedFrame>, CaptureError> {
        let Some(chosen) = self.next_cloud_frame(now, allow_heartbeat)? else {
            return Ok(None);
        };
        let emitted = chosen.to_emitted_frame(max_edge, jpeg_quality, Some(now))?;
        let pushed = ring.push(emitted, None);
        Ok(Some(pushed))
    }
}

struct FrameRingInner {
    capacity: usize,
    frames: VecDeque<EmittedFrame>,
    seq: u64,
    last_changed_t: Option<f64>,
    changes: u64,
}

/// Thread-safe bounded ring buffer of timestamped frames with `Condvar` waiting & `META_GRACE_S`
/// (full parity with `ring.py#FrameRing`).
#[derive(Clone)]
pub struct FrameRing {
    shared: Arc<(Mutex<FrameRingInner>, Condvar)>,
}

impl FrameRing {
    pub fn new(size: usize) -> Result<Self, CaptureError> {
        if size == 0 {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidConfig,
                "invalid_ring_size",
                "FrameRing size must be >= 1",
            ));
        }
        Ok(Self {
            shared: Arc::new((
                Mutex::new(FrameRingInner {
                    capacity: size,
                    frames: VecDeque::with_capacity(size),
                    seq: 0,
                    last_changed_t: None,
                    changes: 0,
                }),
                Condvar::new(),
            )),
        })
    }

    pub fn push(&self, mut frame: EmittedFrame, seq_override: Option<u64>) -> EmittedFrame {
        let (lock, cvar) = &*self.shared;
        let mut inner = lock.lock().unwrap_or_else(|e| e.into_inner());
        inner.seq = seq_override.unwrap_or(inner.seq + 1);
        frame.seq = inner.seq;
        if inner.frames.len() >= inner.capacity {
            inner.frames.pop_front();
        }
        if frame.changed {
            inner.last_changed_t = Some(frame.t);
            inner.changes += 1;
        }
        inner.frames.push_back(frame.clone());
        cvar.notify_all();
        frame
    }

    /// Update metadata on a kept frame in place and wake waiting readers (matches `ring.py#notify`).
    pub fn patch_frame_meta(
        &self,
        seq: u64,
        updates: BTreeMap<String, serde_json::Value>,
    ) -> bool {
        let (lock, cvar) = &*self.shared;
        let mut inner = lock.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(frame) = inner.frames.iter_mut().find(|f| f.seq == seq) {
            for (k, v) in updates {
                frame.meta.insert(k, v);
            }
            cvar.notify_all();
            return true;
        }
        false
    }

    /// Wake waiting readers after an in-place frame metadata update (port of `ring.py#notify`).
    pub fn notify(&self) {
        let (_, cvar) = &*self.shared;
        cvar.notify_all();
    }

    pub fn latest(&self, n: usize) -> Vec<EmittedFrame> {
        if n == 0 {
            return Vec::new();
        }
        let (lock, _) = &*self.shared;
        let inner = lock.lock().unwrap_or_else(|e| e.into_inner());
        let skip = inner.frames.len().saturating_sub(n);
        inner.frames.iter().skip(skip).cloned().collect()
    }

    pub fn newest(&self) -> Option<EmittedFrame> {
        let (lock, _) = &*self.shared;
        let inner = lock.lock().unwrap_or_else(|e| e.into_inner());
        inner.frames.back().cloned()
    }

    pub fn seq(&self) -> u64 {
        let (lock, _) = &*self.shared;
        lock.lock().unwrap_or_else(|e| e.into_inner()).seq
    }

    pub fn last_changed_t(&self) -> Option<f64> {
        let (lock, _) = &*self.shared;
        lock.lock().unwrap_or_else(|e| e.into_inner()).last_changed_t
    }

    pub fn changes(&self) -> u64 {
        let (lock, _) = &*self.shared;
        lock.lock().unwrap_or_else(|e| e.into_inner()).changes
    }

    pub fn changed_after(&self, t: f64) -> Option<EmittedFrame> {
        let (lock, _) = &*self.shared;
        let inner = lock.lock().unwrap_or_else(|e| e.into_inner());
        inner.frames.iter().find(|f| f.changed && f.t > t).cloned()
    }

    /// Find first changed frame showing the screen after `(t, client_t)` (port of `shows_after`).
    pub fn changed_showing_after(&self, t: f64, client_t: Option<f64>) -> Option<EmittedFrame> {
        let (lock, _) = &*self.shared;
        let inner = lock.lock().unwrap_or_else(|e| e.into_inner());
        inner
            .frames
            .iter()
            .find(|f| f.changed && shows_after(f, t, client_t))
            .cloned()
    }

    /// Block until a frame matches `predicate` or `timeout` elapses (port of `ring.py#wait_for`).
    pub fn wait_for<F>(&self, mut predicate: F, timeout: Duration) -> Option<EmittedFrame>
    where
        F: FnMut(&EmittedFrame) -> bool,
    {
        let (lock, cvar) = &*self.shared;
        let deadline = Instant::now() + timeout;
        let mut inner = lock.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            if let Some(found) = inner.frames.iter().find(|f| predicate(f)) {
                return Some(found.clone());
            }
            let now = Instant::now();
            if now >= deadline {
                return None;
            }
            let remaining = deadline.saturating_duration_since(now);
            let (guard, _) = cvar
                .wait_timeout(inner, remaining)
                .unwrap_or_else(|e| e.into_inner());
            inner = guard;
        }
    }

    /// Wait for the first frame in the ring (port of `ring.py#wait_first`).
    pub fn wait_first(&self, timeout: Duration) -> Option<EmittedFrame> {
        self.wait_for(|_| true, timeout)
    }

    /// Wait for the first changed frame showing the screen after an action, honoring `META_GRACE_S`
    /// when `client_t` is set and `captured` metadata has not yet arrived (port of `ring.py#wait_change_after`).
    pub fn wait_change_after(
        &self,
        t: f64,
        timeout: Duration,
        client_t: Option<f64>,
    ) -> Option<EmittedFrame> {
        let (lock, cvar) = &*self.shared;
        let deadline = Instant::now() + timeout;
        let grace = Duration::from_secs_f64(META_GRACE_S);
        let mut seen: HashMap<u64, Instant> = HashMap::new();
        let mut inner = lock.lock().unwrap_or_else(|e| e.into_inner());

        loop {
            let now = Instant::now();
            let mut next_grace_wake: Option<Instant> = None;

            for f in &inner.frames {
                if !(f.changed && shows_after(f, t, client_t)) {
                    continue;
                }
                let meta_ready = client_t.is_none()
                    || f.meta.contains_key("captured")
                    || f.meta
                        .get("meta_received")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false);
                if meta_ready {
                    return Some(f.clone());
                }
                let first_seen = *seen.entry(f.seq).or_insert(now);
                let grace_end = first_seen + grace;
                if now >= grace_end {
                    return Some(f.clone());
                }
                next_grace_wake = Some(match next_grace_wake {
                    None => grace_end,
                    Some(prev) => prev.min(grace_end),
                });
            }

            if now >= deadline {
                return None;
            }
            let target_wake = match next_grace_wake {
                Some(gw) => gw.min(deadline),
                None => deadline,
            };
            let wait_dur = target_wake.saturating_duration_since(now);
            let (guard, _) = cvar
                .wait_timeout(inner, wait_dur)
                .unwrap_or_else(|e| e.into_inner());
            inner = guard;
        }
    }
}

/// Port of `ring.py#shows_after`.
pub fn shows_after(frame: &EmittedFrame, t: f64, client_t: Option<f64>) -> bool {
    if let Some(ct) = client_t {
        if let Some(captured) = frame.meta.get("captured").and_then(|v| v.as_f64()) {
            return captured > ct;
        }
    }
    frame.t > t
}

/// Canonical bridge connecting 30-60 Hz local capture to 1-2 FPS duplex Live sessions.
pub struct DuplexFrameBridge {
    pub policy: CapturePolicyData,
    pub buffer: ChangedFrameRingBuffer,
    pub ring: Option<FrameRing>,
    resolution: ResolutionSpec,
}

impl DuplexFrameBridge {
    pub fn new(
        policy: CapturePolicyData,
        ring_config: RingBufferConfig,
        ring: Option<FrameRing>,
        resolution_mode: &str,
    ) -> Result<Self, CaptureError> {
        let buffer = ChangedFrameRingBuffer::new(ring_config)?;
        let resolution = select_resolution(&SelectResolutionRequest {
            policy: policy.clone(),
            mode: Some(resolution_mode.to_string()),
            task: None,
            annotate: false,
            detail: false,
            retry_attempt: 0,
        })
        .map_err(|msg| {
            CaptureError::new(
                CaptureErrorCode::UnknownResolutionMode,
                "unknown_resolution_mode",
                msg,
            )
        })?;
        Ok(Self {
            policy,
            buffer,
            ring,
            resolution,
        })
    }

    pub fn resolution(&self) -> &ResolutionSpec {
        &self.resolution
    }

    pub fn set_resolution(
        &mut self,
        mode: Option<String>,
        task: Option<String>,
        annotate: bool,
        detail: bool,
        retry_attempt: i64,
    ) -> Result<ResolutionSpec, CaptureError> {
        let spec = select_resolution(&SelectResolutionRequest {
            policy: self.policy.clone(),
            mode,
            task,
            annotate,
            detail,
            retry_attempt,
        })
        .map_err(|msg| {
            CaptureError::new(
                CaptureErrorCode::UnknownResolutionMode,
                "unknown_resolution_mode",
                msg,
            )
        })?;
        self.resolution = spec.clone();
        Ok(spec)
    }

    pub fn decide_click_retry(
        &mut self,
        failed_attempt: i64,
        failure_reason: &str,
        current_mode: Option<&str>,
    ) -> Result<RetryDecision, CaptureError> {
        let decision = decide_click_retry(&ClickRetryRequest {
            policy: self.policy.clone(),
            failed_attempt,
            failure_reason: failure_reason.to_string(),
            current_mode: current_mode.unwrap_or(&self.resolution.tier).to_string(),
        })
        .map_err(|msg| {
            CaptureError::new(
                CaptureErrorCode::InvalidRetryAttempt,
                "invalid_retry_attempt",
                msg,
            )
        })?;
        if decision.should_retry {
            self.resolution = decision.resolution.clone();
        }
        Ok(decision)
    }

    pub fn ingest_grayscale(
        &mut self,
        gray_pixels: &[u8],
        width: usize,
        height: usize,
        t: f64,
        display: Option<DisplayGeometry>,
        resolution_tier: Option<&str>,
        meta: BTreeMap<String, serde_json::Value>,
    ) -> Result<BufferedFrame, CaptureError> {
        let tier = resolution_tier.unwrap_or(&self.resolution.tier).to_string();
        self.buffer
            .ingest_grayscale(gray_pixels, width, height, t, display, &tier, meta)
    }

    pub fn next_duplex_frame(
        &mut self,
        now: f64,
        max_edge: Option<usize>,
        jpeg_quality: Option<u8>,
        allow_heartbeat: bool,
    ) -> Result<Option<EmittedFrame>, CaptureError> {
        let edge = max_edge.or_else(|| usize::try_from(self.resolution.max_edge_px).ok());
        let quality = jpeg_quality.unwrap_or_else(|| self.resolution.jpeg_quality.clamp(1, 100) as u8);
        if let Some(ref ring) = self.ring {
            return self
                .buffer
                .push_due_to_ring(ring, now, edge, quality, allow_heartbeat);
        }
        match self.buffer.next_cloud_frame(now, allow_heartbeat)? {
            Some(bf) => Ok(Some(bf.to_emitted_frame(edge, quality, Some(now))?)),
            None => Ok(None),
        }
    }
}
