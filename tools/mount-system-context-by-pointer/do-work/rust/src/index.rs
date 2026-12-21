//! Incremental on-demand progressive-disclosure index (`context__search`,
//! `context__read_span`, `context__list_mounts`, and legacy `read_instructions`/`read_skill`).
//!
//! Uses Free Trillion's `<1 ms` BM25 scoring (`k1 = 1.5, b = 0.75`) over redacted lines.

use crate::paths::{truncate_utf8_bytes, truncate_utf8_chars};
use crate::trust::{frame_untrusted_context, is_owner_trusted};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;

/// Markdown heading + 1-based line offset for progressive-disclosure navigation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HeadingOffset {
    pub level: u8,
    pub title: String,
    pub line: usize,
}

/// Indexed, already-redacted mounted document kept in memory for on-demand retrieval.
#[derive(Debug, Clone)]
pub struct IndexedDocument {
    pub mount_id: String,
    pub source_id: String,
    pub title: String,
    pub description: String,
    pub path: PathBuf,
    pub canonical_path: PathBuf,
    pub kind: String,
    pub trust_tier: String,
    pub multihash: String,
    pub raw_bytes: u64,
    pub redaction_count: usize,
    pub headings: Vec<HeadingOffset>,
    pub lines: Vec<String>,
    term_freqs: HashMap<String, usize>,
    doc_len: usize,
}

/// Compact metadata row returned by `context__list_mounts`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MountSummary {
    pub mount_id: String,
    pub source_id: String,
    pub title: String,
    pub description: String,
    pub path: String,
    pub kind: String,
    pub trust_tier: String,
    pub multihash: String,
    pub raw_bytes: u64,
    pub line_count: usize,
    pub headings: Vec<HeadingOffset>,
}

/// Ranked BM25 search hit returned by `context__search`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ContextSearchHit {
    pub mount_id: String,
    pub title: String,
    pub path: String,
    pub kind: String,
    pub trust_tier: String,
    pub multihash: String,
    pub line_start: usize,
    pub line_end: usize,
    pub snippet: String,
    pub score: f64,
}

/// Bounded redacted slice returned by `context__read_span`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContextSpanResult {
    pub ok: bool,
    pub mount_id: String,
    pub title: String,
    pub path: String,
    pub trust_tier: String,
    pub multihash: String,
    pub line_start: usize,
    pub line_end: usize,
    pub total_lines: usize,
    pub truncated: bool,
    pub content: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// Extract markdown `# ...` headings with 1-based line numbers (ignoring fenced code blocks).
pub fn extract_headings(text: &str, max_headings: usize) -> Vec<HeadingOffset> {
    let mut headings = Vec::new();
    let mut in_fence = false;
    for (idx, raw_line) in text.lines().enumerate() {
        let trimmed = raw_line.trim();
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence || !trimmed.starts_with('#') {
            continue;
        }
        let hashes = trimmed.bytes().take_while(|&b| b == b'#').count();
        if hashes == 0 || hashes > 6 {
            continue;
        }
        let rest = trimmed[hashes..].trim();
        if rest.is_empty() {
            continue;
        }
        headings.push(HeadingOffset {
            level: hashes as u8,
            title: truncate_utf8_chars(rest, 80, "…"),
            line: idx + 1,
        });
        if headings.len() >= max_headings {
            break;
        }
    }
    headings
}

fn tokenize(text: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    for ch in text.chars() {
        if ch.is_alphanumeric() || ch == '_' || ch == '-' {
            for lc in ch.to_lowercase() {
                current.push(lc);
            }
        } else if !current.is_empty() {
            if current.len() >= 2 {
                tokens.push(std::mem::take(&mut current));
            } else {
                current.clear();
            }
        }
    }
    if current.len() >= 2 {
        tokens.push(current);
    }
    tokens
}

/// In-memory BM25 + line-span retrieval index over redacted mounted documents.
#[derive(Debug, Clone, Default)]
pub struct ContextIndex {
    docs: BTreeMap<String, IndexedDocument>,
    doc_freq: HashMap<String, usize>,
    avg_doc_len: f64,
}

impl ContextIndex {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn build(entries: Vec<IndexedDocumentInput>) -> Self {
        let mut docs = BTreeMap::new();
        let mut doc_freq: HashMap<String, usize> = HashMap::new();
        let mut total_len = 0usize;

        for input in entries {
            let lines: Vec<String> = input.redacted_text.lines().map(String::from).collect();
            let mut tf: HashMap<String, usize> = HashMap::new();

            // Weight title & headings 3x for crisp BM25 ranking
            for tok in tokenize(&input.title) {
                *tf.entry(tok).or_insert(0) += 3;
            }
            for h in &input.headings {
                for tok in tokenize(&h.title) {
                    *tf.entry(tok).or_insert(0) += 2;
                }
            }
            for tok in tokenize(&input.redacted_text) {
                *tf.entry(tok).or_insert(0) += 1;
            }

            let doc_len: usize = tf.values().sum();
            total_len += doc_len;
            for term in tf.keys() {
                *doc_freq.entry(term.clone()).or_insert(0) += 1;
            }

            let doc = IndexedDocument {
                mount_id: input.mount_id.clone(),
                source_id: input.source_id,
                title: input.title,
                description: input.description,
                path: input.path,
                canonical_path: input.canonical_path,
                kind: input.kind,
                trust_tier: input.trust_tier,
                multihash: input.multihash,
                raw_bytes: input.raw_bytes,
                redaction_count: input.redaction_count,
                headings: input.headings,
                lines,
                term_freqs: tf,
                doc_len,
            };
            docs.insert(input.mount_id, doc);
        }

        let avg_doc_len = if docs.is_empty() {
            1.0
        } else {
            (total_len as f64 / docs.len() as f64).max(1.0)
        };

        Self {
            docs,
            doc_freq,
            avg_doc_len,
        }
    }

    pub fn len(&self) -> usize {
        self.docs.len()
    }

    pub fn is_empty(&self) -> bool {
        self.docs.is_empty()
    }

    /// Implements `context__list_mounts`.
    pub fn list_mounts(&self) -> Vec<MountSummary> {
        self.docs
            .values()
            .map(|d| MountSummary {
                mount_id: d.mount_id.clone(),
                source_id: d.source_id.clone(),
                title: d.title.clone(),
                description: d.description.clone(),
                path: d.path.display().to_string(),
                kind: d.kind.clone(),
                trust_tier: d.trust_tier.clone(),
                multihash: d.multihash.clone(),
                raw_bytes: d.raw_bytes,
                line_count: d.lines.len(),
                headings: d.headings.clone(),
            })
            .collect()
    }

    /// Implements `context__search` using BM25 (`k1 = 1.5, b = 0.75`).
    pub fn search(&self, query: &str, limit: usize) -> Vec<ContextSearchHit> {
        let q_tokens = tokenize(query);
        if q_tokens.is_empty() || self.docs.is_empty() || limit == 0 {
            return Vec::new();
        }
        let n_docs = self.docs.len() as f64;
        let k1 = 1.5_f64;
        let b = 0.75_f64;

        let mut scored: Vec<(f64, &IndexedDocument)> = Vec::new();
        for doc in self.docs.values() {
            let mut score = 0.0_f64;
            for qt in &q_tokens {
                if let Some(&tf) = doc.term_freqs.get(qt) {
                    let df = *self.doc_freq.get(qt).unwrap_or(&1) as f64;
                    let idf = ((n_docs - df + 0.5) / (df + 0.5) + 1.0).ln().max(0.05);
                    let tf_f = tf as f64;
                    let denom =
                        tf_f + k1 * (1.0 - b + b * (doc.doc_len as f64 / self.avg_doc_len));
                    score += idf * ((tf_f * (k1 + 1.0)) / denom);
                }
            }
            if score > 0.0 {
                scored.push((score, doc));
            }
        }

        scored.sort_by(|a, b| {
            b.0.partial_cmp(&a.0)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then_with(|| a.1.mount_id.cmp(&b.1.mount_id))
        });

        scored
            .into_iter()
            .take(limit)
            .map(|(score, doc)| {
                let (line_start, line_end, snippet) = best_snippet(doc, &q_tokens);
                let safe_snippet = if is_owner_trusted(&doc.trust_tier) {
                    snippet
                } else {
                    frame_untrusted_context(
                        &doc.mount_id,
                        &doc.path.display().to_string(),
                        &snippet,
                        400,
                    )
                };
                ContextSearchHit {
                    mount_id: doc.mount_id.clone(),
                    title: doc.title.clone(),
                    path: doc.path.display().to_string(),
                    kind: doc.kind.clone(),
                    trust_tier: doc.trust_tier.clone(),
                    multihash: doc.multihash.clone(),
                    line_start,
                    line_end,
                    snippet: safe_snippet,
                    score,
                }
            })
            .collect()
    }

    /// Implements `context__read_span` (1-based `start_line`, UTF-8 safe byte cap,
    /// automatic `quote-untrusted-words` + non-authority framing for untrusted mounts).
    pub fn read_span(
        &self,
        mount_id_or_path: &str,
        start_line: usize,
        max_lines: usize,
        max_bytes: usize,
    ) -> ContextSpanResult {
        let Some(doc) = self.resolve_doc(mount_id_or_path) else {
            return ContextSpanResult {
                ok: false,
                mount_id: mount_id_or_path.to_string(),
                title: String::new(),
                path: String::new(),
                trust_tier: String::new(),
                multihash: String::new(),
                line_start: 0,
                line_end: 0,
                total_lines: 0,
                truncated: false,
                content: String::new(),
                error: Some(format!("mounted context not found: {mount_id_or_path}")),
            };
        };

        let total = doc.lines.len();
        if total == 0 {
            return ContextSpanResult {
                ok: true,
                mount_id: doc.mount_id.clone(),
                title: doc.title.clone(),
                path: doc.path.display().to_string(),
                trust_tier: doc.trust_tier.clone(),
                multihash: doc.multihash.clone(),
                line_start: 1,
                line_end: 0,
                total_lines: 0,
                truncated: false,
                content: String::new(),
                error: None,
            };
        }

        let start_1 = start_line.max(1).min(total);
        let take_lines = max_lines.max(1);
        let end_1 = (start_1 + take_lines - 1).min(total);
        let raw_slice = doc.lines[start_1 - 1..end_1].join("\n");

        let cap = max_bytes.max(64);
        let mut truncated = end_1 < total;
        let bounded = if raw_slice.len() > cap {
            truncated = true;
            truncate_utf8_bytes(&raw_slice, cap, "\n…")
        } else {
            raw_slice
        };

        let content = if is_owner_trusted(&doc.trust_tier) {
            bounded
        } else {
            frame_untrusted_context(
                &doc.mount_id,
                &doc.path.display().to_string(),
                &bounded,
                cap,
            )
        };

        ContextSpanResult {
            ok: true,
            mount_id: doc.mount_id.clone(),
            title: doc.title.clone(),
            path: doc.path.display().to_string(),
            trust_tier: doc.trust_tier.clone(),
            multihash: doc.multihash.clone(),
            line_start: start_1,
            line_end: end_1,
            total_lines: total,
            truncated,
            content,
            error: None,
        }
    }

    /// Backwards-compatible `read_skill(name)` matching legacy `stack_instructions.py`.
    pub fn read_skill(&self, name: &str, max_bytes: usize) -> ContextSpanResult {
        let wanted = name.trim();
        let wanted_lc = wanted.to_ascii_lowercase();
        let found = self.docs.values().find(|d| {
            d.kind == "skill"
                && (d.title.eq_ignore_ascii_case(wanted)
                    || d.mount_id.eq_ignore_ascii_case(wanted)
                    || d.mount_id.eq_ignore_ascii_case(&format!("skill:{wanted}"))
                    || d.path
                        .parent()
                        .and_then(|p| p.file_name())
                        .and_then(|s| s.to_str())
                        .map(|s| s.to_ascii_lowercase() == wanted_lc)
                        .unwrap_or(false))
        });
        match found {
            Some(doc) => self.read_span(&doc.mount_id, 1, doc.lines.len().max(1), max_bytes),
            None => ContextSpanResult {
                ok: false,
                mount_id: wanted.to_string(),
                title: String::new(),
                path: String::new(),
                trust_tier: String::new(),
                multihash: String::new(),
                line_start: 0,
                line_end: 0,
                total_lines: 0,
                truncated: false,
                content: String::new(),
                error: Some(format!("skill not found: {wanted}")),
            },
        }
    }

    fn resolve_doc(&self, id_or_path: &str) -> Option<&IndexedDocument> {
        let q = id_or_path.trim();
        if let Some(doc) = self.docs.get(q) {
            return Some(doc);
        }
        let q_lc = q.to_ascii_lowercase();
        self.docs.values().find(|d| {
            d.path.to_string_lossy() == q
                || d.canonical_path.to_string_lossy() == q
                || d.title.to_ascii_lowercase() == q_lc
                || d.path
                    .file_name()
                    .and_then(|s| s.to_str())
                    .map(|n| n.eq_ignore_ascii_case(q))
                    .unwrap_or(false)
                || d.path
                    .to_string_lossy()
                    .ends_with(&format!("/{}", q.trim_start_matches('/')))
        })
    }
}

/// Input bundle used by `ContextCache` when rebuilding `ContextIndex`.
#[derive(Debug, Clone)]
pub struct IndexedDocumentInput {
    pub mount_id: String,
    pub source_id: String,
    pub title: String,
    pub description: String,
    pub path: PathBuf,
    pub canonical_path: PathBuf,
    pub kind: String,
    pub trust_tier: String,
    pub multihash: String,
    pub raw_bytes: u64,
    pub redaction_count: usize,
    pub headings: Vec<HeadingOffset>,
    pub redacted_text: String,
}

fn best_snippet(doc: &IndexedDocument, q_tokens: &[String]) -> (usize, usize, String) {
    if doc.lines.is_empty() {
        return (1, 1, String::new());
    }
    let mut best_line = 0usize;
    let mut best_hits = 0usize;
    for (idx, line) in doc.lines.iter().enumerate() {
        let lc = line.to_ascii_lowercase();
        let hits = q_tokens.iter().filter(|t| lc.contains(t.as_str())).count();
        if hits > best_hits {
            best_hits = hits;
            best_line = idx;
        }
    }
    let start = best_line.saturating_sub(1);
    let end = (best_line + 2).min(doc.lines.len().saturating_sub(1));
    let raw = doc.lines[start..=end].join("\n");
    let snippet = truncate_utf8_bytes(&raw, 360, "…");
    (start + 1, end + 1, snippet)
}
