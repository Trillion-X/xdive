//! Complete Open-DATA `SpaceBoardStore`, `MarksStore`, and pure board helpers
//! (100% L101 parity with `board_store.py`).
//!
//! Architecture patterns enforced:
//! - Pattern 1: Structured Error Taxonomy (`SpaceBoardError`)
//! - Pattern 12: Data Integrity Guards (finite coordinates & dimensions)
//! - Pattern 81: Open-DATA `item-kinds.json`, `audio-profiles.json`, `sketch-shapes.json`
//!   — ZERO closed item-kind enums!

use crate::errors::{require_finite, SpaceBoardError, SpaceBoardErrorCode};
use chrono::Utc;
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;

#[inline]
fn round_n(val: f64, decimals: i32) -> f64 {
    let f = 10_f64.powi(decimals);
    (val * f).round_ties_even() / f
}

fn now_iso() -> String {
    Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Micros, true)
}

fn new_id(prefix: &str, counter: u64) -> String {
    let mut h = Sha256::new();
    h.update(prefix.as_bytes());
    h.update(counter.to_le_bytes());
    h.update(Utc::now().timestamp_nanos_opt().unwrap_or(0).to_le_bytes());
    let hex_str = hex::encode(h.finalize());
    format!("{prefix}:{}", &hex_str[..12])
}

/// Pattern 81: Open-DATA item-kind registry loaded from `read-data/item-kinds.json`.
#[derive(Debug, Clone)]
pub struct ItemKindRegistry {
    by_kind: BTreeMap<String, Value>,
    fallback: Value,
}

impl Default for ItemKindRegistry {
    fn default() -> Self {
        let raw = include_str!("../../../read-data/item-kinds.json");
        let parsed: Value =
            serde_json::from_str(raw).expect("read-data/item-kinds.json must parse");
        Self::from_json(&parsed)
    }
}

impl ItemKindRegistry {
    pub fn from_json(reg: &Value) -> Self {
        let mut by_kind = BTreeMap::new();
        if let Some(arr) = reg.get("kinds").and_then(|v| v.as_array()) {
            for row in arr {
                if let Some(k) = row.get("kind").and_then(|v| v.as_str()) {
                    by_kind.insert(k.trim().to_ascii_lowercase(), row.clone());
                }
            }
        }
        let fallback = reg.get("fallback").cloned().unwrap_or_else(|| {
            json!({
                "kind": "url",
                "renderer_owner": "link-card",
                "renderer": "link-card",
                "interactive": true,
                "resizable": true,
                "supports_improve": false,
                "default_size": { "width": 360, "height": 140 }
            })
        });
        Self { by_kind, fallback }
    }

    pub fn get_exact(&self, kind: &str) -> Option<&Value> {
        self.by_kind.get(&kind.trim().to_ascii_lowercase())
    }

    pub fn resolve(&self, kind: &str) -> Value {
        let key = kind.trim().to_ascii_lowercase();
        if let Some(row) = self.by_kind.get(&key) {
            let mut out = row.clone();
            if let Some(obj) = out.as_object_mut() {
                obj.insert("matched".into(), Value::Bool(true));
            }
            return out;
        }
        let mut fb = self.fallback.clone();
        if let Some(obj) = fb.as_object_mut() {
            obj.insert(
                "requested_kind".into(),
                if key.is_empty() {
                    Value::Null
                } else {
                    Value::String(key)
                },
            );
            obj.insert("matched".into(), Value::Bool(false));
        }
        fb
    }
}

// ---------------------------------------------------------------------------
// Unique pure helpers ported 100% from board_store.py
// ---------------------------------------------------------------------------

pub fn default_audio_profiles() -> Value {
    let raw = include_str!("../../../read-data/audio-profiles.json");
    serde_json::from_str(raw).expect("read-data/audio-profiles.json must parse")
}

pub fn default_sketch_shapes() -> Value {
    let raw = include_str!("../../../read-data/sketch-shapes.json");
    serde_json::from_str(raw).expect("read-data/sketch-shapes.json must parse")
}

/// Resolve open-DATA rising music parameters for a 0..1 work completion ratio
/// (port of `board_store.py#resolve_progress_music_tier`).
pub fn resolve_progress_music_tier(
    progress_ratio: f64,
    profiles: Option<&Value>,
) -> Result<Value, SpaceBoardError> {
    require_finite(progress_ratio, "progress_ratio")?;
    let owned_default;
    let prof = match profiles {
        Some(p) => p,
        None => {
            owned_default = default_audio_profiles();
            &owned_default
        }
    };
    let clamped = progress_ratio.clamp(0.0, 1.0);
    let mut chosen = json!({
        "min_progress": 0.0,
        "stage": "starting",
        "mood": "calm",
        "bpm": 66,
        "energy": 0.2,
        "active_stems": ["pad"],
        "musical_key": "F major",
    });
    if let Some(curve) = prof.get("progress_music_curve").and_then(|v| v.as_array()) {
        let mut sorted: Vec<&Value> = curve.iter().collect();
        sorted.sort_by(|a, b| {
            let pa = a.get("min_progress").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let pb = b.get("min_progress").and_then(|v| v.as_f64()).unwrap_or(0.0);
            pa.total_cmp(&pb)
        });
        for tier in sorted {
            let min_p = tier.get("min_progress").and_then(|v| v.as_f64()).unwrap_or(0.0);
            if clamped + 1e-9 >= min_p {
                chosen = tier.clone();
            }
        }
    }
    let base_bpm = chosen.get("bpm").and_then(|v| v.as_i64()).unwrap_or(80);
    let bpm = if clamped < 1.0 {
        (base_bpm as f64 + clamped * 6.0).round() as i64
    } else {
        base_bpm
    };
    let energy = round_n(
        chosen
            .get("energy")
            .and_then(|v| v.as_f64())
            .unwrap_or(0.2)
            .max(clamped),
        3,
    );
    let waveform: Vec<f64> = (0..12)
        .map(|i| {
            let raw = 0.2 + energy * (0.4 + 0.4 * (((i * 7 + 3) % 5) as f64) / 4.0);
            round_n(raw.clamp(0.15, 1.0), 2)
        })
        .collect();
    Ok(json!({
        "progress": round_n(clamped, 4),
        "stage": chosen.get("stage").and_then(|v| v.as_str()).unwrap_or("starting"),
        "mood": chosen.get("mood").and_then(|v| v.as_str()).unwrap_or("calm"),
        "bpm": bpm,
        "energy": energy,
        "active_stems": chosen.get("active_stems").cloned().unwrap_or_else(|| json!(["pad"])),
        "musical_key": chosen.get("musical_key").and_then(|v| v.as_str()).unwrap_or("F major"),
        "waveform": waveform,
    }))
}

/// Resolve spoken sketch utterance into real canvas & SVG strokes from open-DATA `sketch-shapes.json`
/// (port of `board_store.py#build_sketch_strokes`).
pub fn build_sketch_strokes(
    utterance: &str,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    shapes_data: Option<&Value>,
) -> Result<Value, SpaceBoardError> {
    require_finite(x, "x")?;
    require_finite(y, "y")?;
    require_finite(width, "width")?;
    require_finite(height, "height")?;
    let owned_default;
    let data = match shapes_data {
        Some(s) => s,
        None => {
            owned_default = default_sketch_shapes();
            &owned_default
        }
    };
    let vocab = data.get("shapes").and_then(|v| v.as_object());
    let text = utterance.trim();
    let tok_re = Regex::new(r"[a-z]+").expect("valid word regex");
    let low = text.to_ascii_lowercase();

    let mut matched_keys: Vec<String> = Vec::new();
    if let Some(vmap) = vocab {
        for m in tok_re.find_iter(&low) {
            let tok = m.as_str();
            let candidate = if tok.ends_with('s') && tok.len() > 1 && vmap.contains_key(&tok[..tok.len() - 1]) {
                &tok[..tok.len() - 1]
            } else {
                tok
            };
            if vmap.contains_key(candidate) && !matched_keys.iter().any(|k| k == candidate) {
                matched_keys.push(candidate.to_string());
            }
        }
    }

    let mut strokes_world: Vec<Vec<[f64; 2]>> = Vec::new();
    let mut svg_paths: Vec<String> = Vec::new();

    if !matched_keys.is_empty() {
        if let Some(vmap) = vocab {
            for key in &matched_keys {
                if let Some(strokes) = vmap
                    .get(key)
                    .and_then(|spec| spec.get("strokes"))
                    .and_then(|s| s.as_array())
                {
                    for norm_stroke in strokes {
                        if let Some(pts) = norm_stroke.as_array() {
                            let mut pts_w = Vec::new();
                            let mut local_parts = Vec::new();
                            for pt in pts {
                                if let Some(pair) = pt.as_array() {
                                    if pair.len() >= 2 {
                                        if let (Some(nx), Some(ny)) = (pair[0].as_f64(), pair[1].as_f64()) {
                                            pts_w.push([round_n(x + nx * width, 2), round_n(y + ny * height, 2)]);
                                            local_parts.push(format!("{} {}", round_n(nx * 100.0, 2), round_n(ny * 100.0, 2)));
                                        }
                                    }
                                }
                            }
                            if pts_w.len() >= 2 {
                                strokes_world.push(pts_w);
                                svg_paths.push(format!("M {}", local_parts.join(" L ")));
                            }
                        }
                    }
                }
            }
        }
    } else {
        let seed_src = if text.is_empty() { "sketch" } else { text };
        let seed: usize = seed_src
            .chars()
            .enumerate()
            .map(|(i, ch)| (ch as usize) * (i + 1))
            .sum();
        let sides = 3 + (seed % 5);
        let (cx, cy, rx, ry) = (0.5_f64, 0.5_f64, 0.3_f64, 0.28_f64);
        let mut pts_w = Vec::with_capacity(sides + 1);
        let mut local_parts = Vec::with_capacity(sides + 1);
        for idx in 0..=sides {
            let ang = (std::f64::consts::TAU * idx as f64) / (sides as f64) - std::f64::consts::FRAC_PI_2;
            let nx = cx + rx * ang.cos();
            let ny = cy + ry * ang.sin();
            pts_w.push([round_n(x + nx * width, 2), round_n(y + ny * height, 2)]);
            local_parts.push(format!("{} {}", round_n(nx * 100.0, 2), round_n(ny * 100.0, 2)));
        }
        strokes_world.push(pts_w);
        svg_paths.push(format!("M {}", local_parts.join(" L ")));
    }

    Ok(json!({
        "utterance": text,
        "matched_shapes": if matched_keys.is_empty() { vec!["geometric-fallback".to_string()] } else { matched_keys },
        "strokes_world": strokes_world,
        "svg_paths": svg_paths,
    }))
}

// ---------------------------------------------------------------------------
// Playable Board Games against an AI (Tic-Tac-Toe & Chess — port of board_store.py)
// ---------------------------------------------------------------------------

const TTT_LINES: [[usize; 3]; 8] = [
    [0, 1, 2], [3, 4, 5], [6, 7, 8],
    [0, 3, 6], [1, 4, 7], [2, 5, 8],
    [0, 4, 8], [2, 4, 6],
];

fn ttt_winner(board: &[String]) -> Option<String> {
    for [a, b, c] in TTT_LINES {
        if !board[a].is_empty() && board[a] == board[b] && board[b] == board[c] {
            return Some(board[a].clone());
        }
    }
    None
}

fn ttt_best_ai_move(board: &mut [String], ai_mark: &str, human_mark: &str) -> Option<usize> {
    let empties: Vec<usize> = board
        .iter()
        .enumerate()
        .filter(|(_, c)| c.is_empty())
        .map(|(i, _)| i)
        .collect();
    if empties.is_empty() {
        return None;
    }
    for &idx in &empties {
        board[idx] = ai_mark.to_string();
        let won = ttt_winner(board).as_deref() == Some(ai_mark);
        board[idx].clear();
        if won {
            return Some(idx);
        }
    }
    for &idx in &empties {
        board[idx] = human_mark.to_string();
        let threat = ttt_winner(board).as_deref() == Some(human_mark);
        board[idx].clear();
        if threat {
            return Some(idx);
        }
    }
    for pref in [4, 0, 2, 6, 8, 1, 3, 5, 7] {
        if empties.contains(&pref) {
            return Some(pref);
        }
    }
    Some(empties[0])
}

fn initial_chess_board() -> Vec<Vec<String>> {
    let rows: [&[&str; 8]; 8] = [
        &["r", "n", "b", "q", "k", "b", "n", "r"],
        &["p", "p", "p", "p", "p", "p", "p", "p"],
        &["", "", "", "", "", "", "", ""],
        &["", "", "", "", "", "", "", ""],
        &["", "", "", "", "", "", "", ""],
        &["", "", "", "", "", "", "", ""],
        &["P", "P", "P", "P", "P", "P", "P", "P"],
        &["R", "N", "B", "Q", "K", "B", "N", "R"],
    ];
    rows.iter()
        .map(|r| r.iter().map(|s| (*s).to_string()).collect())
        .collect()
}

fn parse_chess_sq(sq: &str) -> Result<(usize, usize), SpaceBoardError> {
    let s = sq.trim().to_ascii_lowercase();
    let bytes = s.as_bytes();
    if bytes.len() != 2 || !(b'a'..=b'h').contains(&bytes[0]) || !(b'1'..=b'8').contains(&bytes[1]) {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidConfig,
            "invalid_chess_square",
            format!("invalid chess square: '{sq}'"),
        ));
    }
    let col = (bytes[0] - b'a') as usize;
    let row = (b'8' - bytes[1]) as usize;
    Ok((row, col))
}

fn fmt_chess_sq(row: usize, col: usize) -> String {
    format!("{}{}", (b'a' + col as u8) as char, 8 - row)
}

fn chess_piece_moves(board: &[Vec<String>], r: usize, c: usize) -> Vec<(usize, usize)> {
    let piece = &board[r][c];
    if piece.is_empty() {
        return Vec::new();
    }
    let ch = piece.chars().next().unwrap();
    let is_white = ch.is_ascii_uppercase();
    let kind = ch.to_ascii_lowercase();
    let mut moves = Vec::new();

    let in_b = |rr: isize, cc: isize| -> bool { (0..8).contains(&rr) && (0..8).contains(&cc) };
    let is_enemy = |rr: usize, cc: usize| -> bool {
        board[rr][cc]
            .chars()
            .next()
            .map(|p| p.is_ascii_uppercase() != is_white)
            .unwrap_or(false)
    };
    let is_ally = |rr: usize, cc: usize| -> bool {
        board[rr][cc]
            .chars()
            .next()
            .map(|p| p.is_ascii_uppercase() == is_white)
            .unwrap_or(false)
    };

    let ri = r as isize;
    let ci = c as isize;
    match kind {
        'p' => {
            let step: isize = if is_white { -1 } else { 1 };
            let start_row = if is_white { 6 } else { 1 };
            if in_b(ri + step, ci) && board[(ri + step) as usize][c].is_empty() {
                moves.push(((ri + step) as usize, c));
                if r == start_row && in_b(ri + 2 * step, ci) && board[(ri + 2 * step) as usize][c].is_empty() {
                    moves.push(((ri + 2 * step) as usize, c));
                }
            }
            for dc in [-1isize, 1] {
                if in_b(ri + step, ci + dc) && is_enemy((ri + step) as usize, (ci + dc) as usize) {
                    moves.push(((ri + step) as usize, (ci + dc) as usize));
                }
            }
        }
        'n' => {
            for (dr, dc) in [(-2, -1), (-2, 1), (-1, -2), (-1, 2), (1, -2), (1, 2), (2, -1), (2, 1)] {
                let (nr, nc) = (ri + dr, ci + dc);
                if in_b(nr, nc) && !is_ally(nr as usize, nc as usize) {
                    moves.push((nr as usize, nc as usize));
                }
            }
        }
        'k' => {
            for dr in -1..=1 {
                for dc in -1..=1 {
                    if dr == 0 && dc == 0 {
                        continue;
                    }
                    let (nr, nc) = (ri + dr, ci + dc);
                    if in_b(nr, nc) && !is_ally(nr as usize, nc as usize) {
                        moves.push((nr as usize, nc as usize));
                    }
                }
            }
        }
        _ => {
            let mut dirs = Vec::new();
            if kind == 'r' || kind == 'q' {
                dirs.extend_from_slice(&[(-1, 0), (1, 0), (0, -1), (0, 1)]);
            }
            if kind == 'b' || kind == 'q' {
                dirs.extend_from_slice(&[(-1, -1), (-1, 1), (1, -1), (1, 1)]);
            }
            for (dr, dc) in dirs {
                let mut nr = ri + dr;
                let mut nc = ci + dc;
                while in_b(nr, nc) {
                    let (ru, cu) = (nr as usize, nc as usize);
                    if is_ally(ru, cu) {
                        break;
                    }
                    moves.push((ru, cu));
                    if is_enemy(ru, cu) {
                        break;
                    }
                    nr += dr;
                    nc += dc;
                }
            }
        }
    }
    moves
}

fn chess_piece_value(piece: &str) -> i32 {
    match piece.to_ascii_lowercase().as_str() {
        "p" => 1,
        "n" | "b" => 3,
        "r" => 5,
        "q" => 9,
        "k" => 100,
        _ => 0,
    }
}

/// Create initial open-DATA state for a playable on-layer board game (`tic-tac-toe` or `chess`).
pub fn board_game_new(
    game_type: &str,
    human_actor: &str,
    ai_actor: &str,
) -> Result<Value, SpaceBoardError> {
    let gtype = game_type.trim().to_ascii_lowercase();
    match gtype.as_str() {
        "" | "tic-tac-toe" => Ok(json!({
            "gameType": "tic-tac-toe",
            "board": vec![""; 9],
            "turn": "X",
            "status": "playing",
            "winner": Value::Null,
            "humanActor": human_actor,
            "aiActor": ai_actor,
            "moves": [],
        })),
        "chess" => Ok(json!({
            "gameType": "chess",
            "board": initial_chess_board(),
            "turn": "white",
            "status": "playing",
            "winner": Value::Null,
            "humanActor": human_actor,
            "aiActor": ai_actor,
            "moves": [],
        })),
        other => Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidConfig,
            "unsupported_game_type",
            format!("unsupported game_type: '{other}' (expected 'tic-tac-toe' or 'chess')"),
        )),
    }
}

/// Apply a validated move and optional AI counter-move on a board game (`tic-tac-toe` or `chess`).
pub fn board_game_move(
    state: &Value,
    mv: &Value,
    actor: Option<&str>,
    ai_reply: bool,
) -> Result<Value, SpaceBoardError> {
    let mut st = state.clone();
    let status = st.get("status").and_then(|v| v.as_str()).unwrap_or("");
    if status != "playing" {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidConfig,
            "game_finished",
            format!("game already finished ({status})"),
        ));
    }
    let gtype = st
        .get("gameType")
        .and_then(|v| v.as_str())
        .unwrap_or("tic-tac-toe")
        .to_ascii_lowercase();
    let mover = actor
        .or_else(|| st.get("humanActor").and_then(|v| v.as_str()))
        .unwrap_or("actor:local")
        .to_string();
    let ai_id = st
        .get("aiActor")
        .and_then(|v| v.as_str())
        .unwrap_or("actor:ai-player")
        .to_string();

    if gtype == "tic-tac-toe" {
        let mut board: Vec<String> = st
            .get("board")
            .and_then(|v| v.as_array())
            .map(|a| a.iter().map(|c| c.as_str().unwrap_or("").to_string()).collect())
            .unwrap_or_else(|| vec![String::new(); 9]);
        if board.len() != 9 {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "invalid_board",
                "tic-tac-toe board must have 9 cells",
            ));
        }
        let cell = mv.get("cell").and_then(|v| v.as_i64()).ok_or_else(|| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "missing_cell",
                "move requires integer 'cell' in 0..=8",
            )
        })?;
        if !(0..=8).contains(&cell) {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "cell_out_of_range",
                format!("cell out of range: {cell}"),
            ));
        }
        let idx = cell as usize;
        if !board[idx].is_empty() {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "cell_occupied",
                format!("cell {idx} is already occupied"),
            ));
        }
        let mark = st.get("turn").and_then(|v| v.as_str()).unwrap_or("X").to_string();
        board[idx] = mark.clone();
        if let Some(moves) = st.get_mut("moves").and_then(|v| v.as_array_mut()) {
            moves.push(json!({ "actor": mover, "mark": mark, "cell": idx, "at": now_iso() }));
        }
        if let Some(win) = ttt_winner(&board) {
            st["board"] = json!(board);
            st["status"] = json!("won");
            st["winner"] = json!(if win == "X" { mover } else { ai_id });
            return Ok(st);
        }
        if board.iter().all(|c| !c.is_empty()) {
            st["board"] = json!(board);
            st["status"] = json!("draw");
            st["winner"] = Value::Null;
            return Ok(st);
        }
        let next_turn = if mark == "X" { "O" } else { "X" };
        st["turn"] = json!(next_turn);
        if ai_reply && next_turn == "O" {
            if let Some(ai_idx) = ttt_best_ai_move(&mut board, "O", "X") {
                board[ai_idx] = "O".into();
                if let Some(moves) = st.get_mut("moves").and_then(|v| v.as_array_mut()) {
                    moves.push(json!({ "actor": ai_id, "mark": "O", "cell": ai_idx, "at": now_iso() }));
                }
                if ttt_winner(&board).is_some() {
                    st["status"] = json!("won");
                    st["winner"] = json!(ai_id);
                } else if board.iter().all(|c| !c.is_empty()) {
                    st["status"] = json!("draw");
                    st["winner"] = Value::Null;
                } else {
                    st["turn"] = json!("X");
                }
            }
        }
        st["board"] = json!(board);
        return Ok(st);
    }

    // Chess
    let mut board: Vec<Vec<String>> = st
        .get("board")
        .and_then(|v| v.as_array())
        .map(|rows| {
            rows.iter()
                .map(|r| {
                    r.as_array()
                        .map(|a| a.iter().map(|c| c.as_str().unwrap_or("").to_string()).collect())
                        .unwrap_or_default()
                })
                .collect()
        })
        .unwrap_or_else(initial_chess_board);
    if board.len() != 8 || board.iter().any(|r| r.len() != 8) {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidConfig,
            "invalid_chess_board",
            "chess board must be 8x8",
        ));
    }
    let from_str = mv.get("from").and_then(|v| v.as_str()).unwrap_or("");
    let to_str = mv.get("to").and_then(|v| v.as_str()).unwrap_or("");
    let (fr, fc) = parse_chess_sq(from_str)?;
    let (tr, tc) = parse_chess_sq(to_str)?;
    let piece = board[fr][fc].clone();
    if piece.is_empty() {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidConfig,
            "no_piece",
            format!("no piece on {from_str}"),
        ));
    }
    let is_white_turn = st.get("turn").and_then(|v| v.as_str()).unwrap_or("white") == "white";
    let piece_is_white = piece.chars().next().unwrap().is_ascii_uppercase();
    if piece_is_white != is_white_turn {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidConfig,
            "wrong_turn",
            format!("not {}'s turn", if piece_is_white { "white" } else { "black" }),
        ));
    }
    let legal = chess_piece_moves(&board, fr, fc);
    if !legal.contains(&(tr, tc)) {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidConfig,
            "illegal_chess_move",
            format!("illegal chess move: {from_str} -> {to_str}"),
        ));
    }
    let captured = board[tr][tc].clone();
    board[tr][tc] = if piece == "P" && tr == 0 {
        "Q".into()
    } else if piece == "p" && tr == 7 {
        "q".into()
    } else {
        piece.clone()
    };
    board[fr][fc].clear();
    if let Some(moves) = st.get_mut("moves").and_then(|v| v.as_array_mut()) {
        moves.push(json!({
            "actor": mover,
            "side": if is_white_turn { "white" } else { "black" },
            "from": fmt_chess_sq(fr, fc),
            "to": fmt_chess_sq(tr, tc),
            "piece": piece,
            "captured": if captured.is_empty() { Value::Null } else { json!(captured) },
            "at": now_iso(),
        }));
    }
    if captured.eq_ignore_ascii_case("k") {
        st["board"] = json!(board);
        st["status"] = json!("won");
        st["winner"] = json!(mover);
        return Ok(st);
    }
    let next_turn = if is_white_turn { "black" } else { "white" };
    st["turn"] = json!(next_turn);

    if ai_reply && next_turn == "black" {
        let mut candidates: Vec<(i32, usize, usize, usize, usize)> = Vec::new();
        for r in 0..8 {
            for c in 0..8 {
                let p = &board[r][c];
                if !p.is_empty() && p.chars().next().unwrap().is_ascii_lowercase() {
                    for (nr, nc) in chess_piece_moves(&board, r, c) {
                        let cap = &board[nr][nc];
                        let mut score = chess_piece_value(cap) * 10;
                        if (2..=5).contains(&nr) && (2..=5).contains(&nc) {
                            score += 2;
                        }
                        if p == "p" {
                            score += nr as i32;
                        }
                        candidates.push((score, r, c, nr, nc));
                    }
                }
            }
        }
        if candidates.is_empty() {
            st["board"] = json!(board);
            st["status"] = json!("draw");
            return Ok(st);
        }
        candidates.sort_by(|a, b| {
            b.0.cmp(&a.0)
                .then_with(|| a.1.cmp(&b.1))
                .then_with(|| a.2.cmp(&b.2))
                .then_with(|| a.3.cmp(&b.3))
                .then_with(|| a.4.cmp(&b.4))
        });
        let (_, ar, ac, anr, anc) = candidates[0];
        let apiece = board[ar][ac].clone();
        let acap = board[anr][anc].clone();
        board[anr][anc] = if apiece == "p" && anr == 7 {
            "q".into()
        } else {
            apiece.clone()
        };
        board[ar][ac].clear();
        if let Some(moves) = st.get_mut("moves").and_then(|v| v.as_array_mut()) {
            moves.push(json!({
                "actor": ai_id,
                "side": "black",
                "from": fmt_chess_sq(ar, ac),
                "to": fmt_chess_sq(anr, anc),
                "piece": apiece,
                "captured": if acap.is_empty() { Value::Null } else { json!(acap) },
                "at": now_iso(),
            }));
        }
        if acap.eq_ignore_ascii_case("k") {
            st["status"] = json!("won");
            st["winner"] = json!(ai_id);
        } else {
            st["turn"] = json!("white");
        }
    }
    st["board"] = json!(board);
    Ok(st)
}

/// Compute stereo pan (-1..+1), elevation (-1..+1), and distance-attenuated gain (0.25..1.0).
pub fn compute_spatial_audio_params(
    item: &Value,
    viewport_width: f64,
    viewport_height: f64,
) -> Result<Value, SpaceBoardError> {
    require_finite(viewport_width, "viewport_width")?;
    require_finite(viewport_height, "viewport_height")?;
    let vw = viewport_width.max(1.0);
    let vh = viewport_height.max(1.0);
    let x = item.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
    let y = item.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
    let w = item.get("width").and_then(|v| v.as_f64()).unwrap_or(200.0);
    let h = item.get("height").and_then(|v| v.as_f64()).unwrap_or(120.0);
    let cx = x + w * 0.5;
    let cy = y + h * 0.5;
    let nx = (cx / vw) * 2.0 - 1.0;
    let ny = (cy / vh) * 2.0 - 1.0;
    let pan = round_n(nx, 4).clamp(-1.0, 1.0);
    let elevation = round_n(-ny, 4).clamp(-1.0, 1.0);
    let dist = nx.hypot(ny);
    let gain = round_n(1.0 - 0.35 * dist.min(2.0), 4).clamp(0.25, 1.0);
    Ok(json!({
        "item_id": item.get("id").and_then(|v| v.as_str()).unwrap_or(""),
        "layer_path": item.get("layer_path").and_then(|v| v.as_str()).unwrap_or("/workspace/default"),
        "center": { "x": round_n(cx, 2), "y": round_n(cy, 2) },
        "viewport": { "width": vw, "height": vh },
        "pan": pan,
        "elevation": elevation,
        "gain": gain,
    }))
}

/// Parse natural-language voice grab-and-move utterance into canonical absolute/delta move descriptor.
pub fn parse_voice_move_command(utterance: &str, items: &[Value]) -> Option<Value> {
    let text = utterance.trim();
    if text.is_empty() {
        return None;
    }
    let low = text.to_ascii_lowercase();
    let verbs = ["move ", "grab ", "drag ", "nudge ", "shift "];
    if !verbs.iter().any(|v| low.contains(v)) {
        return None;
    }

    let mut candidates: Vec<&Value> = items.iter().collect();
    candidates.sort_by(|a, b| {
        let la = a
            .get("title")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .len()
            .max(a.get("id").and_then(|v| v.as_str()).unwrap_or("").len());
        let lb = b
            .get("title")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .len()
            .max(b.get("id").and_then(|v| v.as_str()).unwrap_or("").len());
        lb.cmp(&la)
    });

    let matched = candidates.into_iter().find(|item| {
        let iid = item
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let title = item
            .get("title")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        (!iid.is_empty() && low.contains(&iid)) || (title.len() >= 2 && low.contains(&title))
    })?;
    let item_id = matched.get("id").and_then(|v| v.as_str()).unwrap_or("");

    let to_re = Regex::new(r"\bto\s+(-?\d+(?:\.\d+)?)\s*[,\s]\s*(-?\d+(?:\.\d+)?)").ok()?;
    if let Some(caps) = to_re.captures(&low) {
        let x: f64 = caps.get(1)?.as_str().parse().ok()?;
        let y: f64 = caps.get(2)?.as_str().parse().ok()?;
        return Some(json!({
            "item_id": item_id,
            "mode": "absolute",
            "x": x,
            "y": y,
            "modality": "voice",
        }));
    }

    let dir_re =
        Regex::new(r"\b(left|right|up|down)\s+(?:by\s+)?(\d+(?:\.\d+)?)\s*(?:px|pixels)?\b")
            .ok()?;
    if let Some(caps) = dir_re.captures(&low) {
        let dir = caps.get(1)?.as_str();
        let amount: f64 = caps.get(2)?.as_str().parse().ok()?;
        let (vx, vy) = match dir {
            "left" => (-1.0, 0.0),
            "right" => (1.0, 0.0),
            "up" => (0.0, -1.0),
            "down" => (0.0, 1.0),
            _ => return None,
        };
        return Some(json!({
            "item_id": item_id,
            "mode": "delta",
            "dx": vx * amount,
            "dy": vy * amount,
            "modality": "voice",
        }));
    }
    None
}

// ---------------------------------------------------------------------------
// Lightweight MarksStore for layer_io export/import round-trips
// ---------------------------------------------------------------------------

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub struct MarksStore {
    paths: Vec<Value>,
    counter: u64,
}

impl MarksStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn append_legacy_mark(&mut self, mark: Value) -> Value {
        self.counter += 1;
        let id = new_id("mark", self.counter);
        let shape = mark
            .get("shape")
            .and_then(|v| v.as_str())
            .unwrap_or("pen")
            .to_string();
        let layer_path = mark
            .get("layer_path")
            .and_then(|v| v.as_str())
            .unwrap_or("/default")
            .to_string();
        let color = mark
            .get("color")
            .and_then(|v| v.as_str())
            .unwrap_or("#ffc65c")
            .to_string();
        let made_by = mark
            .get("made_by")
            .and_then(|v| v.as_str())
            .unwrap_or("actor:unknown")
            .to_string();

        let (points, closed) = if let Some(arr) = mark.get("points").and_then(|v| v.as_array()) {
            let pts: Vec<Value> = arr
                .iter()
                .filter_map(|p| {
                    let pair = p.as_array()?;
                    if pair.len() >= 2 {
                        Some(json!({ "values": [pair[0], pair[1]] }))
                    } else {
                        None
                    }
                })
                .collect();
            (pts, shape == "rect" || shape == "polygon")
        } else {
            let x = mark.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let y = mark.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let w = mark.get("width").and_then(|v| v.as_f64()).unwrap_or(100.0);
            let h = mark.get("height").and_then(|v| v.as_f64()).unwrap_or(60.0);
            if shape == "line" {
                (
                    vec![
                        json!({ "values": [x, y] }),
                        json!({ "values": [x + w, y + h] }),
                    ],
                    false,
                )
            } else {
                (
                    vec![
                        json!({ "values": [x, y] }),
                        json!({ "values": [x + w, y] }),
                        json!({ "values": [x + w, y + h] }),
                        json!({ "values": [x, y + h] }),
                    ],
                    true,
                )
            }
        };

        let path_obj = json!({
            "id": id,
            "shape": shape,
            "layer_path": layer_path,
            "made_by": made_by,
            "closed": closed,
            "style": { "stroke": color },
            "points": points,
        });
        self.paths.push(path_obj.clone());
        path_obj
    }

    pub fn materialize(&self, layer_path: Option<&str>) -> Value {
        let paths: Vec<Value> = self
            .paths
            .iter()
            .filter(|p| {
                layer_path.map_or(true, |lp| {
                    p.get("layer_path").and_then(|v| v.as_str()) == Some(lp)
                })
            })
            .cloned()
            .collect();
        json!({ "paths": paths })
    }
}

// ---------------------------------------------------------------------------
// Complete Append-only SpaceBoardStore (100% parity with board_store.py)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct PutItemRequest {
    pub kind: String,
    pub x: f64,
    pub y: f64,
    pub width: Option<f64>,
    pub height: Option<f64>,
    pub data: Value,
    pub title: Option<String>,
    pub layer_path: String,
    pub made_by: String,
    pub item_id: Option<String>,
    pub reason: Option<String>,
    pub step_id: Option<String>,
    pub job_id: Option<String>,
    pub ttl_mode: Option<String>,
    pub fade_policy: Option<Value>,
}

impl Default for PutItemRequest {
    fn default() -> Self {
        Self {
            kind: "note".into(),
            x: 120.0,
            y: 120.0,
            width: None,
            height: None,
            data: json!({}),
            title: None,
            layer_path: "/default".into(),
            made_by: "actor:unknown".into(),
            item_id: None,
            reason: None,
            step_id: None,
            job_id: None,
            ttl_mode: None,
            fade_policy: None,
        }
    }
}

#[derive(Debug, Default, Clone)]
struct ReactionBucket {
    reactions: BTreeMap<String, Vec<String>>,
    votes: BTreeMap<String, i64>,
}

pub struct SpaceBoardStore {
    store_dir: Option<PathBuf>,
    kinds_registry: ItemKindRegistry,
    events: Vec<Value>,
    items: BTreeMap<String, Value>,
    links: BTreeMap<String, Value>,
    comments: BTreeMap<String, Vec<Value>>,
    reactions: BTreeMap<String, ReactionBucket>,
    share_links: BTreeMap<String, Value>,
    reasons: BTreeMap<String, Vec<Value>>,
    seen: BTreeMap<String, BTreeMap<String, Value>>,
    z_counter: u64,
    id_counter: u64,
}

impl SpaceBoardStore {
    pub fn new(
        store_dir: Option<PathBuf>,
        registry: ItemKindRegistry,
    ) -> Result<Self, SpaceBoardError> {
        let mut store = Self {
            store_dir,
            kinds_registry: registry,
            events: Vec::new(),
            items: BTreeMap::new(),
            links: BTreeMap::new(),
            comments: BTreeMap::new(),
            reactions: BTreeMap::new(),
            share_links: BTreeMap::new(),
            reasons: BTreeMap::new(),
            seen: BTreeMap::new(),
            z_counter: 0,
            id_counter: 0,
        };
        if let Some(ref d) = store.store_dir.clone() {
            fs::create_dir_all(d).map_err(|e| {
                SpaceBoardError::new(SpaceBoardErrorCode::IoError, "board_dir_failed", e.to_string())
            })?;
            store.load_existing()?;
        }
        Ok(store)
    }

    fn log_path(&self) -> Option<PathBuf> {
        self.store_dir.as_ref().map(|d| d.join("board-events.jsonl"))
    }

    fn append_event(&mut self, ev: Value) -> Result<(), SpaceBoardError> {
        if let Some(p) = self.log_path() {
            let mut fh = OpenOptions::new()
                .create(true)
                .append(true)
                .open(&p)
                .map_err(|e| {
                    SpaceBoardError::new(
                        SpaceBoardErrorCode::IoError,
                        "board_log_open_failed",
                        e.to_string(),
                    )
                })?;
            let line = serde_json::to_string(&ev).map_err(|e| {
                SpaceBoardError::new(
                    SpaceBoardErrorCode::SerializationError,
                    "board_event_serialize_failed",
                    e.to_string(),
                )
            })?;
            writeln!(fh, "{line}").map_err(|e| {
                SpaceBoardError::new(
                    SpaceBoardErrorCode::IoError,
                    "board_log_write_failed",
                    e.to_string(),
                )
            })?;
        }
        self.events.push(ev);
        Ok(())
    }

    fn load_existing(&mut self) -> Result<(), SpaceBoardError> {
        let Some(p) = self.log_path() else {
            return Ok(());
        };
        if !p.is_file() {
            return Ok(());
        }
        let raw = fs::read_to_string(&p).map_err(|e| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::IoError,
                "board_log_read_failed",
                e.to_string(),
            )
        })?;
        for line in raw.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            if let Ok(ev) = serde_json::from_str::<Value>(trimmed) {
                if ev.is_object() {
                    self.apply_event(&ev);
                    self.events.push(ev);
                }
            }
        }
        Ok(())
    }

    fn prune_links_for_item(&mut self, item_id: &str) {
        self.links.retain(|_, lk| {
            lk.get("from_id").and_then(|v| v.as_str()) != Some(item_id)
                && lk.get("to_id").and_then(|v| v.as_str()) != Some(item_id)
        });
    }

    fn assert_can_mutate(
        &self,
        item_id: &str,
        actor: Option<&str>,
        allow_system: bool,
    ) -> Result<&Value, SpaceBoardError> {
        let item = self.items.get(item_id).ok_or_else(|| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::ItemNotFound,
                "item_not_found",
                format!("Unknown board item: {item_id}"),
            )
        })?;
        if item.get("locked").and_then(|v| v.as_bool()).unwrap_or(false) {
            let owner = item
                .get("locked_by")
                .or_else(|| item.get("made_by"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            let acting = actor.unwrap_or("").trim();
            if allow_system && acting == "actor:system" {
                return Ok(item);
            }
            if acting.is_empty() || (!owner.is_empty() && acting != owner) {
                return Err(SpaceBoardError::new(
                    SpaceBoardErrorCode::ItemLocked,
                    "item_locked",
                    format!(
                        "Board item {item_id} is locked by its maker '{owner}'; actor '{acting}' cannot change it"
                    ),
                ));
            }
        }
        Ok(item)
    }

    fn apply_event(&mut self, ev: &Value) {
        let op = ev.get("op").and_then(|v| v.as_str()).unwrap_or("");
        let item_id = ev.get("id").and_then(|v| v.as_str()).unwrap_or("");
        match op {
            "put" => {
                if let Some(item) = ev.get("item") {
                    if let Some(id) = item.get("id").and_then(|v| v.as_str()) {
                        let z = item.get("z_index").and_then(|v| v.as_u64()).unwrap_or(0);
                        if z > self.z_counter {
                            self.z_counter = z;
                        }
                        self.items.insert(id.to_string(), item.clone());
                    }
                }
            }
            "move" => {
                if let Some(row) = self.items.get_mut(item_id).and_then(|v| v.as_object_mut()) {
                    if let Some(x) = ev.get("x").and_then(|v| v.as_f64()) {
                        row.insert("x".into(), Value::from(x));
                    }
                    if let Some(y) = ev.get("y").and_then(|v| v.as_f64()) {
                        row.insert("y".into(), Value::from(y));
                    }
                    if let Some(at) = ev.get("at") {
                        row.insert("updated_at".into(), at.clone());
                    }
                    if let Some(by) = ev.get("made_by").and_then(|v| v.as_str()) {
                        row.insert("last_acted_by".into(), Value::String(by.to_string()));
                    }
                    if let Some(m) = ev.get("modality").and_then(|v| v.as_str()) {
                        row.insert("last_input_modality".into(), Value::String(m.to_string()));
                    }
                }
            }
            "resize" => {
                if let Some(row) = self.items.get_mut(item_id).and_then(|v| v.as_object_mut()) {
                    if let Some(w) = ev.get("width").and_then(|v| v.as_f64()) {
                        row.insert("width".into(), Value::from(w));
                    }
                    if let Some(h) = ev.get("height").and_then(|v| v.as_f64()) {
                        row.insert("height".into(), Value::from(h));
                    }
                    if let Some(at) = ev.get("at") {
                        row.insert("updated_at".into(), at.clone());
                    }
                    if let Some(by) = ev.get("made_by").and_then(|v| v.as_str()) {
                        row.insert("last_acted_by".into(), Value::String(by.to_string()));
                    }
                }
            }
            "rotate" => {
                if let Some(row) = self.items.get_mut(item_id).and_then(|v| v.as_object_mut()) {
                    if let Some(deg) = ev.get("rotation_deg").and_then(|v| v.as_f64()) {
                        row.insert("rotation_deg".into(), Value::from(deg.rem_euclid(360.0)));
                    }
                    if let Some(at) = ev.get("at") {
                        row.insert("updated_at".into(), at.clone());
                    }
                    if let Some(by) = ev.get("made_by").and_then(|v| v.as_str()) {
                        row.insert("last_acted_by".into(), Value::String(by.to_string()));
                    }
                }
            }
            "crop" => {
                if let Some(row) = self.items.get_mut(item_id).and_then(|v| v.as_object_mut()) {
                    row.insert("crop".into(), ev.get("crop").cloned().unwrap_or(Value::Null));
                    if let Some(at) = ev.get("at") {
                        row.insert("updated_at".into(), at.clone());
                    }
                    if let Some(by) = ev.get("made_by").and_then(|v| v.as_str()) {
                        row.insert("last_acted_by".into(), Value::String(by.to_string()));
                    }
                }
            }
            "lock" => {
                if let Some(row) = self.items.get_mut(item_id).and_then(|v| v.as_object_mut()) {
                    row.insert("locked".into(), Value::Bool(true));
                    let by = ev
                        .get("made_by")
                        .and_then(|v| v.as_str())
                        .or_else(|| row.get("made_by").and_then(|v| v.as_str()))
                        .unwrap_or("")
                        .to_string();
                    row.insert("locked_by".into(), Value::String(by));
                    if let Some(at) = ev.get("at") {
                        row.insert("updated_at".into(), at.clone());
                    }
                }
            }
            "unlock" => {
                if let Some(row) = self.items.get_mut(item_id).and_then(|v| v.as_object_mut()) {
                    row.insert("locked".into(), Value::Bool(false));
                    row.insert("locked_by".into(), Value::Null);
                    if let Some(at) = ev.get("at") {
                        row.insert("updated_at".into(), at.clone());
                    }
                }
            }
            "pin_media" => {
                if let Some(row) = self.items.get_mut(item_id).and_then(|v| v.as_object_mut()) {
                    row.insert(
                        "media_anchor".into(),
                        ev.get("media_anchor").cloned().unwrap_or(Value::Null),
                    );
                    if let Some(at) = ev.get("at") {
                        row.insert("updated_at".into(), at.clone());
                    }
                }
            }
            "react" => {
                if self.items.contains_key(item_id) {
                    let reaction = ev
                        .get("reaction")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .trim()
                        .to_string();
                    let actor = ev
                        .get("made_by")
                        .and_then(|v| v.as_str())
                        .unwrap_or("actor:unknown")
                        .trim()
                        .to_string();
                    let active = ev.get("active").and_then(|v| v.as_bool()).unwrap_or(true);
                    let vote = ev.get("vote").and_then(|v| v.as_i64()).unwrap_or(1);
                    let bucket = self.reactions.entry(item_id.to_string()).or_default();
                    if !reaction.is_empty() {
                        let list = bucket.reactions.entry(reaction.clone()).or_default();
                        if active {
                            if !list.contains(&actor) {
                                list.push(actor.clone());
                            }
                        } else {
                            list.retain(|a| a != &actor);
                            if list.is_empty() {
                                bucket.reactions.remove(&reaction);
                            }
                        }
                    }
                    if active && vote != 0 {
                        bucket.votes.insert(actor, vote);
                    } else if !active {
                        bucket.votes.remove(&actor);
                    }
                    let reacts_val = json!(bucket.reactions);
                    let votes_val = json!(bucket.votes);
                    if let Some(row) = self.items.get_mut(item_id).and_then(|v| v.as_object_mut()) {
                        row.insert("reactions".into(), reacts_val);
                        row.insert("votes".into(), votes_val);
                    }
                }
            }
            "select" => {
                let selected_ids: BTreeSet<String> = ev
                    .get("selected_ids")
                    .and_then(|v| v.as_array())
                    .into_iter()
                    .flatten()
                    .filter_map(|v| v.as_str().map(String::from))
                    .collect();
                for (iid, row_val) in &mut self.items {
                    if let Some(row) = row_val.as_object_mut() {
                        let sel = selected_ids.contains(iid);
                        row.insert("selected".into(), Value::Bool(sel));
                        if sel {
                            self.z_counter += 1;
                            row.insert("z_index".into(), Value::from(self.z_counter));
                        }
                    }
                }
            }
            "patch_data" => {
                if let Some(row) = self.items.get_mut(item_id).and_then(|v| v.as_object_mut()) {
                    let replace = ev.get("replace").and_then(|v| v.as_bool()).unwrap_or(false);
                    let incoming = ev.get("data").cloned().unwrap_or(Value::Null);
                    if replace {
                        row.insert("data".into(), incoming);
                    } else if let (Some(existing), Some(inc_obj)) = (
                        row.get_mut("data").and_then(|v| v.as_object_mut()),
                        incoming.as_object(),
                    ) {
                        for (k, v) in inc_obj {
                            existing.insert(k.clone(), v.clone());
                        }
                    } else {
                        row.insert("data".into(), incoming);
                    }
                    if let Some(at) = ev.get("at") {
                        row.insert("updated_at".into(), at.clone());
                    }
                    if let Some(by) = ev.get("made_by").and_then(|v| v.as_str()) {
                        row.insert("last_acted_by".into(), Value::String(by.to_string()));
                    }
                }
            }
            "remove" => {
                self.items.remove(item_id);
                self.prune_links_for_item(item_id);
            }
            "link_items" => {
                if let Some(lk) = ev.get("link") {
                    if let Some(lid) = lk.get("id").and_then(|v| v.as_str()) {
                        self.links.insert(lid.to_string(), lk.clone());
                    }
                }
            }
            "unlink_items" => {
                let lid = ev
                    .get("link_id")
                    .or_else(|| ev.get("id"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                self.links.remove(lid);
            }
            "add_comment" => {
                if let Some(c) = ev.get("comment") {
                    if let Some(iid) = c.get("item_id").and_then(|v| v.as_str()) {
                        self.comments
                            .entry(iid.to_string())
                            .or_default()
                            .push(c.clone());
                    }
                }
            }
            "expire_job" => {
                if let Some(removed) = ev.get("removed_ids").and_then(|v| v.as_array()) {
                    for rid in removed {
                        if let Some(rs) = rid.as_str() {
                            self.items.remove(rs);
                            self.prune_links_for_item(rs);
                        }
                    }
                } else {
                    let target_job = ev.get("job_id").and_then(|v| v.as_str()).unwrap_or("");
                    let to_rm: Vec<String> = self
                        .items
                        .iter()
                        .filter(|(_, r)| {
                            r.get("job_id").and_then(|v| v.as_str()) == Some(target_job)
                                && r.get("ttl_mode").and_then(|v| v.as_str()) == Some("job")
                        })
                        .map(|(k, _)| k.clone())
                        .collect();
                    for rs in to_rm {
                        self.items.remove(&rs);
                        self.prune_links_for_item(&rs);
                    }
                }
            }
            "create_share_link" => {
                if let Some(rec) = ev.get("share_link") {
                    if let Some(tok) = rec.get("token").and_then(|v| v.as_str()) {
                        self.share_links.insert(tok.to_string(), rec.clone());
                    }
                }
            }
            "revoke_share_link" => {
                let tok = ev.get("token").and_then(|v| v.as_str()).unwrap_or("");
                if let Some(obj) = self.share_links.get_mut(tok).and_then(|v| v.as_object_mut()) {
                    obj.insert("revoked".into(), Value::Bool(true));
                    if let Some(at) = ev.get("at") {
                        obj.insert("revoked_at".into(), at.clone());
                    }
                    if let Some(by) = ev.get("made_by") {
                        obj.insert("revoked_by".into(), by.clone());
                    }
                }
            }
            "pin_reason" => {
                if let Some(rec) = ev.get("reason_record") {
                    if let Some(tid) = rec.get("item_id").and_then(|v| v.as_str()) {
                        let list = self.reasons.entry(tid.to_string()).or_default();
                        list.push(rec.clone());
                        let snapshot = Value::Array(list.clone());
                        if let Some(row) = self.items.get_mut(tid).and_then(|v| v.as_object_mut()) {
                            row.insert("pinned_reasons".into(), snapshot);
                            if let Some(at) = ev.get("at") {
                                row.insert("updated_at".into(), at.clone());
                            }
                        }
                    }
                }
            }
            "record_seen" => {
                let tid = ev.get("item_id").and_then(|v| v.as_str()).unwrap_or("");
                let actor_id = ev.get("actor_id").and_then(|v| v.as_str()).unwrap_or("").trim();
                if !tid.is_empty() && !actor_id.is_empty() {
                    let at = ev
                        .get("at")
                        .and_then(|v| v.as_str())
                        .map(String::from)
                        .unwrap_or_else(now_iso);
                    let surface = ev
                        .get("surface")
                        .and_then(|v| v.as_str())
                        .unwrap_or("layer")
                        .to_string();
                    let bucket = self.seen.entry(tid.to_string()).or_default();
                    if let Some(existing) = bucket.get_mut(actor_id).and_then(|v| v.as_object_mut()) {
                        existing.insert("last_seen_at".into(), Value::String(at));
                        let c = existing.get("count").and_then(|v| v.as_u64()).unwrap_or(1) + 1;
                        existing.insert("count".into(), Value::from(c));
                        existing.insert("surface".into(), Value::String(surface));
                    } else {
                        bucket.insert(
                            actor_id.to_string(),
                            json!({
                                "actor_id": actor_id,
                                "first_seen_at": at,
                                "last_seen_at": at,
                                "count": 1,
                                "surface": surface,
                            }),
                        );
                    }
                    let seen_list = Value::Array(bucket.values().cloned().collect());
                    if let Some(row) = self.items.get_mut(tid).and_then(|v| v.as_object_mut()) {
                        row.insert("seen_by".into(), seen_list);
                    }
                }
            }
            _ => {}
        }
    }

    pub fn put(&mut self, req: PutItemRequest) -> Result<Value, SpaceBoardError> {
        require_finite(req.x, "x")?;
        require_finite(req.y, "y")?;
        let descriptor = self.kinds_registry.resolve(&req.kind);
        let def_w = descriptor
            .get("default_size")
            .and_then(|s| s.get("width"))
            .and_then(|v| v.as_f64())
            .unwrap_or(360.0);
        let def_h = descriptor
            .get("default_size")
            .and_then(|s| s.get("height"))
            .and_then(|v| v.as_f64())
            .unwrap_or(240.0);
        let w = req.width.unwrap_or(def_w);
        let h = req.height.unwrap_or(def_h);
        require_finite(w, "width")?;
        require_finite(h, "height")?;

        if let Some(ref mode) = req.ttl_mode {
            let m = mode.trim().to_ascii_lowercase();
            if m != "job" && m != "age" {
                return Err(SpaceBoardError::new(
                    SpaceBoardErrorCode::InvalidConfig,
                    "invalid_ttl_mode",
                    format!("ttl_mode must be 'job' or 'age', got '{mode}'"),
                ));
            }
        }
        if let Some(ref fp) = req.fade_policy {
            if !fp.is_object() {
                return Err(SpaceBoardError::new(
                    SpaceBoardErrorCode::InvalidConfig,
                    "invalid_fade_policy",
                    "fade_policy must be a JSON object",
                ));
            }
        }

        self.z_counter += 1;
        self.id_counter += 1;
        let id = req
            .item_id
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| new_id("item", self.id_counter));
        let now = now_iso();
        let resolved_kind = if !req.kind.trim().is_empty() {
            req.kind.clone()
        } else {
            descriptor
                .get("kind")
                .and_then(|v| v.as_str())
                .unwrap_or("url")
                .to_string()
        };
        let default_title = descriptor
            .get("label")
            .and_then(|v| v.as_str())
            .unwrap_or(&resolved_kind)
            .to_string();

        let mut item = json!({
            "id": id,
            "kind": resolved_kind,
            "renderer_owner": descriptor.get("renderer_owner").cloned().unwrap_or(json!("link-card")),
            "renderer": descriptor.get("renderer").cloned().unwrap_or(json!("link-card")),
            "supports_improve": descriptor.get("supports_improve").and_then(|v| v.as_bool()).unwrap_or(false),
            "interactive": descriptor.get("interactive").and_then(|v| v.as_bool()).unwrap_or(true),
            "resizable": descriptor.get("resizable").and_then(|v| v.as_bool()).unwrap_or(true),
            "layer_path": req.layer_path,
            "made_by": req.made_by,
            "title": req.title.unwrap_or(default_title),
            "x": req.x,
            "y": req.y,
            "width": w,
            "height": h,
            "rotation_deg": 0.0,
            "crop": Value::Null,
            "locked": false,
            "locked_by": Value::Null,
            "media_anchor": Value::Null,
            "data": if req.data.is_null() { json!({}) } else { req.data },
            "selected": false,
            "z_index": self.z_counter,
            "created_at": now,
            "updated_at": now,
        });
        if let Some(obj) = item.as_object_mut() {
            if let Some(comp) = descriptor.get("a2ui_component") {
                obj.insert("a2ui_component".into(), comp.clone());
            }
            if let Some(reason) = req.reason {
                obj.insert("reason".into(), Value::String(reason));
            }
            if let Some(step_id) = req.step_id {
                obj.insert("step_id".into(), Value::String(step_id));
            }
            if let Some(job_id) = req.job_id {
                obj.insert("job_id".into(), Value::String(job_id));
            }
            if let Some(ttl_mode) = req.ttl_mode {
                obj.insert("ttl_mode".into(), Value::String(ttl_mode.trim().to_ascii_lowercase()));
            }
            if let Some(fp) = req.fade_policy {
                obj.insert("fade_policy".into(), fp);
            }
        }

        let ev = json!({ "op": "put", "id": id, "at": now, "made_by": req.made_by, "item": item });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(self.items[&id].clone())
    }

    pub fn lock(&mut self, item_id: &str, made_by: &str) -> Result<Value, SpaceBoardError> {
        let item = self.items.get(item_id).ok_or_else(|| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::ItemNotFound,
                "item_not_found",
                format!("Unknown board item: {item_id}"),
            )
        })?;
        let owner = item
            .get("made_by")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim();
        let acting = made_by.trim();
        if !owner.is_empty() && acting != owner {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::ItemLocked,
                "only_maker_can_lock",
                format!("Only maker '{owner}' can lock item {item_id}, not '{acting}'"),
            ));
        }
        let ev = json!({
            "op": "lock",
            "id": item_id,
            "at": now_iso(),
            "made_by": if acting.is_empty() { owner } else { acting },
        });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(self.items[item_id].clone())
    }

    pub fn unlock(&mut self, item_id: &str, made_by: &str) -> Result<Value, SpaceBoardError> {
        self.assert_can_mutate(item_id, Some(made_by), false)?;
        let ev = json!({ "op": "unlock", "id": item_id, "at": now_iso(), "made_by": made_by });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(self.items[item_id].clone())
    }

    pub fn move_item(
        &mut self,
        item_id: &str,
        x: f64,
        y: f64,
        made_by: &str,
        modality: Option<&str>,
    ) -> Result<Value, SpaceBoardError> {
        self.move_item_with_system(item_id, x, y, Some(made_by), modality, false)
    }

    pub fn move_item_with_system(
        &mut self,
        item_id: &str,
        x: f64,
        y: f64,
        made_by: Option<&str>,
        modality: Option<&str>,
        allow_system: bool,
    ) -> Result<Value, SpaceBoardError> {
        require_finite(x, "x")?;
        require_finite(y, "y")?;
        self.assert_can_mutate(item_id, made_by, allow_system)?;
        let mut ev = json!({
            "op": "move",
            "id": item_id,
            "x": x,
            "y": y,
            "made_by": made_by,
            "at": now_iso(),
        });
        if let Some(m) = modality {
            ev["modality"] = Value::String(m.trim().to_ascii_lowercase());
        }
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(self.items[item_id].clone())
    }

    pub fn move_by(
        &mut self,
        item_id: &str,
        dx: f64,
        dy: f64,
        made_by: &str,
        modality: Option<&str>,
    ) -> Result<Value, SpaceBoardError> {
        require_finite(dx, "dx")?;
        require_finite(dy, "dy")?;
        let item = self.assert_can_mutate(item_id, Some(made_by), false)?;
        let nx = item.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0) + dx;
        let ny = item.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0) + dy;
        self.move_item(item_id, nx, ny, made_by, modality)
    }

    pub fn resize(
        &mut self,
        item_id: &str,
        width: f64,
        height: f64,
        made_by: &str,
    ) -> Result<Value, SpaceBoardError> {
        require_finite(width, "width")?;
        require_finite(height, "height")?;
        self.assert_can_mutate(item_id, Some(made_by), false)?;
        let ev = json!({
            "op": "resize",
            "id": item_id,
            "width": width.max(80.0),
            "height": height.max(60.0),
            "at": now_iso(),
            "made_by": made_by,
        });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(self.items[item_id].clone())
    }

    pub fn rotate(
        &mut self,
        item_id: &str,
        rotation_deg: f64,
        made_by: &str,
    ) -> Result<Value, SpaceBoardError> {
        require_finite(rotation_deg, "rotation_deg")?;
        self.assert_can_mutate(item_id, Some(made_by), false)?;
        let ev = json!({
            "op": "rotate",
            "id": item_id,
            "rotation_deg": rotation_deg.rem_euclid(360.0),
            "made_by": made_by,
            "at": now_iso(),
        });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(self.items[item_id].clone())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn crop(
        &mut self,
        item_id: &str,
        x: f64,
        y: f64,
        width: f64,
        height: f64,
        unit: &str,
        clear: bool,
        made_by: &str,
    ) -> Result<Value, SpaceBoardError> {
        self.assert_can_mutate(item_id, Some(made_by), false)?;
        let crop_spec = if clear {
            Value::Null
        } else {
            require_finite(x, "crop.x")?;
            require_finite(y, "crop.y")?;
            require_finite(width, "crop.width")?;
            require_finite(height, "crop.height")?;
            let unit_norm = unit.trim().to_ascii_lowercase();
            if unit_norm != "ratio" && unit_norm != "px" {
                return Err(SpaceBoardError::new(
                    SpaceBoardErrorCode::InvalidConfig,
                    "invalid_crop_unit",
                    format!("crop unit must be 'ratio' or 'px', got '{unit}'"),
                ));
            }
            let mut cx = x.max(0.0);
            let mut cy = y.max(0.0);
            let mut cw = width.max(0.0);
            let mut ch = height.max(0.0);
            if unit_norm == "ratio" {
                cx = cx.min(1.0);
                cy = cy.min(1.0);
                cw = cw.min(1.0 - cx);
                ch = ch.min(1.0 - cy);
            }
            json!({ "x": cx, "y": cy, "width": cw, "height": ch, "unit": unit_norm })
        };
        let ev = json!({
            "op": "crop",
            "id": item_id,
            "crop": crop_spec,
            "at": now_iso(),
            "made_by": made_by,
        });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(self.items[item_id].clone())
    }

    pub fn select(&mut self, item_ids: &[String], made_by: Option<&str>) -> Result<Vec<String>, SpaceBoardError> {
        let valid: Vec<String> = item_ids
            .iter()
            .filter(|id| self.items.contains_key(id.as_str()))
            .cloned()
            .collect();
        let ev = json!({
            "op": "select",
            "selected_ids": valid,
            "at": now_iso(),
            "made_by": made_by,
        });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(valid)
    }

    pub fn select_by_actor(
        &mut self,
        target_actor: &str,
        acting_actor: Option<&str>,
        layer_path: Option<&str>,
    ) -> Result<Vec<String>, SpaceBoardError> {
        let wanted = target_actor.trim();
        let ids: Vec<String> = self
            .items
            .iter()
            .filter(|(_, row)| {
                row.get("made_by").and_then(|v| v.as_str()).unwrap_or("").trim() == wanted
                    && layer_path.map_or(true, |lp| {
                        row.get("layer_path").and_then(|v| v.as_str()) == Some(lp)
                    })
            })
            .map(|(k, _)| k.clone())
            .collect();
        self.select(&ids, Some(acting_actor.unwrap_or(wanted)))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn act_on_selected(
        &mut self,
        action: &str,
        acting_actor: &str,
        dx: f64,
        dy: f64,
        width: Option<f64>,
        height: Option<f64>,
        rotation_deg: Option<f64>,
        crop: Option<&Value>,
        data: Option<&Value>,
        reaction: Option<&str>,
        modality: Option<&str>,
    ) -> Result<Value, SpaceBoardError> {
        let selected_ids: Vec<String> = self
            .items
            .iter()
            .filter(|(_, row)| row.get("selected").and_then(|v| v.as_bool()).unwrap_or(false))
            .map(|(k, _)| k.clone())
            .collect();
        let mut acted = Vec::new();
        let mut refused_locked = Vec::new();
        let act = action.trim().to_ascii_lowercase();

        for iid in &selected_ids {
            let res: Result<Value, SpaceBoardError> = match act.as_str() {
                "move_by" => self.move_by(iid, dx, dy, acting_actor, modality),
                "resize" => match (width, height) {
                    (Some(w), Some(h)) => self.resize(iid, w, h, acting_actor),
                    _ => Err(SpaceBoardError::new(
                        SpaceBoardErrorCode::InvalidConfig,
                        "missing_size",
                        "resize requires width and height",
                    )),
                },
                "rotate" => match rotation_deg {
                    Some(deg) => self.rotate(iid, deg, acting_actor),
                    None => Err(SpaceBoardError::new(
                        SpaceBoardErrorCode::InvalidConfig,
                        "missing_rotation",
                        "rotate requires rotation_deg",
                    )),
                },
                "crop" => match crop.and_then(|c| c.as_object()) {
                    Some(c) => self.crop(
                        iid,
                        c.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0),
                        c.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0),
                        c.get("width").and_then(|v| v.as_f64()).unwrap_or(1.0),
                        c.get("height").and_then(|v| v.as_f64()).unwrap_or(1.0),
                        c.get("unit").and_then(|v| v.as_str()).unwrap_or("ratio"),
                        false,
                        acting_actor,
                    ),
                    None => Err(SpaceBoardError::new(
                        SpaceBoardErrorCode::InvalidConfig,
                        "missing_crop",
                        "crop requires crop object",
                    )),
                },
                "patch_data" => match data {
                    Some(d) => self.patch_data(iid, d.clone(), acting_actor, false),
                    None => Err(SpaceBoardError::new(
                        SpaceBoardErrorCode::InvalidConfig,
                        "missing_data",
                        "patch_data requires data",
                    )),
                },
                "react" => match reaction.filter(|r| !r.is_empty()) {
                    Some(r) => {
                        self.react(iid, r, acting_actor, 1, false)?;
                        Ok(self.items[iid].clone())
                    }
                    None => Err(SpaceBoardError::new(
                        SpaceBoardErrorCode::InvalidConfig,
                        "missing_reaction",
                        "react requires reaction string",
                    )),
                },
                _ => {
                    return Err(SpaceBoardError::new(
                        SpaceBoardErrorCode::InvalidConfig,
                        "unsupported_action",
                        format!("Unsupported cross-actor action: '{action}'"),
                    ));
                }
            };
            match res {
                Ok(v) => acted.push(v),
                Err(e) if e.code == SpaceBoardErrorCode::ItemLocked => {
                    refused_locked.push(iid.clone());
                }
                Err(e) => return Err(e),
            }
        }
        Ok(json!({
            "acting_actor": acting_actor,
            "selected_count": selected_ids.len(),
            "acted_items": acted,
            "refused_locked_ids": refused_locked,
        }))
    }

    pub fn pin_to_window(
        &mut self,
        item_id: &str,
        window_id: &str,
        window_frame: &Value,
        element: Option<&Value>,
        made_by: Option<&str>,
    ) -> Result<Value, SpaceBoardError> {
        let item = self.assert_can_mutate(item_id, made_by, false)?.clone();
        let wx = window_frame.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let wy = window_frame.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let ww = window_frame.get("width").and_then(|v| v.as_f64()).unwrap_or(1.0).max(1.0);
        let wh = window_frame.get("height").and_then(|v| v.as_f64()).unwrap_or(1.0).max(1.0);
        let ix = item.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let iy = item.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let iw = item.get("width").and_then(|v| v.as_f64()).unwrap_or(200.0);
        let ih = item.get("height").and_then(|v| v.as_f64()).unwrap_or(120.0);
        let mut anchor = json!({
            "window_id": window_id,
            "region": {
                "space": "window",
                "window_id": window_id,
                "window_frame": { "x": wx, "y": wy, "width": ww, "height": wh },
                "rel_box": {
                    "rx": round_n((ix - wx) / ww, 6),
                    "ry": round_n((iy - wy) / wh, 6),
                    "rw": round_n(iw / ww, 6),
                    "rh": round_n(ih / wh, 6),
                },
                "box": { "x": ix, "y": iy, "width": iw, "height": ih },
            },
            "scroll_offset": { "dx": 0.0, "dy": 0.0 },
        });
        if let Some(el) = element.filter(|v| v.is_object()) {
            anchor["element"] = el.clone();
        }
        let actor = made_by
            .or_else(|| item.get("made_by").and_then(|v| v.as_str()))
            .unwrap_or("actor:local");
        self.patch_data(item_id, json!({ "window_anchor": anchor }), actor, false)
    }

    pub fn unpin_from_window(&mut self, item_id: &str, made_by: &str) -> Result<Value, SpaceBoardError> {
        self.assert_can_mutate(item_id, Some(made_by), false)?;
        self.patch_data(item_id, json!({ "window_anchor": Value::Null }), made_by, false)
    }

    pub fn sync_window_bounds(
        &mut self,
        window_id: &str,
        new_frame: &Value,
        scroll_dx: f64,
        scroll_dy: f64,
        made_by: &str,
    ) -> Result<Vec<Value>, SpaceBoardError> {
        let nx = new_frame.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let ny = new_frame.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let nw = new_frame.get("width").and_then(|v| v.as_f64()).unwrap_or(1.0).max(1.0);
        let nh = new_frame.get("height").and_then(|v| v.as_f64()).unwrap_or(1.0).max(1.0);
        let snapshot: Vec<(String, Value)> =
            self.items.iter().map(|(k, v)| (k.clone(), v.clone())).collect();
        let mut moved = Vec::new();
        for (iid, item) in snapshot {
            let Some(anchor) = item.get("data").and_then(|d| d.get("window_anchor")) else {
                continue;
            };
            if anchor.get("window_id").and_then(|v| v.as_str()) != Some(window_id) {
                continue;
            }
            let Some(region) = anchor.get("region") else {
                continue;
            };
            let (next_x, next_y) = if let Some(rel) = region.get("rel_box").and_then(|v| v.as_object()) {
                let rx = rel.get("rx").and_then(|v| v.as_f64()).unwrap_or(0.0);
                let ry = rel.get("ry").and_then(|v| v.as_f64()).unwrap_or(0.0);
                (round_n(nx + rx * nw - scroll_dx, 2), round_n(ny + ry * nh - scroll_dy, 2))
            } else if let Some(old) = region.get("window_frame").and_then(|v| v.as_object()) {
                let ox = old.get("x").and_then(|v| v.as_f64()).unwrap_or(nx);
                let oy = old.get("y").and_then(|v| v.as_f64()).unwrap_or(ny);
                (
                    round_n(item["x"].as_f64().unwrap_or(0.0) + (nx - ox) - scroll_dx, 2),
                    round_n(item["y"].as_f64().unwrap_or(0.0) + (ny - oy) - scroll_dy, 2),
                )
            } else {
                continue;
            };
            self.move_item_with_system(&iid, next_x, next_y, Some(made_by), None, true)?;
            let mut next_anchor = anchor.clone();
            next_anchor["region"]["window_frame"] = json!({ "x": nx, "y": ny, "width": nw, "height": nh });
            next_anchor["region"]["box"] = json!({
                "x": next_x,
                "y": next_y,
                "width": item["width"].as_f64().unwrap_or(200.0),
                "height": item["height"].as_f64().unwrap_or(120.0),
            });
            next_anchor["scroll_offset"] = json!({ "dx": scroll_dx, "dy": scroll_dy });
            let updated = self.patch_data_with_system(
                &iid,
                json!({ "window_anchor": next_anchor }),
                Some(made_by),
                false,
                true,
            )?;
            moved.push(updated);
        }
        Ok(moved)
    }

    pub fn pin_to_media_moment(
        &mut self,
        item_id: &str,
        media_ref: &str,
        time_ms: f64,
        duration_ms: f64,
        made_by: &str,
    ) -> Result<Value, SpaceBoardError> {
        require_finite(time_ms, "time_ms")?;
        require_finite(duration_ms, "duration_ms")?;
        self.assert_can_mutate(item_id, Some(made_by), false)?;
        let anchor = json!({
            "media_ref": media_ref,
            "time_ms": time_ms.max(0.0),
            "duration_ms": duration_ms.max(0.0),
        });
        let ev = json!({
            "op": "pin_media",
            "id": item_id,
            "media_anchor": anchor,
            "at": now_iso(),
            "made_by": made_by,
        });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(self.items[item_id].clone())
    }

    pub fn react(
        &mut self,
        item_id: &str,
        reaction: &str,
        made_by: &str,
        vote: i64,
        toggle: bool,
    ) -> Result<Value, SpaceBoardError> {
        if !self.items.contains_key(item_id) {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::ItemNotFound,
                "item_not_found",
                format!("Unknown board item: {item_id}"),
            ));
        }
        let react_key = reaction.trim();
        let actor = made_by.trim();
        if react_key.is_empty() || actor.is_empty() {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "invalid_reaction",
                "reaction and made_by must be non-empty",
            ));
        }
        let already = self
            .reactions
            .get(item_id)
            .and_then(|b| b.reactions.get(react_key))
            .map(|list| list.iter().any(|a| a == actor))
            .unwrap_or(false);
        let active = if toggle { !already } else { true };
        let ev = json!({
            "op": "react",
            "id": item_id,
            "reaction": react_key,
            "vote": vote,
            "active": active,
            "at": now_iso(),
            "made_by": actor,
        });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(self.list_reactions(item_id))
    }

    pub fn list_reactions(&self, item_id: &str) -> Value {
        let bucket = self.reactions.get(item_id);
        let reactions = bucket.map(|b| json!(b.reactions)).unwrap_or_else(|| json!({}));
        let votes = bucket.map(|b| json!(b.votes)).unwrap_or_else(|| json!({}));
        let score: i64 = bucket.map(|b| b.votes.values().sum()).unwrap_or(0);
        json!({
            "item_id": item_id,
            "reactions": reactions,
            "votes": votes,
            "score": score,
        })
    }

    pub fn all_reactions(&self) -> Value {
        let mut out = Map::new();
        for iid in self.reactions.keys() {
            out.insert(iid.clone(), self.list_reactions(iid));
        }
        Value::Object(out)
    }

    pub fn patch_data(
        &mut self,
        item_id: &str,
        data: Value,
        made_by: &str,
        replace: bool,
    ) -> Result<Value, SpaceBoardError> {
        self.patch_data_with_system(item_id, data, Some(made_by), replace, false)
    }

    pub fn patch_data_with_system(
        &mut self,
        item_id: &str,
        data: Value,
        made_by: Option<&str>,
        replace: bool,
        allow_system: bool,
    ) -> Result<Value, SpaceBoardError> {
        self.assert_can_mutate(item_id, made_by, allow_system)?;
        let ev = json!({
            "op": "patch_data",
            "id": item_id,
            "data": data,
            "replace": replace,
            "made_by": made_by,
            "at": now_iso(),
        });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(self.items[item_id].clone())
    }

    pub fn remove(&mut self, item_id: &str, made_by: &str) -> Result<bool, SpaceBoardError> {
        if !self.items.contains_key(item_id) {
            return Ok(false);
        }
        self.assert_can_mutate(item_id, Some(made_by), false)?;
        let ev = json!({ "op": "remove", "id": item_id, "at": now_iso(), "made_by": made_by });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(true)
    }

    pub fn link_items(
        &mut self,
        from_id: &str,
        to_id: &str,
        label: &str,
        made_by: &str,
    ) -> Result<Value, SpaceBoardError> {
        let src = from_id.trim();
        let dst = to_id.trim();
        if !self.items.contains_key(src) {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::ItemNotFound,
                "item_not_found",
                format!("Unknown source board item: {src}"),
            ));
        }
        if !self.items.contains_key(dst) {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::ItemNotFound,
                "item_not_found",
                format!("Unknown target board item: {dst}"),
            ));
        }
        self.id_counter += 1;
        let lid = new_id("link", self.id_counter);
        let now = now_iso();
        let link = json!({
            "id": lid,
            "from_id": src,
            "to_id": dst,
            "label": label,
            "made_by": made_by,
            "created_at": now,
        });
        let ev = json!({ "op": "link_items", "id": lid, "at": now, "made_by": made_by, "link": link });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(link)
    }

    pub fn unlink_items(&mut self, link_id: &str, made_by: Option<&str>) -> Result<bool, SpaceBoardError> {
        let lid = link_id.trim();
        if !self.links.contains_key(lid) {
            return Ok(false);
        }
        let ev = json!({ "op": "unlink_items", "link_id": lid, "at": now_iso(), "made_by": made_by });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(true)
    }

    pub fn list_links(&self, item_id: Option<&str>) -> Vec<Value> {
        let mut rows: Vec<Value> = self
            .links
            .values()
            .filter(|r| {
                item_id.map_or(true, |iid| {
                    r.get("from_id").and_then(|v| v.as_str()) == Some(iid)
                        || r.get("to_id").and_then(|v| v.as_str()) == Some(iid)
                })
            })
            .cloned()
            .collect();
        rows.sort_by(|a, b| {
            let ca = a.get("created_at").and_then(|v| v.as_str()).unwrap_or("");
            let cb = b.get("created_at").and_then(|v| v.as_str()).unwrap_or("");
            ca.cmp(cb).then_with(|| {
                let ia = a.get("id").and_then(|v| v.as_str()).unwrap_or("");
                let ib = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
                ia.cmp(ib)
            })
        });
        rows
    }

    pub fn add_comment(
        &mut self,
        item_id: &str,
        text: &str,
        made_by: &str,
        parent_comment_id: Option<&str>,
    ) -> Result<Value, SpaceBoardError> {
        if !self.items.contains_key(item_id) {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::ItemNotFound,
                "item_not_found",
                format!("Unknown board item: {item_id}"),
            ));
        }
        let body = text.trim();
        if body.is_empty() {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "empty_comment",
                "Comment text must be non-empty",
            ));
        }
        self.id_counter += 1;
        let cid = new_id("comment", self.id_counter);
        let now = now_iso();
        let comment = json!({
            "id": cid,
            "item_id": item_id,
            "text": body,
            "made_by": made_by,
            "parent_comment_id": parent_comment_id,
            "created_at": now,
        });
        let ev = json!({
            "op": "add_comment",
            "id": cid,
            "item_id": item_id,
            "at": now,
            "made_by": made_by,
            "comment": comment,
        });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(comment)
    }

    pub fn list_comments(&self, item_id: &str) -> Vec<Value> {
        self.comments.get(item_id).cloned().unwrap_or_default()
    }

    pub fn all_comments(&self) -> BTreeMap<String, Vec<Value>> {
        self.comments.clone()
    }

    pub fn expire_job(&mut self, job_id: &str, made_by: &str) -> Result<Vec<String>, SpaceBoardError> {
        let jid = job_id.trim();
        if jid.is_empty() {
            return Ok(Vec::new());
        }
        let removed_ids: Vec<String> = self
            .items
            .iter()
            .filter(|(_, r)| {
                r.get("job_id").and_then(|v| v.as_str()) == Some(jid)
                    && r.get("ttl_mode").and_then(|v| v.as_str()) == Some("job")
            })
            .map(|(k, _)| k.clone())
            .collect();
        if removed_ids.is_empty() {
            return Ok(Vec::new());
        }
        let ev = json!({
            "op": "expire_job",
            "job_id": jid,
            "removed_ids": removed_ids,
            "at": now_iso(),
            "made_by": made_by,
        });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(removed_ids)
    }

    pub fn create_slide_from_layer(
        &mut self,
        layer_path: &str,
        title: Option<&str>,
        target_layer_path: &str,
        made_by: &str,
        marks: Option<&[Value]>,
        padding: f64,
    ) -> Result<Value, SpaceBoardError> {
        let layer_items = self.list(Some(layer_path), None);
        let layer_marks: Vec<Value> = marks
            .unwrap_or(&[])
            .iter()
            .filter(|m| {
                m.get("layer_path").and_then(|v| v.as_str()) == Some(layer_path)
                    || m.get("layerPath").and_then(|v| v.as_str()) == Some(layer_path)
            })
            .cloned()
            .collect();
        let item_ids: BTreeSet<&str> = layer_items
            .iter()
            .filter_map(|r| r.get("id").and_then(|v| v.as_str()))
            .collect();
        let layer_links: Vec<Value> = self
            .list_links(None)
            .into_iter()
            .filter(|lk| {
                lk.get("from_id").and_then(|v| v.as_str()).map_or(false, |id| item_ids.contains(id))
                    && lk.get("to_id").and_then(|v| v.as_str()).map_or(false, |id| item_ids.contains(id))
            })
            .collect();

        let mut xs = Vec::new();
        let mut ys = Vec::new();
        for row in &layer_items {
            let x = row["x"].as_f64().unwrap_or(0.0);
            let y = row["y"].as_f64().unwrap_or(0.0);
            let w = row["width"].as_f64().unwrap_or(200.0);
            let h = row["height"].as_f64().unwrap_or(120.0);
            xs.push(x);
            xs.push(x + w);
            ys.push(y);
            ys.push(y + h);
        }
        for mk in &layer_marks {
            if let Some(pts) = mk.get("points").and_then(|v| v.as_array()) {
                for pt in pts {
                    if let Some(vals) = pt.get("values").and_then(|v| v.as_array()) {
                        if vals.len() >= 2 {
                            if let (Some(x), Some(y)) = (vals[0].as_f64(), vals[1].as_f64()) {
                                xs.push(x);
                                ys.push(y);
                            }
                        }
                    }
                }
            }
        }
        let (min_x, min_y, bounds_w, bounds_h) = if !xs.is_empty() && !ys.is_empty() {
            let mx = xs.iter().copied().fold(f64::INFINITY, f64::min);
            let xx = xs.iter().copied().fold(f64::NEG_INFINITY, f64::max);
            let my = ys.iter().copied().fold(f64::INFINITY, f64::min);
            let xy = ys.iter().copied().fold(f64::NEG_INFINITY, f64::max);
            (
                mx - padding,
                my - padding,
                ((xx - mx) + 2.0 * padding).max(320.0),
                ((xy - my) + 2.0 * padding).max(200.0),
            )
        } else {
            (80.0, 80.0, 960.0, 540.0)
        };
        let slide_title = title
            .map(String::from)
            .unwrap_or_else(|| format!("Slide · {layer_path}"));
        let ids_vec: Vec<String> = layer_items
            .iter()
            .filter_map(|r| r.get("id").and_then(|v| v.as_str()).map(String::from))
            .collect();
        self.put(PutItemRequest {
            kind: "slide-frame".into(),
            x: round_n(min_x, 2),
            y: round_n(min_y, 2),
            width: Some(round_n(bounds_w.min(960.0), 2)),
            height: Some(round_n(bounds_h.min(540.0), 2)),
            title: Some(slide_title),
            layer_path: target_layer_path.into(),
            made_by: made_by.into(),
            reason: Some(format!("Captured layer {layer_path} into a slide frame")),
            data: json!({
                "source_layer_path": layer_path,
                "bounds": {
                    "x": round_n(min_x, 2),
                    "y": round_n(min_y, 2),
                    "width": round_n(bounds_w, 2),
                    "height": round_n(bounds_h, 2),
                },
                "item_count": layer_items.len(),
                "mark_count": layer_marks.len(),
                "link_count": layer_links.len(),
                "item_ids": ids_vec,
                "items_snapshot": layer_items,
                "marks_snapshot": layer_marks,
                "links_snapshot": layer_links,
                "captured_at": now_iso(),
            }),
            ..Default::default()
        })
    }

    pub fn search(&self, query: &str, mode: &str, layer_path: Option<&str>) -> Vec<Value> {
        let q = query.trim().to_ascii_lowercase();
        if q.is_empty() {
            return Vec::new();
        }
        let m = mode.trim().to_ascii_lowercase();
        let mut hits: Vec<(i64, String, String, Value)> = Vec::new();

        for item in self.list(layer_path, None) {
            let iid = item.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let lp = item.get("layer_path").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let data = item.get("data");
            let mut matched_modalities: Vec<String> = Vec::new();
            let mut matched_fields: Vec<String> = Vec::new();
            let mut score: i64 = 0;

            let check = |val: Option<&Value>, fname: &str, modality: &str, pts: i64, mods: &mut Vec<String>, flds: &mut Vec<String>, sc: &mut i64| {
                let s = match val {
                    Some(Value::String(st)) => st.clone(),
                    Some(Value::Array(arr)) => arr
                        .iter()
                        .filter_map(|x| x.as_str())
                        .collect::<Vec<_>>()
                        .join(" "),
                    Some(other) if !other.is_null() => other.to_string(),
                    _ => return,
                };
                if !s.is_empty() && s.to_ascii_lowercase().contains(&q) {
                    if !mods.iter().any(|x| x == modality) {
                        mods.push(modality.to_string());
                    }
                    flds.push(fname.to_string());
                    *sc += pts;
                }
            };

            if m == "all" || m == "words" {
                check(item.get("title"), "title", "words", 3, &mut matched_modalities, &mut matched_fields, &mut score);
                check(item.get("reason"), "reason", "words", 2, &mut matched_modalities, &mut matched_fields, &mut score);
                check(item.get("made_by"), "made_by", "words", 2, &mut matched_modalities, &mut matched_fields, &mut score);
                check(item.get("layer_path"), "layer_path", "words", 2, &mut matched_modalities, &mut matched_fields, &mut score);
                for k in ["text", "body", "content", "ocr", "code", "markdown", "summary"] {
                    check(data.and_then(|d| d.get(k)), &format!("data.{k}"), "words", 2, &mut matched_modalities, &mut matched_fields, &mut score);
                }
                if let Some(cmts) = self.comments.get(&iid) {
                    if cmts.iter().any(|c| {
                        c.get("text")
                            .and_then(|v| v.as_str())
                            .map_or(false, |t| t.to_ascii_lowercase().contains(&q))
                    }) {
                        if !matched_modalities.iter().any(|x| x == "words") {
                            matched_modalities.push("words".into());
                        }
                        matched_fields.push("comments".into());
                        score += 1;
                    }
                }
            }
            if m == "all" || m == "look" {
                check(item.get("kind"), "kind", "look", 2, &mut matched_modalities, &mut matched_fields, &mut score);
                check(item.get("renderer"), "renderer", "look", 2, &mut matched_modalities, &mut matched_fields, &mut score);
                for k in ["color", "palette", "theme", "look_ref", "visual_description", "tags"] {
                    check(data.and_then(|d| d.get(k)), &format!("data.{k}"), "look", 2, &mut matched_modalities, &mut matched_fields, &mut score);
                }
            }
            if m == "all" || m == "sound" {
                for k in ["transcript", "utterance", "caption", "audio_cue", "voice", "speaker"] {
                    check(data.and_then(|d| d.get(k)), &format!("data.{k}"), "sound", 2, &mut matched_modalities, &mut matched_fields, &mut score);
                }
                check(
                    item.get("media_anchor").and_then(|ma| ma.get("media_ref")),
                    "media_anchor.media_ref",
                    "sound",
                    2,
                    &mut matched_modalities,
                    &mut matched_fields,
                    &mut score,
                );
            }
            if !matched_modalities.is_empty() {
                hits.push((
                    score,
                    lp.clone(),
                    iid.clone(),
                    json!({
                        "entity_type": "item",
                        "id": iid,
                        "layer_path": lp,
                        "made_by": item.get("made_by"),
                        "score": score,
                        "matched_modalities": matched_modalities,
                        "matched_fields": matched_fields,
                        "item": item,
                    }),
                ));
            }
        }
        hits.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)).then_with(|| a.2.cmp(&b.2)));
        hits.into_iter().map(|t| t.3).collect()
    }

    /// Append-only actor-scoped undo (port of `board_store.py#undo_by_actor`).
    pub fn undo_by_actor(
        &mut self,
        made_by: &str,
        count: usize,
        actor: Option<&str>,
    ) -> Result<Vec<Value>, SpaceBoardError> {
        let target_actor = made_by.trim();
        if target_actor.is_empty() || count == 0 {
            return Ok(Vec::new());
        }
        let requested_by = actor.unwrap_or(target_actor).to_string();

        // Replay historical states before each event
        let mut sim_items: BTreeMap<String, Value> = BTreeMap::new();
        let mut pre_states: Vec<Option<Value>> = Vec::with_capacity(self.events.len());
        for ev in &self.events {
            let iid = ev.get("id").and_then(|v| v.as_str()).unwrap_or("");
            pre_states.push(if iid.is_empty() { None } else { sim_items.get(iid).cloned() });
            match ev.get("op").and_then(|v| v.as_str()).unwrap_or("") {
                "put" => {
                    if let Some(item) = ev.get("item") {
                        if let Some(id) = item.get("id").and_then(|v| v.as_str()) {
                            sim_items.insert(id.to_string(), item.clone());
                        }
                    }
                }
                "move" => {
                    if let Some(it) = sim_items.get_mut(iid) {
                        it["x"] = ev["x"].clone();
                        it["y"] = ev["y"].clone();
                    }
                }
                "resize" => {
                    if let Some(it) = sim_items.get_mut(iid) {
                        it["width"] = ev["width"].clone();
                        it["height"] = ev["height"].clone();
                    }
                }
                "rotate" => {
                    if let Some(it) = sim_items.get_mut(iid) {
                        it["rotation_deg"] = ev["rotation_deg"].clone();
                    }
                }
                "crop" => {
                    if let Some(it) = sim_items.get_mut(iid) {
                        it["crop"] = ev.get("crop").cloned().unwrap_or(Value::Null);
                    }
                }
                "patch_data" => {
                    if let Some(it) = sim_items.get_mut(iid) {
                        let rep = ev.get("replace").and_then(|v| v.as_bool()).unwrap_or(false);
                        if rep {
                            it["data"] = ev.get("data").cloned().unwrap_or(Value::Null);
                        } else if let (Some(ex), Some(inc)) = (
                            it.get_mut("data").and_then(|v| v.as_object_mut()),
                            ev.get("data").and_then(|v| v.as_object()),
                        ) {
                            for (k, v) in inc {
                                ex.insert(k.clone(), v.clone());
                            }
                        } else {
                            it["data"] = ev.get("data").cloned().unwrap_or(Value::Null);
                        }
                    }
                }
                "remove" => {
                    sim_items.remove(iid);
                }
                _ => {}
            }
        }

        let redone_undo_indices: BTreeSet<usize> = self
            .events
            .iter()
            .filter(|ev| ev.get("is_redo").and_then(|v| v.as_bool()).unwrap_or(false))
            .filter_map(|ev| ev.get("redo_of_undo_index").and_then(|v| v.as_u64()).map(|n| n as usize))
            .collect();
        let mut active_undone: BTreeSet<usize> = self
            .events
            .iter()
            .enumerate()
            .filter(|(eidx, ev)| {
                ev.get("is_undo").and_then(|v| v.as_bool()).unwrap_or(false)
                    && !redone_undo_indices.contains(eidx)
            })
            .filter_map(|(_, ev)| ev.get("undo_of_event_index").and_then(|v| v.as_u64()).map(|n| n as usize))
            .collect();

        let reversible = ["put", "move", "resize", "rotate", "crop", "patch_data", "remove"];
        let mut emitted = Vec::new();
        let events_snapshot = self.events.clone();

        for idx in (0..events_snapshot.len()).rev() {
            if emitted.len() >= count {
                break;
            }
            if active_undone.contains(&idx) {
                continue;
            }
            let ev = &events_snapshot[idx];
            if ev.get("is_undo").and_then(|v| v.as_bool()).unwrap_or(false)
                || ev.get("is_redo").and_then(|v| v.as_bool()).unwrap_or(false)
            {
                continue;
            }
            let op = ev.get("op").and_then(|v| v.as_str()).unwrap_or("");
            if !reversible.contains(&op) {
                continue;
            }
            let ev_actor = ev
                .get("made_by")
                .or_else(|| ev.get("item").and_then(|it| it.get("made_by")))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            if ev_actor != target_actor {
                continue;
            }
            let iid = ev
                .get("id")
                .or_else(|| ev.get("item").and_then(|it| it.get("id")))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if iid.is_empty() {
                continue;
            }
            let prior = pre_states[idx].clone();
            let now = now_iso();
            let inv: Option<Value> = match op {
                "put" => match prior {
                    None if self.items.contains_key(iid) => Some(json!({
                        "op": "remove", "id": iid, "at": now, "made_by": requested_by,
                        "undo_target_actor": target_actor, "undo_of_event_index": idx, "is_undo": true,
                    })),
                    Some(prev) => Some(json!({
                        "op": "put", "id": iid, "at": now, "made_by": requested_by, "item": prev,
                        "undo_target_actor": target_actor, "undo_of_event_index": idx, "is_undo": true,
                    })),
                    None => None,
                },
                "remove" => prior.map(|prev| {
                    json!({
                        "op": "put", "id": iid, "at": now, "made_by": requested_by, "item": prev,
                        "undo_target_actor": target_actor, "undo_of_event_index": idx, "is_undo": true,
                    })
                }),
                "move" if self.items.contains_key(iid) => prior.map(|prev| {
                    json!({
                        "op": "move", "id": iid, "x": prev["x"], "y": prev["y"], "at": now, "made_by": requested_by,
                        "undo_target_actor": target_actor, "undo_of_event_index": idx, "is_undo": true,
                    })
                }),
                "resize" if self.items.contains_key(iid) => prior.map(|prev| {
                    json!({
                        "op": "resize", "id": iid, "width": prev["width"], "height": prev["height"], "at": now, "made_by": requested_by,
                        "undo_target_actor": target_actor, "undo_of_event_index": idx, "is_undo": true,
                    })
                }),
                "rotate" if self.items.contains_key(iid) => prior.map(|prev| {
                    json!({
                        "op": "rotate", "id": iid, "rotation_deg": prev.get("rotation_deg").and_then(|v| v.as_f64()).unwrap_or(0.0),
                        "at": now, "made_by": requested_by,
                        "undo_target_actor": target_actor, "undo_of_event_index": idx, "is_undo": true,
                    })
                }),
                "crop" if self.items.contains_key(iid) => prior.map(|prev| {
                    json!({
                        "op": "crop", "id": iid, "crop": prev.get("crop").cloned().unwrap_or(Value::Null),
                        "at": now, "made_by": requested_by,
                        "undo_target_actor": target_actor, "undo_of_event_index": idx, "is_undo": true,
                    })
                }),
                "patch_data" if self.items.contains_key(iid) => prior.map(|prev| {
                    json!({
                        "op": "patch_data", "id": iid, "data": prev.get("data").cloned().unwrap_or(Value::Null), "replace": true,
                        "at": now, "made_by": requested_by,
                        "undo_target_actor": target_actor, "undo_of_event_index": idx, "is_undo": true,
                    })
                }),
                _ => None,
            };
            if let Some(inv_ev) = inv {
                self.apply_event(&inv_ev);
                self.append_event(inv_ev.clone())?;
                active_undone.insert(idx);
                emitted.push(inv_ev);
            }
        }
        Ok(emitted)
    }

    /// Append-only actor-scoped redo (port of `board_store.py#redo_by_actor`).
    pub fn redo_by_actor(
        &mut self,
        made_by: &str,
        count: usize,
        actor: Option<&str>,
    ) -> Result<Vec<Value>, SpaceBoardError> {
        let target_actor = made_by.trim();
        if target_actor.is_empty() || count == 0 {
            return Ok(Vec::new());
        }
        let requested_by = actor.unwrap_or(target_actor).to_string();
        let reversible = ["put", "move", "resize", "rotate", "crop", "patch_data", "remove"];
        let mut redone_undo_indices: BTreeSet<usize> = self
            .events
            .iter()
            .filter(|ev| ev.get("is_redo").and_then(|v| v.as_bool()).unwrap_or(false))
            .filter_map(|ev| ev.get("redo_of_undo_index").and_then(|v| v.as_u64()).map(|n| n as usize))
            .collect();

        let mut last_forward_idx: isize = -1;
        for (idx, ev) in self.events.iter().enumerate() {
            if ev.get("is_undo").and_then(|v| v.as_bool()).unwrap_or(false)
                || ev.get("is_redo").and_then(|v| v.as_bool()).unwrap_or(false)
            {
                continue;
            }
            let op = ev.get("op").and_then(|v| v.as_str()).unwrap_or("");
            if !reversible.contains(&op) {
                continue;
            }
            let ev_actor = ev
                .get("made_by")
                .or_else(|| ev.get("item").and_then(|it| it.get("made_by")))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            if ev_actor == target_actor {
                last_forward_idx = idx as isize;
            }
        }

        let snapshot = self.events.clone();
        let mut emitted = Vec::new();
        let start_after = (last_forward_idx + 1) as usize;
        for uidx in (start_after..snapshot.len()).rev() {
            if emitted.len() >= count {
                break;
            }
            if redone_undo_indices.contains(&uidx) {
                continue;
            }
            let uev = &snapshot[uidx];
            if !uev.get("is_undo").and_then(|v| v.as_bool()).unwrap_or(false) {
                continue;
            }
            let u_actor = uev
                .get("undo_target_actor")
                .or_else(|| uev.get("made_by"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            if u_actor != target_actor {
                continue;
            }
            let Some(orig_idx) = uev.get("undo_of_event_index").and_then(|v| v.as_u64()).map(|n| n as usize) else {
                continue;
            };
            if orig_idx >= snapshot.len() {
                continue;
            }
            let orig = &snapshot[orig_idx];
            let op = orig.get("op").and_then(|v| v.as_str()).unwrap_or("");
            let iid = orig
                .get("id")
                .or_else(|| orig.get("item").and_then(|it| it.get("id")))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if iid.is_empty() {
                continue;
            }
            let now = now_iso();
            let mut fwd: Option<Value> = match op {
                "put" if orig.get("item").map_or(false, |v| v.is_object()) => Some(json!({
                    "op": "put", "id": iid, "at": now, "made_by": requested_by, "item": orig["item"],
                })),
                "remove" => Some(json!({ "op": "remove", "id": iid, "at": now, "made_by": requested_by })),
                "move" if self.items.contains_key(iid) => Some(json!({
                    "op": "move", "id": iid, "x": orig["x"], "y": orig["y"], "at": now, "made_by": requested_by,
                })),
                "resize" if self.items.contains_key(iid) => Some(json!({
                    "op": "resize", "id": iid, "width": orig["width"], "height": orig["height"], "at": now, "made_by": requested_by,
                })),
                "rotate" if self.items.contains_key(iid) => Some(json!({
                    "op": "rotate", "id": iid, "rotation_deg": orig["rotation_deg"], "at": now, "made_by": requested_by,
                })),
                "crop" if self.items.contains_key(iid) => Some(json!({
                    "op": "crop", "id": iid, "crop": orig.get("crop").cloned().unwrap_or(Value::Null), "at": now, "made_by": requested_by,
                })),
                "patch_data" if self.items.contains_key(iid) => Some(json!({
                    "op": "patch_data", "id": iid, "data": orig.get("data").cloned().unwrap_or(Value::Null), "at": now, "made_by": requested_by,
                })),
                _ => None,
            };
            if let Some(ref mut f) = fwd {
                f["is_redo"] = Value::Bool(true);
                f["redo_target_actor"] = Value::String(target_actor.to_string());
                f["redo_of_undo_index"] = Value::from(uidx);
                f["redo_of_event_index"] = Value::from(orig_idx);
                self.apply_event(f);
                self.append_event(f.clone())?;
                redone_undo_indices.insert(uidx);
                emitted.push(f.clone());
            }
        }
        Ok(emitted)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn promote_to_task(
        &mut self,
        item_id: &str,
        made_by: &str,
        title: Option<&str>,
        status: &str,
        assignee: Option<&str>,
        priority: Option<&str>,
        due_at: Option<&str>,
        checklist: Option<Vec<Value>>,
    ) -> Result<Value, SpaceBoardError> {
        let source = self.items.get(item_id).cloned().ok_or_else(|| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::ItemNotFound,
                "item_not_found",
                format!("board item not found: {item_id}"),
            )
        })?;
        let sdata = source.get("data");
        let fallback_title = format!(
            "Follow up: {}",
            source.get("kind").and_then(|v| v.as_str()).unwrap_or("item")
        );
        let task_title: String = title
            .or_else(|| source.get("title").and_then(|v| v.as_str()))
            .or_else(|| sdata.and_then(|d| d.get("text")).and_then(|v| v.as_str()))
            .unwrap_or(&fallback_title)
            .chars()
            .take(140)
            .collect();
        let summary = sdata
            .and_then(|d| {
                d.get("text")
                    .or_else(|| d.get("content"))
                    .or_else(|| d.get("summary"))
                    .or_else(|| d.get("url"))
            })
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let items_check = checklist.filter(|c| !c.is_empty()).unwrap_or_else(|| {
            vec![json!({ "id": "step-1", "label": format!("Review {task_title}"), "done": false })]
        });
        let sx = source.get("x").and_then(|v| v.as_f64()).unwrap_or(120.0);
        let sw = source.get("width").and_then(|v| v.as_f64()).unwrap_or(320.0);
        let sy = source.get("y").and_then(|v| v.as_f64()).unwrap_or(120.0);
        let lp = source
            .get("layer_path")
            .and_then(|v| v.as_str())
            .unwrap_or("/workspace/default");
        let task_item = self.put(PutItemRequest {
            kind: "calendar-task".into(),
            title: Some(task_title.clone()),
            x: sx + sw + 28.0,
            y: sy,
            layer_path: lp.into(),
            made_by: made_by.into(),
            reason: Some(format!(
                "Promoted from {} item {item_id}",
                source.get("kind").and_then(|v| v.as_str()).unwrap_or("item")
            )),
            data: json!({
                "title": task_title,
                "status": if status.is_empty() { "To do" } else { status },
                "assignee": assignee.unwrap_or(made_by),
                "priority": priority.unwrap_or("normal"),
                "dueAt": due_at,
                "summary": summary,
                "checklist": items_check,
                "source_item_id": item_id,
                "source_kind": source.get("kind"),
                "source_made_by": source.get("made_by"),
            }),
            ..Default::default()
        })?;
        let tid = task_item["id"].as_str().unwrap_or("").to_string();
        let link = self.link_items(item_id, &tid, "promoted-to-task", made_by)?;
        let locked = source.get("locked").and_then(|v| v.as_bool()).unwrap_or(false);
        let locked_by = source.get("locked_by").and_then(|v| v.as_str()).unwrap_or("");
        if !locked || locked_by == made_by {
            let _ = self.patch_data(item_id, json!({ "promoted_task_id": tid }), made_by, false);
        }
        Ok(json!({
            "ok": true,
            "source_item_id": item_id,
            "task_item": task_item,
            "link": link,
        }))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn character_action(
        &mut self,
        item_id: &str,
        action: &str,
        made_by: &str,
        target_x: Option<f64>,
        target_y: Option<f64>,
        target_item_id: Option<&str>,
        expression: Option<&str>,
        speech: Option<&str>,
    ) -> Result<Value, SpaceBoardError> {
        let cur = self.assert_can_mutate(item_id, Some(made_by), false)?.clone();
        let act = action.trim().to_ascii_lowercase();
        if act != "walk" && act != "point" && act != "react" && act != "idle" {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "unsupported_character_action",
                format!("unsupported character action: {act}"),
            ));
        }
        let mut tx = target_x;
        let mut ty = target_y;
        if let Some(tid) = target_item_id {
            if let Some(tgt) = self.items.get(tid) {
                tx = Some(tgt["x"].as_f64().unwrap_or(0.0) + tgt["width"].as_f64().unwrap_or(200.0) * 0.5);
                ty = Some(tgt["y"].as_f64().unwrap_or(0.0) + tgt["height"].as_f64().unwrap_or(120.0) * 0.5);
            }
        }
        let mut patch = Map::new();
        patch.insert("state".into(), Value::String(act.clone()));
        patch.insert("last_action_at".into(), Value::String(now_iso()));
        patch.insert("last_action_by".into(), Value::String(made_by.to_string()));
        if act == "walk" {
            if let (Some(x), Some(y)) = (tx, ty) {
                let dx = x - cur["x"].as_f64().unwrap_or(0.0);
                patch.insert("facing".into(), Value::String(if dx < 0.0 { "left" } else { "right" }.into()));
                patch.insert("walkTarget".into(), json!({ "x": x, "y": y }));
                self.move_item(item_id, x, y, made_by, Some("character-walk"))?;
            }
        } else if act == "point" {
            let cx = cur["x"].as_f64().unwrap_or(0.0) + cur["width"].as_f64().unwrap_or(220.0) * 0.5;
            let cy = cur["y"].as_f64().unwrap_or(0.0) + cur["height"].as_f64().unwrap_or(220.0) * 0.5;
            if let (Some(x), Some(y)) = (tx, ty) {
                let angle_deg = round_n((y - cy).atan2(x - cx).to_degrees(), 2);
                patch.insert(
                    "pointTarget".into(),
                    json!({ "x": x, "y": y, "itemId": target_item_id, "angleDeg": angle_deg }),
                );
                patch.insert("facing".into(), Value::String(if x - cx < 0.0 { "left" } else { "right" }.into()));
            }
        }
        if let Some(expr) = expression {
            patch.insert("expression".into(), Value::String(expr.to_string()));
        } else if act == "react"
            && cur.get("data").and_then(|d| d.get("expression")).is_none()
        {
            patch.insert("expression".into(), Value::String("excited".into()));
        }
        if let Some(sp) = speech {
            patch.insert("speech".into(), Value::String(sp.to_string()));
        }
        self.patch_data(item_id, Value::Object(patch), made_by, false)
    }

    pub fn create_layer_share_link(
        &mut self,
        layer_path: &str,
        made_by: &str,
        permissions: &str,
        expires_at: Option<&str>,
        label: Option<&str>,
    ) -> Result<Value, SpaceBoardError> {
        let lp_raw = layer_path.trim();
        let lp = if lp_raw.is_empty() {
            "/workspace/default".to_string()
        } else if lp_raw.starts_with('/') {
            lp_raw.to_string()
        } else {
            format!("/{lp_raw}")
        };
        self.id_counter += 1;
        let token = format!("sh_{}", &new_id("sh", self.id_counter).replace("sh:", ""));
        let now = now_iso();
        let rec = json!({
            "token": token,
            "layer_path": lp,
            "made_by": made_by,
            "permissions": permissions.trim().to_ascii_lowercase(),
            "label": label.map(String::from).unwrap_or_else(|| format!("Shared {lp}")),
            "created_at": now,
            "expires_at": expires_at,
            "revoked": false,
        });
        let ev = json!({ "op": "create_share_link", "share_link": rec, "at": now, "made_by": made_by });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(rec)
    }

    pub fn resolve_layer_share_link(&self, token: &str, now_override: Option<&str>) -> Option<Value> {
        let rec = self.share_links.get(token.trim())?;
        if rec.get("revoked").and_then(|v| v.as_bool()).unwrap_or(false) {
            return None;
        }
        if let Some(exp) = rec.get("expires_at").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            let check = now_override.map(String::from).unwrap_or_else(now_iso);
            if check.as_str() > exp {
                return None;
            }
        }
        Some(rec.clone())
    }

    pub fn revoke_layer_share_link(&mut self, token: &str, made_by: &str) -> Result<bool, SpaceBoardError> {
        let tok = token.trim();
        let Some(rec) = self.share_links.get(tok) else {
            return Ok(false);
        };
        let maker = rec.get("made_by").and_then(|v| v.as_str()).unwrap_or("");
        if !maker.is_empty() && made_by != maker && made_by != "actor:system" {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::ItemLocked,
                "share_link_revoke_refused",
                format!("share link {tok} can only be revoked by its maker ({maker})"),
            ));
        }
        let ev = json!({ "op": "revoke_share_link", "token": tok, "at": now_iso(), "made_by": made_by });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(true)
    }

    pub fn list_layer_share_links(&self, layer_path: Option<&str>) -> Vec<Value> {
        self.share_links
            .values()
            .filter(|r| {
                layer_path.map_or(true, |lp| {
                    r.get("layer_path").and_then(|v| v.as_str()) == Some(lp)
                })
            })
            .cloned()
            .collect()
    }

    pub fn pin_reason(
        &mut self,
        item_id: &str,
        reason: &str,
        made_by: &str,
        action_id: Option<&str>,
        evidence: &[String],
    ) -> Result<Value, SpaceBoardError> {
        if !self.items.contains_key(item_id) {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::ItemNotFound,
                "item_not_found",
                format!("board item not found: {item_id}"),
            ));
        }
        let text = reason.trim();
        if text.is_empty() {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "empty_reason",
                "reason text is required",
            ));
        }
        self.id_counter += 1;
        let now = now_iso();
        let rec = json!({
            "id": new_id("reason", self.id_counter),
            "item_id": item_id,
            "action_id": action_id,
            "reason": text,
            "evidence": evidence.iter().filter(|e| !e.trim().is_empty()).cloned().collect::<Vec<_>>(),
            "made_by": made_by,
            "created_at": now,
        });
        let ev = json!({ "op": "pin_reason", "id": item_id, "at": now, "made_by": made_by, "reason_record": rec });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(rec)
    }

    pub fn list_reasons(&self, item_id: &str) -> Vec<Value> {
        self.reasons.get(item_id).cloned().unwrap_or_default()
    }

    pub fn all_reasons(&self) -> BTreeMap<String, Vec<Value>> {
        self.reasons
            .iter()
            .filter(|(_, v)| !v.is_empty())
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect()
    }

    pub fn record_seen(
        &mut self,
        item_id: &str,
        actor_id: &str,
        surface: &str,
        at: Option<&str>,
    ) -> Result<Vec<Value>, SpaceBoardError> {
        if !self.items.contains_key(item_id) {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::ItemNotFound,
                "item_not_found",
                format!("board item not found: {item_id}"),
            ));
        }
        let who = actor_id.trim();
        if who.is_empty() {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "missing_actor_id",
                "actor_id is required",
            ));
        }
        let ts = at.map(String::from).unwrap_or_else(now_iso);
        let ev = json!({
            "op": "record_seen",
            "item_id": item_id,
            "actor_id": who,
            "surface": if surface.is_empty() { "layer" } else { surface },
            "at": ts,
            "made_by": who,
        });
        self.apply_event(&ev);
        self.append_event(ev)?;
        Ok(self.list_seen(item_id))
    }

    pub fn list_seen(&self, item_id: &str) -> Vec<Value> {
        self.seen
            .get(item_id)
            .map(|m| m.values().cloned().collect())
            .unwrap_or_default()
    }

    pub fn list_created_on_date(&self, date_iso: Option<&str>, layer_path: Option<&str>) -> Vec<Value> {
        let fallback = now_iso();
        let day: String = date_iso.unwrap_or(&fallback).trim().chars().take(10).collect();
        self.list(layer_path, None)
            .into_iter()
            .filter(|item| {
                item.get("created_at")
                    .and_then(|v| v.as_str())
                    .map(|c| c.chars().take(10).collect::<String>() == day)
                    .unwrap_or(false)
            })
            .collect()
    }

    pub fn get(&self, item_id: &str) -> Option<Value> {
        self.items.get(item_id).cloned()
    }

    pub fn list(&self, layer_path: Option<&str>, kind: Option<&str>) -> Vec<Value> {
        self.list_filtered(layer_path, kind, None, None, false)
    }

    pub fn list_filtered(
        &self,
        layer_path: Option<&str>,
        kind: Option<&str>,
        media_ref: Option<&str>,
        media_time_ms: Option<f64>,
        only_media_pinned: bool,
    ) -> Vec<Value> {
        let mut rows: Vec<Value> = self
            .items
            .values()
            .filter(|r| {
                if let Some(lp) = layer_path {
                    if r.get("layer_path").and_then(|v| v.as_str()) != Some(lp) {
                        return false;
                    }
                }
                if let Some(k) = kind {
                    if r.get("kind").and_then(|v| v.as_str()) != Some(k) {
                        return false;
                    }
                }
                if let Some(mref) = media_ref {
                    if let Some(ma) = r.get("media_anchor").and_then(|v| v.as_object()) {
                        let ref_val = ma.get("media_ref").and_then(|v| v.as_str()).unwrap_or("");
                        if ref_val != mref {
                            if only_media_pinned {
                                return false;
                            }
                        } else if let Some(t) = media_time_ms {
                            let start = ma.get("time_ms").and_then(|v| v.as_f64()).unwrap_or(0.0);
                            let dur = ma.get("duration_ms").and_then(|v| v.as_f64()).unwrap_or(3000.0).max(0.0);
                            if t < start || t > start + dur {
                                return false;
                            }
                        }
                    } else if only_media_pinned {
                        return false;
                    }
                }
                true
            })
            .cloned()
            .collect();
        rows.sort_by(|a, b| {
            let za = a.get("z_index").and_then(|v| v.as_u64()).unwrap_or(0);
            let zb = b.get("z_index").and_then(|v| v.as_u64()).unwrap_or(0);
            za.cmp(&zb).then_with(|| {
                let ia = a.get("id").and_then(|v| v.as_str()).unwrap_or("");
                let ib = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
                ia.cmp(ib)
            })
        });
        rows
    }

    pub fn events(&self) -> &[Value] {
        &self.events
    }

    #[allow(clippy::too_many_arguments)]
    pub fn auto_arrange(
        &mut self,
        layout: &str,
        layer_path: Option<&str>,
        origin_x: f64,
        origin_y: f64,
        gap_x: f64,
        gap_y: f64,
        columns: usize,
        made_by: &str,
    ) -> Result<Value, SpaceBoardError> {
        let mode = layout.trim().to_ascii_lowercase();
        if mode != "grid" && mode != "flow" && mode != "timeline" {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidLayoutMode,
                "invalid_layout_mode",
                format!("auto_arrange layout must be 'grid', 'flow', or 'timeline', got '{layout}'"),
            ));
        }

        let rows = self.list(layer_path, None);
        let mut movable = Vec::new();
        let mut skipped_locked = Vec::new();
        for r in rows {
            let locked = r.get("locked").and_then(|v| v.as_bool()).unwrap_or(false);
            let owner = r
                .get("locked_by")
                .or_else(|| r.get("made_by"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if locked && owner != made_by {
                if let Some(id) = r.get("id").and_then(|v| v.as_str()) {
                    skipped_locked.push(id.to_string());
                }
            } else {
                movable.push(r);
            }
        }

        let mut positions: BTreeMap<String, (f64, f64)> = BTreeMap::new();
        if mode == "grid" {
            let cols = columns.max(1);
            let mut col_widths: BTreeMap<usize, f64> = BTreeMap::new();
            let mut row_heights: BTreeMap<usize, f64> = BTreeMap::new();
            for (idx, r) in movable.iter().enumerate() {
                let c = idx % cols;
                let rw = idx / cols;
                let w = r.get("width").and_then(|v| v.as_f64()).unwrap_or(360.0);
                let h = r.get("height").and_then(|v| v.as_f64()).unwrap_or(240.0);
                col_widths.entry(c).and_modify(|v| *v = v.max(w)).or_insert(w);
                row_heights.entry(rw).and_modify(|v| *v = v.max(h)).or_insert(h);
            }
            for (idx, r) in movable.iter().enumerate() {
                let c = idx % cols;
                let rw = idx / cols;
                let px: f64 = origin_x
                    + (0..c)
                        .map(|i| col_widths.get(&i).copied().unwrap_or(360.0) + gap_x)
                        .sum::<f64>();
                let py: f64 = origin_y
                    + (0..rw)
                        .map(|j| row_heights.get(&j).copied().unwrap_or(240.0) + gap_y)
                        .sum::<f64>();
                if let Some(id) = r.get("id").and_then(|v| v.as_str()) {
                    positions.insert(id.to_string(), (round_n(px, 2), round_n(py, 2)));
                }
            }
        } else if mode == "flow" {
            let id_set: BTreeSet<String> = movable
                .iter()
                .filter_map(|r| r.get("id").and_then(|v| v.as_str()).map(String::from))
                .collect();
            let by_id: BTreeMap<String, &Value> = movable
                .iter()
                .filter_map(|r| Some((r.get("id")?.as_str()?.to_string(), r)))
                .collect();
            let mut indeg: BTreeMap<String, usize> =
                id_set.iter().map(|id| (id.clone(), 0)).collect();
            let mut adj: BTreeMap<String, Vec<String>> =
                id_set.iter().map(|id| (id.clone(), Vec::new())).collect();
            for lk in self.list_links(None) {
                if let (Some(u), Some(v)) = (
                    lk.get("from_id").and_then(|x| x.as_str()),
                    lk.get("to_id").and_then(|x| x.as_str()),
                ) {
                    if id_set.contains(u) && id_set.contains(v) && u != v {
                        adj.get_mut(u).unwrap().push(v.to_string());
                        *indeg.get_mut(v).unwrap() += 1;
                    }
                }
            }
            let mut depth: BTreeMap<String, usize> =
                id_set.iter().map(|id| (id.clone(), 0)).collect();
            let mut queue: VecDeque<String> = indeg
                .iter()
                .filter(|(_, &deg)| deg == 0)
                .map(|(id, _)| id.clone())
                .collect();
            let mut visited: BTreeSet<String> = BTreeSet::new();
            while let Some(u) = queue.pop_front() {
                if !visited.insert(u.clone()) {
                    continue;
                }
                let du = depth[&u];
                let mut neighbors = adj[&u].clone();
                neighbors.sort();
                for v in neighbors {
                    let entry = depth.get_mut(&v).unwrap();
                    *entry = (*entry).max(du + 1);
                    let deg = indeg.get_mut(&v).unwrap();
                    *deg = deg.saturating_sub(1);
                    if *deg == 0 {
                        queue.push_back(v);
                    }
                }
            }
            let max_d = depth.values().copied().max().unwrap_or(0);
            for iid in id_set.difference(&visited) {
                depth.insert(iid.clone(), max_d + 1);
            }

            let mut cols_by_depth: BTreeMap<usize, Vec<&Value>> = BTreeMap::new();
            for iid in &id_set {
                cols_by_depth.entry(depth[iid]).or_default().push(by_id[iid]);
            }
            let mut cur_x = origin_x;
            for (_, col_items) in cols_by_depth {
                let mut cur_y = origin_y;
                let mut max_w = 0.0_f64;
                for item in col_items {
                    if let Some(id) = item.get("id").and_then(|v| v.as_str()) {
                        positions.insert(id.to_string(), (round_n(cur_x, 2), round_n(cur_y, 2)));
                    }
                    let w = item.get("width").and_then(|v| v.as_f64()).unwrap_or(360.0);
                    let h = item.get("height").and_then(|v| v.as_f64()).unwrap_or(240.0);
                    cur_y += h + gap_y;
                    max_w = max_w.max(w);
                }
                cur_x += max_w + gap_x;
            }
        } else {
            let mut ordered = movable.clone();
            ordered.sort_by(|a, b| {
                let ka = a
                    .get("media_anchor")
                    .and_then(|m| m.get("time_ms"))
                    .and_then(|v| v.as_f64());
                let kb = b
                    .get("media_anchor")
                    .and_then(|m| m.get("time_ms"))
                    .and_then(|v| v.as_f64());
                match (ka, kb) {
                    (Some(ta), Some(tb)) => ta.total_cmp(&tb),
                    (Some(_), None) => std::cmp::Ordering::Less,
                    (None, Some(_)) => std::cmp::Ordering::Greater,
                    (None, None) => {
                        let ca = a.get("created_at").and_then(|v| v.as_str()).unwrap_or("");
                        let cb = b.get("created_at").and_then(|v| v.as_str()).unwrap_or("");
                        ca.cmp(cb)
                    }
                }
            });
            let mut cur_x = origin_x;
            for item in ordered {
                if let Some(id) = item.get("id").and_then(|v| v.as_str()) {
                    positions.insert(id.to_string(), (round_n(cur_x, 2), round_n(origin_y, 2)));
                }
                cur_x += item.get("width").and_then(|v| v.as_f64()).unwrap_or(360.0) + gap_x;
            }
        }

        let mut moved = Vec::new();
        for r in movable {
            if let Some(id) = r.get("id").and_then(|v| v.as_str()) {
                if let Some(&(nx, ny)) = positions.get(id) {
                    moved.push(self.move_item(id, nx, ny, made_by, Some("auto-arrange"))?);
                }
            }
        }
        Ok(json!({
            "layout": mode,
            "moved_count": moved.len(),
            "items": moved,
            "skipped_locked_ids": skipped_locked,
        }))
    }

    pub fn active_privacy_masks(&self, layer_path: Option<&str>) -> Vec<Value> {
        self.items
            .values()
            .filter(|item| {
                item.get("kind").and_then(|v| v.as_str()) == Some("privacy-mask")
                    && layer_path.map_or(true, |lp| {
                        item.get("layer_path").and_then(|v| v.as_str()) == Some(lp)
                    })
                    && item
                        .get("data")
                        .and_then(|d| d.get("active"))
                        .and_then(|v| v.as_bool())
                        .unwrap_or(true)
            })
            .cloned()
            .collect()
    }

    pub fn check_point_masked(
        &self,
        x: f64,
        y: f64,
        layer_path: Option<&str>,
        width: f64,
        height: f64,
    ) -> Option<Value> {
        let ax2 = x + width.max(0.0);
        let ay2 = y + height.max(0.0);
        for mask in self.active_privacy_masks(layer_path) {
            let mx1 = mask.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let my1 = mask.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let mx2 = mx1 + mask.get("width").and_then(|v| v.as_f64()).unwrap_or(1.0).max(1.0);
            let my2 = my1 + mask.get("height").and_then(|v| v.as_f64()).unwrap_or(1.0).max(1.0);
            if x <= mx2 && ax2 >= mx1 && y <= my2 && ay2 >= my1 {
                return Some(mask);
            }
        }
        None
    }

    pub fn redact_items_for_viewer(&self, items: &[Value], viewer_kind: &str) -> Vec<Value> {
        let role = viewer_kind.trim().to_ascii_lowercase();
        if role != "ai" && role != "agent" && role != "model" {
            return items.to_vec();
        }
        items
            .iter()
            .map(|item| {
                let mut row = item.clone();
                if row.get("kind").and_then(|v| v.as_str()) == Some("privacy-mask") {
                    return row;
                }
                let x = row.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
                let y = row.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
                let w = row.get("width").and_then(|v| v.as_f64()).unwrap_or(0.0);
                let h = row.get("height").and_then(|v| v.as_f64()).unwrap_or(0.0);
                let lp = row.get("layer_path").and_then(|v| v.as_str());
                if let Some(mask) = self.check_point_masked(x, y, lp, w, h) {
                    let mask_id = mask
                        .get("id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    let mask_label = mask
                        .get("data")
                        .and_then(|d| d.get("label"))
                        .or_else(|| mask.get("title"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("Private area")
                        .to_string();
                    if let Some(obj) = row.as_object_mut() {
                        obj.insert("title".into(), Value::String("[MASKED PRIVATE AREA]".into()));
                        obj.insert("masked".into(), Value::Bool(true));
                        obj.insert("masked_by".into(), Value::String(mask_id.clone()));
                        obj.insert(
                            "data".into(),
                            json!({
                                "masked": true,
                                "mask_id": mask_id,
                                "mask_label": mask_label,
                            }),
                        );
                    }
                } else if let Some(obj) = row.as_object_mut() {
                    obj.insert("masked".into(), Value::Bool(false));
                }
                row
            })
            .collect()
    }
}

/// Convert JSON object to deterministic canonical key-sorted JSON string.
pub fn canonical_json_pretty(value: &Value) -> String {
    fn sort_value(v: &Value) -> Value {
        match v {
            Value::Object(m) => {
                let mut sorted: BTreeMap<String, Value> = BTreeMap::new();
                for (k, val) in m {
                    sorted.insert(k.clone(), sort_value(val));
                }
                let mut out = Map::new();
                for (k, val) in sorted {
                    out.insert(k, val);
                }
                Value::Object(out)
            }
            Value::Array(arr) => Value::Array(arr.iter().map(sort_value).collect()),
            other => other.clone(),
        }
    }
    serde_json::to_string_pretty(&sort_value(value)).unwrap_or_default()
}
