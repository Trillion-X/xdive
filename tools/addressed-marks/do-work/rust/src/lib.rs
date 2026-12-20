//! Generic, zero-dependency (beyond serde/serde_json) sub-millisecond engine for
//! addressed-marks command grammar parsing, 0-1000 norm-grid -> pixel projection,
//! canonical wire serialization, and mark-operation normalization.

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;

pub const GRID_SIZE: i64 = 1000;

pub const DRAW_VERBS: &[&str] = &[
    "circle",
    "box",
    "ellipse",
    "arrow",
    "line",
    "highlight",
    "label",
    "step",
    "card",
    "answer",
    "stroke",
    "text",
    "pen",
    "marker",
    "clear",
    "erase",
];

pub const ELEMENT_DRAW_VERBS: &[&str] = &[
    "el_circle",
    "el_box",
    "el_arrow",
    "el_highlight",
    "el_label",
    "el_step",
    "el_answer",
];

pub fn normalize_verb(verb: &str) -> String {
    let lower = verb.to_ascii_lowercase();
    match lower.as_str() {
        "rect" | "rectangle" => "box".to_string(),
        "oval" => "ellipse".to_string(),
        "freehand" | "draw" => "stroke".to_string(),
        "segment" => "line".to_string(),
        "highlighter" => "highlight".to_string(),
        _ => lower,
    }
}

pub fn is_element_draw_verb(v: &str) -> bool {
    ELEMENT_DRAW_VERBS.contains(&v)
}

fn is_int_token(tok: &str) -> bool {
    let bytes = tok.as_bytes();
    if bytes.is_empty() {
        return false;
    }
    let start = if bytes[0] == b'-' { 1 } else { 0 };
    if start >= bytes.len() {
        return false;
    }
    bytes[start..].iter().all(|b| b.is_ascii_digit())
}

pub fn parse_int(tok: &str) -> Option<i64> {
    if is_int_token(tok) {
        return tok.parse::<i64>().ok();
    }
    if let Ok(f) = tok.parse::<f64>() {
        if f.is_finite() && f.fract() == 0.0 && f >= (i64::MIN as f64) && f <= (i64::MAX as f64) {
            return Some(f as i64);
        }
    }
    None
}

fn match_at_id(tok: &str) -> Option<&str> {
    let rest = tok.strip_prefix('@')?;
    let len = rest.len();
    if len == 0 || len > 64 {
        return None;
    }
    if rest
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'))
    {
        Some(rest)
    } else {
        None
    }
}

pub fn split_tokens(rest: &str) -> Vec<String> {
    let chars: Vec<char> = rest.chars().collect();
    let n = chars.len();
    let mut i = 0usize;
    let mut tokens = Vec::new();
    while i < n {
        while i < n && matches!(chars[i], ' ' | '\t' | ',') {
            i += 1;
        }
        if i >= n {
            break;
        }
        if matches!(chars[i], '"' | '\'') {
            let q = chars[i];
            let mut j = i + 1;
            let mut buf = String::new();
            while j < n && chars[j] != q {
                if chars[j] == '\\' && j + 1 < n {
                    j += 1;
                    match chars[j] {
                        'n' => buf.push('\n'),
                        't' => buf.push('\t'),
                        ch => buf.push(ch),
                    }
                } else {
                    buf.push(chars[j]);
                }
                j += 1;
            }
            let mut quoted = String::with_capacity(buf.len() + 2);
            quoted.push(q);
            quoted.push_str(&buf);
            quoted.push(q);
            tokens.push(quoted);
            i = if j < n { j + 1 } else { n };
        } else {
            let mut j = i;
            while j < n && !matches!(chars[j], ' ' | '\t' | ',') {
                j += 1;
            }
            let tok: String = chars[i..j].iter().collect();
            tokens.push(tok);
            i = j;
        }
    }
    tokens
}

pub fn extract_tail(tokens: &[String]) -> (Vec<String>, Map<String, Value>) {
    let mut meta = Map::new();
    let mut core = Vec::new();
    for tok in tokens {
        let chars: Vec<char> = tok.chars().collect();
        if chars.len() >= 2 && matches!(chars[0], '"' | '\'') && chars[chars.len() - 1] == chars[0] {
            let inner: String = chars[1..chars.len() - 1].iter().collect();
            meta.insert("label".to_string(), Value::String(inner));
            continue;
        }
        if let Some(id) = match_at_id(tok) {
            meta.insert("id".to_string(), Value::String(id.to_string()));
            continue;
        }
        if tok.eq_ignore_ascii_case("keep") {
            meta.insert("keep".to_string(), Value::Bool(true));
            continue;
        }
        if let Some(eq_pos) = tok.find('=') {
            if !is_int_token(tok) {
                let k = tok[..eq_pos].trim();
                let v = &tok[eq_pos + 1..];
                if let Some(iv) = parse_int(v) {
                    meta.insert(k.to_string(), Value::Number(iv.into()));
                } else {
                    meta.insert(k.to_string(), Value::String(v.trim().to_string()));
                }
                continue;
            }
        }
        core.push(tok.clone());
    }
    (core, meta)
}

fn check_bounds(x: i64, y: i64, bounds_w: Option<i64>, bounds_h: Option<i64>, skip: bool) -> bool {
    if skip {
        return true;
    }
    match (bounds_w, bounds_h) {
        (Some(w), Some(h)) => x >= 0 && y >= 0 && x < w && y < h,
        _ => x >= 0 && y >= 0,
    }
}

#[derive(Debug, Deserialize)]
pub struct ParseRequest {
    pub verb: String,
    #[serde(default)]
    pub verb_word: String,
    #[serde(default)]
    pub rest: String,
    #[serde(default)]
    pub raw: String,
    #[serde(default)]
    pub index: i64,
    #[serde(default)]
    pub bounds_width: Option<i64>,
    #[serde(default)]
    pub bounds_height: Option<i64>,
    /// When true, Python supplies a custom `in_bounds` callable and will check `check_points`.
    #[serde(default)]
    pub defer_bounds: bool,
    #[serde(default)]
    pub has_elements: bool,
}

#[derive(Debug, Serialize)]
pub struct CheckPoint {
    pub x: i64,
    pub y: i64,
    pub reject_reason: String,
}

#[derive(Debug, Serialize)]
pub struct ParseResponse {
    /// "ok" | "prose" | "rejected" | "element_ref"
    pub status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub verb: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub args: Option<Map<String, Value>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub el: Option<i64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub check_points: Vec<CheckPoint>,
}

impl ParseResponse {
    fn prose() -> Self {
        Self {
            status: "prose".to_string(),
            verb: None,
            args: None,
            reason: None,
            el: None,
            check_points: Vec::new(),
        }
    }

    fn rejected(reason: impl Into<String>) -> Self {
        Self {
            status: "rejected".to_string(),
            verb: None,
            args: None,
            reason: Some(reason.into()),
            el: None,
            check_points: Vec::new(),
        }
    }

    fn ok(verb: impl Into<String>, args: Map<String, Value>, check_points: Vec<CheckPoint>) -> Self {
        Self {
            status: "ok".to_string(),
            verb: Some(verb.into()),
            args: Some(args),
            reason: None,
            el: None,
            check_points,
        }
    }
}

pub fn parse_mark_command(req: &ParseRequest) -> ParseResponse {
    let norm_verb = normalize_verb(&req.verb);
    let prose_ok = req
        .verb_word
        .chars()
        .next()
        .map(|c| c.is_uppercase())
        .unwrap_or(false);
    let bw = req.bounds_width;
    let bh = req.bounds_height;
    let defer = req.defer_bounds;

    if norm_verb == "clear" {
        if !req.rest.trim().is_empty() {
            let toks = split_tokens(&req.rest);
            let ids: Vec<Value> = toks
                .iter()
                .filter_map(|t| match_at_id(t).map(|id| Value::String(id.to_string())))
                .collect();
            if ids.len() == toks.len() && !ids.is_empty() {
                let mut args = Map::new();
                args.insert("ids".to_string(), Value::Array(ids));
                return ParseResponse::ok("clear", args, Vec::new());
            }
            return ParseResponse::prose();
        }
        return ParseResponse::ok("clear", Map::new(), Vec::new());
    }

    let tokens = split_tokens(&req.rest);
    let (core, meta) = extract_tail(&tokens);

    if let Some(first) = core.first() {
        if let Some(rest_num) = first.strip_prefix('#') {
            let el_verb = format!("el_{norm_verb}");
            if is_element_draw_verb(&el_verb) && req.has_elements {
                match rest_num.parse::<i64>() {
                    Ok(num) => {
                        return ParseResponse {
                            status: "element_ref".to_string(),
                            verb: Some(el_verb),
                            args: Some(meta),
                            reason: None,
                            el: Some(num),
                            check_points: Vec::new(),
                        };
                    }
                    Err(_) => {
                        return ParseResponse::rejected(format!(
                            "{norm_verb} needs a valid element #N"
                        ));
                    }
                }
            }
        }
    }

    let mut nums = Vec::new();
    let mut non_num = false;
    for t in &core {
        if let Some(v) = parse_int(t) {
            nums.push(v);
        } else {
            non_num = true;
            break;
        }
    }

    if non_num && !matches!(norm_verb.as_str(), "text" | "label" | "card" | "answer" | "erase") {
        if prose_ok || nums.is_empty() {
            return ParseResponse::prose();
        }
        return ParseResponse::rejected(format!("{norm_verb} needs integer coordinates"));
    }

    match norm_verb.as_str() {
        "circle" => {
            if nums.is_empty() && prose_ok {
                return ParseResponse::prose();
            }
            if nums.len() != 3 {
                return ParseResponse::rejected("circle needs X Y R");
            }
            let (x, y, r) = (nums[0], nums[1], nums[2]);
            if r <= 0 {
                return ParseResponse::rejected("circle needs positive R");
            }
            let reason = format!("circle {x},{y} outside screenshot");
            if !check_bounds(x, y, bw, bh, defer) {
                return ParseResponse::rejected(reason);
            }
            let mut args = Map::new();
            args.insert("x".into(), json!(x));
            args.insert("y".into(), json!(y));
            args.insert("r".into(), json!(r));
            for (k, v) in meta {
                args.insert(k, v);
            }
            let cp = if defer {
                vec![CheckPoint {
                    x,
                    y,
                    reject_reason: reason,
                }]
            } else {
                Vec::new()
            };
            ParseResponse::ok("circle", args, cp)
        }
        "arrow" | "line" => {
            if nums.is_empty() && prose_ok {
                return ParseResponse::prose();
            }
            if nums.len() != 4 {
                return ParseResponse::rejected(format!("{norm_verb} needs X1 Y1 X2 Y2"));
            }
            let (x1, y1, x2, y2) = (nums[0], nums[1], nums[2], nums[3]);
            if (x1, y1) == (x2, y2) {
                return ParseResponse::rejected(format!("{norm_verb} needs two different points"));
            }
            let reason = format!("{norm_verb} outside screenshot");
            if !check_bounds(x1, y1, bw, bh, defer) || !check_bounds(x2, y2, bw, bh, defer) {
                return ParseResponse::rejected(reason);
            }
            let mut args = Map::new();
            args.insert("x1".into(), json!(x1));
            args.insert("y1".into(), json!(y1));
            args.insert("x2".into(), json!(x2));
            args.insert("y2".into(), json!(y2));
            for (k, v) in meta {
                args.insert(k, v);
            }
            let cp = if defer {
                vec![
                    CheckPoint {
                        x: x1,
                        y: y1,
                        reject_reason: reason.clone(),
                    },
                    CheckPoint {
                        x: x2,
                        y: y2,
                        reject_reason: reason,
                    },
                ]
            } else {
                Vec::new()
            };
            ParseResponse::ok(norm_verb, args, cp)
        }
        "highlight" | "box" | "ellipse" => {
            if nums.is_empty() && prose_ok {
                return ParseResponse::prose();
            }
            if nums.len() != 4 {
                return ParseResponse::rejected(format!("{norm_verb} needs X Y W H"));
            }
            let (x, y, w, h) = (nums[0], nums[1], nums[2], nums[3]);
            if w <= 0 || h <= 0 {
                return ParseResponse::rejected(format!("{norm_verb} needs positive W H"));
            }
            let reason = format!("{norm_verb} {x},{y} outside screenshot");
            if !check_bounds(x, y, bw, bh, defer) {
                return ParseResponse::rejected(reason);
            }
            let mut args = Map::new();
            args.insert("x".into(), json!(x));
            args.insert("y".into(), json!(y));
            args.insert("w".into(), json!(w));
            args.insert("h".into(), json!(h));
            for (k, v) in meta {
                args.insert(k, v);
            }
            let cp = if defer {
                vec![CheckPoint {
                    x,
                    y,
                    reject_reason: reason,
                }]
            } else {
                Vec::new()
            };
            ParseResponse::ok(norm_verb, args, cp)
        }
        "erase" => {
            if meta.contains_key("id") && nums.is_empty() {
                let mut args = Map::new();
                if let Some(id_val) = meta.get("id").cloned() {
                    args.insert("id".into(), id_val);
                }
                return ParseResponse::ok("erase", args, Vec::new());
            }
            if nums.len() == 4 {
                let (x, y, w, h) = (nums[0], nums[1], nums[2], nums[3]);
                if w <= 0 || h <= 0 {
                    return ParseResponse::rejected("erase needs positive W H");
                }
                let reason = format!("erase {x},{y} outside screenshot");
                if !check_bounds(x, y, bw, bh, defer) {
                    return ParseResponse::rejected(reason);
                }
                let mut args = Map::new();
                args.insert("x".into(), json!(x));
                args.insert("y".into(), json!(y));
                args.insert("w".into(), json!(w));
                args.insert("h".into(), json!(h));
                for (k, v) in meta {
                    args.insert(k, v);
                }
                let cp = if defer {
                    vec![CheckPoint {
                        x,
                        y,
                        reject_reason: reason,
                    }]
                } else {
                    Vec::new()
                };
                return ParseResponse::ok("erase", args, cp);
            }
            if prose_ok {
                ParseResponse::prose()
            } else {
                ParseResponse::rejected("erase needs @id or X Y W H")
            }
        }
        "pen" | "marker" => {
            if nums.len() < 4 || nums.len() % 2 != 0 {
                if nums.is_empty() && prose_ok {
                    return ParseResponse::prose();
                }
                return ParseResponse::rejected(format!("{norm_verb} needs X Y DX DY ..."));
            }
            let (x, y) = (nums[0], nums[1]);
            let start_reason = format!("{norm_verb} {x},{y} outside screenshot");
            if !check_bounds(x, y, bw, bh, defer) {
                return ParseResponse::rejected(start_reason);
            }
            let mut cp = Vec::new();
            if defer {
                cp.push(CheckPoint {
                    x,
                    y,
                    reject_reason: start_reason,
                });
            }
            let mut moves = Vec::with_capacity((nums.len() - 2) / 2);
            let (mut cx, mut cy) = (x, y);
            let mut moved = false;
            let mut idx = 2usize;
            while idx < nums.len() {
                let (dx, dy) = (nums[idx], nums[idx + 1]);
                cx += dx;
                cy += dy;
                let pt_reason = format!("{norm_verb} point {cx},{cy} outside screenshot");
                if !check_bounds(cx, cy, bw, bh, defer) {
                    return ParseResponse::rejected(pt_reason);
                }
                if defer {
                    cp.push(CheckPoint {
                        x: cx,
                        y: cy,
                        reject_reason: pt_reason,
                    });
                }
                if dx != 0 || dy != 0 {
                    moved = true;
                }
                moves.push(json!([dx, dy]));
                idx += 2;
            }
            if !moved {
                return ParseResponse::rejected(format!(
                    "{norm_verb} must be longer than one pixel"
                ));
            }
            let mut args = Map::new();
            args.insert("x".into(), json!(x));
            args.insert("y".into(), json!(y));
            args.insert("moves".into(), Value::Array(moves));
            for (k, v) in meta {
                args.insert(k, v);
            }
            ParseResponse::ok(norm_verb, args, cp)
        }
        "stroke" => {
            if nums.len() < 4 || nums.len() % 2 != 0 {
                if nums.is_empty() && prose_ok {
                    return ParseResponse::prose();
                }
                return ParseResponse::rejected("stroke needs X1 Y1 X2 Y2 ...");
            }
            let mut pts = Vec::with_capacity(nums.len() / 2);
            let mut cp = Vec::new();
            let mut idx = 0usize;
            while idx < nums.len() {
                let (px, py) = (nums[idx], nums[idx + 1]);
                let reason = format!("stroke {px},{py} outside screenshot");
                if !check_bounds(px, py, bw, bh, defer) {
                    return ParseResponse::rejected(reason);
                }
                if defer {
                    cp.push(CheckPoint {
                        x: px,
                        y: py,
                        reject_reason: reason,
                    });
                }
                pts.push(json!([px, py]));
                idx += 2;
            }
            let mut args = Map::new();
            args.insert("pts".into(), Value::Array(pts));
            for (k, v) in meta {
                args.insert(k, v);
            }
            ParseResponse::ok("stroke", args, cp)
        }
        "step" => {
            if nums.len() >= 3 {
                let (k, x, y) = (nums[0], nums[1], nums[2]);
                let reason = format!("step {x},{y} outside screenshot");
                if !check_bounds(x, y, bw, bh, defer) {
                    return ParseResponse::rejected(reason);
                }
                let mut args = Map::new();
                args.insert("step".into(), json!(k));
                args.insert("x".into(), json!(x));
                args.insert("y".into(), json!(y));
                for (mk, mv) in meta {
                    args.insert(mk, mv);
                }
                let cp = if defer {
                    vec![CheckPoint {
                        x,
                        y,
                        reject_reason: reason,
                    }]
                } else {
                    Vec::new()
                };
                return ParseResponse::ok("step", args, cp);
            }
            if prose_ok {
                ParseResponse::prose()
            } else {
                ParseResponse::rejected("step needs K X Y \"label\"")
            }
        }
        _ => {
            // text / label / card / answer
            let mut args = meta;
            let mut cp = Vec::new();
            if nums.len() >= 2 {
                let (x, y) = (nums[0], nums[1]);
                let reason = format!("{norm_verb} {x},{y} outside screenshot");
                if !check_bounds(x, y, bw, bh, defer) {
                    return ParseResponse::rejected(reason);
                }
                if defer {
                    cp.push(CheckPoint {
                        x,
                        y,
                        reject_reason: reason,
                    });
                }
                args.insert("x".into(), json!(x));
                args.insert("y".into(), json!(y));
            }
            if args.contains_key("label") && !args.contains_key("text") {
                if let Some(lbl) = args.get("label").cloned() {
                    args.insert("text".into(), lbl);
                }
            } else if non_num {
                let text_tokens: Vec<&str> = core
                    .iter()
                    .filter(|t| parse_int(t).is_none())
                    .map(|s| s.as_str())
                    .collect();
                if !text_tokens.is_empty() {
                    args.insert("text".into(), Value::String(text_tokens.join(" ")));
                }
            }
            ParseResponse::ok(norm_verb, args, cp)
        }
    }
}

fn quote_text(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for ch in text.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn val_to_str(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Number(n) => n.to_string(),
        Value::Bool(b) => if *b { "True" } else { "False" }.to_string(),
        other => other.to_string(),
    }
}

fn is_truthy(v: Option<&Value>) -> bool {
    match v {
        None | Some(Value::Null) => false,
        Some(Value::Bool(b)) => *b,
        Some(Value::Number(n)) => n.as_f64().map(|x| x != 0.0).unwrap_or(false),
        Some(Value::String(s)) => !s.is_empty(),
        Some(Value::Array(a)) => !a.is_empty(),
        Some(Value::Object(o)) => !o.is_empty(),
    }
}

fn format_tail(a: &Map<String, Value>) -> String {
    let mut parts = Vec::new();
    if is_truthy(a.get("label")) {
        if let Some(lbl) = a.get("label") {
            parts.push(quote_text(&val_to_str(lbl)));
        }
    } else if is_truthy(a.get("text")) && a.get("x").map(|v| !v.is_null()).unwrap_or(false) {
        if let Some(txt) = a.get("text") {
            parts.push(quote_text(&val_to_str(txt)));
        }
    }
    if is_truthy(a.get("id")) {
        if let Some(id_val) = a.get("id") {
            parts.push(format!("@{}", val_to_str(id_val)));
        }
    }
    if is_truthy(a.get("keep")) {
        parts.push("keep".to_string());
    }
    if parts.is_empty() {
        String::new()
    } else {
        format!(" {}", parts.join(" "))
    }
}

fn get_i64(a: &Map<String, Value>, key: &str) -> Option<i64> {
    a.get(key).and_then(|v| {
        v.as_i64()
            .or_else(|| v.as_f64().map(|f| f as i64))
            .or_else(|| v.as_str().and_then(parse_int))
    })
}

pub fn format_mark_line(verb: &str, a: &Map<String, Value>, fallback_raw: &str) -> String {
    let tail = format_tail(a);
    match verb {
        "circle" => {
            if let (Some(x), Some(y), Some(r)) = (get_i64(a, "x"), get_i64(a, "y"), get_i64(a, "r"))
            {
                return format!("circle {x} {y} {r}{tail}");
            }
        }
        "arrow" | "line" => {
            if let (Some(x1), Some(y1), Some(x2), Some(y2)) = (
                get_i64(a, "x1"),
                get_i64(a, "y1"),
                get_i64(a, "x2"),
                get_i64(a, "y2"),
            ) {
                return format!("{verb} {x1} {y1} {x2} {y2}{tail}");
            }
        }
        "highlight" | "box" | "ellipse" => {
            if let (Some(x), Some(y), Some(w), Some(h)) = (
                get_i64(a, "x"),
                get_i64(a, "y"),
                get_i64(a, "w"),
                get_i64(a, "h"),
            ) {
                return format!("{verb} {x} {y} {w} {h}{tail}");
            }
        }
        "erase" => {
            if a.contains_key("x") {
                if let (Some(x), Some(y), Some(w), Some(h)) = (
                    get_i64(a, "x"),
                    get_i64(a, "y"),
                    get_i64(a, "w"),
                    get_i64(a, "h"),
                ) {
                    return format!("erase {x} {y} {w} {h}{tail}");
                }
            }
            if let Some(id_val) = a.get("id") {
                return format!("erase @{}", val_to_str(id_val));
            }
            return "erase".to_string();
        }
        "pen" | "marker" => {
            if let (Some(x), Some(y), Some(Value::Array(moves))) =
                (get_i64(a, "x"), get_i64(a, "y"), a.get("moves"))
            {
                let mut parts = Vec::with_capacity(moves.len());
                for m in moves {
                    if let Value::Array(pair) = m {
                        if pair.len() >= 2 {
                            let dx = pair[0].as_i64().unwrap_or(0);
                            let dy = pair[1].as_i64().unwrap_or(0);
                            parts.push(format!("{dx} {dy}"));
                        }
                    }
                }
                return format!("{verb} {x} {y} {}{tail}", parts.join(" "));
            }
        }
        "stroke" => {
            if let Some(Value::Array(pts)) = a.get("pts") {
                let mut parts = Vec::with_capacity(pts.len());
                for p in pts {
                    if let Value::Array(pair) = p {
                        if pair.len() >= 2 {
                            let px = pair[0].as_i64().unwrap_or(0);
                            let py = pair[1].as_i64().unwrap_or(0);
                            parts.push(format!("{px} {py}"));
                        }
                    }
                }
                return format!("stroke {}{tail}", parts.join(" "));
            }
        }
        "step" => {
            if let (Some(step_val), Some(x), Some(y)) =
                (a.get("step"), get_i64(a, "x"), get_i64(a, "y"))
            {
                return format!("step {} {x} {y}{tail}", val_to_str(step_val));
            }
        }
        _ => {}
    }
    if !fallback_raw.is_empty() {
        fallback_raw.to_string()
    } else {
        verb.to_string()
    }
}

/// Python-identical banker's rounding (round half to even).
#[inline]
pub fn round_ties_even(x: f64) -> i64 {
    x.round_ties_even() as i64
}

#[inline]
pub fn grid_to_px(value: i64, size: i64) -> i64 {
    let v = value.clamp(0, GRID_SIZE - 1);
    let px = ((v as f64) / (GRID_SIZE as f64) * (size as f64)).trunc() as i64;
    px.clamp(0, size - 1)
}

#[inline]
pub fn grid_len_to_px(value: i64, size: i64) -> i64 {
    let v = value.clamp(0, GRID_SIZE);
    let len = round_ties_even((v as f64) / (GRID_SIZE as f64) * (size as f64));
    len.max(1)
}

#[derive(Debug, Deserialize)]
pub struct ToFrameRequest {
    pub verb: String,
    pub args: Map<String, Value>,
    #[serde(default)]
    pub raw: String,
    pub width: i64,
    pub height: i64,
}

#[derive(Debug, Serialize)]
pub struct ToFrameResponse {
    pub status: String, // "ok" | "unchanged" | "rejected"
    #[serde(skip_serializing_if = "Option::is_none")]
    pub args: Option<Map<String, Value>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub raw: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

pub fn to_frame_command(req: &ToFrameRequest) -> ToFrameResponse {
    if req.width <= 0 || req.height <= 0 {
        return ToFrameResponse {
            status: "unchanged".to_string(),
            args: Some(req.args.clone()),
            raw: Some(req.raw.clone()),
            reason: None,
        };
    }
    let v = req.verb.as_str();
    let width = req.width;
    let height = req.height;
    let mut a = req.args.clone();

    match v {
        "circle" => {
            if let (Some(x), Some(y), Some(r)) =
                (get_i64(&a, "x"), get_i64(&a, "y"), get_i64(&a, "r"))
            {
                let avg = round_ties_even(((width + height) as f64) / 2.0);
                a.insert("x".into(), json!(grid_to_px(x, width)));
                a.insert("y".into(), json!(grid_to_px(y, height)));
                a.insert("r".into(), json!(grid_len_to_px(r, avg)));
            }
        }
        "arrow" | "line" => {
            if let (Some(x1), Some(y1), Some(x2), Some(y2)) = (
                get_i64(&a, "x1"),
                get_i64(&a, "y1"),
                get_i64(&a, "x2"),
                get_i64(&a, "y2"),
            ) {
                let px1 = grid_to_px(x1, width);
                let py1 = grid_to_px(y1, height);
                let px2 = grid_to_px(x2, width);
                let py2 = grid_to_px(y2, height);
                if (px1, py1) == (px2, py2) {
                    return ToFrameResponse {
                        status: "rejected".to_string(),
                        args: None,
                        raw: None,
                        reason: Some(format!("{v} needs two different points")),
                    };
                }
                a.insert("x1".into(), json!(px1));
                a.insert("y1".into(), json!(py1));
                a.insert("x2".into(), json!(px2));
                a.insert("y2".into(), json!(py2));
            }
        }
        "highlight" | "box" | "ellipse" => {
            if let (Some(x), Some(y), Some(w), Some(h)) = (
                get_i64(&a, "x"),
                get_i64(&a, "y"),
                get_i64(&a, "w"),
                get_i64(&a, "h"),
            ) {
                let px = grid_to_px(x, width);
                let py = grid_to_px(y, height);
                let pw = grid_len_to_px(w, width).min((width - px).max(1));
                let ph = grid_len_to_px(h, height).min((height - py).max(1));
                a.insert("x".into(), json!(px));
                a.insert("y".into(), json!(py));
                a.insert("w".into(), json!(pw));
                a.insert("h".into(), json!(ph));
            }
        }
        "erase" if a.contains_key("x") => {
            if let (Some(x), Some(y), Some(w), Some(h)) = (
                get_i64(&a, "x"),
                get_i64(&a, "y"),
                get_i64(&a, "w"),
                get_i64(&a, "h"),
            ) {
                let px = grid_to_px(x, width);
                let py = grid_to_px(y, height);
                let pw = grid_len_to_px(w, width).min((width - px).max(1));
                let ph = grid_len_to_px(h, height).min((height - py).max(1));
                a.insert("x".into(), json!(px));
                a.insert("y".into(), json!(py));
                a.insert("w".into(), json!(pw));
                a.insert("h".into(), json!(ph));
            }
        }
        "pen" | "marker" => {
            if let (Some(mut gx), Some(mut gy), Some(Value::Array(orig_moves))) =
                (get_i64(&a, "x"), get_i64(&a, "y"), a.get("moves").cloned())
            {
                let mut px = grid_to_px(gx, width);
                let mut py = grid_to_px(gy, height);
                let (start_x, start_y) = (px, py);
                let mut moves = Vec::with_capacity(orig_moves.len());
                let mut moved = false;
                for m in orig_moves {
                    if let Value::Array(pair) = m {
                        if pair.len() >= 2 {
                            let dx = pair[0].as_i64().unwrap_or(0);
                            let dy = pair[1].as_i64().unwrap_or(0);
                            gx += dx;
                            gy += dy;
                            let nx = grid_to_px(gx, width);
                            let ny = grid_to_px(gy, height);
                            let ddx = nx - px;
                            let ddy = ny - py;
                            if ddx != 0 || ddy != 0 {
                                moved = true;
                            }
                            moves.push(json!([ddx, ddy]));
                            px = nx;
                            py = ny;
                        }
                    }
                }
                if !moved {
                    return ToFrameResponse {
                        status: "rejected".to_string(),
                        args: None,
                        raw: None,
                        reason: Some(format!("{v} must be longer than one pixel")),
                    };
                }
                a.insert("x".into(), json!(start_x));
                a.insert("y".into(), json!(start_y));
                a.insert("moves".into(), Value::Array(moves));
            }
        }
        "stroke" => {
            if let Some(Value::Array(orig_pts)) = a.get("pts").cloned() {
                let mut pts = Vec::with_capacity(orig_pts.len());
                for p in orig_pts {
                    if let Value::Array(pair) = p {
                        if pair.len() >= 2 {
                            let px = grid_to_px(pair[0].as_i64().unwrap_or(0), width);
                            let py = grid_to_px(pair[1].as_i64().unwrap_or(0), height);
                            pts.push(json!([px, py]));
                        }
                    }
                }
                a.insert("pts".into(), Value::Array(pts));
            }
        }
        _ => {
            if let (Some(x), Some(y)) = (get_i64(&a, "x"), get_i64(&a, "y")) {
                a.insert("x".into(), json!(grid_to_px(x, width)));
                a.insert("y".into(), json!(grid_to_px(y, height)));
            }
        }
    }

    let formatted = format_mark_line(v, &a, &req.raw);
    ToFrameResponse {
        status: "ok".to_string(),
        args: Some(a),
        raw: Some(formatted),
        reason: None,
    }
}

#[derive(Debug, Deserialize)]
pub struct FormatLineRequest {
    pub verb: String,
    pub args: Map<String, Value>,
    #[serde(default)]
    pub raw: String,
}

#[derive(Debug, Deserialize)]
pub struct NormalizeOpRequest {
    #[serde(default)]
    pub verb: String,
    #[serde(default)]
    pub args: Map<String, Value>,
    #[serde(default)]
    pub raw_line: Option<String>,
    #[serde(default = "default_made_by")]
    pub made_by: String,
    #[serde(default = "default_layer_path")]
    pub layer_path: String,
}

fn default_made_by() -> String {
    "actor:assistant".to_string()
}

fn default_layer_path() -> String {
    "/workspace/default".to_string()
}

pub fn normalize_operation_payload(req: &NormalizeOpRequest) -> Map<String, Value> {
    let (verb_in, args) = if let Some(ref line) = req.raw_line {
        let trimmed = line.trim();
        let mut iter = trimmed.splitn(2, char::is_whitespace);
        let verb = iter.next().unwrap_or("").to_string();
        let rest = iter.next().unwrap_or("").trim_start().to_string();
        let parsed = parse_mark_command(&ParseRequest {
            verb: verb.clone(),
            verb_word: verb,
            rest,
            raw: trimmed.to_string(),
            index: 0,
            bounds_width: None,
            bounds_height: None,
            defer_bounds: false,
            has_elements: false,
        });
        (
            parsed.verb.unwrap_or_default(),
            parsed.args.unwrap_or_default(),
        )
    } else {
        (req.verb.clone(), req.args.clone())
    };

    let verb = if !verb_in.is_empty() {
        verb_in.to_ascii_lowercase()
    } else {
        args.get("shape")
            .and_then(|v| v.as_str())
            .unwrap_or("pen")
            .to_ascii_lowercase()
    };

    let mut payload = args.clone();
    payload.insert("shape".into(), Value::String(verb));

    if let Some(r) = args.get("r") {
        payload.entry("radius".to_string()).or_insert_with(|| r.clone());
    }
    if let Some(w) = args.get("w") {
        payload.entry("width".to_string()).or_insert_with(|| w.clone());
    }
    if let Some(h) = args.get("h") {
        payload.entry("height".to_string()).or_insert_with(|| h.clone());
    }
    if let Some(x1) = args.get("x1") {
        payload.entry("x".to_string()).or_insert_with(|| x1.clone());
    }
    if let Some(y1) = args.get("y1") {
        payload.entry("y".to_string()).or_insert_with(|| y1.clone());
    }
    if let Some(pts) = args.get("pts") {
        payload.entry("points".to_string()).or_insert_with(|| pts.clone());
    } else if !payload.contains_key("points") {
        if let Some(Value::Array(moves)) = args.get("moves") {
            let mut cx = get_i64(&args, "x").unwrap_or(0);
            let mut cy = get_i64(&args, "y").unwrap_or(0);
            let mut pts = Vec::with_capacity(moves.len() + 1);
            pts.push(json!([cx, cy]));
            for m in moves {
                if let Value::Array(pair) = m {
                    if pair.len() >= 2 {
                        cx += pair[0].as_i64().unwrap_or(0);
                        cy += pair[1].as_i64().unwrap_or(0);
                        pts.push(json!([cx, cy]));
                    }
                }
            }
            payload.insert("points".into(), Value::Array(pts));
        }
    }
    if let Some(lbl) = args.get("label") {
        payload.entry("text".to_string()).or_insert_with(|| lbl.clone());
    }

    let made_by = args
        .get("made_by")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(&req.made_by);
    let layer_path = args
        .get("layer_path")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(&req.layer_path);
    payload.insert("made_by".into(), Value::String(made_by.to_string()));
    payload.insert("layer_path".into(), Value::String(layer_path.to_string()));
    payload
}

// ---------------------------------------------------------------- Attention Region Algebra

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RegionBox {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Deserialize)]
pub struct AttentionRegionRequest {
    #[serde(default)]
    pub kind: String,
    #[serde(default)]
    pub mark: Map<String, Value>,
    #[serde(default = "default_padding_px")]
    pub padding_px: f64,
    #[serde(default = "default_underline_band_px")]
    pub underline_band_px: f64,
    #[serde(default = "default_min_box_px")]
    pub min_box_px: f64,
    #[serde(default)]
    pub surface_width: Option<f64>,
    #[serde(default)]
    pub surface_height: Option<f64>,
    #[serde(default = "default_card_w")]
    pub card_width: f64,
    #[serde(default = "default_card_h")]
    pub card_height: f64,
    #[serde(default = "default_card_gap")]
    pub card_gap: f64,
    #[serde(default)]
    pub preferred_sides: Vec<String>,
    #[serde(default)]
    pub old_window_frame: Option<RegionBox>,
    #[serde(default)]
    pub new_window_frame: Option<RegionBox>,
    #[serde(default)]
    pub mirror_rect: Option<RegionBox>,
    #[serde(default)]
    pub phone_width: Option<f64>,
    #[serde(default)]
    pub phone_height: Option<f64>,
    #[serde(default)]
    pub rotation_deg: i64,
}

fn default_padding_px() -> f64 {
    12.0
}
fn default_underline_band_px() -> f64 {
    36.0
}
fn default_min_box_px() -> f64 {
    8.0
}
fn default_card_w() -> f64 {
    320.0
}
fn default_card_h() -> f64 {
    180.0
}
fn default_card_gap() -> f64 {
    16.0
}

#[derive(Debug, Clone, Serialize)]
pub struct SideCardAnchor {
    pub side: String,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Serialize)]
pub struct AttentionRegionResponse {
    pub ok: bool,
    pub bbox: RegionBox,
    pub crop_box: RegionBox,
    pub cx: f64,
    pub cy: f64,
    pub point_count: usize,
    pub side_card_anchor: SideCardAnchor,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub projected_box: Option<RegionBox>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub phone_box: Option<RegionBox>,
}

fn get_f64(m: &Map<String, Value>, key: &str) -> Option<f64> {
    m.get(key).and_then(|v| {
        v.as_f64()
            .or_else(|| v.as_i64().map(|n| n as f64))
            .or_else(|| v.as_str().and_then(|s| s.parse::<f64>().ok()))
    }).filter(|x| x.is_finite())
}

fn push_point(pts: &mut Vec<(f64, f64)>, v: &Value) {
    match v {
        Value::Array(arr) if arr.len() >= 2 => {
            if let (Some(x), Some(y)) = (arr[0].as_f64(), arr[1].as_f64()) {
                if x.is_finite() && y.is_finite() {
                    pts.push((x, y));
                }
            }
        }
        Value::Object(obj) => {
            if let Some(Value::Array(vals)) = obj.get("values") {
                if vals.len() >= 2 {
                    if let (Some(x), Some(y)) = (vals[0].as_f64(), vals[1].as_f64()) {
                        if x.is_finite() && y.is_finite() {
                            pts.push((x, y));
                            return;
                        }
                    }
                }
            }
            if let (Some(x), Some(y)) = (get_f64(obj, "x"), get_f64(obj, "y")) {
                pts.push((x, y));
            }
        }
        _ => {}
    }
}

fn collect_mark_points(mark: &Map<String, Value>) -> Vec<(f64, f64)> {
    let mut pts = Vec::new();

    // Canonical MarkOperationRecord body.coordinate_sets
    if let Some(Value::Object(body)) = mark.get("body") {
        if let Some(Value::Array(csets)) = body
            .get("coordinate_sets")
            .or_else(|| body.get("coordinateSets"))
        {
            for cs in csets {
                if let Value::Object(cs_obj) = cs {
                    if let Some(Value::Array(arr)) = cs_obj.get("points") {
                        for p in arr {
                            push_point(&mut pts, p);
                        }
                    }
                }
            }
        }
    }
    if !pts.is_empty() {
        return pts;
    }

    // Explicit points / pts array
    if let Some(Value::Array(arr)) = mark.get("points").or_else(|| mark.get("pts")) {
        for p in arr {
            push_point(&mut pts, p);
        }
    }
    if !pts.is_empty() {
        return pts;
    }

    // Relative pen/marker moves
    if let (Some(mut cx), Some(mut cy), Some(Value::Array(moves))) =
        (get_f64(mark, "x"), get_f64(mark, "y"), mark.get("moves"))
    {
        pts.push((cx, cy));
        for mv in moves {
            if let Value::Array(pair) = mv {
                if pair.len() >= 2 {
                    cx += pair[0].as_f64().unwrap_or(0.0);
                    cy += pair[1].as_f64().unwrap_or(0.0);
                    pts.push((cx, cy));
                }
            }
        }
        return pts;
    }

    // Circle: x, y, r / radius
    if let (Some(x), Some(y), Some(r)) = (
        get_f64(mark, "x"),
        get_f64(mark, "y"),
        get_f64(mark, "r").or_else(|| get_f64(mark, "radius")),
    ) {
        let rr = r.abs();
        pts.push((x - rr, y - rr));
        pts.push((x + rr, y + rr));
        return pts;
    }

    // Segment / underline / arrow: x1, y1, x2, y2
    if let (Some(x1), Some(y1), Some(x2), Some(y2)) = (
        get_f64(mark, "x1"),
        get_f64(mark, "y1"),
        get_f64(mark, "x2"),
        get_f64(mark, "y2"),
    ) {
        pts.push((x1, y1));
        pts.push((x2, y2));
        return pts;
    }

    // Box / highlight / ellipse: x, y, w/width, h/height
    if let (Some(x), Some(y), Some(w), Some(h)) = (
        get_f64(mark, "x"),
        get_f64(mark, "y"),
        get_f64(mark, "w").or_else(|| get_f64(mark, "width")),
        get_f64(mark, "h").or_else(|| get_f64(mark, "height")),
    ) {
        pts.push((x, y));
        pts.push((x + w, y + h));
        return pts;
    }

    // Nested box object
    if let Some(Value::Object(b)) = mark.get("box") {
        if let (Some(x), Some(y), Some(w), Some(h)) = (
            get_f64(b, "x"),
            get_f64(b, "y"),
            get_f64(b, "width").or_else(|| get_f64(b, "w")),
            get_f64(b, "height").or_else(|| get_f64(b, "h")),
        ) {
            pts.push((x, y));
            pts.push((x + w, y + h));
            return pts;
        }
    }

    // Single anchor point
    if let (Some(x), Some(y)) = (get_f64(mark, "x"), get_f64(mark, "y")) {
        pts.push((x, y));
    }
    pts
}

fn round2(v: f64) -> f64 {
    (v * 100.0).round() / 100.0
}

fn clamp_box(b: RegionBox, surface_w: Option<f64>, surface_h: Option<f64>, min_px: f64) -> RegionBox {
    let mut x1 = b.x;
    let mut y1 = b.y;
    let mut x2 = b.x + b.width.max(min_px);
    let mut y2 = b.y + b.height.max(min_px);

    if let Some(sw) = surface_w {
        if sw > 0.0 {
            x1 = x1.clamp(0.0, sw);
            x2 = x2.clamp(0.0, sw);
            if x2 - x1 < min_px.min(sw) {
                x1 = (x1).min((sw - min_px).max(0.0));
                x2 = (x1 + min_px).min(sw);
            }
        }
    }
    if let Some(sh) = surface_h {
        if sh > 0.0 {
            y1 = y1.clamp(0.0, sh);
            y2 = y2.clamp(0.0, sh);
            if y2 - y1 < min_px.min(sh) {
                y1 = (y1).min((sh - min_px).max(0.0));
                y2 = (y1 + min_px).min(sh);
            }
        }
    }
    RegionBox {
        x: round2(x1),
        y: round2(y1),
        width: round2((x2 - x1).max(0.0)),
        height: round2((y2 - y1).max(0.0)),
    }
}

fn place_side_card(
    bbox: &RegionBox,
    card_w: f64,
    card_h: f64,
    gap: f64,
    surface_w: Option<f64>,
    surface_h: Option<f64>,
    preferred: &[String],
) -> SideCardAnchor {
    let order: Vec<&str> = if preferred.is_empty() {
        vec!["right", "left", "below", "above"]
    } else {
        preferred.iter().map(|s| s.as_str()).collect()
    };
    let margin = 12.0;

    let candidate_for = |side: &str| -> (f64, f64) {
        match side {
            "left" => (bbox.x - gap - card_w, bbox.y),
            "below" => (bbox.x, bbox.y + bbox.height + gap),
            "above" => (bbox.x, bbox.y - gap - card_h),
            _ => (bbox.x + bbox.width + gap, bbox.y),
        }
    };

    for side in &order {
        let (mut cx, mut cy) = candidate_for(side);
        let fits_x = match surface_w {
            Some(sw) if sw > 0.0 => cx >= margin && cx + card_w <= sw - margin,
            _ => cx >= 0.0,
        };
        let fits_y = match surface_h {
            Some(sh) if sh > 0.0 => cy >= margin && cy + card_h <= sh - margin,
            _ => cy >= 0.0,
        };
        if fits_x && fits_y {
            return SideCardAnchor {
                side: (*side).to_string(),
                x: round2(cx),
                y: round2(cy),
                width: round2(card_w),
                height: round2(card_h),
            };
        }
        // Try clamping along the perpendicular axis if the primary axis fits
        if fits_x {
            if let Some(sh) = surface_h {
                if sh > 0.0 {
                    cy = cy.clamp(margin, (sh - margin - card_h).max(margin));
                    return SideCardAnchor {
                        side: (*side).to_string(),
                        x: round2(cx),
                        y: round2(cy),
                        width: round2(card_w),
                        height: round2(card_h),
                    };
                }
            }
        }
        if fits_y {
            if let Some(sw) = surface_w {
                if sw > 0.0 {
                    cx = cx.clamp(margin, (sw - margin - card_w).max(margin));
                    return SideCardAnchor {
                        side: (*side).to_string(),
                        x: round2(cx),
                        y: round2(cy),
                        width: round2(card_w),
                        height: round2(card_h),
                    };
                }
            }
        }
    }

    let first = order.first().copied().unwrap_or("right");
    let (mut cx, mut cy) = candidate_for(first);
    if let Some(sw) = surface_w {
        if sw > 0.0 {
            cx = cx.clamp(margin, (sw - margin - card_w).max(margin));
        }
    }
    if let Some(sh) = surface_h {
        if sh > 0.0 {
            cy = cy.clamp(margin, (sh - margin - card_h).max(margin));
        }
    }
    SideCardAnchor {
        side: first.to_string(),
        x: round2(cx),
        y: round2(cy),
        width: round2(card_w),
        height: round2(card_h),
    }
}

pub fn project_window_move(box_in: &RegionBox, old_win: &RegionBox, new_win: &RegionBox) -> RegionBox {
    let ow = old_win.width.max(1e-6);
    let oh = old_win.height.max(1e-6);
    let rx = (box_in.x - old_win.x) / ow;
    let ry = (box_in.y - old_win.y) / oh;
    let rw = box_in.width / ow;
    let rh = box_in.height / oh;
    RegionBox {
        x: round2(new_win.x + rx * new_win.width),
        y: round2(new_win.y + ry * new_win.height),
        width: round2(rw * new_win.width),
        height: round2(rh * new_win.height),
    }
}

pub fn map_host_box_to_phone_surface(
    host_box: &RegionBox,
    mirror_rect: &RegionBox,
    phone_w: f64,
    phone_h: f64,
    rotation_deg: i64,
) -> RegionBox {
    let rot = ((rotation_deg % 360) + 360) % 360;
    let (eff_w, eff_h) = if rot == 90 || rot == 270 {
        (phone_h.max(1.0), phone_w.max(1.0))
    } else {
        (phone_w.max(1.0), phone_h.max(1.0))
    };
    let mw = mirror_rect.width.max(1e-6);
    let mh = mirror_rect.height.max(1e-6);
    let scale = (mw / eff_w).min(mh / eff_h);
    let content_w = eff_w * scale;
    let content_h = eff_h * scale;
    let off_x = mirror_rect.x + (mw - content_w) * 0.5;
    let off_y = mirror_rect.y + (mh - content_h) * 0.5;

    let nx1 = ((host_box.x - off_x) / content_w).clamp(0.0, 1.0);
    let ny1 = ((host_box.y - off_y) / content_h).clamp(0.0, 1.0);
    let nx2 = ((host_box.x + host_box.width - off_x) / content_w).clamp(0.0, 1.0);
    let ny2 = ((host_box.y + host_box.height - off_y) / content_h).clamp(0.0, 1.0);

    let corners = [(nx1, ny1), (nx2, ny1), (nx2, ny2), (nx1, ny2)];
    let mut px_min = f64::INFINITY;
    let mut py_min = f64::INFINITY;
    let mut px_max = f64::NEG_INFINITY;
    let mut py_max = f64::NEG_INFINITY;

    for (u, v) in corners {
        let (pu, pv) = match rot {
            90 => (v, 1.0 - u),
            180 => (1.0 - u, 1.0 - v),
            270 => (1.0 - v, u),
            _ => (u, v),
        };
        let px = pu * phone_w;
        let py = pv * phone_h;
        px_min = px_min.min(px);
        py_min = py_min.min(py);
        px_max = px_max.max(px);
        py_max = py_max.max(py);
    }

    RegionBox {
        x: round2(px_min),
        y: round2(py_min),
        width: round2((px_max - px_min).max(0.0)),
        height: round2((py_max - py_min).max(0.0)),
    }
}

pub fn compute_attention_region(req: &AttentionRegionRequest) -> AttentionRegionResponse {
    let pts = collect_mark_points(&req.mark);
    let (mut min_x, mut min_y, mut max_x, mut max_y) = if pts.is_empty() {
        (0.0, 0.0, 0.0, 0.0)
    } else {
        let mut lx = f64::INFINITY;
        let mut ly = f64::INFINITY;
        let mut hx = f64::NEG_INFINITY;
        let mut hy = f64::NEG_INFINITY;
        for (x, y) in &pts {
            lx = lx.min(*x);
            ly = ly.min(*y);
            hx = hx.max(*x);
            hy = hy.max(*y);
        }
        (lx, ly, hx, hy)
    };

    // Underline expands upward so the underlined text lies inside the attention region.
    let kind_low = req.kind.to_ascii_lowercase();
    if kind_low == "underline" || (kind_low == "line" && (max_y - min_y) < req.underline_band_px) {
        let band = req.underline_band_px.max(req.min_box_px);
        min_y -= band;
    }

    let raw_w = (max_x - min_x).max(0.0);
    let raw_h = (max_y - min_y).max(0.0);
    let min_px = req.min_box_px.max(1.0);
    if raw_w < min_px {
        let pad = (min_px - raw_w) * 0.5;
        min_x -= pad;
        max_x += pad;
    }
    if raw_h < min_px {
        let pad = (min_px - raw_h) * 0.5;
        min_y -= pad;
        max_y += pad;
    }

    let bbox = RegionBox {
        x: round2(min_x),
        y: round2(min_y),
        width: round2((max_x - min_x).max(min_px)),
        height: round2((max_y - min_y).max(min_px)),
    };

    let pad = req.padding_px.max(0.0);
    let padded = RegionBox {
        x: bbox.x - pad,
        y: bbox.y - pad,
        width: bbox.width + pad * 2.0,
        height: bbox.height + pad * 2.0,
    };
    let crop_box = clamp_box(padded, req.surface_width, req.surface_height, min_px);
    let cx = round2(bbox.x + bbox.width * 0.5);
    let cy = round2(bbox.y + bbox.height * 0.5);

    let side_card_anchor = place_side_card(
        &bbox,
        req.card_width,
        req.card_height,
        req.card_gap,
        req.surface_width,
        req.surface_height,
        &req.preferred_sides,
    );

    let projected_box = match (&req.old_window_frame, &req.new_window_frame) {
        (Some(old_w), Some(new_w)) => Some(project_window_move(&bbox, old_w, new_w)),
        _ => None,
    };

    let phone_box = match (&req.mirror_rect, req.phone_width, req.phone_height) {
        (Some(mr), Some(pw), Some(ph)) => {
            Some(map_host_box_to_phone_surface(&bbox, mr, pw, ph, req.rotation_deg))
        }
        _ => None,
    };

    AttentionRegionResponse {
        ok: true,
        bbox,
        crop_box,
        cx,
        cy,
        point_count: pts.len(),
        side_card_anchor,
        projected_box,
        phone_box,
    }
}

// ---------------------------------------------------------------- C FFI

fn to_c_string(val: &Value) -> *mut c_char {
    let s = serde_json::to_string(val).unwrap_or_else(|_| r#"{"ok":false}"#.to_string());
    CString::new(s)
        .unwrap_or_else(|_| CString::new(r#"{"ok":false}"#).unwrap())
        .into_raw()
}

fn read_c_str(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().ok().map(|s| s.to_string())
}

#[no_mangle]
pub extern "C" fn marks_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

#[no_mangle]
pub extern "C" fn marks_parse_json(input: *const c_char) -> *mut c_char {
    let Some(raw) = read_c_str(input) else {
        return to_c_string(&json!({"ok": false, "error": "null_input"}));
    };
    let req: ParseRequest = match serde_json::from_str(&raw) {
        Ok(r) => r,
        Err(e) => return to_c_string(&json!({"ok": false, "error": e.to_string()})),
    };
    let resp = parse_mark_command(&req);
    let mut out = serde_json::to_value(&resp).unwrap_or_else(|_| json!({}));
    if let Some(obj) = out.as_object_mut() {
        obj.insert("ok".into(), Value::Bool(true));
    }
    to_c_string(&out)
}

#[no_mangle]
pub extern "C" fn marks_to_frame_json(input: *const c_char) -> *mut c_char {
    let Some(raw) = read_c_str(input) else {
        return to_c_string(&json!({"ok": false, "error": "null_input"}));
    };
    let req: ToFrameRequest = match serde_json::from_str(&raw) {
        Ok(r) => r,
        Err(e) => return to_c_string(&json!({"ok": false, "error": e.to_string()})),
    };
    let resp = to_frame_command(&req);
    let mut out = serde_json::to_value(&resp).unwrap_or_else(|_| json!({}));
    if let Some(obj) = out.as_object_mut() {
        obj.insert("ok".into(), Value::Bool(true));
    }
    to_c_string(&out)
}

#[no_mangle]
pub extern "C" fn marks_format_line_json(input: *const c_char) -> *mut c_char {
    let Some(raw) = read_c_str(input) else {
        return to_c_string(&json!({"ok": false, "error": "null_input"}));
    };
    let req: FormatLineRequest = match serde_json::from_str(&raw) {
        Ok(r) => r,
        Err(e) => return to_c_string(&json!({"ok": false, "error": e.to_string()})),
    };
    let line = format_mark_line(&req.verb, &req.args, &req.raw);
    to_c_string(&json!({"ok": true, "line": line}))
}

#[no_mangle]
pub extern "C" fn marks_normalize_op_json(input: *const c_char) -> *mut c_char {
    let Some(raw) = read_c_str(input) else {
        return to_c_string(&json!({"ok": false, "error": "null_input"}));
    };
    let req: NormalizeOpRequest = match serde_json::from_str(&raw) {
        Ok(r) => r,
        Err(e) => return to_c_string(&json!({"ok": false, "error": e.to_string()})),
    };
    let payload = normalize_operation_payload(&req);
    to_c_string(&json!({"ok": true, "payload": payload}))
}

#[no_mangle]
pub extern "C" fn marks_attention_region_json(input: *const c_char) -> *mut c_char {
    let Some(raw) = read_c_str(input) else {
        return to_c_string(&json!({"ok": false, "error": "null_input"}));
    };
    let req: AttentionRegionRequest = match serde_json::from_str(&raw) {
        Ok(r) => r,
        Err(e) => return to_c_string(&json!({"ok": false, "error": e.to_string()})),
    };
    let resp = compute_attention_region(&req);
    let out = serde_json::to_value(&resp).unwrap_or_else(|_| json!({"ok": false}));
    to_c_string(&out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tokenizer_preserves_quoted_escapes_and_commas() {
        let toks = split_tokens(r#"100, 200 50 "Click\nhere\t\"now\"" @btn-1 keep color=red"#);
        assert_eq!(
            toks,
            vec![
                "100",
                "200",
                "50",
                "\"Click\nhere\t\"now\"\"",
                "@btn-1",
                "keep",
                "color=red"
            ]
        );
    }

    #[test]
    fn parse_circle_alias_and_tail_metadata() {
        let resp = parse_mark_command(&ParseRequest {
            verb: "circle".into(),
            verb_word: "circle".into(),
            rest: r#"500 400 80 "Target" @m1 keep width=4"#.into(),
            raw: r#"circle 500 400 80 "Target" @m1 keep width=4"#.into(),
            index: 0,
            bounds_width: Some(1000),
            bounds_height: Some(1000),
            defer_bounds: false,
            has_elements: false,
        });
        assert_eq!(resp.status, "ok");
        assert_eq!(resp.verb.as_deref(), Some("circle"));
        let args = resp.args.unwrap();
        assert_eq!(args["x"], 500);
        assert_eq!(args["y"], 400);
        assert_eq!(args["r"], 80);
        assert_eq!(args["label"], "Target");
        assert_eq!(args["id"], "m1");
        assert_eq!(args["keep"], true);
        assert_eq!(args["width"], 4);
    }

    #[test]
    fn parse_aliases_and_prose_distinction() {
        let rect = parse_mark_command(&ParseRequest {
            verb: "rect".into(),
            verb_word: "rect".into(),
            rest: "10 20 100 50".into(),
            raw: "rect 10 20 100 50".into(),
            index: 0,
            bounds_width: Some(1000),
            bounds_height: Some(1000),
            defer_bounds: false,
            has_elements: false,
        });
        assert_eq!(rect.status, "ok");
        assert_eq!(rect.verb.as_deref(), Some("box"));

        let prose = parse_mark_command(&ParseRequest {
            verb: "clear".into(),
            verb_word: "Clear".into(),
            rest: "the search field first".into(),
            raw: "Clear the search field first".into(),
            index: 0,
            bounds_width: Some(1000),
            bounds_height: Some(1000),
            defer_bounds: false,
            has_elements: false,
        });
        assert_eq!(prose.status, "prose");

        let clear_ids = parse_mark_command(&ParseRequest {
            verb: "clear".into(),
            verb_word: "clear".into(),
            rest: "@a @b".into(),
            raw: "clear @a @b".into(),
            index: 0,
            bounds_width: None,
            bounds_height: None,
            defer_bounds: false,
            has_elements: false,
        });
        assert_eq!(clear_ids.status, "ok");
        assert_eq!(clear_ids.args.unwrap()["ids"], json!(["a", "b"]));
    }

    #[test]
    fn parse_pen_rejects_zero_motion_and_out_of_bounds() {
        let zero = parse_mark_command(&ParseRequest {
            verb: "pen".into(),
            verb_word: "pen".into(),
            rest: "100 100 0 0".into(),
            raw: "pen 100 100 0 0".into(),
            index: 0,
            bounds_width: Some(1000),
            bounds_height: Some(1000),
            defer_bounds: false,
            has_elements: false,
        });
        assert_eq!(zero.status, "rejected");
        assert!(zero.reason.unwrap().contains("longer than one pixel"));

        let oob = parse_mark_command(&ParseRequest {
            verb: "circle".into(),
            verb_word: "circle".into(),
            rest: "1200 100 20".into(),
            raw: "circle 1200 100 20".into(),
            index: 0,
            bounds_width: Some(1000),
            bounds_height: Some(1000),
            defer_bounds: false,
            has_elements: false,
        });
        assert_eq!(oob.status, "rejected");
        assert!(oob.reason.unwrap().contains("outside screenshot"));
    }

    #[test]
    fn parse_element_anchor_and_text_verbs() {
        let el = parse_mark_command(&ParseRequest {
            verb: "box".into(),
            verb_word: "box".into(),
            rest: r#"#12 "Save" @s1"#.into(),
            raw: r#"box #12 "Save" @s1"#.into(),
            index: 0,
            bounds_width: None,
            bounds_height: None,
            defer_bounds: false,
            has_elements: true,
        });
        assert_eq!(el.status, "element_ref");
        assert_eq!(el.verb.as_deref(), Some("el_box"));
        assert_eq!(el.el, Some(12));
        assert_eq!(el.args.unwrap()["label"], "Save");

        let txt = parse_mark_command(&ParseRequest {
            verb: "text".into(),
            verb_word: "text".into(),
            rest: "250 300 Hello world".into(),
            raw: "text 250 300 Hello world".into(),
            index: 0,
            bounds_width: Some(1000),
            bounds_height: Some(1000),
            defer_bounds: false,
            has_elements: false,
        });
        assert_eq!(txt.status, "ok");
        let a = txt.args.unwrap();
        assert_eq!(a["x"], 250);
        assert_eq!(a["y"], 300);
        assert_eq!(a["text"], "Hello world");
    }

    #[test]
    fn to_frame_matches_norm1000_pixel_projection_and_wire_format() {
        let mut args = Map::new();
        args.insert("x".into(), json!(500));
        args.insert("y".into(), json!(500));
        args.insert("r".into(), json!(100));
        args.insert("label".into(), json!("Here"));
        args.insert("id".into(), json!("c1"));
        args.insert("keep".into(), json!(true));
        let res = to_frame_command(&ToFrameRequest {
            verb: "circle".into(),
            args,
            raw: "circle 500 500 100".into(),
            width: 1280,
            height: 800,
        });
        assert_eq!(res.status, "ok");
        let a = res.args.unwrap();
        assert_eq!(a["x"], 640);
        assert_eq!(a["y"], 400);
        assert_eq!(a["r"], 104); // round(100 / 1000 * round((1280+800)/2)) = round(0.1 * 1040) = 104
        assert_eq!(res.raw.unwrap(), r#"circle 640 400 104 "Here" @c1 keep"#);
    }

    #[test]
    fn to_frame_rejects_collapsed_arrow_and_pen() {
        let mut a = Map::new();
        a.insert("x1".into(), json!(500));
        a.insert("y1".into(), json!(500));
        a.insert("x2".into(), json!(500));
        a.insert("y2".into(), json!(500));
        let res = to_frame_command(&ToFrameRequest {
            verb: "arrow".into(),
            args: a,
            raw: "arrow 500 500 500 500".into(),
            width: 100,
            height: 100,
        });
        assert_eq!(res.status, "rejected");
        assert_eq!(res.reason.as_deref(), Some("arrow needs two different points"));
    }

    #[test]
    fn normalize_op_expands_short_keys_and_pen_moves() {
        let payload = normalize_operation_payload(&NormalizeOpRequest {
            verb: String::new(),
            args: Map::new(),
            raw_line: Some(r#"pen 10 20 5 5 10 -5 "note""#.into()),
            made_by: "actor:tester".into(),
            layer_path: "/workspace/test".into(),
        });
        assert_eq!(payload["shape"], "pen");
        assert_eq!(payload["points"], json!([[10, 20], [15, 25], [25, 20]]));
        assert_eq!(payload["text"], "note");
        assert_eq!(payload["made_by"], "actor:tester");
        assert_eq!(payload["layer_path"], "/workspace/test");
    }

    #[test]
    fn attention_region_circle_lasso_underline_window_and_phone() {
        // Circle -> bbox & padded crop clamped to surface
        let mut circle = Map::new();
        circle.insert("x".into(), json!(40));
        circle.insert("y".into(), json!(40));
        circle.insert("r".into(), json!(35));
        let res = compute_attention_region(&AttentionRegionRequest {
            kind: "circle".into(),
            mark: circle,
            padding_px: 12.0,
            underline_band_px: 36.0,
            min_box_px: 8.0,
            surface_width: Some(1280.0),
            surface_height: Some(800.0),
            card_width: 320.0,
            card_height: 180.0,
            card_gap: 16.0,
            preferred_sides: vec!["right".into(), "left".into()],
            old_window_frame: Some(RegionBox {
                x: 0.0,
                y: 0.0,
                width: 800.0,
                height: 600.0,
            }),
            new_window_frame: Some(RegionBox {
                x: 200.0,
                y: 100.0,
                width: 800.0,
                height: 600.0,
            }),
            mirror_rect: None,
            phone_width: None,
            phone_height: None,
            rotation_deg: 0,
        });
        assert!(res.ok);
        assert_eq!(res.bbox.x, 5.0);
        assert_eq!(res.bbox.y, 5.0);
        assert_eq!(res.bbox.width, 70.0);
        assert_eq!(res.bbox.height, 70.0);
        assert_eq!(res.crop_box.x, 0.0);
        assert_eq!(res.crop_box.y, 0.0);
        assert_eq!(res.side_card_anchor.side, "right");
        let proj = res.projected_box.unwrap();
        assert_eq!(proj.x, 205.0);
        assert_eq!(proj.y, 105.0);

        // Underline expands upward by underline_band_px
        let mut underline = Map::new();
        underline.insert("x1".into(), json!(100));
        underline.insert("y1".into(), json!(240));
        underline.insert("x2".into(), json!(320));
        underline.insert("y2".into(), json!(242));
        let ures = compute_attention_region(&AttentionRegionRequest {
            kind: "underline".into(),
            mark: underline,
            padding_px: 8.0,
            underline_band_px: 40.0,
            min_box_px: 8.0,
            surface_width: Some(1000.0),
            surface_height: Some(1000.0),
            card_width: 300.0,
            card_height: 140.0,
            card_gap: 12.0,
            preferred_sides: vec![],
            old_window_frame: None,
            new_window_frame: None,
            mirror_rect: Some(RegionBox {
                x: 0.0,
                y: 0.0,
                width: 500.0,
                height: 1000.0,
            }),
            phone_width: Some(390.0),
            phone_height: Some(780.0),
            rotation_deg: 0,
        });
        assert_eq!(ures.bbox.y, 200.0);
        assert_eq!(ures.bbox.height, 42.0);
        let pbox = ures.phone_box.unwrap();
        assert!((pbox.x - 78.0).abs() < 0.1);
        assert!((pbox.y - 156.0).abs() < 0.1);
    }
}
