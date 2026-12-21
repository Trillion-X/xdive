//! Canonical Screen Layer Export (recipe JSON, pure-Rust RGB PNG, pure-Rust `%PDF-1.4`, MP4 via ffmpeg),
//! External Board Import (Excalidraw, Figma, Miro), recipe round-trip validation,
//! and incremental voice-ramble radial mind map builder (port of `layer_io.py`).

use crate::board_store::{canonical_json_pretty, MarksStore, PutItemRequest, SpaceBoardStore};
use crate::config::SpaceBoardConfig;
use crate::errors::{SpaceBoardError, SpaceBoardErrorCode};
use chrono::Utc;
use flate2::write::ZlibEncoder;
use flate2::Compression;
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

#[inline]
fn round_n(val: f64, decimals: i32) -> f64 {
    let f = 10_f64.powi(decimals);
    (val * f).round_ties_even() / f
}

fn now_iso() -> String {
    Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Micros, true)
}

pub fn compute_layer_bounds(items: &[Value], marks: &[Value], padding: f64) -> (f64, f64, f64, f64) {
    let mut xs = Vec::new();
    let mut ys = Vec::new();
    for item in items {
        let x = item.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let y = item.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let w = item.get("width").and_then(|v| v.as_f64()).unwrap_or(200.0).max(1.0);
        let h = item.get("height").and_then(|v| v.as_f64()).unwrap_or(120.0).max(1.0);
        if x.is_finite() && y.is_finite() && w.is_finite() && h.is_finite() {
            xs.push(x);
            xs.push(x + w);
            ys.push(y);
            ys.push(y + h);
        }
    }
    for mk in marks {
        if let Some(pts) = mk.get("points").and_then(|v| v.as_array()) {
            for pt in pts {
                if let Some(vals) = pt.get("values").and_then(|v| v.as_array()) {
                    if vals.len() >= 2 {
                        if let (Some(x), Some(y)) = (vals[0].as_f64(), vals[1].as_f64()) {
                            if x.is_finite() && y.is_finite() {
                                xs.push(x);
                                ys.push(y);
                            }
                        }
                    }
                }
            }
        }
    }
    if xs.is_empty() || ys.is_empty() {
        return (0.0, 0.0, 1280.0, 720.0);
    }
    let min_x = xs.iter().copied().fold(f64::INFINITY, f64::min) - padding;
    let max_x = xs.iter().copied().fold(f64::NEG_INFINITY, f64::max);
    let min_y = ys.iter().copied().fold(f64::INFINITY, f64::min) - padding;
    let max_y = ys.iter().copied().fold(f64::NEG_INFINITY, f64::max);
    let span_w = ((max_x - (min_x + padding)) + 2.0 * padding).max(320.0);
    let span_h = ((max_y - (min_y + padding)) + 2.0 * padding).max(240.0);
    (min_x, min_y, span_w, span_h)
}

fn png_chunk(chunk_type: &[u8; 4], data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(12 + data.len());
    out.extend_from_slice(&(data.len() as u32).to_be_bytes());
    out.extend_from_slice(chunk_type);
    out.extend_from_slice(data);
    let mut hasher = crc32fast::Hasher::new();
    hasher.update(chunk_type);
    hasher.update(data);
    out.extend_from_slice(&hasher.finalize().to_be_bytes());
    out
}

/// UTF-8 safe hex RGB parser: requires ASCII hex characters before byte slicing (never panics on multibyte input).
pub fn parse_hex_rgb(color: Option<&str>, default: (u8, u8, u8)) -> (u8, u8, u8) {
    let Some(raw) = color else {
        return default;
    };
    let c = raw.trim().trim_start_matches('#');
    if !c.is_ascii() {
        return default;
    }
    let expanded = if c.len() == 3 {
        let mut s = String::with_capacity(6);
        for ch in c.chars() {
            s.push(ch);
            s.push(ch);
        }
        s
    } else {
        c.to_string()
    };
    if expanded.is_ascii() && expanded.len() >= 6 {
        if let (Ok(r), Ok(g), Ok(b)) = (
            u8::from_str_radix(&expanded[0..2], 16),
            u8::from_str_radix(&expanded[2..4], 16),
            u8::from_str_radix(&expanded[4..6], 16),
        ) {
            return (r, g, b);
        }
    }
    default
}

#[allow(clippy::too_many_arguments)]
fn draw_line(
    buf: &mut [u8],
    width: i64,
    height: i64,
    x0: i64,
    y0: i64,
    x1: i64,
    y1: i64,
    rgb: (u8, u8, u8),
    thickness: i64,
) {
    let dx = x1.saturating_sub(x0).saturating_abs();
    let dy = -y1.saturating_sub(y0).saturating_abs();
    let sx: i64 = if x0 < x1 { 1 } else { -1 };
    let sy: i64 = if y0 < y1 { 1 } else { -1 };
    let mut err = dx.saturating_add(dy);
    let half = (thickness / 2).max(0);
    let mut cx = x0;
    let mut cy = y0;
    let max_steps = width.saturating_add(height).saturating_mul(2).saturating_add(4).max(16);
    for _ in 0..max_steps {
        for oy in -half..=half {
            let py = cy.saturating_add(oy);
            if py >= 0 && py < height {
                let row_off = (py as usize) * (width as usize) * 3;
                for ox in -half..=half {
                    let px = cx.saturating_add(ox);
                    if px >= 0 && px < width {
                        let idx = row_off + (px as usize) * 3;
                        buf[idx] = rgb.0;
                        buf[idx + 1] = rgb.1;
                        buf[idx + 2] = rgb.2;
                    }
                }
            }
        }
        if cx == x1 && cy == y1 {
            break;
        }
        let e2 = err.saturating_mul(2);
        if e2 >= dy {
            err = err.saturating_add(dy);
            cx = cx.saturating_add(sx);
        }
        if e2 <= dx {
            err = err.saturating_add(dx);
            cy = cy.saturating_add(sy);
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn fill_rect(
    buf: &mut [u8],
    width: i64,
    height: i64,
    rx: i64,
    ry: i64,
    rw: i64,
    rh: i64,
    fill_rgb: (u8, u8, u8),
    border_rgb: (u8, u8, u8),
    border_px: i64,
) {
    let rw_pos = rw.max(1);
    let rh_pos = rh.max(1);
    let x0 = rx.max(0);
    let y0 = ry.max(0);
    let x1 = rx.saturating_add(rw_pos).min(width);
    let y1 = ry.saturating_add(rh_pos).min(height);
    if x0 >= x1 || y0 >= y1 {
        return;
    }
    for py in y0..y1 {
        let row_off = (py as usize) * (width as usize) * 3;
        let is_border_y =
            py.saturating_sub(ry) < border_px || ry.saturating_add(rh_pos).saturating_sub(1).saturating_sub(py) < border_px;
        for px in x0..x1 {
            let is_border = is_border_y
                || px.saturating_sub(rx) < border_px
                || rx.saturating_add(rw_pos).saturating_sub(1).saturating_sub(px) < border_px;
            let idx = row_off + (px as usize) * 3;
            let c = if is_border { border_rgb } else { fill_rgb };
            buf[idx] = c.0;
            buf[idx + 1] = c.1;
            buf[idx + 2] = c.2;
        }
    }
}

/// Rasterize a Screen Layer into valid RGB PNG bytes enforcing `SpaceBoardConfig` dimension bounds
/// and `checked_mul` overflow guards.
pub fn render_layer_png_bytes_checked(
    items: &[Value],
    marks: &[Value],
    links: &[Value],
    width: u32,
    height: u32,
    bg_rgb: (u8, u8, u8),
    cfg: &SpaceBoardConfig,
) -> Result<Vec<u8>, SpaceBoardError> {
    cfg.validate()?;
    if width == 0 || height == 0 {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidDimensions,
            "export_dimension_zero",
            format!("export dimensions must be positive, got {width}x{height}"),
        ));
    }
    if width > cfg.max_export_dimension_px || height > cfg.max_export_dimension_px {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidDimensions,
            "export_dimension_exceeded",
            format!(
                "export dimensions {width}x{height} exceed max_export_dimension_px={}",
                cfg.max_export_dimension_px
            ),
        ));
    }
    let w = width.max(cfg.min_export_dimension_px) as usize;
    let h = height.max(cfg.min_export_dimension_px) as usize;
    let total_bytes = w
        .checked_mul(h)
        .and_then(|px| px.checked_mul(3))
        .ok_or_else(|| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidDimensions,
                "png_buffer_overflow",
                "PNG buffer size overflow",
            )
        })?;
    let mut buf = vec![0u8; total_bytes];
    for px in buf.chunks_exact_mut(3) {
        px[0] = bg_rgb.0;
        px[1] = bg_rgb.1;
        px[2] = bg_rgb.2;
    }

    let (min_x, min_y, span_w, span_h) = compute_layer_bounds(items, marks, 40.0);
    let scale = (((w - 24) as f64) / span_w).min(((h - 24) as f64) / span_h);
    let off_x = (w as f64 - span_w * scale) * 0.5;
    let off_y = (h as f64 - span_h * scale) * 0.5;
    let tx = |x: f64| -> i64 { (off_x + (x - min_x) * scale).round().clamp(-1e9, 1e9) as i64 };
    let ty = |y: f64| -> i64 { (off_y + (y - min_y) * scale).round().clamp(-1e9, 1e9) as i64 };

    let by_id: BTreeMap<&str, &Value> = items
        .iter()
        .filter_map(|it| Some((it.get("id")?.as_str()?, it)))
        .collect();
    for lk in links {
        if let (Some(src), Some(dst)) = (
            lk.get("from_id").and_then(|v| v.as_str()).and_then(|id| by_id.get(id)),
            lk.get("to_id").and_then(|v| v.as_str()).and_then(|id| by_id.get(id)),
        ) {
            let sx = tx(src["x"].as_f64().unwrap_or(0.0) + src["width"].as_f64().unwrap_or(200.0) * 0.5);
            let sy = ty(src["y"].as_f64().unwrap_or(0.0) + src["height"].as_f64().unwrap_or(120.0) * 0.5);
            let ex = tx(dst["x"].as_f64().unwrap_or(0.0) + dst["width"].as_f64().unwrap_or(200.0) * 0.5);
            let ey = ty(dst["y"].as_f64().unwrap_or(0.0) + dst["height"].as_f64().unwrap_or(120.0) * 0.5);
            draw_line(&mut buf, w as i64, h as i64, sx, sy, ex, ey, (124, 156, 255), 2);
        }
    }

    for item in items {
        let ix = tx(item.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0));
        let iy = ty(item.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0));
        let iw = ((item.get("width").and_then(|v| v.as_f64()).unwrap_or(200.0) * scale).round().clamp(8.0, 1e9) as i64).max(8);
        let ih = ((item.get("height").and_then(|v| v.as_f64()).unwrap_or(120.0) * scale).round().clamp(8.0, 1e9) as i64).max(8);
        fill_rect(&mut buf, w as i64, h as i64, ix, iy, iw, ih, (34, 38, 48), (110, 146, 232), 2);
        fill_rect(
            &mut buf,
            w as i64,
            h as i64,
            ix.saturating_add(2),
            iy.saturating_add(2),
            iw.saturating_sub(4).max(4),
            (ih / 5).min(14).max(3),
            (54, 62, 82),
            (54, 62, 82),
            0,
        );
    }

    for mk in marks {
        let rgb = parse_hex_rgb(
            mk.get("style").and_then(|s| s.get("stroke")).and_then(|v| v.as_str()),
            (255, 198, 92),
        );
        let coords: Vec<(i64, i64)> = mk
            .get("points")
            .and_then(|v| v.as_array())
            .into_iter()
            .flatten()
            .filter_map(|p| {
                let vals = p.get("values")?.as_array()?;
                if vals.len() >= 2 {
                    Some((tx(vals[0].as_f64()?), ty(vals[1].as_f64()?)))
                } else {
                    None
                }
            })
            .collect();
        for pair in coords.windows(2) {
            draw_line(&mut buf, w as i64, h as i64, pair[0].0, pair[0].1, pair[1].0, pair[1].1, rgb, 2);
        }
        if mk.get("closed").and_then(|v| v.as_bool()).unwrap_or(false) && coords.len() >= 3 {
            let last = coords[coords.len() - 1];
            let first = coords[0];
            draw_line(&mut buf, w as i64, h as i64, last.0, last.1, first.0, first.1, rgb, 2);
        }
    }

    let stride = w * 3;
    let mut raw_rows = Vec::with_capacity(h * (stride + 1));
    for y in 0..h {
        raw_rows.push(0u8);
        raw_rows.extend_from_slice(&buf[y * stride..(y + 1) * stride]);
    }

    let mut ihdr = Vec::with_capacity(13);
    ihdr.extend_from_slice(&(w as u32).to_be_bytes());
    ihdr.extend_from_slice(&(h as u32).to_be_bytes());
    ihdr.extend_from_slice(&[8, 2, 0, 0, 0]);

    let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
    encoder.write_all(&raw_rows).map_err(|e| {
        SpaceBoardError::new(SpaceBoardErrorCode::IoError, "png_compress_failed", e.to_string())
    })?;
    let idat = encoder.finish().map_err(|e| {
        SpaceBoardError::new(SpaceBoardErrorCode::IoError, "png_compress_finish_failed", e.to_string())
    })?;

    let mut png = Vec::new();
    png.extend_from_slice(b"\x89PNG\r\n\x1a\n");
    png.extend_from_slice(&png_chunk(b"IHDR", &ihdr));
    png.extend_from_slice(&png_chunk(b"IDAT", &idat));
    png.extend_from_slice(&png_chunk(b"IEND", &[]));
    Ok(png)
}

/// Convenience wrapper using default `SpaceBoardConfig` (max 8192x8192).
pub fn render_layer_png_bytes(
    items: &[Value],
    marks: &[Value],
    links: &[Value],
    width: u32,
    height: u32,
    bg_rgb: (u8, u8, u8),
) -> Result<Vec<u8>, SpaceBoardError> {
    render_layer_png_bytes_checked(items, marks, links, width, height, bg_rgb, &SpaceBoardConfig::default())
}

fn pdf_escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        let ascii = if (32..=126).contains(&(ch as u32)) { ch } else { '?' };
        match ascii {
            '\\' => out.push_str("\\\\"),
            '(' => out.push_str("\\("),
            ')' => out.push_str("\\)"),
            c => out.push(c),
        }
    }
    out
}

/// Render a Screen Layer into a valid `%PDF-1.4` vector document (100% pure Rust).
pub fn render_layer_pdf_bytes(
    layer_path: &str,
    items: &[Value],
    marks: &[Value],
    links: &[Value],
    page_width: f64,
    page_height: f64,
) -> Vec<u8> {
    let (min_x, min_y, span_w, span_h) = compute_layer_bounds(items, marks, 40.0);
    let margin = 48.0;
    let usable_w = page_width - 2.0 * margin;
    let usable_h = page_height - 2.0 * margin - 24.0;
    let scale = (usable_w / span_w).min(usable_h / span_h);
    let px = |x: f64| -> f64 { round_n(margin + (x - min_x) * scale, 2) };
    let py = |y: f64| -> f64 { round_n(page_height - margin - 24.0 - (y - min_y) * scale, 2) };

    let mut ops = Vec::new();
    ops.push(format!(
        "BT /F1 13 Tf 48 576 Td ({}) Tj ET",
        pdf_escape(&format!(
            "Layer: {layer_path} ({} items, {} marks)",
            items.len(),
            marks.len()
        ))
    ));

    let by_id: BTreeMap<&str, &Value> = items
        .iter()
        .filter_map(|it| Some((it.get("id")?.as_str()?, it)))
        .collect();
    ops.push("0.35 0.45 0.78 RG 1.2 w".into());
    for lk in links {
        if let (Some(src), Some(dst)) = (
            lk.get("from_id").and_then(|v| v.as_str()).and_then(|id| by_id.get(id)),
            lk.get("to_id").and_then(|v| v.as_str()).and_then(|id| by_id.get(id)),
        ) {
            let sx = px(src["x"].as_f64().unwrap_or(0.0) + src["width"].as_f64().unwrap_or(200.0) * 0.5);
            let sy = py(src["y"].as_f64().unwrap_or(0.0) + src["height"].as_f64().unwrap_or(120.0) * 0.5);
            let ex = px(dst["x"].as_f64().unwrap_or(0.0) + dst["width"].as_f64().unwrap_or(200.0) * 0.5);
            let ey = py(dst["y"].as_f64().unwrap_or(0.0) + dst["height"].as_f64().unwrap_or(120.0) * 0.5);
            ops.push(format!("{sx} {sy} m {ex} {ey} l S"));
        }
    }

    for item in items {
        let rx = px(item.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0));
        let top_y = py(item.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0));
        let rw = round_n((item.get("width").and_then(|v| v.as_f64()).unwrap_or(200.0) * scale).max(16.0), 2);
        let rh = round_n((item.get("height").and_then(|v| v.as_f64()).unwrap_or(120.0) * scale).max(14.0), 2);
        let bottom_y = round_n(top_y - rh, 2);
        ops.push("0.94 0.96 0.99 rg 0.25 0.35 0.60 RG 1 w".into());
        ops.push(format!("{rx} {bottom_y} {rw} {rh} re B"));
        let kind_str = item.get("kind").and_then(|v| v.as_str()).unwrap_or("item");
        let title_raw = item.get("title").and_then(|v| v.as_str()).unwrap_or(kind_str);
        let title = pdf_escape(&format!("{title_raw} [{kind_str}]"));
        ops.push("0.10 0.12 0.16 rg".into());
        ops.push(format!(
            "BT /F1 9 Tf {} {} Td ({title}) Tj ET",
            round_n(rx + 6.0, 2),
            round_n(top_y - 12.0, 2)
        ));
    }

    ops.push("0.88 0.38 0.12 RG 1.5 w".into());
    for mk in marks {
        let coords: Vec<(f64, f64)> = mk
            .get("points")
            .and_then(|v| v.as_array())
            .into_iter()
            .flatten()
            .filter_map(|p| {
                let vals = p.get("values")?.as_array()?;
                if vals.len() >= 2 {
                    Some((px(vals[0].as_f64()?), py(vals[1].as_f64()?)))
                } else {
                    None
                }
            })
            .collect();
        if coords.len() >= 2 {
            let mut seg = vec![format!("{} {} m", coords[0].0, coords[0].1)];
            for &(cx, cy) in &coords[1..] {
                seg.push(format!("{cx} {cy} l"));
            }
            seg.push(
                if mk.get("closed").and_then(|v| v.as_bool()).unwrap_or(false) {
                    "s".into()
                } else {
                    "S".into()
                },
            );
            ops.push(seg.join(" "));
        }
    }

    let stream = format!("{}\n", ops.join("\n"));
    let stream_bytes = stream.as_bytes();
    let objects: Vec<Vec<u8>> = vec![
        b"1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n".to_vec(),
        b"2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n".to_vec(),
        format!(
            "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {} {}] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>\nendobj\n",
            page_width as i64, page_height as i64
        )
        .into_bytes(),
        b"4 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n".to_vec(),
        {
            let mut o = format!("5 0 obj\n<< /Length {} >>\nstream\n", stream_bytes.len()).into_bytes();
            o.extend_from_slice(stream_bytes);
            o.extend_from_slice(b"endstream\nendobj\n");
            o
        },
    ];

    let mut out = b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n".to_vec();
    let mut offsets = vec![0usize];
    for obj in &objects {
        offsets.push(out.len());
        out.extend_from_slice(obj);
    }
    let xref_pos = out.len();
    out.extend_from_slice(format!("xref\n0 {}\n0000000000 65535 f \n", objects.len() + 1).as_bytes());
    for &off in &offsets[1..] {
        out.extend_from_slice(format!("{off:010} 00000 n \n").as_bytes());
    }
    out.extend_from_slice(
        format!(
            "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n",
            objects.len() + 1
        )
        .as_bytes(),
    );
    out
}

fn find_ffmpeg() -> Option<PathBuf> {
    let mut dirs: Vec<PathBuf> = Vec::new();
    if let Ok(path_env) = std::env::var("PATH") {
        for part in std::env::split_paths(&path_env) {
            dirs.push(part);
        }
    }
    if let Some(home) = std::env::var_os("HOME") {
        dirs.push(PathBuf::from(home).join(".local").join("bin"));
    }
    dirs.push(PathBuf::from("/opt/homebrew/bin"));
    dirs.push(PathBuf::from("/usr/local/bin"));
    for d in dirs {
        let cand = d.join("ffmpeg");
        if cand.is_file() {
            return Some(cand);
        }
    }
    None
}

/// Render a progressive-reveal MP4 via `ffmpeg` (searches PATH, `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`;
/// checks frame write errors; enforces 30s timeout).
pub fn render_layer_video_bytes(
    items: &[Value],
    marks: &[Value],
    links: &[Value],
    width: u32,
    height: u32,
    fps: u32,
    duration_s: f64,
) -> Result<Vec<u8>, SpaceBoardError> {
    let ffmpeg = find_ffmpeg().ok_or_else(|| {
        SpaceBoardError::new(
            SpaceBoardErrorCode::FfmpegUnavailable,
            "ffmpeg_unavailable",
            "ffmpeg binary not found; cannot export MP4 video",
        )
    })?;

    let cfg = SpaceBoardConfig::default();
    if width == 0 || height == 0 {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidDimensions,
            "export_dimension_zero",
            format!("export dimensions must be positive, got {width}x{height}"),
        ));
    }
    if width > cfg.max_export_dimension_px || height > cfg.max_export_dimension_px {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidDimensions,
            "export_dimension_exceeded",
            format!("video dimensions {width}x{height} exceed max {}", cfg.max_export_dimension_px),
        ));
    }
    let w = (width - (width % 2)).max(cfg.min_export_dimension_px);
    let h = (height - (height % 2)).max(cfg.min_export_dimension_px);
    let fps_clamped = fps.max(2);
    let frame_count = ((duration_s.max(0.5) * fps_clamped as f64).round() as usize).max(2);

    let tmp_dir = std::env::temp_dir().join(format!(
        "xdive-layer-video-{}-{}",
        std::process::id(),
        Utc::now().timestamp_nanos_opt().unwrap_or(0)
    ));
    fs::create_dir_all(&tmp_dir).map_err(|e| {
        SpaceBoardError::new(SpaceBoardErrorCode::IoError, "video_tmp_failed", e.to_string())
    })?;

    let write_res: Result<(), SpaceBoardError> = (|| {
        let total_steps = (items.len() + marks.len()).max(1);
        for fidx in 0..frame_count {
            let progress = (fidx + 1) as f64 / frame_count as f64;
            let visible_count = ((progress * total_steps as f64).ceil() as usize).max(1);
            let sub_items = &items[..items.len().min(visible_count)];
            let rem = visible_count.saturating_sub(sub_items.len());
            let sub_marks = &marks[..marks.len().min(rem)];
            let sub_ids: BTreeSet<&str> = sub_items
                .iter()
                .filter_map(|it| it.get("id").and_then(|v| v.as_str()))
                .collect();
            let sub_links: Vec<Value> = links
                .iter()
                .filter(|lk| {
                    lk.get("from_id").and_then(|v| v.as_str()).map_or(false, |id| sub_ids.contains(id))
                        && lk.get("to_id").and_then(|v| v.as_str()).map_or(false, |id| sub_ids.contains(id))
                })
                .cloned()
                .collect();
            let png = render_layer_png_bytes_checked(sub_items, sub_marks, &sub_links, w, h, (18, 20, 26), &cfg)?;
            let frame_path = tmp_dir.join(format!("frame_{fidx:04}.png"));
            fs::write(&frame_path, png).map_err(|e| {
                SpaceBoardError::new(SpaceBoardErrorCode::IoError, "video_frame_write_failed", e.to_string())
            })?;
        }
        Ok(())
    })();
    if let Err(e) = write_res {
        let _ = fs::remove_dir_all(&tmp_dir);
        return Err(e);
    }

    let out_mp4 = tmp_dir.join("layer.mp4");
    let spawn_res = Command::new(&ffmpeg)
        .args([
            "-y",
            "-framerate",
            &fps_clamped.to_string(),
            "-i",
            &tmp_dir.join("frame_%04d.png").display().to_string(),
            "-c:v",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            "-movflags",
            "+faststart",
            &out_mp4.display().to_string(),
        ])
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn();

    let result = match spawn_res {
        Err(e) => Err(SpaceBoardError::new(
            SpaceBoardErrorCode::VideoExportFailed,
            "video_export_failed",
            format!("ffmpeg spawn failed: {e}"),
        )),
        Ok(mut child) => {
            let deadline = Instant::now() + Duration::from_secs(30);
            let mut timed_out = false;
            loop {
                match child.try_wait() {
                    Ok(Some(_)) => break,
                    Ok(None) => {
                        if Instant::now() >= deadline {
                            let _ = child.kill();
                            timed_out = true;
                            break;
                        }
                        std::thread::sleep(Duration::from_millis(20));
                    }
                    Err(e) => {
                        let _ = child.kill();
                        let _ = fs::remove_dir_all(&tmp_dir);
                        return Err(SpaceBoardError::new(
                            SpaceBoardErrorCode::VideoExportFailed,
                            "video_wait_failed",
                            e.to_string(),
                        ));
                    }
                }
            }
            if timed_out {
                let _ = child.wait();
                Err(SpaceBoardError::new(
                    SpaceBoardErrorCode::VideoExportFailed,
                    "video_export_timeout",
                    "ffmpeg video export timed out after 30s",
                ))
            } else {
                match child.wait_with_output() {
                    Ok(out) if out.status.success() && out_mp4.is_file() => fs::read(&out_mp4).map_err(|e| {
                        SpaceBoardError::new(SpaceBoardErrorCode::IoError, "mp4_read_failed", e.to_string())
                    }),
                    Ok(out) => Err(SpaceBoardError::new(
                        SpaceBoardErrorCode::VideoExportFailed,
                        "video_export_failed",
                        format!("ffmpeg video export failed: {}", String::from_utf8_lossy(&out.stderr)),
                    )),
                    Err(e) => Err(SpaceBoardError::new(
                        SpaceBoardErrorCode::VideoExportFailed,
                        "video_export_failed",
                        e.to_string(),
                    )),
                }
            }
        }
    };
    let _ = fs::remove_dir_all(&tmp_dir);
    result
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LayerExportResult {
    pub ok: bool,
    pub format: String,
    pub layer_path: String,
    pub content_type: String,
    pub byte_length: usize,
    pub sha256: String,
    pub item_count: usize,
    pub mark_count: usize,
    pub link_count: usize,
    #[serde(skip)]
    pub bytes: Vec<u8>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub recipe: Option<Value>,
}

/// Export one Screen Layer as `recipe`, `png`, `pdf`, or `video`.
#[allow(clippy::too_many_arguments)]
pub fn export_layer(
    board_store: &SpaceBoardStore,
    marks_store: &MarksStore,
    layer_path: &str,
    fmt: &str,
    output_path: Option<&Path>,
    layers: Option<Vec<Value>>,
    width: u32,
    height: u32,
    fps: u32,
    duration_s: f64,
) -> Result<LayerExportResult, SpaceBoardError> {
    let kind = fmt.trim().to_ascii_lowercase();
    if kind != "recipe" && kind != "png" && kind != "pdf" && kind != "video" {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::UnsupportedExportFormat,
            "unsupported_export_format",
            format!("Unsupported export format '{fmt}'; expected recipe, png, pdf, or video"),
        ));
    }

    let items = board_store.list(Some(layer_path), None);
    let item_ids: BTreeSet<String> = items
        .iter()
        .filter_map(|r| r.get("id").and_then(|v| v.as_str()).map(String::from))
        .collect();
    let links: Vec<Value> = board_store
        .list_links(None)
        .into_iter()
        .filter(|lk| {
            lk.get("from_id").and_then(|v| v.as_str()).map_or(false, |id| item_ids.contains(id))
                && lk.get("to_id").and_then(|v| v.as_str()).map_or(false, |id| item_ids.contains(id))
        })
        .collect();
    let mut comments = Map::new();
    let mut reactions = Map::new();
    for iid in &item_ids {
        let c = board_store.list_comments(iid);
        if !c.is_empty() {
            comments.insert(iid.clone(), Value::Array(c));
        }
        reactions.insert(iid.clone(), board_store.list_reactions(iid));
    }
    let mat = marks_store.materialize(Some(layer_path));
    let marks = mat
        .get("paths")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();

    let (raw_bytes, content_type, recipe_val) = match kind.as_str() {
        "recipe" => {
            let recipe_body = json!({
                "schema": "trillion.screen-layer.recipe.v1",
                "exported_at": now_iso(),
                "layer_path": layer_path,
                "layers": layers.unwrap_or_else(|| vec![json!({ "path": layer_path })]),
                "items": items,
                "marks": marks,
                "links": links,
                "comments": Value::Object(comments),
                "reactions": Value::Object(reactions),
            });
            let canonical = canonical_json_pretty(&recipe_body);
            let parsed_back: Value = serde_json::from_str(&canonical).unwrap_or(recipe_body);
            (canonical.into_bytes(), "application/json", Some(parsed_back))
        }
        "png" => (
            render_layer_png_bytes(&items, &marks, &links, width, height, (18, 20, 26))?,
            "image/png",
            None,
        ),
        "pdf" => (
            render_layer_pdf_bytes(layer_path, &items, &marks, &links, 792.0, 612.0),
            "application/pdf",
            None,
        ),
        "video" => (
            render_layer_video_bytes(&items, &marks, &links, width, height, fps, duration_s)?,
            "video/mp4",
            None,
        ),
        _ => unreachable!(),
    };

    let sha256 = hex::encode(Sha256::digest(&raw_bytes));
    let mut written_path = None;
    if let Some(dest) = output_path {
        if let Some(parent) = dest.parent().filter(|d| !d.as_os_str().is_empty()) {
            fs::create_dir_all(parent).map_err(|e| {
                SpaceBoardError::new(SpaceBoardErrorCode::IoError, "export_dir_failed", e.to_string())
            })?;
        }
        fs::write(dest, &raw_bytes).map_err(|e| {
            SpaceBoardError::new(SpaceBoardErrorCode::IoError, "export_write_failed", e.to_string())
        })?;
        written_path = Some(dest.display().to_string());
    }

    Ok(LayerExportResult {
        ok: true,
        format: kind,
        layer_path: layer_path.to_string(),
        content_type: content_type.to_string(),
        byte_length: raw_bytes.len(),
        sha256,
        item_count: items.len(),
        mark_count: marks.len(),
        link_count: links.len(),
        bytes: raw_bytes,
        output_path: written_path,
        recipe: recipe_val,
    })
}

/// Validate a canonical Screen Layer recipe JSON (`trillion.screen-layer.recipe.v1`).
pub fn validate_layer_recipe(recipe: &Value) -> Result<(), SpaceBoardError> {
    let obj = recipe.as_object().ok_or_else(|| {
        SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidRecipeSchema,
            "invalid_recipe_schema",
            "recipe must be a JSON object",
        )
    })?;
    let schema = obj.get("schema").and_then(|v| v.as_str()).unwrap_or("");
    if schema != "trillion.screen-layer.recipe.v1" {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidRecipeSchema,
            "invalid_recipe_schema",
            format!("unexpected recipe schema '{schema}'"),
        ));
    }
    if obj.get("layer_path").and_then(|v| v.as_str()).unwrap_or("").is_empty() {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidRecipeSchema,
            "invalid_recipe_schema",
            "recipe missing non-empty layer_path",
        ));
    }
    for req_arr in ["items", "marks", "links"] {
        if !obj.get(req_arr).map_or(false, |v| v.is_array()) {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidRecipeSchema,
                "invalid_recipe_schema",
                format!("recipe missing array field '{req_arr}'"),
            ));
        }
    }
    Ok(())
}

/// Auto-detect Excalidraw, Figma, or Miro JSON board payloads.
pub fn detect_external_board_format(payload: &Value) -> Result<String, SpaceBoardError> {
    let obj = payload.as_object().ok_or_else(|| {
        SpaceBoardError::new(
            SpaceBoardErrorCode::UndetectableBoardFormat,
            "invalid_payload",
            "Board import payload must be a JSON object",
        )
    })?;
    if obj.get("type").and_then(|v| v.as_str()) == Some("excalidraw")
        || obj
            .get("elements")
            .and_then(|v| v.as_array())
            .map_or(false, |els| {
                els.iter().any(|el| {
                    matches!(
                        el.get("type").and_then(|v| v.as_str()),
                        Some("rectangle" | "ellipse" | "arrow" | "freedraw" | "text" | "diamond" | "frame")
                    )
                })
            })
    {
        return Ok("excalidraw".into());
    }
    if obj.get("document").map_or(false, |v| v.is_object())
        || matches!(
            obj.get("type").and_then(|v| v.as_str()),
            Some("DOCUMENT" | "CANVAS" | "FRAME" | "COMPONENT" | "SECTION" | "GROUP")
        )
    {
        return Ok("figma".into());
    }
    let miro_list = obj
        .get("data")
        .and_then(|v| v.as_array())
        .or_else(|| obj.get("items").and_then(|v| v.as_array()));
    if let Some(rows) = miro_list {
        if rows.iter().any(|r| {
            matches!(
                r.get("type").and_then(|v| v.as_str()),
                Some("sticky_note" | "card" | "shape" | "text" | "image" | "frame" | "connector")
            )
        }) {
            return Ok("miro".into());
        }
    }
    Err(SpaceBoardError::new(
        SpaceBoardErrorCode::UndetectableBoardFormat,
        "undetectable_board_format",
        "Unable to detect external board format; pass fmt='excalidraw' | 'figma' | 'miro'",
    ))
}

/// Import an Excalidraw, Figma, or Miro board into canonical Screen Layer items, marks, and links.
#[allow(clippy::too_many_arguments)]
pub fn import_external_board(
    board_store: &mut SpaceBoardStore,
    marks_store: &mut MarksStore,
    payload: &Value,
    fmt: &str,
    layer_path: &str,
    made_by: &str,
    offset_x: f64,
    offset_y: f64,
) -> Result<Value, SpaceBoardError> {
    let f_norm = fmt.trim().to_ascii_lowercase();
    let detected = if f_norm.is_empty() || f_norm == "auto" {
        detect_external_board_format(payload)?
    } else {
        f_norm
    };
    if detected != "excalidraw" && detected != "figma" && detected != "miro" {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::UnsupportedImportFormat,
            "unsupported_import_format",
            format!("Unsupported external board format: '{fmt}'"),
        ));
    }

    let mut imported_items: Vec<Value> = Vec::new();
    let mut imported_marks: Vec<Value> = Vec::new();
    let mut imported_links: Vec<Value> = Vec::new();
    let mut ext_to_item_id: BTreeMap<String, String> = BTreeMap::new();

    if detected == "excalidraw" {
        let elements: Vec<&Value> = payload
            .get("elements")
            .and_then(|v| v.as_array())
            .into_iter()
            .flatten()
            .filter(|el| el.is_object() && !el.get("isDeleted").and_then(|v| v.as_bool()).unwrap_or(false))
            .collect();
        let mut pending_arrows: Vec<&Value> = Vec::new();

        for el in elements {
            let etype = el.get("type").and_then(|v| v.as_str()).unwrap_or("").to_ascii_lowercase();
            let ex = el.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0) + offset_x;
            let ey = el.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0) + offset_y;
            let ew = el.get("width").and_then(|v| v.as_f64()).unwrap_or(220.0).max(80.0);
            let eh = el.get("height").and_then(|v| v.as_f64()).unwrap_or(120.0).max(60.0);
            let ext_id = el.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();

            if etype == "arrow" || etype == "line" || etype == "freedraw" {
                pending_arrows.push(el);
                continue;
            }

            let mut item = if etype == "text" {
                let text_val = el
                    .get("text")
                    .or_else(|| el.get("originalText"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim()
                    .to_string();
                let title = if text_val.is_empty() {
                    "Text".into()
                } else {
                    text_val.chars().take(42).collect()
                };
                board_store.put(PutItemRequest {
                    kind: "sticky-note".into(),
                    x: ex,
                    y: ey,
                    width: Some(ew),
                    height: Some(eh),
                    title: Some(title),
                    layer_path: layer_path.into(),
                    made_by: made_by.into(),
                    reason: Some("Imported from Excalidraw".into()),
                    data: json!({
                        "text": text_val,
                        "source_format": "excalidraw",
                        "source_id": ext_id,
                        "color": el.get("strokeColor"),
                    }),
                    ..Default::default()
                })?
            } else if etype == "image" {
                board_store.put(PutItemRequest {
                    kind: "image".into(),
                    x: ex,
                    y: ey,
                    width: Some(ew),
                    height: Some(eh),
                    title: Some(el.get("name").and_then(|v| v.as_str()).unwrap_or("Image").into()),
                    layer_path: layer_path.into(),
                    made_by: made_by.into(),
                    reason: Some("Imported from Excalidraw".into()),
                    data: json!({
                        "src": el.get("fileId").or_else(|| el.get("url")).and_then(|v| v.as_str()).unwrap_or(""),
                        "source_format": "excalidraw",
                        "source_id": ext_id,
                    }),
                    ..Default::default()
                })?
            } else {
                let label = el
                    .get("name")
                    .or_else(|| el.get("label"))
                    .or_else(|| el.get("text"))
                    .and_then(|v| v.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| format!("Excalidraw {etype}"));
                board_store.put(PutItemRequest {
                    kind: if etype == "frame" { "board".into() } else { "note".into() },
                    x: ex,
                    y: ey,
                    width: Some(ew),
                    height: Some(eh),
                    title: Some(label.clone()),
                    layer_path: layer_path.into(),
                    made_by: made_by.into(),
                    reason: Some("Imported from Excalidraw".into()),
                    data: json!({
                        "text": label,
                        "shape": etype,
                        "source_format": "excalidraw",
                        "source_id": ext_id,
                        "color": el.get("backgroundColor"),
                    }),
                    ..Default::default()
                })?
            };

            if let Some(angle) = el.get("angle").and_then(|v| v.as_f64()) {
                let deg = angle.to_degrees().rem_euclid(360.0);
                if deg.abs() > 1e-3 {
                    let iid = item["id"].as_str().unwrap_or("").to_string();
                    item = board_store.rotate(&iid, deg, made_by)?;
                }
            }
            if !ext_id.is_empty() {
                if let Some(iid) = item.get("id").and_then(|v| v.as_str()) {
                    ext_to_item_id.insert(ext_id, iid.to_string());
                }
            }
            imported_items.push(item);
        }

        for el in pending_arrows {
            let etype = el.get("type").and_then(|v| v.as_str()).unwrap_or("line").to_ascii_lowercase();
            let bx = el.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0) + offset_x;
            let by = el.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0) + offset_y;
            let fallback_pts = vec![
                json!([0.0, 0.0]),
                json!([
                    el.get("width").and_then(|v| v.as_f64()).unwrap_or(100.0),
                    el.get("height").and_then(|v| v.as_f64()).unwrap_or(0.0)
                ]),
            ];
            let raw_pts = el.get("points").and_then(|v| v.as_array()).unwrap_or(&fallback_pts);
            let abs_pts: Vec<Value> = raw_pts
                .iter()
                .filter_map(|p| {
                    let arr = p.as_array()?;
                    if arr.len() >= 2 {
                        Some(json!([bx + arr[0].as_f64()?, by + arr[1].as_f64()?]))
                    } else {
                        None
                    }
                })
                .collect();
            if abs_pts.len() >= 2 {
                let shape = match etype.as_str() {
                    "arrow" => "arrow",
                    "freedraw" => "pen",
                    _ => "line",
                };
                imported_marks.push(marks_store.append_legacy_mark(json!({
                    "shape": shape,
                    "points": abs_pts,
                    "color": el.get("strokeColor"),
                    "made_by": made_by,
                    "layer_path": layer_path,
                })));
            }
            let from_ext = el
                .get("startBinding")
                .and_then(|b| b.get("elementId"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let to_ext = el
                .get("endBinding")
                .and_then(|b| b.get("elementId"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if let (Some(fi), Some(ti)) = (ext_to_item_id.get(from_ext), ext_to_item_id.get(to_ext)) {
                let lbl = el.get("label").and_then(|v| v.as_str()).unwrap_or("");
                imported_links.push(board_store.link_items(fi, ti, lbl, made_by)?);
            }
        }
    } else if detected == "figma" {
        let root = payload.get("document").filter(|v| v.is_object()).unwrap_or(payload);
        let mut collected: Vec<&Value> = Vec::new();
        fn walk<'a>(node: &'a Value, out: &mut Vec<&'a Value>) {
            let Some(obj) = node.as_object() else { return; };
            if obj.get("visible").and_then(|v| v.as_bool()) == Some(false) {
                return;
            }
            let ntype = obj.get("type").and_then(|v| v.as_str()).unwrap_or("").to_ascii_uppercase();
            if obj.get("absoluteBoundingBox").map_or(false, |v| v.is_object())
                && ntype != "DOCUMENT"
                && ntype != "CANVAS"
            {
                out.push(node);
            }
            if let Some(children) = obj.get("children").and_then(|v| v.as_array()) {
                for ch in children {
                    walk(ch, out);
                }
            }
        }
        walk(root, &mut collected);

        let min_fx = collected
            .iter()
            .filter_map(|n| n["absoluteBoundingBox"].get("x").and_then(|v| v.as_f64()))
            .fold(f64::INFINITY, f64::min);
        let min_fy = collected
            .iter()
            .filter_map(|n| n["absoluteBoundingBox"].get("y").and_then(|v| v.as_f64()))
            .fold(f64::INFINITY, f64::min);
        let base_fx = if min_fx.is_finite() { min_fx } else { 0.0 };
        let base_fy = if min_fy.is_finite() { min_fy } else { 0.0 };

        for node in collected {
            let ntype = node.get("type").and_then(|v| v.as_str()).unwrap_or("").to_ascii_uppercase();
            let bbox = &node["absoluteBoundingBox"];
            let nx = (bbox.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0) - base_fx) + offset_x;
            let ny = (bbox.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0) - base_fy) + offset_y;
            let nw = bbox.get("width").and_then(|v| v.as_f64()).unwrap_or(240.0).max(80.0);
            let nh = bbox.get("height").and_then(|v| v.as_f64()).unwrap_or(120.0).max(60.0);
            let nid = node.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let name = node.get("name").and_then(|v| v.as_str()).unwrap_or(&ntype).to_string();

            if ntype == "VECTOR" || ntype == "LINE" {
                imported_marks.push(marks_store.append_legacy_mark(json!({
                    "shape": if ntype == "LINE" { "line" } else { "rect" },
                    "x": nx,
                    "y": ny,
                    "width": nw,
                    "height": nh,
                    "made_by": made_by,
                    "layer_path": layer_path,
                })));
                continue;
            }

            let item = if ntype == "TEXT" {
                let chars = node
                    .get("characters")
                    .and_then(|v| v.as_str())
                    .unwrap_or(&name)
                    .to_string();
                board_store.put(PutItemRequest {
                    kind: "sticky-note".into(),
                    x: nx,
                    y: ny,
                    width: Some(nw),
                    height: Some(nh),
                    title: Some(name),
                    layer_path: layer_path.into(),
                    made_by: made_by.into(),
                    reason: Some("Imported from Figma".into()),
                    data: json!({ "text": chars, "source_format": "figma", "figma_node_id": nid, "figma_type": ntype }),
                    ..Default::default()
                })?
            } else if ntype == "FRAME" {
                board_store.put(PutItemRequest {
                    kind: "board".into(),
                    x: nx,
                    y: ny,
                    width: Some(nw),
                    height: Some(nh),
                    title: Some(name),
                    layer_path: layer_path.into(),
                    made_by: made_by.into(),
                    reason: Some("Imported from Figma".into()),
                    data: json!({ "source_format": "figma", "figma_node_id": nid, "figma_type": ntype }),
                    ..Default::default()
                })?
            } else {
                let has_img = node
                    .get("fills")
                    .and_then(|v| v.as_array())
                    .map_or(false, |fills| {
                        fills.iter().any(|f| f.get("type").and_then(|v| v.as_str()) == Some("IMAGE"))
                    });
                board_store.put(PutItemRequest {
                    kind: if has_img { "image".into() } else { "note".into() },
                    x: nx,
                    y: ny,
                    width: Some(nw),
                    height: Some(nh),
                    title: Some(name.clone()),
                    layer_path: layer_path.into(),
                    made_by: made_by.into(),
                    reason: Some("Imported from Figma".into()),
                    data: json!({ "text": name, "source_format": "figma", "figma_node_id": nid, "figma_type": ntype }),
                    ..Default::default()
                })?
            };
            if !nid.is_empty() {
                if let Some(iid) = item.get("id").and_then(|v| v.as_str()) {
                    ext_to_item_id.insert(nid, iid.to_string());
                }
            }
            imported_items.push(item);
        }
    } else if detected == "miro" {
        let raw_rows: Vec<&Value> = payload
            .get("data")
            .and_then(|v| v.as_array())
            .or_else(|| payload.get("items").and_then(|v| v.as_array()))
            .into_iter()
            .flatten()
            .filter(|r| r.is_object())
            .collect();
        let mut connectors = Vec::new();
        for row in raw_rows {
            let mtype = row.get("type").and_then(|v| v.as_str()).unwrap_or("").to_ascii_lowercase();
            if mtype == "connector" {
                connectors.push(row);
                continue;
            }
            let pos = row.get("position");
            let geo = row.get("geometry");
            let rdata = row.get("data");
            let mx = pos.and_then(|p| p.get("x")).and_then(|v| v.as_f64()).unwrap_or(0.0) + offset_x;
            let my = pos.and_then(|p| p.get("y")).and_then(|v| v.as_f64()).unwrap_or(0.0) + offset_y;
            let mw = geo.and_then(|g| g.get("width")).and_then(|v| v.as_f64()).unwrap_or(260.0).max(80.0);
            let mh = geo.and_then(|g| g.get("height")).and_then(|v| v.as_f64()).unwrap_or(160.0).max(60.0);
            let mid = row.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let content = rdata
                .and_then(|d| {
                    d.get("content")
                        .or_else(|| d.get("title"))
                        .or_else(|| d.get("description"))
                })
                .and_then(|v| v.as_str())
                .unwrap_or(&mtype)
                .to_string();
            let title = rdata
                .and_then(|d| d.get("title"))
                .and_then(|v| v.as_str())
                .map(String::from)
                .unwrap_or_else(|| {
                    let s: String = content.chars().take(42).collect();
                    if s.is_empty() { mtype.clone() } else { s }
                });
            let mapped_kind = match mtype.as_str() {
                "sticky_note" => "sticky-note",
                "image" => "image",
                "frame" => "board",
                _ => "note",
            };
            let src_url = rdata
                .and_then(|d| d.get("imageUrl").or_else(|| d.get("url")))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let item = board_store.put(PutItemRequest {
                kind: mapped_kind.into(),
                x: mx,
                y: my,
                width: Some(mw),
                height: Some(mh),
                title: Some(title),
                layer_path: layer_path.into(),
                made_by: made_by.into(),
                reason: Some("Imported from Miro".into()),
                data: json!({
                    "text": content,
                    "src": src_url,
                    "source_format": "miro",
                    "miro_id": mid,
                    "miro_type": mtype,
                }),
                ..Default::default()
            })?;
            if !mid.is_empty() {
                if let Some(iid) = item.get("id").and_then(|v| v.as_str()) {
                    ext_to_item_id.insert(mid, iid.to_string());
                }
            }
            imported_items.push(item);
        }

        for conn in connectors {
            let s_id = conn
                .get("startItem")
                .and_then(|s| s.get("id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let e_id = conn
                .get("endItem")
                .and_then(|s| s.get("id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if let (Some(fi), Some(ti)) = (ext_to_item_id.get(s_id), ext_to_item_id.get(e_id)) {
                let cap_text = conn
                    .get("captions")
                    .and_then(|v| v.as_array())
                    .and_then(|a| a.first())
                    .and_then(|c| c.get("content"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                imported_links.push(board_store.link_items(fi, ti, cap_text, made_by)?);
            }
        }
    }

    Ok(json!({
        "ok": true,
        "format": detected,
        "layer_path": layer_path,
        "imported_items": imported_items,
        "imported_marks": imported_marks,
        "imported_links": imported_links,
        "counts": {
            "items": imported_items.len(),
            "marks": imported_marks.len(),
            "links": imported_links.len(),
        },
    }))
}

/// Turn a streaming voice ramble into an incremental radial mind map (port of `layer_io.py#build_voice_ramble_mindmap`).
#[allow(clippy::too_many_arguments)]
pub fn build_voice_ramble_mindmap(
    board_store: &mut SpaceBoardStore,
    utterance: &str,
    made_by: &str,
    layer_path: &str,
    map_id: Option<&str>,
    root_title: Option<&str>,
    origin_x: f64,
    origin_y: f64,
) -> Result<Value, SpaceBoardError> {
    let text = utterance.trim();
    if text.is_empty() {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::EmptyUtterance,
            "empty_utterance",
            "utterance is required",
        ));
    }

    let mid = map_id.map(String::from).unwrap_or_else(|| {
        let h = hex::encode(Sha256::digest(text.as_bytes()));
        format!("mindmap:{}", &h[..10])
    });

    let split_re = Regex::new(
        r"(?i)(?:[.!?;]\s+|\b(?:and also|also|then|next|second|third|finally|because|plus|on top of that|another thing is)\b[:,]?\s+)",
    )
    .expect("valid split regex");

    let mut raw_clauses: Vec<String> = split_re
        .split(text)
        .map(|c| c.trim_matches(|ch: char| " ,:-\u{2013}\u{2014}\t\n".contains(ch)).to_string())
        .filter(|c| !c.is_empty())
        .collect();
    if raw_clauses.is_empty() {
        raw_clauses.push(text.to_string());
    }

    let existing_items: Vec<Value> = board_store
        .list(Some(layer_path), None)
        .into_iter()
        .filter(|it| {
            it.get("data")
                .and_then(|d| d.get("mindmap_id"))
                .and_then(|v| v.as_str())
                == Some(mid.as_str())
        })
        .collect();

    let existing_root = existing_items
        .iter()
        .find(|it| it["data"].get("mindmap_role").and_then(|v| v.as_str()) == Some("root"))
        .cloned();
    let existing_branches: Vec<Value> = existing_items
        .iter()
        .filter(|it| it["data"].get("mindmap_role").and_then(|v| v.as_str()) == Some("branch"))
        .cloned()
        .collect();
    let mut existing_keys: BTreeSet<String> = existing_branches
        .iter()
        .filter_map(|it| {
            it["data"]
                .get("branch_key")
                .and_then(|v| v.as_str())
                .map(|s| s.to_ascii_lowercase())
        })
        .collect();

    let (root_item, branch_clauses) = if let Some(root) = existing_root {
        let mut hist: Vec<Value> = root["data"]
            .get("utterance_history")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        hist.push(Value::String(text.to_string()));
        let rid = root["id"].as_str().unwrap_or("").to_string();
        let updated = board_store.patch_data(&rid, json!({ "utterance_history": hist }), made_by, false)?;
        (updated, raw_clauses)
    } else {
        let inferred_root: String = root_title
            .map(String::from)
            .unwrap_or_else(|| raw_clauses[0].chars().take(64).collect());
        let clauses = if root_title.is_none() && raw_clauses.len() > 1 {
            raw_clauses[1..].to_vec()
        } else {
            raw_clauses
        };
        let created = board_store.put(PutItemRequest {
            kind: "sticky-note".into(),
            title: Some(inferred_root.clone()),
            x: origin_x,
            y: origin_y,
            width: Some(260.0),
            height: Some(130.0),
            layer_path: layer_path.into(),
            made_by: made_by.into(),
            reason: Some(format!("Voice ramble mind map root ({mid})")),
            data: json!({
                "text": inferred_root,
                "tone": "accent",
                "mindmap_id": mid,
                "mindmap_role": "root",
                "utterance_history": [text],
            }),
            ..Default::default()
        })?;
        (created, clauses)
    };

    let rx = root_item.get("x").and_then(|v| v.as_f64()).unwrap_or(origin_x);
    let ry = root_item.get("y").and_then(|v| v.as_f64()).unwrap_or(origin_y);
    let root_id = root_item["id"].as_str().unwrap_or("").to_string();

    let mut new_branches = Vec::new();
    let mut new_links = Vec::new();
    let total_before = existing_branches.len();

    for clause in branch_clauses {
        let key: String = clause
            .to_ascii_lowercase()
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .chars()
            .take(80)
            .collect();
        if key.is_empty() || !existing_keys.insert(key.clone()) {
            continue;
        }
        let idx = total_before + new_branches.len();
        let ring = idx / 6;
        let slot = idx % 6;
        let angle =
            (slot as f64) * (std::f64::consts::TAU / 6.0) - std::f64::consts::FRAC_PI_2
                + (ring as f64) * 0.35;
        let radius_x = 340.0 + (ring as f64) * 240.0;
        let radius_y = 220.0 + (ring as f64) * 160.0;
        let bx = round_n(rx + angle.cos() * radius_x, 2);
        let by = round_n(ry + angle.sin() * radius_y, 2);
        let short_title = if clause.chars().count() > 48 {
            let prefix: String = clause.chars().take(48).collect();
            format!("{prefix}\u{2026}")
        } else {
            clause.clone()
        };
        let branch = board_store.put(PutItemRequest {
            kind: "note".into(),
            title: Some(short_title),
            x: bx,
            y: by,
            width: Some(240.0),
            height: Some(120.0),
            layer_path: layer_path.into(),
            made_by: made_by.into(),
            reason: Some(format!("Voice ramble branch {}", idx + 1)),
            data: json!({
                "text": clause,
                "mindmap_id": mid,
                "mindmap_role": "branch",
                "branch_key": key,
                "branch_index": idx,
            }),
            ..Default::default()
        })?;
        let bid = branch["id"].as_str().unwrap_or("").to_string();
        let link = board_store.link_items(&root_id, &bid, &format!("branch {}", idx + 1), made_by)?;
        new_branches.push(branch);
        new_links.push(link);
    }

    let mut all_branches = existing_branches;
    all_branches.extend(new_branches.clone());
    Ok(json!({
        "ok": true,
        "map_id": mid,
        "layer_path": layer_path,
        "root": board_store.get(&root_id).unwrap_or(root_item),
        "branches": all_branches,
        "new_branches": new_branches,
        "new_links": new_links,
        "total_nodes": 1 + all_branches.len(),
    }))
}
