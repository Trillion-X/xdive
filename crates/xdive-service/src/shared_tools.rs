//! One shared tool catalog, blind wire formatter, JSON Schema lowerer, scalar coercer,
//! and canonical execution gate shared identically by every transport (MCP stdio/HTTP,
//! CLI shell, realtime WebSocket sessions, chat-completions HTTP sessions, and in-process helpers).
//!
//! Zero vendor, model, voice, or platform proper nouns live here: all tool entries and wire-format
//! rules come strictly from open DATA (`read-data/actions.json` and `read-data/tool-wire-formats.json`).

use crate::endpoint_cfg::{simple_json_request, NoAnswer};
use crate::mcp_ops::{build_control_request, format_listen_result, unwrap_control_response};
use crate::state::{ServiceError, ServiceState};
use crate::voice::session_ws::realtime::transport::{LiveToolSpec, TransportAdapterDescriptor};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

pub const FIND_TOOLS_NAME: &str = "xdive_find_tools";
pub const RUN_TOOL_NAME: &str = "xdive_run_tool";
pub const MAY_I_TOOL_NAME: &str = "xdive_may_i";
pub const VIRTUAL_DISPLAY_TOOL_NAME: &str = "xdive_virtual_display";



fn default_true() -> bool {
    true
}

fn default_inline_priority() -> u16 {
    500
}

fn default_tool_schema() -> Value {
    json!({ "type": "object", "properties": {} })
}

/// Standard MCP tool annotations (`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ToolAnnotations {
    #[serde(rename = "readOnlyHint", default = "default_true")]
    pub read_only_hint: bool,
    #[serde(rename = "destructiveHint", default)]
    pub destructive_hint: bool,
    #[serde(rename = "idempotentHint", default, skip_serializing_if = "Option::is_none")]
    pub idempotent_hint: Option<bool>,
    #[serde(rename = "openWorldHint", default, skip_serializing_if = "Option::is_none")]
    pub open_world_hint: Option<bool>,
}

impl Default for ToolAnnotations {
    fn default() -> Self {
        Self {
            read_only_hint: true,
            destructive_hint: false,
            idempotent_hint: None,
            open_world_hint: None,
        }
    }
}

impl ToolAnnotations {
    pub fn is_mutating(&self) -> bool {
        !self.read_only_hint || self.destructive_hint
    }

    pub fn to_mcp_value(&self) -> Value {
        json!(self)
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct ToolEntry {
    pub id: String,
    pub service_action: String,
    #[serde(default)]
    pub mcp_exposed: bool,
    #[serde(default)]
    pub unasked: bool,
    #[serde(default)]
    pub annotations: ToolAnnotations,
    #[serde(default = "default_inline_priority")]
    pub inline_priority: u16,
    #[serde(default)]
    pub returns_media: bool,
    #[serde(default)]
    pub always: Map<String, Value>,
    #[serde(default)]
    pub by_hand: Option<String>,
    pub description: String,
    #[serde(rename = "inputSchema", alias = "input_schema", default = "default_tool_schema")]
    pub input_schema: Value,
}

impl ToolEntry {
    pub fn deeds(&self) -> impl Iterator<Item = &str> {
        let deeds = self.input_schema["properties"]["do"]["enum"]
            .as_array()
            .filter(|_| self.service_action.contains("{do}"));
        deeds.into_iter().flatten().filter_map(Value::as_str)
    }

    pub fn resolve_action(&self, ask: &mut Map<String, Value>) -> Result<String, String> {
        if !self.service_action.contains("{do}") {
            return Ok(self.service_action.clone());
        }
        let wanted = ask.remove("do").unwrap_or_default();
        let deed = self.deeds().find(|deed| wanted == *deed);
        deed.map(|deed| self.service_action.replace("{do}", deed))
            .ok_or_else(|| {
                format!(
                    "Say what to do. `do` is one of: {}.",
                    self.deeds().collect::<Vec<_>>().join(", ")
                )
            })
    }

    pub fn rewrite_action_names(&self, words: &str) -> String {
        self.deeds().fold(words.to_string(), |words, deed| {
            words.replace(
                &self.service_action.replace("{do}", deed),
                &format!("{} with do: \"{deed}\"", self.id),
            )
        })
    }

    pub fn is_mutating(&self) -> bool {
        self.annotations.is_mutating()
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct ToolsCatalog {
    #[serde(default)]
    pub instructions: Vec<String>,
    #[serde(default)]
    pub moved: std::collections::BTreeMap<String, String>,
    #[serde(default)]
    pub tools: Vec<ToolEntry>,
}

impl ToolsCatalog {
    pub fn from_json_str(raw: &str) -> Result<Self, String> {
        let mut all: ToolsCatalog =
            serde_json::from_str(raw).map_err(|e| format!("invalid tools catalog JSON: {e}"))?;
        all.tools.retain(|tool| tool.mcp_exposed);
        Ok(all)
    }

    pub fn find(&self, tool_name: &str) -> Option<&ToolEntry> {
        self.tools.iter().find(|t| t.id == tool_name)
    }
}

pub fn catalog() -> &'static ToolsCatalog {
    static CATALOG: OnceLock<ToolsCatalog> = OnceLock::new();
    // Native actions supply the arguments to act. They are never MCP registrations.
    #[derive(Deserialize)]
    #[serde(rename_all = "snake_case")]
    enum Effect { Read, Change, Destructive }
    #[derive(Deserialize)]
    struct Action {
        effect: Effect,
        properties: Map<String, Value>,
        #[serde(default)]
        required: Vec<String>,
        #[serde(flatten)]
        entry: ToolEntry,
    }
    #[derive(Deserialize)]
    struct Native {
        moved: std::collections::BTreeMap<String, String>,
        actions: Vec<Action>,
    }
    CATALOG.get_or_init(|| {
        let native: Native = serde_json::from_str(include_str!("../read-data/actions.json")).expect("native actions");
        let tools = native.actions.into_iter().map(|Action { effect, mut properties, required, mut entry }| {
            assert!(!entry.mcp_exposed, "only the shared pair may be exposed");
            entry.annotations.read_only_hint = matches!(effect, Effect::Read);
            entry.annotations.destructive_hint = matches!(effect, Effect::Destructive);
            // A plain description denotes a text field. More specific inputs keep their full schema.
            for field in properties.values_mut() {
                if let Some(words) = field.as_str() { *field = json!({"type":"string", "description":words}); }
            }
            entry.input_schema = json!({"type": "object", "properties": properties});
            if !required.is_empty() { entry.input_schema["required"] = json!(required); }
            entry
        }).collect();
        ToolsCatalog { instructions: vec![], moved: native.moved, tools }
    })
}

pub fn default_mutating_tool_names() -> Vec<String> {
    vec!["act".into()]
}

pub(crate) const MODEL_INSTRUCTIONS: &str = "Use observe to see your connection and actions. Give observe an action to inspect its inputs. Use act to submit it. Respect Stop, privacy and refusals.";

/// One pair across MCP, voice and local model dialects. Native operations remain
/// private implementation details and retain their individual policy checks.
pub(crate) fn model_catalog() -> &'static ToolsCatalog {
    static PAIR: OnceLock<ToolsCatalog> = OnceLock::new();
    PAIR.get_or_init(|| ToolsCatalog {
        instructions: vec![MODEL_INSTRUCTIONS.into()],
        moved: Default::default(),
        tools: crate::mcp_stdio::tool_definitions().into_iter().map(|mut row| {
            let name = row["name"].take();
            row["id"] = name.clone();
            row["service_action"] = name;
            row["mcp_exposed"] = json!(true);
            serde_json::from_value(row).expect("valid model tool")
        }).collect(),
    })
}

pub(crate) fn for_model(state: &ServiceState, caller: &ToolCaller, name: &str, args: &Value) -> ToolRunOutcome {
    use crate::mcp_stdio::{resolve, Request};
    let start = Instant::now();
    let Some(client) = caller.client_id.as_deref() else {
        return error_outcome(name, "A participant connection is required.".into(), true, start);
    };
    let Some(fields) = args.as_object() else {
        return error_outcome(name, "Expected an object.".into(), false, start);
    };
    let allowed = |t: &ToolEntry| caller.permits(&t.id) && (t.id != VIRTUAL_DISPLAY_TOOL_NAME || state.ai_desktops_enabled());
    match resolve(name, fields, allowed, || Ok(state.whoami(client))) {
        Ok(Request::State(value)) => ToolRunOutcome {
            tool_name: name.into(), ok: true, is_error: false, is_policy_denial: false,
            parts: vec![ContentPart::Text(value.to_string())], raw_value: value,
            coerce_us: 0, run_ms: start.elapsed().as_millis() as u64,
        },
        Ok(Request::Perform(entry, input)) => {
            let mut result = run_tool(state, caller, &entry.id, &Value::Object(input.clone()));
            result.tool_name = name.into();
            result
        }
        Err(why) => error_outcome(name, why, false, start),
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SchemaLoweringRules {
    #[serde(default)]
    pub flatten_type_arrays: bool,
    #[serde(default)]
    pub flatten_any_of: bool,
    #[serde(default)]
    pub strip_additional_properties: bool,
    #[serde(default)]
    pub strict_all_required: bool,
    #[serde(default)]
    pub max_enum_budget_chars: Option<usize>,
    #[serde(default)]
    pub coerce_stringified_scalars: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WireToolFormat {
    pub wire_format: String,
    #[serde(default = "default_envelope")]
    pub envelope: String,
    #[serde(default = "default_result_shape")]
    pub result_shape: String,
    #[serde(default)]
    pub include_annotations: bool,
    #[serde(default)]
    pub strict_flag: bool,
    #[serde(default)]
    pub schema_lowering: SchemaLoweringRules,
    #[serde(default)]
    pub max_inline_tools: Option<usize>,
    #[serde(default)]
    pub max_schema_bytes: Option<usize>,
    #[serde(default)]
    pub default_behavior: Option<String>,
    #[serde(default)]
    pub supports_tool_result_images: bool,
}

fn default_envelope() -> String {
    "mcp_jsonrpc".to_string()
}

fn default_result_shape() -> String {
    "json_object".to_string()
}

impl Default for WireToolFormat {
    fn default() -> Self {
        wire_format_by_name("mcp_jsonrpc")
    }
}

#[derive(Debug, Clone, Deserialize)]
struct WireFormatCatalogFile {
    #[serde(default = "default_envelope")]
    default_format: String,
    #[serde(default)]
    dialect_defaults: HashMap<String, String>,
    #[serde(default)]
    formats: HashMap<String, WireToolFormat>,
}

fn wire_format_catalog() -> &'static WireFormatCatalogFile {
    static WIRE_FORMATS: OnceLock<WireFormatCatalogFile> = OnceLock::new();
    WIRE_FORMATS.get_or_init(|| {
        serde_json::from_str(include_str!("../read-data/tool-wire-formats.json"))
            .expect("valid embedded tool-wire-formats.json")
    })
}

pub fn wire_format_by_name(name: &str) -> WireToolFormat {
    let cat = wire_format_catalog();
    let trimmed = name.trim();
    if let Some(found) = cat.formats.get(trimmed) {
        return found.clone();
    }
    if let Some(mapped) = cat.dialect_defaults.get(trimmed) {
        if let Some(found) = cat.formats.get(mapped) {
            return found.clone();
        }
    }
    cat.formats
        .get(&cat.default_format)
        .cloned()
        .unwrap_or_else(|| WireToolFormat {
            wire_format: "mcp_jsonrpc".to_string(),
            envelope: "mcp_jsonrpc".to_string(),
            result_shape: "mcp_content".to_string(),
            include_annotations: true,
            strict_flag: false,
            schema_lowering: SchemaLoweringRules::default(),
            max_inline_tools: None,
            max_schema_bytes: None,
            default_behavior: None,
            supports_tool_result_images: true,
        })
}

pub fn wire_format_for_adapter(desc: &TransportAdapterDescriptor) -> WireToolFormat {
    let mut fmt = desc
        .tool_format
        .clone()
        .unwrap_or_else(|| wire_format_by_name(desc.effective_dialect()));
    if fmt.default_behavior.is_none() {
        fmt.default_behavior = desc.tool_policy.declaration_behavior.clone();
    }
    fmt
}

#[derive(Debug, Clone, Default)]
pub struct ToolCaller {
    pub client_id: Option<String>,
    pub actor_key: Option<String>,
    pub kind: Option<String>,
    pub we_run_it: bool,
    pub turn_number: Option<u64>,
    pub action_turn: Option<crate::state::ActionTurn>,
    pub allowed_tool_globs: Option<Vec<String>>,
    pub denied_tool_globs: Vec<String>,
}

pub(crate) fn desktop_tool_denials(enabled: bool) -> Vec<String> {
    if enabled { Vec::new() } else { vec![VIRTUAL_DISPLAY_TOOL_NAME.to_string()] }
}

impl ToolCaller {
    pub fn permits(&self, tool_id: &str) -> bool {
        if tool_id == MAY_I_TOOL_NAME && !self.we_run_it {
            return false;
        }
        if self.denied_tool_globs.iter().any(|g| glob_matches(g, tool_id)) {
            return false;
        }
        match &self.allowed_tool_globs {
            Some(allowed) => allowed.iter().any(|g| glob_matches(g, tool_id)),
            None => true,
        }
    }
}

fn glob_matches(pattern: &str, text: &str) -> bool {
    let p = pattern.as_bytes();
    let t = text.as_bytes();
    let (mut pi, mut ti) = (0usize, 0usize);
    let (mut star_p, mut star_t) = (None, 0usize);
    while ti < t.len() {
        if pi < p.len() && (p[pi] == b'?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == b'*' {
            star_p = Some(pi);
            pi += 1;
            star_t = ti;
        } else if let Some(sp) = star_p {
            pi = sp + 1;
            star_t += 1;
            ti = star_t;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == b'*' {
        pi += 1;
    }
    pi == p.len()
}

#[derive(Debug, Clone)]
pub struct FormattedTools {
    pub wire_tools: Vec<Value>,
    pub live_specs: Vec<LiveToolSpec>,
    pub shared_instructions: String,
    pub mutating_tool_names: Vec<String>,
    pub tool_schemas_by_name: HashMap<String, Value>,
    pub progressive_discovery_active: bool,
    pub total_permitted_tools: usize,
    pub inline_tools_count: usize,
    pub format_us: u64,
    pub wire_schema_bytes: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ContentPart {
    Text(String),
    Image {
        mime_type: String,
        base64_data: String,
        caption: Option<String>,
    },
}

#[derive(Debug, Clone)]
pub struct ToolRunOutcome {
    pub tool_name: String,
    pub ok: bool,
    pub is_error: bool,
    pub is_policy_denial: bool,
    pub parts: Vec<ContentPart>,
    pub raw_value: Value,
    pub coerce_us: u64,
    pub run_ms: u64,
}

impl ToolRunOutcome {
    pub fn joined_text(&self) -> String {
        self.parts
            .iter()
            .filter_map(|p| match p {
                ContentPart::Text(t) => Some(t.as_str()),
                ContentPart::Image { .. } => None,
            })
            .collect::<Vec<_>>()
            .join("\n")
    }
}

fn find_tools_entry() -> ToolEntry {
    ToolEntry {
        id: FIND_TOOLS_NAME.to_string(),
        service_action: FIND_TOOLS_NAME.to_string(),
        mcp_exposed: true,
        unasked: true,
        annotations: ToolAnnotations {
            read_only_hint: true,
            destructive_hint: false,
            idempotent_hint: Some(true),
            open_world_hint: Some(false),
        },
        inline_priority: 1,
        returns_media: false,
        always: Map::new(),
        by_hand: None,
        description: "Search all permitted tools in the catalog by name or keyword when a tool is not listed inline.".to_string(),
        input_schema: json!({
            "type": "object",
            "properties": {
                "query": { "type": "string", "description": "Keyword or tool name fragment to search for." },
                "limit": { "type": "integer", "description": "Maximum number of matching tools to return (default 10)." }
            }
        }),
    }
}

fn run_tool_entry() -> ToolEntry {
    ToolEntry {
        id: RUN_TOOL_NAME.to_string(),
        service_action: RUN_TOOL_NAME.to_string(),
        mcp_exposed: true,
        unasked: true,
        annotations: ToolAnnotations {
            read_only_hint: false,
            destructive_hint: false,
            idempotent_hint: None,
            open_world_hint: None,
        },
        inline_priority: 2,
        returns_media: false,
        always: Map::new(),
        by_hand: None,
        description: "Run any permitted tool discovered with xdive_find_tools by passing its name and arguments object.".to_string(),
        input_schema: json!({
            "type": "object",
            "required": ["tool"],
            "properties": {
                "tool": { "type": "string", "description": "Exact tool id returned by xdive_find_tools." },
                "arguments": { "type": "object", "description": "Arguments object matching the discovered tool's inputSchema." }
            }
        }),
    }
}

fn format_single_tool(
    entry: &ToolEntry,
    wire_format: &WireToolFormat,
    enum_budget_left: &mut usize,
) -> (Value, LiveToolSpec, Value) {
    let lowered = lower_json_schema(&entry.input_schema, &wire_format.schema_lowering, enum_budget_left);
    let wire_decl = wrap_tool_envelope(
        &entry.id,
        &entry.description,
        &lowered,
        Some(&entry.annotations),
        wire_format,
    );
    let spec = LiveToolSpec {
        name: entry.id.clone(),
        description: entry.description.clone(),
        parameters: lowered.clone(),
        behavior: wire_format.default_behavior.clone(),
        mutates_ui: entry.is_mutating(),
        wire_declaration: Some(wire_decl.clone()),
    };
    (wire_decl, spec, lowered)
}

pub fn wrap_tool_envelope(
    name: &str,
    description: &str,
    parameters: &Value,
    annotations: Option<&ToolAnnotations>,
    wire_format: &WireToolFormat,
) -> Value {
    match wire_format.envelope.as_str() {
        "mcp_jsonrpc" => {
            let mut obj = Map::new();
            obj.insert("name".to_string(), Value::String(name.to_string()));
            obj.insert("description".to_string(), Value::String(description.to_string()));
            obj.insert("inputSchema".to_string(), parameters.clone());
            if wire_format.include_annotations {
                if let Some(ann) = annotations {
                    obj.insert("annotations".to_string(), ann.to_mcp_value());
                }
            }
            Value::Object(obj)
        }
        "flat_function" => {
            let mut obj = Map::new();
            obj.insert("type".to_string(), Value::String("function".to_string()));
            obj.insert("name".to_string(), Value::String(name.to_string()));
            obj.insert("description".to_string(), Value::String(description.to_string()));
            if wire_format.strict_flag {
                obj.insert("strict".to_string(), Value::Bool(true));
            }
            obj.insert("parameters".to_string(), parameters.clone());
            Value::Object(obj)
        }
        "nested_function" => {
            let mut inner = Map::new();
            inner.insert("name".to_string(), Value::String(name.to_string()));
            inner.insert("description".to_string(), Value::String(description.to_string()));
            if wire_format.strict_flag {
                inner.insert("strict".to_string(), Value::Bool(true));
            }
            inner.insert("parameters".to_string(), parameters.clone());
            json!({
                "type": "function",
                "function": Value::Object(inner),
            })
        }
        "declaration" => {
            let mut obj = Map::new();
            obj.insert("name".to_string(), Value::String(name.to_string()));
            obj.insert("description".to_string(), Value::String(description.to_string()));
            obj.insert("parameters".to_string(), parameters.clone());
            if let Some(ref behavior) = wire_format.default_behavior {
                obj.insert("behavior".to_string(), Value::String(behavior.clone()));
            }
            Value::Object(obj)
        }
        "compact_action" => {
            let props = parameters
                .get("properties")
                .and_then(Value::as_object)
                .map(|m| m.keys().cloned().collect::<Vec<_>>())
                .unwrap_or_default();
            let req = parameters
                .get("required")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            json!({
                "action": name,
                "about": description,
                "fields": props,
                "required": req,
            })
        }
        _ => json!({
            "name": name,
            "description": description,
            "parameters": parameters,
        }),
    }
}

/// Format a single `LiveToolSpec` for a dialect's `setup_message`, reusing its pre-formatted
/// `wire_declaration` when present (built by `format_tools`) or lowering/wrapping on the fly.
pub fn format_live_tool_spec_for_dialect(
    spec: &LiveToolSpec,
    desc: &TransportAdapterDescriptor,
) -> Value {
    if let Some(ref decl) = spec.wire_declaration {
        return decl.clone();
    }
    let mut fmt = wire_format_for_adapter(desc);
    if let Some(ref b) = spec.behavior {
        fmt.default_behavior = Some(b.clone());
    }
    let mut budget = fmt
        .schema_lowering
        .max_enum_budget_chars
        .unwrap_or(usize::MAX);
    let lowered = lower_json_schema(&spec.parameters, &fmt.schema_lowering, &mut budget);
    wrap_tool_envelope(&spec.name, &spec.description, &lowered, None, &fmt)
}

/// 1. Blindly format the shared tool catalog into ANY wire syntax under caller permissions.
pub fn format_tools(
    cat: &ToolsCatalog,
    wire_format: &WireToolFormat,
    caller: &ToolCaller,
    caller_identity_preamble: Option<&str>,
) -> FormattedTools {
    let started = Instant::now();
    let mut permitted: Vec<&ToolEntry> = cat
        .tools
        .iter()
        .filter(|t| t.mcp_exposed && caller.permits(&t.id))
        .collect();
    let total_permitted_tools = permitted.len();

    let mut mutating_tool_names: Vec<String> = permitted
        .iter()
        .filter(|t| t.is_mutating())
        .map(|t| t.id.clone())
        .collect();
    mutating_tool_names.sort();

    let has_budget = wire_format.max_inline_tools.is_some() || wire_format.max_schema_bytes.is_some();
    if has_budget {
        permitted.sort_by(|a, b| a.inline_priority.cmp(&b.inline_priority).then_with(|| a.id.cmp(&b.id)));
    } else {
        permitted.sort_by(|a, b| a.id.cmp(&b.id));
    }

    let mut enum_budget_left = wire_format
        .schema_lowering
        .max_enum_budget_chars
        .unwrap_or(usize::MAX);

    let mut all_formatted = Vec::with_capacity(permitted.len());
    let mut total_bytes = 0usize;
    for entry in &permitted {
        let (wire_decl, spec, lowered) = format_single_tool(entry, wire_format, &mut enum_budget_left);
        let size = wire_format.max_schema_bytes.map_or(0, |_| serde_json::to_vec(&wire_decl).map_or(0, |v| v.len()));
        total_bytes += size;
        all_formatted.push((entry.id.clone(), wire_decl, spec, lowered, size));
    }

    let exceeds_count = wire_format
        .max_inline_tools
        .is_some_and(|cap| total_permitted_tools > cap);
    let exceeds_bytes = wire_format
        .max_schema_bytes
        .is_some_and(|cap| total_bytes > cap);
    let progressive_discovery_active = (exceeds_count || exceeds_bytes) && total_permitted_tools > 2;

    let mut wire_tools = Vec::new();
    let mut live_specs = Vec::new();
    let mut tool_schemas_by_name = HashMap::new();

    if progressive_discovery_active {
        let mut meta_budget = usize::MAX;
        let find_entry = find_tools_entry();
        let run_entry = run_tool_entry();
        let (find_wire, find_spec, find_schema) =
            format_single_tool(&find_entry, wire_format, &mut meta_budget);
        let (run_wire, run_spec, run_schema) =
            format_single_tool(&run_entry, wire_format, &mut meta_budget);
        let meta_bytes = serde_json::to_vec(&find_wire).map(|v| v.len()).unwrap_or(0)
            + serde_json::to_vec(&run_wire).map(|v| v.len()).unwrap_or(0);

        let count_limit = wire_format
            .max_inline_tools
            .map(|c| c.saturating_sub(2))
            .unwrap_or(total_permitted_tools);
        let byte_limit = wire_format
            .max_schema_bytes
            .map(|b| b.saturating_sub(meta_bytes))
            .unwrap_or(usize::MAX);

        let mut used_bytes = 0usize;
        for (id, wire_decl, spec, lowered, sz) in all_formatted {
            tool_schemas_by_name.insert(id, lowered);
            if wire_tools.len() < count_limit {
                if used_bytes.saturating_add(sz) <= byte_limit {
                    used_bytes += sz;
                    wire_tools.push(wire_decl);
                    live_specs.push(spec);
                }
            }
        }
        tool_schemas_by_name.insert(FIND_TOOLS_NAME.to_string(), find_schema);
        tool_schemas_by_name.insert(RUN_TOOL_NAME.to_string(), run_schema);
        wire_tools.push(find_wire);
        wire_tools.push(run_wire);
        live_specs.push(find_spec);
        live_specs.push(run_spec);
        if !mutating_tool_names.iter().any(|m| m == RUN_TOOL_NAME) {
            mutating_tool_names.push(RUN_TOOL_NAME.to_string());
        }
    } else {
        for (id, wire_decl, spec, lowered, _) in all_formatted {
            tool_schemas_by_name.insert(id, lowered);
            wire_tools.push(wire_decl);
            live_specs.push(spec);
        }
    }

    let mut sections: Vec<String> = Vec::new();
    if let Some(pre) = caller_identity_preamble.map(str::trim).filter(|s| !s.is_empty()) {
        sections.push(pre.to_string());
    }
    sections.extend(cat.instructions.iter().cloned());
    if progressive_discovery_active {
        sections.push(format!(
            "Additional permitted tools are available beyond the {} shown inline. Call {} to find them and {} to run them.",
            wire_tools.len().saturating_sub(2),
            FIND_TOOLS_NAME,
            RUN_TOOL_NAME
        ));
    }
    let shared_instructions = sections.join("\n\n");
    let wire_schema_bytes = serde_json::to_vec(&wire_tools).map(|v| v.len()).unwrap_or(0);
    let inline_tools_count = wire_tools.len();

    FormattedTools {
        wire_tools,
        live_specs,
        shared_instructions,
        mutating_tool_names,
        tool_schemas_by_name,
        progressive_discovery_active,
        total_permitted_tools,
        inline_tools_count,
        format_us: started.elapsed().as_micros() as u64,
        wire_schema_bytes,
    }
}

/// 2. Lower a JSON Schema node losslessly according to `SchemaLoweringRules`.
pub fn lower_json_schema(
    schema: &Value,
    rules: &SchemaLoweringRules,
    enum_budget_left: &mut usize,
) -> Value {
    // An unconstrained transport can use the original schema, including nested unions.
    if !rules.flatten_type_arrays && !rules.flatten_any_of && !rules.strip_additional_properties
        && !rules.strict_all_required && rules.max_enum_budget_chars.is_none()
    {
        return schema.clone();
    }
    let Some(src) = schema.as_object() else {
        return schema.clone();
    };
    let mut obj = src.clone();

    if rules.strip_additional_properties {
        obj.remove("additionalProperties");
    }

    // Flatten `anyOf` / `oneOf` into a single wire-compatible branch when required.
    if rules.flatten_any_of {
        let union_key = if obj.contains_key("anyOf") {
            Some("anyOf")
        } else if obj.contains_key("oneOf") {
            Some("oneOf")
        } else {
            None
        };
        if let Some(ukey) = union_key {
            if let Some(Value::Array(variants)) = obj.remove(ukey) {
                let mut has_null = false;
                let mut non_null: Vec<Value> = Vec::new();
                for v in variants {
                    if v.get("type").and_then(Value::as_str) == Some("null") {
                        has_null = true;
                    } else {
                        non_null.push(lower_json_schema(&v, rules, enum_budget_left));
                    }
                }
                if non_null.len() == 1 {
                    if let Value::Object(branch) = non_null.remove(0) {
                        for (k, v) in branch {
                            obj.entry(k).or_insert(v);
                        }
                    }
                    if has_null {
                        if rules.flatten_type_arrays {
                            obj.insert("nullable".to_string(), Value::Bool(true));
                        } else if let Some(t) = obj.get("type").and_then(Value::as_str).map(String::from) {
                            obj.insert("type".to_string(), json!([t, "null"]));
                        }
                    }
                } else if !non_null.is_empty() {
                    let type_names: Vec<String> = non_null
                        .iter()
                        .filter_map(|v| v.get("type").and_then(Value::as_str).map(String::from))
                        .collect();
                    let chosen = non_null
                        .iter()
                        .find(|v| v.get("type").and_then(Value::as_str) == Some("string"))
                        .cloned()
                        .unwrap_or_else(|| non_null[0].clone());
                    if let Value::Object(branch) = chosen {
                        for (k, v) in branch {
                            obj.entry(k).or_insert(v);
                        }
                    }
                    if !type_names.is_empty() {
                        let hint = format!(" (accepts: {})", type_names.join(" or "));
                        append_description_hint(&mut obj, &hint);
                    }
                    if has_null && rules.flatten_type_arrays {
                        obj.insert("nullable".to_string(), Value::Bool(true));
                    }
                }
            }
        }
    } else {
        for ukey in ["anyOf", "oneOf"] {
            if let Some(Value::Array(variants)) = obj.get(ukey).cloned() {
                let lowered: Vec<Value> = variants
                    .iter()
                    .map(|v| lower_json_schema(v, rules, enum_budget_left))
                    .collect();
                obj.insert(ukey.to_string(), Value::Array(lowered));
            }
        }
    }

    // Flatten `type: ["string", "null"]` or multi-type arrays when required.
    if rules.flatten_type_arrays {
        if let Some(Value::Array(types)) = obj.get("type").cloned() {
            let mut has_null = false;
            let mut non_null: Vec<String> = Vec::new();
            for t in types {
                if let Some(s) = t.as_str() {
                    if s == "null" {
                        has_null = true;
                    } else {
                        non_null.push(s.to_string());
                    }
                }
            }
            let primary = if non_null.iter().any(|t| t == "string") {
                "string".to_string()
            } else {
                non_null
                    .first()
                    .cloned()
                    .unwrap_or_else(|| "string".to_string())
            };
            obj.insert("type".to_string(), Value::String(primary));
            if has_null {
                obj.insert("nullable".to_string(), Value::Bool(true));
            }
            if non_null.len() > 1 {
                let hint = format!(" (accepts: {})", non_null.join(" or "));
                append_description_hint(&mut obj, &hint);
            }
        }
    }

    // Recurse into `items`.
    if let Some(items) = obj.get("items").cloned() {
        obj.insert(
            "items".to_string(),
            lower_json_schema(&items, rules, enum_budget_left),
        );
    }

    // Recurse into `additionalProperties` if it is a schema object and not stripped.
    if !rules.strip_additional_properties {
        if let Some(ap @ Value::Object(_)) = obj.get("additionalProperties").cloned() {
            obj.insert(
                "additionalProperties".to_string(),
                lower_json_schema(&ap, rules, enum_budget_left),
            );
        }
    }

    // Recurse into `properties` and enforce `strict_all_required` if configured.
    let is_object = obj.get("type").and_then(Value::as_str) == Some("object")
        || obj.contains_key("properties");
    if let Some(Value::Object(props)) = obj.get("properties").cloned() {
        let orig_required: HashSet<String> = obj
            .get("required")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|v| v.as_str().map(String::from))
            .collect();

        let mut new_props = Map::new();
        let mut all_keys: Vec<String> = props.keys().cloned().collect();
        all_keys.sort();
        for key in &all_keys {
            let mut lowered_prop = lower_json_schema(&props[key], rules, enum_budget_left);
            if rules.strict_all_required && !orig_required.contains(key) {
                make_schema_nullable(&mut lowered_prop, rules.flatten_type_arrays);
            }
            new_props.insert(key.clone(), lowered_prop);
        }
        obj.insert("properties".to_string(), Value::Object(new_props));

        if rules.strict_all_required {
            obj.insert(
                "required".to_string(),
                Value::Array(all_keys.into_iter().map(Value::String).collect()),
            );
            if !rules.strip_additional_properties {
                obj.insert("additionalProperties".to_string(), Value::Bool(false));
            }
        }
    } else if is_object && rules.strict_all_required {
        obj.entry("properties".to_string())
            .or_insert_with(|| Value::Object(Map::new()));
        obj.entry("required".to_string())
            .or_insert_with(|| Value::Array(Vec::new()));
        if !rules.strip_additional_properties {
            obj.insert("additionalProperties".to_string(), Value::Bool(false));
        }
    }

    // Enforce cumulative enum character budget when configured.
    if rules.max_enum_budget_chars.is_some() {
        if let Some(Value::Array(values)) = obj.get("enum").cloned() {
            let labels: Vec<String> = values
                .iter()
                .map(|v| match v {
                    Value::String(s) => s.clone(),
                    other => other.to_string(),
                })
                .collect();
            let cost: usize = labels.iter().map(|s| s.len()).sum();
            if cost <= *enum_budget_left {
                *enum_budget_left -= cost;
            } else {
                obj.remove("enum");
                obj.entry("type".to_string())
                    .or_insert_with(|| Value::String("string".to_string()));
                let hint = format!(" (allowed values: {})", labels.join(", "));
                append_description_hint(&mut obj, &hint);
            }
        }
    }

    Value::Object(obj)
}

fn append_description_hint(obj: &mut Map<String, Value>, hint: &str) {
    let existing = obj
        .get("description")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    if !existing.contains(hint) {
        obj.insert(
            "description".to_string(),
            Value::String(format!("{existing}{hint}").trim().to_string()),
        );
    }
}

fn make_schema_nullable(node: &mut Value, flatten_type_arrays: bool) {
    let Some(obj) = node.as_object_mut() else {
        return;
    };
    if flatten_type_arrays {
        obj.insert("nullable".to_string(), Value::Bool(true));
        return;
    }
    match obj.get("type").cloned() {
        Some(Value::String(t)) if t != "null" => {
            obj.insert("type".to_string(), json!([t, "null"]));
        }
        Some(Value::Array(mut arr)) => {
            if !arr.iter().any(|v| v.as_str() == Some("null")) {
                arr.push(Value::String("null".to_string()));
                obj.insert("type".to_string(), Value::Array(arr));
            }
        }
        None => {
            if let Some(Value::Array(mut variants)) = obj.get("anyOf").cloned() {
                if !variants
                    .iter()
                    .any(|v| v.get("type").and_then(Value::as_str) == Some("null"))
                {
                    variants.push(json!({ "type": "null" }));
                    obj.insert("anyOf".to_string(), Value::Array(variants));
                }
            }
        }
        _ => {}
    }
}

fn schema_allows_type(schema: &Value, expected: &str) -> bool {
    if schema.get("type").and_then(Value::as_str) == Some(expected) {
        return true;
    }
    if schema
        .get("type")
        .and_then(Value::as_array)
        .is_some_and(|arr| arr.iter().any(|v| v.as_str() == Some(expected)))
    {
        return true;
    }
    for key in ["anyOf", "oneOf"] {
        if schema
            .get(key)
            .and_then(Value::as_array)
            .is_some_and(|arr| arr.iter().any(|b| schema_allows_type(b, expected)))
        {
            return true;
        }
    }
    false
}

/// 3. Coerce stringified/XML scalar, array, or object arguments against the shared `inputSchema`.
pub fn coerce_tool_args(raw_args: &Value, input_schema: &Value) -> Map<String, Value> {
    let parsed_obj: Map<String, Value> = match raw_args {
        Value::Object(m) => m.clone(),
        Value::String(s) => serde_json::from_str::<Value>(s.trim())
            .ok()
            .and_then(|v| v.as_object().cloned())
            .unwrap_or_default(),
        _ => Map::new(),
    };
    let props = input_schema.get("properties").and_then(Value::as_object);
    let required: HashSet<&str> = input_schema
        .get("required")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect();

    let mut out = Map::new();
    for (k, v) in parsed_obj {
        // Dropping an explicit null for a nonempty selector can widen a filtered read.
        let field = props.and_then(|p| p.get(&k));
        if v.is_null() && !required.contains(k.as_str())
            && !field.is_some_and(|f| f["minLength"].as_u64().is_some_and(|n| n > 0))
        {
            continue;
        }
        let coerced = match field {
            Some(field_schema) => coerce_value_to_schema(v, field_schema),
            None => v,
        };
        out.insert(k, coerced);
    }
    out
}

fn coerce_value_to_schema(val: Value, schema: &Value) -> Value {
    match val {
        Value::String(ref s) => {
            let trimmed = s.trim();
            if schema_allows_type(schema, "boolean") {
                if trimmed.eq_ignore_ascii_case("true") {
                    return Value::Bool(true);
                }
                if trimmed.eq_ignore_ascii_case("false") {
                    return Value::Bool(false);
                }
            }
            if schema_allows_type(schema, "integer") {
                if let Ok(i) = trimmed.parse::<i64>() {
                    return json!(i);
                }
            }
            if schema_allows_type(schema, "number") {
                if let Ok(f) = trimmed.parse::<f64>() {
                    if let Some(num) = serde_json::Number::from_f64(f) {
                        return Value::Number(num);
                    }
                }
            }
            if schema_allows_type(schema, "array") {
                if trimmed.starts_with('[') {
                    if let Ok(Value::Array(arr)) = serde_json::from_str::<Value>(trimmed) {
                        return coerce_array_items(arr, schema);
                    }
                }
                if !schema_allows_type(schema, "string") && !trimmed.is_empty() {
                    return coerce_array_items(vec![Value::String(s.clone())], schema);
                }
            }
            if schema_allows_type(schema, "object") && trimmed.starts_with('{') {
                if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(trimmed) {
                    return Value::Object(coerce_tool_args(&Value::Object(map), schema));
                }
            }
            val
        }
        Value::Array(arr) => coerce_array_items(arr, schema),
        Value::Object(map) => {
            if schema.get("properties").is_some() {
                Value::Object(coerce_tool_args(&Value::Object(map), schema))
            } else {
                Value::Object(map)
            }
        }
        other => other,
    }
}

fn coerce_array_items(arr: Vec<Value>, schema: &Value) -> Value {
    let item_schema = schema.get("items").or_else(|| {
        schema
            .get("anyOf")
            .and_then(Value::as_array)
            .and_then(|branches| {
                branches
                    .iter()
                    .find(|b| b.get("type").and_then(Value::as_str) == Some("array"))
                    .and_then(|b| b.get("items"))
            })
    });
    match item_schema {
        Some(is) => Value::Array(
            arr.into_iter()
                .map(|item| coerce_value_to_schema(item, is))
                .collect(),
        ),
        None => Value::Array(arr),
    }
}

pub fn is_policy_or_user_denial_value(val: &Value) -> bool {
    if let Some(arr) = val.as_array() {
        return arr.iter().any(|item| {
            item.as_str()
                .map(|s| {
                    let lc = s.to_lowercase();
                    ["(blocked:", "(declined:", "(not done: the person", "policy denied"]
                        .iter()
                        .any(|no| lc.contains(no))
                })
                .unwrap_or(false)
        });
    }
    val.get("denied").and_then(Value::as_bool) == Some(true)
        || val.get("kicked").and_then(Value::as_bool) == Some(true)
        || val
            .get("reason")
            .and_then(Value::as_str)
            .map(|s| {
                let lc = s.to_lowercase();
                lc.contains("denied") || lc.contains("declined") || lc.contains("kicked")
            })
            .unwrap_or(false)
}

pub fn is_policy_or_user_denial_msg(msg: &str) -> bool {
    let lc = msg.to_lowercase();
    lc.contains("denied")
        || lc.contains("declined")
        || lc.contains("blocked:")
        || lc.contains("removed from this call")
        || lc.contains("stale turn")
        || msg == crate::computer_rpc::ONLY_THE_PERSON_ALLOWS_DRIVE
        || msg == crate::hub_ops::KICKED_REFUSAL_ERROR
        || lc.contains("taint_firewall")
}

/// Extract structured `ContentPart`s (text + image) from a canonical service answer.
pub fn extract_content_parts(mut answer: Value) -> (Vec<ContentPart>, Value) {
    let raw_clone = answer.clone();
    let mut take = |key: &str| answer.as_object_mut().and_then(|m| m.remove(key));
    let whole = take("jpeg").filter(Value::is_string);
    let extra_parts = take("parts");
    let said = answer.get("words").unwrap_or(&answer);
    let text = match said {
        Value::String(words) => words.clone(),
        Value::Array(lines) if !lines.is_empty() && lines.iter().all(Value::is_string) => lines
            .iter()
            .filter_map(Value::as_str)
            .collect::<Vec<_>>()
            .join("\n"),
        other => other.to_string(),
    };
    let mut parts = vec![ContentPart::Text(text)];
    if let Some(Value::String(jpeg)) = whole {
        parts.push(ContentPart::Image {
            mime_type: "image/jpeg".to_string(),
            base64_data: jpeg,
            caption: None,
        });
    }
    if let Some(Value::Array(arr)) = extra_parts {
        for part in arr {
            let caption = part.get("said").and_then(Value::as_str).map(String::from);
            if let Some(ref c) = caption {
                parts.push(ContentPart::Text(c.clone()));
            }
            if let (Some(data), Some(mime)) = (
                part.get("data").and_then(Value::as_str),
                part.get("type").and_then(Value::as_str),
            ) {
                parts.push(ContentPart::Image {
                    mime_type: mime.to_string(),
                    base64_data: data.to_string(),
                    caption,
                });
            }
        }
    }
    (parts, raw_clone)
}

/// 4. ONE canonical tool execution gate for EVERY transport (in-process WS, `Within`, and `tool_exec`).
pub fn run_tool(
    state: &ServiceState,
    caller: &ToolCaller,
    tool_name: &str,
    raw_args: &Value,
) -> ToolRunOutcome {
    run_tool_with_catalog(state, catalog(), caller, tool_name, raw_args, 0)
}

pub fn run_tool_with_catalog(
    state: &ServiceState,
    cat: &ToolsCatalog,
    caller: &ToolCaller,
    tool_name: &str,
    raw_args: &Value,
    depth: u8,
) -> ToolRunOutcome {
    let started = Instant::now();

    // A running chat can have an offered tool list from before the preference changed.
    if tool_name == VIRTUAL_DISPLAY_TOOL_NAME && !state.ai_desktops_enabled() {
        return error_outcome(
            tool_name,
            crate::computer_rpc::desks::DISABLED_BY_USER.to_string(),
            true,
            started,
        );
    }

    // Progressive discovery meta-tool: search permitted tools in catalog.
    if tool_name == FIND_TOOLS_NAME {
        let coerced = coerce_tool_args(raw_args, &find_tools_entry().input_schema);
        let query = coerced
            .get("query")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_lowercase();
        let limit = coerced
            .get("limit")
            .and_then(Value::as_u64)
            .unwrap_or(10)
            .clamp(1, 50) as usize;
        let matches: Vec<Value> = cat
            .tools
            .iter()
            .filter(|t| t.mcp_exposed && caller.permits(&t.id))
            .filter(|t| {
                query.is_empty()
                    || t.id.to_lowercase().contains(&query)
                    || t.description.to_lowercase().contains(&query)
            })
            .take(limit)
            .map(|t| {
                json!({
                    "name": t.id,
                    "description": t.description,
                    "inputSchema": t.input_schema,
                })
            })
            .collect();
        let val = json!({ "tools": matches, "count": matches.len() });
        return ToolRunOutcome {
            tool_name: tool_name.to_string(),
            ok: true,
            is_error: false,
            is_policy_denial: false,
            parts: vec![ContentPart::Text(val.to_string())],
            raw_value: val,
            coerce_us: started.elapsed().as_micros() as u64,
            run_ms: started.elapsed().as_millis() as u64,
        };
    }

    // Progressive discovery meta-tool: non-recursive dispatch (depth = 1).
    if tool_name == RUN_TOOL_NAME {
        if depth >= 1 {
            let msg = "xdive_run_tool cannot be called recursively.".to_string();
            return error_outcome(tool_name, msg, false, started);
        }
        let coerced = coerce_tool_args(raw_args, &run_tool_entry().input_schema);
        let Some(inner_name) = coerced
            .get("tool")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            return error_outcome(
                tool_name,
                "Missing required field `tool` for xdive_run_tool.".to_string(),
                false,
                started,
            );
        };
        if inner_name == RUN_TOOL_NAME || inner_name == FIND_TOOLS_NAME {
            return error_outcome(
                tool_name,
                format!("Tool `{inner_name}` cannot be invoked through xdive_run_tool."),
                false,
                started,
            );
        }
        let inner_args = coerced
            .get("arguments")
            .cloned()
            .unwrap_or_else(|| Value::Object(Map::new()));
        return run_tool_with_catalog(state, cat, caller, inner_name, &inner_args, depth + 1);
    }

    let Some(tool) = cat.find(tool_name) else {
        return error_outcome(
            tool_name,
            format!("There is no tool called {tool_name}. Look at the list of tools again."),
            false,
            started,
        );
    };

    if !caller.permits(&tool.id) {
        return error_outcome(
            tool_name,
            format!("Tool '{tool_name}' is not permitted for this caller."),
            true,
            started,
        );
    }

    if caller.client_id.is_none() {
        return error_outcome(tool_name, "A participant connection is required.".into(), true, started);
    }
    if tool.id != "xdive_leave_call" {
        if let Some(ref actor) = caller.actor_key {
            let mut probe = Map::new();
            probe.insert("actor_id".to_string(), Value::String(actor.clone()));
            if state.is_kicked_request(caller.client_id.as_deref(), &probe) {
                return error_outcome(
                    tool_name,
                    crate::hub_ops::KICKED_REFUSAL_ERROR.to_string(),
                    true,
                    started,
                );
            }
        }
    }

    if tool.service_action == "act" && raw_args.get("event").is_some() && raw_args.as_object().is_none_or(|a| a.len() != 1) {
        return error_outcome(tool_name, "Send one event without extra fields.".into(), true, started);
    }
    let coerce_start = Instant::now();
    let mut ask = coerce_tool_args(raw_args, &tool.input_schema);
    let coerce_us = coerce_start.elapsed().as_micros() as u64;
    ask.extend(tool.always.clone());

    let op = match tool.resolve_action(&mut ask) {
        Ok(op) => op,
        Err(why) => return error_outcome(tool_name, why, false, started),
    };

    // Only computer actions have an actor-scoped grant. Call control and all
    // other mutations retain their global turn check.
    if op != "act" && tool.is_mutating() && state.is_turn_number_stale(caller.turn_number) {
        return error_outcome(tool_name, crate::state::STALE_TURN.into(), true, started);
    }
    let client = caller.client_id.as_deref();
    let kind = caller.kind.as_deref();

    let answer: Result<Value, ServiceError> = match tool_name {
        "xdive_listen" => crate::socket::dispatch_op(state, "listen", &ask, client, kind)
            .map(|heard| format_listen_result(&heard)),
        "xdive_say" => run_say_tool(state, ask, client, kind),
        "xdive_decisions" => run_decisions_tool(state, &ask, client, kind),
        _ if op == "act" => {
            let turn = caller.action_turn.clone().unwrap_or_else(|| state.action_turn(caller.turn_number, None));
            crate::socket::dispatch_op_inner(state, &op, &ask, client, kind, false, Some(turn))
        }
        _ => crate::socket::dispatch_op(state, &op, &ask, client, kind),
    };

    let run_ms = started.elapsed().as_millis() as u64;
    match answer {
        Ok(value) => {
            let denied = is_policy_or_user_denial_value(&value);
            let (mut parts, raw_value) = extract_content_parts(value);
            if let Some(ContentPart::Text(words)) = parts.first_mut() {
                *words = tool.rewrite_action_names(words);
            }
            ToolRunOutcome {
                tool_name: tool_name.to_string(),
                ok: !denied,
                is_error: denied,
                is_policy_denial: denied,
                parts,
                raw_value,
                coerce_us,
                run_ms,
            }
        }
        Err(why) if tool_name == MAY_I_TOOL_NAME => {
            let val = json!({ "behavior": "deny", "message": why.message() });
            let (parts, raw_value) = extract_content_parts(val);
            ToolRunOutcome {
                tool_name: tool_name.to_string(),
                ok: true,
                is_error: false,
                is_policy_denial: false,
                parts,
                raw_value,
                coerce_us,
                run_ms,
            }
        }
        Err(why) => {
            let denied = matches!(why, ServiceError::Forbidden(_)) || is_policy_or_user_denial_msg(why.message());
            ToolRunOutcome {
                tool_name: tool_name.to_string(),
                ok: false,
                is_error: true,
                is_policy_denial: denied,
                parts: vec![ContentPart::Text(why.message().to_string())],
                raw_value: json!({ "ok": false, "error": why.message() }),
                coerce_us,
                run_ms,
            }
        }
    }
}

fn error_outcome(
    tool_name: &str,
    msg: String,
    is_policy_denial: bool,
    started: Instant,
) -> ToolRunOutcome {
    ToolRunOutcome {
        tool_name: tool_name.to_string(),
        ok: false,
        is_error: true,
        is_policy_denial,
        parts: vec![ContentPart::Text(msg.clone())],
        raw_value: json!({ "ok": false, "error": msg }),
        coerce_us: 0,
        run_ms: started.elapsed().as_millis() as u64,
    }
}

fn run_say_tool(
    state: &ServiceState,
    mut ask: Map<String, Value>,
    client: Option<&str>,
    kind: Option<&str>,
) -> Result<Value, ServiceError> {
    let wait = ask.remove("wait_s").filter(|w| !w.is_null());
    if ask.get("synthesize_only") != Some(&Value::Bool(true)) {
        if let Some(answer) = client.and_then(|id| state.is_answered_for(id)) {
            return Ok(answer);
        }
    }
    let mut said = crate::socket::dispatch_op(state, "say", &ask, client, kind)?;
    let Some(wait) = wait.filter(|_| said["kicked"] != true && said["answered"] != true) else {
        return Ok(said);
    };
    let listen_ask = Map::from_iter([("timeout_s".to_string(), wait)]);
    let heard = crate::socket::dispatch_op(state, "listen", &listen_ask, client, kind)?;
    let answer = heard["text"].as_str().map_or_else(
        || "Nobody has answered yet. What they say later reaches you as a message.".to_string(),
        |text| {
            format!("They say: {text}\nAnswer them the same way, so that they hear it here.")
        },
    );
    said["words"] = json!(
        [said["words"].as_str().unwrap_or(""), answer.as_str()]
            .join("\n")
            .trim()
    );
    Ok(said)
}

fn run_decisions_tool(
    state: &ServiceState,
    ask: &Map<String, Value>,
    client: Option<&str>,
    kind: Option<&str>,
) -> Result<Value, ServiceError> {
    let has = |key: &str| ask.contains_key(key);
    if has("decision_id") && (has("choice_id") || has("decision")) {
        return crate::socket::dispatch_op(state, "decision_respond", ask, client, kind);
    }
    if !has("title") && !has("options") && !has("question") {
        return crate::socket::dispatch_op(state, "decisions_list", ask, client, kind);
    }
    let mut asked = crate::state::question_in_words(ask);
    if let Some(cid) = client {
        for who in ["made_by", "worker_id"] {
            asked.entry(who).or_insert_with(|| json!(cid));
        }
    }
    crate::socket::dispatch_op(state, "decision_put", &asked, client, kind)
}

/// 5. Format a `ToolRunOutcome` into MCP / Chat Completions / Realtime / JSON wire format.
pub fn format_tool_result(outcome: &ToolRunOutcome, wire_format_name: &str) -> Value {
    let fmt = wire_format_by_name(wire_format_name);
    match fmt.result_shape.as_str() {
        "mcp_content" => {
            let content: Vec<Value> = outcome
                .parts
                .iter()
                .map(|part| match part {
                    ContentPart::Text(text) => json!({ "type": "text", "text": text }),
                    ContentPart::Image {
                        mime_type,
                        base64_data,
                        ..
                    } => json!({
                        "type": "image",
                        "data": base64_data,
                        "mimeType": mime_type,
                    }),
                })
                .collect();
            json!({ "content": content, "isError": outcome.is_error })
        }
        "chat_tool_message" => {
            if outcome.is_error {
                json!({
                    "ok": false,
                    "is_error": true,
                    "error": outcome.joined_text(),
                })
            } else {
                json!({
                    "ok": true,
                    "is_error": false,
                    "text": outcome.joined_text(),
                })
            }
        }
        _ => {
            if outcome.is_error {
                json!({
                    "ok": false,
                    "error": outcome.joined_text(),
                    "denied": outcome.is_policy_denial,
                })
            } else {
                json!({
                    "ok": true,
                    "words": outcome.joined_text(),
                    "value": outcome.raw_value,
                })
            }
        }
    }
}

/// Structured HTTP chat failure so callers can distinguish connection vs status vs empty replies.
#[derive(Debug, Clone)]
pub struct ChatTurnError {
    pub message: String,
    pub why: &'static str,
    pub status: Option<u16>,
}

impl ChatTurnError {
    pub fn broken(message: String) -> Self {
        Self {
            message,
            why: "broke",
            status: None,
        }
    }
}

fn control_socket_call(
    socket_path: &Path,
    token: Option<&str>,
    client_id: &str,
    op: &str,
    extra: &Map<String, Value>,
    timeout: Duration,
) -> Result<Value, String> {
    let mut stream = UnixStream::connect(socket_path).map_err(|e| format!("control socket connect: {e}"))?;
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let _ = stream.set_read_timeout(Some(timeout));
    let line = build_control_request(op, client_id, Some("local-session"), &json!({}), Some(extra), token);
    stream
        .write_all(line.as_bytes())
        .and_then(|()| stream.flush())
        .map_err(|e| format!("control socket write: {e}"))?;
    let mut reader = BufReader::new(stream);
    let mut reply = String::new();
    if !matches!(reader.read_line(&mut reply), Ok(n) if n > 0) {
        return Err("empty control socket reply".to_string());
    }
    let unwrapped = unwrap_control_response(&reply, token.is_some())?;
    if unwrapped.get("handled").and_then(Value::as_bool) == Some(true) {
        Ok(unwrapped.get("value").cloned().unwrap_or(Value::Null))
    } else {
        Err("control socket call unhandled".to_string())
    }
}

fn strip_data_images(said: &str) -> String {
    let is_picture = |c: char| c.is_ascii_alphanumeric() || "/\\+=:;,".contains(c);
    let mut parts = said.split("data:image");
    let first = parts.next().unwrap_or_default().to_string();
    parts.fold(first, |kept, part| {
        kept + "(the picture)" + part.trim_start_matches(is_picture)
    })
}

/// 6. Shared multi-hop Chat Completions tool loop backed by `"tool_catalog"` and `"tool_exec"`.
pub fn run_chat_completions_turn_with_tools(
    endpoint_url: &str,
    model: &str,
    headers: &[(String, String)],
    messages: &mut Vec<Value>,
    socket_path: Option<&Path>,
    socket_token: Option<&str>,
    client_id: &str,
    wire_format: &WireToolFormat,
    max_tool_hops: usize,
) -> Result<String, ChatTurnError> {
    let mut wire_tools: Option<Vec<Value>> = None;
    let mut shared_instructions: Option<String> = None;

    if let Some(sock) = socket_path {
        let mut ask = Map::new();
        ask.insert(
            "wire_format".to_string(),
            Value::String(wire_format.wire_format.clone()),
        );
        if let Ok(cat_resp) = control_socket_call(
            sock,
            socket_token,
            client_id,
            "tool_catalog",
            &ask,
            Duration::from_secs(5),
        ) {
            if let Some(tools_arr) = cat_resp.get("tools").and_then(Value::as_array) {
                if !tools_arr.is_empty() {
                    wire_tools = Some(tools_arr.clone());
                }
            }
            if let Some(instr) = cat_resp
                .get("instructions")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                shared_instructions = Some(instr.to_string());
            }
        }
    }

    // Attach shared instructions to the leading system message if tools are active.
    if let Some(instr) = shared_instructions {
        if let Some(first_sys) = messages
            .first_mut()
            .filter(|m| m.get("role").and_then(Value::as_str) == Some("system"))
        {
            if let Some(existing) = first_sys.get("content").and_then(Value::as_str) {
                if !existing.contains(&instr) {
                    first_sys["content"] = Value::String(format!("{existing}\n\n{instr}"));
                }
            }
        } else {
            messages.insert(0, json!({ "role": "system", "content": instr }));
        }
    }

    let header_refs: Vec<(&str, &str)> = headers
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();
    let hop_cap = max_tool_hops.max(1);
    let mut repeated_calls: HashMap<String, usize> = HashMap::new();

    for hop in 0..=hop_cap {
        let mut req_obj = Map::new();
        req_obj.insert("model".to_string(), Value::String(model.to_string()));
        req_obj.insert("messages".to_string(), Value::Array(messages.clone()));
        req_obj.insert("stream".to_string(), Value::Bool(false));
        if let Some(ref tools) = wire_tools {
            if hop < hop_cap {
                req_obj.insert("tools".to_string(), Value::Array(tools.clone()));
            }
        }
        let body = serde_json::to_string(&Value::Object(req_obj))
            .map_err(|e| ChatTurnError::broken(format!("failed to serialize chat request: {e}")))?;

        let (status_code, body_str) = simple_json_request(
            endpoint_url.trim(),
            "POST",
            &body,
            &header_refs,
            // Whoever asks waits longer than the model on this Mac may take, or its first answer is lost.
            crate::litert_coreai::ANSWERS_WITHIN + Duration::from_secs(10),
        )
        .map_err(|err| ChatTurnError {
            why: match err {
                NoAnswer::NotThere(_) => "not_there",
                NoAnswer::TooSlow => "too_slow",
                NoAnswer::Broke(_) => "broke",
            },
            message: format!("{err:?}"),
            status: None,
        })?;

        if !(200..300).contains(&status_code) {
            let error: Value = serde_json::from_str(&body_str).unwrap_or_default();
            let why = match (
                error["error"]["type"].as_str(),
                error["error"]["code"].as_str(),
            ) {
                (Some("xdive_local_model"), Some("missing")) => "missing",
                (Some("xdive_local_model"), Some("load")) => "load",
                (Some("xdive_local_model"), Some("local_answer")) => "local_answer",
                (Some("xdive_local_model"), Some("empty")) => "empty",
                _ => "refused",
            };
            return Err(ChatTurnError {
                message: format!(
                    "local LLM HTTP {status_code}: {}",
                    strip_data_images(body_str.trim())
                ),
                why,
                status: Some(status_code),
            });
        }

        let parsed: Value = serde_json::from_str(body_str.trim())
            .map_err(|e| ChatTurnError::broken(format!("invalid JSON from local LLM server: {e}")))?;
        let Some(msg) = parsed.pointer("/choices/0/message") else {
            return Err(ChatTurnError {
                message: "local LLM response missing choices[0].message".to_string(),
                why: "empty",
                status: None,
            });
        };

        let tool_calls = msg
            .get("tool_calls")
            .and_then(Value::as_array)
            .filter(|arr| !arr.is_empty());

        if let (Some(calls), Some(sock)) = (tool_calls, socket_path.filter(|_| hop < hop_cap)) {
            messages.push(msg.clone());
            for tc in calls {
                let call_id = tc
                    .get("id")
                    .and_then(Value::as_str)
                    .unwrap_or("call_0")
                    .to_string();
                let tool_name = tc
                    .pointer("/function/name")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                let raw_args = tc
                    .pointer("/function/arguments")
                    .cloned()
                    .unwrap_or_else(|| json!({}));
                let parsed_args = match raw_args {
                    Value::String(ref s) => {
                        serde_json::from_str::<Value>(s.trim()).unwrap_or_else(|_| json!({}))
                    }
                    other => other,
                };
                let sig = format!("{tool_name}:{}", parsed_args);
                let count = repeated_calls.entry(sig).or_insert(0);
                *count += 1;

                let tool_content = if *count > 2 {
                    json!({
                        "ok": false,
                        "error": format!("Stopped repeated identical call to {tool_name}. Answer the person directly now.")
                    })
                    .to_string()
                } else {
                    let mut exec_ask = Map::new();
                    exec_ask.insert("tool".to_string(), Value::String(tool_name.clone()));
                    exec_ask.insert("arguments".to_string(), parsed_args);
                    exec_ask.insert(
                        "wire_format".to_string(),
                        Value::String(wire_format.wire_format.clone()),
                    );
                    match control_socket_call(
                        sock,
                        socket_token,
                        client_id,
                        "tool_exec",
                        &exec_ask,
                        Duration::from_secs(120),
                    ) {
                        Ok(val) => val.to_string(),
                        Err(err) => json!({ "ok": false, "error": err }).to_string(),
                    }
                };
                messages.push(json!({
                    "role": "tool",
                    "tool_call_id": call_id,
                    "name": tool_name,
                    "content": tool_content,
                }));
            }
            continue;
        }

        return msg
            .get("content")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .ok_or_else(|| ChatTurnError {
                message: "local LLM response missing choices[0].message.content".to_string(),
                why: "empty",
                status: None,
            });
    }

    Err(ChatTurnError {
        message: "local LLM exceeded maximum tool hops without a final text reply".to_string(),
        why: "empty",
        status: None,
    })
}
