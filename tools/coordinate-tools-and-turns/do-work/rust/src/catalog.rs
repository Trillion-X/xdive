//! Open DATA Tool Catalog with `<1 ms` multi-field BM25 discovery (mirroring `trillion-runtime`
//! `Search::rank`) and Two-Tier KV-Cache-Preserving Hydration.
//!
//! Zero closed domain tool enums! Every tool from daemon MCP schemas (`read-data/daemon-tools.json`),
//! Trillion tool-registry cards, live MCP servers, or connected actors projects into `ToolDescriptor`.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::Path;

pub const DEFAULT_DAEMON_TOOLS_JSON: &str = include_str!("../../../read-data/daemon-tools.json");

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ToolPolicyMeta {
    #[serde(default = "default_pattern")]
    pub tool_pattern_name: String,
    #[serde(default = "default_verb")]
    pub verb: String,
    #[serde(default)]
    pub mutating: bool,
    #[serde(default)]
    pub estimated_cost_usd: f64,
    #[serde(default = "default_scope")]
    pub scope: String,
    #[serde(default)]
    pub supports_parallel: bool,
    #[serde(default = "default_timeout_ms")]
    pub default_timeout_ms: u64,
}

fn default_pattern() -> String {
    "generic".to_string()
}
fn default_verb() -> String {
    "invoke".to_string()
}
fn default_scope() -> String {
    "workspace".to_string()
}
fn default_timeout_ms() -> u64 {
    10_000
}

impl Default for ToolPolicyMeta {
    fn default() -> Self {
        Self {
            tool_pattern_name: default_pattern(),
            verb: default_verb(),
            mutating: true,
            estimated_cost_usd: 0.0,
            scope: default_scope(),
            supports_parallel: false,
            default_timeout_ms: default_timeout_ms(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ToolDescriptor {
    pub id: String,
    #[serde(default)]
    pub canonical_uri: String,
    #[serde(default = "default_source_kind")]
    pub source_kind: String,
    #[serde(default)]
    pub daemon_op: String,
    #[serde(default)]
    pub mcp_exposed: bool,
    #[serde(default = "default_tier")]
    pub tier: u8,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub progress_label_template: String,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub policy_meta: ToolPolicyMeta,
    #[serde(rename = "inputSchema", alias = "input_schema", default = "default_schema")]
    pub input_schema: Value,
}

fn default_source_kind() -> String {
    "daemon".to_string()
}
fn default_tier() -> u8 {
    1
}
fn default_schema() -> Value {
    json!({ "type": "object", "properties": {} })
}

impl ToolDescriptor {
    /// Render a live step progress pill label from `progress_label_template` and call args.
    pub fn render_progress_label(&self, args: &Value) -> String {
        let mut label = if self.progress_label_template.trim().is_empty() {
            format!("Running {}…", self.id)
        } else {
            self.progress_label_template.clone()
        };
        if let Some(obj) = args.as_object() {
            for (k, v) in obj {
                let placeholder = format!("{{{k}}}");
                if label.contains(&placeholder) {
                    let replacement = match v {
                        Value::String(s) => s.trim().to_string(),
                        other => other.to_string(),
                    };
                    if !replacement.is_empty() {
                        label = label.replace(&placeholder, &replacement);
                    }
                }
            }
        }
        // Clean any unfilled `{field}` placeholders gracefully
        while let Some(open) = label.find('{') {
            if let Some(close) = label[open..].find('}') {
                label.replace_range(open..=open + close, "target");
            } else {
                break;
            }
        }
        label
    }

    /// Convert to OpenAI Chat Completions `tools[]` function definition.
    pub fn to_openai_tool(&self) -> Value {
        json!({
            "type": "function",
            "function": {
                "name": self.id,
                "description": self.description,
                "parameters": self.input_schema,
            }
        })
    }

    /// Convert to MCP `tools/list` definition (`{name, description, inputSchema}`).
    pub fn to_mcp_tool(&self) -> Value {
        json!({
            "name": self.id,
            "description": self.description,
            "inputSchema": self.input_schema,
        })
    }
}

#[derive(Debug, Clone, Deserialize)]
struct DaemonToolsManifest {
    #[serde(default)]
    tools: Vec<ToolDescriptor>,
}

// ---------------------------------------------------------------------------
// Pure-Rust Multi-Field BM25 (mirroring `trillion-runtime/src/registry.rs`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Bm25Config {
    #[serde(default = "default_k1")]
    pub k1: f64,
    #[serde(default = "default_b")]
    pub b: f64,
    #[serde(default = "default_prefix_chars")]
    pub prefix_chars: usize,
    #[serde(default = "default_ending_chars")]
    pub ending_chars: usize,
    #[serde(default = "default_weights")]
    pub weights: BTreeMap<String, f64>,
}

fn default_k1() -> f64 {
    1.5
}
fn default_b() -> f64 {
    0.75
}
fn default_prefix_chars() -> usize {
    4
}
fn default_ending_chars() -> usize {
    3
}
fn default_weights() -> BTreeMap<String, f64> {
    let mut m = BTreeMap::new();
    m.insert("key".to_string(), 4.0);
    m.insert("label".to_string(), 3.0);
    m.insert("job".to_string(), 2.0);
    m.insert("description".to_string(), 1.0);
    m
}

impl Default for Bm25Config {
    fn default() -> Self {
        Self {
            k1: default_k1(),
            b: default_b(),
            prefix_chars: default_prefix_chars(),
            ending_chars: default_ending_chars(),
            weights: default_weights(),
        }
    }
}

fn words_of(text: &str) -> Vec<String> {
    text.split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_lowercase)
        .collect()
}

#[derive(Debug, Clone)]
pub struct Bm25Hit {
    pub id: String,
    pub score: f64,
    pub description: String,
    pub source_kind: String,
    pub mutating: bool,
}

impl Bm25Config {
    fn same(&self, have: &str, asked: &str) -> bool {
        let (short, long) = if have.len() <= asked.len() {
            (have, asked)
        } else {
            (asked, have)
        };
        let (short_chars, long_chars) = (short.chars().count(), long.chars().count());
        have == asked
            || (short_chars >= self.prefix_chars
                && long_chars - short_chars <= self.ending_chars
                && long.starts_with(short))
    }

    pub fn rank(&self, query: &str, descriptors: &[&ToolDescriptor]) -> Vec<f64> {
        let mut unique: Vec<String> = Vec::new();
        for w in words_of(query) {
            if !unique.contains(&w) {
                unique.push(w);
            }
        }
        if descriptors.is_empty() {
            return Vec::new();
        }
        if unique.is_empty() {
            return vec![1.0; descriptors.len()];
        }

        let w_key = self.weights.get("key").copied().unwrap_or(4.0);
        let w_label = self.weights.get("label").copied().unwrap_or(3.0);
        let w_job = self.weights.get("job").copied().unwrap_or(2.0);
        let w_desc = self.weights.get("description").copied().unwrap_or(1.0);

        let counted: Vec<(Vec<f64>, f64)> = descriptors
            .iter()
            .map(|d| {
                let mut counts = vec![0.0; unique.len()];
                let mut length = 0.0;
                let tags_joined = d.tags.join(" ");
                let fields = [
                    (w_key, d.id.as_str()),
                    (w_label, d.daemon_op.as_str()),
                    (w_job, tags_joined.as_str()),
                    (w_desc, d.description.as_str()),
                ];
                for (fw, text) in fields {
                    for word in words_of(text) {
                        length += fw;
                        for (idx, asked) in unique.iter().enumerate() {
                            if self.same(&word, asked) {
                                counts[idx] += fw;
                            }
                        }
                    }
                }
                (counts, length)
            })
            .collect();

        let n_rows = counted.len() as f64;
        let avg_len = (counted.iter().map(|(_, l)| *l).sum::<f64>() / n_rows).max(f64::MIN_POSITIVE);
        let idf: Vec<f64> = (0..unique.len())
            .map(|idx| {
                let df = counted.iter().filter(|(c, _)| c[idx] > 0.0).count() as f64;
                (1.0 + (n_rows - df + 0.5) / (df + 0.5)).ln()
            })
            .collect();

        counted
            .iter()
            .map(|(counts, len)| {
                counts
                    .iter()
                    .zip(&idf)
                    .map(|(tf, idf_w)| {
                        if *tf == 0.0 {
                            0.0
                        } else {
                            idf_w * tf * (self.k1 + 1.0)
                                / (tf + self.k1 * (1.0 - self.b + self.b * len / avg_len))
                        }
                    })
                    .sum()
            })
            .collect()
    }
}

// ---------------------------------------------------------------------------
// Decide-Once ToolCatalog
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct ToolCatalog {
    epoch: u64,
    bm25: Bm25Config,
    tools: BTreeMap<String, ToolDescriptor>,
    tier0_ids: Vec<String>,
    /// Pre-compiled byte-identical Tier-0 OpenAI tools payload (Decide-Once per epoch).
    cached_tier0_openai: Vec<Value>,
}

impl ToolCatalog {
    /// Load default embedded `read-data/daemon-tools.json` (all 34 MCP schemas + 10 Tier-0 tools).
    pub fn from_embedded_defaults(bm25: Bm25Config, tier0_ids: Vec<String>) -> Self {
        let mut catalog = Self {
            epoch: 0,
            bm25,
            tools: BTreeMap::new(),
            tier0_ids,
            cached_tier0_openai: Vec::new(),
        };
        let _ = catalog.load_manifest_str(DEFAULT_DAEMON_TOOLS_JSON);
        catalog.rebuild_tier0_cache();
        catalog
    }

    pub fn epoch(&self) -> u64 {
        self.epoch
    }

    pub fn len(&self) -> usize {
        self.tools.len()
    }

    pub fn is_empty(&self) -> bool {
        self.tools.is_empty()
    }

    pub fn get(&self, id: &str) -> Option<&ToolDescriptor> {
        self.tools.get(id)
    }

    pub fn all_descriptors(&self) -> Vec<&ToolDescriptor> {
        self.tools.values().collect()
    }

    /// Return all `mcp_exposed: true` tool definitions in MCP `tools/list` format
    /// (single DATA source of truth shared with `xdive-daemon/src/mcp_stdio.rs`).
    pub fn mcp_tool_definitions(&self) -> Vec<Value> {
        let mut out: Vec<&ToolDescriptor> = self
            .tools
            .values()
            .filter(|t| t.mcp_exposed)
            .collect();
        out.sort_by(|a, b| a.id.cmp(&b.id));
        out.into_iter().map(ToolDescriptor::to_mcp_tool).collect()
    }

    pub fn load_manifest_str(&mut self, raw: &str) -> Result<usize, String> {
        let parsed: DaemonToolsManifest =
            serde_json::from_str(raw).map_err(|e| format!("parse daemon-tools manifest: {e}"))?;
        let count = parsed.tools.len();
        for tool in parsed.tools {
            self.tools.insert(tool.id.clone(), tool);
        }
        self.epoch += 1;
        self.rebuild_tier0_cache();
        Ok(count)
    }

    pub fn load_manifest_file(&mut self, path: &Path) -> Result<usize, String> {
        let raw = fs::read_to_string(path)
            .map_err(|e| format!("read {}: {e}", path.display()))?;
        self.load_manifest_str(&raw)
    }

    /// Register or update any dynamic tool (MCP server tool, Trillion registry tool, actor tool)
    /// with ZERO Rust code edits.
    pub fn register_tool(&mut self, descriptor: ToolDescriptor) {
        self.tools.insert(descriptor.id.clone(), descriptor);
        self.epoch += 1;
        self.rebuild_tier0_cache();
    }

    /// Scan a directory of Trillion tool folders (`<dir>/*/what-this-tool-does-and-how-to-run-it.json`)
    /// and register them as Tier-1 discoverable tools.
    pub fn load_trillion_tool_cards_from_dir(&mut self, tools_dir: &Path) -> usize {
        let Ok(rd) = fs::read_dir(tools_dir) else {
            return 0;
        };
        let mut added = 0usize;
        for entry in rd.flatten() {
            let dir = entry.path();
            if !dir.is_dir() {
                continue;
            }
            let Some(folder_name) = dir.file_name().and_then(|s| s.to_str()) else {
                continue;
            };
            if folder_name.starts_with('.') {
                continue;
            }
            let card_path = dir.join("what-this-tool-does-and-how-to-run-it.json");
            if !card_path.is_file() {
                continue;
            }
            let Ok(raw) = fs::read_to_string(&card_path) else {
                continue;
            };
            let Ok(card) = serde_json::from_str::<Value>(&raw) else {
                continue;
            };
            let what = card
                .get("what")
                .or_else(|| card.get("what_it_does"))
                .and_then(|v| v.as_str())
                .unwrap_or("Trillion tool")
                .to_string();
            let id = format!("trillion__{}", folder_name.replace('-', "_"));
            if self.tools.contains_key(&id) {
                continue;
            }
            self.tools.insert(
                id.clone(),
                ToolDescriptor {
                    id: id.clone(),
                    canonical_uri: format!("trillion://tool/{folder_name}"),
                    source_kind: "registry".to_string(),
                    daemon_op: format!("trillion_tool:{folder_name}"),
                    mcp_exposed: false,
                    tier: 1,
                    description: what,
                    progress_label_template: format!("Running {folder_name}…"),
                    tags: folder_name.split('-').map(String::from).collect(),
                    policy_meta: ToolPolicyMeta {
                        tool_pattern_name: folder_name.to_string(),
                        verb: "invoke".to_string(),
                        mutating: true,
                        estimated_cost_usd: 0.0,
                        scope: "trillion_tool".to_string(),
                        supports_parallel: false,
                        default_timeout_ms: 15_000,
                    },
                    input_schema: json!({
                        "type": "object",
                        "properties": {
                            "input": { "type": "object", "description": "JSON input payload for this tool." }
                        }
                    }),
                },
            );
            added += 1;
        }
        if added > 0 {
            self.epoch += 1;
            self.rebuild_tier0_cache();
        }
        added
    }

    fn rebuild_tier0_cache(&mut self) {
        let mut ids: Vec<String> = if self.tier0_ids.is_empty() {
            self.tools
                .values()
                .filter(|t| t.tier == 0)
                .map(|t| t.id.clone())
                .collect()
        } else {
            self.tier0_ids.clone()
        };
        ids.sort();
        ids.dedup();
        self.cached_tier0_openai = ids
            .iter()
            .filter_map(|id| self.tools.get(id).map(ToolDescriptor::to_openai_tool))
            .collect();
    }

    /// Deterministically sorted, byte-identical Tier-0 OpenAI tools payload
    /// (preserves Splash `:8181` KV prefix cache across turns & keep-warm pings!).
    pub fn tier0_openai_tools(&self) -> &[Value] {
        &self.cached_tier0_openai
    }

    /// Build OpenAI `tools[]` for an active turn: byte-identical Tier-0 prefix first,
    /// followed by deterministically ordered hydrated Tier-1 tools (zero prefix churn!).
    pub fn openai_tools_for_turn(&self, hydrated_ids: &HashSet<String>) -> Vec<Value> {
        let mut out = self.cached_tier0_openai.clone();
        if hydrated_ids.is_empty() {
            return out;
        }
        let tier0_set: HashSet<&str> = self
            .cached_tier0_openai
            .iter()
            .filter_map(|v| v.get("function")?.get("name")?.as_str())
            .collect();
        let mut extra: Vec<&str> = hydrated_ids
            .iter()
            .map(String::as_str)
            .filter(|id| !tier0_set.contains(id))
            .collect();
        extra.sort_unstable();
        for id in extra {
            if let Some(desc) = self.tools.get(id) {
                out.push(desc.to_openai_tool());
            }
        }
        out
    }

    /// `<1 ms` BM25 search across all registered tools.
    pub fn search(&self, query: &str, limit: usize) -> Vec<Bm25Hit> {
        let all: Vec<&ToolDescriptor> = self.tools.values().collect();
        let scores = self.bm25.rank(query, &all);
        let mut hits: Vec<Bm25Hit> = all
            .into_iter()
            .zip(scores)
            .filter(|(_, s)| *s > 0.0)
            .map(|(d, score)| Bm25Hit {
                id: d.id.clone(),
                score,
                description: d.description.clone(),
                source_kind: d.source_kind.clone(),
                mutating: d.policy_meta.mutating,
            })
            .collect();
        hits.sort_by(|a, b| b.score.total_cmp(&a.score).then_with(|| a.id.cmp(&b.id)));
        hits.truncate(limit.clamp(1, 32));
        hits
    }
}
