//! Instant fast-path command router & URL validator (`instant.py` + `open_links.py` + `tlds.py` parity).
//!
//! Resolves deterministic local voice/text intents (open app/URL, scroll/page, tab, zoom,
//! English & Spanish browser/undo shortcuts, key chords, click, type, repeat) in microseconds
//! before any model call is needed.

use crate::errors::{Result, RouterError, RouterErrorCode};
use regex::{Regex, RegexBuilder};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::sync::OnceLock;
use unicode_normalization::UnicodeNormalization;

pub const MAX_TYPE_CHARS: usize = 2_000;
pub const MAX_LINK_CHARS: usize = 2_048;
pub const REPEAT_WINDOW_S: f64 = 15.0;
pub const NOTCH_PX: i32 = 120;
pub const DEFAULT_NOTCHES: i32 = 3;
pub const MAX_NOTCHES: i32 = 30;
pub const MAX_OPEN_CHARS: usize = 60;
pub const PAGE_FRACTION: f64 = 0.85;
pub const MAX_PAGES: i32 = 10;

pub const OPEN_REFUSED: &str = "open_scheme_refused: use an HTTP or HTTPS link or a mailto draft";
pub const OPEN_INVALID: &str = "open_invalid_url: check the address and encode spaces as %20";

/// Canonical IANA root-zone ASCII TLD list loaded from open DATA (`read-data/iana-tlds.txt`).
/// Zero compile-time `.py` coupling!
const IANA_TLDS_DATA: &str = include_str!("../../../read-data/iana-tlds.txt");

fn iana_tlds() -> &'static HashSet<&'static str> {
    static SET: OnceLock<HashSet<&'static str>> = OnceLock::new();
    SET.get_or_init(|| {
        let mut set = HashSet::with_capacity(1400);
        for tok in IANA_TLDS_DATA.split_whitespace() {
            set.insert(tok);
        }
        set
    })
}

fn scheme_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^[a-zA-Z][a-zA-Z0-9+.\-]*:").unwrap())
}

fn domain_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        RegexBuilder::new(r"^(?:[a-z0-9](?:[a-z0-9\-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")
            .case_insensitive(true)
            .build()
            .unwrap()
    })
}

fn mailto_addr_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^[^@/:,;?&%]+@[\w.\-]+$").unwrap())
}

/// Recognize explicit URL schemes or real IANA TLD bare hosts (`open_links.py:instant_link`).
pub fn instant_link(name: &str) -> Option<String> {
    let host = name.split(['/', '#', '?']).next().unwrap_or("");
    let (domain, port) = match host.split_once(':') {
        Some((d, p)) => (d, Some(p)),
        None => (host, None),
    };
    let dlow = domain.to_lowercase();
    let dot_count = dlow.bytes().filter(|&b| b == b'.').count();
    let mut local = (dlow.starts_with("com.")
        || dlow.starts_with("org.")
        || dlow.starts_with("net.")
        || dlow.starts_with("io."))
        && dot_count >= 2;
    for suf in [".app", ".exe", ".txt", ".md", ".pdf", ".docx", ".xlsx"] {
        if dlow.ends_with(suf) {
            local = true;
            break;
        }
    }
    let tld = dlow.rsplit('.').next().unwrap_or("");
    let real = iana_tlds().contains(tld);
    // Match Python `not port or port.isdecimal()`: empty trailing colon ("example.com:") maps to
    // "https://example.com:" so `link_error` rejects it as OPEN_INVALID instead of scheme refusal.
    let port_ok = port.is_none_or(|p| p.bytes().all(|b| b.is_ascii_digit()));
    if !local && real && domain_re().is_match(domain) && port_ok {
        return Some(format!("https://{name}"));
    }
    if scheme_re().is_match(name) {
        return Some(name.to_string());
    }
    None
}

fn has_bad_percent_or_ws(s: &str) -> bool {
    let bytes = s.as_bytes();
    for (i, &b) in bytes.iter().enumerate() {
        if b.is_ascii_whitespace() || matches!(b, b'\\' | b'"' | b'<' | b'>') {
            return true;
        }
        if b == b'%' {
            if i + 2 >= bytes.len()
                || !bytes[i + 1].is_ascii_hexdigit()
                || !bytes[i + 2].is_ascii_hexdigit()
            {
                return true;
            }
        }
    }
    false
}

fn is_printable_unquoted(s: &str) -> bool {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(h), Some(l)) = (hex_nibble(bytes[i + 1]), hex_nibble(bytes[i + 2])) {
                out.push((h << 4) | l);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    let decoded = String::from_utf8_lossy(&out);
    decoded.chars().all(|c| !c.is_control())
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Validate explicit URL schemes (`open_links.py:link_error`). Returns `None` if valid or plain app name.
pub fn link_error(raw_name: &str) -> Option<&'static str> {
    let name = raw_name.trim();
    if !scheme_re().is_match(name) {
        return None;
    }
    let (scheme_raw, after_colon) = name.split_once(':')?;
    let scheme = scheme_raw.to_lowercase();
    if !matches!(scheme.as_str(), "http" | "https" | "mailto") {
        return Some(OPEN_REFUSED);
    }
    if has_bad_percent_or_ws(name) || !is_printable_unquoted(name) {
        return Some(OPEN_INVALID);
    }
    if scheme == "mailto" {
        if after_colon.starts_with("//") || name.contains('#') {
            return Some(OPEN_INVALID);
        }
        let (path, query) = match after_colon.split_once('?') {
            Some((p, q)) => (p, Some(q)),
            None => (after_colon, None),
        };
        if !mailto_addr_re().is_match(path) {
            return Some(OPEN_INVALID);
        }
        if let Some(q) = query.filter(|q| !q.is_empty()) {
            for field in q.split('&') {
                let Some((k, _)) = field.split_once('=') else {
                    return Some(OPEN_INVALID);
                };
                if !matches!(k.to_lowercase().as_str(), "subject" | "body") {
                    return Some(OPEN_INVALID);
                }
            }
        }
        return None;
    }
    // http / https
    let Some(rest) = after_colon.strip_prefix("//") else {
        return Some(OPEN_INVALID);
    };
    let netloc = rest.split(['/', '?', '#']).next().unwrap_or("");
    if netloc.is_empty()
        || netloc.contains('@')
        || netloc.contains('%')
        || netloc.ends_with(':')
    {
        return Some(OPEN_INVALID);
    }
    let (host, port_opt) = if netloc.starts_with('[') {
        let Some(end_b) = netloc.find(']') else {
            return Some(OPEN_INVALID);
        };
        let h = &netloc[1..end_b];
        let tail = &netloc[end_b + 1..];
        if tail.is_empty() {
            (h, None)
        } else if let Some(p) = tail.strip_prefix(':') {
            (h, Some(p))
        } else {
            return Some(OPEN_INVALID);
        }
    } else if let Some((h, p)) = netloc.rsplit_once(':') {
        (h, Some(p))
    } else {
        (netloc, None)
    };
    if host.is_empty() {
        return Some(OPEN_INVALID);
    }
    if let Some(port_s) = port_opt {
        let Ok(port) = port_s.parse::<u16>() else {
            return Some(OPEN_INVALID);
        };
        if port == 0 {
            return Some(OPEN_INVALID);
        }
    }
    None
}

pub fn is_browser(app: Option<&str>) -> bool {
    let Some(raw) = app else {
        return false;
    };
    let trimmed = raw.trim().to_lowercase();
    let name = trimmed.strip_suffix(".exe").unwrap_or(&trimmed).trim();
    const BROWSER_NAMES: &[&str] = &[
        "chrome",
        "msedge",
        "edge",
        "arc",
        "orion",
        "zen",
        "zen browser",
        "duckduckgo",
        "librewolf",
        "tor browser",
        "mullvad browser",
        "waterfox",
        "floorp",
        "vivaldi",
        "sigmaos",
        "dia",
        "comet",
        "thorium",
        "yandex",
        "whale",
        "naver whale",
        "epiphany",
        "gnome web",
        "konqueror",
    ];
    if BROWSER_NAMES.contains(&name) {
        return true;
    }
    static FAM_RE: OnceLock<Regex> = OnceLock::new();
    let re = FAM_RE.get_or_init(|| {
        Regex::new(
            r"^(?:google\s+chrome|chromium|microsoft\s+edge|mozilla\s+firefox|firefox|safari|brave(?:\s+browser)?|opera)(?:\s.*)?$",
        )
        .unwrap()
    });
    re.is_match(name)
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct InstantIntent {
    pub kind: String,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub keys: Vec<String>,
    #[serde(default)]
    pub dx: i32,
    #[serde(default)]
    pub dy: i32,
    #[serde(default = "default_left")]
    pub button: String,
    #[serde(default = "default_one")]
    pub count: u32,
    #[serde(default = "default_scale")]
    pub scale: f64,
    #[serde(default)]
    pub pages: f64,
}

fn default_left() -> String {
    "left".to_string()
}
fn default_one() -> u32 {
    1
}
fn default_scale() -> f64 {
    1.0
}

impl InstantIntent {
    fn of(kind: &str) -> Self {
        Self {
            kind: kind.to_string(),
            text: String::new(),
            keys: Vec::new(),
            dx: 0,
            dy: 0,
            button: "left".to_string(),
            count: 1,
            scale: 1.0,
            pages: 0.0,
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct InstantMatchContext<'a> {
    pub last_scroll: Option<(f64, i32, i32)>,
    pub now_s: Option<f64>,
    pub platform: Option<&'a str>,
    pub app: Option<&'a str>,
}

fn resolve_platform(platform: Option<&str>) -> Result<&'static str> {
    match platform {
        Some("windows") => Ok("windows"),
        Some("linux") => Ok("linux"),
        Some("macos") => Ok("macos"),
        None => {
            if cfg!(target_os = "windows") {
                Ok("windows")
            } else if cfg!(target_os = "linux") {
                Ok("linux")
            } else {
                Ok("macos")
            }
        }
        Some(other) => Err(RouterError::new(
            RouterErrorCode::InstantCommandError,
            "unknown_platform",
            format!("unknown platform '{other}'"),
        )),
    }
}

fn shortcut_keys(name: &str, platform: &'static str) -> Vec<String> {
    let mac = platform == "macos";
    match name {
        "back" => {
            if mac {
                vec!["cmd".into(), "[".into()]
            } else {
                vec!["alt".into(), "left".into()]
            }
        }
        "forward" => {
            if mac {
                vec!["cmd".into(), "]".into()]
            } else {
                vec!["alt".into(), "right".into()]
            }
        }
        _ => {
            let key = match name {
                "find" => "f",
                "reload" => "r",
                "new_tab" => "t",
                "undo" => "z",
                _ => "z",
            };
            vec![(if mac { "cmd" } else { "control" }).into(), key.into()]
        }
    }
}

fn is_known_key(k: &str) -> bool {
    if k.len() == 1 {
        let b = k.as_bytes()[0];
        if b.is_ascii_lowercase()
            || b.is_ascii_digit()
            || matches!(
                b,
                b'=' | b'+' | b'-' | b']' | b'[' | b'\'' | b';' | b'\\' | b',' | b'/' | b'.' | b'`'
            )
        {
            return true;
        }
    }
    matches!(
        k,
        "cmd"
            | "ctrl"
            | "control"
            | "alt"
            | "option"
            | "shift"
            | "fn"
            | "rightcmd"
            | "rightshift"
            | "rightoption"
            | "rightcontrol"
            | "enter"
            | "return"
            | "tab"
            | "space"
            | "delete"
            | "backspace"
            | "forwarddelete"
            | "escape"
            | "home"
            | "end"
            | "pageup"
            | "pagedown"
            | "left"
            | "right"
            | "up"
            | "down"
            | "help"
            | "capslock"
            | "volumeup"
            | "volumedown"
            | "mute"
            | "f1"
            | "f2"
            | "f3"
            | "f4"
            | "f5"
            | "f6"
            | "f7"
            | "f8"
            | "f9"
            | "f10"
            | "f11"
            | "f12"
    )
}

fn parse_instant_combo(raw: &str) -> Option<Vec<String>> {
    let parts: Vec<String> = raw
        .split('+')
        .map(|p| p.trim().to_lowercase())
        .filter(|p| !p.is_empty())
        .collect();
    if parts.is_empty() {
        return None;
    }
    let mut norm = Vec::with_capacity(parts.len());
    for p in parts {
        let mapped = match p.as_str() {
            "return" | "ret" => "enter",
            "esc" => "escape",
            "del" => "delete",
            "bs" | "bksp" => "backspace",
            "ctl" | "control" => "ctrl",
            "command" | "meta" | "super" | "win" => "cmd",
            "option" | "opt" => "alt",
            "spacebar" => "space",
            "pgup" | "page_up" => "pageup",
            "pgdn" | "page_down" => "pagedown",
            "arrowleft" => "left",
            "arrowright" => "right",
            "arrowup" => "up",
            "arrowdown" => "down",
            "minus" => "-",
            "equal" | "equals" => "=",
            "plus" => "+",
            "comma" => ",",
            "period" => ".",
            "slash" => "/",
            "backslash" => "\\",
            "semicolon" => ";",
            "quote" => "'",
            "backtick" | "grave" => "`",
            other => other,
        };
        if !is_known_key(mapped) {
            return None;
        }
        norm.push(mapped.to_string());
    }
    Some(norm)
}

fn extract_quoted(s: &str) -> Option<String> {
    let t = s.trim();
    let chars: Vec<char> = t.chars().collect();
    if chars.len() >= 2 {
        let first = chars[0];
        let last = *chars.last().unwrap();
        if (first == last && matches!(first, '"' | '\'' | '“')) || (first == '“' && last == '”') {
            return Some(chars[1..chars.len() - 1].iter().collect());
        }
    }
    None
}

struct InstantRegexes {
    tasky: Regex,
    article: Regex,
    open_name: Regex,
    polite: Regex,
    please_suffix: Regex,
    open_full: Regex,
    scroll: Regex,
    page_scroll: Regex,
    page_key: Regex,
    another_page: Regex,
    tab: Regex,
    zoom: Regex,
    click: Regex,
    repeat: Regex,
    shortcuts: Vec<(&'static str, Regex)>,
    strip_the_my: Regex,
    strip_app_suffix: Regex,
    strip_folder_suffix: Regex,
    strip_the_prefix: Regex,
    strip_key_suffix: Regex,
}

fn instant_re() -> &'static InstantRegexes {
    static RE: OnceLock<InstantRegexes> = OnceLock::new();
    RE.get_or_init(|| {
        let ci = |pat: &str| RegexBuilder::new(pat).case_insensitive(true).build().unwrap();
        InstantRegexes {
            tasky: ci(r"\b(and|then|in|into|on|onto|to|with|for|from|at|about|after|before|until|so|that|which|if)\b|[,;:!?]"),
            article: ci(r"^(a|an|the|my|some|this|that|new)\b"),
            open_name: Regex::new(r"^[\w .'&+~/\-]+$").unwrap(),
            polite: ci(r"^(?:please\s+|can you\s+|could you\s+)+"),
            please_suffix: ci(r"\splease[.!]*$"),
            open_full: ci(r"^open\s+(.+)$"),
            scroll: ci(r"^scroll\s+(up|down)(?:\s+(?:by\s+)?(\d{1,3})(?:\s+(?:times|notches|steps|lines))?|\s+(a\s+(?:little\s+)?bit|a\s+little|a\s+lot|more))?$"),
            page_scroll: ci(r"^(?:scroll|go|move)\s+(up|down)\s+(?:by\s+)?(?:(half)\s+(?:a\s+|of\s+a\s+)?|(a|one|two|three|four|five|\d{1,2})\s+(?:full\s+|whole\s+|entire\s+)?)(?:page|screen)s?$"),
            page_key: ci(r"^page\s+(up|down)$"),
            another_page: ci(r"^(?:another|one\s+more|next)\s+(?:full\s+)?(?:page|screen)$|^another(?:\s+one)?$"),
            tab: ci(r"^(?:(?:go|switch)\s+to\s+)?(?:the\s+)?(next|previous|prev)\s+tab$"),
            zoom: ci(r"^zoom\s+(in|out)$"),
            click: ci(r"^(?:(double|right)[\s\-]+)?click(?:\s+(?:here|there|it|that))?$"),
            repeat: ci(r"^(?:(again|once\s+more|one\s+more\s+time|keep\s+going|keep\s+scrolling|scroll\s+more|more)|((?:a\s+)?(?:little|tiny|bit|wee)(?:\s+bit)?\s+more))$"),
            shortcuts: vec![
                ("find", ci(r"^(?:find|find\s+(?:on|in)\s+(?:this\s+|the\s+)?page|(?:open|show)\s+(?:the\s+)?find(?:\s+bar)?|search\s+(?:on\s+)?(?:this|the)\s+page|abr[ea]\s+(?:la\s+)?barra\s+de\s+b[uú]squeda|buscar\s+en\s+(?:la|esta)\s+p[aá]gina)$")),
                ("back", ci(r"^(?:(?:go\s+)?back|go\s+back\s+a\s+page|(?:ir\s+)?atr[aá]s|vuelve\s+atr[aá]s|volver(?:\s+atr[aá]s)?|regresar)$")),
                ("forward", ci(r"^(?:go\s+forward|(?:ir\s+)?adelante|avanzar)$")),
                ("reload", ci(r"^(?:(?:reload|refresh)(?:\s+(?:the|this)\s+page)?|(?:recarga|recargar|actualiza|actualizar)(?:\s+(?:la|esta)\s+p[aá]gina)?)$")),
                ("new_tab", ci(r"^(?:(?:open\s+)?(?:a\s+)?new\s+tab|(?:abr[ea]\s+)?(?:una\s+)?nueva\s+pesta[nñ]a)$")),
                ("undo", ci(r"^(?:undo(?:\s+(?:that|it|this))?|deshac(?:er|e)(?:\s+eso)?)$")),
            ],
            strip_the_my: ci(r"^(?:the|my)\s+"),
            strip_app_suffix: ci(r"\s(?:app|application)$"),
            strip_folder_suffix: ci(r"\sfolder$"),
            strip_the_prefix: ci(r"^the\s+"),
            strip_key_suffix: ci(r"\s(?:key|keys)$"),
        }
    })
}

/// Match an instant command (`instant.py:match` parity).
/// Returns `Err` on unknown `platform`, `Ok(None)` when the request should go to a model.
pub fn match_instant(text: &str, ctx: &InstantMatchContext<'_>) -> Result<Option<InstantIntent>> {
    let resolved_platform = resolve_platform(ctx.platform)?;
    if text.trim().contains('\n') || text.chars().count() > MAX_TYPE_CHARS + 16 {
        return Ok(None);
    }
    let rx = instant_re();
    let mut request = rx.polite.replace(text.trim(), "").into_owned();
    if let Some(m) = rx.please_suffix.find(&request) {
        let prefix = request[..m.start()].trim_end();
        request = prefix.strip_suffix(',').unwrap_or(prefix).to_string();
    }

    if let Some(caps) = rx.open_full.captures(&request) {
        if let Some(rest) = caps.get(1).map(|m| m.as_str()) {
            let quoted = extract_quoted(rest);
            if quoted.is_some() || !rest.chars().any(char::is_whitespace) {
                let target = quoted.as_deref().unwrap_or(rest);
                let mut link = instant_link(target);
                if quoted.is_none()
                    && rest.ends_with('.')
                    && !rest.chars().any(|c| matches!(c, '/' | '#' | '?'))
                    && link.as_deref().is_none_or(|l| !l.starts_with("https://"))
                {
                    if let Some(retry) = instant_link(&rest[..rest.len() - 1]) {
                        if retry.starts_with("https://") {
                            link = Some(retry);
                        }
                    }
                }
                if let Some(l) = link {
                    let mut intent = InstantIntent::of("open");
                    intent.text = l;
                    return Ok(Some(intent));
                }
            }
        }
    }

    let s = request
        .replace('’', "'")
        .trim_end_matches([' ', '.', '!'])
        .trim()
        .to_string();
    if s.is_empty() {
        return Ok(None);
    }
    let low = s.to_lowercase();

    // Split verb on any whitespace
    let mut split_idx = None;
    for (i, c) in s.char_indices() {
        if c.is_whitespace() {
            split_idx = Some(i);
            break;
        }
    }
    let (verb, rest) = match split_idx {
        Some(idx) => (s[..idx].to_lowercase(), s[idx..].trim()),
        None => (s.to_lowercase(), ""),
    };

    if !s.chars().any(|c| matches!(c, '"' | '\'' | '“' | '”' | '‘' | '«' | '»')) {
        let nfc: String = low.nfc().collect();
        let cleaned = nfc.trim_start_matches(['¡', '¿']).trim();
        for (name, pat) in &rx.shortcuts {
            if pat.is_match(cleaned) {
                let browser_only = matches!(*name, "find" | "back" | "forward" | "reload" | "new_tab");
                if browser_only && !is_browser(ctx.app) {
                    return Ok(None);
                }
                let mut intent = InstantIntent::of("press");
                intent.keys = shortcut_keys(name, resolved_platform);
                return Ok(Some(intent));
            }
        }
    }

    if verb == "type" && !rest.is_empty() {
        let body = if let Some(q) = extract_quoted(rest) {
            q
        } else {
            if rx.article.is_match(rest) || rx.tasky.is_match(rest) {
                return Ok(None);
            }
            rest.to_string()
        };
        if body.is_empty()
            || body.chars().count() > MAX_TYPE_CHARS
            || body.contains('\n')
            || body.chars().any(|c| c.is_control())
        {
            return Ok(None);
        }
        let mut intent = InstantIntent::of("type");
        intent.text = body;
        return Ok(Some(intent));
    }

    if verb == "open" && !rest.is_empty() {
        let n1 = rx.strip_the_my.replace(rest, "");
        let n2 = rx.strip_app_suffix.replace(n1.trim(), "");
        let name = rx.strip_folder_suffix.replace(n2.trim(), "").trim().to_string();
        let nlow = name.to_lowercase();
        if name.is_empty()
            || name.chars().count() > MAX_OPEN_CHARS
            || name.split_whitespace().count() > 4
            || !rx.open_name.is_match(&name)
            || rx.article.is_match(&name)
            || rx.tasky.is_match(&name)
            || matches!(
                nlow.as_str(),
                "tab" | "window" | "it" | "this" | "that" | "up" | "a new tab" | "new tab"
            )
        {
            return Ok(None);
        }
        let mut intent = InstantIntent::of("open");
        intent.text = name;
        return Ok(Some(intent));
    }

    if let Some(caps) = rx.scroll.captures(&low) {
        let dir = caps.get(1).map(|m| m.as_str()).unwrap_or("down");
        let sign = if dir == "down" { 1 } else { -1 };
        let mut notches = DEFAULT_NOTCHES;
        if let Some(num_m) = caps.get(2) {
            let Ok(parsed_n) = num_m.as_str().parse::<i32>() else {
                return Ok(None);
            };
            notches = parsed_n;
            if !(1..=MAX_NOTCHES).contains(&notches) {
                return Ok(None);
            }
        } else if let Some(word_m) = caps.get(3) {
            let word = word_m.as_str();
            notches = if word.contains("lot") {
                8
            } else if word == "more" {
                DEFAULT_NOTCHES
            } else {
                1
            };
        }
        let mut intent = InstantIntent::of("scroll");
        intent.dy = sign * notches * NOTCH_PX;
        return Ok(Some(intent));
    }

    if let Some(caps) = rx.page_scroll.captures(&low) {
        let dir = caps.get(1).map(|m| m.as_str()).unwrap_or("down");
        let sign = if dir == "down" { 1.0 } else { -1.0 };
        let mut intent = InstantIntent::of("scroll");
        if caps.get(2).is_some() {
            intent.pages = sign * 0.5;
            return Ok(Some(intent));
        }
        let raw_n = caps.get(3).map(|m| m.as_str()).unwrap_or("");
        let n: i32 = match raw_n {
            "a" | "one" => 1,
            "two" => 2,
            "three" => 3,
            "four" => 4,
            "five" => 5,
            other => match other.parse() {
                Ok(v) => v,
                Err(_) => return Ok(None),
            },
        };
        if !(1..=MAX_PAGES).contains(&n) {
            return Ok(None);
        }
        intent.pages = sign * (n as f64);
        return Ok(Some(intent));
    }

    if let Some(caps) = rx.page_key.captures(&low) {
        let mut intent = InstantIntent::of("scroll");
        intent.pages = if caps.get(1).map(|m| m.as_str()) == Some("down") {
            1.0
        } else {
            -1.0
        };
        return Ok(Some(intent));
    }

    if rx.another_page.is_match(&low) {
        if let (Some((t, dx, dy)), Some(now)) = (ctx.last_scroll, ctx.now_s) {
            if (now - t) >= 0.0 && (now - t) <= REPEAT_WINDOW_S && (dx != 0 || dy != 0) {
                let mut intent = InstantIntent::of("repeat");
                intent.dx = dx;
                intent.dy = dy;
                return Ok(Some(intent));
            }
        }
        if low.starts_with("another") && !low.contains("page") && !low.contains("screen") {
            return Ok(None);
        }
        let mut intent = InstantIntent::of("scroll");
        intent.pages = 1.0;
        return Ok(Some(intent));
    }

    if let Some(caps) = rx.tab.captures(&low) {
        let mut intent = InstantIntent::of("press");
        intent.keys = if caps.get(1).map(|m| m.as_str()) == Some("next") {
            vec!["control".into(), "tab".into()]
        } else {
            vec!["control".into(), "shift".into(), "tab".into()]
        };
        return Ok(Some(intent));
    }

    if let Some(caps) = rx.zoom.captures(&low) {
        let shortcut = if resolved_platform == "macos" {
            "cmd"
        } else {
            "control"
        };
        let mut intent = InstantIntent::of("press");
        intent.keys = vec![
            shortcut.into(),
            (if caps.get(1).map(|m| m.as_str()) == Some("in") {
                "="
            } else {
                "-"
            })
            .into(),
        ];
        return Ok(Some(intent));
    }

    if verb == "press" && !rest.is_empty() {
        let c1 = rx.strip_the_prefix.replace(rest, "");
        let chord = rx.strip_key_suffix.replace(&c1, "").trim().to_string();
        let replaced = chord.replace('+', " ");
        let tok_words: Vec<&str> = replaced.split_whitespace().collect();
        if tok_words.is_empty() || tok_words.len() > 5 {
            return Ok(None);
        }
        let Some(keys) = parse_instant_combo(&tok_words.join("+")) else {
            return Ok(None);
        };
        let mut intent = InstantIntent::of("press");
        intent.keys = keys;
        return Ok(Some(intent));
    }

    if let Some(caps) = rx.click.captures(&low) {
        let mut intent = InstantIntent::of("click");
        match caps.get(1).map(|m| m.as_str()) {
            Some("double") => intent.count = 2,
            Some("right") => intent.button = "right".to_string(),
            _ => {}
        }
        return Ok(Some(intent));
    }

    if let Some(caps) = rx.repeat.captures(&low) {
        if let (Some((t, dx, dy)), Some(now)) = (ctx.last_scroll, ctx.now_s) {
            if (now - t) >= 0.0 && (now - t) <= REPEAT_WINDOW_S && (dx != 0 || dy != 0) {
                let mut intent = InstantIntent::of("repeat");
                intent.dx = dx;
                intent.dy = dy;
                intent.scale = if caps.get(2).is_some() { 0.5 } else { 1.0 };
                return Ok(Some(intent));
            }
        }
    }
    Ok(None)
}

fn quote_command_arg(text: &str) -> String {
    let escaped = text
        .replace('\\', "\\\\")
        .replace('"', "\\\"")
        .replace('\n', "\\n")
        .replace('\t', "\\t");
    format!("\"{escaped}\"")
}

fn scaled_delta(v: i32, k: f64) -> i32 {
    if v == 0 {
        return 0;
    }
    let mag = ((v.unsigned_abs() as f64) * k).round().max(40.0) as i32;
    if v < 0 { -mag } else { mag }
}

/// Convert a matched `InstantIntent` into executable command lines (`instant.py:plan` parity).
pub fn plan_instant(
    intent: &InstantIntent,
    width: i32,
    height: i32,
    pointer: Option<(i32, i32)>,
) -> Result<Vec<String>> {
    if width <= 0 || height <= 0 {
        return Err(RouterError::new(
            RouterErrorCode::NoScreenFrame,
            "no_screen_frame",
            "no screen frame yet",
        ));
    }
    let valid_ptr = pointer.filter(|&(px, py)| px >= 0 && px < width && py >= 0 && py < height);
    let (x, y) = valid_ptr.unwrap_or((width / 2, height / 2));

    match intent.kind.as_str() {
        "scroll" => {
            let dy = if intent.pages != 0.0 {
                let mag = (intent.pages.abs() * (height as f64) * PAGE_FRACTION)
                    .round()
                    .max(NOTCH_PX as f64) as i32;
                if intent.pages < 0.0 { -mag } else { mag }
            } else {
                intent.dy
            };
            Ok(vec![format!("scroll {x} {y} {} {dy}", intent.dx)])
        }
        "repeat" => Ok(vec![format!(
            "scroll {x} {y} {} {}",
            scaled_delta(intent.dx, intent.scale),
            scaled_delta(intent.dy, intent.scale)
        )]),
        "press" => Ok(vec![format!("press {}", intent.keys.join("+"))]),
        "type" => Ok(vec![format!("type {}", quote_command_arg(&intent.text))]),
        "open" => {
            if let Some(err) = link_error(&intent.text) {
                let code = if err == OPEN_REFUSED {
                    RouterErrorCode::OpenSchemeRefused
                } else {
                    RouterErrorCode::OpenInvalidUrl
                };
                return Err(RouterError::new(code, "open_link_error", err));
            }
            if intent.text.chars().count() > MAX_LINK_CHARS {
                return Err(RouterError::new(
                    RouterErrorCode::OpenInvalidUrl,
                    "open_link_too_long",
                    format!("open address exceeds {MAX_LINK_CHARS} characters"),
                ));
            }
            Ok(vec![format!("open {}", quote_command_arg(&intent.text))])
        }
        "click" => {
            if valid_ptr.is_none() {
                return Err(RouterError::new(
                    RouterErrorCode::PointerRequired,
                    "pointer_required",
                    "Point at what to click, then hold the talk keys and say “click”: the pointer is not over the visible screen.",
                ));
            }
            if intent.count == 2 {
                Ok(vec![format!("double {x} {y}")])
            } else if intent.button == "right" {
                Ok(vec![format!("click {x} {y} right")])
            } else {
                Ok(vec![format!("click {x} {y}")])
            }
        }
        other => Err(RouterError::new(
            RouterErrorCode::InstantCommandError,
            "unknown_instant_kind",
            format!("unknown instant command '{other}'"),
        )),
    }
}

/// Global Quartz point -> frame pixel coordinates (`instant.py:pointer_in_frame` parity).
pub fn pointer_in_frame(
    gx: f64,
    gy: f64,
    frame_width: u32,
    frame_height: u32,
    origin_x: f64,
    origin_y: f64,
    width_pt: f64,
    height_pt: f64,
) -> Option<(u32, u32)> {
    if !gx.is_finite()
        || !gy.is_finite()
        || !origin_x.is_finite()
        || !origin_y.is_finite()
        || !width_pt.is_finite()
        || !height_pt.is_finite()
        || width_pt <= 0.0
        || height_pt <= 0.0
    {
        return None;
    }
    let lx = gx - origin_x;
    let ly = gy - origin_y;
    if !(0.0 <= lx && lx < width_pt && 0.0 <= ly && ly < height_pt) {
        return None;
    }
    Some((
        (lx * (frame_width as f64) / width_pt).floor() as u32,
        (ly * (frame_height as f64) / height_pt).floor() as u32,
    ))
}

/// Global Quartz point -> frame pixel coordinates reading `frame_meta["region"]` `[x, y, w, h]`
/// first, else `displays[frame_meta["display"]]` (`instant.py:pointer_in_frame` full parity).
pub fn pointer_in_frame_meta(
    gx: f64,
    gy: f64,
    frame_width: u32,
    frame_height: u32,
    frame_meta: &serde_json::Value,
    displays: &serde_json::Value,
) -> Option<(u32, u32)> {
    if !gx.is_finite() || !gy.is_finite() {
        return None;
    }
    if let Some(region) = frame_meta.get("region").and_then(|v| v.as_array()) {
        if region.len() == 4 {
            let ox = region[0].as_f64()?;
            let oy = region[1].as_f64()?;
            let w_pt = region[2].as_f64()?;
            let h_pt = region[3].as_f64()?;
            return pointer_in_frame(gx, gy, frame_width, frame_height, ox, oy, w_pt, h_pt);
        }
    }
    let disp_key = frame_meta.get("display").and_then(|v| {
        v.as_str()
            .map(String::from)
            .or_else(|| v.as_i64().map(|n| n.to_string()))
    })?;
    let d = displays.get(&disp_key)?;
    let origin = d.get("origin")?.as_array()?;
    if origin.len() < 2 {
        return None;
    }
    let ox = origin[0].as_f64()?;
    let oy = origin[1].as_f64()?;
    let w_pt = d.get("width_pt")?.as_f64()?;
    let h_pt = d.get("height_pt")?.as_f64()?;
    pointer_in_frame(gx, gy, frame_width, frame_height, ox, oy, w_pt, h_pt)
}
