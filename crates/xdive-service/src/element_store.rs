//! Pattern 108 `ElementTableStore` — snapshot + delta store for OS Accessibility trees.
//!
//! Mirrors `XdiveCore/ElementTable.swift` (`capacity = 8`, `stable_key` excluding `.value` so
//! typing into a field never invalidates identity) and strips `AXSecureTextField` values on
//! ingest so secrets never reach prompts, `check()`, or `computer.escalated`.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet};

pub const DEFAULT_TABLE_STORE_CAPACITY: usize = 8;
pub const DEFAULT_REDACT_SECURE_ROLES: &[&str] = &["AXSecureTextField"];

/// Stable Pattern 108 element record kept in `ElementTableStore`.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct AxElementRecord {
    pub n: u32,
    /// Deterministic hash over `(role, title, label, placeholder, ax_id, layer)` — EXCLUDES `.value`!
    pub stable_key: String,
    pub role: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subrole: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ax_id: Option<String>,
    /// Always `None` for secure fields (`AXSecureTextField` or `secure: true`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub help: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ancestor: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dialog: Option<String>,
    /// Where it is: the nearest thing around it that has a name, else its window's title.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inside: Option<String>,
    /// For matching fields only inside this read. Never part of a public element description.
    #[serde(skip)]
    pub window_group: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    /// Open DATA layer tag (`"menu"`, `"popover"`, `"sheet"`, `"dialog"`, or custom).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub layer: Option<String>,
    pub enabled: bool,
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

impl AxElementRecord {
    /// Center point `(cx, cy)` in screenshot coordinates.
    pub fn center(&self) -> (i32, i32) {
        (self.x + self.w / 2, self.y + self.h / 2)
    }

    /// What it is called: its title, else the best there is. A text without a title is called what it says.
    pub fn display_name(&self) -> &str {
        [&self.title, &self.label, &self.placeholder, &self.value, &self.help, &self.ax_id, &self.ancestor]
            .into_iter()
            .find_map(|name| name.as_deref().filter(|name| !name.is_empty()))
            .unwrap_or("")
    }

    /// Everything it is called, not what stands in it.
    pub fn all_names(&self) -> String {
        [&self.title, &self.label, &self.placeholder, &self.help, &self.ax_id].into_iter().flatten().cloned().collect::<Vec<_>>().join(" ")
    }

    pub fn is_secure(&self, redact_roles: &[String]) -> bool {
        is_secure_role_or_subrole(
            &self.role,
            self.subrole.as_deref(),
            false,
            redact_roles,
        )
    }

    /// Compact single-line representation for LLM prompts (never includes secure values).
    pub fn to_compact_line(&self, redact_roles: &[String]) -> String {
        let mut s = format!("#{} {}", self.n, self.role);
        let name = self.display_name();
        if !name.is_empty() {
            s.push_str(&format!(" \"{}\"", name.replace('"', "'")));
        }
        if !self.is_secure(redact_roles) {
            if let Some(ref v) = self.value {
                if !v.is_empty() {
                    let clipped: String = v.chars().take(60).collect();
                    s.push_str(&format!(" = \"{}\"", clipped.replace('"', "'")));
                }
            }
        }
        if !self.enabled {
            s.push_str(" (disabled)");
        }
        if let Some(ref layer) = self.layer {
            if !layer.is_empty() {
                s.push_str(&format!(" (in {layer})"));
            }
        } else if let Some(ref anc) = self.ancestor {
            if !anc.is_empty() && anc != name {
                s.push_str(&format!(" (ancestor: '{anc}')"));
            }
        }
        s
    }

    /// Convert to JSON while guaranteeing secure field values are stripped.
    pub fn to_safe_json(&self, redact_roles: &[String]) -> Value {
        let secure = self.is_secure(redact_roles);
        let mut obj = serde_json::Map::new();
        obj.insert("n".to_string(), json!(self.n));
        obj.insert("stable_key".to_string(), json!(self.stable_key));
        obj.insert("role".to_string(), json!(self.role));
        if let Some(ref v) = self.subrole {
            obj.insert("subrole".to_string(), json!(v));
        }
        if let Some(ref v) = self.title {
            obj.insert("title".to_string(), json!(v));
        }
        if let Some(ref v) = self.label {
            obj.insert("label".to_string(), json!(v));
        }
        if let Some(ref v) = self.placeholder {
            obj.insert("placeholder".to_string(), json!(v));
        }
        if let Some(ref v) = self.ax_id {
            obj.insert("id".to_string(), json!(v));
        }
        if !secure {
            if let Some(ref v) = self.value {
                obj.insert("value".to_string(), json!(v));
            }
        }
        if let Some(ref v) = self.help {
            obj.insert("help".to_string(), json!(v));
        }
        if let Some(ref v) = self.ancestor {
            obj.insert("ancestor".to_string(), json!(v));
        }
        if let Some(ref v) = self.dialog {
            obj.insert("dialog".to_string(), json!(v));
        }
        if let Some(ref v) = self.inside {
            obj.insert("inside".to_string(), json!(v));
        }
        if let Some(ref v) = self.app {
            obj.insert("app".to_string(), json!(v));
        }
        if let Some(ref v) = self.layer {
            obj.insert("layer".to_string(), json!(v));
        }
        obj.insert("enabled".to_string(), json!(self.enabled));
        obj.insert("x".to_string(), json!(self.x));
        obj.insert("y".to_string(), json!(self.y));
        obj.insert("w".to_string(), json!(self.w));
        obj.insert("h".to_string(), json!(self.h));
        Value::Object(obj)
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct AxSnapshotTable {
    pub table_id: String,
    pub frame_seq: u32,
    pub width: u32,
    pub height: u32,
    pub truncated: bool,
    pub ts_ms: i64,
    pub elements: Vec<AxElementRecord>,
    /// The app keeps this list too, so it knows a thing by its number here.
    pub is_kept: bool,
    /// A program was just asked for its names and doesn't say them yet: a moment later there is more.
    #[serde(default)]
    pub names_are_coming: bool,
    /// The things of one app, also those its own windows cover. Else it is the whole screen, as far as it is seen.
    #[serde(default)]
    pub is_one_app: bool,
    /// The places of the windows, front first: `[x, y, width, height]`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub windows: Vec<[i32; 4]>,
    /// Which of them belong to an app that is closed to AIs.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub closed: Vec<usize>,
    /// Where a press without a place would land.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pointer: Option<(i32, i32)>,
    /// Where the person's own pointer is.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub persons_pointer: Option<(i32, i32)>,
    /// What has the keyboard, and the button Return presses in its window.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub has_keyboard: Option<AxElementRecord>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub return_presses: Option<AxElementRecord>,
    /// The title of the window that has the keyboard.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keys_window: Option<String>,
}

impl AxSnapshotTable {
    /// Two windows of the app lie at this place. The list doesn't say which is in front, and what is may not be in it.
    pub fn lies_over_another(&self, (x, y): (i32, i32)) -> bool {
        let here = |el: &&AxElementRecord| el.role == "AXWindow" && (el.x..el.x + el.w).contains(&x) && (el.y..el.y + el.h).contains(&y);
        self.is_one_app && self.elements.iter().filter(here).count() > 1
    }

    /// The middle of the window in front, else of the picture.
    pub fn middle(&self) -> Option<(i32, i32)> {
        let [x, y, w, h] = self.windows.first().copied().unwrap_or([0, 0, self.width as i32, self.height as i32]);
        (w > 0 && h > 0).then_some((x + w / 2, y + h / 2))
    }

    /// The window in front at this place belongs to an app that is closed to AIs. What lies under it isn't what a click would reach.
    pub fn is_closed(&self, (x, y): (i32, i32)) -> bool {
        let here = |[left, top, w, h]: &[i32; 4]| (*left..left + w).contains(&x) && (*top..top + h).contains(&y);
        self.windows.iter().position(here).is_some_and(|front| self.closed.contains(&front))
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AxValueChange {
    pub n: u32,
    pub stable_key: String,
    pub role: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub old_value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub new_value: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AxEnabledChange {
    pub n: u32,
    pub stable_key: String,
    pub role: String,
    pub name: String,
    pub old_enabled: bool,
    pub new_enabled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AxSnapshotDelta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base_table_id: Option<String>,
    pub table_id: String,
    pub frame_seq: u32,
    pub unchanged: bool,
    pub added: Vec<AxElementRecord>,
    pub removed_keys: Vec<String>,
    pub changed_values: Vec<AxValueChange>,
    pub changed_enabled: Vec<AxEnabledChange>,
}

impl AxSnapshotDelta {
    pub fn is_empty(&self) -> bool {
        self.unchanged
            || (self.added.is_empty()
                && self.removed_keys.is_empty()
                && self.changed_values.is_empty()
                && self.changed_enabled.is_empty())
    }

    pub fn to_compact_text(&self, max_items: usize, redact_roles: &[String]) -> String {
        if self.unchanged || self.is_empty() {
            return format!(
                "No AX changes (table={}, frame_seq={}).",
                self.table_id, self.frame_seq
            );
        }
        let mut lines = Vec::new();
        lines.push(format!(
            "AX delta ({} -> {}, frame_seq={}):",
            self.base_table_id.as_deref().unwrap_or("none"),
            self.table_id,
            self.frame_seq
        ));
        let mut remaining = max_items.max(1);
        for el in &self.added {
            if remaining == 0 {
                break;
            }
            lines.push(format!("+ {}", el.to_compact_line(redact_roles)));
            remaining -= 1;
        }
        for key in &self.removed_keys {
            if remaining == 0 {
                break;
            }
            lines.push(format!("- removed key={key}"));
            remaining -= 1;
        }
        for vc in &self.changed_values {
            if remaining == 0 {
                break;
            }
            if is_secure_role_or_subrole(&vc.role, None, false, redact_roles) {
                continue;
            }
            lines.push(format!(
                "~ #{} {} \"{}\": value \"{}\" -> \"{}\"",
                vc.n,
                vc.role,
                vc.name,
                vc.old_value.as_deref().unwrap_or(""),
                vc.new_value.as_deref().unwrap_or("")
            ));
            remaining -= 1;
        }
        for ec in &self.changed_enabled {
            if remaining == 0 {
                break;
            }
            lines.push(format!(
                "~ #{} {} \"{}\": enabled {} -> {}",
                ec.n, ec.role, ec.name, ec.old_enabled, ec.new_enabled
            ));
            remaining -= 1;
        }
        lines.join("\n")
    }
}

/// Bounded ring store of `AxSnapshotTable` entries with `unchanged: true` fast path and deltas.
#[derive(Clone)]
pub struct ElementTableStore {
    capacity: usize,
    order: Vec<String>,
    tables: BTreeMap<String, AxSnapshotTable>,
    by_n: HashMap<String, HashMap<u32, usize>>,
    last_delta: Option<AxSnapshotDelta>,
    latest_frame_seq: u32,
    counter: u64,
    table_version: u64,
}

impl Default for ElementTableStore {
    fn default() -> Self {
        Self::new(DEFAULT_TABLE_STORE_CAPACITY)
    }
}

impl ElementTableStore {
    pub fn new(capacity: usize) -> Self {
        Self {
            capacity: capacity.max(1),
            order: Vec::new(),
            tables: BTreeMap::new(),
            by_n: HashMap::new(),
            last_delta: None,
            latest_frame_seq: 0,
            counter: 0,
            table_version: 0,
        }
    }

    pub fn capacity(&self) -> usize {
        self.capacity
    }

    pub fn table_count(&self) -> usize {
        self.order.len()
    }

    pub fn latest_frame_seq(&self) -> u32 {
        self.latest_frame_seq
    }

    pub fn table_version(&self) -> u64 {
        self.table_version
    }

    pub fn latest_table_id(&self) -> Option<&str> {
        self.order.last().map(|s| s.as_str())
    }

    pub fn latest(&self) -> Option<&AxSnapshotTable> {
        let id = self.order.last()?;
        self.tables.get(id)
    }

    pub fn latest_delta(&self) -> Option<&AxSnapshotDelta> {
        self.last_delta.as_ref()
    }

    pub fn lookup_table(&self, table_id: &str) -> Option<&AxSnapshotTable> {
        self.tables.get(table_id)
    }

    pub fn lookup_element(&self, table_id: &str, n: u32) -> Option<&AxElementRecord> {
        let idx = *self.by_n.get(table_id)?.get(&n)?;
        self.tables.get(table_id)?.elements.get(idx)
    }

    pub fn invalidate_table(&mut self, table_id: &str) -> bool {
        let existed = self.tables.remove(table_id).is_some();
        self.by_n.remove(table_id);
        self.order.retain(|id| id != table_id);
        existed
    }

    /// Ingest an `ax.elements` or `ax.result` wire JSON payload from `/v1/session`.
    /// Preserves `table_id`, `frame_seq`, `[width, height]`, `truncated`, and handles
    /// `unchanged: true` without reallocating or dropping elements.
    pub fn ingest_ax_payload(
        &mut self,
        data: &Value,
        ts_ms: i64,
        redact_roles: &[String],
    ) -> AxSnapshotDelta {
        let frame_seq = data
            .get("frame_seq")
            .or_else(|| data.get("seq"))
            .and_then(|v| v.as_u64())
            .map(|v| v as u32)
            .unwrap_or(self.latest_frame_seq);
        if frame_seq > self.latest_frame_seq {
            self.latest_frame_seq = frame_seq;
        }

        let explicit_table_id = data
            .get("table")
            .or_else(|| data.get("table_id"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);

        let unchanged = data
            .get("unchanged")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        if unchanged {
            let tid = explicit_table_id
                .or_else(|| self.order.last().cloned())
                .unwrap_or_else(|| "e0".to_string());
            if let Some(tbl) = self.tables.get_mut(&tid) {
                tbl.frame_seq = frame_seq;
                tbl.ts_ms = ts_ms;
            }
            let delta = AxSnapshotDelta {
                base_table_id: Some(tid.clone()),
                table_id: tid,
                frame_seq,
                unchanged: true,
                added: Vec::new(),
                removed_keys: Vec::new(),
                changed_values: Vec::new(),
                changed_enabled: Vec::new(),
            };
            self.last_delta = Some(delta.clone());
            return delta;
        }

        let (width, height) = data
            .get("frame")
            .and_then(|v| v.as_array())
            .and_then(|arr| {
                if arr.len() >= 2 {
                    Some((
                        arr[0].as_u64().unwrap_or(0) as u32,
                        arr[1].as_u64().unwrap_or(0) as u32,
                    ))
                } else {
                    None
                }
            })
            .or_else(|| self.latest().map(|t| (t.width, t.height)))
            .unwrap_or((0, 0));

        let truncated = data
            .get("truncated")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        let raw_elements = data
            .get("elements")
            .and_then(|v| v.as_array())
            .map(|a| a.as_slice())
            .unwrap_or(&[]);

        // A list of one app says once which app that is.
        let app = opt_str(data, "app");
        let mut elements = Vec::with_capacity(raw_elements.len());
        for (idx, raw) in raw_elements.iter().enumerate() {
            let mut el = parse_ax_element(raw, (idx + 1) as u32, redact_roles);
            el.app = el.app.or_else(|| app.clone());
            elements.push(el);
        }
        let keyboard = |key: &str| {
            let raw = data["keyboard"].get(key).filter(|raw| raw.is_object())?;
            let mut el = parse_ax_element(raw, 0, redact_roles);
            el.app = el.app.or_else(|| app.clone());
            Some(el)
        };
        let numbers = |value: &Value| value.as_array().map(|all| all.iter().filter_map(|n| n.as_f64().map(|n| n as i32)).collect::<Vec<_>>());

        let is_kept = explicit_table_id.is_some();
        let table_id = explicit_table_id.unwrap_or_else(|| {
            // Never a name the app gives its own lists (e1, e2): a number from this one must not press a thing of that one.
            self.counter += 1;
            format!("q{}", self.counter)
        });

        let prev_table = self.latest().cloned();
        let new_table = AxSnapshotTable {
            table_id: table_id.clone(),
            frame_seq,
            width,
            height,
            truncated,
            ts_ms,
            elements,
            is_kept,
            names_are_coming: data["coming"].as_bool().unwrap_or(false),
            is_one_app: app.is_some(),
            windows: data["windows"].as_array().map(|all| all.iter().filter_map(|rect| numbers(rect)?.try_into().ok()).collect()).unwrap_or_default(),
            closed: data["closed"].as_array().map(|all| all.iter().filter_map(|n| n.as_u64().map(|n| n as usize)).collect()).unwrap_or_default(),
            pointer: numbers(&data["pointer"]).and_then(|at| Some((*at.first()?, *at.get(1)?))),
            persons_pointer: numbers(&data["persons_pointer"]).and_then(|at| Some((*at.first()?, *at.get(1)?))),
            has_keyboard: keyboard("on"),
            return_presses: keyboard("return"),
            keys_window: data["keyboard"]["window"].as_str().filter(|title| !title.is_empty()).map(String::from),
        };

        let delta = compute_delta(prev_table.as_ref(), &new_table, redact_roles);

        let mut index_map = HashMap::with_capacity(new_table.elements.len());
        for (idx, el) in new_table.elements.iter().enumerate() {
            index_map.insert(el.n, idx);
        }

        self.order.retain(|id| id != &table_id);
        self.order.push(table_id.clone());
        self.tables.insert(table_id.clone(), new_table);
        self.by_n.insert(table_id, index_map);

        while self.order.len() > self.capacity {
            let oldest = self.order.remove(0);
            self.tables.remove(&oldest);
            self.by_n.remove(&oldest);
        }

        self.table_version = self.table_version.saturating_add(1);
        self.last_delta = Some(delta.clone());
        delta
    }

    /// Safe JSON representation of latest elements (capped, secure values stripped).
    pub fn latest_elements_safe_json(&self, max_elements: usize, redact_roles: &[String]) -> Vec<Value> {
        let Some(tbl) = self.latest() else {
            return Vec::new();
        };
        tbl.elements
            .iter()
            .take(max_elements)
            .map(|el| el.to_safe_json(redact_roles))
            .collect()
    }
}

/// Compute a Pattern 108 delta between `prev` and `next` snapshots.
pub fn compute_delta(
    prev: Option<&AxSnapshotTable>,
    next: &AxSnapshotTable,
    redact_roles: &[String],
) -> AxSnapshotDelta {
    let Some(base) = prev else {
        return AxSnapshotDelta {
            base_table_id: None,
            table_id: next.table_id.clone(),
            frame_seq: next.frame_seq,
            unchanged: false,
            added: next.elements.clone(),
            removed_keys: Vec::new(),
            changed_values: Vec::new(),
            changed_enabled: Vec::new(),
        };
    };

    let mut base_by_key: HashMap<&str, &AxElementRecord> = HashMap::with_capacity(base.elements.len());
    for el in &base.elements {
        base_by_key.entry(el.stable_key.as_str()).or_insert(el);
    }
    let mut next_keys: HashSet<&str> = HashSet::with_capacity(next.elements.len());
    let mut added = Vec::new();
    let mut changed_values = Vec::new();
    let mut changed_enabled = Vec::new();

    for el in &next.elements {
        next_keys.insert(el.stable_key.as_str());
        match base_by_key.get(el.stable_key.as_str()) {
            None => added.push(el.clone()),
            Some(old) => {
                let secure = is_secure_role_or_subrole(
                    &el.role,
                    el.subrole.as_deref(),
                    false,
                    redact_roles,
                );
                if !secure && old.value != el.value {
                    changed_values.push(AxValueChange {
                        n: el.n,
                        stable_key: el.stable_key.clone(),
                        role: el.role.clone(),
                        name: el.display_name().to_string(),
                        old_value: old.value.clone(),
                        new_value: el.value.clone(),
                    });
                }
                if old.enabled != el.enabled {
                    changed_enabled.push(AxEnabledChange {
                        n: el.n,
                        stable_key: el.stable_key.clone(),
                        role: el.role.clone(),
                        name: el.display_name().to_string(),
                        old_enabled: old.enabled,
                        new_enabled: el.enabled,
                    });
                }
            }
        }
    }

    let mut removed_keys = Vec::new();
    for el in &base.elements {
        if !next_keys.contains(el.stable_key.as_str()) {
            removed_keys.push(el.stable_key.clone());
        }
    }

    AxSnapshotDelta {
        base_table_id: Some(base.table_id.clone()),
        table_id: next.table_id.clone(),
        frame_seq: next.frame_seq,
        unchanged: false,
        added,
        removed_keys,
        changed_values,
        changed_enabled,
    }
}

/// Deterministic 64-bit FNV-1a hex hash over identity fields — EXCLUDES `.value`!
pub fn compute_stable_key(
    role: &str,
    title: Option<&str>,
    label: Option<&str>,
    placeholder: Option<&str>,
    ax_id: Option<&str>,
    layer: Option<&str>,
) -> String {
    let mut h: u64 = 0xcbf29ce484222325;
    for field in [
        role,
        title.unwrap_or(""),
        label.unwrap_or(""),
        placeholder.unwrap_or(""),
        ax_id.unwrap_or(""),
        layer.unwrap_or(""),
    ] {
        for b in field.as_bytes() {
            h ^= *b as u64;
            h = h.wrapping_mul(0x100000001b3);
        }
        // Field separator so ("ab","c") != ("a","bc")
        h ^= 0x1f;
        h = h.wrapping_mul(0x100000001b3);
    }
    format!("{h:016x}")
}

pub fn is_secure_role_or_subrole(
    role: &str,
    subrole: Option<&str>,
    explicit_secure: bool,
    redact_roles: &[String],
) -> bool {
    if explicit_secure {
        return true;
    }
    let role_lc = role.trim().to_ascii_lowercase();
    let sub_lc = subrole.map(|s| s.trim().to_ascii_lowercase());
    let check_list = |r: &str| {
        if redact_roles.is_empty() {
            DEFAULT_REDACT_SECURE_ROLES
                .iter()
                .any(|d| d.eq_ignore_ascii_case(r))
        } else {
            redact_roles.iter().any(|d| d.eq_ignore_ascii_case(r))
        }
    };
    if check_list(&role_lc) {
        return true;
    }
    if let Some(ref s) = sub_lc {
        if check_list(s) {
            return true;
        }
    }
    false
}

fn opt_str(v: &Value, key: &str) -> Option<String> {
    v.get(key)
        .and_then(|x| x.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
}

fn parse_ax_element(raw: &Value, fallback_n: u32, redact_roles: &[String]) -> AxElementRecord {
    let n = raw
        .get("n")
        .and_then(|v| v.as_u64())
        .map(|v| v as u32)
        .unwrap_or(fallback_n);
    let role = opt_str(raw, "role").unwrap_or_default();
    let subrole = opt_str(raw, "subrole");
    let explicit_secure = raw
        .get("secure")
        .or_else(|| raw.get("is_secure"))
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let secure = is_secure_role_or_subrole(&role, subrole.as_deref(), explicit_secure, redact_roles);

    let title = opt_str(raw, "title");
    let label = opt_str(raw, "label");
    let placeholder = opt_str(raw, "placeholder");
    let ax_id = opt_str(raw, "id").or_else(|| opt_str(raw, "ax_id"));
    let value = if secure {
        None
    } else {
        opt_str(raw, "value")
    };
    // A browser gives a choice of a page's own drop-down its words as a value. They are its name, and are judged as one.
    let (title, value) = match (title, value) {
        (None, words) if role == "AXMenuItem" && label.is_none() => (words, None),
        both => both,
    };
    let help = opt_str(raw, "help");
    let ancestor = opt_str(raw, "ancestor");
    let dialog = opt_str(raw, "dialog");
    let inside = opt_str(raw, "inside");
    let app = opt_str(raw, "app");
    let layer = opt_str(raw, "layer");
    let enabled = raw.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true);
    let x = raw.get("x").and_then(|v| v.as_i64()).unwrap_or(0) as i32;
    let y = raw.get("y").and_then(|v| v.as_i64()).unwrap_or(0) as i32;
    let w = raw.get("w").and_then(|v| v.as_i64()).unwrap_or(0) as i32;
    let h = raw.get("h").and_then(|v| v.as_i64()).unwrap_or(0) as i32;

    let stable_key = compute_stable_key(
        &role,
        title.as_deref(),
        label.as_deref(),
        placeholder.as_deref(),
        ax_id.as_deref(),
        layer.as_deref(),
    );

    AxElementRecord {
        n,
        stable_key,
        role,
        subrole,
        title,
        label,
        placeholder,
        ax_id,
        value,
        help,
        ancestor,
        dialog,
        inside,
        window_group: opt_str(raw, "windowGroup"),
        app,
        layer,
        enabled,
        x,
        y,
        w,
        h,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn redact_roles() -> Vec<String> {
        vec!["AXSecureTextField".to_string()]
    }

    #[test]
    fn test10_pattern_108_delta_and_unchanged() {
        let mut store = ElementTableStore::new(8);
        let redact = redact_roles();

        // Push e1 with 100 elements
        let mut elems_e1 = Vec::new();
        for i in 1..=100u32 {
            elems_e1.push(json!({
                "n": i,
                "role": if i == 1 { "AXTextField" } else { "AXButton" },
                "title": format!("Item {i}"),
                "value": if i == 1 { "draft" } else { "" },
                "x": (i % 10) * 100,
                "y": (i / 10) * 40,
                "w": 80,
                "h": 30
            }));
        }
        let d1 = store.ingest_ax_payload(
            &json!({
                "table": "e1",
                "frame_seq": 10,
                "frame": [1728, 1117],
                "truncated": false,
                "elements": elems_e1,
            }),
            1000,
            &redact,
        );
        assert!(!d1.unchanged);
        assert_eq!(d1.added.len(), 100);
        assert_eq!(store.latest_table_id(), Some("e1"));
        let key_item_1 = store.lookup_element("e1", 1).unwrap().stable_key.clone();
        let key_item_2 = store.lookup_element("e1", 2).unwrap().stable_key.clone();

        // Push unchanged: true — frame_seq advances, 0 elements re-emitted
        let d_unch = store.ingest_ax_payload(
            &json!({
                "table": "e1",
                "frame_seq": 11,
                "frame": [1728, 1117],
                "unchanged": true,
            }),
            1100,
            &redact,
        );
        assert!(d_unch.unchanged);
        assert_eq!(d_unch.frame_seq, 11);
        assert!(d_unch.added.is_empty());
        assert_eq!(store.latest_frame_seq(), 11);
        assert_eq!(store.latest().unwrap().elements.len(), 100);

        // Push e2: item 1 changes value (MUST preserve stable_key), item 2 removed (stale_target!), item 3 relabeled
        let mut elems_e2 = elems_e1;
        elems_e2[0]["value"] = json!("final typed text");
        elems_e2[2]["title"] = json!("Item 3 Renamed");
        elems_e2.remove(1); // remove Item 2

        let d2 = store.ingest_ax_payload(
            &json!({
                "table": "e2",
                "frame_seq": 12,
                "frame": [1728, 1117],
                "elements": elems_e2,
            }),
            1200,
            &redact,
        );
        assert!(!d2.unchanged);
        assert_eq!(store.lookup_element("e2", 1).unwrap().stable_key, key_item_1);
        assert_eq!(d2.changed_values.len(), 1);
        assert_eq!(d2.changed_values[0].old_value.as_deref(), Some("draft"));
        assert_eq!(d2.changed_values[0].new_value.as_deref(), Some("final typed text"));
        assert!(d2.removed_keys.contains(&key_item_2));
    }

    #[test]
    fn test16_ax_secure_text_field_stripped_everywhere() {
        let mut store = ElementTableStore::new(8);
        let redact = redact_roles();
        let delta = store.ingest_ax_payload(
            &json!({
                "table": "e1",
                "frame_seq": 1,
                "frame": [1440, 900],
                "elements": [
                    {
                        "n": 1,
                        "role": "AXSecureTextField",
                        "title": "Password",
                        "value": "s3cr3t-p@ssw0rd",
                        "x": 100, "y": 100, "w": 200, "h": 28
                    },
                    {
                        "n": 2,
                        "role": "AXTextField",
                        "subrole": "AXSecureTextField",
                        "title": "API Token",
                        "value": "sk-live-secret-999",
                        "x": 100, "y": 140, "w": 200, "h": 28
                    }
                ]
            }),
            1000,
            &redact,
        );

        assert!(store.lookup_element("e1", 1).unwrap().value.is_none());
        assert!(store.lookup_element("e1", 2).unwrap().value.is_none());
        let compact = delta.to_compact_text(20, &redact);
        assert!(!compact.contains("s3cr3t-p@ssw0rd"));
        assert!(!compact.contains("sk-live-secret-999"));
        let safe_json = serde_json::to_string(&store.latest_elements_safe_json(20, &redact)).unwrap();
        assert!(!safe_json.contains("s3cr3t-p@ssw0rd"));
        assert!(!safe_json.contains("sk-live-secret-999"));
    }

    #[test]
    fn ring_store_caps_at_capacity_8() {
        let mut store = ElementTableStore::new(8);
        let redact = redact_roles();
        for i in 1..=12u32 {
            store.ingest_ax_payload(
                &json!({
                    "table": format!("e{i}"),
                    "frame_seq": i,
                    "frame": [1000, 800],
                    "elements": []
                }),
                i as i64 * 100,
                &redact,
            );
        }
        assert_eq!(store.table_count(), 8);
        assert!(store.lookup_table("e1").is_none());
        assert!(store.lookup_table("e4").is_none());
        assert!(store.lookup_table("e5").is_some());
        assert!(store.lookup_table("e12").is_some());
    }
}
