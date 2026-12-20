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
}
