//! Shell obfuscation normalization and hard deny/ask pattern evaluation
//! matching `judge-a-shell-command-before-it-runs/do-work/shell_text.py`.

use fancy_regex::Regex as FancyRegex;
use regex::{Regex, RegexBuilder};
use serde::Deserialize;
use std::collections::{HashMap, HashSet};
use std::sync::{Mutex, OnceLock};
use unicode_general_category::{get_general_category, GeneralCategory};

const SHELL_PATTERNS_JSON: &str = include_str!("../../../read-data/shell-patterns.json");

#[derive(Deserialize)]
struct PatternEntry {
    source: String,
    flags: u32,
}

#[derive(Deserialize)]
struct PatternsFile {
    patterns: HashMap<String, PatternEntry>,
    texts: HashMap<String, String>,
}

fn patterns_data() -> &'static PatternsFile {
    static DATA: OnceLock<PatternsFile> = OnceLock::new();
    DATA.get_or_init(|| {
        serde_json::from_str::<PatternsFile>(SHELL_PATTERNS_JSON)
            .expect("shipped read-data/shell-patterns.json must parse")
    })
}

/// Rewrite Python 3.11 possessive quantifiers (`*+`, `++`, `?+`, `{m,n}+`) into
/// atomic groups `(?>...)` supported by `fancy-regex`.
fn rewrite_possessive(src: &str, verbose: bool) -> String {
    let chars: Vec<char> = src.chars().collect();
    let n = chars.len();
    // Each stack frame holds completed tokens in the current group.
    let mut stack: Vec<(String, Vec<String>)> = vec![(String::new(), Vec::new())];
    let mut i = 0;

    while i < n {
        let c = chars[i];
        if verbose && c == '#' {
            let start = i;
            while i < n && chars[i] != '\n' {
                i += 1;
            }
            let comment: String = chars[start..i].iter().collect();
            stack.last_mut().unwrap().1.push(comment);
            continue;
        }
        if verbose && c.is_whitespace() {
            stack.last_mut().unwrap().1.push(c.to_string());
            i += 1;
            continue;
        }
        if c == '\\' {
            let start = i;
            i += 1;
            if i < n {
                match chars[i] {
                    'u' if i + 4 < n => i += 5,
                    'U' if i + 8 < n => i += 9,
                    'x' if i + 2 < n => i += 3,
                    _ => i += 1,
                }
            }
            let tok: String = chars[start..i].iter().collect();
            stack.last_mut().unwrap().1.push(tok);
            continue;
        }
        if c == '[' {
            let start = i;
            i += 1;
            if i < n && chars[i] == '^' {
                i += 1;
            }
            if i < n && chars[i] == ']' {
                i += 1;
            }
            while i < n && chars[i] != ']' {
                if chars[i] == '\\' && i + 1 < n {
                    i += 2;
                } else {
                    i += 1;
                }
            }
            if i < n && chars[i] == ']' {
                i += 1;
            }
            let tok: String = chars[start..i].iter().collect();
            stack.last_mut().unwrap().1.push(tok);
            continue;
        }
        if c == '(' {
            let mut prefix = String::from("(");
            i += 1;
            if i < n && chars[i] == '?' {
                prefix.push('?');
                i += 1;
                if i < n {
                    if chars[i] == '<' && i + 1 < n && (chars[i + 1] == '=' || chars[i + 1] == '!') {
                        prefix.push(chars[i]);
                        prefix.push(chars[i + 1]);
                        i += 2;
                    } else if matches!(chars[i], ':' | '=' | '!' | '>') {
                        prefix.push(chars[i]);
                        i += 1;
                    } else {
                        while i < n && chars[i] != ':' && chars[i] != ')' {
                            prefix.push(chars[i]);
                            i += 1;
                        }
                        if i < n && chars[i] == ':' {
                            prefix.push(':');
                            i += 1;
                        }
                    }
                }
            }
            stack.push((prefix, Vec::new()));
            continue;
        }
        if c == ')' {
            if stack.len() > 1 {
                let (prefix, tokens) = stack.pop().unwrap();
                let mut group = prefix;
                for t in tokens {
                    group.push_str(&t);
                }
                group.push(')');
                stack.last_mut().unwrap().1.push(group);
            } else {
                stack.last_mut().unwrap().1.push(")".to_string());
            }
            i += 1;
            continue;
        }
        // Check for quantifiers: *, +, ?, {m,n}
        if matches!(c, '*' | '+' | '?') {
            if i + 1 < n && chars[i + 1] == '+' {
                // Possessive quantifier! Wrap previous non-trivia token in `(?>tok<q>)`
                let tokens = &mut stack.last_mut().unwrap().1;
                if let Some(atom) = tokens.pop() {
                    tokens.push(format!("(?>{atom}{c})"));
                } else {
                    tokens.push(format!("{c}+"));
                }
                i += 2;
                continue;
            } else if i + 1 < n && chars[i + 1] == '?' {
                let tokens = &mut stack.last_mut().unwrap().1;
                if let Some(atom) = tokens.pop() {
                    tokens.push(format!("{atom}{c}?"));
                } else {
                    tokens.push(format!("{c}?"));
                }
                i += 2;
                continue;
            } else {
                let tokens = &mut stack.last_mut().unwrap().1;
                if let Some(atom) = tokens.pop() {
                    tokens.push(format!("{atom}{c}"));
                } else {
                    tokens.push(c.to_string());
                }
                i += 1;
                continue;
            }
        }
        if c == '{' {
            let mut j = i + 1;
            while j < n && (chars[j].is_ascii_digit() || chars[j] == ',') {
                j += 1;
            }
            if j > i + 1 && j < n && chars[j] == '}' {
                let quant: String = chars[i..=j].iter().collect();
                if j + 1 < n && chars[j + 1] == '+' {
                    let tokens = &mut stack.last_mut().unwrap().1;
                    if let Some(atom) = tokens.pop() {
                        tokens.push(format!("(?>{atom}{quant})"));
                    } else {
                        tokens.push(format!("{quant}+"));
                    }
                    i = j + 2;
                    continue;
                } else if j + 1 < n && chars[j + 1] == '?' {
                    let tokens = &mut stack.last_mut().unwrap().1;
                    if let Some(atom) = tokens.pop() {
                        tokens.push(format!("{atom}{quant}?"));
                    } else {
                        tokens.push(format!("{quant}?"));
                    }
                    i = j + 2;
                    continue;
                } else {
                    let tokens = &mut stack.last_mut().unwrap().1;
                    if let Some(atom) = tokens.pop() {
                        tokens.push(format!("{atom}{quant}"));
                    } else {
                        tokens.push(quant);
                    }
                    i = j + 1;
                    continue;
                }
            }
        }

        stack.last_mut().unwrap().1.push(c.to_string());
        i += 1;
    }

    let mut out = String::with_capacity(src.len() + 64);
    for (prefix, tokens) in stack {
        out.push_str(&prefix);
        for t in tokens {
            out.push_str(&t);
        }
    }
    out
}

fn compile_fancy_named(name: &str) -> FancyRegex {
    let entry = patterns_data()
        .patterns
        .get(name)
        .unwrap_or_else(|| panic!("missing pattern {name}"));
    let ignore_case = (entry.flags & 2) != 0;
    let multiline = (entry.flags & 8) != 0;
    let verbose = (entry.flags & 64) != 0;
    let rewritten = rewrite_possessive(&entry.source, verbose);
    let mut flag_prefix = String::new();
    if ignore_case || multiline || verbose {
        flag_prefix.push_str("(?");
        if ignore_case {
            flag_prefix.push('i');
        }
        if multiline {
            flag_prefix.push('m');
        }
        if verbose {
            flag_prefix.push('x');
        }
        flag_prefix.push(')');
    }
    let full = format!("{flag_prefix}{rewritten}");
    FancyRegex::new(&full).unwrap_or_else(|e| panic!("failed to compile fancy regex {name}: {e}"))
}

fn deny_text_re() -> &'static FancyRegex {
    static RE: OnceLock<FancyRegex> = OnceLock::new();
    RE.get_or_init(|| compile_fancy_named("DENY_TEXT"))
}

fn windows_deny_text_re() -> &'static FancyRegex {
    static RE: OnceLock<FancyRegex> = OnceLock::new();
    RE.get_or_init(|| compile_fancy_named("WINDOWS_DENY_TEXT"))
}

fn windows_deny_anywhere_re() -> &'static FancyRegex {
    static RE: OnceLock<FancyRegex> = OnceLock::new();
    RE.get_or_init(|| compile_fancy_named("WINDOWS_DENY_TEXT_ANYWHERE"))
}

fn windows_ask_text_re() -> &'static FancyRegex {
    static RE: OnceLock<FancyRegex> = OnceLock::new();
    RE.get_or_init(|| compile_fancy_named("WINDOWS_ASK_TEXT"))
}

fn caret_re() -> &'static FancyRegex {
    static RE: OnceLock<FancyRegex> = OnceLock::new();
    RE.get_or_init(|| compile_fancy_named("_CARET"))
}

fn cmd_quote_caret_re() -> &'static FancyRegex {
    static RE: OnceLock<FancyRegex> = OnceLock::new();
    RE.get_or_init(|| compile_fancy_named("_CMD_QUOTE_CARET"))
}

fn freefall_agent_re() -> &'static FancyRegex {
    static RE: OnceLock<FancyRegex> = OnceLock::new();
    RE.get_or_init(|| compile_fancy_named("_FREEFALL_AGENT"))
}

fn checks_off_re() -> &'static FancyRegex {
    static RE: OnceLock<FancyRegex> = OnceLock::new();
    RE.get_or_init(|| compile_fancy_named("_CHECKS_OFF"))
}

fn marks_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        let entry = &patterns_data().patterns["_MARKS"];
        Regex::new(&entry.source).expect("valid _MARKS regex")
    })
}

fn command_end_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        let entry = &patterns_data().patterns["_COMMAND_END"];
        Regex::new(&entry.source).expect("valid _COMMAND_END regex")
    })
}

fn quoted_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        let entry = &patterns_data().patterns["_QUOTED"];
        Regex::new(&entry.source).expect("valid _QUOTED regex")
    })
}

fn continuation_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        let entry = &patterns_data().patterns["_CONTINUATION"];
        Regex::new(&entry.source).expect("valid _CONTINUATION regex")
    })
}

fn ansi_c_v1_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        // Rewritten without possessive quantifiers since standard regex is DFA-linear anyway
        Regex::new(r"\$'((?:[\w./-]|\\x[0-9a-fA-F]{1,2}|\\[0-7]{1,3})*)'")
            .expect("valid _ANSI_C_V1 regex")
    })
}

fn ansi_c_v1_escape_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\\x([0-9a-fA-F]{1,2})|\\([0-7]{1,3})").expect("valid escape"))
}

fn ifs_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\$\{IFS\}|\$IFS").expect("valid IFS"))
}

fn nl_cont_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\\\r?\n").expect("valid nl_cont"))
}

fn single_or_double_word_quote_re() -> &'static FancyRegex {
    static RE: OnceLock<FancyRegex> = OnceLock::new();
    RE.get_or_init(|| FancyRegex::new(r#"(['"])([\w./-]*)\1"#).expect("valid word quote"))
}

fn backslash_alnum_re() -> &'static FancyRegex {
    static RE: OnceLock<FancyRegex> = OnceLock::new();
    RE.get_or_init(|| FancyRegex::new(r"\\(?=[A-Za-z0-9])").expect("valid bs_alnum"))
}

fn word_chars_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| RegexBuilder::new(r"[^\W_]+").unicode(true).build().expect("valid word"))
}

pub fn readings_sep() -> &'static str {
    patterns_data()
        .texts
        .get("READINGS_SEP")
        .map(|s| s.as_str())
        .unwrap_or("\n;\n")
}

// ------------------------------------------------------------------ Line breaks & controls

pub fn is_line_break(ch: char) -> bool {
    matches!(
        ch,
        '\n' | '\r'
            | '\x03'
            | '\x0b'
            | '\x0c'
            | '\x1c'
            | '\x1d'
            | '\x1e'
            | '\u{0085}'
            | '\u{2028}'
            | '\u{2029}'
    )
}

pub fn has_line_break(text: &str) -> bool {
    text.chars().any(is_line_break)
}

pub fn leaves_field_at(text: &str) -> Option<usize> {
    for (idx, ch) in text.char_indices() {
        if !is_line_break(ch) && get_general_category(ch) == GeneralCategory::Control {
            return Some(idx);
        }
    }
    None
}

pub fn tab_then_press(text: &str) -> bool {
    if let Some(byte_idx) = leaves_field_at(text) {
        let rest = &text[byte_idx..];
        rest.contains(' ') || has_line_break(rest)
    } else {
        false
    }
}

pub fn line_after(text: &str) -> Option<&str> {
    let chars: Vec<(usize, char)> = text.char_indices().collect();
    for pos in (0..chars.len()).rev() {
        let (byte_idx, ch) = chars[pos];
        if is_line_break(ch) && !(pos > 0 && chars[pos - 1].1 == '\\') {
            return Some(&text[byte_idx + ch.len_utf8()..]);
        }
    }
    None
}

pub fn join_continuations(text: &str) -> String {
    if !text.contains('\\') {
        return text.to_string();
    }
    let step1 = text.replace("\\\r\n", "");
    continuation_re().replace_all(&step1, "").into_owned()
}

// ------------------------------------------------------------------ ANSI-C $'...' Decoding

fn is_ansi_c_keep(ch: char) -> bool {
    ch.is_alphanumeric() || matches!(ch, '_' | '.' | '/' | '-')
}

enum AnsiEscapeVal {
    Code(u32),
    Literal(String),
}

fn ansi_c_escape(chars: &[char], i: usize) -> (AnsiEscapeVal, usize) {
    let n = chars.len();
    if i + 1 >= n {
        return (AnsiEscapeVal::Literal("\\".to_string()), i + 1);
    }
    let c = chars[i + 1];
    match c {
        'a' => (AnsiEscapeVal::Code(7), i + 2),
        'b' => (AnsiEscapeVal::Code(8), i + 2),
        'e' | 'E' => (AnsiEscapeVal::Code(27), i + 2),
        'f' => (AnsiEscapeVal::Code(12), i + 2),
        'n' => (AnsiEscapeVal::Code(10), i + 2),
        'r' => (AnsiEscapeVal::Code(13), i + 2),
        't' => (AnsiEscapeVal::Code(9), i + 2),
        'v' => (AnsiEscapeVal::Code(11), i + 2),
        '\\' => (AnsiEscapeVal::Code(92), i + 2),
        '\'' => (AnsiEscapeVal::Code(39), i + 2),
        '"' => (AnsiEscapeVal::Code(34), i + 2),
        '?' => (AnsiEscapeVal::Code(63), i + 2),
        'x' | 'u' | 'U' => {
            let most = match c {
                'x' => 2,
                'u' => 4,
                _ => 8,
            };
            let mut j = i + 2;
            while j < n && j - (i + 2) < most && chars[j].is_ascii_hexdigit() {
                j += 1;
            }
            if j > i + 2 {
                let hex: String = chars[i + 2..j].iter().collect();
                let val = u32::from_str_radix(&hex, 16).unwrap_or(0);
                (AnsiEscapeVal::Code(val), j)
            } else {
                (AnsiEscapeVal::Literal(format!("\\{c}")), i + 2)
            }
        }
        '0'..='7' => {
            let mut j = i + 1;
            while j < n && j - (i + 1) < 3 && matches!(chars[j], '0'..='7') {
                j += 1;
            }
            let oct: String = chars[i + 1..j].iter().collect();
            let val = u32::from_str_radix(&oct, 8).unwrap_or(0) & 0xFF;
            (AnsiEscapeVal::Code(val), j)
        }
        'c' if i + 2 < n => {
            let x = chars[i + 2];
            let byte = if x.is_ascii() {
                (x.to_ascii_uppercase() as u8) as u32
            } else {
                let mut buf = [0u8; 4];
                x.encode_utf8(&mut buf);
                buf[0] as u32
            };
            let mut j = i + 3;
            if x == '\\' && j < n && chars[j] == '\\' {
                j += 1;
            }
            (AnsiEscapeVal::Code(byte & 0x1F), j)
        }
        other => (AnsiEscapeVal::Literal(format!("\\{other}")), i + 2),
    }
}

fn ansi_c_char(code: u32) -> Option<char> {
    if code == 0 {
        return Some('\0');
    }
    if code >= 0x8000_0000 {
        return None;
    }
    if code > 0x10_FFFF || (0xD800..=0xDFFF).contains(&code) {
        return Some('_');
    }
    match char::from_u32(code) {
        Some(ch) if is_ansi_c_keep(ch) => Some(ch),
        _ => Some('_'),
    }
}

fn ansi_c_body(chars: &[char], cut: bool) -> String {
    let mut out = String::with_capacity(chars.len());
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == '\\' {
            let (val, next_i) = ansi_c_escape(chars, i);
            i = next_i;
            match val {
                AnsiEscapeVal::Literal(s) => out.push_str(&s),
                AnsiEscapeVal::Code(code) => {
                    if let Some(ch) = ansi_c_char(code) {
                        if ch == '\0' {
                            if cut {
                                break;
                            }
                            out.push('_');
                        } else {
                            out.push(ch);
                        }
                    }
                }
            }
        } else {
            let ch = chars[i];
            i += 1;
            if ch == '\0' {
                if cut {
                    break;
                }
                out.push('_');
            } else {
                out.push(ch);
            }
        }
    }
    out
}

fn is_word_start(ch: char) -> bool {
    matches!(ch, ' ' | '\t' | '\n' | ';' | '&' | '|' | '(' | ')' | '<' | '>')
}

fn is_cmd_sep(ch: char) -> bool {
    matches!(ch, ';' | '&' | '|' | '(' | ')' | '\n')
}

fn is_lead_word(w: &str) -> bool {
    matches!(
        w,
        "if" | "then" | "else" | "elif" | "while" | "until" | "do" | "time" | "-p" | "!" | "{" | "coproc"
    )
}

fn is_end_word(w: &str) -> bool {
    matches!(w, "fi" | "done" | "}" | "]]")
}

fn bare_word(chars: &[char], i: usize, limit: usize) -> String {
    let end = limit.min(i + 9);
    let mut j = i;
    while j < end && !is_word_start(chars[j]) {
        j += 1;
    }
    if j < end || j == limit {
        chars[i..j].iter().collect()
    } else {
        String::new()
    }
}

fn closing_backtick(chars: &[char], i: usize, limit: usize) -> usize {
    let mut j = i + 1;
    while j < limit && chars[j] != '`' {
        j += if chars[j] == '\\' { 2 } else { 1 };
    }
    j.min(limit)
}

fn heredoc_word(chars: &[char], mut i: usize, limit: usize) -> (String, bool, bool, usize) {
    let strip = i < limit && chars[i] == '-';
    if strip {
        i += 1;
    }
    while i < limit && matches!(chars[i], ' ' | '\t') {
        i += 1;
    }
    let mut j = i;
    while j < limit && !chars[j].is_whitespace() && !matches!(chars[j], ';' | '&' | '|' | '(' | ')' | '<' | '>') {
        j += 1;
    }
    let word: String = chars[i..j].iter().collect();
    let quoted = word.chars().any(|ch| matches!(ch, '\'' | '"' | '\\'));
    let delim = word.replace(['\'', '"', '\\'], "");
    (delim, quoted, strip, j)
}

type LineIndex = (HashMap<String, Vec<(usize, usize)>>, HashMap<String, Vec<(usize, usize)>>);

fn build_line_index(chars: &[char]) -> LineIndex {
    let mut exact: HashMap<String, Vec<(usize, usize)>> = HashMap::new();
    let mut tabs: HashMap<String, Vec<(usize, usize)>> = HashMap::new();
    let n = chars.len();
    let mut i = 0;
    loop {
        let mut j = i;
        while j < n && chars[j] != '\n' {
            j += 1;
        }
        let line: String = chars[i..j].iter().collect();
        let trimmed = line.trim_start_matches('\t').to_string();
        exact.entry(line).or_default().push((i, j));
        tabs.entry(trimmed).or_default().push((i, j));
        if j >= n {
            break;
        }
        i = j + 1;
    }
    (exact, tabs)
}

fn heredoc_end(lines: &LineIndex, i: usize, limit: usize, delim: &str, strip: bool) -> (usize, usize) {
    let table = if strip { &lines.1 } else { &lines.0 };
    if let Some(found) = table.get(delim) {
        let idx = found.partition_point(|&(start, _)| start < i);
        if idx < found.len() && found[idx].1 <= limit {
            return found[idx];
        }
    }
    (limit, limit)
}

fn paren_pairs(chars: &[char]) -> HashMap<usize, usize> {
    let mut pairs = HashMap::new();
    let mut opened: Vec<(usize, bool)> = Vec::new();
    let mut in_dq = vec![false];
    let n = chars.len();
    let mut k = 0;
    while k < n {
        let ch = chars[k];
        if ch == '\\' {
            k += 2;
            continue;
        }
        if *in_dq.last().unwrap() {
            if ch == '"' {
                in_dq.pop();
            } else if ch == '$' && k + 1 < n && chars[k + 1] == '(' {
                opened.push((k + 1, true));
                in_dq.push(false);
                k += 2;
                continue;
            }
        } else if ch == '\'' {
            let escapes = k > 0 && chars[k - 1] == '$';
            k += 1;
            while k < n && chars[k] != '\'' {
                k += if escapes && chars[k] == '\\' { 2 } else { 1 };
            }
        } else if ch == '"' {
            in_dq.push(true);
        } else if ch == '(' {
            opened.push((k, false));
        } else if ch == ')' {
            if let Some((o, left_dq)) = opened.pop() {
                pairs.insert(o, k);
                if left_dq {
                    in_dq.pop();
                }
            }
        }
        k += 1;
    }
    pairs
}

fn is_arithmetic(pairs: &HashMap<usize, usize>, i: usize, limit: usize) -> bool {
    if let Some(&inner) = pairs.get(&(i + 1)) {
        pairs.get(&i) == Some(&(inner + 1)) && inner + 1 < limit
    } else {
        false
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum CtxKind {
    Cmd,
    Ar,
    Dq,
    Par,
    Hd,
}

struct Ctx {
    kind: CtxKind,
    closer: char, // '\0', ')', '`'
    depth: usize,
    limit: usize,
    after: usize,
    cases: usize,
    cmd_pos: bool,
    esac_pos: bool,
    fname: bool,
}

fn bash_reading(text: &str, cut: bool, legacy: bool) -> String {
    let chars: Vec<char> = text.chars().collect();
    let n = chars.len();
    let mut out = String::with_capacity(text.len());
    let mut stack = vec![Ctx {
        kind: CtxKind::Cmd,
        closer: '\0',
        depth: 0,
        limit: n,
        after: n,
        cases: 0,
        cmd_pos: true,
        esac_pos: true,
        fname: false,
    }];
    let mut pairs: Option<HashMap<usize, usize>> = None;
    let mut pending: Vec<(String, bool, bool)> = Vec::new();
    let mut lines: Option<LineIndex> = None;
    let mut i = 0;

    loop {
        while stack.len() > 1 && i >= stack.last().unwrap().limit {
            let ctx = stack.pop().unwrap();
            if i < ctx.after {
                for &ch in &chars[i..ctx.after] {
                    out.push(ch);
                }
                i = ctx.after;
            }
        }
        if i >= n {
            break;
        }
        let kind = stack.last().unwrap().kind;
        let closer = stack.last().unwrap().closer;
        let limit = stack.last().unwrap().limit;
        let c = chars[i];

        let (at_cmd, at_esac) = {
            let ctx = stack.last_mut().unwrap();
            if kind == CtxKind::Cmd {
                let prev_cmd = ctx.cmd_pos;
                let prev_esac = ctx.esac_pos;
                if c != ' ' && c != '\t' {
                    let sep = is_cmd_sep(c);
                    ctx.cmd_pos = sep && !(ctx.cases > 0 && (c == ';' || c == '&') && i > 0 && chars[i - 1] == ';');
                    ctx.esac_pos = sep;
                }
                (prev_cmd, prev_esac)
            } else {
                (false, false)
            }
        };

        if c == '\\' {
            let end = (i + 2).min(limit);
            for &ch in &chars[i..end] {
                out.push(ch);
            }
            i = end;
            continue;
        }
        if c == '`' {
            let close = closing_backtick(&chars, i, limit);
            stack.push(Ctx {
                kind: CtxKind::Cmd,
                closer: '`',
                depth: 0,
                limit: close,
                after: (close + 1).min(limit),
                cases: 0,
                cmd_pos: true,
                esac_pos: true,
                fname: false,
            });
            out.push(c);
            i += 1;
            continue;
        }
        if c == '$' && i + 1 < limit {
            let nxt = chars[i + 1];
            if nxt == '$' {
                out.push_str("$$");
                i += 2;
                continue;
            }
            if nxt == '(' && i + 2 < limit && chars[i + 2] == '(' {
                if !legacy && pairs.is_none() {
                    pairs = Some(paren_pairs(&chars));
                }
                let arith = legacy || is_arithmetic(pairs.as_ref().unwrap(), i + 1, limit);
                if arith {
                    stack.push(Ctx {
                        kind: CtxKind::Ar,
                        closer: '\0',
                        depth: 0,
                        limit,
                        after: limit,
                        cases: 0,
                        cmd_pos: false,
                        esac_pos: false,
                        fname: false,
                    });
                    out.push_str("$((");
                    i += 3;
                    continue;
                }
            }
            if nxt == '(' {
                stack.push(Ctx {
                    kind: CtxKind::Cmd,
                    closer: ')',
                    depth: 0,
                    limit,
                    after: limit,
                    cases: 0,
                    cmd_pos: true,
                    esac_pos: true,
                    fname: false,
                });
                out.push_str("$(");
                i += 2;
                continue;
            }
            if nxt == '{' {
                stack.push(Ctx {
                    kind: CtxKind::Par,
                    closer: '\0',
                    depth: 0,
                    limit,
                    after: limit,
                    cases: 0,
                    cmd_pos: false,
                    esac_pos: false,
                    fname: false,
                });
                out.push_str("${");
                i += 2;
                continue;
            }
            if nxt == '\'' && matches!(kind, CtxKind::Cmd | CtxKind::Ar | CtxKind::Par) {
                let mut j = i + 2;
                while j < limit && chars[j] != '\'' {
                    j += if chars[j] == '\\' { 2 } else { 1 };
                }
                if j >= limit {
                    for &ch in &chars[i..limit] {
                        out.push(ch);
                    }
                    i = limit;
                    continue;
                }
                out.push_str(&ansi_c_body(&chars[i + 2..j], cut));
                i = j + 1;
                continue;
            }
            if nxt == '"' && matches!(kind, CtxKind::Cmd | CtxKind::Par) {
                i += 1;
                continue;
            }
        }

        match kind {
            CtxKind::Dq => {
                if c == '"' {
                    stack.pop();
                }
            }
            CtxKind::Par => {
                if c == '}' {
                    stack.pop();
                } else if c == '"' {
                    stack.push(Ctx {
                        kind: CtxKind::Dq,
                        closer: '\0',
                        depth: 0,
                        limit,
                        after: limit,
                        cases: 0,
                        cmd_pos: false,
                        esac_pos: false,
                        fname: false,
                    });
                } else if c == '\'' {
                    let mut j = i + 1;
                    while j < limit && chars[j] != '\'' {
                        j += 1;
                    }
                    let end = if j < limit { j + 1 } else { limit };
                    for &ch in &chars[i..end] {
                        out.push(ch);
                    }
                    i = end;
                    continue;
                }
            }
            CtxKind::Ar => {
                if c == '(' {
                    stack.last_mut().unwrap().depth += 1;
                } else if c == ')' && stack.last().unwrap().depth > 0 {
                    stack.last_mut().unwrap().depth -= 1;
                } else if c == ')' {
                    stack.pop();
                    let end = if i + 1 < limit && chars[i + 1] == ')' {
                        i + 2
                    } else {
                        i + 1
                    };
                    for &ch in &chars[i..end] {
                        out.push(ch);
                    }
                    i = end;
                    continue;
                }
            }
            CtxKind::Hd => {}
            CtxKind::Cmd => {
                if c == '\'' {
                    let mut j = i + 1;
                    while j < limit && chars[j] != '\'' {
                        j += 1;
                    }
                    let end = if j < limit { j + 1 } else { limit };
                    for &ch in &chars[i..end] {
                        out.push(ch);
                    }
                    i = end;
                    continue;
                }
                let word = i == 0 || is_word_start(chars[i - 1]);
                if word && !legacy && !is_word_start(c) {
                    if stack.last().unwrap().fname {
                        let mut j = i;
                        while j < limit && !is_word_start(chars[j]) {
                            j += 1;
                        }
                        for &ch in &chars[i..j] {
                            out.push(ch);
                        }
                        i = j;
                        let ctx = stack.last_mut().unwrap();
                        ctx.cmd_pos = true;
                        ctx.esac_pos = true;
                        ctx.fname = false;
                        continue;
                    }
                    let w = bare_word(&chars, i, limit);
                    let mut reserved: Option<(bool, bool, bool)> = None;
                    let cur_cases = stack.last().unwrap().cases;
                    if at_cmd && is_lead_word(&w) {
                        reserved = Some((true, true, false));
                    } else if at_cmd && w == "function" {
                        reserved = Some((false, false, true));
                    } else if (at_cmd && is_end_word(&w)) || w == "]]" || (w == "in" && cur_cases > 0 && !at_cmd) {
                        reserved = Some((false, true, false));
                    } else if at_esac && w == "esac" {
                        let ctx = stack.last_mut().unwrap();
                        ctx.cases = ctx.cases.saturating_sub(1);
                        reserved = Some((false, true, false));
                    }
                    if let Some((cp, ep, fnm)) = reserved {
                        out.push_str(&w);
                        i += w.chars().count();
                        let ctx = stack.last_mut().unwrap();
                        ctx.cmd_pos = cp;
                        ctx.esac_pos = ep;
                        ctx.fname = fnm;
                        continue;
                    }
                }
                let dparen = word && c == '(' && i + 1 < limit && chars[i + 1] == '(';
                if dparen && !legacy && pairs.is_none() {
                    pairs = Some(paren_pairs(&chars));
                }
                if c == '"' {
                    stack.push(Ctx {
                        kind: CtxKind::Dq,
                        closer: '\0',
                        depth: 0,
                        limit,
                        after: limit,
                        cases: 0,
                        cmd_pos: false,
                        esac_pos: false,
                        fname: false,
                    });
                } else if dparen && (legacy || is_arithmetic(pairs.as_ref().unwrap(), i, limit)) {
                    stack.push(Ctx {
                        kind: CtxKind::Ar,
                        closer: '\0',
                        depth: 0,
                        limit,
                        after: limit,
                        cases: 0,
                        cmd_pos: false,
                        esac_pos: false,
                        fname: false,
                    });
                    out.push_str("((");
                    i += 2;
                    continue;
                } else if c == '(' && closer == ')' {
                    stack.last_mut().unwrap().depth += 1;
                } else if c == ')' && closer == ')' && stack.last().unwrap().depth > 0 {
                    stack.last_mut().unwrap().depth -= 1;
                } else if c == ')' && closer == ')' && stack.last().unwrap().cases == 0 {
                    stack.pop();
                } else if (if legacy { word } else { at_cmd })
                    && i + 4 < limit
                    && chars[i..i + 4] == ['c', 'a', 's', 'e']
                    && chars[i + 4].is_whitespace()
                {
                    stack.last_mut().unwrap().cases += 1;
                } else if legacy
                    && word
                    && i + 4 <= limit
                    && chars[i..i + 4] == ['e', 's', 'a', 'c']
                    && (i + 4 == limit
                        || matches!(chars[i + 4], ' ' | '\t' | '\n' | ';' | '&' | '|' | ')'))
                {
                    let ctx = stack.last_mut().unwrap();
                    ctx.cases = ctx.cases.saturating_sub(1);
                } else if c == '#' && word {
                    let mut j = i;
                    while j < limit && !is_line_break(chars[j]) {
                        j += 1;
                    }
                    for &ch in &chars[i..j] {
                        out.push(ch);
                    }
                    i = j;
                    continue;
                } else if c == '<'
                    && i + 1 < limit
                    && chars[i + 1] == '<'
                    && !(i + 2 < limit && chars[i + 2] == '<')
                {
                    let (delim, quoted, strip, j) = heredoc_word(&chars, i + 2, limit);
                    if !delim.is_empty() {
                        pending.push((delim, quoted, strip));
                    }
                    for &ch in &chars[i..j] {
                        out.push(ch);
                    }
                    i = j;
                    continue;
                } else if c == '\n' && !pending.is_empty() {
                    out.push(c);
                    i += 1;
                    let (delim, quoted, strip) = pending.remove(0);
                    if lines.is_none() {
                        lines = Some(build_line_index(&chars));
                    }
                    let (body_end, line_end) = heredoc_end(lines.as_ref().unwrap(), i, limit, &delim, strip);
                    if quoted {
                        for &ch in &chars[i..line_end] {
                            out.push(ch);
                        }
                        i = line_end;
                    } else {
                        stack.push(Ctx {
                            kind: CtxKind::Hd,
                            closer: '\0',
                            depth: 0,
                            limit: body_end,
                            after: line_end,
                            cases: 0,
                            cmd_pos: false,
                            esac_pos: false,
                            fname: false,
                        });
                    }
                    continue;
                }
            }
        }

        out.push(c);
        i += 1;
    }

    out
}

pub fn ansi_c_strings(text: &str, quotes: bool, cut: bool, legacy: bool) -> String {
    if !text.contains("$'") && !text.contains("$\"") {
        return text.to_string();
    }
    if quotes {
        return bash_reading(text, cut, legacy);
    }
    let chars: Vec<char> = text.chars().collect();
    let n = chars.len();
    let mut out = String::with_capacity(text.len());
    let mut i = 0;
    while i < n {
        let c = chars[i];
        if c == '$' && i + 1 < n {
            if chars[i + 1] == '"' {
                i += 1;
                continue;
            }
            if chars[i + 1] == '\'' {
                let mut j = i + 2;
                while j < n && chars[j] != '\'' {
                    j += if chars[j] == '\\' { 2 } else { 1 };
                }
                if j >= n {
                    for &ch in &chars[i..n] {
                        out.push(ch);
                    }
                    break;
                }
                out.push_str(&ansi_c_body(&chars[i + 2..j], cut));
                i = j + 1;
                continue;
            }
        }
        out.push(c);
        i += 1;
    }
    out
}

pub fn ansi_c_strings_v1(text: &str) -> String {
    if !text.contains("$'") {
        return text.to_string();
    }
    let esc = ansi_c_v1_escape_re();
    ansi_c_v1_re()
        .replace_all(text, |caps: &regex::Captures| {
            let body = caps.get(1).map(|m| m.as_str()).unwrap_or("");
            let decoded = esc.replace_all(body, |ecaps: &regex::Captures| {
                let code = if let Some(h) = ecaps.get(1) {
                    u32::from_str_radix(h.as_str(), 16).unwrap_or(0)
                } else if let Some(o) = ecaps.get(2) {
                    u32::from_str_radix(o.as_str(), 8).unwrap_or(0)
                } else {
                    0
                };
                match char::from_u32(code) {
                    Some('\0') => "\0".to_string(),
                    Some(ch) if is_ansi_c_keep(ch) => ch.to_string(),
                    _ => "_".to_string(),
                }
            });
            decoded.split('\0').next().unwrap_or("").to_string()
        })
        .into_owned()
}

pub fn ansi_c_spells_command(text: &str) -> bool {
    if !text.contains("$'") {
        return false;
    }
    let chars: Vec<char> = text.chars().collect();
    let n = chars.len();
    let mut pos = 0;
    while pos + 1 < n {
        // Find "$'"
        let mut found = None;
        for k in pos..n - 1 {
            if chars[k] == '$' && chars[k + 1] == '\'' {
                found = Some(k);
                break;
            }
        }
        let i = match found {
            Some(idx) => idx,
            None => break,
        };
        let mut j = i + 2;
        while j < n && chars[j] != '\'' {
            if chars[j] != '\\' {
                j += 1;
                continue;
            }
            if j + 1 < n && matches!(chars[j + 1], 'x' | 'u' | 'U' | '0'..='7') {
                let (val, next_j) = ansi_c_escape(&chars, j);
                j = next_j;
                if let AnsiEscapeVal::Code(code) = val {
                    if code < 0x80 && (code as u8 as char).is_ascii_alphanumeric() {
                        return true;
                    }
                }
            } else {
                j += 2;
            }
        }
        pos = j.saturating_sub(1).max(i + 2);
    }
    false
}

pub fn normalize_for_deny(text: &str) -> String {
    let step1 = if text.contains("$IFS") || text.contains("${IFS}") {
        ifs_re().replace_all(text, " ").into_owned()
    } else {
        text.to_string()
    };
    let out = if step1.contains('\\') {
        nl_cont_re().replace_all(&step1, " ").into_owned()
    } else {
        step1
    };

    let has_ansi_c = out.contains("$'") || out.contains("$\"");
    let raw_readings: Vec<String> = if has_ansi_c {
        let mut seen = HashSet::new();
        let mut list = Vec::new();
        let candidates = [
            ansi_c_strings_v1(&out),
            ansi_c_strings(&out, true, true, false),
            ansi_c_strings(&out, true, false, false),
            ansi_c_strings(&out, true, true, true),
            ansi_c_strings(&out, true, false, true),
            ansi_c_strings(&out, false, true, false),
            ansi_c_strings(&out, false, false, false),
        ];
        for c in candidates {
            if seen.insert(c.clone()) {
                list.push(c);
            }
        }
        list
    } else {
        vec![out]
    };

    let mut done_seen = HashSet::new();
    let mut done = Vec::with_capacity(raw_readings.len());
    for r in raw_readings {
        let r1 = if r.contains('\'') || r.contains('"') {
            single_or_double_word_quote_re()
                .replace_all(&r, "$2")
                .into_owned()
        } else {
            r
        };
        let r2 = if r1.contains('\\') {
            backslash_alnum_re().replace_all(&r1, "").into_owned()
        } else {
            r1
        };
        if done_seen.insert(r2.clone()) {
            done.push(r2);
        }
    }
    done.join(readings_sep())
}

// ------------------------------------------------------------------ Deny & Ask Matchers

pub fn matches_deny_text(normalized: &str) -> bool {
    deny_text_re().is_match(normalized).unwrap_or(false)
}

fn strip_carets(text: &str) -> String {
    let step1 = cmd_quote_caret_re().replace_all(text, "$1").into_owned();
    caret_re().replace_all(&step1, "").into_owned()
}

fn windows_search(rx: &FancyRegex, text: &str) -> bool {
    let mut candidates = vec![text.to_string()];
    if marks_re().is_match(text) {
        candidates.push(marks_re().replace_all(text, "").into_owned());
    }
    for t in candidates {
        if rx.is_match(&t).unwrap_or(false) {
            return true;
        }
        if t.contains('^') {
            let uncaret = strip_carets(&t);
            if rx.is_match(&uncaret).unwrap_or(false) {
                return true;
            }
        }
    }
    false
}

fn is_prose_char(ch: char) -> bool {
    matches!(ch, '.' | ',' | '!' | '?' | '\'' | '-' | ':' | '\\' | '/')
}

fn is_not_prose_before_start(w: &str) -> bool {
    matches!(
        w,
        "start"
            | "saps"
            | "start-process"
            | "return"
            | "throw"
            | "exit"
            | "call"
            | "do"
            | "else"
            | "if"
            | "then"
            | "elif"
            | "time"
            | "exec"
            | "nohup"
            | "env"
            | "command"
            | "winpty"
    )
}

fn prose_word_before_start(word: &str) -> bool {
    let has_letter = word
        .chars()
        .any(|ch| ch.is_alphanumeric() && ch != '_' && get_general_category(ch) != GeneralCategory::DecimalNumber);
    let trimmed = word.trim_end_matches(['.', ',', '!', '?', ':', '\'']);
    has_letter && !is_not_prose_before_start(trimmed)
}

pub fn prose_start(text: &str) -> bool {
    let cleaned = marks_re()
        .replace_all(text, "")
        .replace('\u{017f}', "s")
        .replace('\u{212a}', "k");
    if !cleaned
        .chars()
        .all(|ch| ch.is_whitespace() || is_prose_char(ch) || (ch.is_alphanumeric() && ch != '_'))
    {
        return false;
    }
    let low = cleaned.to_lowercase();
    if word_chars_re().find_iter(&low).any(|m| m.as_str() == "if") {
        return false;
    }
    let words: Vec<&str> = low.split_whitespace().collect();
    let mut found = false;
    for (k, &word) in words.iter().enumerate() {
        let mut search_from = 0;
        while let Some(rel) = word[search_from..].find("start") {
            let start_idx = search_from + rel;
            let end_idx = start_idx + 5;
            let prev_ok = start_idx == 0
                || !word[..start_idx]
                    .chars()
                    .next_back()
                    .map(|c| c.is_alphanumeric())
                    .unwrap_or(false);
            let next_ok = end_idx == word.len()
                || !word[end_idx..]
                    .chars()
                    .next()
                    .map(|c| c.is_alphanumeric())
                    .unwrap_or(false);
            if prev_ok && next_ok {
                found = true;
                if start_idx > 0 || k == 0 || !prose_word_before_start(words[k - 1]) {
                    return false;
                }
            }
            search_from = end_idx;
        }
    }
    found
}

pub fn windows_deny(text: &str) -> bool {
    windows_search(windows_deny_text_re(), text)
        || (windows_search(windows_deny_anywhere_re(), text) && !prose_start(text))
}

pub fn windows_asks(text: &str) -> bool {
    windows_search(windows_ask_text_re(), text)
}

fn at_command_position(text: &str, start_byte: usize) -> bool {
    let prefix = &text[..start_byte];
    let chars: Vec<(usize, char)> = prefix.char_indices().collect();
    let mut j = chars.len();
    while j > 0 {
        let ch = chars[j - 1].1;
        if matches!(ch, ' ' | '\t' | '\'' | '"' | '(' | '`') || ch.is_whitespace() {
            j -= 1;
        } else {
            break;
        }
    }
    if j == 0 {
        return true;
    }
    let prev = chars[j - 1].1;
    if matches!(prev, ';' | '&' | '|') || is_line_break(prev) {
        return true;
    }
    if prev == '$' && j < chars.len() && chars[j].1 == '(' {
        return true;
    }
    chars[j..].iter().any(|&(_, ch)| is_line_break(ch))
}

fn nested_agent_re_for(extra_names: &[String]) -> Option<FancyRegex> {
    if extra_names.is_empty() {
        return None;
    }
    let key = extra_names.join("|");
    static CACHE: OnceLock<Mutex<HashMap<String, FancyRegex>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Ok(guard) = cache.lock() {
        if let Some(rx) = guard.get(&key) {
            return Some(rx.clone());
        }
    }
    let entry = &patterns_data().patterns["_FREEFALL_AGENT"];
    let escaped: Vec<String> = extra_names
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .map(regex::escape)
        .collect();
    if escaped.is_empty() {
        return None;
    }
    let alt = format!("(?:freefall|{})", escaped.join("|"));
    let patched_src = entry.source.replace("(?:freefall|freefall)", &alt);
    let verbose = (entry.flags & 64) != 0;
    let rewritten = rewrite_possessive(&patched_src, verbose);
    let full = format!("(?ix){rewritten}");
    if let Ok(compiled) = FancyRegex::new(&full) {
        if let Ok(mut guard) = cache.lock() {
            guard.insert(key, compiled.clone());
        }
        return Some(compiled);
    }
    None
}

pub fn starts_nested_agent(text: &str, extra_agent_names: &[String]) -> Option<&'static str> {
    let custom = nested_agent_re_for(extra_agent_names);
    let agent_re = custom.as_ref().unwrap_or_else(|| freefall_agent_re());
    let norm = normalize_for_deny(text);
    let mut variants = Vec::with_capacity(2);
    for raw in [text, norm.as_str()] {
        let v = continuation_re().replace_all(raw, "").into_owned();
        if !variants.contains(&v) {
            variants.push(v);
        }
    }
    let mut found: Option<&'static str> = None;
    let sep_re = Regex::new(r"[;&|`)]").unwrap();
    for t in &variants {
        let masked = quoted_re()
            .replace_all(t, |caps: &regex::Captures| {
                sep_re.replace_all(caps.get(0).unwrap().as_str(), " ").into_owned()
            })
            .into_owned();
        let mut search_from = 0;
        while let Ok(Some(m)) = agent_re.find_from_pos(t, search_from) {
            let end = command_end_re()
                .find_at(&masked, m.end())
                .map(|em| em.start())
                .unwrap_or(t.len());
            let args = &t[m.end()..end];
            if at_command_position(t, m.start()) && checks_off_re().is_match(args).unwrap_or(false) {
                return Some("deny");
            }
            found = Some("confirm");
            search_from = m.end().max(search_from + 1);
        }
    }
    found
}
