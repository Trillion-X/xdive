//! Cross-platform input, interrupt, mapping, AX ref-press, and end-of-run cleanup contracts.
//!
//! Pure deterministic Rust union of `keys.py`, `mapping.py`, `events.py`, `ax.py`,
//! `executor.py`, `interrupt.py`, `focus.py`, `quartz.py`, and `windows.py`.

use crate::errors::{Result, ScreenOpsError, ScreenOpsErrorCode};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet};

/// Synthetic event marker written in `kCGEventSourceUserData` (macOS) & `dwExtraInfo` (Windows).
pub const OUR_TAG: u64 = 0x05C7_D1FE;
/// Private CGEventFields matching `Executor.swift` (V76-18a).
pub const WINDOW_ID_FIELD: i32 = 51;
pub const WINDOW_UNDER_POINTER_FIELD: i32 = 91;
pub const WINDOW_THAT_CAN_HANDLE_FIELD: i32 = 92;

pub const SCROLL_PX_PER_LINE: f64 = 40.0;
pub const TYPE_CHUNK: usize = 20;
pub const TYPE_GAP_MS: u64 = 15;
pub const ESC_KEYCODE_MACOS: u32 = 53;
pub const ESC_KEYCODE_WINDOWS: u32 = 0x1B;

/// Modifier bitmasks matching macOS CGEventFlags.
pub fn modifier_flag(key: &str) -> u64 {
    match key {
        "shift" | "rightshift" => 0x0002_0000,
        "control" | "rightcontrol" => 0x0004_0000,
        "option" | "rightoption" => 0x0008_0000,
        "cmd" | "rightcmd" => 0x0010_0000,
        "fn" => 0x0080_0000,
        _ => 0,
    }
}

pub fn is_modifier(key: &str) -> bool {
    modifier_flag(key) != 0
}

pub fn flags_for<'a>(keys: impl IntoIterator<Item = &'a str>) -> u64 {
    keys.into_iter().fold(0_u64, |acc, k| acc | modifier_flag(k))
}

/// Canonical key name -> macOS ANSI virtual key code.
pub fn macos_key_code(key: &str) -> Option<u16> {
    let code = match key {
        "a" => 0, "s" => 1, "d" => 2, "f" => 3, "h" => 4, "g" => 5, "z" => 6, "x" => 7,
        "c" => 8, "v" => 9, "b" => 11, "q" => 12, "w" => 13, "e" => 14, "r" => 15, "y" => 16,
        "t" => 17, "o" => 31, "u" => 32, "i" => 34, "p" => 35, "l" => 37, "j" => 38, "k" => 40,
        "n" => 45, "m" => 46,
        "1" => 18, "2" => 19, "3" => 20, "4" => 21, "6" => 22, "5" => 23, "9" => 25, "7" => 26,
        "8" => 28, "0" => 29,
        "=" | "+" => 24, "-" => 27, "]" => 30, "[" => 33, "'" => 39, ";" => 41, "\\" => 42,
        "," => 43, "/" => 44, "." => 47, "`" => 50,
        "return" => 36, "tab" => 48, "space" => 49, "delete" => 51, "escape" => 53,
        "forwarddelete" => 117, "home" => 115, "end" => 119, "pageup" => 116, "pagedown" => 121,
        "left" => 123, "right" => 124, "down" => 125, "up" => 126, "help" => 114, "capslock" => 57,
        "f1" => 122, "f2" => 120, "f3" => 99, "f4" => 118, "f5" => 96, "f6" => 97, "f7" => 98,
        "f8" => 100, "f9" => 101, "f10" => 109, "f11" => 103, "f12" => 111,
        "volumeup" => 72, "volumedown" => 73, "mute" => 74,
        "cmd" => 55, "shift" => 56, "option" => 58, "control" => 59, "fn" => 63,
        "rightcmd" => 54, "rightshift" => 60, "rightoption" => 61, "rightcontrol" => 62,
        _ => return None,
    };
    Some(code)
}

/// Canonical key name -> Windows virtual-key code (`VK_NAMES` parity).
pub fn windows_vk_code(key: &str) -> Option<u16> {
    if key.len() == 1 {
        let b = key.as_bytes()[0];
        if b.is_ascii_lowercase() {
            return Some(b.to_ascii_uppercase() as u16);
        }
        if b.is_ascii_digit() {
            return Some(b as u16);
        }
    }
    let code = match key {
        "=" | "+" => 0xBB, "-" => 0xBD, "[" => 0xDB, "]" => 0xDD, "'" => 0xDE, ";" => 0xBA,
        "\\" => 0xDC, "," => 0xBC, "/" => 0xBF, "." => 0xBE, "`" => 0xC0,
        "return" => 0x0D, "tab" => 0x09, "space" => 0x20, "delete" => 0x08, "escape" => 0x1B,
        "forwarddelete" => 0x2E, "home" => 0x24, "end" => 0x23, "pageup" => 0x21,
        "pagedown" => 0x22, "left" => 0x25, "up" => 0x26, "right" => 0x27, "down" => 0x28,
        "help" => 0x2F, "capslock" => 0x14,
        "f1" => 0x70, "f2" => 0x71, "f3" => 0x72, "f4" => 0x73, "f5" => 0x74, "f6" => 0x75,
        "f7" => 0x76, "f8" => 0x77, "f9" => 0x78, "f10" => 0x79, "f11" => 0x7A, "f12" => 0x7B,
        "volumeup" => 0xAF, "volumedown" => 0xAE, "mute" => 0xAD,
        "cmd" => 0x5B, "shift" => 0xA0, "option" => 0xA4, "control" => 0xA2,
        "rightcmd" => 0x5C, "rightshift" => 0xA1, "rightoption" => 0xA5, "rightcontrol" => 0xA3,
        _ => return None,
    };
    Some(code)
}

pub fn is_windows_extended_vk(vk: u16) -> bool {
    matches!(
        vk,
        0x2D | 0x2E | 0x24 | 0x23 | 0x21 | 0x22 | 0x25 | 0x26 | 0x27 | 0x28
            | 0x90 | 0x2C | 0x91 | 0x5B | 0x5C | 0xA3 | 0xA5
    )
}

/// Normalize a key name or alias to its canonical cross-platform key name.
pub fn normalize_key(name: &str, platform: &str) -> Option<String> {
    let k = name.trim().to_lowercase();
    if k.is_empty() {
        return None;
    }
    if k.chars().count() == 1 && macos_key_code(&k).is_some() {
        return Some(k);
    }
    if platform == "windows" && k == "delete" {
        return Some("forwarddelete".to_string());
    }
    let mapped = match k.as_str() {
        "command" | "meta" | "super" | "win" | "⌘" => "cmd",
        "rightwin" => "rightcmd",
        "rightalt" => "rightoption",
        "rightctrl" => "rightcontrol",
        "alt" | "opt" | "⌥" => "option",
        "ctrl" | "ctl" | "⌃" => "control",
        "⇧" => "shift",
        "enter" | "ret" | "↩" => "return",
        "esc" => "escape",
        "backspace" | "bksp" => "delete",
        "del" => "forwarddelete",
        "pgup" | "page_up" => "pageup",
        "pgdn" | "page_down" => "pagedown",
        "arrowleft" => "left",
        "arrowright" => "right",
        "arrowup" => "up",
        "arrowdown" => "down",
        "spacebar" => "space",
        "minus" => "-",
        "equal" | "equals" => "=",
        "comma" => ",",
        "period" => ".",
        "slash" => "/",
        "backslash" => "\\",
        "semicolon" => ";",
        "quote" => "'",
        "backtick" | "grave" => "`",
        "plus" => "+",
        other => other,
    };
    macos_key_code(mapped).map(|_| mapped.to_string())
}

/// Parse `"cmd+shift+t"` -> `Some(["cmd", "shift", "t"])`, handling `"cmd++"` -> `["cmd", "+"]`.
pub fn parse_combo(combo: &str, platform: &str) -> Option<Vec<String>> {
    let text = combo.trim();
    if text.is_empty() || text == "+" {
        return None;
    }
    let stripped = text.replace(' ', "");
    let mut parts: Vec<&str> = stripped.split('+').collect();
    if stripped.ends_with("++") && parts.len() >= 2 && parts.last() == Some(&"") {
        let new_len = parts.len() - 2;
        parts.truncate(new_len);
        parts.push("+");
    }
    let mut out = Vec::with_capacity(parts.len());
    for part in parts {
        if part.is_empty() {
            return None;
        }
        let norm = normalize_key(part, platform)?;
        out.push(norm);
    }
    if out.is_empty() { None } else { Some(out) }
}

/// Virtual-screen pixel -> Windows `SendInput` ABSOLUTE `0..=65535` coordinates.
pub fn normalize_absolute(
    x: f64,
    y: f64,
    left: i32,
    top: i32,
    width: i32,
    height: i32,
) -> (u32, u32) {
    fn axis(value: f64, origin: i32, span: i32) -> u32 {
        if span <= 1 || !value.is_finite() {
            return 0;
        }
        let scaled = ((value - origin as f64) * 65535.0 / (span - 1) as f64).round();
        scaled.clamp(0.0, 65535.0) as u32
    }
    (axis(x, left, width), axis(y, top, height))
}

/// Screenshot pixels <-> global display points (`mapping.py` parity).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct DisplayMapping {
    pub shot_w: u32,
    pub shot_h: u32,
    pub origin_x: f64,
    pub origin_y: f64,
    pub width_pt: f64,
    pub height_pt: f64,
    #[serde(default)]
    pub display_id: u32,
}

impl DisplayMapping {
    pub fn validate(&self) -> Result<()> {
        if self.shot_w == 0
            || self.shot_h == 0
            || !self.origin_x.is_finite()
            || !self.origin_y.is_finite()
            || !self.width_pt.is_finite()
            || !self.height_pt.is_finite()
            || self.width_pt <= 0.0
            || self.height_pt <= 0.0
        {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::InvalidInputData,
                "invalid_display_mapping",
                "DisplayMapping requires positive dimensions and finite coordinates",
            ));
        }
        Ok(())
    }

    pub fn to_global(&self, x: f64, y: f64) -> Result<(f64, f64)> {
        self.validate()?;
        if !x.is_finite() || !y.is_finite() {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::InvalidInputData,
                "non_finite_coordinate",
                "coordinate x and y must be finite",
            ));
        }
        let cx = x.clamp(0.0, (self.shot_w - 1) as f64);
        let cy = y.clamp(0.0, (self.shot_h - 1) as f64);
        let gx = self.origin_x + (cx + 0.5) * self.width_pt / (self.shot_w as f64);
        let gy = self.origin_y + (cy + 0.5) * self.height_pt / (self.shot_h as f64);
        Ok(((gx * 10.0).round() / 10.0, (gy * 10.0).round() / 10.0))
    }

    pub fn to_shot(&self, gx: f64, gy: f64) -> Option<(u32, u32)> {
        if self.validate().is_err() || !gx.is_finite() || !gy.is_finite() {
            return None;
        }
        let lx = gx - self.origin_x;
        let ly = gy - self.origin_y;
        if !(0.0 <= lx && lx < self.width_pt && 0.0 <= ly && ly < self.height_pt) {
            return None;
        }
        let sx = (lx * (self.shot_w as f64) / self.width_pt).floor() as u32;
        let sy = (ly * (self.shot_h as f64) / self.height_pt).floor() as u32;
        Some((sx, sy))
    }

    pub fn scale_delta(&self, dx: f64, dy: f64) -> (f64, f64) {
        if self.shot_w == 0 || self.shot_h == 0 {
            return (0.0, 0.0);
        }
        (
            dx * self.width_pt / (self.shot_w as f64),
            dy * self.height_pt / (self.shot_h as f64),
        )
    }
}

/// Pure OS input event contract (`events.py` parity).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct OsEvent {
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub x: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub y: Option<f64>,
    #[serde(default = "default_left")]
    pub button: String,
    #[serde(default = "default_one")]
    pub click_state: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub keycode: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    #[serde(default)]
    pub flags: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(default)]
    pub dx: i32,
    #[serde(default)]
    pub dy: i32,
    #[serde(default)]
    pub ms: u64,
}

fn default_left() -> String {
    "left".to_string()
}

fn default_one() -> u32 {
    1
}

impl OsEvent {
    pub fn simple(kind: &str) -> Self {
        Self {
            kind: kind.to_string(),
            x: None,
            y: None,
            button: "left".to_string(),
            click_state: 1,
            keycode: None,
            key: None,
            flags: 0,
            text: None,
            dx: 0,
            dy: 0,
            ms: 0,
        }
    }

    pub fn describe(&self) -> String {
        match self.kind.as_str() {
            "mouse_move" | "mouse_down" | "mouse_up" | "mouse_drag" => {
                let extra = if self.kind != "mouse_move" {
                    format!(" {}", self.button)
                } else {
                    String::new()
                };
                let cs = if matches!(self.kind.as_str(), "mouse_down" | "mouse_up")
                    && self.click_state > 1
                {
                    format!(" n={}", self.click_state)
                } else {
                    String::new()
                };
                let fl = if self.flags != 0 {
                    format!(" flags=0x{:x}", self.flags)
                } else {
                    String::new()
                };
                let where_str = match (self.x, self.y) {
                    (Some(x), Some(y)) => format!("{x:.1},{y:.1}"),
                    _ => "cursor".to_string(),
                };
                format!("{}({where_str}){extra}{cs}{fl}", self.kind)
            }
            "key_down" | "key_up" => {
                let fl = if self.flags != 0 {
                    format!(" flags=0x{:x}", self.flags)
                } else {
                    String::new()
                };
                let kc = self.keycode.unwrap_or(0);
                format!(
                    "{}({}=0x{kc:02x}){fl}",
                    self.kind,
                    self.key.as_deref().unwrap_or("")
                )
            }
            "scroll" => format!(
                "scroll({:.1},{:.1} dx={} dy={})",
                self.x.unwrap_or(0.0),
                self.y.unwrap_or(0.0),
                self.dx,
                self.dy
            ),
            "unicode" => {
                let t = self.text.as_deref().unwrap_or("");
                let truncated: String = t.chars().take(40).collect();
                let ell = if t.chars().count() > 40 { "..." } else { "" };
                format!("unicode({truncated:?}{ell})")
            }
            "sleep" => format!("sleep({}ms)", self.ms),
            other => other.to_string(),
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct HeldState {
    #[serde(default)]
    pub keys: Vec<String>,
    #[serde(default)]
    pub button: Option<String>,
}

impl HeldState {
    pub fn flags(&self) -> u64 {
        flags_for(self.keys.iter().map(String::as_str).filter(|k| is_modifier(k)))
    }

    pub fn describe(&self) -> String {
        let mut parts = self.keys.clone();
        if let Some(btn) = &self.button {
            parts.push(format!("mouse:{btn}"));
        }
        if parts.is_empty() {
            "none".to_string()
        } else {
            parts.join(", ")
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InputCommand {
    pub verb: String,
    #[serde(default)]
    pub args: BTreeMap<String, serde_json::Value>,
    #[serde(default)]
    pub max_type_chars: Option<usize>,
}

pub fn type_refusal(n: usize, limit: usize) -> Option<String> {
    if n <= limit {
        return None;
    }
    Some(format!(
        "type of {n} characters refused: this computer types at most {limit} characters in one \
         type line. Nothing was typed. Split the text into type lines of at most {limit} characters each."
    ))
}

/// Translate one command into deterministic OS input events (`plan_events` parity).
pub fn plan_events(
    cmd: &InputCommand,
    mapping: Option<&DisplayMapping>,
    held: &mut HeldState,
) -> Result<Vec<OsEvent>> {
    let f = held.flags();
    let v = cmd.verb.as_str();
    let req_map = || -> Result<&DisplayMapping> {
        mapping.ok_or_else(|| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::MissingFrameMapping,
                "missing_frame_mapping",
                "pointer command without a frame mapping",
            )
        })
    };

    let arg_f64 = |k: &str| -> Result<f64> {
        cmd.args
            .get(k)
            .and_then(|v| v.as_f64())
            .filter(|n| n.is_finite())
            .ok_or_else(|| {
                ScreenOpsError::new(
                    ScreenOpsErrorCode::InvalidInputData,
                    "missing_arg",
                    format!("missing or non-finite numeric arg '{k}'"),
                )
            })
    };

    match v {
        "move" => {
            let (x, y) = req_map()?.to_global(arg_f64("x")?, arg_f64("y")?)?;
            if let Some(btn) = &held.button {
                let mut ev = OsEvent::simple("mouse_drag");
                ev.x = Some(x);
                ev.y = Some(y);
                ev.button = btn.clone();
                ev.flags = f;
                Ok(vec![ev])
            } else {
                let mut ev = OsEvent::simple("mouse_move");
                ev.x = Some(x);
                ev.y = Some(y);
                ev.flags = f;
                Ok(vec![ev])
            }
        }
        "click" | "double" => {
            let (x, y) = req_map()?.to_global(arg_f64("x")?, arg_f64("y")?)?;
            let button = cmd
                .args
                .get("button")
                .and_then(|v| v.as_str())
                .unwrap_or("left")
                .to_string();
            let count = if v == "double" {
                2
            } else {
                cmd.args
                    .get("count")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(1)
                    .clamp(1, 5) as u32
            };
            let mut evs = Vec::with_capacity(1 + 2 * count as usize);
            let mut mv = OsEvent::simple("mouse_move");
            mv.x = Some(x);
            mv.y = Some(y);
            mv.flags = f;
            evs.push(mv);
            for n in 1..=count {
                let mut dn = OsEvent::simple("mouse_down");
                dn.x = Some(x);
                dn.y = Some(y);
                dn.button = button.clone();
                dn.click_state = n;
                dn.flags = f;
                evs.push(dn);
                let mut up = OsEvent::simple("mouse_up");
                up.x = Some(x);
                up.y = Some(y);
                up.button = button.clone();
                up.click_state = n;
                up.flags = f;
                evs.push(up);
            }
            Ok(evs)
        }
        "drag" => {
            let m = req_map()?;
            let (x1, y1) = m.to_global(arg_f64("x1")?, arg_f64("y1")?)?;
            let (x2, y2) = m.to_global(arg_f64("x2")?, arg_f64("y2")?)?;
            let mut evs = Vec::with_capacity(20);
            let mut mv = OsEvent::simple("mouse_move");
            mv.x = Some(x1);
            mv.y = Some(y1);
            mv.flags = f;
            evs.push(mv);
            let mut dn = OsEvent::simple("mouse_down");
            dn.x = Some(x1);
            dn.y = Some(y1);
            dn.flags = f;
            evs.push(dn);
            let mut sl = OsEvent::simple("sleep");
            sl.ms = 50;
            evs.push(sl);
            let steps = 8;
            for i in 1..=steps {
                let frac = (i as f64) / (steps as f64);
                let mut dr = OsEvent::simple("mouse_drag");
                dr.x = Some(x1 + (x2 - x1) * frac);
                dr.y = Some(y1 + (y2 - y1) * frac);
                dr.flags = f;
                evs.push(dr);
                let mut s = OsEvent::simple("sleep");
                s.ms = 12;
                evs.push(s);
            }
            let mut up = OsEvent::simple("mouse_up");
            up.x = Some(x2);
            up.y = Some(y2);
            up.flags = f;
            evs.push(up);
            Ok(evs)
        }
        "scroll" => {
            let (x, y) = req_map()?.to_global(arg_f64("x")?, arg_f64("y")?)?;
            let dx_raw = cmd.args.get("dx").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let dy_raw = cmd.args.get("dy").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let mut lines_y = if dy_raw != 0.0 {
                -(dy_raw / SCROLL_PX_PER_LINE).round() as i32
            } else {
                0
            };
            let mut lines_x = if dx_raw != 0.0 {
                -(dx_raw / SCROLL_PX_PER_LINE).round() as i32
            } else {
                0
            };
            if dy_raw != 0.0 && lines_y == 0 {
                lines_y = if dy_raw > 0.0 { -1 } else { 1 };
            }
            if dx_raw != 0.0 && lines_x == 0 {
                lines_x = if dx_raw > 0.0 { -1 } else { 1 };
            }
            let mut mv = OsEvent::simple("mouse_move");
            mv.x = Some(x);
            mv.y = Some(y);
            mv.flags = f;
            let mut sc = OsEvent::simple("scroll");
            sc.x = Some(x);
            sc.y = Some(y);
            sc.dx = lines_x;
            sc.dy = lines_y;
            sc.flags = f;
            Ok(vec![mv, sc])
        }
        "type" => {
            let text = cmd
                .args
                .get("text")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if let Some(limit) = cmd.max_type_chars {
                if let Some(msg) = type_refusal(text.chars().count(), limit) {
                    return Err(ScreenOpsError::new(
                        ScreenOpsErrorCode::TypeLimitExceeded,
                        "type_limit_exceeded",
                        msg,
                    ));
                }
            }
            let chars: Vec<char> = text.chars().collect();
            let mut evs = Vec::new();
            for chunk in chars.chunks(TYPE_CHUNK) {
                let mut ev = OsEvent::simple("unicode");
                ev.text = Some(chunk.iter().collect());
                ev.flags = f;
                evs.push(ev);
            }
            Ok(evs)
        }
        "press" => {
            let keys: Vec<String> = cmd
                .args
                .get("keys")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| v.as_str().map(String::from))
                        .collect()
                })
                .unwrap_or_default();
            let mods: Vec<&str> = keys.iter().map(String::as_str).filter(|k| is_modifier(k)).collect();
            let mains: Vec<&str> = keys.iter().map(String::as_str).filter(|k| !is_modifier(k)).collect();
            let all_flags = f | flags_for(mods.iter().copied());
            let mut evs = Vec::new();
            let mut acc = f;
            for m in &mods {
                let kc = macos_key_code(m).ok_or_else(|| {
                    ScreenOpsError::new(
                        ScreenOpsErrorCode::UnknownKeyName,
                        "unknown_key",
                        format!("unknown key '{m}'"),
                    )
                })?;
                acc |= modifier_flag(m);
                let mut ev = OsEvent::simple("key_down");
                ev.keycode = Some(kc);
                ev.key = Some((*m).to_string());
                ev.flags = acc;
                evs.push(ev);
            }
            for k in &mains {
                let kc = macos_key_code(k).ok_or_else(|| {
                    ScreenOpsError::new(
                        ScreenOpsErrorCode::UnknownKeyName,
                        "unknown_key",
                        format!("unknown key '{k}'"),
                    )
                })?;
                let mut dn = OsEvent::simple("key_down");
                dn.keycode = Some(kc);
                dn.key = Some((*k).to_string());
                dn.flags = all_flags;
                evs.push(dn);
                let mut up = OsEvent::simple("key_up");
                up.keycode = Some(kc);
                up.key = Some((*k).to_string());
                up.flags = all_flags;
                evs.push(up);
            }
            for m in mods.iter().rev() {
                if let Some(kc) = macos_key_code(m) {
                    acc = (acc & !modifier_flag(m)) | f;
                    let mut ev = OsEvent::simple("key_up");
                    ev.keycode = Some(kc);
                    ev.key = Some((*m).to_string());
                    ev.flags = acc;
                    evs.push(ev);
                }
            }
            Ok(evs)
        }
        "hold" => {
            let key = cmd.args.get("key").and_then(|v| v.as_str()).unwrap_or("");
            if key == "mouse" {
                if held.button.is_some() {
                    return Ok(vec![]);
                }
                let btn = cmd
                    .args
                    .get("button")
                    .and_then(|v| v.as_str())
                    .unwrap_or("left")
                    .to_string();
                held.button = Some(btn.clone());
                let mut ev = OsEvent::simple("mouse_down");
                ev.button = btn;
                ev.flags = f;
                return Ok(vec![ev]);
            }
            if held.keys.iter().any(|k| k == key) {
                return Ok(vec![]);
            }
            let kc = macos_key_code(key).ok_or_else(|| {
                ScreenOpsError::new(
                    ScreenOpsErrorCode::UnknownKeyName,
                    "unknown_key",
                    format!("unknown key '{key}'"),
                )
            })?;
            held.keys.push(key.to_string());
            let mut ev = OsEvent::simple("key_down");
            ev.keycode = Some(kc);
            ev.key = Some(key.to_string());
            ev.flags = held.flags();
            Ok(vec![ev])
        }
        "release" => {
            let key = cmd.args.get("key").and_then(|v| v.as_str()).unwrap_or("");
            if key == "mouse" {
                let Some(btn) = held.button.take() else {
                    return Ok(vec![]);
                };
                let mut ev = OsEvent::simple("mouse_up");
                ev.button = btn;
                ev.flags = f;
                return Ok(vec![ev]);
            }
            if key == "all" {
                return Ok(release_all(held));
            }
            let Some(pos) = held.keys.iter().position(|k| k == key) else {
                return Ok(vec![]);
            };
            held.keys.remove(pos);
            let kc = macos_key_code(key).ok_or_else(|| {
                ScreenOpsError::new(
                    ScreenOpsErrorCode::UnknownKeyName,
                    "unknown_key",
                    format!("unknown key '{key}'"),
                )
            })?;
            let mut ev = OsEvent::simple("key_up");
            ev.keycode = Some(kc);
            ev.key = Some(key.to_string());
            ev.flags = held.flags();
            Ok(vec![ev])
        }
        "wait" => {
            let ms = cmd.args.get("ms").and_then(|v| v.as_u64()).unwrap_or(0);
            let mut ev = OsEvent::simple("sleep");
            ev.ms = ms;
            Ok(vec![ev])
        }
        _ => Ok(vec![]),
    }
}

pub fn release_all(held: &mut HeldState) -> Vec<OsEvent> {
    let mut evs = Vec::new();
    if let Some(btn) = held.button.take() {
        let mut ev = OsEvent::simple("mouse_up");
        ev.button = btn;
        evs.push(ev);
    }
    while let Some(k) = held.keys.pop() {
        let mut ev = OsEvent::simple("key_up");
        ev.keycode = macos_key_code(&k);
        ev.key = Some(k);
        ev.flags = held.flags();
        evs.push(ev);
    }
    evs
}

/// V75-C ref-only AXPress contract: NEVER falls back to global coordinate clicks.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AxElement {
    #[serde(default)]
    pub role: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub value: String,
    #[serde(default)]
    pub x: f64,
    #[serde(default)]
    pub y: f64,
    #[serde(default)]
    pub w: f64,
    #[serde(default)]
    pub h: f64,
    #[serde(default)]
    pub ref_id: Option<String>,
}

impl AxElement {
    pub fn label(&self) -> String {
        let name = if !self.title.is_empty() {
            self.title.as_str()
        } else if !self.description.is_empty() {
            self.description.as_str()
        } else {
            self.value.as_str()
        };
        let clean: String = name.replace('\n', " ").chars().take(60).collect();
        let role = self.role.strip_prefix("AX").unwrap_or(&self.role);
        let role_str = if role.is_empty() { "element" } else { role };
        format!("{role_str} {clean:?}").trim().to_string()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AxPressResult {
    pub ok: bool,
    pub reason: String,
}

/// V75-C ref-only AXPress: fails closed with `GlobalCoordinateClickExcluded` if
/// `allow_coordinate_fallback == true`.
pub fn press_ref<F>(
    element: &AxElement,
    allow_coordinate_fallback: bool,
    perform_press: F,
) -> Result<AxPressResult>
where
    F: FnOnce(&str) -> bool,
{
    if allow_coordinate_fallback {
        return Err(ScreenOpsError::new(
            ScreenOpsErrorCode::GlobalCoordinateClickExcluded,
            "global_coordinate_click_excluded",
            "Global coordinate clicks are excluded under the V75-C AX ref-press path.",
        )
        .with_context(json!({ "role": element.role })));
    }
    let Some(ref_id) = element.ref_id.as_deref().filter(|s| !s.trim().is_empty()) else {
        return Ok(AxPressResult {
            ok: false,
            reason: "missing_ref".to_string(),
        });
    };
    if perform_press(ref_id) {
        Ok(AxPressResult {
            ok: true,
            reason: "ok".to_string(),
        })
    } else {
        Ok(AxPressResult {
            ok: false,
            reason: "ax_press_failed".to_string(),
        })
    }
}

/// V76-18c run-start vs run-end app snapshot and cleanup report contracts.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppSnapshot {
    pub running_apps: Vec<String>,
    pub frontmost_app: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CleanupReport {
    pub released_events: Vec<OsEvent>,
    pub leftover_held_keys: Vec<String>,
    pub leftover_held_button: Option<String>,
    pub terminated_pids: Vec<u32>,
    pub leftover_owned_pids: Vec<u32>,
    pub added_apps: Vec<String>,
    pub removed_apps: Vec<String>,
    pub frontmost_changed: bool,
    pub start_frontmost: Option<String>,
    pub end_frontmost: Option<String>,
}

impl CleanupReport {
    pub fn leftover_held_count(&self) -> usize {
        self.leftover_held_keys.len() + usize::from(self.leftover_held_button.is_some())
    }

    pub fn apps_changed_count(&self) -> usize {
        self.added_apps.len() + self.removed_apps.len() + usize::from(self.frontmost_changed)
    }

    pub fn is_clean(&self) -> bool {
        self.leftover_held_count() == 0
            && self.leftover_owned_pids.is_empty()
            && self.apps_changed_count() == 0
    }
}

pub fn build_cleanup_report(
    released_events: Vec<OsEvent>,
    held: &HeldState,
    terminated_pids: Vec<u32>,
    leftover_owned_pids: Vec<u32>,
    start_snap: Option<&AppSnapshot>,
    end_snap: &AppSnapshot,
) -> CleanupReport {
    let mut added = Vec::new();
    let mut removed = Vec::new();
    let mut front_changed = false;
    if let Some(start) = start_snap {
        let s_set: BTreeSet<&String> = start.running_apps.iter().collect();
        let e_set: BTreeSet<&String> = end_snap.running_apps.iter().collect();
        added = e_set.difference(&s_set).map(|s| (*s).clone()).collect();
        removed = s_set.difference(&e_set).map(|s| (*s).clone()).collect();
        front_changed = start.frontmost_app != end_snap.frontmost_app;
    }
    CleanupReport {
        released_events,
        leftover_held_keys: held.keys.clone(),
        leftover_held_button: held.button.clone(),
        terminated_pids,
        leftover_owned_pids,
        added_apps: added,
        removed_apps: removed,
        frontmost_changed: front_changed,
        start_frontmost: start_snap.and_then(|s| s.frontmost_app.clone()),
        end_frontmost: end_snap.frontmost_app.clone(),
    }
}

/// Listen-only interrupt & double-Escape kill switch contract (`interrupt.py` parity).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UserInputMonitorState {
    pub esc_keycode: u32,
    pub double_esc_window_s: f64,
    pub stopped: bool,
    pub stop_reason: Option<String>,
    pub last_escape_s: Option<f64>,
    pub last_user_input_s: Option<f64>,
    pub user_events: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum MonitorEventOutcome {
    IgnoredTagged,
    KillSwitchTriggered,
    UserInputRecorded,
}

impl UserInputMonitorState {
    pub fn new(platform: &str) -> Self {
        let esc = if platform == "windows" {
            ESC_KEYCODE_WINDOWS
        } else {
            ESC_KEYCODE_MACOS
        };
        Self {
            esc_keycode: esc,
            double_esc_window_s: 1.0,
            stopped: false,
            stop_reason: None,
            last_escape_s: None,
            last_user_input_s: None,
            user_events: 0,
        }
    }

    pub fn handle(
        &mut self,
        kind: &str,
        keycode: Option<u32>,
        tagged: bool,
        now_s: f64,
    ) -> MonitorEventOutcome {
        if tagged {
            return MonitorEventOutcome::IgnoredTagged;
        }
        if kind == "key_down" && keycode == Some(self.esc_keycode) {
            if let Some(prev) = self.last_escape_s {
                if (now_s - prev) >= 0.0 && (now_s - prev) <= self.double_esc_window_s {
                    self.stopped = true;
                    self.stop_reason = Some("double_escape".to_string());
                    self.last_escape_s = Some(now_s);
                    return MonitorEventOutcome::KillSwitchTriggered;
                }
            }
            self.last_escape_s = Some(now_s);
        }
        self.last_user_input_s = Some(now_s);
        self.user_events += 1;
        MonitorEventOutcome::UserInputRecorded
    }

    pub fn idle_for(&self, now_s: f64) -> f64 {
        match self.last_user_input_s {
            Some(last) => (now_s - last).max(0.0),
            None => f64::INFINITY,
        }
    }
}

/// Cross-platform front-app focus contract (`focus.py` parity).
pub trait FrontAppController {
    fn front_pid(&self) -> Option<u32>;
    fn activate(&mut self, pid: u32) -> bool;
    fn open_app(&mut self, pid: u32) -> bool;
}

/// Bring `pid` to front and read back confirmation: `"already"`, `"activate"`, `"open"`, or `None`.
/// Sleeps `poll_interval_ms` between readback polls (matching `focus.py:REFOCUS_POLL_S = 50ms`).
pub fn bring_to_front<C: FrontAppController>(
    front: &mut C,
    pid: u32,
    poll_attempts: usize,
    poll_interval_ms: u64,
) -> Option<&'static str> {
    if front.front_pid() == Some(pid) {
        return Some("already");
    }
    let polls = poll_attempts.max(1);
    let interval = std::time::Duration::from_millis(poll_interval_ms);
    if front.activate(pid) {
        for _ in 0..polls {
            if !interval.is_zero() {
                std::thread::sleep(interval);
            }
            if front.front_pid() == Some(pid) {
                return Some("activate");
            }
        }
    }
    if front.open_app(pid) {
        for _ in 0..polls {
            if !interval.is_zero() {
                std::thread::sleep(interval);
            }
            if front.front_pid() == Some(pid) {
                return Some("open");
            }
        }
    }
    None
}
