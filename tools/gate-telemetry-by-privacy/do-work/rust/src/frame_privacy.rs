//! Fail-closed frame privacy guard for scoped single-app capture (port of `privacy.py`).
//!
//! Verifies that no captured frame exposes lit pixels outside the allowed window rectangles.
//! Fails closed when window geometry is unknown, tracks hold duration, and stays tripped
//! once a leak or hold-timeout occurs.

use crate::config::{FramePrivacyConfig, DEFAULT_LIT_THRESHOLD, DEFAULT_MAX_LIT_OUTSIDE, DEFAULT_RECT_PAD};
use crate::errors::{PrivacyGateError, PrivacyGateErrorCode};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, VecDeque};

/// Window rectangle `[x, y, w, h]`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowRect {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

impl WindowRect {
    pub fn from_array(r: [i32; 4]) -> Option<Self> {
        if r[2] > 0 && r[3] > 0 {
            Some(Self {
                x: r[0],
                y: r[1],
                w: r[2],
                h: r[3],
            })
        } else {
            None
        }
    }
}

/// Inclusive bounding box `(x0, y0, x1, y1)` matching PIL `ImageDraw.rectangle`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct BoxRect {
    pub x0: i32,
    pub y0: i32,
    pub x1: i32,
    pub y1: i32,
}

/// Decode JPEG bytes to 8-bit grayscale `(pixels, width, height)`.
pub fn decode_jpeg_to_gray(jpeg: &[u8]) -> Result<(Vec<u8>, u32, u32), PrivacyGateError> {
    if jpeg.is_empty() {
        return Err(PrivacyGateError::new(
            PrivacyGateErrorCode::InvalidImageData,
            "empty JPEG buffer",
        ));
    }
    let img = image::load_from_memory_with_format(jpeg, image::ImageFormat::Jpeg).map_err(|e| {
        PrivacyGateError::new(
            PrivacyGateErrorCode::InvalidImageData,
            format!("failed to decode JPEG: {e}"),
        )
    })?;
    let gray = img.to_luma8();
    let (w, h) = gray.dimensions();
    if w == 0 || h == 0 {
        return Err(PrivacyGateError::new(
            PrivacyGateErrorCode::InvalidDimensions,
            "decoded image has zero dimension",
        ));
    }
    Ok((gray.into_raw(), w, h))
}

/// Share of lit pixels (`> lit_threshold`) outside `box_rect` `(x0, y0, x1, y1)` in grayscale frame.
pub fn lit_outside_gray(
    gray: &[u8],
    width: u32,
    height: u32,
    box_rect: BoxRect,
    lit_threshold: u8,
) -> Result<f64, PrivacyGateError> {
    let w = width as usize;
    let h = height as usize;
    let total = w.checked_mul(h).ok_or_else(|| {
        PrivacyGateError::new(
            PrivacyGateErrorCode::InvalidDimensions,
            "image dimensions overflow",
        )
    })?;
    if total == 0 || gray.len() != total {
        return Err(PrivacyGateError::new(
            PrivacyGateErrorCode::InvalidImageData,
            format!("expected {total} grayscale bytes, got {}", gray.len()),
        ));
    }

    let ix0 = box_rect.x0.min(box_rect.x1);
    let ix1 = box_rect.x0.max(box_rect.x1);
    let iy0 = box_rect.y0.min(box_rect.y1);
    let iy1 = box_rect.y0.max(box_rect.y1);

    let clamped_w = ((ix1 as i64).min(width as i64 - 1) - (ix0 as i64).max(0) + 1).max(0) as u64;
    let clamped_h = ((iy1 as i64).min(height as i64 - 1) - (iy0 as i64).max(0) + 1).max(0) as u64;
    let inside = clamped_w.saturating_mul(clamped_h);
    let outside_denom = ((total as u64).saturating_sub(inside)).max(1);

    let mut lit_out: u64 = 0;
    for y in 0..h {
        let yi = y as i32;
        let in_y = yi >= iy0 && yi <= iy1;
        let row = y * w;
        for x in 0..w {
            let xi = x as i32;
            if in_y && xi >= ix0 && xi <= ix1 {
                continue;
            }
            if gray[row + x] > lit_threshold {
                lit_out += 1;
            }
        }
    }
    Ok(lit_out as f64 / outside_denom as f64)
}

/// Share of lit pixels outside `box_rect` in a JPEG frame (port of `privacy.py#lit_outside`).
pub fn lit_outside_jpeg(jpeg: &[u8], box_rect: BoxRect) -> Result<f64, PrivacyGateError> {
    let (gray, w, h) = decode_jpeg_to_gray(jpeg)?;
    lit_outside_gray(&gray, w, h, box_rect, DEFAULT_LIT_THRESHOLD)
}

/// Box around element rects `(x, y, w, h)` plus margins for window chrome (port of `privacy.py#box_around`).
pub fn box_around(
    rects: &[WindowRect],
    margin_x: i32,
    margin_y: i32,
) -> Result<BoxRect, PrivacyGateError> {
    if rects.is_empty() {
        return Err(PrivacyGateError::new(
            PrivacyGateErrorCode::InvalidDimensions,
            "box_around requires at least one rect",
        ));
    }
    let min_x = rects.iter().map(|r| r.x).min().unwrap();
    let min_y = rects.iter().map(|r| r.y).min().unwrap();
    let max_x = rects.iter().map(|r| r.x.saturating_add(r.w)).max().unwrap();
    let max_y = rects.iter().map(|r| r.y.saturating_add(r.h)).max().unwrap();
    Ok(BoxRect {
        x0: min_x.saturating_sub(margin_x),
        y0: min_y.saturating_sub(margin_y),
        x1: max_x.saturating_add(margin_x),
        y1: max_y.saturating_add(margin_y),
    })
}

/// Share of lit pixels outside the union of padded window rects `[x, y, w, h]` in grayscale pixels.
pub fn lit_outside_rects_gray(
    gray: &[u8],
    width: u32,
    height: u32,
    rects: &[WindowRect],
    pad: i32,
    lit_threshold: u8,
) -> Result<f64, PrivacyGateError> {
    let w = width as usize;
    let h = height as usize;
    let total = w.checked_mul(h).ok_or_else(|| {
        PrivacyGateError::new(
            PrivacyGateErrorCode::InvalidDimensions,
            "image dimensions overflow",
        )
    })?;
    if total == 0 || gray.len() != total {
        return Err(PrivacyGateError::new(
            PrivacyGateErrorCode::InvalidImageData,
            format!("expected {total} grayscale bytes, got {}", gray.len()),
        ));
    }

    // Build outside mask (true = outside allowed rects) matching PIL ImageDraw.rectangle inclusive endpoints.
    // All arithmetic widened to i64 / saturating to guarantee zero i32 overflow on hostile FFI inputs.
    let mut outside_mask = vec![true; total];
    let pad64 = pad as i64;
    let max_x_bound = (width as i64) - 1;
    let max_y_bound = (height as i64) - 1;
    for r in rects {
        if r.w <= 0 || r.h <= 0 {
            continue;
        }
        let rx0 = (r.x as i64).saturating_sub(pad64);
        let ry0 = (r.y as i64).saturating_sub(pad64);
        let rx1 = (r.x as i64).saturating_add(r.w as i64).saturating_add(pad64);
        let ry1 = (r.y as i64).saturating_add(r.h as i64).saturating_add(pad64);
        let x0 = rx0.max(0);
        let y0 = ry0.max(0);
        let x1 = rx1.min(max_x_bound);
        let y1 = ry1.min(max_y_bound);
        if x1 < 0 || y1 < 0 || x0 > x1 || y0 > y1 {
            continue;
        }
        let x0u = x0 as usize;
        let y0u = y0 as usize;
        let x1u = x1 as usize;
        let y1u = y1 as usize;
        for y in y0u..=y1u {
            let row = y * w;
            for x in x0u..=x1u {
                outside_mask[row + x] = false;
            }
        }
    }

    let mut outside_count: u64 = 0;
    let mut lit_outside_count: u64 = 0;
    for i in 0..total {
        if outside_mask[i] {
            outside_count += 1;
            if gray[i] > lit_threshold {
                lit_outside_count += 1;
            }
        }
    }
    Ok(lit_outside_count as f64 / outside_count.max(1) as f64)
}

/// Share of lit pixels outside the union of window rects in a JPEG frame.
pub fn lit_outside_rects_jpeg(
    jpeg: &[u8],
    rects: &[WindowRect],
    pad: i32,
) -> Result<f64, PrivacyGateError> {
    let (gray, w, h) = decode_jpeg_to_gray(jpeg)?;
    lit_outside_rects_gray(&gray, w, h, rects, pad, DEFAULT_LIT_THRESHOLD)
}

/// Fail-closed one-shot check (port of `privacy.py#check`).
pub fn check_jpeg(
    jpeg: &[u8],
    box_rect: BoxRect,
    limit: Option<f64>,
) -> Result<f64, PrivacyGateError> {
    let lim = limit.unwrap_or(DEFAULT_MAX_LIT_OUTSIDE);
    if !lim.is_finite() || !(0.0..=1.0).contains(&lim) {
        return Err(PrivacyGateError::new(
            PrivacyGateErrorCode::InvalidConfig,
            format!("limit={lim} must be finite in [0.0, 1.0]"),
        ));
    }
    let frac = lit_outside_jpeg(jpeg, box_rect)?;
    if frac > lim {
        return Err(PrivacyGateError::new(
            PrivacyGateErrorCode::FrameLeakDetected,
            format!(
                "frame shows content outside the target app ({:.1}% lit); refusing to continue",
                frac * 100.0
            ),
        ));
    }
    Ok(frac)
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct GuardLogEntry {
    pub width: u32,
    pub height: u32,
    pub lit_fraction: f64,
    pub ok: bool,
}

/// Per-frame fail-closed privacy guard verifying frames stay within known window rects
/// (port of `privacy.py#FrameGuard` with Pattern 30 bounded log ring).
pub struct FrameGuard {
    config: FramePrivacyConfig,
    pub by_size: BTreeMap<(u32, u32), Vec<WindowRect>>,
    pub any_size: Vec<WindowRect>,
    pub unknown: Option<(u32, u32)>,
    pub passed: u64,
    pub blocked: u64,
    pub held: u64,
    pub held_since: Option<f64>,
    pub tripped: Option<String>,
    pub worst: f64,
    pub log: VecDeque<GuardLogEntry>,
}

impl FrameGuard {
    pub fn new(
        rects: Vec<WindowRect>,
        size: Option<(u32, u32)>,
        config: FramePrivacyConfig,
    ) -> Result<Self, PrivacyGateError> {
        config.validate()?;
        let valid_rects: Vec<WindowRect> = rects
            .into_iter()
            .filter(|r| r.w > 0 && r.h > 0)
            .collect();
        let cap = config.max_log_entries;
        let mut guard = Self {
            config,
            by_size: BTreeMap::new(),
            any_size: if size.is_none() {
                valid_rects.clone()
            } else {
                Vec::new()
            },
            unknown: None,
            passed: 0,
            blocked: 0,
            held: 0,
            held_since: None,
            tripped: None,
            worst: 0.0,
            log: VecDeque::with_capacity(cap),
        };
        if let Some(sz) = size {
            guard.learn(sz, valid_rects);
        }
        Ok(guard)
    }

    pub fn config(&self) -> &FramePrivacyConfig {
        &self.config
    }

    pub fn learn(&mut self, size: (u32, u32), rects: Vec<WindowRect>) {
        let valid: Vec<WindowRect> = rects
            .into_iter()
            .filter(|r| r.w > 0 && r.h > 0)
            .collect();
        if !valid.is_empty() && size.0 > 0 && size.1 > 0 {
            self.by_size.insert(size, valid);
            if self.unknown == Some(size) {
                self.unknown = None;
            }
        }
    }

    /// Trip if the current run of held frames has exceeded `max_held_s`.
    pub fn held_too_long(&mut self, now_s: f64) -> bool {
        if self.tripped.is_none() {
            if let Some(since) = self.held_since {
                if now_s.is_finite() && (now_s - since) > self.config.max_held_s {
                    self.tripped = Some(format!(
                        "frames held (unknown size) for over {} s",
                        self.config.max_held_s
                    ));
                }
            }
        }
        self.tripped.is_some()
    }

    /// Evaluate a decoded grayscale frame against known window rects at monotonic time `now_s`.
    pub fn evaluate_gray(
        &mut self,
        gray: &[u8],
        width: u32,
        height: u32,
        now_s: f64,
    ) -> Result<bool, PrivacyGateError> {
        if !now_s.is_finite() {
            return Err(PrivacyGateError::new(
                PrivacyGateErrorCode::NonFiniteValue,
                "now_s must be finite",
            ));
        }
        if self.tripped.is_some() {
            self.blocked += 1;
            return Ok(false);
        }

        let size = (width, height);
        let rects: Vec<WindowRect> = self
            .by_size
            .get(&size)
            .cloned()
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| self.any_size.clone());

        let frac = if !rects.is_empty() {
            lit_outside_rects_gray(
                gray,
                width,
                height,
                &rects,
                self.config.rect_pad,
                self.config.lit_threshold,
            )?
        } else {
            1.0
        };

        let ok = !rects.is_empty() && frac <= self.config.limit;
        if self.log.len() >= self.config.max_log_entries {
            self.log.pop_front();
        }
        self.log.push_back(GuardLogEntry {
            width,
            height,
            lit_fraction: (frac * 10_000.0).round() / 10_000.0,
            ok,
        });

        if rects.is_empty() {
            self.unknown = Some(size);
            self.held += 1;
            match self.held_since {
                None => self.held_since = Some(now_s),
                Some(since) if (now_s - since) > self.config.max_held_s => {
                    self.tripped = Some(format!(
                        "frames held (unknown size {width}x{height}) for over {} s",
                        self.config.max_held_s
                    ));
                }
                _ => {}
            }
            return Ok(false);
        }

        self.held_since = None;
        if frac > self.worst {
            self.worst = frac;
        }
        if ok {
            self.passed += 1;
        } else {
            self.blocked += 1;
            self.tripped = Some(format!(
                "{width}x{height} frame {:.2}% lit outside the target's windows",
                frac * 100.0
            ));
        }
        Ok(ok)
    }

    /// Evaluate raw JPEG bytes against known window rects at monotonic time `now_s`.
    pub fn evaluate_jpeg(&mut self, jpeg: &[u8], now_s: f64) -> Result<bool, PrivacyGateError> {
        if self.tripped.is_some() {
            self.blocked += 1;
            return Ok(false);
        }
        let (gray, w, h) = decode_jpeg_to_gray(jpeg)?;
        self.evaluate_gray(&gray, w, h, now_s)
    }
}

/// Convenience helper for default pad constant.
pub fn default_rect_pad() -> i32 {
    DEFAULT_RECT_PAD
}
