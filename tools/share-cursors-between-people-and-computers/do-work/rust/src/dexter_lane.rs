//! Pure-Rust Dexter Protocol-106 Pointer Lane (`point/wire.py`, `point/gestures.py`, `point/dexter.py`).
//! - Strict MessagePack encoder & fail-closed decoder (zero external msgpack crate!)
//! - Dexter row-to-gesture classifier (`classify_dexter_rows`) & hold-safe `DexterLane` command emitter
//! - URL credential/scheme/path validator (`check_dexter_url`), loopback/proxy/cleartext checks,
//!   RGB luminance `lit_bbox_rgb`, step pacer (`DexterStepsPacer`), and bounded press/scroll guard.

use crate::perception_error::{check_finite, clamp, PerceptionError};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, VecDeque};
use std::io::{Read, Write};
use std::net::{IpAddr, TcpStream, ToSocketAddrs};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

pub const PROTOCOL_VERSION: i64 = 106;
pub const STATE_WIDTH: usize = 5;
pub const ROW_WIDTH: usize = 5;
pub const MAX_ROWS: usize = 64;
pub const MOVE_MIN_PX: i64 = 3;
pub const DRAG_MIN_PX: i64 = 4;
pub const SCROLL_PX: i64 = 40;
pub const LIT_THRESHOLD: u8 = 24;
pub const CURSOR_POLYGON: [(i64, i64); 7] = [
    (0, 0),
    (0, 17),
    (4, 13),
    (7, 20),
    (10, 19),
    (7, 12),
    (12, 12),
];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Rect {
    pub x: i64,
    pub y: i64,
    pub w: i64,
    pub h: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ServerConfig {
    pub control_hz: i64,
    pub request_stride: i64,
    pub images_per_request: i64,
    pub image_stride: i64,
    pub image_on_every_capture: bool,
    pub button_threshold: f64,
    pub cursor_deadzone: f64,
    pub scroll_threshold: f64,
    pub scroll_gain: f64,
    pub combine: String,
    pub model: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DexterActions {
    pub session_id: String,
    pub rows: Vec<[f64; 5]>,
    pub first_frame_id: i64,
    pub read_frame_id: i64,
    pub inference_ms: f64,
    pub step_status: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", content = "value", rename_all = "snake_case")]
pub enum ServerMessage {
    ServerConfig(ServerConfig),
    ViewSet(Rect),
    ViewRefused(String),
    WarmupDone,
    Keepalive,
    SessionReady(String),
    SessionEnded(String),
    ObsAck { session_id: String, frame_id: i64 },
    Actions(DexterActions),
}

pub fn is_valid_session_id(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 64
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

// ---------------------------------------------------------------------------
// Minimal Strict Pure-Rust MessagePack Value & Codec (Spec-compliant)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub enum MpVal {
    Nil,
    Bool(bool),
    Int(i64),
    Float(f64),
    Str(String),
    Bin(Vec<u8>),
    Array(Vec<MpVal>),
    Map(BTreeMap<String, MpVal>),
}

fn mp_write_str(buf: &mut Vec<u8>, s: &str) {
    let b = s.as_bytes();
    let n = b.len();
    if n <= 31 {
        buf.push(0xa0 | (n as u8));
    } else if n <= 0xff {
        buf.push(0xd9);
        buf.push(n as u8);
    } else if n <= 0xffff {
        buf.push(0xda);
        buf.extend_from_slice(&(n as u16).to_be_bytes());
    } else {
        buf.push(0xdb);
        buf.extend_from_slice(&(n as u32).to_be_bytes());
    }
    buf.extend_from_slice(b);
}

fn mp_write_bin(buf: &mut Vec<u8>, b: &[u8]) {
    let n = b.len();
    if n <= 0xff {
        buf.push(0xc4);
        buf.push(n as u8);
    } else if n <= 0xffff {
        buf.push(0xc5);
        buf.extend_from_slice(&(n as u16).to_be_bytes());
    } else {
        buf.push(0xc6);
        buf.extend_from_slice(&(n as u32).to_be_bytes());
    }
    buf.extend_from_slice(b);
}

fn mp_write_int(buf: &mut Vec<u8>, v: i64) {
    if (0..=127).contains(&v) {
        buf.push(v as u8);
    } else if (-32..0).contains(&v) {
        buf.push(v as i8 as u8);
    } else if (0..=0xff).contains(&v) {
        buf.push(0xcc);
        buf.push(v as u8);
    } else if (0..=0xffff).contains(&v) {
        buf.push(0xcd);
        buf.extend_from_slice(&(v as u16).to_be_bytes());
    } else if (0..=0xffff_ffff).contains(&v) {
        buf.push(0xce);
        buf.extend_from_slice(&(v as u32).to_be_bytes());
    } else if v >= 0 {
        buf.push(0xcf);
        buf.extend_from_slice(&(v as u64).to_be_bytes());
    } else if v >= i8::MIN as i64 {
        buf.push(0xd0);
        buf.push(v as i8 as u8);
    } else if v >= i16::MIN as i64 {
        buf.push(0xd1);
        buf.extend_from_slice(&(v as i16).to_be_bytes());
    } else if v >= i32::MIN as i64 {
        buf.push(0xd2);
        buf.extend_from_slice(&(v as i32).to_be_bytes());
    } else {
        buf.push(0xd3);
        buf.extend_from_slice(&v.to_be_bytes());
    }
}

pub fn mp_encode(val: &MpVal, buf: &mut Vec<u8>) {
    match val {
        MpVal::Nil => buf.push(0xc0),
        MpVal::Bool(false) => buf.push(0xc2),
        MpVal::Bool(true) => buf.push(0xc3),
        MpVal::Int(i) => mp_write_int(buf, *i),
        MpVal::Float(f) => {
            buf.push(0xcb);
            buf.extend_from_slice(&f.to_be_bytes());
        }
        MpVal::Str(s) => mp_write_str(buf, s),
        MpVal::Bin(b) => mp_write_bin(buf, b),
        MpVal::Array(arr) => {
            let n = arr.len();
            if n <= 15 {
                buf.push(0x90 | (n as u8));
            } else if n <= 0xffff {
                buf.push(0xdc);
                buf.extend_from_slice(&(n as u16).to_be_bytes());
            } else {
                buf.push(0xdd);
                buf.extend_from_slice(&(n as u32).to_be_bytes());
            }
            for item in arr {
                mp_encode(item, buf);
            }
        }
        MpVal::Map(map) => {
            let n = map.len();
            if n <= 15 {
                buf.push(0x80 | (n as u8));
            } else if n <= 0xffff {
                buf.push(0xde);
                buf.extend_from_slice(&(n as u16).to_be_bytes());
            } else {
                buf.push(0xdf);
                buf.extend_from_slice(&(n as u32).to_be_bytes());
            }
            for (k, v) in map {
                mp_write_str(buf, k);
                mp_encode(v, buf);
            }
        }
    }
}

struct MpReader<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> MpReader<'a> {
    fn read_byte(&mut self) -> Result<u8, PerceptionError> {
        if self.pos >= self.data.len() {
            return Err(PerceptionError::WireError {
                detail: "unexpected EOF in msgpack".into(),
            });
        }
        let b = self.data[self.pos];
        self.pos += 1;
        Ok(b)
    }

    fn read_slice(&mut self, n: usize) -> Result<&'a [u8], PerceptionError> {
        if self.pos.saturating_add(n) > self.data.len() {
            return Err(PerceptionError::WireError {
                detail: "truncated msgpack payload".into(),
            });
        }
        let s = &self.data[self.pos..self.pos + n];
        self.pos += n;
        Ok(s)
    }

    fn read_val(&mut self, depth: usize) -> Result<MpVal, PerceptionError> {
        if depth > 16 {
            return Err(PerceptionError::WireError {
                detail: "msgpack nesting depth exceeded".into(),
            });
        }
        let tag = self.read_byte()?;
        match tag {
            0x00..=0x7f => Ok(MpVal::Int(tag as i64)),
            0xe0..=0xff => Ok(MpVal::Int((tag as i8) as i64)),
            0xa0..=0xbf => self.read_str((tag & 0x1f) as usize),
            0x90..=0x9f => self.read_array((tag & 0x0f) as usize, depth + 1),
            0x80..=0x8f => self.read_map((tag & 0x0f) as usize, depth + 1),
            0xc0 => Ok(MpVal::Nil),
            0xc2 => Ok(MpVal::Bool(false)),
            0xc3 => Ok(MpVal::Bool(true)),
            0xc4 => {
                let n = self.read_byte()? as usize;
                Ok(MpVal::Bin(self.read_slice(n)?.to_vec()))
            }
            0xc5 => {
                let b = self.read_slice(2)?;
                let n = u16::from_be_bytes([b[0], b[1]]) as usize;
                Ok(MpVal::Bin(self.read_slice(n)?.to_vec()))
            }
            0xc6 => {
                let b = self.read_slice(4)?;
                let n = u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as usize;
                Ok(MpVal::Bin(self.read_slice(n)?.to_vec()))
            }
            0xca => {
                let b = self.read_slice(4)?;
                Ok(MpVal::Float(f32::from_be_bytes([b[0], b[1], b[2], b[3]]) as f64))
            }
            0xcb => {
                let b = self.read_slice(8)?;
                Ok(MpVal::Float(f64::from_be_bytes([
                    b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                ])))
            }
            0xcc => Ok(MpVal::Int(self.read_byte()? as i64)),
            0xcd => {
                let b = self.read_slice(2)?;
                Ok(MpVal::Int(u16::from_be_bytes([b[0], b[1]]) as i64))
            }
            0xce => {
                let b = self.read_slice(4)?;
                Ok(MpVal::Int(u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as i64))
            }
            0xcf => {
                let b = self.read_slice(8)?;
                let u = u64::from_be_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]]);
                i64::try_from(u).map(MpVal::Int).map_err(|_| PerceptionError::WireError {
                    detail: "u64 integer overflow".into(),
                })
            }
            0xd0 => Ok(MpVal::Int((self.read_byte()? as i8) as i64)),
            0xd1 => {
                let b = self.read_slice(2)?;
                Ok(MpVal::Int(i16::from_be_bytes([b[0], b[1]]) as i64))
            }
            0xd2 => {
                let b = self.read_slice(4)?;
                Ok(MpVal::Int(i32::from_be_bytes([b[0], b[1], b[2], b[3]]) as i64))
            }
            0xd3 => {
                let b = self.read_slice(8)?;
                Ok(MpVal::Int(i64::from_be_bytes([
                    b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                ])))
            }
            0xd9 => {
                let n = self.read_byte()? as usize;
                self.read_str(n)
            }
            0xda => {
                let b = self.read_slice(2)?;
                let n = u16::from_be_bytes([b[0], b[1]]) as usize;
                self.read_str(n)
            }
            0xdb => {
                let b = self.read_slice(4)?;
                let n = u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as usize;
                self.read_str(n)
            }
            0xdc => {
                let b = self.read_slice(2)?;
                let n = u16::from_be_bytes([b[0], b[1]]) as usize;
                self.read_array(n, depth + 1)
            }
            0xdd => {
                let b = self.read_slice(4)?;
                let n = u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as usize;
                self.read_array(n, depth + 1)
            }
            0xde => {
                let b = self.read_slice(2)?;
                let n = u16::from_be_bytes([b[0], b[1]]) as usize;
                self.read_map(n, depth + 1)
            }
            0xdf => {
                let b = self.read_slice(4)?;
                let n = u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as usize;
                self.read_map(n, depth + 1)
            }
            other => Err(PerceptionError::WireError {
                detail: format!("unsupported msgpack tag 0x{other:02x}"),
            }),
        }
    }

    fn read_str(&mut self, n: usize) -> Result<MpVal, PerceptionError> {
        let bytes = self.read_slice(n)?;
        let s = std::str::from_utf8(bytes).map_err(|_| PerceptionError::WireError {
            detail: "invalid UTF-8 string in msgpack".into(),
        })?;
        Ok(MpVal::Str(s.to_string()))
    }

    fn read_array(&mut self, n: usize, depth: usize) -> Result<MpVal, PerceptionError> {
        if n > 10_000 {
            return Err(PerceptionError::WireError {
                detail: "msgpack array exceeds cap".into(),
            });
        }
        let mut out = Vec::with_capacity(n);
        for _ in 0..n {
            out.push(self.read_val(depth)?);
        }
        Ok(MpVal::Array(out))
    }

    fn read_map(&mut self, n: usize, depth: usize) -> Result<MpVal, PerceptionError> {
        if n > 1_000 {
            return Err(PerceptionError::WireError {
                detail: "msgpack map exceeds cap".into(),
            });
        }
        let mut out = BTreeMap::new();
        for _ in 0..n {
            let k = match self.read_val(depth)? {
                MpVal::Str(s) => s,
                _ => {
                    return Err(PerceptionError::WireError {
                        detail: "strict_map_key violation: map key must be string".into(),
                    });
                }
            };
            let v = self.read_val(depth)?;
            out.insert(k, v);
        }
        Ok(MpVal::Map(out))
    }
}

pub fn mp_decode(data: &[u8]) -> Result<MpVal, PerceptionError> {
    if data.is_empty() {
        return Err(PerceptionError::WireError {
            detail: "empty msgpack payload".into(),
        });
    }
    let mut r = MpReader { data, pos: 0 };
    let val = r.read_val(0)?;
    if r.pos != data.len() {
        return Err(PerceptionError::WireError {
            detail: "trailing bytes after msgpack message".into(),
        });
    }
    Ok(val)
}

// ---------------------------------------------------------------------------
// Protocol-106 Client-to-Server Encoders (`wire.py`)
// ---------------------------------------------------------------------------

fn pack_map(kind: &str, mut fields: BTreeMap<String, MpVal>) -> Vec<u8> {
    fields.insert("type".into(), MpVal::Str(kind.into()));
    let mut buf = Vec::with_capacity(128);
    mp_encode(&MpVal::Map(fields), &mut buf);
    buf
}

fn rect_to_mp(r: Rect) -> MpVal {
    let mut m = BTreeMap::new();
    m.insert("x".into(), MpVal::Int(r.x));
    m.insert("y".into(), MpVal::Int(r.y));
    m.insert("w".into(), MpVal::Int(r.w));
    m.insert("h".into(), MpVal::Int(r.h));
    MpVal::Map(m)
}

pub fn mp_encode_vec(v: &MpVal) -> Vec<u8> {
    let mut buf = Vec::new();
    mp_encode(v, &mut buf);
    buf
}

pub fn pack_config(package_version: &str) -> Vec<u8> {
    let mut m = BTreeMap::new();
    m.insert("protocol_version".into(), MpVal::Int(PROTOCOL_VERSION));
    m.insert("package_version".into(), MpVal::Str(package_version.into()));
    m.insert("platform".into(), MpVal::Str("macos".into()));
    m.insert("features".into(), MpVal::Array(vec![]));
    pack_map("config", m)
}

pub fn pack_view(display: Rect, wanted: Rect) -> Vec<u8> {
    let mut m = BTreeMap::new();
    m.insert("display".into(), rect_to_mp(display));
    m.insert("wanted".into(), rect_to_mp(wanted));
    pack_map("view", m)
}

pub fn pack_warmup(jpeg: &[u8]) -> Vec<u8> {
    let mut m = BTreeMap::new();
    m.insert("frame".into(), MpVal::Bin(jpeg.to_vec()));
    pack_map("warmup", m)
}

pub fn pack_session(kind: &str, session_id: &str) -> Result<Vec<u8>, PerceptionError> {
    if (kind != "session_begin" && kind != "session_end") || !is_valid_session_id(session_id) {
        return Err(PerceptionError::WireError {
            detail: "bad session message".into(),
        });
    }
    let mut m = BTreeMap::new();
    m.insert("session_id".into(), MpVal::Str(session_id.into()));
    Ok(pack_map(kind, m))
}

pub fn pack_instruction(
    session_id: &str,
    text: &str,
    frame_id: i64,
) -> Result<Vec<u8>, PerceptionError> {
    if text.trim().is_empty() || !is_valid_session_id(session_id) {
        return Err(PerceptionError::WireError {
            detail: "blank instruction or invalid session_id".into(),
        });
    }
    let mut m = BTreeMap::new();
    m.insert("session_id".into(), MpVal::Str(session_id.into()));
    m.insert("text".into(), MpVal::Str(text.into()));
    m.insert("frame_id".into(), MpVal::Int(frame_id));
    Ok(pack_map("instruction", m))
}

pub fn pack_obs(
    session_id: &str,
    jpeg: &[u8],
    state: [f64; STATE_WIDTH],
    frame_id: i64,
    t: f64,
    request: bool,
) -> Result<Vec<u8>, PerceptionError> {
    if !is_valid_session_id(session_id) {
        return Err(PerceptionError::WireError {
            detail: "invalid session_id".into(),
        });
    }
    check_finite(t, "obs.t")?;
    let mut st = Vec::with_capacity(STATE_WIDTH);
    for v in state {
        check_finite(v, "obs.state")?;
        st.push(MpVal::Float(v));
    }
    let mut m = BTreeMap::new();
    m.insert("session_id".into(), MpVal::Str(session_id.into()));
    m.insert("frame".into(), MpVal::Bin(jpeg.to_vec()));
    m.insert("state".into(), MpVal::Array(st));
    m.insert("frame_id".into(), MpVal::Int(frame_id));
    m.insert("t".into(), MpVal::Float(t));
    m.insert("request".into(), MpVal::Bool(request));
    Ok(pack_map("obs", m))
}

pub fn pack_keepalive() -> Vec<u8> {
    pack_map("keepalive", BTreeMap::new())
}

// ---------------------------------------------------------------------------
// Strict Protocol-106 Server-to-Client Decoder (`wire.py::decode`)
// ---------------------------------------------------------------------------

fn req_map<'a>(v: &'a MpVal, field: &str) -> Result<&'a BTreeMap<String, MpVal>, PerceptionError> {
    match v {
        MpVal::Map(m) => Ok(m),
        _ => Err(PerceptionError::WireError {
            detail: format!("field '{field}' must be a map"),
        }),
    }
}

fn get_str(m: &BTreeMap<String, MpVal>, name: &str) -> Result<String, PerceptionError> {
    match m.get(name) {
        Some(MpVal::Str(s)) => Ok(s.clone()),
        Some(_) => Err(PerceptionError::WireError {
            detail: format!("field '{name}' has the wrong type"),
        }),
        None => Err(PerceptionError::WireError {
            detail: format!("missing field '{name}'"),
        }),
    }
}

fn get_bool(m: &BTreeMap<String, MpVal>, name: &str) -> Result<bool, PerceptionError> {
    match m.get(name) {
        Some(MpVal::Bool(b)) => Ok(*b),
        Some(_) => Err(PerceptionError::WireError {
            detail: format!("field '{name}' must be bool"),
        }),
        None => Err(PerceptionError::WireError {
            detail: format!("missing field '{name}'"),
        }),
    }
}

fn get_int(m: &BTreeMap<String, MpVal>, name: &str, lo: i64, hi: i64) -> Result<i64, PerceptionError> {
    let v = match m.get(name) {
        Some(MpVal::Int(i)) => *i,
        Some(_) => {
            return Err(PerceptionError::WireError {
                detail: format!("field '{name}' must be int"),
            });
        }
        None => {
            return Err(PerceptionError::WireError {
                detail: format!("missing field '{name}'"),
            });
        }
    };
    if !(lo..=hi).contains(&v) {
        return Err(PerceptionError::WireError {
            detail: format!("field '{name}' out of range [{lo}, {hi}]"),
        });
    }
    Ok(v)
}

fn mp_to_num(v: &MpVal, name: &str) -> Result<f64, PerceptionError> {
    let f = match v {
        MpVal::Int(i) => *i as f64,
        MpVal::Float(x) => *x,
        _ => {
            return Err(PerceptionError::WireError {
                detail: format!("field '{name}' must be finite number"),
            });
        }
    };
    if !f.is_finite() {
        return Err(PerceptionError::WireError {
            detail: format!("field '{name}' must be finite number"),
        });
    }
    Ok(f)
}

fn get_num(m: &BTreeMap<String, MpVal>, name: &str) -> Result<f64, PerceptionError> {
    let v = m.get(name).ok_or_else(|| PerceptionError::WireError {
        detail: format!("missing field '{name}'"),
    })?;
    mp_to_num(v, name)
}

fn parse_rect(m: &BTreeMap<String, MpVal>) -> Result<Rect, PerceptionError> {
    let lim = 1i64 << 20;
    let r = Rect {
        x: get_int(m, "x", -lim, lim)?,
        y: get_int(m, "y", -lim, lim)?,
        w: get_int(m, "w", -lim, lim)?,
        h: get_int(m, "h", -lim, lim)?,
    };
    if r.w < 1 || r.h < 1 {
        return Err(PerceptionError::WireError {
            detail: "rect needs a positive size".into(),
        });
    }
    Ok(r)
}

fn get_session_id(m: &BTreeMap<String, MpVal>) -> Result<String, PerceptionError> {
    let sid = get_str(m, "session_id")?;
    if !is_valid_session_id(&sid) {
        return Err(PerceptionError::WireError {
            detail: "bad session id".into(),
        });
    }
    Ok(sid)
}

pub fn decode_server_message(data: &[u8]) -> Result<ServerMessage, PerceptionError> {
    let root = mp_decode(data)?;
    let raw = req_map(&root, "root")?;
    let kind = get_str(raw, "type")?;
    let max_i53 = 1i64 << 53;

    match kind.as_str() {
        "server_config" => {
            let pv = get_int(raw, "protocol_version", 0, max_i53)?;
            if pv != PROTOCOL_VERSION {
                return Err(PerceptionError::WireError {
                    detail: format!("server speaks protocol {pv}, this client {PROTOCOL_VERSION}"),
                });
            }
            let sched = req_map(
                raw.get("image_schedule").ok_or_else(|| PerceptionError::WireError {
                    detail: "missing field 'image_schedule'".into(),
                })?,
                "image_schedule",
            )?;
            let play = req_map(
                raw.get("play").ok_or_else(|| PerceptionError::WireError {
                    detail: "missing field 'play'".into(),
                })?,
                "play",
            )?;
            let combine = req_map(
                raw.get("combine").ok_or_else(|| PerceptionError::WireError {
                    detail: "missing field 'combine'".into(),
                })?,
                "combine",
            )?;
            let model = match raw.get("model") {
                Some(MpVal::Str(s)) => Some(s.clone()),
                _ => None,
            };
            Ok(ServerMessage::ServerConfig(ServerConfig {
                control_hz: get_int(raw, "control_hz", 1, 240)?,
                request_stride: get_int(sched, "request_stride", 1, 1000)?,
                images_per_request: get_int(sched, "images_per_request", 1, 1000)?,
                image_stride: get_int(sched, "image_stride", 1, 1000)?,
                image_on_every_capture: get_bool(sched, "image_on_every_capture")?,
                button_threshold: get_num(play, "button_threshold")?,
                cursor_deadzone: get_num(play, "cursor_deadzone")?,
                scroll_threshold: get_num(play, "scroll_threshold")?,
                scroll_gain: get_num(play, "scroll_gain")?,
                combine: get_str(combine, "name")?,
                model,
            }))
        }
        "view_set" => {
            let cap = req_map(
                raw.get("capture").ok_or_else(|| PerceptionError::WireError {
                    detail: "missing field 'capture'".into(),
                })?,
                "capture",
            )?;
            Ok(ServerMessage::ViewSet(parse_rect(cap)?))
        }
        "view_refused" => {
            let reason = get_str(raw, "reason")?;
            Ok(ServerMessage::ViewRefused(reason.chars().take(300).collect()))
        }
        "warmup_done" => Ok(ServerMessage::WarmupDone),
        "keepalive" => Ok(ServerMessage::Keepalive),
        "session_ready" => Ok(ServerMessage::SessionReady(get_session_id(raw)?)),
        "session_ended" => Ok(ServerMessage::SessionEnded(get_session_id(raw)?)),
        "obs_ack" => Ok(ServerMessage::ObsAck {
            session_id: get_session_id(raw)?,
            frame_id: get_int(raw, "frame_id", -max_i53, max_i53)?,
        }),
        "actions" => {
            let rows_arr = match raw.get("rows") {
                Some(MpVal::Array(a)) => a,
                _ => {
                    return Err(PerceptionError::WireError {
                        detail: "missing or invalid 'rows' array".into(),
                    });
                }
            };
            if rows_arr.is_empty() || rows_arr.len() > MAX_ROWS {
                return Err(PerceptionError::WireError {
                    detail: "actions need 1 to 64 rows".into(),
                });
            }
            let mut parsed = Vec::with_capacity(rows_arr.len());
            for row_val in rows_arr {
                let row = match row_val {
                    MpVal::Array(r) if r.len() == ROW_WIDTH => r,
                    _ => {
                        return Err(PerceptionError::WireError {
                            detail: "an action row needs 5 values".into(),
                        });
                    }
                };
                let mut arr = [0.0_f64; 5];
                for i in 0..5 {
                    arr[i] = mp_to_num(&row[i], "row")?;
                }
                parsed.push(arr);
            }
            let step_status = match raw.get("step_status") {
                None | Some(MpVal::Nil) => None,
                Some(MpVal::Str(s)) if matches!(s.as_str(), "none" | "complete" | "impossible") => {
                    Some(s.clone())
                }
                _ => {
                    return Err(PerceptionError::WireError {
                        detail: "unknown or invalid step_status".into(),
                    });
                }
            };
            let first_frame_id = get_int(raw, "first_frame_id", -max_i53, max_i53)?;
            let read_frame_id = get_int(raw, "read_frame_id", -max_i53, max_i53)?;
            if first_frame_id <= read_frame_id {
                return Err(PerceptionError::WireError {
                    detail: "first_frame_id must be after read_frame_id".into(),
                });
            }
            Ok(ServerMessage::Actions(DexterActions {
                session_id: get_session_id(raw)?,
                rows: parsed,
                first_frame_id,
                read_frame_id,
                inference_ms: get_num(raw, "inference_ms")?,
                step_status,
            }))
        }
        other => Err(PerceptionError::WireError {
            detail: format!("unexpected message '{other}'"),
        }),
    }
}

// ---------------------------------------------------------------------------
// point/gestures.py parity: classify_dexter_rows, to_px, presses_twice, DexterLane
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DexterGesture {
    pub kind: String, // open token: move | hold | release | click | double | right | scroll
    pub x: f64,
    pub y: f64,
    pub ticks: i64,
}

pub fn classify_dexter_rows(
    rows: &[[f64; 5]],
    held: bool,
    button_threshold: f64,
    scroll_threshold: f64,
    scroll_gain: f64,
) -> Result<DexterGesture, PerceptionError> {
    if rows.is_empty() {
        return Err(PerceptionError::InvalidInput {
            field: "rows".into(),
            detail: "rows must not be empty".into(),
        });
    }
    let last = rows[rows.len() - 1];
    let (x, y) = (last[0], last[1]);
    let left: Vec<bool> = rows.iter().map(|r| r[2] > button_threshold).collect();
    if rows.iter().any(|r| r[3] > button_threshold) {
        return Ok(DexterGesture {
            kind: "right".into(),
            x,
            y,
            ticks: 0,
        });
    }
    let scroll: f64 = rows
        .iter()
        .filter(|r| r[4].abs() >= scroll_threshold)
        .map(|r| r[4])
        .sum::<f64>()
        * scroll_gain;
    if scroll != 0.0 {
        let mut ticks = scroll as i64;
        if ticks == 0 {
            ticks = if scroll > 0.0 { 1 } else { -1 };
        }
        return Ok(DexterGesture {
            kind: "scroll".into(),
            x,
            y,
            ticks,
        });
    }
    let mut presses = 0usize;
    let mut prev = held;
    for &now in &left {
        if now && !prev {
            presses += 1;
        }
        prev = now;
    }
    if presses >= 2 {
        return Ok(DexterGesture {
            kind: "double".into(),
            x,
            y,
            ticks: 0,
        });
    }
    if left.iter().all(|&b| b) {
        return Ok(DexterGesture {
            kind: "hold".into(),
            x,
            y,
            ticks: 0,
        });
    }
    if held {
        return Ok(DexterGesture {
            kind: "release".into(),
            x,
            y,
            ticks: 0,
        });
    }
    if left[0] || presses > 0 {
        return Ok(DexterGesture {
            kind: "click".into(),
            x,
            y,
            ticks: 0,
        });
    }
    Ok(DexterGesture {
        kind: "move".into(),
        x,
        y,
        ticks: 0,
    })
}

pub fn to_px(x: f64, y: f64, capture: Rect) -> (i64, i64) {
    let px = (capture.x as f64 + clamp(x, 0.0, 1.0) * capture.w as f64).round() as i64;
    let py = (capture.y as f64 + clamp(y, 0.0, 1.0) * capture.h as f64).round() as i64;
    (
        px.min(capture.x + capture.w - 1),
        py.min(capture.y + capture.h - 1),
    )
}

pub fn presses_twice(rows: &[[f64; 5]], threshold: f64) -> bool {
    for col in [2usize, 3usize] {
        let mut prev = false;
        let mut count = 0usize;
        for r in rows {
            let now = r[col] >= threshold;
            if now && !prev {
                count += 1;
            }
            prev = now;
        }
        if count >= 2 {
            return true;
        }
    }
    false
}

#[derive(Debug, Clone)]
pub struct DexterLane {
    pub capture: Rect,
    pub cursor: Option<(i64, i64)>,
    pub hold_from: Option<(i64, i64)>,
    pub sent: VecDeque<String>,
    pub max_sent_history: usize,
}

impl DexterLane {
    pub fn new(capture: Rect, initial_cursor: Option<(i64, i64)>) -> Self {
        Self {
            capture,
            cursor: initial_cursor,
            hold_from: None,
            sent: VecDeque::with_capacity(256),
            max_sent_history: 4096,
        }
    }

    pub fn held(&self) -> bool {
        self.hold_from.is_some()
    }

    pub fn lines(&mut self, g: &DexterGesture) -> Vec<String> {
        let (x, y) = to_px(g.x, g.y, self.capture);
        let mut out = Vec::new();
        match g.kind.as_str() {
            "hold" => {
                if self.hold_from.is_none() {
                    self.hold_from = Some((x, y));
                }
            }
            "release" => {
                let (sx, sy) = self.hold_from.take().unwrap_or((x, y));
                if (sx - x).abs() + (sy - y).abs() < DRAG_MIN_PX {
                    out.push(format!("click {sx} {sy}"));
                } else {
                    out.push(format!("drag {sx} {sy} {x} {y}"));
                }
            }
            _ => {
                if self.held() {
                    self.hold_from = None;
                }
            }
        }
        match g.kind.as_str() {
            "click" => {
                out.push(format!("click {x} {y}"));
                self.cursor = Some((x, y));
            }
            "double" => {
                out.push(format!("double {x} {y}"));
                self.cursor = Some((x, y));
            }
            "right" => {
                out.push(format!("click {x} {y} right"));
                self.cursor = Some((x, y));
            }
            "scroll" => {
                out.push(format!("scroll {x} {y} 0 {}", -g.ticks * SCROLL_PX));
                self.cursor = Some((x, y));
            }
            "move" => {
                let should_move = match self.cursor {
                    None => true,
                    Some((lx, ly)) => (lx - x).abs() + (ly - y).abs() >= MOVE_MIN_PX,
                };
                if should_move {
                    out.push(format!("move {x} {y}"));
                    self.cursor = Some((x, y));
                }
            }
            _ => {
                self.cursor = Some((x, y));
            }
        }
        for line in &out {
            if self.sent.len() >= self.max_sent_history {
                self.sent.pop_front();
            }
            self.sent.push_back(line.clone());
        }
        out
    }
}

// ---------------------------------------------------------------------------
// point/dexter.py parity: URL validation, loopback/proxy, lit_bbox, step pacer, press limits
// ---------------------------------------------------------------------------

fn parse_ws_authority(authority: &str) -> Result<(String, Option<u16>), PerceptionError> {
    if authority.is_empty() || authority.contains('@') {
        return Err(PerceptionError::PointerError {
            detail: "dexter url missing host or carries credentials".into(),
        });
    }
    if let Some(rest) = authority.strip_prefix('[') {
        let Some(end) = rest.find(']') else {
            return Err(PerceptionError::PointerError {
                detail: "dexter url has unclosed IPv6 host bracket".into(),
            });
        };
        let host = &rest[..end];
        if host.is_empty() {
            return Err(PerceptionError::PointerError {
                detail: "dexter url has empty IPv6 host".into(),
            });
        }
        let after = &rest[end + 1..];
        let port = if after.is_empty() {
            None
        } else if let Some(pstr) = after.strip_prefix(':') {
            let p: u16 = pstr.parse().map_err(|_| PerceptionError::PointerError {
                detail: "dexter url has invalid port".into(),
            })?;
            if p == 0 {
                return Err(PerceptionError::PointerError {
                    detail: "dexter url port must be in 1..=65535".into(),
                });
            }
            Some(p)
        } else {
            return Err(PerceptionError::PointerError {
                detail: "dexter url has trailing characters after IPv6 host".into(),
            });
        };
        return Ok((host.to_string(), port));
    }
    if authority.contains(']') || authority.matches(':').count() > 1 {
        return Err(PerceptionError::PointerError {
            detail: "dexter url authority malformed".into(),
        });
    }
    if let Some((host, pstr)) = authority.split_once(':') {
        if host.is_empty() {
            return Err(PerceptionError::PointerError {
                detail: "dexter url missing host before port".into(),
            });
        }
        let p: u16 = pstr.parse().map_err(|_| PerceptionError::PointerError {
            detail: "dexter url has invalid port".into(),
        })?;
        if p == 0 {
            return Err(PerceptionError::PointerError {
                detail: "dexter url port must be in 1..=65535".into(),
            });
        }
        Ok((host.to_string(), Some(p)))
    } else {
        Ok((authority.to_string(), None))
    }
}

pub fn check_dexter_url(url: &str) -> Result<String, PerceptionError> {
    let trimmed = url.trim();
    if trimmed.is_empty()
        || trimmed.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return Err(PerceptionError::PointerError {
            detail: "dexter url is not a valid URL".into(),
        });
    }
    let before_ws = trimmed.split("/ws").next().unwrap_or(trimmed);
    if before_ws.contains('@') {
        return Err(PerceptionError::PointerError {
            detail: "dexter url must not carry a user or password; pass the key separately instead"
                .into(),
        });
    }
    let (scheme, rest) = trimmed
        .split_once("://")
        .ok_or_else(|| PerceptionError::PointerError {
            detail: "dexter url must be ws:// or wss://host:port/ws".into(),
        })?;
    let low_scheme = scheme.to_ascii_lowercase();
    if low_scheme != "ws" && low_scheme != "wss" {
        return Err(PerceptionError::PointerError {
            detail: format!("dexter url must be ws:// or wss://host:port/ws (got scheme '{scheme}')"),
        });
    }
    let (authority, path_and_more) = match rest.find('/') {
        Some(idx) => (&rest[..idx], &rest[idx..]),
        None => (rest, ""),
    };
    let (_host, _port) = parse_ws_authority(authority)?;
    if path_and_more != "/ws" {
        return Err(PerceptionError::PointerError {
            detail: "dexter-server speaks on the /ws path only".into(),
        });
    }
    Ok(trimmed.to_string())
}

pub fn extract_ws_host(url: &str) -> Option<String> {
    let (_, rest) = url.trim().split_once("://")?;
    let authority = rest.split('/').next()?;
    let (host, _) = parse_ws_authority(authority).ok()?;
    Some(host)
}

pub fn is_loopback_host(host: Option<&str>) -> bool {
    let Some(h) = host else { return false };
    let name = h.trim_matches(|c| c == '[' || c == ']').trim_end_matches('.').to_ascii_lowercase();
    if name == "localhost" {
        return true;
    }
    match name.parse::<IpAddr>() {
        Ok(IpAddr::V4(v4)) => v4.is_loopback(),
        Ok(IpAddr::V6(v6)) => {
            if let Some(mapped) = v6.to_ipv4_mapped() {
                mapped.is_loopback()
            } else {
                v6.is_loopback()
            }
        }
        Err(_) => false,
    }
}

pub fn ws_proxy_needed(url: &str) -> bool {
    !is_loopback_host(extract_ws_host(url).as_deref())
}

pub fn cleartext_remote(url: &str) -> bool {
    let low = url.trim().to_ascii_lowercase();
    low.starts_with("ws://") && !is_loopback_host(extract_ws_host(url).as_deref())
}

/// Split pointer specification like `"dexter:ws://127.0.0.1:8765/ws"` into `("dexter", "ws://...")`.
pub fn split_spec(spec: &str) -> (String, String) {
    let trimmed = spec.trim();
    if let Some((prefix, rest)) = trimmed.split_once(':') {
        let low = prefix.to_ascii_lowercase();
        if low == "ws" || low == "wss" {
            return ("dexter".into(), trimmed.to_string());
        }
        return (low, rest.trim().to_string());
    }
    (trimmed.to_ascii_lowercase(), String::new())
}

/// Resolve a pointer URL from spec and optional environment fallback (`DEXTER_URL`).
pub fn resolve_pointer_url(
    spec: &str,
    env_url: Option<&str>,
) -> Result<String, PerceptionError> {
    let (kind, rest) = split_spec(spec);
    if !kind.is_empty() && kind != "dexter" {
        return Err(PerceptionError::PointerError {
            detail: format!("unknown pointer lane '{kind}'"),
        });
    }
    let raw = if !rest.is_empty() {
        rest
    } else if let Some(u) = env_url.filter(|s| !s.trim().is_empty()) {
        u.trim().to_string()
    } else {
        return Err(PerceptionError::PointerError {
            detail: "no dexter pointer URL supplied".into(),
        });
    };
    check_dexter_url(&raw)
}

/// Bounding box `[min_x, min_y, max_x_excl, max_y_excl]` of pixels with luminance > LIT_THRESHOLD (24).
pub fn lit_bbox_rgb(rgb: &[u8], width: usize, height: usize) -> Option<Rect> {
    if width == 0 || height == 0 || width > 16_384 || height > 16_384 {
        return None;
    }
    let needed = width.checked_mul(height).and_then(|n| n.checked_mul(3))?;
    if rgb.len() < needed {
        return None;
    }
    let (mut min_x, mut min_y) = (width, height);
    let (mut max_x, mut max_y) = (0usize, 0usize);
    let mut found = false;
    for y in 0..height {
        for x in 0..width {
            let idx = (y * width + x) * 3;
            let luma = (0.299 * rgb[idx] as f64 + 0.587 * rgb[idx + 1] as f64 + 0.114 * rgb[idx + 2] as f64)
                .round() as u8;
            if luma > LIT_THRESHOLD {
                found = true;
                min_x = min_x.min(x);
                min_y = min_y.min(y);
                max_x = max_x.max(x);
                max_y = max_y.max(y);
            }
        }
    }
    if !found {
        None
    } else {
        Some(Rect {
            x: min_x as i64,
            y: min_y as i64,
            w: (max_x - min_x + 1) as i64,
            h: (max_y - min_y + 1) as i64,
        })
    }
}

#[derive(Debug, Clone)]
pub struct DexterStepsPacer {
    pub stride: i64,
    pub last_request: Option<i64>,
    pub awaiting: bool,
    pub request_after: i64,
    pub steps_end: i64,
    pub rows: VecDeque<(i64, [f64; 5])>,
}

impl DexterStepsPacer {
    pub fn new(stride: i64) -> Self {
        Self {
            stride: stride.max(1),
            last_request: None,
            awaiting: false,
            request_after: 0,
            steps_end: 0,
            rows: VecDeque::with_capacity(64),
        }
    }

    pub fn due(&self, frame: i64) -> bool {
        match self.last_request {
            None => true,
            Some(last) => !self.awaiting && frame >= self.request_after && (frame - last) >= self.stride,
        }
    }

    pub fn requested(&mut self, frame: i64) {
        self.last_request = Some(frame);
        self.awaiting = true;
    }

    pub fn take(&mut self, actions: &DexterActions, frame: i64) {
        let start = frame.max(self.steps_end);
        let len = actions.rows.len() as i64;
        let end = start + len;
        self.steps_end = end;
        self.awaiting = false;
        let offset = actions.first_frame_id - actions.read_frame_id;
        self.request_after = if presses_twice(&actions.rows, 0.5) {
            end
        } else {
            start + (len - offset).max(1)
        };
        for (i, &row) in actions.rows.iter().enumerate() {
            if self.rows.len() >= 512 {
                self.rows.pop_front();
            }
            self.rows.push_back((start + i as i64, row));
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PointResult {
    pub status: String,
    pub detail: String,
    pub steps: usize,
    pub step_ms: Vec<f64>,
    pub inference_ms: Vec<f64>,
    pub lines: Vec<String>,
    pub setup_ms: f64,
    pub first_press_ms: Option<f64>,
    pub capture: Option<Rect>,
}

impl PointResult {
    pub fn summary(&self) -> String {
        let mut s = format!("pointer {}", self.status);
        if !self.detail.is_empty() {
            s.push_str(&format!(" ({})", self.detail));
        }
        if !self.step_ms.is_empty() {
            let mut ord = self.step_ms.clone();
            ord.sort_by(|a, b| a.total_cmp(b));
            s.push_str(&format!(
                ", {} steps, step median {:.0} ms, max {:.0} ms",
                self.steps,
                ord[ord.len() / 2],
                ord[ord.len() - 1]
            ));
        }
        if !self.inference_ms.is_empty() {
            let mut ord = self.inference_ms.clone();
            ord.sort_by(|a, b| a.total_cmp(b));
            s.push_str(&format!(", inference median {:.0} ms", ord[ord.len() / 2]));
        }
        s.push_str(&format!(", setup {:.0} ms", self.setup_ms));
        if let Some(fp) = self.first_press_ms {
            s.push_str(&format!(", first press {fp:.0} ms"));
        }
        s
    }
}

// ---------------------------------------------------------------------------
// Pure-std RFC 6455 WebSocket Binary Client + DexterPointer (`point/dexter.py`)
// ---------------------------------------------------------------------------

const WS_MAGIC_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const WS_MAX_FRAME_BYTES: usize = 1 << 20;

fn sha1_digest(input: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x6745_2301;
    let mut h1: u32 = 0xEFCD_AB89;
    let mut h2: u32 = 0x98BA_DCFE;
    let mut h3: u32 = 0x1032_5476;
    let mut h4: u32 = 0xC3D2_E1F0;

    let bit_len = (input.len() as u64).wrapping_mul(8);
    let mut msg = input.to_vec();
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }
        let (mut a, mut b, mut c, mut d, mut e) = (h0, h1, h2, h3, h4);
        for (i, &wi) in w.iter().enumerate() {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A82_7999),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC),
                _ => (b ^ c ^ d, 0xCA62_C1D6),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(wi);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }
        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }
    let mut out = [0u8; 20];
    out[0..4].copy_from_slice(&h0.to_be_bytes());
    out[4..8].copy_from_slice(&h1.to_be_bytes());
    out[8..12].copy_from_slice(&h2.to_be_bytes());
    out[12..16].copy_from_slice(&h3.to_be_bytes());
    out[16..20].copy_from_slice(&h4.to_be_bytes());
    out
}

fn b64_std_encode(data: &[u8]) -> String {
    const TBL: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(data.len().div_ceil(3) * 4);
    for chunk in data.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TBL[((n >> 18) & 0x3f) as usize] as char);
        out.push(TBL[((n >> 12) & 0x3f) as usize] as char);
        out.push(if chunk.len() > 1 {
            TBL[((n >> 6) & 0x3f) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TBL[(n & 0x3f) as usize] as char
        } else {
            '='
        });
    }
    out
}

pub fn ws_accept_key(client_key: &str) -> String {
    let combined = format!("{}{WS_MAGIC_GUID}", client_key.trim());
    b64_std_encode(&sha1_digest(combined.as_bytes()))
}

pub trait DexterTransport {
    fn send_binary(&mut self, payload: &[u8]) -> Result<(), PerceptionError>;
    fn recv_binary(&mut self, timeout: Duration) -> Result<Vec<u8>, PerceptionError>;
    fn close(&mut self);
}

/// Pure-`std` RFC 6455 binary WebSocket client over `TcpStream` (for `ws://` loopback/LAN servers).
pub struct WsBinaryTransport {
    stream: TcpStream,
    mask_state: u64,
}

impl WsBinaryTransport {
    pub fn connect(
        url: &str,
        bearer_key: Option<&str>,
        timeout: Duration,
    ) -> Result<Self, PerceptionError> {
        let checked = check_dexter_url(url)?;
        let (scheme, rest) = checked
            .split_once("://")
            .ok_or_else(|| PerceptionError::PointerError {
                detail: "invalid ws url".into(),
            })?;
        if scheme.eq_ignore_ascii_case("wss") {
            return Err(PerceptionError::PointerError {
                detail: "pure-std WsBinaryTransport handles ws://; pass a TLS DexterTransport for wss://".into(),
            });
        }
        let (authority, path) = match rest.find('/') {
            Some(idx) => (&rest[..idx], &rest[idx..]),
            None => (rest, "/ws"),
        };
        let (host, port_opt) = parse_ws_authority(authority)?;
        let port = port_opt.unwrap_or(80);
        let addr_str = if host.contains(':') {
            format!("[{host}]:{port}")
        } else {
            format!("{host}:{port}")
        };
        let sock_addr = addr_str
            .to_socket_addrs()
            .map_err(|e| PerceptionError::PointerError {
                detail: format!("cannot resolve dexter host: {e}"),
            })?
            .next()
            .ok_or_else(|| PerceptionError::PointerError {
                detail: "no socket addresses resolved for dexter host".into(),
            })?;
        let mut stream =
            TcpStream::connect_timeout(&sock_addr, timeout).map_err(|e| PerceptionError::PointerError {
                detail: format!("cannot reach dexter-server: {e}"),
            })?;
        let _ = stream.set_read_timeout(Some(timeout));
        let _ = stream.set_write_timeout(Some(timeout));

        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let key_bytes = nonce.to_le_bytes();
        let client_key = b64_std_encode(&key_bytes);
        let expected_accept = ws_accept_key(&client_key);

        let mut req = format!(
            "GET {path} HTTP/1.1\r\nHost: {authority}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {client_key}\r\nSec-WebSocket-Version: 13\r\n"
        );
        if let Some(k) = bearer_key.filter(|s| !s.is_empty()) {
            req.push_str(&format!("Authorization: Bearer {k}\r\n"));
        }
        req.push_str("\r\n");
        stream
            .write_all(req.as_bytes())
            .map_err(|e| PerceptionError::PointerError {
                detail: format!("ws handshake write failed: {e}"),
            })?;

        let mut resp_buf = Vec::with_capacity(512);
        let mut byte = [0u8; 1];
        while resp_buf.len() < 8192 {
            stream
                .read_exact(&mut byte)
                .map_err(|e| PerceptionError::PointerError {
                    detail: format!("ws handshake read failed: {e}"),
                })?;
            resp_buf.push(byte[0]);
            if resp_buf.ends_with(b"\r\n\r\n") {
                break;
            }
        }
        let header_str = String::from_utf8_lossy(&resp_buf);
        let first_line = header_str.lines().next().unwrap_or("");
        if !first_line.contains(" 101 ") {
            return Err(PerceptionError::PointerError {
                detail: format!("ws handshake refused: {first_line}"),
            });
        }
        let accept_ok = header_str.lines().any(|line| {
            line.split_once(':')
                .map(|(k, v)| {
                    k.trim().eq_ignore_ascii_case("sec-websocket-accept")
                        && v.trim() == expected_accept
                })
                .unwrap_or(false)
        });
        if !accept_ok {
            return Err(PerceptionError::PointerError {
                detail: "ws handshake Sec-WebSocket-Accept mismatch".into(),
            });
        }

        Ok(Self {
            stream,
            mask_state: (nonce as u64) ^ 0x9E37_79B9_7F4A_7C15,
        })
    }

    fn next_mask(&mut self) -> [u8; 4] {
        self.mask_state = self
            .mask_state
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        ((self.mask_state >> 32) as u32).to_be_bytes()
    }

    fn write_frame(&mut self, opcode: u8, payload: &[u8]) -> Result<(), PerceptionError> {
        if payload.len() > WS_MAX_FRAME_BYTES {
            return Err(PerceptionError::PointerError {
                detail: format!("ws frame {} bytes exceeds cap {WS_MAX_FRAME_BYTES}", payload.len()),
            });
        }
        let mut frame = Vec::with_capacity(payload.len() + 14);
        frame.push(0x80 | (opcode & 0x0f));
        let len = payload.len();
        if len < 126 {
            frame.push(0x80 | (len as u8));
        } else if len <= 65_535 {
            frame.push(0x80 | 126);
            frame.extend_from_slice(&(len as u16).to_be_bytes());
        } else {
            frame.push(0x80 | 127);
            frame.extend_from_slice(&(len as u64).to_be_bytes());
        }
        let mask = self.next_mask();
        frame.extend_from_slice(&mask);
        for (i, &b) in payload.iter().enumerate() {
            frame.push(b ^ mask[i & 3]);
        }
        self.stream
            .write_all(&frame)
            .map_err(|e| PerceptionError::PointerError {
                detail: format!("ws write failed: {e}"),
            })
    }
}

impl DexterTransport for WsBinaryTransport {
    fn send_binary(&mut self, payload: &[u8]) -> Result<(), PerceptionError> {
        self.write_frame(0x02, payload)
    }

    fn recv_binary(&mut self, timeout: Duration) -> Result<Vec<u8>, PerceptionError> {
        let _ = self.stream.set_read_timeout(Some(timeout));
        loop {
            let mut hdr = [0u8; 2];
            self.stream
                .read_exact(&mut hdr)
                .map_err(|e| PerceptionError::PointerError {
                    detail: format!("ws read header failed: {e}"),
                })?;
            let opcode = hdr[0] & 0x0f;
            let masked = (hdr[1] & 0x80) != 0;
            let mut len = (hdr[1] & 0x7f) as usize;
            if len == 126 {
                let mut ext = [0u8; 2];
                self.stream
                    .read_exact(&mut ext)
                    .map_err(|e| PerceptionError::PointerError {
                        detail: format!("ws read len16 failed: {e}"),
                    })?;
                len = u16::from_be_bytes(ext) as usize;
            } else if len == 127 {
                let mut ext = [0u8; 8];
                self.stream
                    .read_exact(&mut ext)
                    .map_err(|e| PerceptionError::PointerError {
                        detail: format!("ws read len64 failed: {e}"),
                    })?;
                let len64 = u64::from_be_bytes(ext);
                if len64 > WS_MAX_FRAME_BYTES as u64 {
                    return Err(PerceptionError::PointerError {
                        detail: format!("ws incoming frame {len64} exceeds cap {WS_MAX_FRAME_BYTES}"),
                    });
                }
                len = len64 as usize;
            }
            if len > WS_MAX_FRAME_BYTES {
                return Err(PerceptionError::PointerError {
                    detail: format!("ws incoming frame {len} exceeds cap {WS_MAX_FRAME_BYTES}"),
                });
            }
            let mask_key = if masked {
                let mut mk = [0u8; 4];
                self.stream
                    .read_exact(&mut mk)
                    .map_err(|e| PerceptionError::PointerError {
                        detail: format!("ws read mask failed: {e}"),
                    })?;
                Some(mk)
            } else {
                None
            };
            let mut data = vec![0u8; len];
            if len > 0 {
                self.stream
                    .read_exact(&mut data)
                    .map_err(|e| PerceptionError::PointerError {
                        detail: format!("ws read payload failed: {e}"),
                    })?;
            }
            if let Some(mk) = mask_key {
                for (i, b) in data.iter_mut().enumerate() {
                    *b ^= mk[i & 3];
                }
            }
            match opcode {
                0x02 => return Ok(data),
                0x09 => {
                    let _ = self.write_frame(0x0A, &data);
                }
                0x08 => {
                    return Err(PerceptionError::PointerError {
                        detail: "ws server closed connection".into(),
                    });
                }
                _ => {}
            }
        }
    }

    fn close(&mut self) {
        let _ = self.write_frame(0x08, &[]);
        let _ = self.stream.shutdown(std::net::Shutdown::Both);
    }
}

pub struct DexterPointer {
    pub url: String,
    pub key: Option<String>,
    pub package_version: String,
    pub max_seconds: f64,
    pub max_presses: usize,
    pub max_scrolls: usize,
    pub stop_after_press: bool,
}

impl DexterPointer {
    pub fn new(url: &str, key: Option<String>) -> Result<Self, PerceptionError> {
        let checked = check_dexter_url(url)?;
        Ok(Self {
            url: checked,
            key,
            package_version: "pointer-client".into(),
            max_seconds: 20.0,
            max_presses: 2,
            max_scrolls: 10,
            stop_after_press: false,
        })
    }

    pub fn connect(&self, timeout: Duration) -> Result<WsBinaryTransport, PerceptionError> {
        WsBinaryTransport::connect(&self.url, self.key.as_deref(), timeout)
    }

    pub fn probe_with_transport<T: DexterTransport>(
        &self,
        transport: &mut T,
        timeout: Duration,
    ) -> Result<String, PerceptionError> {
        let t0 = Instant::now();
        transport.send_binary(&pack_config(&self.package_version))?;
        let raw = transport.recv_binary(timeout)?;
        let msg = decode_server_message(&raw)?;
        transport.close();
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        match msg {
            ServerMessage::ServerConfig(cfg) => {
                let name = cfg
                    .model
                    .as_deref()
                    .filter(|s| !s.is_empty())
                    .unwrap_or("unnamed");
                Ok(format!("model {name}, {} Hz, handshake {ms:.0} ms", cfg.control_hz))
            }
            ServerMessage::ViewRefused(message) => Err(PerceptionError::PointerError { detail: message }),
            _ => Err(PerceptionError::PointerError {
                detail: "unexpected server message during dexter probe".into(),
            }),
        }
    }

    pub fn probe(&self, timeout: Duration) -> Result<String, PerceptionError> {
        let mut ws = self.connect(timeout)?;
        self.probe_with_transport(&mut ws, timeout)
    }

    /// Execute one pointer instruction against a `DexterTransport`, enforcing `max_presses`,
    /// `max_scrolls`, and `stop_after_press` with protocol-106 pacing and `DexterLane`.
    #[allow(clippy::too_many_arguments)]
    pub fn point_with_transport<T: DexterTransport, F>(
        &self,
        transport: &mut T,
        instruction: &str,
        capture: Rect,
        jpeg_frame: &[u8],
        session_id: &str,
        step_timeout: Duration,
        mut on_line: F,
    ) -> Result<PointResult, PerceptionError>
    where
        F: FnMut(&str) -> Result<(), String>,
    {
        let t0 = Instant::now();
        transport.send_binary(&pack_config(&self.package_version))?;
        let cfg = match decode_server_message(&transport.recv_binary(step_timeout)?)? {
            ServerMessage::ServerConfig(c) => c,
            ServerMessage::ViewRefused(message) => {
                transport.close();
                return Ok(PointResult {
                    status: "error".into(),
                    detail: message,
                    steps: 0,
                    step_ms: vec![],
                    inference_ms: vec![],
                    lines: vec![],
                    setup_ms: t0.elapsed().as_secs_f64() * 1000.0,
                    first_press_ms: None,
                    capture: Some(capture),
                });
            }
            _ => {
                transport.close();
                return Err(PerceptionError::PointerError {
                    detail: "expected server_config from dexter-server".into(),
                });
            }
        };

        transport.send_binary(&pack_view(capture, capture))?;
        transport.send_binary(&pack_session("session_begin", session_id)?)?;
        transport.send_binary(&pack_instruction(session_id, instruction, 0)?)?;
        let setup_ms = t0.elapsed().as_secs_f64() * 1000.0;

        let mut lane = DexterLane::new(capture, None);
        let mut pacer = DexterStepsPacer::new(cfg.request_stride);
        let mut result = PointResult {
            status: "done".into(),
            detail: String::new(),
            steps: 0,
            step_ms: vec![],
            inference_ms: vec![],
            lines: vec![],
            setup_ms,
            first_press_ms: None,
            capture: Some(capture),
        };
        let mut presses = 0usize;
        let mut scrolls = 0usize;
        let mut state = [0.5_f64, 0.5, 0.0, 0.0, 0.0];
        let mut fid: i64 = 0;

        loop {
            if t0.elapsed().as_secs_f64() > self.max_seconds {
                result.status = "timeout".into();
                result.detail = format!("no done after {:.0} s", self.max_seconds);
                break;
            }
            let req_step = pacer.due(fid);
            if req_step {
                pacer.requested(fid);
            }
            let obs_t0 = Instant::now();
            transport.send_binary(&pack_obs(
                session_id,
                jpeg_frame,
                state,
                fid,
                fid as f64 / (cfg.control_hz.max(1) as f64),
                req_step,
            )?)?;
            fid += 1;

            let raw = transport.recv_binary(step_timeout)?;
            match decode_server_message(&raw)? {
                ServerMessage::Actions(actions) => {
                    result.steps += 1;
                    result.step_ms.push(obs_t0.elapsed().as_secs_f64() * 1000.0);
                    result.inference_ms.push(actions.inference_ms);
                    pacer.take(&actions, fid);
                    if let Some(ref st) = actions.step_status {
                        if st == "done" || st == "impossible" {
                            result.status = st.clone();
                            break;
                        }
                    }
                    let g = classify_dexter_rows(
                        &actions.rows,
                        lane.held(),
                        cfg.button_threshold,
                        cfg.scroll_threshold,
                        cfg.scroll_gain,
                    )?;
                    let lines = lane.lines(&g);
                    let mut hit_limit = false;
                    for line in lines {
                        let cmd = line.split_whitespace().next().unwrap_or("");
                        let is_press = matches!(cmd, "click" | "double" | "drag");
                        let is_scroll = cmd == "scroll";
                        if is_press {
                            presses += 1;
                            if result.first_press_ms.is_none() {
                                result.first_press_ms = Some(t0.elapsed().as_secs_f64() * 1000.0);
                            }
                            if presses > self.max_presses {
                                result.status = "stopped".into();
                                result.detail = format!("max_presses ({}) reached", self.max_presses);
                                hit_limit = true;
                                break;
                            }
                        } else if is_scroll {
                            scrolls += 1;
                            if scrolls > self.max_scrolls {
                                result.status = "stopped".into();
                                result.detail = format!("max_scrolls ({}) reached", self.max_scrolls);
                                hit_limit = true;
                                break;
                            }
                        }
                        if let Err(err) = on_line(&line) {
                            result.status = "stopped".into();
                            result.detail = format!("command not run: {err}");
                            hit_limit = true;
                            break;
                        }
                        result.lines.push(line);
                        if self.stop_after_press && is_press {
                            result.status = "pressed".into();
                            hit_limit = true;
                            break;
                        }
                    }
                    if let Some((_, last_row)) = pacer.rows.back().copied() {
                        state = [
                            last_row[0],
                            last_row[1],
                            if last_row[2] > cfg.button_threshold { 1.0 } else { 0.0 },
                            if last_row[3] > cfg.button_threshold { 1.0 } else { 0.0 },
                            0.0,
                        ];
                    }
                    if hit_limit {
                        break;
                    }
                }
                ServerMessage::SessionEnded(_) => {
                    result.status = "done".into();
                    break;
                }
                ServerMessage::ViewRefused(message) => {
                    result.status = "error".into();
                    result.detail = message;
                    break;
                }
                _ => {}
            }
        }
        let _ = transport.send_binary(&pack_session("session_end", session_id)?);
        transport.close();
        Ok(result)
    }
}
