//! Core thread-safe state machines for `xdive-service`:
//! - Native dynamic loader (`dlopen`/`dlsym`) for:
//!   - `libwake_hearing_engine.dylib` (`wake_mailbox_op_json`, `hearing_roster_op_json`)
//!   - `libturn_router.dylib` (`turn_router_route_json`, `placed_items_op_json`)
//!   - `libaction_gate.dylib` (canonical Decide-Once `auto_approve_op_json` / `policy_op_json`)
//!   with minimal fail-safe fallback only when a dylib path is absent.
//! - Hearing listener presence & actor roster (`present`, `whoami`, `actors` / `actors_live`).
//! - WorkerMailbox busy/idle/wake-status tracking (`worker_busy`, `worker_idle`, `wake_status`).
//! - Canonical placed-item store delegated to `libturn_router.dylib` `placed_items_op_json`.
//! - Unified modality-agnostic decisions, atomic idempotent `auto-approve-rules.json` persistence,
//!   and Decide-Once policy evaluation delegated to `libaction_gate.dylib` `auto_approve_op_json`.

use crate::on_your_screen::{Keep, Kept};
use crate::voice::speaks_with::Spoken;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque};
use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::{c_char, c_int, c_void};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex, RwLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

pub const SERVICE_NAME: &str = "xdive-service";
pub const SERVICE_VERSION: &str = env!("CARGO_PKG_VERSION");
pub const DEFAULT_LISTENER_TTL_S: f64 = 600.0;
pub const DEFAULT_ACTIVE_LAYER: &str = "/workspace/default";
pub const DESK_EVENTS_MAX: usize = 256;

/// For the person, when the library that checks the steps of AIs did not load.
const NOBODY_CHECKS: &str = "xDive can't check what your AIs do right now, because a part of it did not load. So it asks you before every step, \
    even if you turned that off. To fix it, download xDive again and replace the app.";

const FORBIDDEN_SECRET_KEYS: &[&str] = &[
    "api_key",
    "apikey",
    "secret",
    "secret_key",
    "client_secret",
    "access_token",
    "refresh_token",
    "password",
    "private_key",
    "bearer_token",
    "__proto__",
    "constructor",
    "prototype",
    "eval",
    "exec",
    "shell",
];

/// Splits a typed command into words the way a shell does, with quotes and `~/`, but without running a shell.
fn split_command(line: &str) -> Vec<String> {
    let (mut words, mut word, mut open, mut quote) = (Vec::new(), String::new(), false, None);
    let mut chars = line.chars();
    while let Some(c) = chars.next() {
        match (quote, c) {
            (Some(q), _) if c == q => quote = None,
            (None, '\'' | '"') => (quote, open) = (Some(c), true),
            (None | Some('"'), '\\') => {
                word.extend(chars.next());
                open = true;
            }
            (None, _) if c.is_whitespace() => {
                if std::mem::take(&mut open) {
                    words.push(std::mem::take(&mut word));
                }
            }
            _ => {
                word.push(c);
                open = true;
            }
        }
    }
    if open {
        words.push(word);
    }
    if let (Some(first), Some(home)) = (words.first_mut(), std::env::var_os("HOME")) {
        if let Some(rest) = first.strip_prefix("~/") {
            *first = Path::new(&home).join(rest).to_string_lossy().into_owned();
        }
    }
    words
}

fn contains_forbidden_secret_key(val: &Value) -> Option<String> {
    match val {
        Value::Object(map) => {
            for (k, v) in map {
                let kl = k.trim().to_ascii_lowercase();
                if FORBIDDEN_SECRET_KEYS.contains(&kl.as_str()) {
                    return Some(k.clone());
                }
                if let Some(bad) = contains_forbidden_secret_key(v) {
                    return Some(bad);
                }
            }
            None
        }
        Value::Array(arr) => {
            for item in arr {
                if let Some(bad) = contains_forbidden_secret_key(item) {
                    return Some(bad);
                }
            }
            None
        }
        _ => None,
    }
}

const MAX_NAME_CHARS: usize = 64;

static NEXT_INSTANCE_ID: AtomicU64 = AtomicU64::new(1);
static NEXT_ITEM_SEQ: AtomicU64 = AtomicU64::new(1);
static NEXT_WS_SUBSCRIBER_ID: AtomicU64 = AtomicU64::new(1);
static NEXT_PRESENT_HANDLE_ID: AtomicU64 = AtomicU64::new(1);
static NEXT_SPAWNED_PEER_SEQ: AtomicU64 = AtomicU64::new(1);

// ------------------------------------------------------------------ POSIX dynamic library loader

use libc::{RTLD_LOCAL, RTLD_NOW};

extern "C" {
    fn dlopen(filename: *const c_char, flag: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    fn dlclose(handle: *mut c_void) -> c_int;
    fn dlerror() -> *const c_char;
}

unsafe fn last_dlerror() -> String {
    let err = dlerror();
    if err.is_null() {
        "unknown dlopen error".to_string()
    } else {
        CStr::from_ptr(err).to_string_lossy().into_owned()
    }
}

fn discovery_roots() -> Vec<PathBuf> {
    let mut roots = Vec::new();
    if let Ok(env_root) = std::env::var("XDIVE_ROOT") {
        let trimmed = env_root.trim();
        if !trimmed.is_empty() {
            roots.push(PathBuf::from(trimmed));
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        for anc in exe.ancestors().take(7) {
            let p = anc.to_path_buf();
            if !roots.contains(&p) {
                roots.push(p);
            }
        }
    }
    if let Ok(cwd) = std::env::current_dir() {
        for anc in cwd.ancestors().take(5) {
            let p = anc.to_path_buf();
            if !roots.contains(&p) {
                roots.push(p);
            }
        }
    }
    roots
}

fn push_dylib_candidates(out: &mut Vec<PathBuf>, lib_name: &str, tool_dir_name: &str) {
    // 1. Relative to executable inside app bundle (Contents/MacOS/xdive-service -> Contents/Frameworks/ & Contents/Resources/brain/tools/...)
    if let Ok(exe) = std::env::current_exe() {
        if let Some(exe_dir) = exe.parent() {
            if let Some(contents_dir) = exe_dir.parent() {
                out.push(contents_dir.join("Frameworks").join(lib_name));
                out.push(
                    contents_dir
                        .join("Resources/brain/tools")
                        .join(tool_dir_name)
                        .join("do-work/rust/target/release")
                        .join(lib_name),
                );
            }
            out.push(exe_dir.join(lib_name));
        }
    }
    // 2. Ancestor roots (app bundle Contents/, brain/tools/, and dev repo tools/*/do-work/rust/target/{release,debug}/)
    for root in discovery_roots() {
        out.push(root.join("Contents/Frameworks").join(lib_name));
        out.push(root.join("Frameworks").join(lib_name));
        out.push(
            root.join("Contents/Resources/brain/tools")
                .join(tool_dir_name)
                .join("do-work/rust/target/release")
                .join(lib_name),
        );
        out.push(
            root.join("tools")
                .join(tool_dir_name)
                .join("do-work/rust/target/release")
                .join(lib_name),
        );
        out.push(
            root.join("tools")
                .join(tool_dir_name)
                .join("do-work/rust/target/debug")
                .join(lib_name),
        );
    }
}

type JsonFfiFn = unsafe extern "C" fn(*const c_char) -> *mut c_char;
type FreeStringFn = unsafe extern "C" fn(*mut c_char);

struct WakeHearingDylib {
    handle: *mut c_void,
    path: PathBuf,
    wake_mailbox_op_json: JsonFfiFn,
    hearing_roster_op_json: JsonFfiFn,
    free_string: FreeStringFn,
}

// SAFETY: The underlying dylib symbols use process-internal Mutex synchronization and pure JSON C-ABI.
unsafe impl Send for WakeHearingDylib {}
unsafe impl Sync for WakeHearingDylib {}

impl Drop for WakeHearingDylib {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                dlclose(self.handle);
            }
        }
    }
}

impl WakeHearingDylib {
    fn try_load(candidates: &[PathBuf]) -> Option<Self> {
        for path in candidates {
            if !path.is_file() {
                continue;
            }
            let Ok(c_path) = CString::new(path.to_string_lossy().as_bytes()) else {
                continue;
            };
            unsafe {
                let handle = dlopen(c_path.as_ptr(), RTLD_NOW | RTLD_LOCAL);
                if handle.is_null() {
                    eprintln!(
                        "xdive-service: dlopen failed for {}: {}",
                        path.display(),
                        last_dlerror()
                    );
                    continue;
                }
                let s_mailbox = dlsym(handle, c"wake_mailbox_op_json".as_ptr());
                let s_hearing = dlsym(handle, c"hearing_roster_op_json".as_ptr());
                let s_free = dlsym(handle, c"wake_hearing_free_string".as_ptr());
                if s_mailbox.is_null() || s_hearing.is_null() || s_free.is_null() {
                    dlclose(handle);
                    continue;
                }
                return Some(Self {
                    handle,
                    path: path.clone(),
                    wake_mailbox_op_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_mailbox),
                    hearing_roster_op_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_hearing),
                    free_string: std::mem::transmute::<*mut c_void, FreeStringFn>(s_free),
                });
            }
        }
        None
    }

    fn call_json(&self, func: JsonFfiFn, req: &Value) -> Result<Value, String> {
        let payload = serde_json::to_string(req).map_err(|e| format!("serialize ffi req: {e}"))?;
        let c_in = CString::new(payload).map_err(|e| format!("nul byte in ffi req: {e}"))?;
        unsafe {
            let out_ptr = func(c_in.as_ptr());
            if out_ptr.is_null() {
                return Err("ffi returned null pointer".to_string());
            }
            let raw = CStr::from_ptr(out_ptr).to_string_lossy().into_owned();
            (self.free_string)(out_ptr);
            serde_json::from_str::<Value>(&raw).map_err(|e| format!("parse ffi resp: {e}"))
        }
    }

    fn mailbox_op(&self, req: &Value) -> Result<Value, String> {
        self.call_json(self.wake_mailbox_op_json, req)
    }

    fn hearing_op(&self, req: &Value) -> Result<Value, String> {
        self.call_json(self.hearing_roster_op_json, req)
    }
}

fn wake_mailbox_call(wake: &Option<Arc<WakeHearingDylib>>, inner: &RwLock<InnerState>, req: &Value) -> Value {
    if let Some(w) = wake {
        if let Ok(resp) = w.mailbox_op(req) {
            return resp;
        }
    }
    // Without the library the same chat still has to wait for its turn.
    let mut guard = inner.write().unwrap_or_else(|e| e.into_inner());
    let scoped = req["chat"].as_str().unwrap_or_default();
    let chat = scoped.split_once("::").map_or(scoped, |(_, key)| key);
    let entry = guard.fallback_mailbox.workers.entry(chat.to_string()).or_insert_with(|| LocalMailboxEntry::new(chat.to_string()));
    match req["op"].as_str() {
        Some("enqueue_or_dispatch") if entry.is_busy() => {
            if req["has_steer"] == true {
                entry.total_steered += 1;
                return json!({ "ok": true, "action": "steer" });
            }
            entry.pending_words.push(req["words"].as_str().unwrap_or_default().to_string());
            entry.total_coalesced += 1;
            json!({ "ok": true, "action": "coalesced" })
        }
        Some("finish_dispatch_and_next" | "drain_next_for_idle") => {
            entry.last_error = req["failed"].as_str().map(String::from);
            entry.external_busy |= req["blocks_until_turn_complete"] == false;
            entry.in_flight = !entry.external_busy && entry.last_error.is_none() && !entry.pending_words.is_empty();
            if entry.in_flight {
                entry.total_dispatches += 1;
                let words = std::mem::take(&mut entry.pending_words).join("\n");
                return json!({ "ok": true, "action": "dispatch_next", "words": words });
            }
            json!({ "ok": true, "action": "done" })
        }
        Some("enqueue_or_dispatch") => {
            entry.in_flight = true;
            entry.started_at_ms = Some(now_unix_ms());
            entry.total_dispatches += 1;
            json!({ "ok": true, "action": "dispatch" })
        }
        _ => json!({ "ok": true, "action": "dispatch" }),
    }
}

struct TurnRouterDylib {
    handle: *mut c_void,
    path: PathBuf,
    route_json: JsonFfiFn,
    placed_items_op_json: Option<JsonFfiFn>,
    free_string: FreeStringFn,
}

// SAFETY: TurnRouter FFI calls are stateless / internally synchronized pure JSON C-ABI.
unsafe impl Send for TurnRouterDylib {}
unsafe impl Sync for TurnRouterDylib {}

impl Drop for TurnRouterDylib {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                dlclose(self.handle);
            }
        }
    }
}

impl TurnRouterDylib {
    fn try_load(candidates: &[PathBuf]) -> Option<Self> {
        for path in candidates {
            if !path.is_file() {
                continue;
            }
            let Ok(c_path) = CString::new(path.to_string_lossy().as_bytes()) else {
                continue;
            };
            unsafe {
                let handle = dlopen(c_path.as_ptr(), RTLD_NOW | RTLD_LOCAL);
                if handle.is_null() {
                    eprintln!(
                        "xdive-service: dlopen failed for {}: {}",
                        path.display(),
                        last_dlerror()
                    );
                    continue;
                }
                let s_route = dlsym(handle, c"turn_router_route_json".as_ptr());
                let s_free = dlsym(handle, c"turn_router_free_string".as_ptr());
                if s_route.is_null() || s_free.is_null() {
                    dlclose(handle);
                    continue;
                }
                let s_placed = dlsym(handle, c"placed_items_op_json".as_ptr());
                return Some(Self {
                    handle,
                    path: path.clone(),
                    route_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_route),
                    placed_items_op_json: if s_placed.is_null() {
                        None
                    } else {
                        Some(std::mem::transmute::<*mut c_void, JsonFfiFn>(s_placed))
                    },
                    free_string: std::mem::transmute::<*mut c_void, FreeStringFn>(s_free),
                });
            }
        }
        None
    }

    fn call_json(&self, func: JsonFfiFn, req: &Value) -> Result<Value, String> {
        let payload = serde_json::to_string(req).map_err(|e| format!("serialize router req: {e}"))?;
        let c_in = CString::new(payload).map_err(|e| format!("nul byte in router req: {e}"))?;
        unsafe {
            let out_ptr = func(c_in.as_ptr());
            if out_ptr.is_null() {
                return Err("turn_router returned null pointer".to_string());
            }
            let raw = CStr::from_ptr(out_ptr).to_string_lossy().into_owned();
            (self.free_string)(out_ptr);
            serde_json::from_str::<Value>(&raw).map_err(|e| format!("parse router resp: {e}"))
        }
    }

    fn route(&self, req: &Value) -> Result<Value, String> {
        self.call_json(self.route_json, req)
    }

    fn has_placed_items(&self) -> bool {
        self.placed_items_op_json.is_some()
    }

    fn placed_items_op(&self, req: &Value) -> Option<Result<Value, String>> {
        self.placed_items_op_json.map(|f| self.call_json(f, req))
    }
}

struct ActionGateDylib {
    handle: *mut c_void,
    path: PathBuf,
    auto_approve_op_json: JsonFfiFn,
    action_gate_eval_json: Option<JsonFfiFn>,
    free_string: FreeStringFn,
}

// SAFETY: ActionGate FFI calls use process-internal Mutex synchronization and pure JSON C-ABI.
unsafe impl Send for ActionGateDylib {}
unsafe impl Sync for ActionGateDylib {}

impl Drop for ActionGateDylib {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                dlclose(self.handle);
            }
        }
    }
}

impl ActionGateDylib {
    fn try_load(candidates: &[PathBuf]) -> Option<Self> {
        for path in candidates {
            if !path.is_file() {
                continue;
            }
            let Ok(c_path) = CString::new(path.to_string_lossy().as_bytes()) else {
                continue;
            };
            unsafe {
                let handle = dlopen(c_path.as_ptr(), RTLD_NOW | RTLD_LOCAL);
                if handle.is_null() {
                    eprintln!(
                        "xdive-service: dlopen failed for {}: {}",
                        path.display(),
                        last_dlerror()
                    );
                    continue;
                }
                let s_op = {
                    let primary = dlsym(handle, c"auto_approve_op_json".as_ptr());
                    if !primary.is_null() {
                        primary
                    } else {
                        dlsym(handle, c"policy_op_json".as_ptr())
                    }
                };
                let s_eval = dlsym(handle, c"action_gate_eval_json".as_ptr());
                let s_free = dlsym(handle, c"action_gate_free_string".as_ptr());
                if s_op.is_null() || s_free.is_null() {
                    dlclose(handle);
                    continue;
                }
                return Some(Self {
                    handle,
                    path: path.clone(),
                    auto_approve_op_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_op),
                    action_gate_eval_json: if s_eval.is_null() {
                        None
                    } else {
                        Some(std::mem::transmute::<*mut c_void, JsonFfiFn>(s_eval))
                    },
                    free_string: std::mem::transmute::<*mut c_void, FreeStringFn>(s_free),
                });
            }
        }
        None
    }

    fn auto_approve_op(&self, req: &Value) -> Result<Value, String> {
        let payload = serde_json::to_string(req).map_err(|e| format!("serialize policy req: {e}"))?;
        let c_in = CString::new(payload).map_err(|e| format!("nul byte in policy req: {e}"))?;
        unsafe {
            let out_ptr = (self.auto_approve_op_json)(c_in.as_ptr());
            if out_ptr.is_null() {
                return Err("action_gate returned null pointer".to_string());
            }
            let raw = CStr::from_ptr(out_ptr).to_string_lossy().into_owned();
            (self.free_string)(out_ptr);
            serde_json::from_str::<Value>(&raw).map_err(|e| format!("parse policy resp: {e}"))
        }
    }

    fn eval_gate(&self, req: &Value) -> Result<Value, String> {
        let func = self
            .action_gate_eval_json
            .ok_or_else(|| "action_gate_eval_json symbol unavailable".to_string())?;
        let payload =
            serde_json::to_string(req).map_err(|e| format!("serialize gate req: {e}"))?;
        let c_in = CString::new(payload).map_err(|e| format!("nul byte in gate req: {e}"))?;
        unsafe {
            let out_ptr = func(c_in.as_ptr());
            if out_ptr.is_null() {
                return Err("action_gate_eval_json returned null pointer".to_string());
            }
            let raw = CStr::from_ptr(out_ptr).to_string_lossy().into_owned();
            (self.free_string)(out_ptr);
            serde_json::from_str::<Value>(&raw).map_err(|e| format!("parse gate resp: {e}"))
        }
    }
}

struct SpaceLayerDylib {
    handle: *mut c_void,
    path: PathBuf,
    member_now_json: JsonFfiFn,
    filter_layers_json: JsonFfiFn,
    merge_lww_json: JsonFfiFn,
    cursor_algebra_json: JsonFfiFn,
    algebra_json: JsonFfiFn,
    free_string: FreeStringFn,
}

// SAFETY: SpaceLayerDylib C-ABI functions are stateless pure JSON transforms.
unsafe impl Send for SpaceLayerDylib {}
unsafe impl Sync for SpaceLayerDylib {}

impl Drop for SpaceLayerDylib {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                dlclose(self.handle);
            }
        }
    }
}

impl SpaceLayerDylib {
    fn try_load(candidates: &[PathBuf]) -> Option<Self> {
        for path in candidates {
            if !path.is_file() {
                continue;
            }
            let Ok(c_path) = CString::new(path.to_string_lossy().as_bytes()) else {
                continue;
            };
            unsafe {
                let handle = dlopen(c_path.as_ptr(), RTLD_NOW | RTLD_LOCAL);
                if handle.is_null() {
                    eprintln!(
                        "xdive-service: dlopen failed for {}: {}",
                        path.display(),
                        last_dlerror()
                    );
                    continue;
                }
                let s_member = dlsym(handle, c"space_layer_member_now_json".as_ptr());
                let s_filter = dlsym(handle, c"space_layer_filter_layers_json".as_ptr());
                let s_merge = dlsym(handle, c"space_layer_merge_lww_json".as_ptr());
                let s_cursor = dlsym(handle, c"space_layer_cursor_algebra_json".as_ptr());
                let s_algebra = dlsym(handle, c"space_layer_algebra_json".as_ptr());
                let s_free = dlsym(handle, c"space_layer_free_string".as_ptr());
                if s_member.is_null()
                    || s_filter.is_null()
                    || s_merge.is_null()
                    || s_cursor.is_null()
                    || s_algebra.is_null()
                    || s_free.is_null()
                {
                    dlclose(handle);
                    continue;
                }
                return Some(Self {
                    handle,
                    path: path.clone(),
                    member_now_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_member),
                    filter_layers_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_filter),
                    merge_lww_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_merge),
                    cursor_algebra_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_cursor),
                    algebra_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_algebra),
                    free_string: std::mem::transmute::<*mut c_void, FreeStringFn>(s_free),
                });
            }
        }
        None
    }

    fn call_json(&self, func: JsonFfiFn, req: &Value) -> Result<Value, String> {
        let payload =
            serde_json::to_string(req).map_err(|e| format!("serialize space_layer req: {e}"))?;
        let c_in = CString::new(payload).map_err(|e| format!("nul byte in space_layer req: {e}"))?;
        unsafe {
            let out_ptr = func(c_in.as_ptr());
            if out_ptr.is_null() {
                return Err("space_layer_engine returned null pointer".to_string());
            }
            let raw = CStr::from_ptr(out_ptr).to_string_lossy().into_owned();
            (self.free_string)(out_ptr);
            serde_json::from_str::<Value>(&raw).map_err(|e| format!("parse space_layer resp: {e}"))
        }
    }

    fn member_now(&self, req: &Value) -> Result<Value, String> {
        self.call_json(self.member_now_json, req)
    }

    fn filter_layers(&self, req: &Value) -> Result<Value, String> {
        self.call_json(self.filter_layers_json, req)
    }

    fn merge_lww(&self, req: &Value) -> Result<Value, String> {
        self.call_json(self.merge_lww_json, req)
    }

    fn cursor_algebra(&self, req: &Value) -> Result<Value, String> {
        self.call_json(self.cursor_algebra_json, req)
    }

    fn layer_algebra(&self, req: &Value) -> Result<Value, String> {
        self.call_json(self.algebra_json, req)
    }
}

struct MarksDylib {
    handle: *mut c_void,
    path: PathBuf,
    parse_json: JsonFfiFn,
    to_frame_json: JsonFfiFn,
    format_line_json: JsonFfiFn,
    normalize_op_json: JsonFfiFn,
    attention_region_json: JsonFfiFn,
    free_string: FreeStringFn,
}

// SAFETY: MarksDylib C-ABI functions are stateless pure JSON transforms.
unsafe impl Send for MarksDylib {}
unsafe impl Sync for MarksDylib {}

impl Drop for MarksDylib {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                dlclose(self.handle);
            }
        }
    }
}

impl MarksDylib {
    fn try_load(candidates: &[PathBuf]) -> Option<Self> {
        for path in candidates {
            if !path.is_file() {
                continue;
            }
            let Ok(c_path) = CString::new(path.to_string_lossy().as_bytes()) else {
                continue;
            };
            unsafe {
                let handle = dlopen(c_path.as_ptr(), RTLD_NOW | RTLD_LOCAL);
                if handle.is_null() {
                    eprintln!(
                        "xdive-service: dlopen failed for {}: {}",
                        path.display(),
                        last_dlerror()
                    );
                    continue;
                }
                let s_parse = dlsym(handle, c"marks_parse_json".as_ptr());
                let s_to_frame = dlsym(handle, c"marks_to_frame_json".as_ptr());
                let s_format = dlsym(handle, c"marks_format_line_json".as_ptr());
                let s_norm = dlsym(handle, c"marks_normalize_op_json".as_ptr());
                let s_attn = dlsym(handle, c"marks_attention_region_json".as_ptr());
                let s_free = dlsym(handle, c"marks_free_string".as_ptr());
                if s_parse.is_null()
                    || s_to_frame.is_null()
                    || s_format.is_null()
                    || s_norm.is_null()
                    || s_attn.is_null()
                    || s_free.is_null()
                {
                    dlclose(handle);
                    continue;
                }
                return Some(Self {
                    handle,
                    path: path.clone(),
                    parse_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_parse),
                    to_frame_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_to_frame),
                    format_line_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_format),
                    normalize_op_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_norm),
                    attention_region_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_attn),
                    free_string: std::mem::transmute::<*mut c_void, FreeStringFn>(s_free),
                });
            }
        }
        None
    }

    fn call_json(&self, func: JsonFfiFn, req: &Value) -> Result<Value, String> {
        let payload =
            serde_json::to_string(req).map_err(|e| format!("serialize marks_engine req: {e}"))?;
        let c_in =
            CString::new(payload).map_err(|e| format!("nul byte in marks_engine req: {e}"))?;
        unsafe {
            let out_ptr = func(c_in.as_ptr());
            if out_ptr.is_null() {
                return Err("marks_engine returned null pointer".to_string());
            }
            let raw = CStr::from_ptr(out_ptr).to_string_lossy().into_owned();
            (self.free_string)(out_ptr);
            serde_json::from_str::<Value>(&raw)
                .map_err(|e| format!("parse marks_engine resp: {e}"))
        }
    }

    fn parse(&self, req: &Value) -> Result<Value, String> {
        self.call_json(self.parse_json, req)
    }

    fn to_frame(&self, req: &Value) -> Result<Value, String> {
        self.call_json(self.to_frame_json, req)
    }

    fn format_line(&self, req: &Value) -> Result<Value, String> {
        self.call_json(self.format_line_json, req)
    }

    fn normalize_op(&self, req: &Value) -> Result<Value, String> {
        self.call_json(self.normalize_op_json, req)
    }

    fn attention_region(&self, req: &Value) -> Result<Value, String> {
        self.call_json(self.attention_region_json, req)
    }
}

type ResamplePcm16Fn = unsafe extern "C" fn(*const i16, usize, u32, u32, *mut i16, usize) -> usize;
type PreconditionF32Fn =
    unsafe extern "C" fn(*const f32, usize, u32, f32, f32, f32, f32, f32, *mut f32) -> usize;

struct LiveAudioDspDylib {
    handle: *mut c_void,
    path: PathBuf,
    resample_pcm16: ResamplePcm16Fn,
    precondition_f32: PreconditionF32Fn,
}

// SAFETY: LiveAudioDspDylib C-ABI functions are stateless pure DSP transforms.
unsafe impl Send for LiveAudioDspDylib {}
unsafe impl Sync for LiveAudioDspDylib {}

impl Drop for LiveAudioDspDylib {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                dlclose(self.handle);
            }
        }
    }
}

impl LiveAudioDspDylib {
    fn try_load(candidates: &[PathBuf]) -> Option<Self> {
        for path in candidates {
            if !path.is_file() {
                continue;
            }
            let Ok(c_path) = CString::new(path.to_string_lossy().as_bytes()) else {
                continue;
            };
            unsafe {
                let handle = dlopen(c_path.as_ptr(), RTLD_NOW | RTLD_LOCAL);
                if handle.is_null() {
                    continue;
                }
                let s_resample = dlsym(handle, c"live_audio_resample_pcm16".as_ptr());
                let s_precond = dlsym(handle, c"live_audio_precondition_f32".as_ptr());
                if s_resample.is_null() || s_precond.is_null() {
                    dlclose(handle);
                    continue;
                }
                return Some(Self {
                    handle,
                    path: path.clone(),
                    resample_pcm16: std::mem::transmute::<*mut c_void, ResamplePcm16Fn>(s_resample),
                    precondition_f32: std::mem::transmute::<*mut c_void, PreconditionF32Fn>(
                        s_precond,
                    ),
                });
            }
        }
        None
    }

    fn resample(&self, samples: &[i16], src_rate: u32, dst_rate: u32) -> Vec<i16> {
        if samples.is_empty() || src_rate == 0 || dst_rate == 0 {
            return Vec::new();
        }
        unsafe {
            let needed =
                (self.resample_pcm16)(samples.as_ptr(), samples.len(), src_rate, dst_rate, std::ptr::null_mut(), 0);
            if needed == 0 {
                return Vec::new();
            }
            let mut out = vec![0_i16; needed];
            let written = (self.resample_pcm16)(
                samples.as_ptr(),
                samples.len(),
                src_rate,
                dst_rate,
                out.as_mut_ptr(),
                out.len(),
            );
            out.truncate(written);
            out
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn precondition(
        &self,
        samples: &[f32],
        sample_rate: u32,
        highpass_hz: f32,
        target_dbfs: f32,
        min_active_rms: f32,
        min_gain: f32,
        max_gain: f32,
    ) -> Vec<f32> {
        if samples.is_empty() {
            return Vec::new();
        }
        let mut out = vec![0.0_f32; samples.len()];
        unsafe {
            let written = (self.precondition_f32)(
                samples.as_ptr(),
                samples.len(),
                sample_rate,
                highpass_hz,
                target_dbfs,
                min_active_rms,
                min_gain,
                max_gain,
                out.as_mut_ptr(),
            );
            out.truncate(written);
        }
        out
    }
}

struct SpeakerAttributionDylib {
    handle: *mut c_void,
    path: PathBuf,
    attribute_json: JsonFfiFn,
    learn_json: JsonFfiFn,
    free_string: FreeStringFn,
}

// SAFETY: SpeakerAttributionDylib C-ABI functions are stateless pure JSON transforms.
unsafe impl Send for SpeakerAttributionDylib {}
unsafe impl Sync for SpeakerAttributionDylib {}

impl Drop for SpeakerAttributionDylib {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                dlclose(self.handle);
            }
        }
    }
}

impl SpeakerAttributionDylib {
    fn try_load(candidates: &[PathBuf]) -> Option<Self> {
        for path in candidates {
            if !path.is_file() {
                continue;
            }
            let Ok(c_path) = CString::new(path.to_string_lossy().as_bytes()) else {
                continue;
            };
            unsafe {
                let handle = dlopen(c_path.as_ptr(), RTLD_NOW | RTLD_LOCAL);
                if handle.is_null() {
                    continue;
                }
                let s_attr = dlsym(handle, c"speaker_attribution_attribute_json".as_ptr());
                let s_learn = dlsym(handle, c"speaker_attribution_adapt_guard_json".as_ptr());
                let s_free = dlsym(handle, c"speaker_attribution_free_string".as_ptr());
                if s_attr.is_null() || s_learn.is_null() || s_free.is_null() {
                    dlclose(handle);
                    continue;
                }
                return Some(Self {
                    handle,
                    path: path.clone(),
                    attribute_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_attr),
                    learn_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_learn),
                    free_string: std::mem::transmute::<*mut c_void, FreeStringFn>(s_free),
                });
            }
        }
        None
    }

    fn call(&self, ask: JsonFfiFn, req: &Value) -> Result<Value, String> {
        let payload =
            serde_json::to_string(req).map_err(|e| format!("serialize speaker_attr req: {e}"))?;
        let c_in =
            CString::new(payload).map_err(|e| format!("nul byte in speaker_attr req: {e}"))?;
        unsafe {
            let out_ptr = ask(c_in.as_ptr());
            if out_ptr.is_null() {
                return Err("speaker_attribution returned null pointer".to_string());
            }
            let raw = CStr::from_ptr(out_ptr).to_string_lossy().into_owned();
            (self.free_string)(out_ptr);
            serde_json::from_str::<Value>(&raw)
                .map_err(|e| format!("parse speaker_attr resp: {e}"))
        }
    }
}

struct SeatAssignerDylib {
    handle: *mut c_void,
    path: PathBuf,
    assign_json: JsonFfiFn,
    free_string: FreeStringFn,
}

unsafe impl Send for SeatAssignerDylib {}
unsafe impl Sync for SeatAssignerDylib {}

impl Drop for SeatAssignerDylib {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                dlclose(self.handle);
            }
        }
    }
}

impl SeatAssignerDylib {
    fn try_load(candidates: &[PathBuf]) -> Option<Self> {
        for path in candidates {
            if !path.is_file() {
                continue;
            }
            let Ok(c_path) = CString::new(path.to_string_lossy().as_bytes()) else {
                continue;
            };
            unsafe {
                let handle = dlopen(c_path.as_ptr(), RTLD_NOW | RTLD_LOCAL);
                if handle.is_null() {
                    continue;
                }
                let s_assign = dlsym(handle, c"seat_assigner_assign_json".as_ptr());
                let s_free = dlsym(handle, c"seat_assigner_free_string".as_ptr());
                if s_assign.is_null() || s_free.is_null() {
                    dlclose(handle);
                    continue;
                }
                return Some(Self {
                    handle,
                    path: path.clone(),
                    assign_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_assign),
                    free_string: std::mem::transmute::<*mut c_void, FreeStringFn>(s_free),
                });
            }
        }
        None
    }

    fn assign(&self, req: &Value) -> Result<Value, String> {
        let payload =
            serde_json::to_string(req).map_err(|e| format!("serialize seat_assigner req: {e}"))?;
        let c_in =
            CString::new(payload).map_err(|e| format!("nul byte in seat_assigner req: {e}"))?;
        unsafe {
            let out_ptr = (self.assign_json)(c_in.as_ptr());
            if out_ptr.is_null() {
                return Err("seat_assigner returned null pointer".to_string());
            }
            let raw = CStr::from_ptr(out_ptr).to_string_lossy().into_owned();
            (self.free_string)(out_ptr);
            serde_json::from_str::<Value>(&raw)
                .map_err(|e| format!("parse seat_assigner resp: {e}"))
        }
    }
}

struct ActorDiscoveryDylib {
    handle: *mut c_void,
    path: PathBuf,
    filter_processes_json: JsonFfiFn,
    discover_antigravity_json: Option<JsonFfiFn>,
    doing_json: Option<JsonFfiFn>,
    free_string: FreeStringFn,
}

unsafe impl Send for ActorDiscoveryDylib {}
unsafe impl Sync for ActorDiscoveryDylib {}

impl Drop for ActorDiscoveryDylib {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                dlclose(self.handle);
            }
        }
    }
}

impl ActorDiscoveryDylib {
    fn try_load(candidates: &[PathBuf]) -> Option<Self> {
        for path in candidates {
            if !path.is_file() {
                continue;
            }
            let Ok(c_path) = CString::new(path.to_string_lossy().as_bytes()) else {
                continue;
            };
            unsafe {
                let handle = dlopen(c_path.as_ptr(), RTLD_NOW | RTLD_LOCAL);
                if handle.is_null() {
                    continue;
                }
                let function = |name: &CStr| {
                    let found = dlsym(handle, name.as_ptr());
                    (!found.is_null()).then(|| std::mem::transmute::<*mut c_void, JsonFfiFn>(found))
                };
                let s_free = dlsym(handle, c"actor_discovery_free_string".as_ptr());
                let Some(filter_processes_json) = function(c"actor_discovery_filter_processes_json").filter(|_| !s_free.is_null()) else {
                    dlclose(handle);
                    continue;
                };
                return Some(Self {
                    handle,
                    path: path.clone(),
                    filter_processes_json,
                    discover_antigravity_json: function(c"actor_discovery_discover_antigravity_json"),
                    doing_json: function(c"actor_discovery_doing_json"),
                    free_string: std::mem::transmute::<*mut c_void, FreeStringFn>(s_free),
                });
            }
        }
        None
    }

    fn call(&self, function: Option<JsonFfiFn>, req: &Value) -> Result<Value, String> {
        let function = function.ok_or("this copy of actor_discovery cannot answer that")?;
        let request = CString::new(req.to_string()).map_err(|e| format!("nul byte in actor_discovery req: {e}"))?;
        unsafe {
            let out_ptr = function(request.as_ptr());
            if out_ptr.is_null() {
                return Err("actor_discovery returned null pointer".to_string());
            }
            let raw = CStr::from_ptr(out_ptr).to_string_lossy().into_owned();
            (self.free_string)(out_ptr);
            serde_json::from_str::<Value>(&raw).map_err(|e| format!("parse actor_discovery resp: {e}"))
        }
    }

    fn filter_processes(&self, req: &Value) -> Result<Value, String> {
        self.call(Some(self.filter_processes_json), req)
    }

    fn discover_antigravity(&self, req: &Value) -> Result<Value, String> {
        self.call(self.discover_antigravity_json, req)
    }
}

pub struct NativeEngines {
    wake_hearing: Option<Arc<WakeHearingDylib>>,
    turn_router: Option<TurnRouterDylib>,
    action_gate: Option<ActionGateDylib>,
    space_layer: Option<SpaceLayerDylib>,
    marks: Option<MarksDylib>,
    live_audio_dsp: Option<LiveAudioDspDylib>,
    speaker_attribution: Option<SpeakerAttributionDylib>,
    seat_assigner: Option<SeatAssignerDylib>,
    actor_discovery: Option<ActorDiscoveryDylib>,
}

impl NativeEngines {
    #[allow(clippy::too_many_arguments)]
    pub fn discover(
        wake_override: Option<&Path>,
        turn_router_override: Option<&Path>,
        action_gate_override: Option<&Path>,
        space_layer_override: Option<&Path>,
        marks_override: Option<&Path>,
        live_audio_dsp_override: Option<&Path>,
        speaker_attribution_override: Option<&Path>,
        seat_assigner_override: Option<&Path>,
        actor_discovery_override: Option<&Path>,
        enable_native: bool,
    ) -> Self {
        if !enable_native {
            return Self {
                wake_hearing: None,
                // Whoever gives its path wants it anyway: that is how a test looks for names without finding the AIs of the Mac it runs on.
                turn_router: turn_router_override.and_then(|path| TurnRouterDylib::try_load(&[path.to_path_buf()])),
                action_gate: None,
                space_layer: None,
                marks: None,
                live_audio_dsp: None,
                speaker_attribution: None,
                seat_assigner: None,
                actor_discovery: None,
            };
        }
        let mut wake_candidates = Vec::new();
        if let Some(p) = wake_override {
            wake_candidates.push(p.to_path_buf());
        }
        if let Ok(env_p) = std::env::var("XDIVE_WAKE_HEARING_DYLIB") {
            if !env_p.trim().is_empty() {
                wake_candidates.push(PathBuf::from(env_p));
            }
        }
        push_dylib_candidates(
            &mut wake_candidates,
            "libwake_hearing_engine.dylib",
            "keep-and-wake-ai-sessions-on-this-computer",
        );

        let mut router_candidates = Vec::new();
        if let Some(p) = turn_router_override {
            router_candidates.push(p.to_path_buf());
        }
        if let Ok(env_p) = std::env::var("XDIVE_TURN_ROUTER_DYLIB") {
            if !env_p.trim().is_empty() {
                router_candidates.push(PathBuf::from(env_p));
            }
        }
        push_dylib_candidates(
            &mut router_candidates,
            "libturn_router.dylib",
            "talk-to-my-ais-by-voice",
        );

        let mut gate_candidates = Vec::new();
        if let Some(p) = action_gate_override {
            gate_candidates.push(p.to_path_buf());
        }
        if let Ok(env_p) = std::env::var("XDIVE_ACTION_GATE_DYLIB") {
            if !env_p.trim().is_empty() {
                gate_candidates.push(PathBuf::from(env_p));
            }
        }
        push_dylib_candidates(
            &mut gate_candidates,
            "libaction_gate.dylib",
            "check-an-action-before-an-ai-takes-it",
        );

        let mut space_candidates = Vec::new();
        if let Some(p) = space_layer_override {
            space_candidates.push(p.to_path_buf());
        }
        if let Ok(env_p) = std::env::var("XDIVE_SPACE_LAYER_DYLIB") {
            if !env_p.trim().is_empty() {
                space_candidates.push(PathBuf::from(env_p));
            }
        }
        push_dylib_candidates(
            &mut space_candidates,
            "libspace_layer_engine.dylib",
            "share-cursors-between-people-and-computers",
        );

        let mut marks_candidates = Vec::new();
        if let Some(p) = marks_override {
            marks_candidates.push(p.to_path_buf());
        }
        if let Ok(env_p) = std::env::var("XDIVE_MARKS_ENGINE_DYLIB") {
            if !env_p.trim().is_empty() {
                marks_candidates.push(PathBuf::from(env_p));
            }
        }
        push_dylib_candidates(
            &mut marks_candidates,
            "libmarks_engine.dylib",
            "addressed-marks",
        );

        let mut dsp_candidates = Vec::new();
        if let Some(p) = live_audio_dsp_override {
            dsp_candidates.push(p.to_path_buf());
        }
        if let Ok(env_p) = std::env::var("XDIVE_LIVE_AUDIO_DSP_DYLIB") {
            if !env_p.trim().is_empty() {
                dsp_candidates.push(PathBuf::from(env_p));
            }
        }
        push_dylib_candidates(
            &mut dsp_candidates,
            "liblive_audio_dsp.dylib",
            "capture-and-play-live-audio",
        );

        let mut speaker_candidates = Vec::new();
        if let Some(p) = speaker_attribution_override {
            speaker_candidates.push(p.to_path_buf());
        }
        if let Ok(env_p) = std::env::var("XDIVE_SPEAKER_ATTRIBUTION_DYLIB") {
            if !env_p.trim().is_empty() {
                speaker_candidates.push(PathBuf::from(env_p));
            }
        }
        push_dylib_candidates(
            &mut speaker_candidates,
            "libspeaker_attribution.dylib",
            "know-who-is-in-this",
        );

        let mut seat_candidates = Vec::new();
        if let Some(p) = seat_assigner_override {
            seat_candidates.push(p.to_path_buf());
        }
        if let Ok(env_p) = std::env::var("XDIVE_SEAT_ASSIGNER_DYLIB") {
            if !env_p.trim().is_empty() {
                seat_candidates.push(PathBuf::from(env_p));
            }
        }
        push_dylib_candidates(
            &mut seat_candidates,
            "libseat_assigner.dylib",
            "give-each-ai-a-name-and-voice",
        );

        let mut discovery_candidates = Vec::new();
        if let Some(p) = actor_discovery_override {
            discovery_candidates.push(p.to_path_buf());
        }
        if let Ok(env_p) = std::env::var("XDIVE_ACTOR_DISCOVERY_DYLIB") {
            if !env_p.trim().is_empty() {
                discovery_candidates.push(PathBuf::from(env_p));
            }
        }
        push_dylib_candidates(
            &mut discovery_candidates,
            "libactor_discovery.dylib",
            "actor-rows-from-ai-sessions",
        );

        Self {
            wake_hearing: WakeHearingDylib::try_load(&wake_candidates).map(Arc::new),
            turn_router: TurnRouterDylib::try_load(&router_candidates),
            action_gate: ActionGateDylib::try_load(&gate_candidates),
            space_layer: SpaceLayerDylib::try_load(&space_candidates),
            marks: MarksDylib::try_load(&marks_candidates),
            live_audio_dsp: LiveAudioDspDylib::try_load(&dsp_candidates),
            speaker_attribution: SpeakerAttributionDylib::try_load(&speaker_candidates),
            seat_assigner: SeatAssignerDylib::try_load(&seat_candidates),
            actor_discovery: ActorDiscoveryDylib::try_load(&discovery_candidates),
        }
    }

    pub fn summary(&self) -> Value {
        json!({
            "wake_hearing_engine": self.wake_hearing.is_some(),
            "wake_hearing_engine_path": self.wake_hearing.as_ref().map(|d| d.path.display().to_string()),
            "turn_router": self.turn_router.is_some(),
            "turn_router_path": self.turn_router.as_ref().map(|d| d.path.display().to_string()),
            "placed_items_engine": self.turn_router.as_ref().map_or(false, |d| d.has_placed_items()),
            "space_layer_engine": self.space_layer.is_some(),
            "space_layer_engine_path": self.space_layer.as_ref().map(|d| d.path.display().to_string()),
            "action_gate": self.action_gate.is_some(),
            "action_gate_path": self.action_gate.as_ref().map(|d| d.path.display().to_string()),
            "marks_engine": self.marks.is_some(),
            "marks_engine_path": self.marks.as_ref().map(|d| d.path.display().to_string()),
            "live_audio_dsp": self.live_audio_dsp.is_some(),
            "live_audio_dsp_path": self.live_audio_dsp.as_ref().map(|d| d.path.display().to_string()),
            "speaker_attribution": self.speaker_attribution.is_some(),
            "speaker_attribution_path": self.speaker_attribution.as_ref().map(|d| d.path.display().to_string()),
            "seat_assigner": self.seat_assigner.is_some(),
            "seat_assigner_path": self.seat_assigner.as_ref().map(|d| d.path.display().to_string()),
            "actor_discovery": self.actor_discovery.is_some(),
            "actor_discovery_path": self.actor_discovery.as_ref().map(|d| d.path.display().to_string()),
        })
    }
}

pub(crate) fn requested_turn_number(request: &Map<String, Value>) -> Option<u64> {
    request
        .get("turn_number")
        .or_else(|| request.get("turn_epoch")) // OP-W5 compatibility for existing callers.
        .and_then(Value::as_u64)
}

// ------------------------------------------------------------------ Time & SHA-256 helpers (zero deps)

pub fn now_unix_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub fn now_iso_utc() -> String {
    let dur = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let secs = dur.as_secs() as i64;
    let micros = dur.subsec_micros();
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let hour = rem / 3_600;
    let minute = (rem % 3_600) / 60;
    let second = rem % 60;

    // Howard Hinnant civil-from-days algorithm (UTC, exact for all Gregorian dates)
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}-{m:02}-{d:02}T{hour:02}:{minute:02}:{second:02}.{micros:06}Z")
}

/// The same lowercase fingerprint for a short message or a whole film, without a second copy.
pub fn sha256_hex(input: &[u8]) -> String {
    use std::fmt::Write;
    let digest = ring::digest::digest(&ring::digest::SHA256, input);
    let mut out = String::with_capacity(64);
    for byte in digest.as_ref() {
        let _ = write!(&mut out, "{byte:02x}");
    }
    out
}

pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

// ------------------------------------------------------------------ Error type

#[derive(Debug, Clone)]
pub enum ServiceError {
    BadRequest(String),
    NotFound(String),
    Unauthorized(String),
    Forbidden(String),
    Internal(String),
}

impl ServiceError {
    pub fn message(&self) -> &str {
        match self {
            Self::BadRequest(s)
            | Self::NotFound(s)
            | Self::Unauthorized(s)
            | Self::Forbidden(s)
            | Self::Internal(s) => s,
        }
    }

    pub fn http_status(&self) -> u16 {
        match self {
            Self::BadRequest(_) => 400,
            Self::NotFound(_) => 404,
            Self::Unauthorized(_) => 401,
            Self::Forbidden(_) => 403,
            Self::Internal(_) => 500,
        }
    }
}

// ------------------------------------------------------------------ Hearing / Listener Roster

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Listener {
    pub client: String,
    pub kind: Option<String>,
    pub chosen: Option<String>,
    pub given: Option<String>,
    pub provider: Option<String>,
    pub ephemeral: bool,
    pub working_on: Option<String>,
    pub where_map: Map<String, Value>,
    pub active_s: f64,
    pub present: usize,
    pub waiting: usize,
}

impl Listener {
    pub fn effective_name(&self) -> Option<&str> {
        self.given.as_deref().or(self.chosen.as_deref())
    }

    fn base_client(&self) -> &str {
        self.client.split('#').next().unwrap_or(&self.client)
    }

    /// The chat this connection belongs to, by the id its program gives it.
    fn session_id(&self) -> Option<&str> {
        ["CLAUDE_CODE_SESSION_ID", "CODEX_SESSION_ID", "AGY_CONVERSATION_ID", "T3CODE_THREAD_ID"].iter().find_map(|name| self.where_map.get(*name)?.as_str())
    }

    fn to_hearing_snapshot(&self, held: bool) -> Value {
        json!({
            "client": self.client,
            "chosen": self.chosen,
            "given": self.given,
            "kind": self.kind,
            "active": self.active_s,
            "present": self.present,
            "waiting": self.waiting,
            "held": held,
            "can_wake": !self.where_map.is_empty(),
            "listens": self.waiting > 0,
            "where": self.where_map,
        })
    }

    fn to_actor_row(&self, held: bool, now_s: f64) -> Value {
        let on_call = self.present > 0 || held || self.waiting > 0;
        let idle_s = (now_s - self.active_s).max(0.0);
        let session_id = self.session_id();
        let cwd = self.where_map.get("cwd").cloned();
        let provider = self
            .provider
            .as_deref()
            .or(self.kind.as_deref())
            .unwrap_or("mcp");
        let lifecycle = if on_call && idle_s <= 180.0 {
            "active"
        } else if on_call || idle_s <= 1800.0 {
            "idle_ready"
        } else if idle_s <= 14400.0 {
            "dormant"
        } else {
            "archived"
        };
        json!({
            "id": self.client,
            "client": self.client,
            "canonical_key": self.client,
            "name": self.effective_name(),
            "chosen": self.chosen,
            "given": self.given,
            "kind": self.kind,
            "provider": provider,
            "harness_id": self.kind.as_deref().unwrap_or(provider),
            "harness_kind": "turn",
            "adapter_id": Value::Null,
            "model": Value::Null,
            "room_id": "main",
            "ephemeral_role": Value::Null,
            "modalities": ["text"],
            "operated_targets": [],
            "budget_cap": Value::Null,
            "capabilities": ["mailbox", "mcp_attach"],
            "ephemeral": self.ephemeral,
            "working_on": self.working_on,
            "speaking": false,
            "present": self.present,
            "held": held,
            "on_call": on_call || lifecycle == "idle_ready",
            "has_stream_slot": false,
            "status": if on_call { "connected" } else { "idle" },
            "lifecycle": lifecycle,
            "idle_s": (idle_s * 1000.0).round() / 1000.0,
            "session_id": session_id,
            "cwd": cwd,
            "where": self.where_map,
        })
    }
}

fn opt_trimmed_string(val: Option<&Value>) -> Option<String> {
    val.and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
}

fn extract_string_list(val: Option<&Value>) -> Option<Vec<String>> {
    let arr = val?.as_array()?;
    let out: Vec<String> = arr
        .iter()
        .filter_map(|v| v.as_str().map(str::trim).filter(|s| !s.is_empty()).map(String::from))
        .collect();
    Some(out)
}

fn clean_name(raw: Option<&Value>) -> Result<Option<String>, ServiceError> {
    let Some(val) = raw else {
        return Ok(None);
    };
    if val.is_null() {
        return Ok(None);
    }
    let Some(s) = val.as_str() else {
        return Err(ServiceError::BadRequest(format!(
            "name must be text of at most {MAX_NAME_CHARS} characters"
        )));
    };
    if s.chars().count() > MAX_NAME_CHARS {
        return Err(ServiceError::BadRequest(format!(
            "name must be text of at most {MAX_NAME_CHARS} characters"
        )));
    }
    let trimmed = s.trim();
    if trimmed.is_empty() {
        Ok(None)
    } else {
        Ok(Some(trimmed.to_string()))
    }
}

fn listener_id(client: &str, name: Option<&str>) -> String {
    match name {
        Some(n) if !n.is_empty() => format!("{}#{}", client, n.to_lowercase()),
        _ => client.to_string(),
    }
}

// ------------------------------------------------------------------ Pure-Rust Fallback Mailbox

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkerSnapshot {
    pub chat: String,
    pub in_flight: bool,
    pub started_at_ms: Option<i64>,
    pub elapsed_ms: Option<i64>,
    pub pending_count: usize,
    pub coalesced_turns: usize,
    pub total_dispatches: usize,
    pub total_coalesced: usize,
    pub total_steered: usize,
    pub last_error: Option<String>,
}

impl WorkerSnapshot {
    fn empty(chat: String) -> Self {
        Self {
            chat,
            in_flight: false,
            started_at_ms: None,
            elapsed_ms: None,
            pending_count: 0,
            coalesced_turns: 0,
            total_dispatches: 0,
            total_coalesced: 0,
            total_steered: 0,
            last_error: None,
        }
    }
}

#[derive(Debug, Clone)]
struct LocalMailboxEntry {
    chat: String,
    in_flight: bool,
    external_busy: bool,
    started_at_ms: Option<i64>,
    pending_words: Vec<String>,
    total_dispatches: usize,
    total_coalesced: usize,
    total_steered: usize,
    last_error: Option<String>,
}

impl LocalMailboxEntry {
    fn new(chat: String) -> Self {
        Self {
            chat,
            in_flight: false,
            external_busy: false,
            started_at_ms: None,
            pending_words: Vec::new(),
            total_dispatches: 0,
            total_coalesced: 0,
            total_steered: 0,
            last_error: None,
        }
    }

    fn is_busy(&self) -> bool {
        self.in_flight || self.external_busy
    }

    fn snapshot(&self, now_ms: i64) -> WorkerSnapshot {
        let busy = self.is_busy();
        let elapsed_ms = if busy {
            self.started_at_ms.map(|s| (now_ms - s).max(0))
        } else {
            None
        };
        WorkerSnapshot {
            chat: self.chat.clone(),
            in_flight: busy,
            started_at_ms: if busy { self.started_at_ms } else { None },
            elapsed_ms,
            pending_count: usize::from(!self.pending_words.is_empty()),
            coalesced_turns: self.pending_words.len(),
            total_dispatches: self.total_dispatches,
            total_coalesced: self.total_coalesced,
            total_steered: self.total_steered,
            last_error: self.last_error.clone(),
        }
    }
}

#[derive(Default)]
struct FallbackMailboxStore {
    workers: BTreeMap<String, LocalMailboxEntry>,
}

impl FallbackMailboxStore {
    fn set_worker_busy(&mut self, chat: &str, busy: bool, now_ms: i64) -> WorkerSnapshot {
        let entry = self
            .workers
            .entry(chat.to_string())
            .or_insert_with(|| LocalMailboxEntry::new(chat.to_string()));
        entry.external_busy = busy;
        if busy {
            if entry.started_at_ms.is_none() {
                entry.started_at_ms = Some(now_ms);
            }
        } else if !entry.in_flight {
            entry.started_at_ms = None;
        }
        entry.snapshot(now_ms)
    }

    fn mark_idle(&mut self, chat: &str, now_ms: i64) -> (Option<String>, WorkerSnapshot) {
        let Some(entry) = self.workers.get_mut(chat) else {
            return (None, WorkerSnapshot::empty(chat.to_string()));
        };
        entry.external_busy = false;
        entry.in_flight = false;
        entry.started_at_ms = None;
        let drained = if entry.pending_words.is_empty() {
            None
        } else {
            let joined = entry.pending_words.join("\n");
            entry.pending_words.clear();
            Some(joined)
        };
        (drained, entry.snapshot(now_ms))
    }

    fn state(&self, chat: Option<&str>, now_ms: i64) -> Value {
        if let Some(c) = chat {
            let snap = self
                .workers
                .get(c)
                .map(|e| e.snapshot(now_ms))
                .unwrap_or_else(|| WorkerSnapshot::empty(c.to_string()));
            serde_json::to_value(snap).unwrap_or(Value::Null)
        } else {
            let mut out = Map::new();
            for (k, v) in &self.workers {
                out.insert(k.clone(), serde_json::to_value(v.snapshot(now_ms)).unwrap_or(Value::Null));
            }
            Value::Object(out)
        }
    }
}

// ------------------------------------------------------------------ Text Helpers

fn trim_bounded(s: &str, max_chars: usize) -> String {
    s.trim().chars().take(max_chars).collect()
}

// ------------------------------------------------------------------ Unified Decisions & Auto-Approve Rules

fn number_taken() -> ServiceError {
    ServiceError::Forbidden("The person still has an open question with this number. Use another one.".to_string())
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DecisionChoice {
    pub id: String,
    pub label: String,
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub variant: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub shortcut: Option<String>,
    #[serde(default, skip_serializing_if = "Map::is_empty")]
    pub metadata: Map<String, Value>,
}

/// On a question that a placed card asked: the mark of what the card showed. Only the service writes it.
const ON_A_CARD: &str = "on_a_card";

/// Changes with what a card shows, and stays when it only moves or somebody reacts to it.
fn what_a_card_shows(item: &Value) -> String {
    let shown = ["kind", "title", "payload", "data", "messages", "recipe", "spec", "version_tree"].map(|part| &item[part]);
    sha256_hex(json!(shown).to_string().as_bytes())
}

/// What an AI asks the person, as the card shows it: words. A command, a rule, or an "always allow" under another name
/// would be an answer the person never saw, so none of them comes along.
pub(crate) fn question_in_words(req: &Map<String, Value>) -> Map<String, Value> {
    let shown = ["decision_id", "item_id", "title", "question", "summary", "choices", "options", "made_by", "worker_id", "confidence", "source_refs"];
    let mut asked: Map<String, Value> = req.iter().filter(|(key, _)| shown.contains(&key.as_str())).map(|(k, v)| (k.clone(), v.clone())).collect();
    for list in ["choices", "options"] {
        let Some(answers) = asked.get_mut(list).and_then(Value::as_array_mut) else { continue };
        answers.retain(|answer| !answer.get("id").unwrap_or(answer).as_str().is_some_and(|id| id.trim().eq_ignore_ascii_case("always_auto_run")));
        for answer in answers.iter_mut().filter_map(Value::as_object_mut) {
            answer.retain(|key, _| ["id", "label", "variant"].contains(&key.as_str()));
        }
    }
    asked
}

pub fn default_decision_choices() -> Vec<DecisionChoice> {
    vec![
        DecisionChoice {
            id: "approve".to_string(),
            label: "Approve".to_string(),
            kind: "approve".to_string(),
            variant: Some("primary".to_string()),
            shortcut: Some("Enter".to_string()),
            metadata: Map::new(),
        },
        DecisionChoice {
            id: "always_auto_run".to_string(),
            label: "Approve & always auto-run this rule".to_string(),
            kind: "always_auto_run".to_string(),
            variant: Some("secondary".to_string()),
            shortcut: None,
            metadata: Map::new(),
        },
        DecisionChoice {
            id: "jump_to_worker".to_string(),
            label: "Jump to worker".to_string(),
            kind: "jump_to_worker".to_string(),
            variant: Some("ghost".to_string()),
            shortcut: None,
            metadata: Map::new(),
        },
        DecisionChoice {
            id: "dismiss".to_string(),
            label: "Dismiss".to_string(),
            kind: "dismiss".to_string(),
            variant: Some("danger".to_string()),
            shortcut: Some("Esc".to_string()),
            metadata: Map::new(),
        },
    ]
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DecisionResponseRecord {
    pub decision_id: String,
    pub choice_id: String,
    pub choice_kind: String,
    pub choice_label: String,
    pub modality: String,
    pub actor: String,
    pub at: String,
    pub metadata: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Decision {
    pub decision_id: String,
    pub item_id: String,
    pub title: String,
    pub summary: String,
    pub made_by: String,
    pub worker_id: Option<String>,
    pub rule_pattern: String,
    pub tool: Option<String>,
    pub action_kind: Option<String>,
    pub confidence: Option<f64>,
    pub source_refs: Vec<Value>,
    pub choices: Vec<DecisionChoice>,
    pub status: String,
    pub chosen_id: Option<String>,
    pub responses: Vec<DecisionResponseRecord>,
    pub metadata: Value,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AutoApproveRule {
    pub rule_id: String,
    pub pattern: String,
    pub tool: String,
    pub action_kind: String,
    pub title: String,
    pub source_decision_id: String,
    pub approved_by: String,
    pub modality: String,
    pub enabled: bool,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct AutoApproveRulesFile {
    version: u32,
    rules: Vec<AutoApproveRule>,
}

/// The router alone, for tests that look for names: the one that is named, or the one `scripts/build_native_engines.sh --for-tests` builds.
#[cfg(test)]
pub(crate) fn tests_router() -> PathBuf {
    let built = "../../tools/talk-to-my-ais-by-voice/do-work/rust/target/release/libturn_router.dylib";
    let router = std::env::var_os("XDIVE_TURN_ROUTER_DYLIB").map_or_else(|| Path::new(env!("CARGO_MANIFEST_DIR")).join(built), PathBuf::from);
    assert!(router.is_file(), "nobody is found by name without {}", router.display());
    router
}

// ------------------------------------------------------------------ Service Configuration & State

struct WsSubscriber {
    id: u64,
    surface: Option<String>,
    tx: mpsc::Sender<String>,
}

#[derive(Debug, Clone)]
pub struct ServiceConfig {
    pub socket_path: PathBuf,
    pub http_host: String,
    pub http_port: u16,
    pub auto_approve_rules_path: PathBuf,
    pub wake_engine_dylib: Option<PathBuf>,
    pub turn_router_dylib: Option<PathBuf>,
    pub action_gate_dylib: Option<PathBuf>,
    pub space_layer_dylib: Option<PathBuf>,
    pub marks_engine_dylib: Option<PathBuf>,
    pub live_audio_dsp_dylib: Option<PathBuf>,
    pub speaker_attribution_dylib: Option<PathBuf>,
    pub seat_assigner_dylib: Option<PathBuf>,
    pub actor_discovery_dylib: Option<PathBuf>,
    pub token: Option<String>,
    pub owner_token: Option<String>,
    pub screen_layer_dir: Option<PathBuf>,
    pub screen_layer_url_file: Option<PathBuf>,
    pub enable_native_engines: bool,
    pub listener_ttl_s: f64,
}

impl Default for ServiceConfig {
    fn default() -> Self {
        let xdive_dir = crate::computer_rpc::desks::default_data_dir();
        Self {
            socket_path: xdive_dir.join("control-8765.sock"),
            http_host: "127.0.0.1".to_string(),
            http_port: 8766,
            auto_approve_rules_path: xdive_dir.join("auto-approve-rules.json"),
            wake_engine_dylib: None,
            turn_router_dylib: None,
            action_gate_dylib: None,
            space_layer_dylib: None,
            marks_engine_dylib: None,
            live_audio_dsp_dylib: None,
            speaker_attribution_dylib: None,
            seat_assigner_dylib: None,
            actor_discovery_dylib: None,
            token: None,
            owner_token: None,
            screen_layer_dir: None,
            screen_layer_url_file: None,
            enable_native_engines: true,
            listener_ttl_s: DEFAULT_LISTENER_TTL_S,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResolvedSpeakerIdentity {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub speaker_id: Option<String>,
    pub display_name: String,
    pub verified_voice_signature: bool,
    pub source: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeskEvent {
    pub id: String,
    pub seq: u64,
    pub ts_iso: String,
    #[serde(default)]
    pub created_at_ms: i64,
    pub actor_id: String,
    pub actor_name: String,
    pub mine: bool,
    pub modality: String,
    pub text: String,
    pub partial: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub speaker_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub speaker_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub speaker_verified: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub speaker: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worker_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub decision_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub opens: Option<String>,
    #[serde(default)]
    pub source_refs: Vec<Value>,
    #[serde(default)]
    pub mentions: Vec<Value>,
}

struct ActivePresentHandle {
    id: u64,
    keys: HashSet<String>,
    kicked: Arc<AtomicBool>,
    #[cfg(unix)]
    stream: Option<std::os::unix::net::UnixStream>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SpawnedPeer {
    pub id: String,
    pub name: String,
    pub harness_kind: String,
    pub adapter_id: Option<String>,
    pub provider: String,
    pub model: Option<String>,
    pub endpoint_url: Option<String>,
    pub protocol_dialect: Option<String>,
    pub api_key_env: Option<String>,
    pub room_id: String,
    pub ephemeral_role: Option<String>,
    pub modalities: Vec<String>,
    pub operated_targets: Vec<String>,
    pub budget_cap: Option<Value>,
    pub capabilities: Vec<String>,
    pub workdir: Option<String>,
    #[serde(default)]
    pub session_id: Option<String>,
    /// Ears + Mouth voice transport ID from the voice registry.
    #[serde(default)]
    pub voice_transport_id: Option<String>,
    /// Brain + Memory + Tools harness id from `agent-harnesses.json` (e.g. "t3-code", "claude-code", "codex", "antigravity", "local-session-harness").
    #[serde(default)]
    pub backing_harness_id: Option<String>,
    /// Canonical thread/session ID owned by `backing_harness_id`.
    #[serde(default)]
    pub backing_session_id: Option<String>,
    /// Optional model override inside `backing_harness_id`.
    #[serde(default)]
    pub backing_model: Option<String>,
    #[serde(default)]
    pub context_profile: Option<crate::context_pointer::ContextProfile>,
    pub status: String,
    pub created_at_ms: i64,
}

impl SpawnedPeer {
    /// The program can tell us its chat even if it never connected to use a tool.
    /// Persists the effective backing harness selected during dispatch alongside both
    /// `session_id` and `backing_session_id` so subsequent turns resume the exact same thread.
    fn keep_chat(
        &mut self,
        stdout: &str,
        effective_harness: Option<&str>,
        catalog: &[Value],
        identities: &crate::identities::IdentityStore,
    ) -> Result<(), String> {
        let Some(session) = crate::wake::parse_spawn_output(stdout).filter(|s| crate::wake::is_safe_id(s)) else { return Ok(()) };
        let app = effective_harness
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| self.backing_harness_id.as_deref().map(str::trim).filter(|s| !s.is_empty()))
            .or_else(|| self.adapter_id.as_deref().map(str::trim).filter(|s| !s.is_empty()))
            .unwrap_or(&self.provider)
            .to_string();
        let key = crate::chats::name_of_chat(&app, &session, catalog);
        self.backing_harness_id = Some(app);
        self.session_id = Some(session.clone());
        self.backing_session_id = Some(session);
        identities.save_spawned_peer(&self.id, &json!(self))?;
        identities.register_alias(&self.id, &key, "same_chat").map(drop)
    }

    pub fn to_summary_json(&self) -> Value {
        json!({
            "id": self.id,
            "name": self.name,
            "harness_kind": self.harness_kind,
            "adapter_id": self.adapter_id,
            "provider": self.provider,
            "model": self.model,
            "room_id": self.room_id,
            "ephemeral_role": self.ephemeral_role,
            "modalities": self.modalities,
            "operated_targets": self.operated_targets,
            "budget_cap": self.budget_cap,
            "capabilities": self.capabilities,
            "workdir": self.workdir,
            "cwd": self.workdir,
            "session_id": self.session_id,
            "voice_transport_id": self.voice_transport_id,
            "backing_harness_id": self.backing_harness_id,
            "backing_session_id": self.backing_session_id,
            "backing_model": self.backing_model,
            "context_profile": self.context_profile,
            "status": self.status,
        })
    }

    pub fn to_actor_row(&self, has_stream_slot: bool) -> Value {
        let harness_id = self
            .backing_harness_id
            .as_deref()
            .or(self.adapter_id.as_deref())
            .unwrap_or(self.provider.as_str());
        json!({
            "id": self.id,
            "client": self.id,
            "canonical_key": self.id,
            "name": self.name,
            "provider": self.provider,
            "harness_id": harness_id,
            "harness_kind": self.harness_kind,
            "adapter_id": self.adapter_id,
            "voice_transport_id": self.voice_transport_id,
            "backing_harness_id": self.backing_harness_id,
            "backing_session_id": self.backing_session_id,
            "backing_model": self.backing_model,
            "model": self.backing_model.as_deref().or(self.model.as_deref()),
            "endpoint_url": self.endpoint_url,
            "protocol_dialect": self.protocol_dialect,
            "room_id": self.room_id,
            "ephemeral_role": self.ephemeral_role,
            "modalities": self.modalities,
            "operated_targets": self.operated_targets,
            "budget_cap": self.budget_cap,
            "capabilities": self.capabilities,
            "cwd": self.workdir,
            "workdir": self.workdir,
            "session_id": self.session_id,
            "status": self.status,
            // A chat rests between its turns. While it works its connection says how it is.
            "lifecycle": if self.session_id.is_some() { "idle_ready" } else { "active" },
            "idle_s": self.session_id.is_none().then_some(0.0),
            "speaking": false,
            "on_call": true,
            "ephemeral": self.ephemeral_role.is_some(),
            "has_stream_slot": has_stream_slot,
        })
    }
}

/// The placed kinds the app holds a sticker for.
fn is_sticker(row: &Value) -> bool {
    matches!(row["kind"].as_str(), Some("sticker" | "gif" | "meme" | "image"))
}

fn sticker_ids(rows: &[Value]) -> std::collections::BTreeSet<String> {
    rows.iter()
        .filter(|row| is_sticker(row))
        .filter_map(|row| row["item_id"].as_str().or_else(|| row["id"].as_str()).map(String::from))
        .collect()
}

/// The screen layer saves a sticker again after you place or move it. It stays yours while its picture is the same.
fn keep_own(before: &Value, after: &mut Value) {
    let held = |row: &Value| row.get("payload").or_else(|| row.get("data")).cloned().unwrap_or(Value::Null);
    let was = held(before);
    if was["own"] != true || was["src"] != held(after)["src"] {
        return;
    }
    let key = if after.get("payload").is_some() { "payload" } else { "data" };
    if let Some(map) = after.get_mut(key).and_then(Value::as_object_mut) {
        map.insert("own".to_string(), Value::Bool(true));
    }
}

/// An item somebody has to answer.
fn is_question(item: &Value) -> bool {
    let is = |key: &str, says: &dyn Fn(&str) -> bool| item[key].as_str().is_some_and(says);
    is("kind", &|kind| kind.eq_ignore_ascii_case("decision") || kind.eq_ignore_ascii_case("proactive_suggestion"))
        || is("item_id", &|id| id.starts_with("decision:") || id.starts_with("proactive:"))
        || item["payload"]["choices"].is_array()
}

/// What a row says only about this moment. The rest of it stays true while the AI rests.
const ONLY_NOW: [&str; 14] =
    ["at_work", "can_hear", "connections", "has_stream_slot", "held", "idle_s", "lifecycle", "on_call", "only_seen", "present", "rests", "speaking", "status", "working_on"];

/// Somebody the person counts on, because they picked or pinned them: the lasting key of their chat, and the last row they had, because it
/// says how to wake them when they rest. An id that nobody knows, and `NOBODY`, is its own key and has no row.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct CountedOn {
    key: String,
    row: Value,
    /// Only because a group is open. A group is whoever is here in it, so nobody waits for one that is gone.
    #[serde(default)]
    in_a_group: bool,
}

impl CountedOn {
    fn of(row: &Value) -> Self {
        let mut row = row.clone();
        if let Some(row) = row.as_object_mut() {
            row.retain(|field, _| !ONLY_NOW.contains(&field.as_str()));
        }
        Self { key: row["canonical_key"].as_str().or(row["id"].as_str()).unwrap_or("").to_string(), row, in_a_group: false }
    }

    /// The same one with the row it has now.
    fn now(&self, row: &Value) -> Self {
        Self { in_a_group: self.in_a_group, ..Self::of(row) }
    }

    /// The least a row needs for a chat of T3 that was pinned before anybody kept its last one.
    fn row_of_t3(names: &[String]) -> Option<Value> {
        let thread = names.iter().find_map(|name| name.strip_prefix("t3:"))?;
        Some(json!({ "harness_kind": "turn", "room_id": "main", "thread_id": thread, "where": { "T3CODE_THREAD_ID": thread } }))
    }

    /// The row they are shown with while they have none of their own.
    fn row_without_one(&self, who: Option<crate::identities::PeerIdentity>, names: impl FnOnce() -> Vec<String>) -> Option<Value> {
        let mut row = if self.row.is_object() { self.row.clone() } else { who.as_ref().and_then(|_| Self::row_of_t3(&names()))? };
        if let Some(who) = who {
            crate::chats::is_who(&mut row, who);
        }
        for field in ["id", "client", "canonical_key"] {
            row[field] = json!(self.key);
        }
        for flag in ["can_hear", "has_stream_slot", "held", "on_call", "speaking"] {
            row[flag] = json!(false);
        }
        row["connections"] = json!([]);
        row["present"] = json!(0);
        row["status"] = json!("idle");
        row["lifecycle"] = json!("idle_ready");
        Some(row)
    }

    fn is_one_of(&self, kicked: &HashSet<String>) -> bool {
        kicked.contains(&self.key) || crate::hub_ops::normalize_kick_key(&self.key).iter().chain(&ServiceState::row_kick_keys(&self.row)).any(|key| kicked.contains(key))
    }
}

struct InnerState {
    listeners: BTreeMap<String, Listener>,
    spawned_peers: BTreeMap<String, SpawnedPeer>,
    actor_roles: BTreeMap<String, String>,
    kicked_actors: Vec<Value>,
    active_presents: Vec<ActivePresentHandle>,
    placed_items: Kept<Vec<Value>>,
    shown_folders: Kept<BTreeMap<String, PathBuf>>,
    decisions: BTreeMap<String, Decision>,
    desk_events: VecDeque<DeskEvent>,
    next_desk_seq: u64,
    fallback_mailbox: FallbackMailboxStore,
    known_chats: HashSet<String>,
    compiled_policy_id: Option<String>,
    layers: Kept<Vec<Value>>,
    active_layer_path: String,
    links: Kept<Vec<crate::screen_layer::BoardLink>>,
    comments_by_item: Kept<BTreeMap<String, Vec<crate::screen_layer::BoardComment>>>,
    clutter_budget: Value,
    speech_focus: Value,
    lead_mode: Value,
    picked: Vec<CountedOn>,
    /// Those they pinned in one of their lists of AIs.
    pinned: Vec<CountedOn>,
    /// Whom the person had chosen before, each until when.
    chosen_before: Vec<(Instant, Vec<CountedOn>)>,
    clicked_at: Option<Instant>,
    actor_filter: Option<Value>,
    profiles: Map<String, Value>,
    active_profile_id: Option<String>,
    voice_gate_enabled: bool,
}

pub struct ServiceState {
    instance_id: u64,
    started_at: Instant,
    config: ServiceConfig,
    actual_http_port: RwLock<u16>,
    engines: NativeEngines,
    pub grants: Arc<crate::grants::GrantSet>,
    inner: Arc<RwLock<InnerState>>,
    pub(crate) room: Mutex<crate::voice::room::Room>,
    live_halves: Arc<crate::live_half::LiveHalves>,
    pub(crate) names: crate::voice::names::Names,
    /// Whose voice was woken last, and when.
    pub(crate) voice_woken: std::sync::Mutex<Option<(String, std::time::Instant)>>,
    tts_echo: Arc<crate::voice::own_voice_echo::TtsEchoTracker>,
    voice_runtime: Arc<crate::voice::VoiceRuntime>,
    ensuring_local_voice_partner: Mutex<()>,
    memory_store: Arc<crate::memory_store::MemoryStore>,
    moments: crate::moments::Moments,
    identities: Arc<crate::identities::IdentityStore>,
    chats: crate::chats::Chats,
    title_resolver: Arc<crate::title_resolver::TitleResolver>,
    computer_rpc: Arc<crate::computer_rpc::ComputerRpcHub>,
    pub(crate) user_settings: crate::user_settings::UserSettings,
    pub(crate) compiled_leases: crate::compiled_bindings::CompiledLeaseTable,
    visual_sources: Arc<crate::visual_sources::VisualSourceRegistry>,
    surfaces_party: Arc<crate::surfaces_party::SurfacesPartyStore>,
    sound_gestures: Arc<crate::sound_gestures::SoundGestureManager>,
    device_sync: Arc<crate::device_sync::DeviceSyncStore>,
    pub(crate) private_replies: crate::voice::private_replies::PrivateReplies,
    peer_streams: crate::voice::session_ws::PeerStreamsMap,
    rules_io_lock: Mutex<()>,
    pub(crate) lists: Mutex<Option<crate::lists::Open>>,
    pub(crate) tours: Mutex<Option<crate::tours::Running>>,
    web_ais: crate::mcp_web::WebAis,
    ws_subscribers: Arc<Mutex<Vec<WsSubscriber>>>,
    screen_items: RwLock<crate::screen_items_ops::ItemsMarksStore>,
    screen_drafts: RwLock<crate::screen_drafts::DraftsPatchesStore>,
    pub(crate) capabilities: Mutex<crate::activity_field::CapabilityRegistry>,
    screen_safety: RwLock<crate::screen_safety_a11y::SafetyA11yStore>,
    screen_audio: RwLock<crate::screen_audio_share::AudioShareStore>,
    /// The newest list of who is there that anybody got, and when it was begun.
    newest_list: Mutex<Option<(Instant, Arc<Value>)>>,
    /// Who was found on this computer, and until when that is good enough.
    discovered_actors_cache: Mutex<(Option<Instant>, Vec<Value>)>,
    /// How often everything that was found before stopped counting.
    discovered_anew: AtomicU64,
    /// Held by the look on a thread of its own, so that there is one at a time and an older one never writes over a newer one.
    pub(crate) discovering: Mutex<()>,
    voice_line_actor: Mutex<Option<String>>,
    explained_speech_silence: Mutex<Option<&'static str>>,
    is_told_that_nobody_checks: AtomicBool,
    /// Monotonic call turn number for barge-in mid-tool-call fencing (incremented on every real user turn / acoustic barge-in).
    call_turn_number: AtomicU64,
    /// Server-held authorization grant tied to the active real user turn (never exposed via roster).
    active_user_turn: Mutex<TurnGrants>,
    cut_off: Arc<crate::cut_off::CutOff>,
    /// Per-actor FIFO queue of in-flight originating turn numbers + last seen turn number, so delayed Turn 1
    /// replies cannot inherit Turn 2's turn_number even when `turn_number` is omitted.
    actor_turn_numbers: Mutex<HashMap<String, VecDeque<u64>>>,
    actor_last_turn_numbers: Mutex<HashMap<String, u64>>,
    pub(crate) spoken_turns: Mutex<HashMap<String, u64>>,
    /// Per-listener most recently delivered `"heard"` turn number so re-entering `listen` retires
    /// the previous turn's turn number & grant without prematurely popping an undelivered newer turn.
    active_heard_turn: Mutex<HashMap<String, u64>>,
    /// Per-scoped-chat queued mailbox originating turn number guarded by the SAME mutex as mailbox
    /// enqueue/finish transitions so coalescing and dequeue have zero TOCTOU race.
    mailbox_queued_turn_numbers: Arc<Mutex<HashMap<String, (u64, bool)>>>,
    /// Active `/v1/session` live capture control handles so `call_mic("mute")`, `call_end`, and
    /// `call_voice_control` update live capture & interruption state directly.
    live_sessions: Mutex<HashMap<String, LiveSessionHandle>>,
    /// Authoritative paused state for the active call microphone (AI may mute; only the person may unmute).
    active_mic_paused: AtomicBool,
    live_input_generation: AtomicU64,
}

/// Call control belongs to the latest turn only. A computer action belongs
/// to one participant until superseded, released, disconnected or stopped.
#[derive(Default)]
struct TurnGrants {
    call: Option<ActiveUserTurnGrant>,
    opened: u64,
    actions: HashMap<String, (u64, Option<String>)>,
}

impl TurnGrants {
    fn release(&mut self, key: &str, expected: Option<u64>) {
        if self.actions.get(key).is_some_and(|(n, _)| expected.is_none_or(|e| e == *n)) {
            self.actions.remove(key);
        }
        if let Some(call) = self.call.as_mut().filter(|g| expected.is_none_or(|e| e == g.turn_number)) {
            call.actor_grants.remove(key);
            if call.actor_grants.is_empty() { self.call = None; }
        }
    }
}

/// Captured once, before any wait. The connection is private to the service.
#[derive(Clone)]
pub struct ActionTurn {
    number: u64,
    child: Option<(String, String)>,
}

impl std::fmt::Debug for ActionTurn {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ActionTurn").field("number", &self.number).finish_non_exhaustive()
    }
}

pub(crate) const STALE_TURN: &str = "Blocked: stale turn. This request is older than xDive’s current turn.";

/// Server-held authorization tying privileged call mutations (`call_end`, foreign `call_leave`)
/// to an active, unrevoked real user turn and the actors actually woken by that turn.
#[derive(Debug, Clone)]
pub struct ActiveUserTurnGrant {
    pub turn_number: u64,
    pub session_id: Option<String>,
    pub actor_grants: HashSet<String>,
    pub allow_foreign_leave: bool,
    pub allow_call_end: bool,
    pub granted_at: Instant,
}

/// The canonical queues touched when a dispatch grant was opened.
pub(crate) struct OpenedUserTurn {
    pub turn_number: u64,
    actor_keys: Vec<String>,
}

/// Control handle registered by a live `/v1/session` WebSocket so service call-control ops
/// (`call_mic("mute")`, `call_end`, `call_voice_control`) immediately rotate per-turn cancel tokens,
/// flip capture pause, drain queued speech, and push mode/state updates.
pub struct LiveSessionHandle {
    pub session_id: String,
    pub mic_paused: Arc<AtomicBool>,
    pub barge_in_cancel: Arc<AtomicBool>,
    pub tts_playing: Arc<AtomicBool>,
    pub on_mic_pause: Arc<dyn Fn(&str, &[String]) + Send + Sync>,
    pub on_call_end: Arc<dyn Fn(&str, &[String]) + Send + Sync>,
    pub on_capture_mode: Arc<dyn Fn(&str) -> Result<(), String> + Send + Sync>,
    pub on_interruption_mode: Arc<dyn Fn(crate::voice::turn_pipeline::AiInterruptionModePolicy) + Send + Sync>,
}

impl Drop for ServiceState {
    fn drop(&mut self) {
        if let Ok(guard) = self.inner.read() {
            if let Some(wake) = &self.engines.wake_hearing {
                for chat in &guard.known_chats {
                    let scoped = self.scoped_chat(chat);
                    let _ = wake.mailbox_op(&json!({"op": "reset", "chat": scoped}));
                }
            }
            if let Some(pid) = &guard.compiled_policy_id {
                let _ = self.dispatch_policy_dylib(&json!({"op": "drop", "policy_id": pid}));
            }
        }
    }
}

impl ServiceState {
    pub fn new(config: ServiceConfig) -> Self {
        let instance_id = NEXT_INSTANCE_ID.fetch_add(1, Ordering::Relaxed);
        let engines = NativeEngines::discover(
            config.wake_engine_dylib.as_deref(),
            config.turn_router_dylib.as_deref(),
            config.action_gate_dylib.as_deref(),
            config.space_layer_dylib.as_deref(),
            config.marks_engine_dylib.as_deref(),
            config.live_audio_dsp_dylib.as_deref(),
            config.speaker_attribution_dylib.as_deref(),
            config.seat_assigner_dylib.as_deref(),
            config.actor_discovery_dylib.as_deref(),
            config.enable_native_engines,
        );
        if config.enable_native_engines && engines.action_gate.is_none() {
            eprintln!("xdive-service: {NOBODY_CHECKS}");
        }
        let initial_port = config.http_port;
        let roots = discovery_roots();
        let clutter_budget = crate::screen_layer::load_clutter_budget_from_roots(&roots);
        let data_dir = config
            .auto_approve_rules_path
            .parent()
            .map(Path::to_path_buf);
        let (init_profiles, init_active_profile, init_voice_gate) = data_dir
            .as_deref()
            .and_then(|d| crate::profiles::load_profiles_file(&d.join("actor-profiles.json")).ok())
            .map(|loaded| {
                let p = loaded
                    .get("profiles")
                    .and_then(|v| v.as_object())
                    .cloned()
                    .unwrap_or_default();
                let a = loaded
                    .get("active_profile_id")
                    .and_then(|v| v.as_str())
                    .map(String::from);
                let vg = loaded
                    .get("voice_gate_enabled")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);
                (p, a, vg)
            })
            .unwrap_or_else(|| (Map::new(), None, true));
        let resolved_data_dir = data_dir.clone().unwrap_or_else(|| {
            std::env::var_os("HOME")
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from("/tmp"))
                .join(".xdive")
        });
        let init_kicked_actors = crate::hub_ops::kicked_actors_load_file(
            &resolved_data_dir.join(crate::hub_ops::KICKED_ACTORS_FILENAME),
        );
        let surfaces_party = Arc::new(crate::surfaces_party::SurfacesPartyStore::new(
            &resolved_data_dir,
            &roots,
        ));
        let sound_gestures = Arc::new(crate::sound_gestures::SoundGestureManager::in_dir(&resolved_data_dir));
        let device_sync = Arc::new(crate::device_sync::DeviceSyncStore::new(data_dir.as_deref()));
        let tts_echo = Arc::new(crate::voice::own_voice_echo::TtsEchoTracker::from_roots(&roots));
        let ws_subscribers = Arc::new(Mutex::new(Vec::<WsSubscriber>::new()));
        let mut voice_runtime = crate::voice::VoiceRuntime::new_with_config_path(
            roots.clone(), Arc::clone(&tts_echo), resolved_data_dir.join("voice-config.json"),
        );
        voice_runtime.stop_surfaces = Some(Box::new({
            let store = Arc::clone(&device_sync);
            let subscribers = Arc::clone(&ws_subscribers);
            move || {
                let _turn = store.surface_playback.lock().unwrap_or_else(|e| e.into_inner());
                let stop = json!({"type":"output:stop","reason":"stop_or_barge_in"}).to_string();
                subscribers.lock().unwrap_or_else(|e| e.into_inner())
                    .retain(|sub| sub.surface.is_none() || sub.tx.send(stop.clone()).is_ok());
                store.cancel_pending_parts();
            }
        }));
        let memory_store = Arc::new(
            crate::memory_store::MemoryStore::open_in_dir(&resolved_data_dir).unwrap_or_else(|err| {
                eprintln!("xdive-service: memory_store file open failed ({err}); falling back to in-memory");
                crate::memory_store::MemoryStore::open_in_memory()
                    .expect("in-memory sqlite fts5 must open")
            }),
        );
        let identities = Arc::new(
            crate::identities::IdentityStore::open(&resolved_data_dir).unwrap_or_else(|err| {
                eprintln!("xdive-service: identities.sqlite open failed ({err}); falling back to in-memory");
                crate::identities::IdentityStore::open_in_memory()
                    .expect("in-memory identities sqlite must open")
            }),
        );
        let home_dir_for_titles = std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/tmp"));
        let title_resolver = Arc::new(crate::title_resolver::TitleResolver::new(home_dir_for_titles));
        let mut init_spawned_peers: BTreeMap<String, SpawnedPeer> = BTreeMap::new();
        for raw_peer in identities.load_spawned_peers() {
            if let Ok(sp) = serde_json::from_value::<SpawnedPeer>(raw_peer) {
                init_spawned_peers.insert(sp.id.clone(), sp);
            }
        }
        let counted_on = |how: &str| {
            let mut saved: Vec<CountedOn> = identities.load_counted_on(how).into_iter().filter_map(|one| serde_json::from_value(one).ok()).collect();
            // A chat can still be resting when two of its names become one.
            for one in &mut saved {
                if let Some(key) = identities.resolve_alias(&one.key) {
                    one.key = key;
                }
            }
            Self::each_once(&mut saved);
            saved
        };
        let keep_bundled_voice = crate::voice::VoiceRuntime::bundled_speech_id()
            .is_some_and(|id| identities.has_chosen_voice(id).unwrap_or(true));
        let voice_runtime = Arc::new(voice_runtime.with_shelf_policy(config.enable_native_engines, keep_bundled_voice));
        let live_halves = Arc::<crate::live_half::LiveHalves>::default();
        let cut_off = Arc::<crate::cut_off::CutOff>::default();
        let (halves, cut) = (Arc::clone(&live_halves), Arc::clone(&cut_off));
        let _ = voice_runtime.wants_quiet.set(Box::new(move || { cut.was_meant(); halves.stop() }));
        let state = Self {
            instance_id,
            started_at: Instant::now(),
            config,
            actual_http_port: RwLock::new(initial_port),
            engines,
            grants: Arc::default(),
            inner: Arc::new(RwLock::new(InnerState {
                listeners: BTreeMap::new(),
                spawned_peers: init_spawned_peers,
                actor_roles: BTreeMap::new(),
                kicked_actors: init_kicked_actors,
                active_presents: Vec::new(),
                placed_items: Kept::default(),
                shown_folders: Kept::default(),
                decisions: BTreeMap::new(),
                desk_events: VecDeque::with_capacity(DESK_EVENTS_MAX),
                next_desk_seq: 1,
                fallback_mailbox: FallbackMailboxStore::default(),
                known_chats: HashSet::new(),
                compiled_policy_id: None,
                layers: crate::screen_layer::default_layers_vec().into(),
                active_layer_path: DEFAULT_ACTIVE_LAYER.to_string(),
                links: Kept::default(),
                comments_by_item: Kept::default(),
                clutter_budget,
                speech_focus: json!({
                    "utterance": "",
                    "keywords": [],
                    "actor": "actor:person",
                    "updated_at_ms": 0,
                }),
                lead_mode: json!({
                    "enabled": false,
                    "leader_actor_id": Value::Null,
                    "active_focus_target": Value::Null,
                }),
                picked: counted_on("picked"),
                pinned: counted_on("pinned"),
                chosen_before: Vec::new(),
                clicked_at: None,
                actor_filter: None,
                profiles: init_profiles,
                active_profile_id: init_active_profile,
                voice_gate_enabled: init_voice_gate,
            })),
            room: Default::default(),
            names: Default::default(),
            voice_woken: Default::default(),
            tts_echo: Arc::clone(&tts_echo),
            voice_runtime,
            ensuring_local_voice_partner: Mutex::new(()),
            memory_store,
            moments: crate::moments::Moments::open(&resolved_data_dir),
            identities,
            chats: crate::chats::Chats::new(),
            title_resolver,
            computer_rpc: Arc::new(crate::computer_rpc::ComputerRpcHub::new()),
            user_settings: Default::default(),
            compiled_leases: Default::default(),
            visual_sources: Arc::new(crate::visual_sources::VisualSourceRegistry::new()),
            live_halves,
            surfaces_party,
            sound_gestures,
            device_sync,
            private_replies: crate::voice::private_replies::PrivateReplies::open(resolved_data_dir.join("private-replies.json")),
            peer_streams: Arc::new(Mutex::new(BTreeMap::new())),
            rules_io_lock: Mutex::new(()),
            lists: Mutex::default(),
            tours: Mutex::default(),
            web_ais: Default::default(),
            ws_subscribers,
            screen_items: RwLock::new(crate::screen_items_ops::ItemsMarksStore::default()),
            screen_drafts: RwLock::new(crate::screen_drafts::DraftsPatchesStore::default()),
            capabilities: Mutex::default(),
            screen_safety: RwLock::new(crate::screen_safety_a11y::SafetyA11yStore::default()),
            screen_audio: RwLock::new(crate::screen_audio_share::AudioShareStore::default()),
            newest_list: Mutex::default(),
            discovered_actors_cache: Mutex::new((None, Vec::new())),
            discovered_anew: AtomicU64::new(0),
            discovering: Mutex::default(),
            voice_line_actor: Mutex::new(None),
            explained_speech_silence: Mutex::default(),
            is_told_that_nobody_checks: AtomicBool::new(false),
            call_turn_number: AtomicU64::new(0),
            active_user_turn: Mutex::new(TurnGrants::default()),
            cut_off,
            actor_turn_numbers: Mutex::new(HashMap::new()),
            actor_last_turn_numbers: Mutex::new(HashMap::new()),
            spoken_turns: Mutex::new(HashMap::new()),
            active_heard_turn: Mutex::new(HashMap::new()),
            mailbox_queued_turn_numbers: Arc::new(Mutex::new(HashMap::new())),
            live_sessions: Mutex::new(HashMap::new()),
            active_mic_paused: AtomicBool::new(false),
            live_input_generation: AtomicU64::new(0),
        };
        let initial_rules = state.list_auto_approve_rules();
        if !initial_rules.is_empty() {
            state.recompile_auto_approve_policy(&initial_rules);
        }
        state
    }

    pub fn litert_coreai(&self) -> &Arc<crate::litert_coreai::LiteRtHandle> {
        &self.voice_runtime.this_mac
    }

    pub fn voice_runtime(&self) -> &Arc<crate::voice::VoiceRuntime> {
        &self.voice_runtime
    }

    #[cfg(test)]
    pub(crate) fn set_voice_runtime_for_test(&mut self, rt: Arc<crate::voice::VoiceRuntime>) {
        self.voice_runtime = rt;
    }

    pub fn memory_store(&self) -> &Arc<crate::memory_store::MemoryStore> {
        &self.memory_store
    }

    pub(crate) fn moments(&self) -> &crate::moments::Moments {
        &self.moments
    }

    pub fn tts_echo(&self) -> &Arc<crate::voice::own_voice_echo::TtsEchoTracker> {
        &self.tts_echo
    }

    /// Current monotonic call turn number used for barge-in mid-tool-call fencing.
    pub fn current_turn_number(&self) -> u64 {
        self.call_turn_number.load(Ordering::Acquire)
    }

    /// Open a real user turn grant for the actors woken by the person's turn.
    /// Advances `call_turn_number` and binds server-held authorization to those actors only.
    pub fn open_user_turn(
        &self,
        woken_actors: &[String],
        allow_foreign_leave: bool,
        allow_call_end: bool,
    ) -> u64 {
        self.open_user_turn_for_session(None, woken_actors, allow_foreign_leave, allow_call_end)
    }

    /// Canonical lowercase key unifying names, peer IDs, chat keys, and aliases for turn-turn number
    /// tracking so `"Lisa"`, `"peer:..."`, and `"t3:..."` share a single FIFO queue.
    pub(crate) fn canonical_turn_key(&self, actor_id: &str) -> String {
        let trimmed = actor_id.trim();
        if trimmed.is_empty() {
            return String::new();
        }
        // A direct stream is an ID even when it has no peer: prefix. Resolve
        // display names only for targets that are not themselves stream keys.
        if trimmed.starts_with("peer:")
            || self.peer_streams.lock().unwrap_or_else(|e| e.into_inner()).contains_key(trimmed)
        {
            return self.exact_turn_key(trimmed);
        }
        let resolved = self.resolve_call_actor_id(trimmed);
        let lk = self.line_key(&resolved, &mut None);
        let base = if !lk.is_empty() { lk } else { resolved };
        base.trim().to_ascii_lowercase()
    }

    /// Grant owners and stream teardown always supply IDs. This lookup must
    /// stay identical after removing the slot, including for a repeated stop.
    fn exact_turn_key(&self, id: &str) -> String {
        let id = id.trim();
        if id.is_empty() {
            return String::new();
        }
        self.chats.key_of(id)
            .or_else(|| self.identities.resolve_alias(id))
            .unwrap_or_else(|| {
                if id.starts_with("peer:") { id.to_owned() } else { crate::chats::only_a_name(id) }
            })
            .to_ascii_lowercase()
    }

    /// Retire the exact keys recorded when the turn opened. A named target may
    /// now resolve elsewhere, and another actor may even display its ID.
    pub(crate) fn prune_inactive_turn_targets(
        &self,
        opened: &OpenedUserTurn,
        receipt: &Value,
    ) {
        let active: HashSet<_> = receipt["dispatched"].as_array().into_iter().flatten()
            .filter(|told| crate::said::begins_a_turn(told))
            .filter_map(|item| {
                item["canonical_key"].as_str().map(str::to_ascii_lowercase)
                    .or_else(|| item["actor_id"].as_str().map(|id| self.exact_turn_key(id)))
            })
            .collect();
        let mut grant = self.active_user_turn.lock().unwrap_or_else(|e| e.into_inner());
        // Keep the lock order used by grant publication and peer teardown.
        let mut queues = self.actor_turn_numbers.lock().unwrap_or_else(|e| e.into_inner());
        for key in opened.actor_keys.iter().filter(|key| !active.contains(*key)) {
            if let Some(queue) = queues.get_mut(key) {
                queue.retain(|&queued| queued != opened.turn_number);
            }
            grant.release(key, Some(opened.turn_number));
        }
    }

    pub fn has_configured_local_voice_llm(&self) -> bool {
        crate::voice::thinks_with::chosen_now(self.voice_runtime()).why_nobody().is_none()
    }

    fn is_xdive_partner(peer: &SpawnedPeer) -> bool {
        peer.backing_harness_id.as_deref() == Some("local-session-harness") && peer.name.eq_ignore_ascii_case("xdive")
    }

    pub(crate) fn is_own_voice_partner(&self, id: &str) -> bool {
        self.inner.read().unwrap_or_else(|e| e.into_inner()).spawned_peers.get(id).is_some_and(Self::is_xdive_partner)
    }

    /// Keep one chat for the words xDive answers itself.
    pub fn ensure_local_voice_partner(&self) -> Option<String> {
        let _ensuring = self.ensuring_local_voice_partner.lock().unwrap_or_else(|e| e.into_inner());
        {
            let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
            if let Some(existing) = guard.spawned_peers.values().find(|p| Self::is_xdive_partner(p)) {
                return Some(existing.id.clone());
            }
        }
        let mut req = Map::new();
        req.insert("name".into(), json!("xdive"));
        req.insert("harness_kind".into(), json!("stream"));
        let engine = self.voice_runtime().local_call_engine()?;
        req.insert("adapter_id".into(), json!(engine));
        req.insert("voice_transport_id".into(), json!(engine));
        req.insert("backing_harness_id".into(), json!("local-session-harness"));
        req.insert("capabilities".into(), json!(["realtime_stream", "duplex_audio"]));
        let spawned = self.spawn_peer(&req).ok()?;
        spawned["peer"]["id"].as_str().map(String::from)
    }

    /// True ONLY when `bin` resolves to the service's own bundled/sibling `xdive-local-session`
    /// binary (never a custom adapter or arbitrary PATH binary with the same filename).
    pub fn is_trusted_local_session_binary(bin: &str, search_path: Option<&str>) -> bool {
        let Some(resolved) = Self::resolve_binary_path(bin, search_path) else {
            return false;
        };
        let fname = resolved.file_name().and_then(|n| n.to_str()).unwrap_or("");
        if fname != "xdive-local-session" && !fname.starts_with("xdive-local-session-") {
            return false;
        }
        let real = |path: &Path| std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
        let own: Vec<PathBuf> = crate::wake::own_program_dirs().iter().map(|dir| real(dir)).collect();
        let is_own = |program: &Path| program.parent().is_some_and(|dir| own.iter().any(|one| *one == real(dir)));
        is_own(&real(&resolved)) || is_own(&resolved)
    }

    /// Strict gate for injecting scoped `thinks_with` LLM env vars (`XDIVE_LOCAL_LLM_API_KEY`, etc.):
    /// NEVER triggers for custom `own` adapters or arbitrary binaries named `xdive-local-session`.
    pub fn should_inject_local_session_env(
        own: Option<&Value>,
        harness: Option<&str>,
        route: Option<&Value>,
        argv: &[String],
        search_path: Option<&str>,
    ) -> bool {
        if own.is_some() {
            return false;
        }
        let is_local_harness = harness == Some("local-session-harness")
            || route
                .and_then(|r| r.get("harness_id").and_then(Value::as_str))
                == Some("local-session-harness");
        if !is_local_harness {
            return false;
        }
        argv.first()
            .is_some_and(|bin| Self::is_trusted_local_session_binary(bin, search_path))
    }

    /// What xDive's own session gets with the words. The picture belongs to the talk they were said in, as long as nothing newer was said.
    fn asks_its_own_session(&self, choice: Option<&crate::voice::thinks_with::Choice>, words: &str, turn_number: u64) -> String {
        let session = self.active_user_turn.lock().unwrap_or_else(|e| e.into_inner()).call.as_ref().filter(|turn| turn.turn_number == turn_number).and_then(|turn| turn.session_id.clone());
        let paused = session.as_ref().and_then(|id| Some(Arc::clone(&self.live_sessions.lock().unwrap_or_else(|e| e.into_inner()).get(id)?.mic_paused)));
        let current = || !self.is_turn_number_stale(Some(turn_number));
        let screen = session.as_deref().zip(paused.as_ref()).map(|(session, paused)| crate::voice::thinks_with::Screen { hub: self.computer_rpc(), session, paused, current: &current });
        let how = format!("{}{}", crate::voice::thinks_with::HOW_IT_TALKS, self.app_notes_block());
        crate::voice::thinks_with::asks_its_own_session(choice, &how, words, screen)
    }

    /// Only the bundled session program gets these credentials.
    fn local_session_child_env_for(
        choice: Option<&crate::voice::thinks_with::Choice>,
        local_url: &str,
        data_dir: &Path,
    ) -> Vec<(String, String)> {
        let mut envs = vec![("XDIVE_LOCAL_SESSION_ASKS".into(), "json".into())];
        if std::env::var_os("XDIVE_LOCAL_SESSIONS_DIR").is_none_or(|dir| dir.is_empty()) {
            envs.push(("XDIVE_LOCAL_SESSIONS_DIR".into(), data_dir.join("local-sessions").to_string_lossy().into_owned()));
        }
        if let Some(choice) = choice {
            let resolved = choice.resolve_active_endpoint(local_url);
            let (url, model, api_key, headers) = resolved.map(|resolved| {
                let headers: Map<String, Value> = resolved.headers.into_iter().map(|(k, v)| (k, Value::String(v))).collect();
                (resolved.chat_url, resolved.model, resolved.api_key.unwrap_or_default(), Value::Object(headers).to_string())
            }).unwrap_or_default();
            envs.extend([
                ("XDIVE_LOCAL_LLM_URL".into(), url),
                ("XDIVE_LOCAL_LLM_MODEL".into(), model),
                ("XDIVE_LOCAL_LLM_API_KEY".into(), api_key),
                ("XDIVE_LOCAL_LLM_HEADERS_JSON".into(), headers),
            ]);
        } else if let Ok(key) = std::env::var("XDIVE_LOCAL_LLM_API_KEY") {
            envs.push(("XDIVE_LOCAL_LLM_API_KEY".into(), key));
        }
        envs
    }

    fn preparing_local_answer(&self, turn_number: u64, voice_requested: bool) {
        let wanted = || !self.litert_coreai().status().loaded
            && self.voice_runtime().speaks_replies()
            && !self.is_mic_paused()
            && !self.is_turn_number_stale(Some(turn_number));
        if wanted() {
            self.say_reply_if(crate::voice::thinks_with::line("preparing"), None, None, false, voice_requested, turn_number, &wanted);
        }
    }

    /// Replace `active_user_turn` ONLY if `turn_number` is strictly newer than any existing grant.
    fn install_active_user_turn_monotonic(
        guard: &mut Option<ActiveUserTurnGrant>,
        turn_number: u64,
        grant: Option<ActiveUserTurnGrant>,
    ) -> bool {
        if guard.as_ref().is_some_and(|cur| turn_number <= cur.turn_number) {
            return false;
        }
        *guard = grant;
        true
    }

    /// Open a real user turn grant optionally scoped to a specific live voice `session_id`
    /// so tearing down that session revokes its grant without disturbing other sessions.
    pub fn open_user_turn_for_session(
        &self,
        session_id: Option<&str>,
        woken_actors: &[String],
        allow_foreign_leave: bool,
        allow_call_end: bool,
    ) -> u64 {
        self.open_user_turn_for_dispatch(session_id, woken_actors, allow_foreign_leave, allow_call_end).turn_number
    }

    pub(crate) fn open_user_turn_for_dispatch(
        &self,
        session_id: Option<&str>,
        woken_actors: &[String],
        allow_foreign_leave: bool,
        allow_call_end: bool,
    ) -> OpenedUserTurn {
        // Resolve before locking. A display name must never authorize another actor.
        let actor_grants: HashSet<_> = woken_actors.iter().map(|id| self.canonical_turn_key(id))
            .filter(|key| !key.is_empty()).collect();
        // Use the same lock order as peer teardown: grant, then turn number queues.
        // Neither a grant reader nor a stop can observe a partially published turn.
        let mut guard = self.active_user_turn.lock().unwrap_or_else(|e| e.into_inner());
        let turn_number = self.call_turn_number.fetch_add(1, Ordering::AcqRel) + 1;
        self.cut_off.counts(turn_number);
        guard.opened = turn_number;
        // A name alone cannot prove the new request belongs to somebody else.
        if actor_grants.is_empty() || actor_grants.iter().any(|key| key.starts_with("name:")) {
            guard.actions.clear();
        }
        let actor_keys: Vec<_> = actor_grants.iter().cloned().collect();
        for canon in &actor_keys {
            self.record_actor_turn_number_resolved(canon, turn_number);
            guard.actions.insert(canon.clone(), (turn_number, session_id.map(String::from)));
        }
        let next_grant = (!actor_grants.is_empty()).then(|| ActiveUserTurnGrant {
            turn_number,
            session_id: session_id.map(String::from),
            actor_grants,
            allow_foreign_leave,
            allow_call_end,
            granted_at: Instant::now(),
        });
        Self::install_active_user_turn_monotonic(&mut guard.call, turn_number, next_grant);
        OpenedUserTurn { turn_number, actor_keys }
    }

    /// Revoke any active user-turn grant and advance `call_turn_number` so interrupted replies
    /// and subsequent unprompted mutations are fenced and rejected.
    pub fn revoke_user_turn(&self) -> u64 {
        self.takes_turn_away(true)
    }

    /// Serialize revocation with publication and command enqueue. A tentative
    /// sound suspends actions until a cough or a new addressed turn resolves it.
    fn takes_turn_away(&self, stop: bool) -> u64 {
        let mut guard = self.active_user_turn.lock().unwrap_or_else(|e| e.into_inner());
        let turn = guard.call.take();
        let number = self.call_turn_number.fetch_add(1, Ordering::AcqRel) + 1;
        if let (Some(turn), Ok(mut last)) = (&turn, self.actor_last_turn_numbers.lock()) {
            for actor in &turn.actor_grants {
                let entry = last.entry(actor.clone()).or_default();
                *entry = number.max(*entry);
            }
        }
        if stop {
            guard.actions.clear();
            self.cut_off.counts(number);
        } else {
            self.cut_off.by(number, turn);
        }
        number
    }

    pub(crate) fn a_sound_cuts_off(&self) -> u64 {
        self.takes_turn_away(false)
    }

    /// Something was said. As long as this is there, nobody has written it down.
    pub(crate) fn a_clip_comes(&self) -> crate::cut_off::Clip {
        self.cut_off.a_clip_comes()
    }

    /// Words came with the sound, even if nobody has them yet. Whoever it cut off stays quiet.
    pub(crate) fn words_came(&self) {
        self.cut_off.was_meant();
    }

    /// It was only a cough, or somebody else: whoever it cut off goes on, unless they were told something since. If more was said, that decides.
    pub(crate) fn no_words_came(&self) {
        if self.cut_off.is_unsure() { return; }
        self.tts_echo.no_words_came();
        let Ok(mut now) = self.active_user_turn.lock() else { return };
        let Some((cut, Some(turn))) = self.cut_off.was_nothing() else { return };
        if let Ok(mut last) = self.actor_last_turn_numbers.lock() {
            for actor in &turn.actor_grants { if last.get(actor) == Some(&cut) { last.insert(actor.clone(), turn.turn_number); } }
        }
        now.call.get_or_insert(turn);
    }

    /// The newest turn that words opened or a stop ended.
    pub(crate) fn newest_words(&self) -> u64 {
        self.cut_off.newest()
    }

    /// Whoever has something to say hears the person out first: as long as they talk, until it's clear whether words came with what cut somebody
    /// off, and, when they have talked `since` then, until their words are there and newer than this `turn`.
    pub(crate) fn hears_them_out(&self, since: Instant, turn: u64) {
        let until = Instant::now() + crate::live_half::THEY_GO_ON;
        loop {
            self.tts_echo.wait_until_nobody_talks();
            if !self.cut_off.is_open() || Instant::now() >= until { break; }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        self.tts_echo.waits_for_their_words(since, || self.newest_words() > turn);
    }

    /// Whether a sound has cut somebody off, and nobody knows yet what it was.
    pub(crate) fn is_cut_off(&self) -> bool {
        self.cut_off.is_open()
    }

    /// Revoke the active user-turn grant ONLY if it still belongs to `expected_turn_number`
    /// (called when a dispatched turn finishes cleanly so grants never outlive completed turns).
    pub fn revoke_user_turn_if_turn_number(&self, expected_turn_number: u64) {
        if expected_turn_number == 0 {
            return;
        }
        if let Ok(mut guard) = self.active_user_turn.lock() {
            guard.actions.retain(|_, (n, _)| *n != expected_turn_number);
            guard.call.take_if(|g| g.turn_number == expected_turn_number);
        }
    }

    /// Pre-resolve `(canonical_turn_key, grant_match_candidates)` for `actor_id` WITHOUT holding
    /// `peer_streams` or turn_number mutexes so stream-locked atomic helpers never re-enter `list_actors`.
    pub fn resolve_turn_identity(&self, actor_id: &str) -> (String, Vec<String>) {
        let trimmed = actor_id.trim();
        if trimmed.is_empty() {
            return (String::new(), Vec::new());
        }
        let canon = self.exact_turn_key(trimmed);
        let mut candidates = vec![trimmed.to_string(), trimmed.to_ascii_lowercase()];
        if !candidates.contains(&canon) {
            candidates.push(canon.clone());
        }
        (canon, candidates)
    }

    fn release_actor_user_turn_grant_resolved(&self, canon: &str, expected_turn_number: u64) {
        self.active_user_turn.lock().unwrap_or_else(|e| e.into_inner()).release(canon, Some(expected_turn_number));
    }

    /// Release ONLY `actor_id` from the active user-turn grant when that actor finishes its turn.
    /// Sibling actors still working on the same multi-actor turn retain their authority until they
    /// finish (or until barge-in / `call_end` revokes the entire turn).
    pub fn release_actor_user_turn_grant(&self, actor_id: &str, expected_turn_number: u64) {
        if expected_turn_number == 0 {
            return;
        }
        let canon = self.exact_turn_key(actor_id);
        self.release_actor_user_turn_grant_resolved(&canon, expected_turn_number);
    }

    /// Lock-safe version of `complete_latest_actor_turn` using a pre-resolved `(canon, candidates)`
    /// pair so callers holding `peer_streams` can retire turn_numbers atomically without re-entering
    /// `list_actors` / `peer_streams`.
    pub fn complete_latest_actor_turn_resolved(&self, canon: &str, _candidates: &[String]) {
        if canon.is_empty() {
            return;
        }
        let popped = {
            let Ok(mut guard) = self.actor_turn_numbers.lock() else { return };
            guard.get_mut(canon).and_then(|q| q.pop_front())
        };
        if let Some(turn_number) = popped {
            self.release_actor_user_turn_grant_resolved(canon, turn_number);
        }
    }

    /// Retire the oldest active in-flight turn number and grant entry for `actor_id` (used when
    /// a realtime stream finishes via `TurnComplete` / `Interrupted` / `Timeout` / `Error`).
    pub fn complete_latest_actor_turn(&self, actor_id: &str) {
        let (canon, candidates) = self.resolve_turn_identity(actor_id);
        self.complete_latest_actor_turn_resolved(&canon, &candidates);
    }

    /// Keep the grant locked through the entire drain, matching turn publication.
    /// Identity must be resolved before taking the stream or grant locks.
    pub fn clear_actor_turn_numbers_resolved(&self, canon: &str, _candidates: &[String]) {
        if canon.is_empty() {
            return;
        }
        {
            let mut active = self.active_user_turn.lock().unwrap_or_else(|e| e.into_inner());
            self.actor_turn_numbers.lock().unwrap_or_else(|e| e.into_inner()).remove(canon);
            self.active_heard_turn.lock().unwrap_or_else(|e| e.into_inner()).remove(canon);
            active.release(canon, None);
        }
        self.clear_spoken_turn_resolved(canon, u64::MAX);
    }

    /// Drain ALL queued in-flight turn numbers for `actor_id` and release every corresponding grant
    /// (called when a realtime stream closes, disconnects, or is stopped via `live.stop` / teardown).
    pub fn clear_actor_turn_numbers(&self, actor_id: &str) {
        let (canon, candidates) = self.resolve_turn_identity(actor_id);
        self.clear_actor_turn_numbers_resolved(&canon, &candidates);
    }

    /// Retire the previous `"heard"` turn's turn_number & grant when an `xdive_listen` actor re-enters
    /// `listen` to wait for the next utterance, without prematurely popping an undelivered newer turn.
    pub fn retire_previous_heard_turn(&self, actor_id: &str) {
        let canon = self.canonical_turn_key(actor_id);
        if canon.is_empty() {
            return;
        }
        let prev_ep = self
            .active_heard_turn
            .lock()
            .ok()
            .and_then(|mut g| g.remove(&canon));
        if let Some(ep) = prev_ep {
            self.complete_actor_turn_number(actor_id, ep);
            self.release_actor_user_turn_grant(actor_id, ep);
            self.clear_spoken_turn_resolved(&canon, ep);
        }
    }

    /// Record the turn_number of the `"heard"` line just delivered to an `xdive_listen` actor and return it.
    /// Monotonically advances the active queue to `ep` without downgrading if a newer turn_number is already
    /// active at the front of the queue.
    pub fn begin_heard_turn(&self, actor_id: &str, heard_turn_number: u64) -> Option<u64> {
        let canon = self.canonical_turn_key(actor_id);
        if canon.is_empty() {
            return None;
        }
        let ep = if heard_turn_number > 0 {
            heard_turn_number
        } else {
            self.actor_turn_number(actor_id)?
        };
        if ep > 0 {
            if let Ok(mut guard) = self.actor_turn_numbers.lock() {
                let q = guard.entry(canon.clone()).or_default();
                if q.front().is_none_or(|&front| front < ep) {
                    q.retain(|&e| e >= ep);
                    if q.front().copied() != Some(ep) {
                        q.push_front(ep);
                    }
                }
            }
            if let Ok(mut g) = self.active_heard_turn.lock() {
                let entry = g.entry(canon).or_insert(0);
                if ep > *entry {
                    *entry = ep;
                }
            }
        }
        Some(ep)
    }

    /// Monotonically promote an actor's ACTIVE in-flight run to `turn_number` when a newer turn is steered
    /// directly into that same running session. Never downgrades if a newer steer already promoted the
    /// active run (`front >= turn_number`), and never resurrects a finished run (empty queue).
    pub fn promote_steered_actor_turn_number(&self, actor_id: &str, turn_number: u64) {
        if turn_number == 0 {
            return;
        }
        let canon = self.canonical_turn_key(actor_id);
        if canon.is_empty() {
            return;
        }
        if let Ok(mut guard) = self.actor_turn_numbers.lock() {
            let Some(q) = guard.get_mut(&canon) else {
                return;
            };
            let Some(front) = q.front().copied() else {
                return;
            };
            if front >= turn_number {
                return;
            }
            q.retain(|&e| e >= turn_number);
            if q.front().copied() != Some(turn_number) {
                q.push_front(turn_number);
            }
        }
    }

    /// Revoke the active user-turn grant ONLY if it was explicitly opened by `session_id`
    /// (called on session teardown). Never revokes unscoped (`None`) or other-session grants.
    pub fn revoke_user_turn_for_session(&self, session_id: &str) {
        self.words_came();
        if session_id.trim().is_empty() {
            return;
        }
        if let Ok(mut guard) = self.active_user_turn.lock() {
            guard.actions.retain(|_, (_, id)| id.as_deref() != Some(session_id));
            guard.call.take_if(|g| g.session_id.as_deref() == Some(session_id));
        }
    }

    /// Advance the call turn number on user barge-in or interruption (also revokes any prior user-turn grant).
    pub fn bump_turn_number(&self) -> u64 {
        self.revoke_user_turn()
    }

    fn record_actor_turn_number_resolved(&self, canon: &str, turn_number: u64) {
        if turn_number == 0 || canon.is_empty() {
            return;
        }
        let Ok(mut guard) = self.actor_turn_numbers.lock() else { return };
        let Ok(mut last) = self.actor_last_turn_numbers.lock() else { return };
        let prev_last = last.get(canon).copied().unwrap_or(0);
        if turn_number <= prev_last {
            // Strict monotonicity: a delayed dispatch of an older or already-recorded turn number
            // must NEVER overwrite `actor_last_turn_numbers` or append/re-register behind a newer one.
            return;
        }
        last.insert(canon.to_string(), turn_number);
        let q = guard.entry(canon.to_string()).or_default();
        if q.back().is_none_or(|&back| back < turn_number) {
            if q.len() >= 16 {
                q.pop_front();
            }
            q.push_back(turn_number);
        }
    }

    /// Push a per-dispatch originating turn number onto `actor_id`'s canonical in-flight FIFO queue so
    /// delayed Turn 1 replies remain fenced even after Turn 2 begins and omits `turn_number`.
    /// Enforces strict monotonicity on `actor_last_turn_numbers` and `actor_turn_numbers`.
    pub fn record_actor_turn_number(&self, actor_id: &str, turn_number: u64) {
        if turn_number == 0 {
            return;
        }
        let canon = self.canonical_turn_key(actor_id);
        let mut active = self.active_user_turn.lock().unwrap_or_else(|e| e.into_inner());
        if active.actions.get(&canon).is_some_and(|(n, _)| *n < turn_number) {
            active.actions.remove(&canon);
        }
        self.record_actor_turn_number_resolved(&canon, turn_number);
    }

    /// Mark an actor's dispatched turn for `turn_number` as finished, popping it from its canonical FIFO
    /// queue so subsequent replies from a newer turn use the newer turn's turn_number. Returns `true` if
    /// `turn_number` was present and removed.
    pub fn complete_actor_turn_number(&self, actor_id: &str, turn_number: u64) -> bool {
        if turn_number == 0 {
            return false;
        }
        let canon = self.canonical_turn_key(actor_id);
        if canon.is_empty() {
            return false;
        }
        let mut active = self.active_user_turn.lock().unwrap_or_else(|e| e.into_inner());
        let Ok(mut guard) = self.actor_turn_numbers.lock() else { return false };
        let Some(queue) = guard.get_mut(&canon) else { return false };
        let Some(pos) = queue.iter().position(|&e| e == turn_number) else { return false };
        queue.remove(pos);
        if active.actions.get(&canon).is_some_and(|(n, _)| *n == turn_number) {
            active.actions.remove(&canon);
        }
        true
    }

    /// Look up the oldest active in-flight turn number for `actor_id` (falling back to last recorded turn_number).
    /// Returning the oldest in-flight turn number guarantees a delayed Turn 1 reply cannot inherit Turn 2's turn number!
    pub fn actor_turn_number(&self, actor_id: &str) -> Option<u64> {
        let canon = self.canonical_turn_key(actor_id);
        if canon.is_empty() {
            return None;
        }
        if let Ok(guard) = self.actor_turn_numbers.lock() {
            if let Some(ep) = guard.get(&canon).and_then(|q| q.front().copied()) {
                return Some(ep);
            }
        }
        let last = self.actor_last_turn_numbers.lock().ok()?;
        last.get(&canon).copied()
    }

    /// Monotonic-max upsert for coalesced mailbox turn numbers: always retains `max(prev, turn_number)`
    /// in the slot and returns `Some(min(prev, turn_number))` as superseded so an older concurrent arrival
    /// can never overwrite a newer coalesced turn number.
    fn upsert_coalesced_turn_number(
        map: &mut HashMap<String, (u64, bool)>,
        scoped: &str,
        turn_number: u64,
        voice_requested: bool,
    ) -> Option<u64> {
        if turn_number == 0 {
            return None;
        }
        match map.get_mut(scoped) {
            Some(slot) if slot.0 == turn_number => {
                slot.1 |= voice_requested;
                None
            }
            Some(slot) if slot.0 > turn_number => {
                slot.1 |= voice_requested;
                Some(turn_number)
            }
            Some(slot) => {
                let superseded = slot.0;
                *slot = (turn_number, slot.1 || voice_requested);
                Some(superseded)
            }
            None => {
                map.insert(scoped.to_string(), (turn_number, voice_requested));
                None
            }
        }
    }

    /// Record the originating `turn_number` for a coalesced message queued in `scoped`'s mailbox.
    /// Keeps `max(prev, turn_number)` and prunes the superseded smaller turn_number from `actor_turn_numbers`
    /// immediately so neither a middle turn number nor an out-of-order older turn number can strand the FIFO.
    pub fn record_mailbox_queued_turn_number(
        &self,
        scoped: &str,
        actor_id: &str,
        key_bg: &str,
        turn_number: u64,
    ) {
        if turn_number == 0 {
            return;
        }
        let superseded = self
            .mailbox_queued_turn_numbers
            .lock()
            .ok()
            .and_then(|mut g| Self::upsert_coalesced_turn_number(&mut g, scoped, turn_number, false));
        if let Some(prev_ep) = superseded {
            self.complete_actor_turn_number(actor_id, prev_ep);
            if !key_bg.is_empty() && key_bg != actor_id {
                self.complete_actor_turn_number(key_bg, prev_ep);
            }
            self.release_actor_user_turn_grant(actor_id, prev_ep);
        }
    }

    /// Pop the queued originating `turn_number` when a worker dequeues the next mailbox item.
    pub fn take_mailbox_queued_turn_number(&self, scoped: &str) -> Option<u64> {
        self.mailbox_queued_turn_numbers
            .lock()
            .ok()
            .and_then(|mut g| g.remove(scoped).map(|(turn_number, _)| turn_number))
    }

    pub(crate) fn action_turn(&self, number: Option<u64>, child: Option<(&str, &str)>) -> ActionTurn {
        ActionTurn {
            number: number.unwrap_or_else(|| self.newest_words()),
            child: child.map(|(connection, actor)| (connection.to_owned(), self.exact_turn_key(actor))),
        }
    }

    /// Check at admission and again around the actual channel send. Never wait for
    /// the app while holding these locks. Order matches turn publication and Stop.
    pub(crate) fn with_action<T>(&self, action: &ActionTurn, send: impl FnOnce() -> T) -> Result<T, ServiceError> {
        let stale = || ServiceError::Forbidden(STALE_TURN.into());
        let active = self.active_user_turn.lock().map_err(|_| stale())?;
        let Some((connection, key)) = &action.child else {
            return if action.number == self.newest_words() { Ok(send()) } else { Err(stale()) };
        };
        let queues = self.actor_turn_numbers.lock().map_err(|_| stale())?;
        if active.opened != self.newest_words() || key.is_empty()
            || (key.starts_with("name:") && action.number != self.newest_words())
            || !active.actions.get(key).is_some_and(|(n, _)| *n == action.number)
            || !queues.get(key).is_some_and(|q| q.back() == Some(&action.number))
        {
            return Err(stale());
        }
        self.grants.while_connected(connection, action.number, send)
    }

    /// True when an explicit or recorded `turn_number` predates the latest user turn / barge-in.
    pub fn is_turn_number_stale(&self, requested_turn_number: Option<u64>) -> bool {
        let newest = self.newest_words();
        requested_turn_number.is_some_and(|e| e < newest)
    }

    /// Has this AI been told something newer since that turn, or to stop? What the person says to somebody else takes nothing away from
    /// what it brings them.
    pub(crate) fn has_newer_words(&self, actor_id: &str, turn_number: u64) -> bool {
        let who = self.canonical_turn_key(actor_id);
        self.has_newer_words_for_key(&who, turn_number)
    }

    fn has_newer_words_for_key(&self, who: &str, turn_number: u64) -> bool {
        self.actor_last_turn_numbers.lock().is_ok_and(|last| last.get(who).is_some_and(|newest| *newest > turn_number))
    }

    pub(crate) fn speech_part_is_stale(&self, part: &crate::device_sync::KeyedReplyPart) -> bool {
        part.turn_number.is_some_and(|turn_number| part.turn_actor.as_deref().map_or_else(
            || self.is_turn_number_stale(Some(turn_number)), |who| self.has_newer_words_for_key(who, turn_number)))
    }

    pub(crate) fn was_asked_out_loud(&self, actor: &str) -> bool {
        let who = self.canonical_turn_key(actor);
        self.spoken_turns.lock().unwrap_or_else(|e| e.into_inner()).contains_key(&who)
    }

    pub(crate) fn clear_spoken_turn(&self, actor: &str, turn_number: u64) {
        let who = self.canonical_turn_key(actor);
        self.clear_spoken_turn_resolved(&who, turn_number);
    }

    fn clear_spoken_turn_resolved(&self, who: &str, turn_number: u64) {
        if who.is_empty() { return; }
        let mut spoken = self.spoken_turns.lock().unwrap_or_else(|e| e.into_inner());
        if spoken.get(who).is_some_and(|recorded| *recorded <= turn_number) {
            spoken.remove(who);
        }
    }

    pub(crate) fn kept_speech_silence(&self, part: &crate::device_sync::KeyedReplyPart) -> Option<&'static str> {
        self.surfaces_party().speech_silence(part.voice_requested).map(|(_, reason)| reason)
            .or_else(|| self.is_actor_muted(part.mute_actor.as_deref().or(part.actor.as_deref())).then_some("This voice is muted"))
    }

    /// Register a live `/v1/session` control handle so service call ops stop capture directly.
    pub fn register_live_session(&self, handle: LiveSessionHandle) {
        if let Ok(mut guard) = self.live_sessions.lock() {
            guard.insert(handle.session_id.clone(), handle);
        }
    }

    /// Atomically move a registered live session handle when `session.create` assigns a new
    /// `session_id`, and update any active user-turn grant scoped to `old_id`.
    pub fn rekey_live_session(&self, old_id: &str, new_id: &str) {
        if old_id == new_id || new_id.trim().is_empty() {
            return;
        }
        if let Ok(mut guard) = self.live_sessions.lock() {
            if let Some(mut handle) = guard.remove(old_id) {
                handle.session_id = new_id.to_string();
                guard.insert(new_id.to_string(), handle);
            }
        }
        if let Ok(mut grant_guard) = self.active_user_turn.lock() {
            for (_, id) in grant_guard.actions.values_mut() {
                if id.as_deref() == Some(old_id) { *id = Some(new_id.to_owned()); }
            }
            if let Some(grant) = grant_guard.call.as_mut() {
                if grant.session_id.as_deref() == Some(old_id) {
                    grant.session_id = Some(new_id.to_string());
                }
            }
        }
    }

    /// Unregister a live `/v1/session` control handle on session teardown.
    pub fn unregister_live_session(&self, session_id: &str) {
        if let Ok(mut guard) = self.live_sessions.lock() {
            guard.remove(session_id);
        }
    }

    /// True when a live `/v1/session` handle is currently registered under `session_id`.
    pub fn has_live_session(&self, session_id: &str) -> bool {
        self.live_sessions
            .lock()
            .map(|g| g.contains_key(session_id))
            .unwrap_or(false)
    }

    /// Current call microphone paused state.
    pub fn is_mic_paused(&self) -> bool {
        self.active_mic_paused.load(Ordering::Acquire)
    }

    pub(crate) fn live_input_generation(&self) -> u64 {
        self.live_input_generation.load(Ordering::Acquire)
    }

    /// AI ops may mute. Only the user may reopen the microphone.
    pub fn set_mic_paused(&self, paused: bool) {
        let mut streams = self.peer_streams.lock().unwrap_or_else(|e| e.into_inner());
        if paused {
            self.compiled_leases.pause_omni_input(|| {
                self.live_input_generation.fetch_add(1, Ordering::AcqRel);
                self.active_mic_paused.store(true, Ordering::Release);
            });
            for slot in streams.values_mut() {
                slot.discard_mic();
            }
        } else {
            self.active_mic_paused.store(false, Ordering::Release);
        }
    }

    fn apply_live_sessions_mic_pause(&self, reason: &str, resume_phrases: &[String]) {
        let handles: Vec<(Arc<AtomicBool>, Arc<AtomicBool>, Arc<AtomicBool>, Arc<dyn Fn(&str, &[String]) + Send + Sync>)> = {
            let Ok(guard) = self.live_sessions.lock() else { return };
            guard
                .values()
                .map(|h| {
                    (
                        Arc::clone(&h.mic_paused),
                        Arc::clone(&h.barge_in_cancel),
                        Arc::clone(&h.tts_playing),
                        Arc::clone(&h.on_mic_pause),
                    )
                })
                .collect()
        };
        for (mic_paused, barge_in, tts_playing, on_pause) in handles {
            mic_paused.store(true, Ordering::Release);
            barge_in.store(true, Ordering::Release);
            tts_playing.store(false, Ordering::Release);
            on_pause(reason, resume_phrases);
        }
    }

    fn apply_live_sessions_call_end(&self, reason: &str, resume_phrases: &[String]) {
        let handles: Vec<(Arc<AtomicBool>, Arc<AtomicBool>, Arc<AtomicBool>, Arc<dyn Fn(&str, &[String]) + Send + Sync>)> = {
            let Ok(guard) = self.live_sessions.lock() else { return };
            guard
                .values()
                .map(|h| {
                    (
                        Arc::clone(&h.mic_paused),
                        Arc::clone(&h.barge_in_cancel),
                        Arc::clone(&h.tts_playing),
                        Arc::clone(&h.on_call_end),
                    )
                })
                .collect()
        };
        for (mic_paused, barge_in, tts_playing, on_end) in handles {
            mic_paused.store(true, Ordering::Release);
            barge_in.store(true, Ordering::Release);
            tts_playing.store(false, Ordering::Release);
            on_end(reason, resume_phrases);
        }
    }

    fn apply_live_sessions_interruption_mode(
        &self,
        policy: &crate::voice::turn_pipeline::AiInterruptionModePolicy,
    ) {
        let callbacks: Vec<Arc<dyn Fn(crate::voice::turn_pipeline::AiInterruptionModePolicy) + Send + Sync>> = {
            let Ok(guard) = self.live_sessions.lock() else { return };
            guard
                .values()
                .map(|h| Arc::clone(&h.on_interruption_mode))
                .collect()
        };
        for cb in callbacks {
            cb(policy.clone());
        }
    }

    fn apply_live_sessions_capture_mode(&self, mode: &str) -> Result<(), String> {
        let callbacks: Vec<Arc<dyn Fn(&str) -> Result<(), String> + Send + Sync>> = {
            let Ok(guard) = self.live_sessions.lock() else {
                return Err("live sessions lock poisoned".to_string());
            };
            guard
                .values()
                .map(|h| Arc::clone(&h.on_capture_mode))
                .collect()
        };
        for cb in callbacks {
            cb(mode)?;
        }
        Ok(())
    }

    pub fn has_user_turn_grant(
        &self,
        client: Option<&str>,
        requested_turn_number: Option<u64>,
        need_foreign_leave: bool,
        need_call_end: bool,
    ) -> bool {
        let Some(cid) = client.map(str::trim).filter(|s| !s.is_empty()) else {
            return false;
        };
        let cur = self.current_turn_number();
        if cur == 0 {
            return false;
        }
        let canon = self.exact_turn_key(cid);
        let Ok(mut guard) = self.active_user_turn.lock() else {
            return false;
        };
        let Some(grant) = guard.call.as_ref() else {
            return false;
        };
        // Expire abandoned grants after 60 seconds so a stale grant can never outlive its turn.
        if grant.granted_at.elapsed() > std::time::Duration::from_secs(60) {
            guard.call = None;
            return false;
        }
        if grant.turn_number != self.newest_words() || grant.turn_number == 0 {
            return false;
        }
        if let Some(e) = requested_turn_number {
            if e != grant.turn_number {
                return false;
            }
        }
        if need_foreign_leave && !grant.allow_foreign_leave {
            return false;
        }
        if need_call_end && !grant.allow_call_end {
            return false;
        }
        grant.actor_grants.contains(&canon)
    }

    /// Resolve the backing harness (Brain + Memory + Tools) for a voice peer.
    /// Zero T3 lock-in: honors explicit `peer.backing_harness_id` or `default_voice_harness`,
    /// otherwise defaults to `"local-session-harness"` (uses whichever local/BYO model is configured).
    /// Zero custom memory inside `xdive-service`: every voice peer delegates session memory &
    /// tool execution to a real harness in `agent-harnesses.json` / `wake.json`.
    pub fn resolve_backing_harness_for_voice_peer(&self, peer: &SpawnedPeer) -> String {
        if let Some(h) = peer.backing_harness_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            return h.to_string();
        }
        let cfg = crate::voice::fast_reply::read_coordinator_config_at(
            self.voice_runtime.coordinator_config_path(),
        );
        if let Some(h) = cfg.get("default_voice_harness").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()) {
            return h.to_string();
        }
        "local-session-harness".to_string()
    }

    pub fn computer_rpc(&self) -> &Arc<crate::computer_rpc::ComputerRpcHub> {
        &self.computer_rpc
    }

    pub fn visual_sources(&self) -> &Arc<crate::visual_sources::VisualSourceRegistry> {
        &self.visual_sources
    }

    pub(crate) fn live_halves(&self) -> &crate::live_half::LiveHalves {
        &self.live_halves
    }

    pub fn surfaces_party(&self) -> &Arc<crate::surfaces_party::SurfacesPartyStore> {
        &self.surfaces_party
    }

    pub fn sound_gestures(&self) -> &Arc<crate::sound_gestures::SoundGestureManager> {
        &self.sound_gestures
    }

    pub fn device_sync(&self) -> &Arc<crate::device_sync::DeviceSyncStore> {
        &self.device_sync
    }

    pub fn peer_streams(&self) -> &crate::voice::session_ws::PeerStreamsMap {
        &self.peer_streams
    }

    pub fn peer_stream_count(&self) -> usize {
        crate::voice::session_ws::peer_stream_count(&self.peer_streams)
    }

    pub fn peer_stream_ids(&self) -> Vec<String> {
        crate::voice::session_ws::peer_stream_ids(&self.peer_streams)
    }

    /// Resample PCM16 mono audio using `liblive_audio_dsp.dylib` with pure-Rust linear fallback.
    pub fn resample_pcm16(&self, samples: &[i16], src_rate: u32, dst_rate: u32) -> Vec<i16> {
        if samples.is_empty() || src_rate == 0 || dst_rate == 0 {
            return Vec::new();
        }
        if src_rate == dst_rate {
            return samples.to_vec();
        }
        if let Some(ref dsp) = self.engines.live_audio_dsp {
            return dsp.resample(samples, src_rate, dst_rate);
        }
        let out_len = ((samples.len() as u64) * (dst_rate as u64) / (src_rate as u64)) as usize;
        if out_len == 0 {
            return Vec::new();
        }
        let ratio = (samples.len() as f64) / (out_len as f64);
        (0..out_len)
            .map(|i| {
                let pos = (i as f64) * ratio;
                let idx = (pos as usize).min(samples.len() - 1);
                let next = (idx + 1).min(samples.len() - 1);
                let frac = pos - (idx as f64);
                let v = (samples[idx] as f64) * (1.0 - frac) + (samples[next] as f64) * frac;
                v.round().clamp(-32768.0, 32767.0) as i16
            })
            .collect()
    }

    /// Acoustic preconditioning using `liblive_audio_dsp.dylib` (DC removal + highpass + clamped RMS norm).
    #[allow(clippy::too_many_arguments)]
    pub fn precondition_audio_f32(
        &self,
        samples: &[f32],
        sample_rate: u32,
        highpass_hz: f32,
        target_dbfs: f32,
        min_active_rms: f32,
        min_gain: f32,
        max_gain: f32,
    ) -> Vec<f32> {
        if samples.is_empty() {
            return Vec::new();
        }
        if let Some(ref dsp) = self.engines.live_audio_dsp {
            return dsp.precondition(
                samples,
                sample_rate,
                highpass_hz,
                target_dbfs,
                min_active_rms,
                min_gain,
                max_gain,
            );
        }
        let mean: f32 = samples.iter().copied().sum::<f32>() / (samples.len() as f32);
        samples.iter().map(|&x| x - mean).collect()
    }

    /// Attribute a speaker embedding using `libspeaker_attribution.dylib` with pure-Rust cosine fallback.
    pub fn attribute_speaker(&self, req: &Value) -> Result<Value, String> {
        if let Some(ref sa) = self.engines.speaker_attribution {
            let mut out = sa.call(sa.attribute_json, req)?;
            if let Some(obj) = out.as_object_mut() {
                obj.entry("engine".to_string())
                    .or_insert_with(|| Value::String("libspeaker_attribution".to_string()));
            }
            return Ok(out);
        }
        // Use the identical scoring, ambiguity margin and room rules without a loaded library.
        let request = serde_json::from_value(req.clone()).map_err(|e| e.to_string())?;
        let mut result = serde_json::to_value(speaker_attribution::attribute(&request))
            .map_err(|e| e.to_string())?;
        result["engine"] = json!("rust_fallback");
        Ok(result)
    }

    /// Whether the owner's saved voice may learn from this sample: their voice for sure, and nobody else's.
    pub fn may_learn_voice(&self, req: &Value) -> bool {
        self.engines.speaker_attribution.as_ref()
            .and_then(|sa| sa.call(sa.learn_json, req).ok())
            .is_some_and(|r| r["allowed"] == true)
    }

    pub fn assign_seat_dylib(&self, req: &Value) -> Result<Value, String> {
        let Some(ref sa) = self.engines.seat_assigner else {
            return Err("libseat_assigner.dylib not loaded".to_string());
        };
        sa.assign(req)
    }

    pub fn filter_actor_processes_dylib(&self, req: &Value) -> Result<Value, String> {
        let Some(ref ad) = self.engines.actor_discovery else {
            return Err("libactor_discovery.dylib not loaded".to_string());
        };
        ad.filter_processes(req)
    }

    pub fn harnesses_catalog_payload(&self) -> Value {
        for root in discovery_roots() {
            let candidates = [
                root.join("tools/route-model-calls/read-data/agent-harnesses.json"),
                root.join("Contents/Resources/brain/tools/route-model-calls/read-data/agent-harnesses.json"),
            ];
            for p in candidates {
                if let Ok(raw) = fs::read_to_string(&p) {
                    if let Ok(mut parsed) = serde_json::from_str::<Value>(&raw) {
                        if let Some(obj) = parsed.as_object_mut() {
                            obj.insert("ok".to_string(), Value::Bool(true));
                        }
                        return parsed;
                    }
                }
            }
        }
        if let Ok(mut parsed) = serde_json::from_str::<Value>(include_str!(
            "../../../tools/route-model-calls/read-data/agent-harnesses.json"
        )) {
            if let Some(obj) = parsed.as_object_mut() {
                obj.insert("ok".to_string(), Value::Bool(true));
            }
            return parsed;
        }
        json!({ "ok": true, "harnesses": [] })
    }

    /// What was said for this AI, waiting up to `most` for it. `called` is what it calls itself, for one that xdive doesn't know.
    pub fn hear_line(&self, called: Option<&str>, client: Option<&str>, most: std::time::Duration, stop: impl Fn() -> bool) -> Option<crate::voice::HeardUtterance> {
        self.voice_runtime.hear(&self.chats().names_of_listener(called, client), most, stop)
    }

    /// Who made a change on the control socket: always a name (the AI's name, or "An app on this Mac" when unknown).
    /// The control socket is never the person's own app (the app uses HTTP with its owner token).
    pub fn voice_changer(&self, client: Option<&str>) -> String {
        let name = client
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .and_then(|c| {
                self.chats
                    .name_of(c)
                    .or_else(|| self.chats.key_of(c).and_then(|k| self.identities.get_identity(&k)).map(|w| w.call_name))
                    .or_else(|| self.who(c).map(|w| w.call_name))
            })
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        name.unwrap_or_else(|| crate::voice::UNKNOWN_CALLER.to_string())
    }

    /// With another engine every AI has another voice, so the list goes along.
    fn tell_voice_stack(&self, now: &Value) {
        self.asks_for_voices_again();
        self.broadcast_ws(&json!({ "type": "voice_stack:updated", "voice_stack": now }));
        self.broadcast_ws(&json!({ "type": "actors:updated", "actors": self.list_actors(None)["actors"] }));
    }

    pub fn configure_voice_stack(&self, patch: &Map<String, Value>, by: Option<&str>) -> Result<Value, String> {
        let updated = self.voice_runtime.configure_voice_stack(patch, by)?;
        self.tell_voice_stack(&updated);
        Ok(updated)
    }

    pub fn register_voice_engine(&self, payload: &Map<String, Value>, by: Option<&str>) -> Result<Value, String> {
        let updated = self.voice_runtime.register_custom_voice_engine(payload, by)?;
        self.tell_voice_stack(&updated);
        Ok(updated)
    }

    pub fn answer_voice_stack_change(
        &self,
        take_back: bool,
        mark: Option<&str>,
    ) -> Result<Value, crate::voice::AnswerChangeError> {
        let updated = self.voice_runtime.answer_external_change(take_back, mark)?;
        self.tell_voice_stack(&updated);
        Ok(updated)
    }

    pub fn set_actual_http_port(&self, port: u16) {
        if let Ok(mut guard) = self.actual_http_port.write() {
            *guard = port;
        }
    }

    pub fn http_port(&self) -> u16 {
        self.actual_http_port
            .read()
            .map(|g| *g)
            .unwrap_or(self.config.http_port)
    }

    pub fn http_url(&self) -> String {
        format!("http://{}:{}", self.config.http_host, self.http_port())
    }

    fn local_http_url(&self) -> String {
        let host = match self.config.http_host.as_str() {
            "0.0.0.0" => "127.0.0.1",
            "::" => "[::1]",
            "::1" => "[::1]",
            host => host,
        };
        format!("http://{host}:{}", self.http_port())
    }

    pub fn owner_token(&self) -> Option<&str> {
        self.config.owner_token.as_deref()
    }

    pub fn metrics_payload(&self) -> Value {
        let status = self.status_payload();
        json!({
            "ok": true,
            "service": SERVICE_NAME,
            "version": SERVICE_VERSION,
            "engine": "rust",
            "pid": std::process::id(),
            "uptime_ms": self.started_at.elapsed().as_millis() as u64,
            "http_url": self.http_url(),
            "socket_path": self.config.socket_path.display().to_string(),
            "native_engines": status["native_engines"],
            "actors_count": status["actors"],
            "decisions_count": self.list_decisions(None)["decisions"].as_array().map(|a| a.len()).unwrap_or(0),
            "placed_items_count": self.list_placed_items(&Map::new())["items"].as_array().map(|a| a.len()).unwrap_or(0),
            "auto_approve_rules_count": self.list_auto_approve_rules().len(),
        })
    }

    pub fn load_screen_layer_asset(&self, filename: &str) -> Option<(Vec<u8>, &'static str)> {
        let (safe_name, content_type) = match filename {
            "screen-layer-host.js" => ("screen-layer-host.js", "application/javascript; charset=utf-8"),
            "screen-layer-host.css" => ("screen-layer-host.css", "text/css; charset=utf-8"),
            "screen-layer-host.html" | "" => ("screen-layer-host.html", "text/html; charset=utf-8"),
            _ => return None,
        };
        let mut dirs: Vec<PathBuf> = Vec::new();
        if let Some(d) = &self.config.screen_layer_dir {
            dirs.push(d.clone());
        }
        let roots = discovery_roots();
        for root in roots {
            dirs.push(root.join("Contents/Resources/xdive_XdiveClient.bundle"));
            dirs.push(root.join("Contents/Resources/xdive_XdiveClient.bundle/Contents/Resources/ScreenLayer"));
            dirs.push(root.join("Contents/Resources/ScreenLayer"));
            dirs.push(root.join("Contents/Resources/brain/tools/screens/show/built"));
            dirs.push(root.join("tools/screens/show/built"));
            dirs.push(root.join("app/Sources/XdiveClient/Resources/ScreenLayer"));
        }
        for dir in dirs {
            let candidate = dir.join(safe_name);
            if candidate.is_file() {
                if let Ok(bytes) = fs::read(&candidate) {
                    return Some((bytes, content_type));
                }
            }
        }
        None
    }

    pub fn ws_url(&self) -> String {
        format!("ws://{}:{}/ws", self.config.http_host, self.http_port())
    }

    pub fn socket_path(&self) -> &Path {
        &self.config.socket_path
    }

    pub fn config(&self) -> &ServiceConfig {
        &self.config
    }

    pub fn uptime_ms(&self) -> u64 {
        self.started_at.elapsed().as_millis() as u64
    }

    pub fn monotonic_s(&self) -> f64 {
        self.started_at.elapsed().as_secs_f64()
    }

    fn scoped_chat(&self, chat: &str) -> String {
        format!("xd{}::{}", self.instance_id, chat)
    }

    fn unscope_snapshot(&self, mut snap: Value, logical_chat: &str) -> Value {
        if let Some(obj) = snap.as_object_mut() {
            obj.insert("chat".to_string(), Value::String(logical_chat.to_string()));
        }
        snap
    }

    pub fn verify_token(&self, presented: Option<&str>) -> Result<(), ServiceError> {
        let Some(expected) = self.config.token.as_deref() else {
            return Ok(());
        };
        match presented {
            Some(tok) if constant_time_eq(tok.as_bytes(), expected.as_bytes()) => Ok(()),
            _ => Err(ServiceError::Unauthorized("unauthorized".to_string())),
        }
    }

    // ---------------------------------------------------------------- status & health

    pub fn status_payload(&self) -> Value {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let present_connections: usize = guard.listeners.values().map(|l| l.present).sum();
        let actors_count = guard.listeners.len();
        let placed_count = guard.placed_items.len();
        let decisions_count = guard.decisions.len();
        drop(guard);

        json!({
            "ok": true,
            "service": SERVICE_NAME,
            "version": SERVICE_VERSION,
            "pid": std::process::id(),
            "uptime_ms": self.uptime_ms(),
            "sessions": self.voice_runtime.active_session_count(),
            "actors": actors_count,
            "present_connections": present_connections,
            "placed_items": placed_count,
            "decisions": decisions_count,
            "voice_gate_enabled": self.inner.read().map(|g| g.voice_gate_enabled).unwrap_or(true),
            "screen_layer_url": self.http_url(),
            "screen_layer_ws_url": self.ws_url(),
            "http_url": self.http_url(),
            "http_port": self.http_port(),
            "socket_path": self.config.socket_path.display().to_string(),
            "native_engines": self.engines.summary(),
            "voice_runtime": self.voice_runtime.readiness_summary(),
            "coreai_npu": self.litert_coreai().status_json(),
        })
    }

    /// The app checks this even when a writer has stopped answering.
    pub(crate) fn listener_count_within(&self, limit: std::time::Duration) -> Option<usize> {
        let start = Instant::now();
        loop {
            match self.inner.try_read() {
                Ok(state) => return Some(state.listeners.len()),
                Err(std::sync::TryLockError::Poisoned(_)) => return None,
                Err(std::sync::TryLockError::WouldBlock) => {}
            }
            let left = limit.saturating_sub(start.elapsed());
            if left.is_zero() { return None; }
            std::thread::sleep(left.min(std::time::Duration::from_millis(10)));
        }
    }

    pub fn health_payload(&self) -> Value {
        json!({
            "ok": true,
            "status": "healthy",
            "engine": "rust",
            "upstream_python": false,
            "service": SERVICE_NAME,
            "version": SERVICE_VERSION,
            "pid": std::process::id(),
            "uptime_ms": self.uptime_ms(),
            "socket_path": self.config.socket_path.display().to_string(),
            "http_port": self.http_port(),
            "native_engines": self.engines.summary(),
            "voice_runtime": self.voice_runtime.readiness_summary(),
            "coreai_npu": self.litert_coreai().status_json(),
        })
    }

    // ---------------------------------------------------------------- hearing / presence / actors

    fn listener_kick_keys(&self, l: &Listener) -> Vec<String> {
        let mut set: HashSet<String> = HashSet::new();
        let mut add = |raw: &str| {
            for k in crate::hub_ops::normalize_kick_key(raw) {
                set.insert(k);
            }
        };
        add(&l.client);
        add(l.base_client());
        if let Some(ref c) = l.chosen {
            add(c);
        }
        // The chat stays out, however it connects. A seat isn't a chat: somebody else sits there next.
        if let Some(chat) = self.chats.key_of(&l.client).filter(|key| !key.starts_with("seat:")) {
            add(&chat);
        }
        for field in ["thread_id", "session_id", "client", "id"] {
            if let Some(s) = l.where_map.get(field).and_then(|v| v.as_str()) {
                add(s);
            }
        }
        let mut out: Vec<String> = set.into_iter().collect();
        out.sort();
        out
    }

    fn row_kick_keys(row: &Value) -> Vec<String> {
        let mut set: HashSet<String> = HashSet::new();
        let mut add = |raw: &str| {
            for k in crate::hub_ops::normalize_kick_key(raw) {
                set.insert(k);
            }
        };
        for field in ["id", "client", "canonical_key", "name", "thread_id", "session_id"] {
            if let Some(s) = row.get(field).and_then(|v| v.as_str()) {
                add(s);
            }
        }
        if let Some(w) = row.get("where").and_then(|v| v.as_object()) {
            for field in ["thread_id", "session_id", "client", "id"] {
                if let Some(s) = w.get(field).and_then(|v| v.as_str()) {
                    add(s);
                }
            }
        }
        let mut out: Vec<String> = set.into_iter().collect();
        out.sort();
        out
    }

    fn kicked_actors_path(&self) -> PathBuf {
        self.data_dir_resolved()
            .join(crate::hub_ops::KICKED_ACTORS_FILENAME)
    }

    /// The chat a connection belongs to, when its program says which.
    pub fn session_of(&self, client: &str) -> Option<String> {
        self.inner.read().unwrap_or_else(|e| e.into_inner()).listeners.get(client)?.session_id().map(String::from)
    }

    pub fn is_kicked_request(&self, client: Option<&str>, req: &Map<String, Value>) -> bool {
        let keys = crate::hub_ops::kicked_req_keys(req, client);
        if keys.is_empty() {
            return false;
        }
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        crate::hub_ops::is_kicked_by_keys(&guard.kicked_actors, &keys)
    }

    pub fn is_actor_kicked(&self, actor_id: &str) -> bool {
        let keys = crate::hub_ops::normalize_kick_key(actor_id);
        if keys.is_empty() {
            return false;
        }
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        crate::hub_ops::is_kicked_by_keys(&guard.kicked_actors, &keys)
    }

    pub fn filter_kicked_targets(&self, targets: &[String]) -> (Vec<String>, Vec<String>) {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let mut allowed = Vec::new();
        let mut skipped = Vec::new();
        for t in targets {
            let keys = crate::hub_ops::normalize_kick_key(t);
            if !keys.is_empty() && crate::hub_ops::is_kicked_by_keys(&guard.kicked_actors, &keys) {
                skipped.push(t.clone());
            } else {
                allowed.push(t.clone());
            }
        }
        (allowed, skipped)
    }

    pub fn filter_kicked_sessions(&self, sessions: &[Value]) -> Vec<Value> {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        if guard.kicked_actors.is_empty() {
            return sessions.to_vec();
        }
        sessions
            .iter()
            .filter(|row| {
                let keys = Self::row_kick_keys(row);
                !crate::hub_ops::is_kicked_by_keys(&guard.kicked_actors, &keys)
            })
            .cloned()
            .collect()
    }

    pub fn list_kicked_actors(&self) -> Value {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        json!({
            "ok": true,
            "kicked": guard.kicked_actors.clone(),
            "count": guard.kicked_actors.len(),
        })
    }

    pub fn register_present_handle(
        &self,
        client: &str,
        req: &Map<String, Value>,
        #[cfg(unix)] stream: Option<std::os::unix::net::UnixStream>,
    ) -> (u64, Arc<AtomicBool>) {
        let id = NEXT_PRESENT_HANDLE_ID.fetch_add(1, Ordering::Relaxed);
        let kicked = Arc::new(AtomicBool::new(false));
        let keys_vec = crate::hub_ops::kicked_req_keys(req, Some(client));
        let mut keys: HashSet<String> = keys_vec.into_iter().collect();
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        // Include keys from matching listener (e.g., chosen/given/where thread_id)
        let base_norm = crate::hub_ops::normalize_kick_key(client);
        let base_set: HashSet<String> = base_norm.into_iter().collect();
        for l in guard.listeners.values() {
            let lkeys = self.listener_kick_keys(l);
            if lkeys.iter().any(|k| base_set.contains(k) || keys.contains(k)) {
                keys.extend(lkeys);
            }
        }
        if !guard.kicked_actors.is_empty()
            && guard
                .kicked_actors
                .iter()
                .any(|e| crate::hub_ops::kicked_entry_matches_keys(e, &keys))
        {
            kicked.store(true, Ordering::Release);
            #[cfg(unix)]
            if let Some(s) = stream {
                let _ = s.shutdown(std::net::Shutdown::Both);
            }
            return (id, kicked);
        }
        guard.active_presents.push(ActivePresentHandle {
            id,
            keys,
            kicked: Arc::clone(&kicked),
            #[cfg(unix)]
            stream,
        });
        (id, kicked)
    }

    pub fn unregister_present_handle(&self, handle_id: u64) {
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        guard.active_presents.retain(|h| h.id != handle_id);
    }

    pub fn touch_client(
        &self,
        client: &str,
        kind: Option<&str>,
        where_map: Option<&Map<String, Value>>,
    ) {
        let now_s = self.monotonic_s();
        let mut candidate_keys: Vec<String> = crate::hub_ops::normalize_kick_key(client);
        if let Some(w) = where_map {
            for field in ["thread_id", "session_id", "client", "id"] {
                if let Some(s) = w.get(field).and_then(|v| v.as_str()) {
                    candidate_keys.extend(crate::hub_ops::normalize_kick_key(s));
                }
            }
        }
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        if crate::hub_ops::is_kicked_by_keys(&guard.kicked_actors, &candidate_keys) {
            return;
        }
        let entry = guard
            .listeners
            .entry(client.to_string())
            .or_insert_with(|| Listener {
                client: client.to_string(),
                kind: kind.map(String::from),
                chosen: None,
                given: None,
                provider: kind.map(String::from),
                ephemeral: false,
                working_on: None,
                where_map: Map::new(),
                active_s: now_s,
                present: 0,
                waiting: 0,
            });
        entry.active_s = now_s;
        if let Some(k) = kind {
            if !k.trim().is_empty() {
                entry.kind = Some(k.trim().to_string());
                if entry.provider.is_none() {
                    entry.provider = Some(k.trim().to_string());
                }
            }
        }
        if let Some(w) = where_map {
            for (k, v) in w {
                if v.is_string() || v.is_number() || v.is_boolean() {
                    entry.where_map.insert(k.clone(), v.clone());
                }
            }
        }
        let said = entry.where_map.clone();
        drop(guard);
        self.chats.calls(client);
        if self.chats.key_of(client).is_some() {
            self.seat_chat(client, kind, Some(&said), None);
        }
    }

    /// Every connection goes by the lasting name of its chat.
    pub(crate) fn call_them_by_name(&self) {
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        for l in guard.listeners.values_mut() {
            l.given = self.chats.name_of(&l.client).or(l.given.take());
        }
    }

    pub fn register_present(
        &self,
        client: &str,
        req: &Map<String, Value>,
    ) -> Result<(), ServiceError> {
        let now_s = self.monotonic_s();
        let chosen_name = clean_name(req.get("name"))?;
        let candidate_keys = crate::hub_ops::kicked_req_keys(req, Some(client));
        let coming = self.chats.coming(client);
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        if crate::hub_ops::is_kicked_by_keys(&guard.kicked_actors, &candidate_keys) {
            return Err(ServiceError::Forbidden(
                crate::hub_ops::KICKED_REFUSAL_ERROR.to_string(),
            ));
        }
        let conn = guard
            .listeners
            .entry(client.to_string())
            .or_insert_with(|| Listener {
                client: client.to_string(),
                kind: None,
                chosen: None,
                given: None,
                provider: None,
                ephemeral: false,
                working_on: None,
                where_map: Map::new(),
                active_s: now_s,
                present: 0,
                waiting: 0,
            });

        if let Some(k) = req.get("kind").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
            conn.kind = Some(k.to_string());
            if conn.provider.is_none() {
                conn.provider = Some(k.to_string());
            }
        }
        if let Some(w) = req.get("where").and_then(|v| v.as_object()) {
            for (k, v) in w {
                if v.is_string() || v.is_number() || v.is_boolean() {
                    conn.where_map.insert(k.clone(), v.clone());
                }
            }
        }
        if let Some(tid) = req.get("thread_id").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
            conn.where_map
                .entry("thread_id".to_string())
                .or_insert_with(|| Value::String(tid.to_string()));
        }
        if let Some(ago) = req.get("ago_s").and_then(|v| v.as_f64()) {
            if ago.is_finite() && (0.0..=(30.0 * 86_400.0)).contains(&ago) {
                conn.active_s = now_s - ago;
            }
        }
        conn.present += 1;
        let came = conn.present == 1;
        let conn_active = conn.active_s;
        let conn_kind = conn.kind.clone();
        let conn_where = conn.where_map.clone();

        let target_id = if let Some(ref name) = chosen_name {
            let lid = listener_id(client, Some(name));
            let named = guard
                .listeners
                .entry(lid.clone())
                .or_insert_with(|| Listener {
                    client: lid.clone(),
                    kind: conn_kind.clone(),
                    chosen: Some(name.clone()),
                    given: None,
                    provider: conn_kind.clone(),
                    ephemeral: false,
                    working_on: None,
                    where_map: conn_where.clone(),
                    active_s: conn_active,
                    present: 0,
                    waiting: 0,
                });
            named.chosen = Some(name.clone());
            named.active_s = conn_active;
            for (k, v) in &conn_where {
                named.where_map.insert(k.clone(), v.clone());
            }
            lid
        } else {
            client.to_string()
        };

        if let Some(target) = guard.listeners.get_mut(&target_id) {
            if let Some(p) = req.get("provider").and_then(|v| v.as_str()) {
                let p = p.trim();
                if !p.is_empty() {
                    target.provider = Some(p.to_string());
                }
            }
            if let Some(eph) = req.get("ephemeral").and_then(|v| v.as_bool()) {
                target.ephemeral = eph;
            }
            if let Some(wo) = req.get("working_on").and_then(|v| v.as_str()) {
                let wo = wo.trim();
                if !wo.is_empty() {
                    target.working_on = Some(trim_bounded(wo, 160));
                }
            }
        }
        drop(guard);
        if came {
            self.look_soon();
        }
        self.chats.came(client);
        self.seat_chat(client, req.get("kind").and_then(Value::as_str), Some(&conn_where), chosen_name.as_deref());
        // One that called before xdive started again, or just now, doesn't have to call once more to be in the list.
        if req.get("called") == Some(&Value::Bool(true)) || coming.called() {
            let said = self.inner.read().unwrap_or_else(|e| e.into_inner()).listeners.get(client).map(|l| l.where_map.clone());
            self.seat_chat(client, None, said.as_ref(), None);
        }
        Ok(())
    }

    pub(crate) fn is_only_connection(&self, client: &str) -> bool {
        self.inner.read().unwrap_or_else(|e| e.into_inner()).listeners.get(client).is_some_and(|l| l.present == 1)
    }

    pub(crate) fn set_permissions(&self, id: &str, grants: std::collections::HashSet<crate::grants::Grant>) -> Result<(), ServiceError> {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        if crate::at_work::pid_of_client(id).is_none() || !guard.listeners.get(id).is_some_and(|l| l.present > 0) {
            return Err(ServiceError::Forbidden("Choose a connected participant.".into()));
        }
        self.grants.set(id, grants);
        Ok(())
    }

    pub fn release_present(&self, client: &str) {
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        let conn = guard.listeners.get_mut(client);
        // One that was removed has no row any more, and is gone too.
        let still_here = conn.map_or(0, |conn| {
            conn.present = conn.present.saturating_sub(1);
            conn.present
        });
        if still_here == 0 {
            self.grants.set(client, Default::default());
            self.chats.left(client);
            // Reading titles can take a moment, and nobody else should wait for that.
            drop(guard);
            self.moments().look(crate::chats::LEFT);
            self.look_soon();
        }
    }

    /// One without an open connection goes out of the list at once. For the others a row stays a while, because their program may
    /// just be starting again.
    pub(crate) fn leave_the_list(&self, client: &str) {
        self.inner.write().unwrap_or_else(|e| e.into_inner()).listeners.remove(client);
        self.release_present(client);
    }

    pub fn whoami(&self, client: &str) -> Value {
        self.touch_client(client, None, None);
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let prefix = format!("{client}#");
        let named = guard
            .listeners
            .values()
            .filter(|l| l.client.starts_with(&prefix))
            .max_by(|a, b| {
                a.active_s
                    .partial_cmp(&b.active_s)
                    .unwrap_or(std::cmp::Ordering::Equal)
            });
        let listener = named.or_else(|| guard.listeners.get(client));
        match listener {
            Some(l) => json!({
                "id": l.client,
                "name": l.effective_name(),
                "given": l.given,
                "kind": l.kind,
                "provider": l.provider,
                "present": l.present,
                "working_on": l.working_on,
            }),
            None => json!({
                "id": client,
                "name": Value::Null,
                "given": Value::Null,
                "kind": Value::Null,
            }),
        }
    }

    /// Who is there, for what looks again and again by itself: the newest list anybody got, while it is no older than `good_for`.
    /// So nobody is told less than they already know. Whoever asks gets `list_actors`.
    pub(crate) fn who_is_there_lately(&self, good_for: Duration) -> Arc<Value> {
        let newest = || self.newest_list.lock().unwrap_or_else(|e| e.into_inner()).clone();
        if let Some((_, list)) = newest().filter(|(began, _)| began.elapsed() <= good_for) {
            return list;
        }
        let list = self.list_actors(None);
        newest().map_or_else(|| Arc::new(list), |(_, list)| list)
    }

    pub fn list_actors(&self, req: Option<&Map<String, Value>>) -> Value {
        let began = Instant::now();
        self.web_ais.tidy(self);
        let now_s = self.monotonic_s();
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());

        let snapshots: Vec<Value> = guard
            .listeners
            .values()
            .map(|l| {
                let held = guard
                    .listeners
                    .get(l.base_client())
                    .map(|base| base.present > 0)
                    .unwrap_or(false);
                l.to_hearing_snapshot(held)
            })
            .collect();

        let mut can_hear: HashSet<String> = if snapshots.is_empty() {
            HashSet::new()
        } else if let Some(wake) = &self.engines.wake_hearing {
            match wake.hearing_op(&json!({
                "op": "active_listeners",
                "listeners": snapshots,
                "now_s": now_s,
                "ttl_s": self.config.listener_ttl_s,
            })) {
                Ok(resp) if resp.get("ok") == Some(&Value::Bool(true)) => resp
                    .get("alive_clients")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|v| v.as_str().map(String::from))
                            .collect()
                    })
                    .unwrap_or_default(),
                _ => self.pure_active_listener_ids(&guard.listeners, now_s),
            }
        } else {
            self.pure_active_listener_ids(&guard.listeners, now_s)
        };
        can_hear.extend(guard.listeners.keys().filter(|client| self.chats.is_here_between_turns(client)).cloned());

        let provider_filter = req
            .and_then(|r| r.get("provider"))
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_lowercase());
        let ephemeral_filter = req.and_then(|r| r.get("ephemeral")).and_then(|v| v.as_bool());
        let room_filter = req
            .and_then(|r| r.get("room_id"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);

        let mut actors = Vec::new();
        let mut seen_ids: HashSet<String> = HashSet::new();
        for (cid, l) in &guard.listeners {
            // An AI that is connected is here, even when nothing can wake it. One that talks for a chat in here is that chat.
            if l.present == 0 && !can_hear.contains(cid) || crate::within::is_one(cid) {
                continue;
            }
            if !guard.kicked_actors.is_empty()
                && crate::hub_ops::is_kicked_by_keys(&guard.kicked_actors, &self.listener_kick_keys(l))
            {
                continue;
            }
            let held = guard.listeners.get(l.base_client()).is_some_and(|base| base.present > 0);
            // Our own passing calls are nobody.
            let has_name = l.effective_name().is_some_and(|name| !name.trim().is_empty());
            if !has_name && l.provider.as_deref().or(l.kind.as_deref()).unwrap_or("mcp") == "mcp" && cid.starts_with("mcp_") {
                continue;
            }
            seen_ids.insert(cid.clone());
            let mut row = l.to_actor_row(held, now_s);
            row["can_hear"] = Value::Bool(can_hear.contains(cid));
            actors.push(row);
        }
        drop(guard);

        // Merge live Antigravity parent/subagent & local harness sessions via libactor_discovery.dylib
        let (kicked_snapshot, actor_roles_snapshot, spawned_snapshot) = {
            let g = self.inner.read().unwrap_or_else(|e| e.into_inner());
            (
                g.kicked_actors.clone(),
                g.actor_roles.clone(),
                g.spawned_peers.values().cloned().collect::<Vec<_>>(),
            )
        };
        for mut row in self.discover_local_actors_cached() {
            row["only_seen"] = Value::Bool(true);
            let id = row.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
            if id.is_empty() || seen_ids.contains(&id) {
                continue;
            }
            if !kicked_snapshot.is_empty() {
                let rkeys = Self::row_kick_keys(&row);
                if crate::hub_ops::is_kicked_by_keys(&kicked_snapshot, &rkeys) {
                    continue;
                }
            }
            seen_ids.insert(id);
            actors.push(row);
        }

        // Overlay open-DATA peer defaults, real session titles & ephemeral roles onto every row.
        for actor in &mut actors {
            if let Some(obj) = actor.as_object_mut() {
                let aid = obj
                    .get("id")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let sid_opt = obj
                    .get("session_id")
                    .and_then(|v| v.as_str())
                    .map(String::from);
                let where_map_opt: Option<std::collections::HashMap<String, String>> = obj
                    .get("where")
                    .and_then(|v| v.as_object())
                    .map(|m| {
                        m.iter()
                            .filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_string())))
                            .collect()
                    });
                if obj.get("session_title").and_then(|v| v.as_str()).map(|s| s.trim().is_empty()).unwrap_or(true) {
                    if let Some(rt) = self.title_resolver.lookup_title(
                        sid_opt.as_deref(),
                        Some(aid.as_str()),
                        where_map_opt.as_ref(),
                    ) {
                        obj.insert("session_title".to_string(), Value::String(rt.title));
                    } else {
                        obj.entry("session_title".to_string()).or_insert(Value::Null);
                    }
                }
                let default_ck = obj
                    .get("seat_key")
                    .cloned()
                    .unwrap_or_else(|| Value::String(aid.clone()));
                let default_lc = {
                    let st = obj.get("status").and_then(|v| v.as_str()).unwrap_or("idle");
                    if st.eq_ignore_ascii_case("working") || st.eq_ignore_ascii_case("connected") {
                        Value::String("active".to_string())
                    } else {
                        Value::String("idle_ready".to_string())
                    }
                };
                let default_hid = obj.get("provider").cloned().unwrap_or(Value::Null);
                obj.entry("canonical_key".to_string()).or_insert(default_ck);
                obj.entry("lifecycle".to_string()).or_insert(default_lc);
                obj.entry("idle_s".to_string())
                    .or_insert_with(|| Value::from(0.0));
                obj.entry("cwd".to_string()).or_insert(Value::Null);
                obj.entry("session_id".to_string()).or_insert(Value::Null);
                obj.entry("harness_id".to_string()).or_insert(default_hid);
                obj.entry("has_stream_slot".to_string())
                    .or_insert(Value::Bool(false));
                obj.entry("harness_kind".to_string())
                    .or_insert_with(|| Value::String("turn".to_string()));
                obj.entry("room_id".to_string())
                    .or_insert_with(|| Value::String("main".to_string()));
                obj.entry("model".to_string()).or_insert(Value::Null);
                obj.entry("adapter_id".to_string()).or_insert(Value::Null);
                obj.entry("modalities".to_string())
                    .or_insert_with(|| Value::Array(Vec::new()));
                obj.entry("operated_targets".to_string())
                    .or_insert_with(|| Value::Array(Vec::new()));
                obj.entry("budget_cap".to_string()).or_insert(Value::Null);
                obj.entry("capabilities".to_string())
                    .or_insert_with(|| Value::Array(Vec::new()));
                if let Some(role) = actor_roles_snapshot.get(&aid) {
                    obj.insert("ephemeral_role".to_string(), Value::String(role.clone()));
                } else {
                    obj.entry("ephemeral_role".to_string())
                        .or_insert(Value::Null);
                }
            }
        }

        // Append all spawned equal peers (zero hardcoded harness_kind/vendor filtering).
        let stream_ids: HashSet<String> = self.peer_stream_ids().into_iter().collect();
        let mut who = self.identities.who_are(spawned_snapshot.iter().map(|peer| &peer.id));
        for peer in spawned_snapshot {
            if seen_ids.contains(&peer.id) {
                continue;
            }
            seen_ids.insert(peer.id.clone());
            let has_stream_slot = stream_ids.contains(&peer.id);
            let mut row = peer.to_actor_row(has_stream_slot);
            if let Some(who) = who.remove(&peer.id) {
                crate::chats::is_who(&mut row, who);
            }
            actors.push(row);
        }

        let mut actors = self.one_row_for_each_chat(actors);
        self.keep_whom_they_count_on(&mut actors);
        let provider = |row: &Value| row["provider"].as_str().unwrap_or("mcp").to_string();
        actors.retain(|row| {
            provider_filter.as_ref().is_none_or(|wanted| provider(row).to_lowercase() == *wanted)
                && ephemeral_filter.is_none_or(|wanted| (row["ephemeral"] == true) == wanted)
                && room_filter.as_ref().is_none_or(|wanted| row["room_id"] == wanted.as_str())
        });
        self.identities.give_characters(&mut actors);
        self.give_voices(&mut actors);
        let list = json!({
            "ok": true,
            "count": actors.len(),
            "on_call_count": actors.iter().filter(|row| row["on_call"] == true).count(),
            "providers": actors.iter().map(provider).collect::<BTreeSet<_>>(),
            "actors": actors,
        });
        if req.is_none() {
            let mut newest = self.newest_list.lock().unwrap_or_else(|e| e.into_inner());
            if newest.as_ref().is_none_or(|(at, _)| *at < began) {
                *newest = Some((began, Arc::new(list.clone())));
            }
        }
        list
    }

    /// Whoever the person counts on is there: with the row their chat has now, and with their last one while they rest, when they can be woken.
    fn keep_whom_they_count_on(&self, actors: &mut Vec<Value>) {
        let known: Vec<CountedOn> = {
            let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
            guard.picked.iter().chain(guard.chosen_before.iter().flat_map(|(_, chosen)| chosen)).cloned().collect()
        };
        let who = self.identities.who_are(known.iter().map(|one| &one.key));
        let changed: Vec<(CountedOn, CountedOn)> =
            known.into_iter().filter_map(|one| Some((self.row_of(&one, who.get(&one.key), actors).map(|row| one.now(row))?, one))).filter(|(is, was)| is != was).collect();
        if !changed.is_empty() {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            let InnerState { picked, chosen_before, .. } = &mut *guard;
            let before = picked.clone();
            for chosen in chosen_before.iter_mut().map(|(_, chosen)| chosen).chain([&mut *picked]) {
                for one in chosen.iter_mut() {
                    if let Some((is, _)) = changed.iter().find(|(_, was)| was == one) {
                        *one = is.clone();
                    }
                }
                Self::each_once(chosen);
            }
            if *picked != before {
                self.save_picked(picked);
            }
            // The app shows whom they picked, and nobody pressed anything there.
            let news = (Self::keys_of(picked) != Self::keys_of(&before)).then(|| json!({ "type": "picked:changed", "picked": Self::keys_they_count_on(picked) }));
            drop(guard);
            changed.iter().filter(|(is, was)| is.key != was.key).for_each(|(is, was)| self.lists_follow(&was.key, &is.key));
            news.map(|news| self.broadcast_ws(&news));
        }
        self.keep_the_pinned(actors);
        let (counted_on, kicked) = {
            let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
            (guard.picked.iter().filter(|one| !one.in_a_group).chain(&guard.pinned).cloned().collect::<Vec<_>>(), guard.kicked_actors.clone())
        };
        let who = self.identities.who_are(counted_on.iter().map(|one| &one.key));
        let mut how = None;
        for one in counted_on {
            if actors.iter().any(|row| row["canonical_key"] == one.key.as_str()) {
                continue;
            }
            let Some(mut row) = one.row_without_one(who.get(&one.key).cloned(), || self.identities.names_of(&one.key)) else { continue };
            // Its app says that it works again a moment before its program is here.
            let is_woken = self.title_resolver().at_work(&one.key) == Some(true);
            let (rules, catalog) = how.get_or_insert_with(|| crate::wake::load_runtime_rules_and_catalog(None));
            (row["at_work"], row["rests"]) = (json!(is_woken), json!(!is_woken));
            if !crate::hub_ops::is_kicked_by_keys(&kicked, &Self::row_kick_keys(&row)) && self.can_be_woken(&row, rules, catalog) {
                actors.push(row);
            }
        }
    }

    /// The person's lists say who is pinned. Whoever takes the place of one that rests stands where that one stood.
    fn keep_the_pinned(&self, rows: &[Value]) {
        let Some(keys) = self.pinned_in_lists() else { return };
        let (before, picked) = {
            let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
            (guard.pinned.clone(), guard.picked.clone())
        };
        let who = self.identities.who_are(&keys);
        let mut pinned: Vec<CountedOn> = Vec::new();
        for key in keys {
            let was = before.iter().chain(&picked).find(|one| one.key == key).map(|one| CountedOn { in_a_group: false, ..one.clone() }).unwrap_or(CountedOn { key, row: Value::Null, in_a_group: false });
            let is = self.row_of(&was, who.get(&was.key), rows).map_or_else(|| was.clone(), CountedOn::of);
            if is.key != was.key {
                self.lists_follow(&was.key, &is.key);
            }
            pinned.push(is);
        }
        Self::each_once(&mut pinned);
        if pinned != before {
            self.identities.save_counted_on("pinned", &pinned);
            self.inner.write().unwrap_or_else(|e| e.into_inner()).pinned = pinned;
        }
    }

    /// The row that somebody they count on has now. While they rest it is that of the newest chat that took their name or was given it.
    /// A name that was only handed out says nothing about who it is, nor does that of a chat that began before theirs, or of a helper,
    /// which reads the same instructions as the chat that started it.
    fn row_of<'a>(&self, one: &CountedOn, who: Option<&crate::identities::PeerIdentity>, rows: &'a [Value]) -> Option<&'a Value> {
        if one.key == crate::hub_ops::NOBODY {
            return None;
        }
        let key = who.map_or(one.key.as_str(), |who| who.canonical_key.as_str());
        let by_key = || rows.iter().find(|row| row["canonical_key"] == key);
        let id = one.row["id"].as_str().unwrap_or(&one.key);
        let by_connection = || rows.iter().find(|row| row["id"] == id || row["connections"].as_array().is_some_and(|all| all.iter().any(|one| one == id)));
        // Who only had a seat gets a lasting key later, on the same connection, and somebody else sits there next.
        let same = if key.starts_with("seat:") { by_connection().or_else(by_key) } else { by_key().or_else(|| by_connection().filter(|_| one.row.is_null())) };
        same.or_else(|| {
            let who = who.filter(|who| !one.in_a_group && !who.call_name.is_empty())?;
            let has_the_name = |row: &&Value| row["only_seen"] != true && row["parent"].is_null() && row["name"].as_str().is_some_and(|name| name.eq_ignore_ascii_case(&who.call_name));
            let began = |row: &Value| self.identities.get_identity(row["canonical_key"].as_str()?).filter(|new| matches!(new.name_source.as_str(), "agent_claimed" | "user_renamed")).map(|new| new.created_at_ms);
            let later = rows.iter().filter(has_the_name).filter_map(|row| Some((began(row)?, row))).filter(|(at_ms, _)| *at_ms > who.created_at_ms);
            later.max_by_key(|(at_ms, _)| *at_ms).map(|(_, row)| row)
        })
    }

    fn keys_of(chosen: &[CountedOn]) -> Vec<&str> {
        chosen.iter().map(|one| one.key.as_str()).collect()
    }

    /// Without those that are only in the open group.
    fn keys_they_count_on(chosen: &[CountedOn]) -> Vec<&str> {
        chosen.iter().filter(|one| !one.in_a_group).map(|one| one.key.as_str()).collect()
    }

    fn save_picked(&self, picked: &[CountedOn]) {
        self.identities.save_counted_on("picked", &picked.iter().filter(|one| !one.in_a_group).collect::<Vec<_>>());
    }

    fn each_once(chosen: &mut Vec<CountedOn>) {
        let mut once = HashSet::new();
        chosen.retain(|one| once.insert(one.key.clone()));
    }

    /// Who hears words that name nobody: the AIs that connected to xdive, and the ones it started. One that was only seen
    /// at work on this computer gets words when the person picks it, never otherwise.
    pub(crate) fn listening_actors(&self, req: Option<&Map<String, Value>>) -> Vec<Value> {
        let mut listed = self.list_actors(req);
        let Value::Array(mut rows) = listed["actors"].take() else { return Vec::new() };
        rows.retain(crate::chats::hears);
        rows
    }

    /// Resolve broadcast target actor IDs for the active (or specified) room,
    /// prioritizing `on_call == true` peers and falling back to all connected peers.
    pub(crate) fn collect_broadcast_actor_targets(&self, room_id: Option<&str>) -> Vec<String> {
        let active_room = room_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| self.surfaces_party().active_room_id());
        let mut room_req = Map::new();
        room_req.insert("room_id".to_string(), Value::String(active_room));
        let mut rows = self.listening_actors(Some(&room_req));
        if rows.is_empty() {
            rows = self.listening_actors(None);
        }

        let ids = |rows: &[Value]| rows.iter().filter_map(|row| Some(row["id"].as_str()?.to_string())).collect::<Vec<_>>();
        let on_call: Vec<Value> = rows.iter().filter(|row| row["on_call"] == true).cloned().collect();
        ids(if on_call.is_empty() { &rows } else { &on_call })
    }

    // ------------------------------------------------------------------ Open-DATA Equal Peers & Multi-Room

    fn load_data_file_from_roots(&self, rel_candidates: &[&str]) -> Option<Value> {
        for root in self.discovery_roots_list() {
            for rel in rel_candidates {
                let candidate = root.join(rel);
                if candidate.is_file() {
                    if let Ok(raw) = fs::read_to_string(&candidate) {
                        if let Ok(val) = serde_json::from_str::<Value>(&raw) {
                            return Some(val);
                        }
                    }
                }
            }
        }
        None
    }

    /// A harness the person added themselves. A catalog pack can only list harnesses, never run a command here.
    fn own_adapter(&self, id: &str) -> Option<Value> {
        ["custom-peer-adapters.json", "peer-adapters.json"].iter().find_map(|file| {
            let raw = fs::read_to_string(self.data_dir_resolved().join(file)).ok()?;
            let saved: Value = serde_json::from_str(&raw).ok()?;
            let own = saved["adapters"].as_array()?.iter().find(|a| a["id"].as_str().or(a["adapter_id"].as_str()) == Some(id));
            own.cloned()
        })
    }

    fn custom_peer_adapter_paths(&self) -> Vec<PathBuf> {
        let mut paths = vec![
            self.data_dir_resolved().join("peer-adapters.json"),
            self.data_dir_resolved().join("custom-peer-adapters.json"),
        ];
        let mut pack_dirs = vec![
            self.data_dir_resolved().join("catalog-packs"),
            self.data_dir_resolved().join("harnesses.d"),
        ];
        if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
            for rel in [".xdive/peer-adapters.json", ".xdive/custom-peer-adapters.json"] {
                let hp = home.join(rel);
                if !paths.contains(&hp) {
                    paths.push(hp);
                }
            }
            for rel in [".xdive/catalog-packs", ".xdive/harnesses.d"] {
                let hd = home.join(rel);
                if !pack_dirs.contains(&hd) {
                    pack_dirs.push(hd);
                }
            }
        }
        for dir in pack_dirs {
            if let Ok(rd) = fs::read_dir(&dir) {
                let mut files: Vec<PathBuf> = rd
                    .flatten()
                    .map(|e| e.path())
                    .filter(|p| {
                        p.is_file()
                            && p.extension()
                                .and_then(|e| e.to_str())
                                .map(|s| s.eq_ignore_ascii_case("json"))
                                .unwrap_or(false)
                    })
                    .collect();
                files.sort();
                for f in files {
                    if !paths.contains(&f) {
                        paths.push(f);
                    }
                }
            }
        }
        paths
    }

    pub fn identities(&self) -> &Arc<crate::identities::IdentityStore> {
        &self.identities
    }

    pub(crate) fn chats(&self) -> &crate::chats::Chats {
        &self.chats
    }

    pub(crate) fn web_ais(&self) -> &crate::mcp_web::WebAis {
        &self.web_ais
    }

    pub fn title_resolver(&self) -> &Arc<crate::title_resolver::TitleResolver> {
        &self.title_resolver
    }

    pub fn modality_routing_policy(&self) -> Value {
        self.load_data_file_from_roots(&[
            "tools/talk-to-my-ais-by-voice/read-data/modality-routing-policy.json",
            "Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/modality-routing-policy.json",
            "talk-to-my-ais-by-voice/read-data/modality-routing-policy.json",
        ])
        .or_else(|| {
            serde_json::from_str::<Value>(include_str!(
                "../../../tools/talk-to-my-ais-by-voice/read-data/modality-routing-policy.json"
            ))
            .ok()
        })
        .unwrap_or_else(|| json!({}))
    }

    /// Evaluate open-DATA live-stream capability predicates against a target peer ID.
    /// Zero hardcoded vendor/harness checks: uses `modality-routing-policy.json` predicates.
    pub fn peer_supports_live_stream(&self, target_id: &str) -> bool {
        let trimmed = target_id.trim();
        if trimmed.is_empty() {
            return false;
        }
        let policy = self.modality_routing_policy();
        let preds = policy.get("live_stream_capability_predicates");
        let caps_any: Vec<String> = preds
            .and_then(|p| extract_string_list(p.get("capabilities_any")))
            .unwrap_or_else(|| {
                vec![
                    "realtime_stream".into(),
                    "duplex_audio".into(),
                    "live_audio_stream".into(),
                    "telemetry_stream".into(),
                    "full_duplex".into(),
                ]
            });
        let mods_any: Vec<String> = preds
            .and_then(|p| extract_string_list(p.get("modalities_any")))
            .unwrap_or_else(|| {
                vec![
                    "duplex_audio".into(),
                    "realtime_voice".into(),
                    "live_stream".into(),
                ]
            });
        let kinds_any: Vec<String> = preds
            .and_then(|p| extract_string_list(p.get("harness_kinds_any")))
            .unwrap_or_else(|| vec!["stream".into(), "realtime".into(), "duplex".into()]);

        let matches_actor = |a: &Value| -> bool {
            if a.get("has_stream_slot").and_then(|v| v.as_bool()) == Some(true) {
                return true;
            }
            if a.get("voice_transport_id").and_then(|v| v.as_str()).is_some_and(|s| !s.trim().is_empty()) {
                return true;
            }
            if let Some(hk) = a.get("harness_kind").and_then(|v| v.as_str()) {
                if kinds_any.iter().any(|k| k.eq_ignore_ascii_case(hk)) {
                    return true;
                }
            }
            if let Some(caps) = a.get("capabilities").and_then(|v| v.as_array()) {
                for c in caps.iter().filter_map(|v| v.as_str()) {
                    if caps_any.iter().any(|want| want.eq_ignore_ascii_case(c)) {
                        return true;
                    }
                }
            }
            if let Some(mods) = a.get("modalities").and_then(|v| v.as_array()) {
                for m in mods.iter().filter_map(|v| v.as_str()) {
                    if mods_any.iter().any(|want| want.eq_ignore_ascii_case(m)) {
                        return true;
                    }
                }
            }
            false
        };

        // Fast check against live peer_streams & spawned_peers first
        if self.peer_stream_ids().iter().any(|s| s == trimmed) {
            return true;
        }
        let spawned_opt = {
            let g = self.inner.read().unwrap_or_else(|e| e.into_inner());
            g.spawned_peers
                .values()
                .find(|p| p.id == trimmed || p.name.eq_ignore_ascii_case(trimmed))
                .cloned()
        };
        if let Some(sp) = spawned_opt {
            return matches_actor(&sp.to_actor_row(false));
        }
        let actors = self.list_actors(None);
        if let Some(arr) = actors.get("actors").and_then(|v| v.as_array()) {
            if let Some(found) = crate::chats::who_is(arr, trimmed) {
                return matches_actor(found);
            }
        }
        false
    }

    /// The row of a way to listen: `capture_modes` in `modality-routing-policy.json`.
    pub fn capture_mode(&self, mode: &str) -> Value {
        self.modality_routing_policy()["capture_modes"][mode].clone()
    }

    /// How somebody who talks hands free is heard right now: the first of `hands_free_modes` that fits everybody they talk to.
    pub fn hands_free_mode(&self) -> String {
        let policy = self.modality_routing_policy();
        let chosen = self.targeted_actor_ids_snapshot();
        let them = if chosen.is_empty() { self.collect_broadcast_actor_targets(None) } else { chosen };
        let fits = |mode: &&str| {
            policy["capture_modes"][*mode]["route_only_to_live_stream_capable"] != true || them.iter().all(|who| self.peer_supports_live_stream(who))
        };
        policy["hands_free_modes"].as_array().into_iter().flatten().filter_map(Value::as_str).find(fits).unwrap_or("live_duplex").to_string()
    }

    fn build_setup_payload(entry: &Value, installed: bool) -> Value {
        let mut methods: Vec<Value> = entry
            .get("setup")
            .and_then(|s| s.get("methods"))
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        if methods.is_empty() {
            if let Some(env_var) = entry.get("api_key_env").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                methods.push(json!({
                    "kind": "api_key",
                    "env_var": env_var,
                    "provider": entry.get("provider").cloned().unwrap_or(Value::Null),
                }));
            }
            if let Some(bins) = entry.get("binaries").and_then(|v| v.as_array()) {
                if let Some(first_bin) = bins.first().and_then(|v| v.as_str()) {
                    methods.push(json!({
                        "kind": "local_cli",
                        "binary": first_bin,
                    }));
                }
            }
            if let Some(ep) = entry
                .get("default_endpoint")
                .or_else(|| entry.get("endpoint_url"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
            {
                methods.push(json!({
                    "kind": "local_endpoint",
                    "endpoint": ep,
                }));
            }
        }
        let ready_state = if installed {
            "ready"
        } else if methods.iter().any(|m| m.get("kind").and_then(|v| v.as_str()) == Some("api_key")) {
            "needs_key"
        } else if methods.iter().any(|m| m.get("kind").and_then(|v| v.as_str()) == Some("local_cli")) {
            "needs_install"
        } else {
            "needs_setup"
        };
        json!({
            "ready_state": ready_state,
            "methods": methods,
        })
    }

    pub fn rename_peer_identity(
        &self,
        peer_id: &str,
        body: &Map<String, Value>,
    ) -> Result<Value, ServiceError> {
        let trimmed = peer_id.trim();
        if trimmed.is_empty() {
            return Err(ServiceError::BadRequest("peer id is required".to_string()));
        }
        let new_name = body
            .get("name")
            .or_else(|| body.get("call_name"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let new_voice = body
            .get("voice")
            .or_else(|| body.get("voice_id"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let pinned = body.get("pinned").and_then(|v| v.as_bool());
        let provider = body
            .get("provider")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let lock_as_user = body
            .get("lock_as_user")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);

        // A voice holds for the engine it is chosen with, so it has to be one of that one's.
        let chosen = new_voice.map(|voice| {
            // The one they saw it with, also when another one was picked meanwhile.
            let seen_with = body.get("engine").and_then(Value::as_str).map(str::trim).filter(|engine| !engine.is_empty());
            let (now, speaker) = (self.voice_runtime().speaker(), self.voice_runtime().speaker_with(seen_with));
            let engine = speaker.engine().ok_or_else(|| ServiceError::BadRequest("Nobody can speak on this computer.".to_string()))?;
            if seen_with.is_some_and(|seen_with| seen_with != engine) {
                return Err(ServiceError::BadRequest("The voice you picked isn't there any more.".to_string()));
            }
            let find = |offered: &[Value]| if offered.is_empty() { Some(voice.to_string()) } else { crate::voice::speaks_with::named(voice, offered) };
            let id = find(&self.offered_by(&speaker, engine)).or_else(|| find(&self.ask_for_voices(&speaker, engine)));
            let id = id.ok_or_else(|| ServiceError::BadRequest(format!("{} has no voice called {voice}.", speaker.name().unwrap_or(engine))))?;
            Ok::<_, ServiceError>((engine.to_string(), id, now.engine() == Some(engine)))
        }).transpose()?;

        let chat = self.chats.key_of(trimmed);
        let key = chat.as_deref().unwrap_or(trimmed);
        let character = body.get("character").and_then(Value::as_str);
        if let Some(character) = character {
            self.identities.set_character(key, character, lock_as_user).map_err(ServiceError::BadRequest)?;
        }
        // A character alone names nobody, so nothing else about the AI is touched.
        let ident = if character.is_some() && [new_name, new_voice, provider].iter().all(Option::is_none) && pinned.is_none() {
            None
        } else {
            let ident = self
                .identities
                .rename_identity(key, new_name, pinned, provider, lock_as_user)
                .map_err(ServiceError::BadRequest)?;
            if let Some((engine, voice, speaks_now)) = &chosen {
                if self.identities.choose_voice(&ident.canonical_key, engine, voice, *speaks_now).map_err(ServiceError::Internal)? {
                    self.voice_substitution(&ident.canonical_key, false);
                }
            }
            self.chats.changed(&ident);
            self.call_them_by_name();
            let mut g = self.inner.write().unwrap_or_else(|e| e.into_inner());
            if let Some(sp) = g.spawned_peers.get_mut(trimmed) {
                sp.name = ident.call_name.clone();
                if let Ok(val) = serde_json::to_value(&*sp) {
                    let _ = self.identities.save_spawned_peer(&sp.id, &val);
                }
            }
            Some(ident)
        };
        self.invalidate_discovered_actors_cache();
        let actors_now = self.list_actors(None)["actors"].clone();
        self.broadcast_ws(&json!({
            "type": "actors:updated",
            "actors": actors_now,
        }));
        let canonical_key = ident.as_ref().map_or(key, |ident| &ident.canonical_key);
        let mut identity = json!(ident);
        if let Some(voice) = ident.as_ref().and_then(|_| self.voices_now(&[canonical_key.to_string()]).remove(canonical_key)) {
            identity["voice_id"] = json!(voice.id);
            identity["voice_locked"] = json!(voice.by_person);
        }
        Ok(json!({
            "ok": true,
            "identity": identity,
            "canonical_key": canonical_key,
            "character": self.identities.character_of(canonical_key),
        }))
    }

    pub fn list_peer_presets(&self) -> Value {
        let user_path = self.data_dir_resolved().join("peers.json");
        let mut peers: Vec<Value> = fs::read_to_string(&user_path)
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| v.get("peers").and_then(|a| a.as_array()).cloned())
            .unwrap_or_default();
        let mut seen: HashSet<String> = peers
            .iter()
            .filter_map(|p| p.get("id").and_then(|v| v.as_str()).map(String::from))
            .collect();
        if let Some(bundled) = self
            .load_data_file_from_roots(&[
                "tools/talk-to-my-ais-by-voice/read-data/peer-presets.json",
                "Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/peer-presets.json",
            ])
            .or_else(|| {
                serde_json::from_str::<Value>(include_str!(
                    "../../../tools/talk-to-my-ais-by-voice/read-data/peer-presets.json"
                ))
                .ok()
            })
        {
            if let Some(arr) = bundled.get("peers").and_then(|v| v.as_array()) {
                for p in arr {
                    if let Some(id) = p.get("id").and_then(|v| v.as_str()) {
                        if seen.insert(id.to_string()) {
                            peers.push(p.clone());
                        }
                    }
                }
            }
        }
        json!({ "ok": true, "schema_version": 1, "peers": peers })
    }

    pub fn upsert_peer_preset(&self, body: &Value) -> Result<Value, ServiceError> {
        if let Some(bad) = contains_forbidden_secret_key(body) {
            return Err(ServiceError::BadRequest(format!(
                "peer preset contains forbidden secret/unsafe key '{bad}'"
            )));
        }
        let Some(obj) = body.as_object() else {
            return Err(ServiceError::BadRequest("peer preset must be a JSON object".into()));
        };
        let id = obj
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("peer preset requires id".into()))?;
        let user_path = self.data_dir_resolved().join("peers.json");
        let mut peers: Vec<Value> = fs::read_to_string(&user_path)
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| v.get("peers").and_then(|a| a.as_array()).cloned())
            .unwrap_or_default();
        if let Some(slot) = peers.iter_mut().find(|p| p.get("id").and_then(|v| v.as_str()) == Some(id)) {
            *slot = body.clone();
        } else {
            peers.push(body.clone());
        }
        let doc = json!({ "schema_version": 1, "peers": peers });
        let serialized = serde_json::to_string_pretty(&doc).map_err(|e| ServiceError::Internal(e.to_string()))? + "\n";
        crate::harness_attach::atomic_write_text(&user_path, &serialized, 0o600)
            .map_err(ServiceError::Internal)?;
        Ok(json!({ "ok": true, "peer": body, "peers": peers }))
    }

    pub fn delete_peer_preset(&self, id: &str) -> Result<Value, ServiceError> {
        let user_path = self.data_dir_resolved().join("peers.json");
        let mut peers: Vec<Value> = fs::read_to_string(&user_path)
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| v.get("peers").and_then(|a| a.as_array()).cloned())
            .unwrap_or_default();
        let before = peers.len();
        peers.retain(|p| p.get("id").and_then(|v| v.as_str()) != Some(id));
        let doc = json!({ "schema_version": 1, "peers": peers });
        let serialized = serde_json::to_string_pretty(&doc).map_err(|e| ServiceError::Internal(e.to_string()))? + "\n";
        crate::harness_attach::atomic_write_text(&user_path, &serialized, 0o600)
            .map_err(ServiceError::Internal)?;
        Ok(json!({ "ok": true, "id": id, "removed": peers.len() < before }))
    }

    pub fn list_teams(&self) -> Value {
        let path = self.data_dir_resolved().join("teams.json");
        let teams: Vec<Value> = fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| v.get("teams").and_then(|a| a.as_array()).cloned())
            .unwrap_or_default();
        json!({ "ok": true, "schema_version": 1, "teams": teams })
    }

    pub fn upsert_team(&self, body: &Value) -> Result<Value, ServiceError> {
        if let Some(bad) = contains_forbidden_secret_key(body) {
            return Err(ServiceError::BadRequest(format!(
                "team contains forbidden secret/unsafe key '{bad}'"
            )));
        }
        let Some(obj) = body.as_object() else {
            return Err(ServiceError::BadRequest("team must be a JSON object".into()));
        };
        let id = obj
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("team requires id".into()))?;
        let path = self.data_dir_resolved().join("teams.json");
        let mut teams: Vec<Value> = fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| v.get("teams").and_then(|a| a.as_array()).cloned())
            .unwrap_or_default();
        if let Some(slot) = teams.iter_mut().find(|t| t.get("id").and_then(|v| v.as_str()) == Some(id)) {
            *slot = body.clone();
        } else {
            teams.push(body.clone());
        }
        let doc = json!({ "schema_version": 1, "teams": teams });
        let serialized = serde_json::to_string_pretty(&doc).map_err(|e| ServiceError::Internal(e.to_string()))? + "\n";
        crate::harness_attach::atomic_write_text(&path, &serialized, 0o600)
            .map_err(ServiceError::Internal)?;
        Ok(json!({ "ok": true, "team": body, "teams": teams }))
    }

    pub fn delete_team(&self, id: &str) -> Result<Value, ServiceError> {
        let path = self.data_dir_resolved().join("teams.json");
        let mut teams: Vec<Value> = fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| v.get("teams").and_then(|a| a.as_array()).cloned())
            .unwrap_or_default();
        let before = teams.len();
        teams.retain(|t| t.get("id").and_then(|v| v.as_str()) != Some(id));
        let doc = json!({ "schema_version": 1, "teams": teams });
        let serialized = serde_json::to_string_pretty(&doc).map_err(|e| ServiceError::Internal(e.to_string()))? + "\n";
        crate::harness_attach::atomic_write_text(&path, &serialized, 0o600)
            .map_err(ServiceError::Internal)?;
        Ok(json!({ "ok": true, "id": id, "removed": teams.len() < before }))
    }

    pub fn join_team(&self, team_id: &str, room_id_override: Option<&str>) -> Result<Value, ServiceError> {
        let teams_doc = self.list_teams();
        let team = teams_doc
            .get("teams")
            .and_then(|v| v.as_array())
            .and_then(|arr| {
                arr.iter().find(|t| {
                    t.get("id").and_then(|v| v.as_str()) == Some(team_id)
                        || t.get("slug").and_then(|v| v.as_str()) == Some(team_id)
                })
            })
            .cloned()
            .ok_or_else(|| ServiceError::NotFound(format!("team '{team_id}' not found")))?;

        let presets_doc = self.list_peer_presets();
        let presets = presets_doc
            .get("peers")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        let room_id = room_id_override
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| self.surfaces_party().active_room_id());

        let mut spawned = Vec::new();
        if let Some(members) = team.get("members").and_then(|v| v.as_array()) {
            for mem in members {
                if mem.get("auto_join").and_then(|v| v.as_bool()) == Some(false) {
                    continue;
                }
                let pid = mem.get("peer_id").and_then(|v| v.as_str()).unwrap_or("");
                let preset = presets
                    .iter()
                    .find(|p| p.get("id").and_then(|v| v.as_str()) == Some(pid));
                let mut spawn_req = Map::new();
                if let Some(pr) = preset {
                    spawn_req.insert(
                        "harness_kind".into(),
                        pr.get("harness_kind").cloned().unwrap_or_else(|| json!("turn")),
                    );
                    if let Some(eid) = pr.get("engine_id").or_else(|| pr.get("adapter_id")) {
                        spawn_req.insert("adapter_id".into(), eid.clone());
                    }
                    if let Some(nm) = pr.get("name") {
                        spawn_req.insert("name".into(), nm.clone());
                    }
                    if let Some(m) = pr.get("model") {
                        spawn_req.insert("model".into(), m.clone());
                    }
                    if let Some(caps) = pr.get("capabilities") {
                        spawn_req.insert("capabilities".into(), caps.clone());
                    }
                    if let Some(mods) = pr.get("modalities") {
                        spawn_req.insert("modalities".into(), mods.clone());
                    }
                    if let Some(cp) = pr.get("context_profile") {
                        spawn_req.insert("context_profile".into(), cp.clone());
                    }
                } else if let Some(inline) = mem.as_object() {
                    spawn_req.insert(
                        "harness_kind".into(),
                        inline.get("harness_kind").cloned().unwrap_or_else(|| json!("turn")),
                    );
                    if let Some(aid) = inline.get("adapter_id") {
                        spawn_req.insert("adapter_id".into(), aid.clone());
                    }
                    if let Some(nm) = inline.get("name") {
                        spawn_req.insert("name".into(), nm.clone());
                    }
                }
                if let Some(rl) = mem.get("role_label").and_then(|v| v.as_str()) {
                    spawn_req.insert("ephemeral_role".into(), json!(rl));
                }
                spawn_req.insert("room_id".into(), json!(room_id));
                if let Ok(res) = self.spawn_peer(&spawn_req) {
                    if let Some(p) = res.get("peer") {
                        spawned.push(p.clone());
                    }
                }
            }
        }
        Ok(json!({
            "ok": true,
            "team_id": team_id,
            "room_id": room_id,
            "spawned": spawned,
            "count": spawned.len(),
        }))
    }

    pub fn add_custom_adapter(&self, body: &Value) -> Result<Value, ServiceError> {
        if let Some(bad) = contains_forbidden_secret_key(body) {
            return Err(ServiceError::BadRequest(format!(
                "custom adapter rejected: forbidden secret/unsafe key '{bad}' (store secrets in Keychain/env only)"
            )));
        }
        let Some(obj) = body.as_object() else {
            return Err(ServiceError::BadRequest("custom adapter must be an object".into()));
        };
        let id = obj
            .get("id")
            .or_else(|| obj.get("adapter_id"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("custom adapter requires id".into()))?;
        let path = self.data_dir_resolved().join("custom-peer-adapters.json");
        let mut adapters: Vec<Value> = fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| v.get("adapters").and_then(|a| a.as_array()).cloned())
            .unwrap_or_default();
        if let Some(slot) = adapters.iter_mut().find(|a| a.get("id").and_then(|v| v.as_str()) == Some(id)) {
            *slot = body.clone();
        } else {
            adapters.push(body.clone());
        }
        let doc = json!({ "schema_version": 1, "adapters": adapters });
        let serialized = serde_json::to_string_pretty(&doc).map_err(|e| ServiceError::Internal(e.to_string()))? + "\n";
        crate::harness_attach::atomic_write_text(&path, &serialized, 0o600)
            .map_err(ServiceError::Internal)?;
        Ok(json!({ "ok": true, "adapter": body, "catalog": self.peer_catalog_payload() }))
    }

    pub fn import_catalog_pack(&self, body: &Value) -> Result<Value, ServiceError> {
        if let Some(bad) = contains_forbidden_secret_key(body) {
            return Err(ServiceError::BadRequest(format!(
                "catalog pack rejected: forbidden secret/unsafe key '{bad}' (pure declarative DATA only)"
            )));
        }
        let Some(obj) = body.as_object() else {
            return Err(ServiceError::BadRequest("catalog pack must be a JSON object".into()));
        };
        let raw_id = obj
            .get("pack_id")
            .or_else(|| obj.get("id"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("imported-pack");
        let safe_id: String = raw_id
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '-' })
            .collect();
        let packs_dir = self.data_dir_resolved().join("catalog-packs");
        let pack_path = packs_dir.join(format!("{safe_id}.json"));
        let serialized = serde_json::to_string_pretty(body).map_err(|e| ServiceError::Internal(e.to_string()))? + "\n";
        crate::harness_attach::atomic_write_text(&pack_path, &serialized, 0o600)
            .map_err(ServiceError::Internal)?;
        Ok(json!({
            "ok": true,
            "pack_id": safe_id,
            "path": pack_path.to_string_lossy(),
            "catalog": self.peer_catalog_payload(),
        }))
    }

    fn resolve_binary_path(bin: &str, extra_path: Option<&str>) -> Option<PathBuf> {
        let trimmed = bin.trim();
        if trimmed.is_empty() {
            return None;
        }
        let direct = PathBuf::from(trimmed);
        if direct.is_absolute() && direct.is_file() {
            return Some(direct);
        }
        // The service's own programs come first, so they are found even on a clean PATH.
        let mut search_dirs = crate::wake::own_program_dirs();
        if let Some(ep) = extra_path {
            if !ep.is_empty() {
                search_dirs.extend(std::env::split_paths(ep));
            }
        }
        if let Some(path_var) = std::env::var_os("PATH") {
            search_dirs.extend(std::env::split_paths(&path_var));
        }
        if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
            for rel in [".local/bin", ".cargo/bin", ".bun/bin", ".nvm/versions/node", "bin"] {
                search_dirs.push(home.join(rel));
            }
        }
        for std_dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] {
            search_dirs.push(PathBuf::from(std_dir));
        }
        for dir in search_dirs {
            let candidate = dir.join(trimmed);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
        None
    }

    fn binary_on_path(bin: &str) -> bool {
        Self::resolve_binary_path(bin, None).is_some()
    }

    fn title_case_group_label(kind: &str) -> String {
        kind.split(|c: char| c == '-' || c == '_' || c.is_whitespace())
            .filter(|part| !part.is_empty())
            .map(|part| {
                let mut chars = part.chars();
                match chars.next() {
                    Some(first) => format!("{}{}", first.to_uppercase(), chars.as_str()),
                    None => String::new(),
                }
            })
            .collect::<Vec<_>>()
            .join(" ")
    }

    fn clean_catalog_display_name(raw: &str) -> String {
        let mut s = raw.trim().to_string();
        if let Some(idx) = s.find(" (") {
            let tail = &s[idx..];
            let has_dev_noise = tail.contains("Apache")
                || tail.contains("MIT")
                || tail.contains("CC-BY")
                || tail.contains("Cloud Paid")
                || tail.contains("Explicit Pick")
                || tail.contains("Own Fine-Tune")
                || tail.contains("arXiv")
                || tail.contains(":18")
                || tail.contains("—")
                || tail.contains("Full-Duplex")
                || tail.contains("MoE ");
            if has_dev_noise {
                s.truncate(idx);
            }
        }
        s = s.replace(" — ", " ").replace('—', " ");
        s.trim().to_string()
    }

    /// What a voice engine still needs before it can run on this Mac, in words for the person; `None` when it can.
    pub(crate) fn voice_engine_missing(eng: &Value) -> Option<String> {
        let text = |key: &str| eng.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty());
        let in_env = |name: &str| std::env::var(name).ok().filter(|v| !v.trim().is_empty());
        if eng["is_own"] != true {
            match (eng.get("installed").and_then(Value::as_bool), text("status").unwrap_or("")) {
                (Some(true), _) | (None, "installed_ready") => return None,
                (Some(false), _) => return Some("Isn't installed".to_string()),
                _ => {}
            }
            if let Some(key) = text("api_key_env") {
                return in_env(key).is_none().then(|| "Needs a key".to_string());
            }
        }
        let endpoint = if eng["is_own"] == true {
            text("base_url").map(String::from)
        } else {
            text("endpoint_env")
                .and_then(in_env)
                .or_else(|| text("base_url").or_else(|| text("default_endpoint")).map(String::from))
        };
        match endpoint {
            Some(url) => (!crate::endpoint_cfg::is_there(&url)).then(|| crate::endpoint_cfg::nobody_there(crate::endpoint_cfg::your_server_elsewhere(&url).as_deref()).to_string()),
            None => Some("Isn't set up on this Mac".to_string()),
        }
    }

    pub fn peer_catalog_payload(&self) -> Value {
        let mut group_order: Vec<String> = Vec::new();
        let mut group_labels: BTreeMap<String, String> = BTreeMap::new();
        let mut group_caps: BTreeMap<String, Vec<String>> = BTreeMap::new();
        let mut group_items: BTreeMap<String, Vec<Value>> = BTreeMap::new();
        let mut seen_keys: HashSet<(String, String)> = HashSet::new();

        let ensure_group = |order: &mut Vec<String>,
                            labels: &mut BTreeMap<String, String>,
                            items: &mut BTreeMap<String, Vec<Value>>,
                            kind: &str,
                            label: Option<&str>| {
            if !items.contains_key(kind) {
                order.push(kind.to_string());
                items.insert(kind.to_string(), Vec::new());
            }
            if let Some(lbl) = label.filter(|s| !s.trim().is_empty()) {
                labels.insert(kind.to_string(), lbl.trim().to_string());
            } else {
                labels
                    .entry(kind.to_string())
                    .or_insert_with(|| Self::title_case_group_label(kind));
            }
        };

        // 1. Streaming / realtime voice engine descriptors from voice-engines.json
        if let Some(doc) = self
            .load_data_file_from_roots(&[
                "tools/talk-to-my-ais-by-voice/read-data/voice-engines.json",
                "Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/voice-engines.json",
                "talk-to-my-ais-by-voice/read-data/voice-engines.json",
            ])
            .or_else(|| {
                serde_json::from_str::<Value>(include_str!(
                    "../../../tools/talk-to-my-ais-by-voice/read-data/voice-engines.json"
                ))
                .ok()
            })
        {
            let group_kind = doc
                .get("harness_kind")
                .and_then(|v| v.as_str())
                .unwrap_or("stream");
            ensure_group(
                &mut group_order,
                &mut group_labels,
                &mut group_items,
                group_kind,
                Some("Streaming"),
            );
            group_caps.insert(
                group_kind.to_string(),
                vec!["realtime_stream".to_string()],
            );
            if let Some(engines) = doc.get("engines").and_then(|v| v.as_array()) {
                for eng in engines {
                    if eng.get("enabled").and_then(|v| v.as_bool()) == Some(false) {
                        continue;
                    }
                    let Some(id) = eng.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty())
                    else {
                        continue;
                    };
                    let key = (group_kind.to_string(), id.to_string());
                    if !seen_keys.insert(key) {
                        continue;
                    }
                    let installed = Self::voice_engine_missing(eng).is_none();
                    let caps = extract_string_list(eng.get("capabilities"))
                        .unwrap_or_else(|| vec!["realtime_stream".to_string()]);
                    let modalities = extract_string_list(eng.get("modalities"))
                        .unwrap_or_else(|| vec!["voice".to_string()]);
                    let operated_targets = extract_string_list(eng.get("operated_targets"))
                        .unwrap_or_else(|| vec!["screen".to_string()]);
                    let raw_name = eng
                        .get("display_name")
                        .and_then(|v| v.as_str())
                        .unwrap_or(id);
                    let clean_name = Self::clean_catalog_display_name(raw_name);
                    let setup = Self::build_setup_payload(eng, installed);
                    let context_slots = extract_string_list(eng.get("context_slots")).unwrap_or_default();
                    let item = json!({
                        "id": id,
                        "name": if clean_name.is_empty() { id.to_string() } else { clean_name },
                        "harness_kind": group_kind,
                        "category": eng.get("family").or_else(|| eng.get("duplex_mode")).and_then(|v| v.as_str()).unwrap_or("streaming"),
                        "provider": eng.get("provider").cloned().unwrap_or(Value::Null),
                        "protocol_dialect": eng.get("wire_dialect")
                            .or_else(|| eng.get("protocol_dialect"))
                            .or_else(|| eng.get("transport_adapter_id"))
                            .or_else(|| eng.get("duplex_mode"))
                            .and_then(|v| v.as_str())
                            .unwrap_or("duplex_ws"),
                        "default_model": eng.get("default_model").cloned().unwrap_or(Value::Null),
                        "endpoint_url": eng.get("default_endpoint").or_else(|| eng.get("endpoint_url")).cloned().unwrap_or(Value::Null),
                        "installed": installed,
                        "billing_tier": eng.get("billing_tier").and_then(|v| v.as_str()).unwrap_or("free_local"),
                        "capabilities": caps,
                        "modalities": modalities,
                        "operated_targets": operated_targets,
                        "setup": setup,
                        "context_slots": context_slots,
                    });
                    if let Some(bucket) = group_items.get_mut(group_kind) {
                        bucket.push(item);
                    }
                }
            }
        }

        // 2. Turn / CLI / protocol harness descriptors from agent-harnesses.json
        if let Some(doc) = self
            .load_data_file_from_roots(&[
                "tools/route-model-calls/read-data/agent-harnesses.json",
                "Contents/Resources/brain/tools/route-model-calls/read-data/agent-harnesses.json",
                "route-model-calls/read-data/agent-harnesses.json",
            ])
            .or_else(|| {
                serde_json::from_str::<Value>(include_str!(
                    "../../../tools/route-model-calls/read-data/agent-harnesses.json"
                ))
                .ok()
            })
        {
            let group_kind = doc
                .get("harness_kind")
                .and_then(|v| v.as_str())
                .unwrap_or("turn");
            ensure_group(
                &mut group_order,
                &mut group_labels,
                &mut group_items,
                group_kind,
                Some("Turn-Based"),
            );
            group_caps.insert(
                group_kind.to_string(),
                vec!["mailbox".to_string(), "mcp_attach".to_string()],
            );
            if let Some(harnesses) = doc.get("harnesses").and_then(|v| v.as_array()) {
                for h in harnesses {
                    let Some(id) = h.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty())
                    else {
                        continue;
                    };
                    let key = (group_kind.to_string(), id.to_string());
                    if !seen_keys.insert(key) {
                        continue;
                    }
                    let binaries = extract_string_list(h.get("binaries")).unwrap_or_default();
                    let installed = h
                        .get("installed")
                        .and_then(|v| v.as_bool())
                        .unwrap_or_else(|| {
                            binaries.is_empty() || binaries.iter().any(|b| Self::binary_on_path(b))
                        });
                    let protocols = extract_string_list(h.get("protocols")).unwrap_or_default();
                    let dialect = if protocols.iter().any(|p| p == "mcp") {
                        "mcp".to_string()
                    } else {
                        protocols
                            .first()
                            .cloned()
                            .unwrap_or_else(|| "mcp".to_string())
                    };
                    let caps = extract_string_list(h.get("capabilities")).unwrap_or_else(|| {
                        let mut c = vec!["mailbox".to_string()];
                        for p in &protocols {
                            c.push(format!("protocol:{p}"));
                        }
                        c
                    });
                    let modalities = extract_string_list(h.get("modalities"))
                        .unwrap_or_else(|| vec!["text".to_string()]);
                    let operated_targets = extract_string_list(h.get("operated_targets"))
                        .unwrap_or_else(|| vec!["computer".to_string()]);
                    let setup = Self::build_setup_payload(h, installed);
                    let context_slots = extract_string_list(h.get("context_slots")).unwrap_or_default();
                    let item_kind = h
                        .get("harness_kind")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                        .unwrap_or(group_kind);
                    ensure_group(
                        &mut group_order,
                        &mut group_labels,
                        &mut group_items,
                        item_kind,
                        None,
                    );
                    let item = json!({
                        "id": id,
                        "name": h.get("name").and_then(|v| v.as_str()).unwrap_or(id),
                        "harness_kind": item_kind,
                        "category": h.get("category").and_then(|v| v.as_str()).unwrap_or("cli"),
                        "provider": h.get("provider").and_then(|v| v.as_str()).unwrap_or(id),
                        "protocol_dialect": dialect,
                        "default_model": h.get("default_model").cloned().unwrap_or(Value::Null),
                        "endpoint_url": h.get("default_endpoint").or_else(|| h.get("endpoint_url")).cloned().unwrap_or(Value::Null),
                        "installed": installed,
                        "billing_tier": h.get("billing_tier").and_then(|v| v.as_str()).unwrap_or("local"),
                        "capabilities": caps,
                        "modalities": modalities,
                        "operated_targets": operated_targets,
                        "setup": setup,
                        "context_slots": context_slots,
                    });
                    if let Some(bucket) = group_items.get_mut(item_kind) {
                        bucket.push(item);
                    }
                }
            }
        }

        // 3. Optional user-registered open custom adapters (any unseen harness_kind auto-creates a group!)
        for path in self.custom_peer_adapter_paths() {
            let Ok(raw) = fs::read_to_string(&path) else {
                continue;
            };
            let Ok(parsed) = serde_json::from_str::<Value>(&raw) else {
                continue;
            };
            if contains_forbidden_secret_key(&parsed).is_some() {
                continue;
            }
            let entries: Vec<Value> = if let Some(arr) = parsed.as_array() {
                arr.clone()
            } else if let Some(arr) = parsed.get("adapters").and_then(|v| v.as_array()) {
                arr.clone()
            } else if let Some(arr) = parsed.get("harnesses").and_then(|v| v.as_array()) {
                arr.clone()
            } else if let Some(arr) = parsed.get("items").and_then(|v| v.as_array()) {
                arr.clone()
            } else {
                Vec::new()
            };
            for entry in entries {
                let Some(id) = entry
                    .get("id")
                    .or_else(|| entry.get("adapter_id"))
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                else {
                    continue;
                };
                let has_endpoint = entry
                    .get("endpoint_url")
                    .and_then(|v| v.as_str())
                    .map(|s| !s.trim().is_empty())
                    .unwrap_or(false);
                let kind = entry
                    .get("harness_kind")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(if has_endpoint { "stream" } else { "turn" });
                let key = (kind.to_string(), id.to_string());
                if !seen_keys.insert(key) {
                    continue;
                }
                let group_label = entry.get("group_label").and_then(|v| v.as_str());
                ensure_group(
                    &mut group_order,
                    &mut group_labels,
                    &mut group_items,
                    kind,
                    group_label,
                );
                let caps = extract_string_list(entry.get("capabilities")).unwrap_or_else(|| {
                    if has_endpoint {
                        vec!["realtime_stream".to_string()]
                    } else {
                        Vec::new()
                    }
                });
                let modalities = extract_string_list(entry.get("modalities")).unwrap_or_default();
                let operated_targets =
                    extract_string_list(entry.get("operated_targets")).unwrap_or_default();
                let installed_val = entry.get("installed").and_then(|v| v.as_bool()).unwrap_or(true);
                let setup = Self::build_setup_payload(&entry, installed_val);
                let context_slots = extract_string_list(entry.get("context_slots")).unwrap_or_default();
                let item = json!({
                    "id": id,
                    "name": entry.get("name").or_else(|| entry.get("display_name")).and_then(|v| v.as_str()).unwrap_or(id),
                    "harness_kind": kind,
                    "category": entry.get("category").and_then(|v| v.as_str()).unwrap_or("custom"),
                    "provider": entry.get("provider").cloned().unwrap_or(Value::Null),
                    "protocol_dialect": entry.get("protocol_dialect").or_else(|| entry.get("wire_dialect")).and_then(|v| v.as_str()).unwrap_or("custom"),
                    "default_model": entry.get("default_model").or_else(|| entry.get("model")).cloned().unwrap_or(Value::Null),
                    "endpoint_url": entry.get("endpoint_url").or_else(|| entry.get("default_endpoint")).cloned().unwrap_or(Value::Null),
                    "installed": installed_val,
                    "billing_tier": entry.get("billing_tier").and_then(|v| v.as_str()).unwrap_or("custom"),
                    "capabilities": caps,
                    "modalities": modalities,
                    "operated_targets": operated_targets,
                    "setup": setup,
                    "context_slots": context_slots,
                });
                if let Some(bucket) = group_items.get_mut(kind) {
                    bucket.push(item);
                }
            }
        }

        let groups: Vec<Value> = group_order
            .into_iter()
            .map(|kind| {
                let label = group_labels
                    .remove(&kind)
                    .unwrap_or_else(|| Self::title_case_group_label(&kind));
                let default_caps = group_caps.remove(&kind).unwrap_or_default();
                let mut items = group_items.remove(&kind).unwrap_or_default();
                items.sort_by_key(|item| !item.get("installed").and_then(|v| v.as_bool()).unwrap_or(false));
                json!({
                    "kind": kind,
                    "label": label,
                    "default_capabilities": default_caps,
                    "items": items,
                })
            })
            .collect();

        json!({
            "ok": true,
            "allow_custom": true,
            "groups": groups,
        })
    }

    pub fn spawn_peer(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let harness_kind = req
            .get("harness_kind")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("harness_kind is required".to_string()))?
            .to_string();

        let adapter_id = opt_trimmed_string(req.get("adapter_id"));
        let catalog = self.peer_catalog_payload();
        let groups = catalog
            .get("groups")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();

        // Lookup descriptor & group defaults from open DATA without rejecting any unseen value.
        let matching_group = groups
            .iter()
            .find(|g| g.get("kind").and_then(|v| v.as_str()) == Some(harness_kind.as_str()));
        let catalog_item = adapter_id.as_deref().and_then(|aid| {
            matching_group
                .and_then(|g| g.get("items").and_then(|v| v.as_array()))
                .into_iter()
                .flatten()
                .chain(
                    groups
                        .iter()
                        .filter_map(|g| g.get("items").and_then(|v| v.as_array()))
                        .flatten(),
                )
                .find(|item| item.get("id").and_then(|v| v.as_str()) == Some(aid))
        });

        let provider = opt_trimmed_string(req.get("provider"))
            .or_else(|| {
                catalog_item.and_then(|i| opt_trimmed_string(i.get("provider")))
            })
            .or_else(|| adapter_id.clone())
            .unwrap_or_else(|| harness_kind.clone());
        let model = opt_trimmed_string(req.get("model")).or_else(|| {
            catalog_item.and_then(|i| opt_trimmed_string(i.get("default_model")))
        });
        let endpoint_url = opt_trimmed_string(req.get("endpoint_url")).or_else(|| {
            catalog_item.and_then(|i| opt_trimmed_string(i.get("endpoint_url")))
        });
        let protocol_dialect = opt_trimmed_string(req.get("protocol_dialect")).or_else(|| {
            catalog_item.and_then(|i| opt_trimmed_string(i.get("protocol_dialect")))
        });
        let api_key_env = opt_trimmed_string(req.get("api_key_env"));
        let ephemeral_role = opt_trimmed_string(req.get("ephemeral_role"));
        let workdir = opt_trimmed_string(req.get("workdir"));
        let budget_cap = req.get("budget_cap").filter(|v| !v.is_null()).cloned();

        let capabilities = extract_string_list(req.get("capabilities"))
            .or_else(|| catalog_item.and_then(|i| extract_string_list(i.get("capabilities"))))
            .or_else(|| {
                matching_group.and_then(|g| extract_string_list(g.get("default_capabilities")))
            })
            .unwrap_or_default();
        let modalities = extract_string_list(req.get("modalities"))
            .or_else(|| catalog_item.and_then(|i| extract_string_list(i.get("modalities"))))
            .unwrap_or_default();
        let operated_targets = extract_string_list(req.get("operated_targets"))
            .or_else(|| catalog_item.and_then(|i| extract_string_list(i.get("operated_targets"))))
            .unwrap_or_default();

        let room_id = opt_trimmed_string(req.get("room_id"))
            .unwrap_or_else(|| self.surfaces_party().active_room_id());

        let seq = NEXT_SPAWNED_PEER_SEQ.fetch_add(1, Ordering::Relaxed);
        let short_id = format!("{seq:04x}{:04x}", now_unix_ms() & 0xffff);
        let peer_id = format!("peer:{harness_kind}:{short_id}");

        let name = opt_trimmed_string(req.get("name"))
            .or_else(|| catalog_item.and_then(|i| opt_trimmed_string(i.get("name"))))
            .or_else(|| adapter_id.clone())
            .unwrap_or_else(|| format!("Peer {short_id}"));

        // Capability-driven stream slot binding (zero closed harness_kind branch!).
        let has_realtime_cap = capabilities.iter().any(|c| {
            let cl = c.to_ascii_lowercase();
            cl.contains("stream") || cl.contains("duplex") || cl.contains("realtime")
        }) || endpoint_url.is_some();

        let session_id = opt_trimmed_string(req.get("session_id"));
        let voice_transport_id = opt_trimmed_string(req.get("voice_transport_id"))
            .or_else(|| has_realtime_cap.then(|| adapter_id.clone()).flatten());
        let backing_harness_id = opt_trimmed_string(req.get("backing_harness_id"));
        let backing_session_id = opt_trimmed_string(req.get("backing_session_id"))
            .or_else(|| session_id.clone());
        let backing_model = opt_trimmed_string(req.get("backing_model"));
        let context_profile = req
            .get("context_profile")
            .and_then(|v| serde_json::from_value::<crate::context_pointer::ContextProfile>(v.clone()).ok());

        let peer = SpawnedPeer {
            id: peer_id.clone(),
            name,
            harness_kind,
            adapter_id,
            provider,
            model,
            endpoint_url,
            protocol_dialect,
            api_key_env,
            room_id,
            ephemeral_role: ephemeral_role.clone(),
            modalities,
            operated_targets,
            budget_cap,
            capabilities,
            workdir,
            session_id,
            voice_transport_id,
            backing_harness_id,
            backing_session_id,
            backing_model,
            context_profile,
            status: "connected".to_string(),
            created_at_ms: now_unix_ms(),
        };

        if has_realtime_cap {
            crate::voice::session_ws::allocate_peer_stream(&self.peer_streams, &peer_id);
        }

        // It has a name before its program first connects.
        if !has_realtime_cap {
            self.identities.resolve_or_assign(crate::identities::ResolveIdentityReq {
                canonical_key: peer.id.clone(),
                explicit_name: Some(peer.name.clone()),
                provider: Some(peer.provider.clone()),
                ..Default::default()
            }).map_err(ServiceError::Internal)?;
        }
        if let Ok(val) = serde_json::to_value(&peer) {
            let _ = self.identities.save_spawned_peer(&peer.id, &val);
        }
        let summary = peer.to_summary_json();
        {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            if let Some(ref role) = ephemeral_role {
                guard.actor_roles.insert(peer_id.clone(), role.clone());
            }
            guard.spawned_peers.insert(peer_id.clone(), peer);
        }

        let actors_now = self.list_actors(None)["actors"].clone();
        self.broadcast_ws(&json!({
            "type": "actors:updated",
            "actors": actors_now,
        }));

        Ok(json!({
            "ok": true,
            "peer": summary,
        }))
    }

    pub fn set_peer_role(
        &self,
        peer_id: &str,
        role: Option<&str>,
    ) -> Result<Value, ServiceError> {
        let trimmed_id = peer_id.trim();
        if trimmed_id.is_empty() {
            return Err(ServiceError::BadRequest("peer_id is required".to_string()));
        }
        let normalized_role = role
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);
        {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            match normalized_role {
                Some(ref r) => {
                    guard.actor_roles.insert(trimmed_id.to_string(), r.clone());
                }
                None => {
                    guard.actor_roles.remove(trimmed_id);
                }
            }
            if let Some(peer) = guard.spawned_peers.get_mut(trimmed_id) {
                peer.ephemeral_role = normalized_role.clone();
            }
        }
        let actors_now = self.list_actors(None)["actors"].clone();
        self.broadcast_ws(&json!({
            "type": "actors:updated",
            "actors": actors_now,
        }));
        Ok(json!({
            "ok": true,
            "id": trimmed_id,
            "ephemeral_role": normalized_role,
        }))
    }

    /// The AI that the person called or added, and that stays until they take it out: by its id, its chat's lasting key or a connection.
    pub(crate) fn who_stays(&self, who: &str) -> Option<SpawnedPeer> {
        let key = self.chats.key_of(who).unwrap_or_else(|| who.to_string());
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let is_it = |peer: &&SpawnedPeer| peer.id == key || self.identities.resolve_alias(&peer.id).is_some_and(|is| is == key);
        guard.spawned_peers.values().find(is_it).cloned()
    }

    /// The lasting keys of all whose names nobody else gets, however long they rest: who stays, and whom the person counts on.
    pub(crate) fn all_who_stay(&self) -> Vec<String> {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        guard.spawned_peers.keys().chain(guard.picked.iter().chain(&guard.pinned).map(|one| &one.key)).cloned().collect()
    }

    pub fn stop_peer(&self, peer_id: &str) -> Result<Value, ServiceError> {
        let trimmed_id = peer_id.trim();
        if trimmed_id.is_empty() {
            return Err(ServiceError::BadRequest("peer_id is required".to_string()));
        }
        let stays = self.who_stays(trimmed_id);
        let chat = self.chats.key_of(trimmed_id).or_else(|| stays.as_ref().map(|peer| peer.id.clone()));
        let out = chat.as_deref().unwrap_or(trimmed_id);
        let out = self.identities.resolve_alias(out).unwrap_or_else(|| out.to_string());
        // Pre-resolve turn number identities & grant candidates BEFORE removing spawned_peers /
        // identities and outside `peer_streams.lock()` so stream teardown + turn_number drain + grant
        // release stays atomic and deadlock-free.
        let mut turn_identities: Vec<(String, Vec<String>)> = Vec::new();
        let mut push_identity = |key: &str| {
            let (canon, candidates) = self.resolve_turn_identity(key);
            if !canon.is_empty() || !candidates.is_empty() {
                turn_identities.push((canon, candidates));
            }
        };
        push_identity(trimmed_id);
        if let Some(peer) = &stays {
            if peer.id != trimmed_id {
                push_identity(&peer.id);
            }
        }
        if out != trimmed_id && stays.as_ref().is_none_or(|p| p.id != out) {
            push_identity(&out);
        }
        let mut stream_keys: Vec<String> = vec![trimmed_id.to_string()];
        if let Some(peer) = &stays {
            if !stream_keys.iter().any(|k| k == &peer.id) {
                stream_keys.push(peer.id.clone());
            }
        }
        if !stream_keys.iter().any(|k| k == &out) {
            stream_keys.push(out.clone());
        }
        let was_pinned = self.unpin(|key| key == out);
        let (spawned_removed, listener_removed) = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            guard.actor_roles.remove(trimmed_id);
            if let Some(peer) = &stays {
                guard.fallback_mailbox.workers.remove(&peer.id);
            }
            let sr = stays.as_ref().is_some_and(|peer| guard.spawned_peers.remove(&peer.id).is_some());
            // All connections of its chat go, not only this one.
            let before = guard.listeners.len();
            guard.listeners.retain(|client, _| client != trimmed_id && (chat.is_none() || self.chats.key_of(client) != chat));
            let counted_on = self.unpick(&mut guard, |one| chat.as_ref() == Some(&one.key) || one.key == trimmed_id || one.row["id"] == trimmed_id);
            (sr || counted_on || was_pinned, guard.listeners.len() < before)
        };
        if let Some(peer) = stays {
            if let Some(wake) = &self.engines.wake_hearing {
                let _ = wake.mailbox_op(&json!({"op": "reset", "chat": self.scoped_chat(&peer.id)}));
            }
            self.identities.delete_spawned_peer(&peer.id);
            crate::wake::Runs::end(&peer.id); // what it was doing for the person ends with it
        }
        let stream_key_refs: Vec<&str> = stream_keys.iter().map(String::as_str).collect();
        let (stream_removed, closed_transports) =
            crate::voice::session_ws::remove_peer_streams_and_clear_turns_resolved(
                &self.peer_streams,
                self,
                &stream_key_refs,
                &turn_identities,
                "peer_stop",
            );
        for t in closed_transports {
            t.close(1000, "peer_stop");
        }
        let removed = spawned_removed || stream_removed || listener_removed;
        let actors_now = self.list_actors(None)["actors"].clone();
        self.broadcast_ws(&json!({
            "type": "actors:updated",
            "actors": actors_now,
        }));
        Ok(json!({
            "ok": true,
            "id": trimmed_id,
            "removed": removed,
        }))
    }

    /// Resolve a participant identifier (id, client key, or display name) to a canonical actor ID.
    fn resolve_call_actor_id(&self, query: &str) -> String {
        let trimmed = query.trim();
        if trimmed.is_empty() {
            return String::new();
        }
        let listed = self.list_actors(None);
        if let Some(arr) = listed["actors"].as_array() {
            if let Some(found) = crate::chats::who_is(arr, trimmed) {
                if let Some(id) = found["id"].as_str().filter(|s| !s.is_empty()) {
                    return id.to_string();
                }
            }
        }
        trimmed.to_string()
    }

    /// Pillar 2 (`xdive_leave_call` / `call_leave`):
    /// - Self-leave (`actor_id` omitted or matches caller): always allowed (`unasked: true`) — closes
    ///   ONLY caller's stream and marks it off-call without touching sibling peers or ending the call.
    /// - Foreign target (`actor_id != caller` when called by an AI): strictly requires a server-held
    ///   active user-turn grant tied to the caller and current user turn to block unprompted sibling kicks!
    pub fn handle_call_leave(&self, req: &Map<String, Value>, client: Option<&str>) -> Value {
        let requested_turn_number = crate::state::requested_turn_number(req);
        let effective_turn_number = requested_turn_number.or_else(|| client.and_then(|c| self.actor_turn_number(c)));
        if self.is_turn_number_stale(effective_turn_number) {
            return json!({
                "ok": false,
                "stale_turn": true,
                "current_turn_number": self.current_turn_number(),
            });
        }
        let req_target = opt_trimmed_string(
            req.get("actor_id")
                .or_else(|| req.get("id"))
                .or_else(|| req.get("name")),
        );
        let caller_raw = client.map(str::trim).filter(|s| !s.is_empty());
        let caller_key = caller_raw.map(|c| {
            self.chats
                .key_of(c)
                .filter(|k| !k.is_empty())
                .unwrap_or_else(|| c.to_string())
        });
        let caller_name = caller_raw.and_then(|c| self.who(c).map(|w| w.call_name));
        let is_self = match (&req_target, &caller_key) {
            (None, _) => true,
            (Some(t), Some(ck)) => {
                t == ck
                    || caller_raw == Some(t.as_str())
                    || caller_name.as_deref().is_some_and(|n| n.eq_ignore_ascii_case(t))
                    || self.resolve_call_actor_id(t) == *ck
            }
            (Some(_), None) => false,
        };
        if !is_self && !crate::grants::resolve_user_session(self, client).may(crate::grants::Grant::ManageCall) {
            if !self.has_user_turn_grant(client, requested_turn_number, true, false) {
                return json!({
                    "ok": false,
                    "error": "E_FOREIGN_LEAVE_REQUIRES_USER_TURN",
                    "message": "Unprompted sibling kicks are blocked: removing another participant requires an active user turn.",
                });
            }
        }
        let raw_target = match req_target.or(caller_key) {
            Some(t) if !t.is_empty() => t,
            _ => {
                return json!({
                    "ok": false,
                    "error": "actor_id is required when caller is unknown",
                });
            }
        };
        let target_id = self.resolve_call_actor_id(&raw_target);
        if let Some(farewell) = opt_trimmed_string(req.get("farewell")) {
            if !self.is_actor_muted(Some(&target_id)) {
                let _ = self.say_aloud(&farewell, None, Some(&target_id), false);
            }
        }
        let _ = self.stop_peer(&target_id);
        let wants_kick = req.get("kick").and_then(Value::as_bool).unwrap_or(false);
        let mut kicked = false;
        if wants_kick {
            let mut kick_req = Map::new();
            kick_req.insert("actor_id".to_string(), json!(target_id));
            let res = self.kick_actor(&kick_req);
            kicked = res["ok"] == true;
        }
        let remaining = self.peer_stream_ids();
        self.broadcast_ws(&json!({
            "type": "call:peer_left",
            "actor_id": target_id,
            "self_leave": is_self,
            "kicked": kicked,
            "remaining_peers": remaining,
        }));
        json!({
            "ok": true,
            "left": true,
            "actor_id": target_id,
            "self_leave": is_self,
            "kicked": kicked,
            "remaining_peers": remaining,
        })
    }

    /// Pillar 2 (`xdive_end_call` / `call_end`):
    /// Stops all active peer streams, stops live session audio capture, sets `live.state { on: false }`,
    /// pauses the mic, revokes active user-turn grants, and emits `mic.state` with ONLY user-configured
    /// `resume_phrases` from `~/.xdive/triggers.json`.
    pub fn handle_call_end(&self, req: &Map<String, Value>, client: Option<&str>) -> Value {
        let requested_turn_number = crate::state::requested_turn_number(req);
        let effective_turn_number = requested_turn_number.or_else(|| client.and_then(|c| self.actor_turn_number(c)));
        if self.is_turn_number_stale(effective_turn_number) {
            return json!({
                "ok": false,
                "stale_turn": true,
                "current_turn_number": self.current_turn_number(),
            });
        }
        if !crate::grants::resolve_user_session(self, client).may(crate::grants::Grant::ManageCall) && !self.has_user_turn_grant(client, requested_turn_number, false, true) {
            return json!({
                "ok": false,
                "error": "E_CALL_END_REQUIRES_USER_TURN",
                "message": "Ending the call requires an active user turn.",
            });
        }
        let reason = opt_trimmed_string(req.get("reason")).unwrap_or_else(|| "call_end".to_string());
        for transport in crate::voice::session_ws::stop_all_peer_streams_and_clear_turns(
            &self.peer_streams,
            self,
            &reason,
        ) {
            transport.close(1000, &reason);
        }
        self.set_mic_paused(true);
        self.revoke_user_turn();
        self.voice_runtime().cancel_active_voice_turns();
        self.voice_runtime.be_quiet();
        let resume_phrases = self.sound_gestures.resume_phrases();
        self.apply_live_sessions_call_end(&reason, &resume_phrases);
        self.broadcast_ws(&json!({
            "type": "mic.state",
            "state": "paused",
            "how": "call_end",
            "resume_phrases": resume_phrases,
        }));
        self.broadcast_ws(&json!({
            "type": "live.state",
            "on": false,
            "reason": reason,
            "active_peers": [],
        }));
        self.broadcast_ws(&json!({
            "type": "trigger.operation",
            "operation": "call_end",
            "op": "call_end",
            "source": client.unwrap_or("call_end"),
            "args": { "reason": reason },
        }));
        json!({
            "ok": true,
            "ended": true,
            "reason": reason,
            "mic_state": "paused",
            "resume_phrases": resume_phrases,
        })
    }

    /// Pillar 2 (`xdive_mic` / `call_mic`):
    /// HARD PRIVACY INVARIANT: accepts ONLY `"mute"` or `"status"`. NEVER unmutes a muted mic!
    pub fn handle_call_mic(&self, req: &Map<String, Value>, client: Option<&str>) -> Value {
        let state_arg = req
            .get("state")
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or("")
            .to_ascii_lowercase();
        match state_arg.as_str() {
            "status" => {
                let paused = self.is_mic_paused();
                json!({
                    "ok": true,
                    "state": if paused { "paused" } else { "open" },
                    "muted": paused,
                    "resume_phrases": self.sound_gestures.resume_phrases(),
                })
            }
            "mute" => {
                let requested_turn_number = crate::state::requested_turn_number(req);
                let effective_turn_number = requested_turn_number.or_else(|| client.and_then(|c| self.actor_turn_number(c)));
                if self.is_turn_number_stale(effective_turn_number) {
                    return json!({
                        "ok": false,
                        "stale_turn": true,
                        "current_turn_number": self.current_turn_number(),
                    });
                }
                let reason = opt_trimmed_string(req.get("reason")).unwrap_or_else(|| "call_mic".to_string());
                self.set_mic_paused(true);
                self.voice_runtime.be_quiet();
                let resume_phrases = self.sound_gestures.resume_phrases();
                self.apply_live_sessions_mic_pause(&reason, &resume_phrases);
                self.broadcast_ws(&json!({
                    "type": "mic.state",
                    "state": "paused",
                    "how": "call_mic",
                    "reason": reason,
                    "resume_phrases": resume_phrases,
                }));
                self.broadcast_ws(&json!({
                    "type": "trigger.operation",
                    "operation": "pause_mic",
                    "op": "pause_mic",
                    "source": client.unwrap_or("call_mic"),
                    "args": { "reason": reason },
                }));
                json!({
                    "ok": true,
                    "state": "paused",
                    "muted": true,
                    "reason": reason,
                    "resume_phrases": resume_phrases,
                })
            }
            _ => json!({
                "ok": false,
                "error": "E_AI_CANNOT_UNMUTE_MIC",
                "message": "xdive_mic only accepts state \"mute\" or \"status\". An AI may never unmute a muted microphone.",
            }),
        }
    }

    /// Pillar 2 (`xdive_call_roster` / `call_roster`):
    /// Inspect who is on the call, invite another peer, hand off speaking focus, or mute/unmute a peer.
    pub fn handle_call_roster(&self, req: &Map<String, Value>, client: Option<&str>) -> Value {
        let action = req
            .get("action")
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or("")
            .to_ascii_lowercase();
        let requested_turn_number = crate::state::requested_turn_number(req);
        let effective_turn_number = requested_turn_number.or_else(|| client.and_then(|c| self.actor_turn_number(c)));
        if action != "list" && self.is_turn_number_stale(effective_turn_number) {
            return json!({
                "ok": false,
                "stale_turn": true,
                "current_turn_number": self.current_turn_number(),
            });
        }
        match action.as_str() {
            "list" => {
                let listed = self.list_actors(None);
                json!({
                    "ok": true,
                    "action": "list",
                    "roster": listed["actors"],
                    "focused": self.targeted_actor_ids_snapshot(),
                    "active_streams": self.peer_stream_ids(),
                })
            }
            "invite" => {
                let target_opt = opt_trimmed_string(req.get("actor_id").or_else(|| req.get("name")));
                if let Some(ref target) = target_opt {
                    let mut unkick_req = Map::new();
                    unkick_req.insert("actor_id".to_string(), json!(target));
                    let _ = self.unkick_actor(&unkick_req);
                }
                if req.get("harness_id").is_some() || req.get("voice_transport_id").is_some() {
                    let mut spawn_req = Map::new();
                    let voice_tid = opt_trimmed_string(req.get("voice_transport_id"));
                    let harness_id = opt_trimmed_string(req.get("harness_id"));
                    spawn_req.insert(
                        "harness_kind".to_string(),
                        json!(if voice_tid.is_some() { "stream" } else { "turn" }),
                    );
                    if let Some(ref name) = target_opt {
                        spawn_req.insert("name".to_string(), json!(name));
                    }
                    if let Some(ref hid) = harness_id {
                        spawn_req.insert("backing_harness_id".to_string(), json!(hid));
                        if voice_tid.is_none() {
                            spawn_req.insert("adapter_id".to_string(), json!(hid));
                        }
                    }
                    if let Some(ref vtid) = voice_tid {
                        spawn_req.insert("voice_transport_id".to_string(), json!(vtid));
                        spawn_req.insert("adapter_id".to_string(), json!(vtid));
                    }
                    match self.spawn_peer(&spawn_req) {
                        Ok(res) => return json!({ "ok": true, "action": "invite", "peer": res["peer"] }),
                        Err(e) => return json!({ "ok": false, "error": format!("{e:?}") }),
                    }
                }
                json!({
                    "ok": true,
                    "action": "invite",
                    "actor_id": target_opt,
                })
            }
            "focus" | "hand_off" => {
                let Some(raw) = opt_trimmed_string(req.get("actor_id").or_else(|| req.get("name"))) else {
                    return json!({ "ok": false, "error": format!("call_roster({action}) requires actor_id") });
                };
                let target_id = self.resolve_call_actor_id(&raw);
                self.goes_over_to(&[target_id.clone()], true, Instant::now());
                json!({
                    "ok": true,
                    "action": action,
                    "actor_id": target_id,
                    "focused": self.targeted_actor_ids_snapshot(),
                })
            }
            "mute_peer" | "unmute_peer" => {
                let Some(raw) = opt_trimmed_string(req.get("actor_id").or_else(|| req.get("name"))) else {
                    return json!({ "ok": false, "error": format!("call_roster({action}) requires actor_id") });
                };
                let target_id = self.resolve_call_actor_id(&raw);
                self.set_actor_muted(&target_id, action == "mute_peer")
            }
            other => json!({
                "ok": false,
                "error": format!("unsupported call_roster action: {other}"),
            }),
        }
    }

    /// Pillar 2 (`xdive_voice_control` / `call_voice_control`):
    /// Stop speaking, adjust per-peer speaking speed, or change live interruption/capture mode.
    pub fn handle_call_voice_control(&self, req: &Map<String, Value>, client: Option<&str>) -> Value {
        if let Some(action @ ("request_live" | "live_status" | "request_dictation" | "dictation_status")) = req.get("action").and_then(Value::as_str) {
            if req.keys().any(|k| matches!(k.as_str(), "actor_id" | "name" | "provider" | "peer_id" | "turn_number" | "approved" | "user_intent")) {
                return json!({"ok":false, "error":"Live uses this chat and the person's own settings."});
            }
            return self.computer_rpc().request_live(self, client, action);
        }
        let requested_turn_number = crate::state::requested_turn_number(req);
        let effective_turn_number = requested_turn_number.or_else(|| client.and_then(|c| self.actor_turn_number(c)));
        if self.is_turn_number_stale(effective_turn_number) {
            return json!({
                "ok": false,
                "stale_turn": true,
                "current_turn_number": self.current_turn_number(),
            });
        }
        let action = req
            .get("action")
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or("")
            .to_ascii_lowercase();
        let target = opt_trimmed_string(req.get("actor_id").or_else(|| req.get("name")))
            .map(|t| self.resolve_call_actor_id(&t))
            .or_else(|| client.map(str::trim).filter(|s| !s.is_empty()).map(String::from));
        match action.as_str() {
            "stop_speaking" => {
                self.voice_runtime.be_quiet();
                self.broadcast_ws(&json!({
                    "type": "live.activity",
                    "who": "agent",
                    "actor_id": target,
                    "active": false,
                    "interrupted": true,
                }));
                json!({
                    "ok": true,
                    "action": "stop_speaking",
                    "actor_id": target,
                    "stopped": true,
                })
            }
            "set_speed" => {
                let Some(speed) = req.get("speed").and_then(Value::as_f64).filter(|s| s.is_finite() && *s > 0.0) else {
                    return json!({
                        "ok": false,
                        "error": "set_speed requires a positive numeric speed (e.g. 0.5 to 3.0)",
                    });
                };
                let clamped = speed.clamp(0.5, 3.0);
                let explicit_actor = opt_trimmed_string(req.get("actor_id").or_else(|| req.get("name"))).is_some();
                let mut patch = Map::new();
                if let Some(ref tid) = target {
                    let mut by_actor = crate::voice::fast_reply::read_coordinator_config_at(
                        self.voice_runtime.coordinator_config_path(),
                    )
                    .get("speech_rate_by_actor")
                    .and_then(Value::as_object)
                    .cloned()
                    .unwrap_or_default();
                    by_actor.insert(tid.clone(), json!(clamped));
                    patch.insert("speech_rate_by_actor".to_string(), Value::Object(by_actor));
                }
                if !explicit_actor {
                    patch.insert("speech_rate".to_string(), json!(clamped));
                    patch.insert("tts_rate".to_string(), json!(clamped));
                }
                if let Err(err) = crate::voice::fast_reply::merge_coordinator_config_at(
                    self.voice_runtime.coordinator_config_path(),
                    &patch,
                ) {
                    return json!({
                        "ok": false,
                        "action": "set_speed",
                        "error": err,
                    });
                }
                json!({
                    "ok": true,
                    "action": "set_speed",
                    "actor_id": target,
                    "speed": clamped,
                    "speech_rate": clamped,
                })
            }
            "set_interruption_mode" => {
                let Some(mode) = opt_trimmed_string(req.get("mode")) else {
                    return json!({ "ok": false, "error": "set_interruption_mode requires mode" });
                };
                match self.voice_runtime.set_ai_interruption_mode(&mode) {
                    Ok(policy) => {
                        self.apply_live_sessions_interruption_mode(&policy);
                        json!({
                            "ok": true,
                            "action": "set_interruption_mode",
                            "mode": policy.id,
                            "policy": policy,
                        })
                    }
                    Err(err) => json!({
                        "ok": false,
                        "action": "set_interruption_mode",
                        "error": err,
                    }),
                }
            }
            "switch_mode" => {
                let Some(mode) = opt_trimmed_string(req.get("mode")) else {
                    return json!({ "ok": false, "error": "switch_mode requires mode" });
                };
                let mode_lc = mode.to_ascii_lowercase();
                let valid_mode = mode_lc == "live" || self.capture_mode(&mode_lc).is_object();
                if !valid_mode {
                    return json!({
                        "ok": false,
                        "action": "switch_mode",
                        "error": format!("unsupported capture mode: {mode}"),
                    });
                }
                if let Err(err) = self.apply_live_sessions_capture_mode(&mode_lc) {
                    return json!({
                        "ok": false,
                        "action": "switch_mode",
                        "error": err,
                    });
                }
                let mut patch = Map::new();
                patch.insert("capture_mode".to_string(), json!(mode_lc));
                if let Err(err) = crate::voice::fast_reply::merge_coordinator_config_at(
                    self.voice_runtime.coordinator_config_path(),
                    &patch,
                ) {
                    return json!({
                        "ok": false,
                        "action": "switch_mode",
                        "error": err,
                    });
                }
                json!({
                    "ok": true,
                    "action": "switch_mode",
                    "mode": mode_lc,
                })
            }
            other => json!({
                "ok": false,
                "error": format!("unsupported call_voice_control action: {other}"),
            }),
        }
    }

    /// Pillar 2 (`xdive_surface_chrome` / `call_chrome`):
    /// Control xDive window chrome (undock, dock, show_everyone, focus_composer) via `trigger.operation`.
    pub fn handle_call_chrome(&self, req: &Map<String, Value>, client: Option<&str>) -> Value {
        let requested_turn_number = crate::state::requested_turn_number(req);
        let effective_turn_number = requested_turn_number.or_else(|| client.and_then(|c| self.actor_turn_number(c)));
        if self.is_turn_number_stale(effective_turn_number) {
            return json!({
                "ok": false,
                "stale_turn": true,
                "current_turn_number": self.current_turn_number(),
            });
        }
        let action = req
            .get("action")
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or("")
            .to_ascii_lowercase();
        let op = match action.as_str() {
            "undock" => "undock",
            "dock" => "dock",
            "show_everyone" => "show_everyone",
            "focus_composer" => "coordinator.focus",
            other => {
                return json!({
                    "ok": false,
                    "error": format!("unsupported call_chrome action: {other}"),
                });
            }
        };
        self.broadcast_ws(&json!({
            "type": "trigger.operation",
            "operation": op,
            "op": op,
            "source": client.unwrap_or("call_chrome"),
            "args": {},
        }));
        json!({
            "ok": true,
            "action": action,
            "operation": op,
            "dispatched": true,
        })
    }

    /// Takes them out of the pick for good. Their pins go with `unpin`, before anybody holds `inner`.
    fn unpick(&self, guard: &mut InnerState, is_gone: impl Fn(&CountedOn) -> bool) -> bool {
        guard.pinned.retain(|one| !is_gone(one));
        let before = guard.picked.len();
        guard.picked.retain(|one| !is_gone(one));
        if guard.picked.len() == before {
            return false;
        }
        // The last one chosen went. What is said next was meant for them, not for everybody.
        if guard.picked.is_empty() {
            guard.picked.push(CountedOn { key: crate::hub_ops::NOBODY.to_string(), row: Value::Null, in_a_group: false });
        }
        self.save_picked(&guard.picked);
        true
    }

    pub fn list_rooms_payload(&self) -> Value {
        let (active_room_id, mut rooms) = self.surfaces_party().list_rooms();
        let mut peers: BTreeMap<String, usize> = BTreeMap::new();
        for a in &self.listening_actors(None) {
            let lifecycle = a.get("lifecycle").and_then(|v| v.as_str()).unwrap_or("");
            let is_archived = lifecycle == "archived" || lifecycle == "dormant";
            let is_live = matches!(lifecycle, "active" | "idle_ready")
                || a.get("on_call").and_then(|v| v.as_bool()).unwrap_or(false)
                || a.get("speaking").and_then(|v| v.as_bool()).unwrap_or(false);
            if is_archived || !is_live {
                continue;
            }
            let rid = a
                .get("room_id")
                .and_then(|v| v.as_str())
                .unwrap_or("main")
                .to_string();
            *peers.entry(rid).or_default() += 1;
        }
        for room in &mut rooms {
            if let Some(obj) = room.as_object_mut() {
                let rid = obj
                    .get("id")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let count = peers.get(&rid).copied().unwrap_or(0);
                obj.insert("peer_count".to_string(), Value::Number(count.into()));
            }
        }
        json!({
            "ok": true,
            "active_room_id": active_room_id,
            "rooms": rooms,
        })
    }

    pub fn create_or_activate_room(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let requested_id = opt_trimmed_string(req.get("id"));
        let name = opt_trimmed_string(req.get("name"))
            .or_else(|| requested_id.clone())
            .ok_or_else(|| ServiceError::BadRequest("room name or id is required".to_string()))?;
        let activate = req
            .get("activate")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        let (active_room_id, room) =
            self.surfaces_party()
                .create_or_activate_room(requested_id.as_deref(), &name, activate)?;
        Ok(json!({
            "ok": true,
            "active_room_id": active_room_id,
            "room": room,
        }))
    }

    pub fn invalidate_discovered_actors_cache(&self) {
        if let Ok(mut cache) = self.discovered_actors_cache.lock() {
            *cache = (None, Vec::new());
            self.discovered_anew.fetch_add(1, Ordering::AcqRel);
        }
    }

    /// A connection came or went.
    fn look_soon(&self) {
        self.title_resolver.look_soon();
        // What a test put there stays.
        if Self::may_look_at_this_computer() {
            crate::title_resolver::look_soon(&mut self.discovered_actors_cache.lock().unwrap_or_else(|e| e.into_inner()).0);
        }
    }

    /// What a look at this computer would find, for as long as a test runs.
    #[cfg(test)]
    pub(crate) fn see_actors(&self, rows: Vec<Value>) {
        *self.discovered_actors_cache.lock().unwrap() = (Some(Instant::now() + std::time::Duration::from_secs(600)), rows);
    }

    #[cfg(test)]
    pub(crate) fn is_time_to_look(&self) -> bool {
        self.discovered_actors_cache.lock().unwrap().0.is_some_and(|until| until <= Instant::now())
    }

    /// The same, but it's time to look again.
    #[cfg(test)]
    pub(crate) fn saw_actors_before(&self, rows: Vec<Value>) {
        *self.discovered_actors_cache.lock().unwrap() = (Some(Instant::now()), rows);
    }

    pub fn set_actor_muted(&self, actor_id: &str, muted: bool) -> Value {
        let trimmed = actor_id.trim();
        if trimmed.is_empty() {
            return json!({ "ok": false, "error": "actor_id is required" });
        }
        let path = self.data_dir_resolved().join("muted-actors.json");
        let mut set: Vec<String> = fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| v.get("muted").and_then(|m| m.as_array()).cloned())
            .map(|arr| {
                arr.iter()
                    .filter_map(|x| x.as_str().map(String::from))
                    .collect()
            })
            .unwrap_or_default();
        if muted {
            if !set.iter().any(|x| x.eq_ignore_ascii_case(trimmed)) {
                set.push(trimmed.to_string());
            }
        } else {
            set.retain(|x| !x.eq_ignore_ascii_case(trimmed));
        }
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        let doc = json!({ "muted": set });
        if let Ok(text) = serde_json::to_string_pretty(&doc) {
            let _ = fs::write(&path, text);
        }
        json!({ "ok": true, "actor_id": trimmed, "muted": muted, "all_muted": set })
    }

    fn voice_volume_path(&self) -> PathBuf {
        self.data_dir_resolved().join("voice-volume.json")
    }

    /// The person's volume for every voice (`volume`) and for one agent's (`actors`), each 0 to 1.
    /// The app sends them all on each change; a line playing now changes with them.
    pub fn set_voice_volume(&self, req: &Map<String, Value>) -> Result<Value, String> {
        let level = |v: &Value| v.as_f64().filter(|v| (0.0..=1.0).contains(v)).ok_or("a volume is a number from 0 to 1");
        let volume = level(req.get("volume").unwrap_or(&Value::Null))?;
        let mut actors = Map::new();
        for (id, v) in req.get("actors").and_then(Value::as_object).into_iter().flatten() {
            actors.insert(id.to_lowercase(), json!(level(v)?));
        }
        let doc = json!({ "volume": volume, "actors": actors });
        fs::write(self.voice_volume_path(), doc.to_string()).map_err(|e| format!("cannot save the volume: {e}"))?;
        let speaking = self.voice_line_actor.lock().unwrap_or_else(|e| e.into_inner()).clone();
        self.voice_runtime().speaker().set_volume(self.voice_volume(speaking.as_deref()));
        Ok(json!({ "ok": true, "volume": volume, "actors": doc["actors"] }))
    }

    /// How loud the line about to play for `actor` is (`None`: xdive's own voice).
    pub fn voice_volume(&self, actor: Option<&str>) -> f64 {
        *self.voice_line_actor.lock().unwrap_or_else(|e| e.into_inner()) = actor.map(String::from);
        let doc: Value = fs::read(self.voice_volume_path())
            .ok()
            .and_then(|raw| serde_json::from_slice(&raw).ok())
            .unwrap_or(Value::Null);
        let level = |v: Option<&Value>| v.and_then(Value::as_f64).unwrap_or(1.0).clamp(0.0, 1.0);
        let own = actor.and_then(|id| doc.get("actors")?.get(id.to_lowercase()));
        level(doc.get("volume")) * level(own)
    }

    fn voice_substitution(&self, key: &str, active: bool) {
        let mut data = json!({ "key": key, "active": active });
        if active {
            if let Some(who) = self.identities.get_identity(key) {
                let name = who.call_name.trim();
                if !name.is_empty() && name != "Peer" && name != key && !name.contains("://") {
                    data["name"] = json!(name);
                }
            }
        }
        self.computer_rpc().tell_app("voice.substitution", data);
    }

    /// Says it as `actor` (`None`: xdive itself), in its voice or the one it asks for, as loud as the person wants it, and shows them when
    /// nobody can.
    pub fn say_aloud(&self, words: &str, voice: Option<&str>, actor: Option<&str>, silently: bool) -> Spoken {
        self.say_aloud_if(words, voice, actor, silently, &|| true)
    }

    /// The same, if it is still wanted when it is its turn.
    pub fn say_aloud_if(&self, words: &str, voice: Option<&str>, actor: Option<&str>, silently: bool, is_wanted: &dyn Fn() -> bool) -> Spoken {
        let turn_number = actor.and_then(|actor| self.actor_turn_number(actor)).unwrap_or(0);
        self.say_reply_if(words, voice, actor, silently, false, turn_number, is_wanted)
    }

    pub(crate) fn say_reply_if(&self, words: &str, voice: Option<&str>, actor: Option<&str>,
        silently: bool, voice_requested: bool, turn_number: u64, is_wanted: &dyn Fn() -> bool) -> Spoken {
        let req = json!({"turn_number": (turn_number > 0).then_some(turn_number)});
        let prepared = crate::output_router::prepare(self, &req, silently, voice_requested);
        self.say_routed(prepared, words, voice, actor, silently, &req, is_wanted).0
    }

    /// Show the current restriction once on the owner's display during an exchange.
    pub(crate) fn explain_speech_silence(&self, silence: Option<(&'static str, &str)>) {
        let mut previous = self.explained_speech_silence.lock().unwrap_or_else(|e| e.into_inner());
        let Some((code, message)) = silence else {
            *previous = None;
            return;
        };
        if *previous == Some(code) { return; }
        let update = json!({"type":"voice:problem", "message":message}).to_string();
        let mut seen = false;
        self.ws_subscribers.lock().unwrap_or_else(|e| e.into_inner()).retain(|sub| {
            if sub.surface.is_some() { return true; }
            let sent = sub.tx.send(update.clone()).is_ok();
            seen |= sent;
            sent
        });
        if seen { *previous = Some(code); }
    }

    pub(crate) fn surface_speech_part(&self, speaker: &crate::voice::speaks_with::Speaker, text: &str, voice: Option<&str>, actor: Option<&str>, turn_number: Option<u64>, voice_requested: bool) -> crate::device_sync::KeyedReplyPart {
        let who = actor.map(|actor| self.line_key(actor, &mut None));
        let engine = speaker.engine();
        let voice = engine.and_then(|engine| self.voice_of_line(speaker, engine, who.as_deref(), voice, speaker.voice()))
            .or_else(|| voice.map(str::to_owned));
        let name = match who.as_deref() {
            None => "xDive".to_owned(),
            Some(who) => self.identities.get_identity(who).map_or_else(|| "Peer".to_owned(), |who| who.call_name),
        };
        crate::device_sync::KeyedReplyPart {
            key: 0, text: text.to_owned(), voice: voice.unwrap_or_default(),
            actor: Some(who.unwrap_or_else(|| "xdive".into())), name: Some(name), engine: engine.map(str::to_owned),
            turn_number, turn_actor: actor.filter(|_| turn_number.is_some()).map(|actor| self.canonical_turn_key(actor)),
            voice_requested, mute_actor: actor.map(str::to_owned),
        }
    }

    pub(crate) fn note_surface_voice(&self, actor: &str, engine: &str, voice: &str) {
        if let Some(change) = self.identities.was_heard(actor, engine, voice) {
            if (!change.active || self.computer_rpc().has_active_session())
                && self.identities.was_told(actor, engine, &change)
            {
                self.voice_substitution(actor, change.active);
            }
        }
    }

    pub(crate) fn say_on_output(&self, speaker: &crate::voice::speaks_with::Speaker, words: &str,
        voice: Option<&str>, actor: Option<&str>, volume: f64, silently: bool, target: Option<crate::voice::speaks_with::OutputTarget<'_>>,
        stops: u64, valid: &dyn Fn(bool) -> bool, is_wanted: &dyn Fn() -> bool) -> Spoken {
        let who = actor.map(|actor| self.line_key(actor, &mut None));
        let whose = |engine: &str, usual: Option<&str>| self.voice_of_line(speaker, engine, who.as_deref(), voice, usual);
        let change = RefCell::new(None);
        let heard = |engine: &str, voice: &str| {
            // When another engine stands in, the person hears why.
            change.replace(self.identities.was_heard(who.as_deref().unwrap_or_default(), engine, voice).filter(|_| speaker.engine() == Some(engine)));
        };
        let spoken = speaker.say_as_on(words, &whose, &heard, volume, silently, target, stops, valid, is_wanted);
        if let (true, Some(change), Some(who), Some(engine)) = (spoken.ok, change.take(), who, speaker.engine()) {
            // A return counts even while the app is away. A loss waits until somebody can be told.
            if (!change.active || self.computer_rpc().has_active_session()) && self.identities.was_told(&who, engine, &change) {
                self.voice_substitution(&who, change.active);
            }
        }
        spoken
    }

    /// Who speaks for this AI now, at the speed the person wants from it.
    fn speaker_for(&self, actor: Option<&str>) -> crate::voice::speaks_with::Speaker {
        self.voice_runtime().speaker().with_speed(self.speaking_speed(actor))
    }

    fn speaking_speed(&self, actor: Option<&str>) -> f64 {
        let cfg = crate::voice::fast_reply::read_coordinator_config_at(self.voice_runtime().coordinator_config_path());
        crate::voice::speaks_with::speed_for_actor(&cfg, actor)
    }

    /// Makes the sound of what this AI says next, the way it will ask for it, so its voice begins at once.
    pub(crate) fn makes_line_ready(&self, words: &str, actor: &str, sure: bool) {
        let added = self.chats().key_of(actor).filter(|key| key.starts_with("peer:"));
        let actor = added.as_deref().unwrap_or(actor);
        if !self.voice_runtime().speaks_replies() || self.is_actor_muted(Some(actor)) || crate::said::is_a_dash(words) { return; }
        let (speaker, who) = (self.speaker_for(Some(actor)), self.line_key(actor, &mut None));
        speaker.makes_ready(words, &|engine, usual| self.voice_of_line(&speaker, engine, Some(&who), None, usual), sure);
    }

    pub(crate) fn output_op(&self, op: &str, req: &Value) -> (u16, Value) {
        if matches!(op, "sink_list" | "output_plan") {
            if let Some(inventory) = self.voice_runtime().speaker().local_audio_devices() {
                self.device_sync().sync_local_audio_sinks(&inventory);
            }
        }
        let was_local = matches!(op, "sink_register" | "sink_heartbeat") && self.device_sync().replies_play_on().is_none();
        let result = self.device_sync().output_op(op, req);
        if result.0 == 200 && was_local && self.device_sync().replies_play_on().is_some() {
            self.voice_runtime().leave_this_mac();
            self.broadcast_ws(&json!({"type":"devices.attention_changed","payload":self.device_sync().device_attention_get()}));
        }
        let policy = req.get("user_policy").or(req.get("policy")).unwrap_or(req);
        if result.0 == 200 && (op == "sink_register" || (op == "sink_set_policy" && policy["pinned_by_user"] == true)) {
            let id = result.1["sink_id"].as_str().unwrap_or_default();
            if !id.starts_with("ca:") {
                let action = if op == "sink_register" { "registered" } else { "pinned" };
                let notice = json!({"type":"sink:notice","sink_id":id,"action":action,
                    "message":format!("External output {id} was {action}. It can receive your replies.")}).to_string();
                // App subscribers only. Other people's bound surfaces don't need this notice.
                self.ws_subscribers.lock().unwrap_or_else(|e| e.into_inner())
                    .retain(|sub| sub.surface.is_some() || sub.tx.send(notice.clone()).is_ok());
            }
        }
        result
    }

    pub(crate) fn say_routed(&self, mut prepared: crate::output_router::Prepared, words: &str, voice: Option<&str>, actor: Option<&str>, silently: bool, req: &Value, is_wanted: &dyn Fn() -> bool) -> (Spoken, Vec<Value>) {
        let policy = self.device_sync().output_policy();
        let private = policy.private_speech(req) && !silently;
        prepared.speaker = prepared.speaker.with_speed(self.speaking_speed(actor));
        let voice_requested = prepared.voice_requested;
        let (mut spoken, available) = crate::output_router::deliver(prepared, self, req, words, voice, actor, self.voice_volume(actor), silently, is_wanted);
        if spoken.was_withheld() { return (spoken, available); }
        if voice_requested && !silently {
            let silence = self.surfaces_party().speech_silence(true)
                .or_else(|| match spoken.audio.error_code.as_deref() {
                    Some("voice_locked") => Some(("voice_locked", "Replies are silent while xDive is locked")),
                    Some("zero_volume") => Some(("zero_volume", "Your reply is silent because xDive's volume is zero")),
                    Some("macos_output_unavailable") => Some(("macos_output_unavailable", spoken.audio.error.as_deref().unwrap_or("The macOS output is unavailable"))),
                    _ => None,
                });
            if let Some(silence) = silence {
                self.explain_speech_silence(Some(silence));
            } else {
                let audio = &spoken.audio;
                let heard = spoken.ok && (audio.dispatched || audio.legacy_server
                    || crate::voice::private_replies::was_heard(&policy.audibility_gate, audio));
                let stopped = matches!(audio.interrupted_by.as_deref(), Some("user_stop" | "device_handoff"))
                    || (audio.stopped_early && audio.interrupted_by.is_none());
                if heard {
                    self.explain_speech_silence(None);
                } else if !private && !words.trim().is_empty() && !stopped
                    && !audio.dispatched && audio.held_reply_id.is_none()
                    && !spoken.has_news()
                    && audio.error_code.as_deref() != Some(crate::output_router::DEVICE_AWAY)
                {
                    let code = if audio.error_code.as_deref() == Some("selected_output_unavailable") {
                        "selected_output_unavailable"
                    } else {
                        "speech_not_heard"
                    };
                    let reason = crate::voice::private_replies::why_waiting(&policy.audibility_gate, &spoken);
                    let message = format!("I couldn't say my reply out loud. {reason}");
                    self.explain_speech_silence(Some((code, &message)));
                }
            }
        }
        if private && !words.trim().is_empty() && crate::voice::private_replies::should_keep(&policy.audibility_gate, &spoken) {
            if !is_wanted() { return (Spoken::unwanted(), available); }
            let reason = crate::voice::private_replies::why_waiting(&policy.audibility_gate, &spoken);
            let name = actor.and_then(|actor| self.called(actor));
            if let Some(id) = self.private_replies.keep(words, voice, actor, name.as_deref(), &reason) {
                spoken.audio.held_reply_id = Some(id);
                spoken.audio.error_code = Some("private_reply_waiting".into());
                let why = format!("Your private reply is waiting. {reason} Open notifications on your Mac to read it or hear it there.");
                spoken.audio.error = Some(why.clone());
                self.explain_speech_silence(Some(("private_reply_waiting", &why)));
                spoken.why = Some(why);
                // The event carries neither text nor a playback token.
                let update = json!({"type":"private_replies_changed"}).to_string();
                self.ws_subscribers.lock().unwrap_or_else(|e| e.into_inner())
                    .retain(|sub| sub.surface.is_some() || sub.tx.send(update.clone()).is_ok());
            }
        }
        if let (Some(crate::output_router::DEVICE_AWAY), Some(why)) = (spoken.audio.error_code.as_deref(), &spoken.audio.error) {
            self.tell_replies_are_elsewhere(&self.device_sync().told_elsewhere, why);
        }
        (spoken.shown(self.computer_rpc()), available)
    }

    /// Only parts with zero recipients can return to this Mac. A lost acknowledgement
    /// after dispatch never authorizes a second playback.
    pub(crate) fn resume_waiting_speech(&self) {
        let store = self.device_sync();
        if !store.has_unsent_speech() || self.surfaces_party().speech_silence(true).is_some() { return }
        let req = Value::Null;
        let mut prepared = crate::output_router::prepare(self, &req, false, true);
        if prepared.plan.elsewhere.is_some() || prepared.plan.pinned
            || (prepared.plan.mac_default_only && prepared.plan.candidates.is_empty())
            || prepared.plan.candidates.iter().any(|c| c.sink.transport.kind != "coreaudio_uid"
                || (c.sink.telemetry["is_virtual_capture"] == true && c.sink.telemetry["is_os_default"] != true)) { return }
        let Some((part, actor)) = store.claim_unsent_speech(prepared.plan.attention_seq,
            &|part| self.speech_part_is_stale(part),
            &|part| self.kept_speech_silence(part).is_none()) else { return };
        prepared.voice_requested = part.voice_requested;
        let req = json!({"turn_number": part.turn_number});
        let voice = (!part.voice.is_empty()).then_some(part.voice.as_str());
        let actor = actor.as_deref();
        let _ = self.say_routed(prepared, &part.text, voice, actor, false, &req, &|| !self.speech_part_is_stale(&part));
    }

    /// Once for each time the person picked that device, and not with every line.
    pub(crate) fn tell_replies_are_elsewhere(&self, told: &AtomicU64, why: &str) {
        let seq = self.device_sync().attention_seq();
        if told.swap(seq, Ordering::AcqRel) != seq {
            self.broadcast_ws(&json!({ "type": "voice:problem", "message": format!("{why}. You can change that in Settings > Sharing.") }));
        }
    }

    pub fn is_actor_muted(&self, actor_id: Option<&str>) -> bool {
        let Some(target) = actor_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return false;
        };
        let path = self.data_dir_resolved().join("muted-actors.json");
        fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| v.get("muted").and_then(|m| m.as_array()).cloned())
            .map(|arr| {
                arr.iter()
                    .filter_map(|x| x.as_str())
                    .any(|m| m.eq_ignore_ascii_case(target))
            })
            .unwrap_or(false)
    }

    pub fn kick_actor(&self, req: &Map<String, Value>) -> Value {
        let req_keys = crate::hub_ops::kicked_req_keys(req, None);
        if req_keys.is_empty() {
            return json!({
                "ok": false,
                "error": "kick requires actor_id, client, name, or thread_id",
            });
        }
        let primary_id = ["actor_id", "id", "client", "name", "thread_id", "session_id"]
            .iter()
            .find_map(|field| {
                req.get(*field)
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            })
            .unwrap_or(&req_keys[0])
            .to_string();

        let mut all_keys: HashSet<String> = req_keys.into_iter().collect();
        let mut evicted_listeners: Vec<String> = Vec::new();
        let mut evicted_handles: Vec<ActivePresentHandle> = Vec::new();
        let mut removed = false;
        let (sorted_keys, persisted_snapshot, out) = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            // Expand match set across all live listeners matching any target key.
            let mut changed = true;
            while changed {
                changed = false;
                for (lid, l) in &guard.listeners {
                    if evicted_listeners.contains(lid) {
                        continue;
                    }
                    let lkeys = self.listener_kick_keys(l);
                    let called = l.given.as_ref().is_some_and(|name| all_keys.contains(&name.to_ascii_lowercase()));
                    let chat = self.chats.key_of(&l.client);
                    if called || chat.as_ref().is_some_and(|key| all_keys.contains(key)) || lkeys.iter().any(|k| all_keys.contains(k)) {
                        evicted_listeners.push(lid.clone());
                        // All its connections go, not only this one.
                        if chat.is_some_and(|key| all_keys.insert(key)) {
                            changed = true;
                        }
                        for k in lkeys {
                            if all_keys.insert(k) {
                                changed = true;
                            }
                        }
                    }
                }
            }
            for lid in &evicted_listeners {
                if guard.listeners.remove(lid).is_some() {
                    removed = true;
                }
            }
            // A chat that would stay goes, too.
            let is_it = |peer: &&SpawnedPeer| {
                (peer.session_id.is_some() || peer.harness_kind == "turn")
                    && Self::row_kick_keys(&peer.to_actor_row(false)).iter().any(|key| all_keys.contains(key))
            };
            let stays: Vec<String> = guard.spawned_peers.values().filter(is_it).map(|peer| peer.id.clone()).collect();
            for id in stays {
                guard.spawned_peers.remove(&id);
                self.identities.delete_spawned_peer(&id);
                removed = true;
            }

            if self.unpick(&mut guard, |one| one.is_one_of(&all_keys)) {
                removed = true;
            }

            // Collect and mark active present socket handles for immediate disconnect.
            let mut remaining_handles = Vec::with_capacity(guard.active_presents.len());
            for handle in guard.active_presents.drain(..) {
                if handle.keys.iter().any(|k| all_keys.contains(k)) {
                    handle.kicked.store(true, Ordering::Release);
                    for k in &handle.keys {
                        all_keys.insert(k.clone());
                    }
                    evicted_handles.push(handle);
                } else {
                    remaining_handles.push(handle);
                }
            }
            guard.active_presents = remaining_handles;

            // Merge with any overlapping existing kicked entries so records stay deduplicated.
            let mut retained_entries = Vec::with_capacity(guard.kicked_actors.len());
            for existing in guard.kicked_actors.drain(..) {
                if crate::hub_ops::kicked_entry_matches_keys(&existing, &all_keys) {
                    if let Some(arr) = existing.get("keys").and_then(|v| v.as_array()) {
                        for kv in arr {
                            if let Some(s) = kv.as_str() {
                                for k in crate::hub_ops::normalize_kick_key(s) {
                                    all_keys.insert(k);
                                }
                            }
                        }
                    }
                } else {
                    retained_entries.push(existing);
                }
            }
            let out = all_keys.clone();
            let is_chat = |key: &String| !key.starts_with("seat:");
            let mut sorted_keys: Vec<String> = all_keys.into_iter().filter(is_chat).collect();
            sorted_keys.sort();
            retained_entries.push(json!({
                "actor_id": Some(&primary_id).filter(|id| is_chat(id)).or(evicted_listeners.first()),
                "keys": sorted_keys,
                "kicked_at": now_iso_utc(),
            }));
            guard.kicked_actors = retained_entries;
            (sorted_keys, guard.kicked_actors.clone(), out)
        };
        removed |= self.unpin(|key| crate::hub_ops::normalize_kick_key(key).iter().any(|key| out.contains(key)));

        let disconnected_sockets = evicted_handles.len();
        #[cfg(unix)]
        for handle in evicted_handles {
            if let Some(stream) = handle.stream {
                let _ = stream.shutdown(std::net::Shutdown::Both);
            }
        }
        #[cfg(not(unix))]
        drop(evicted_handles);

        if let Ok(_io) = self.rules_io_lock.lock() {
            let _ = crate::hub_ops::kicked_actors_save_file(
                &self.kicked_actors_path(),
                &persisted_snapshot,
            );
        }
        self.invalidate_discovered_actors_cache();
        self.broadcast_ws(&json!({
            "type": "actor:kicked",
            "actor_id": primary_id,
            "keys": sorted_keys,
            "disconnected_sockets": disconnected_sockets,
        }));

        json!({
            "ok": true,
            "actor_id": primary_id,
            "kicked": true,
            "left": true,
            "removed": removed || disconnected_sockets > 0,
            "disconnected_sockets": disconnected_sockets,
            "blocked_keys": sorted_keys,
        })
    }

    pub fn unkick_actor(&self, req: &Map<String, Value>) -> Value {
        let req_keys = crate::hub_ops::kicked_req_keys(req, None);
        if req_keys.is_empty() {
            return json!({
                "ok": false,
                "error": "unkick/reinvite requires actor_id, client, name, or thread_id",
            });
        }
        let primary_id = ["actor_id", "id", "client", "name", "thread_id", "session_id"]
            .iter()
            .find_map(|field| {
                req.get(*field)
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            })
            .unwrap_or(&req_keys[0])
            .to_string();
        let key_set: HashSet<String> = req_keys.into_iter().collect();

        let (removed_count, persisted_snapshot) = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            let before = guard.kicked_actors.len();
            guard
                .kicked_actors
                .retain(|entry| !crate::hub_ops::kicked_entry_matches_keys(entry, &key_set));
            let removed = before.saturating_sub(guard.kicked_actors.len());
            (removed, guard.kicked_actors.clone())
        };

        if removed_count > 0 {
            if let Ok(_io) = self.rules_io_lock.lock() {
                let _ = crate::hub_ops::kicked_actors_save_file(
                    &self.kicked_actors_path(),
                    &persisted_snapshot,
                );
            }
            self.invalidate_discovered_actors_cache();
            self.broadcast_ws(&json!({
                "type": "actor:unkicked",
                "actor_id": primary_id,
                "removed": removed_count,
            }));
        }

        json!({
            "ok": true,
            "actor_id": primary_id,
            "kicked": false,
            "unkicked": true,
            "removed": removed_count > 0,
            "removed_count": removed_count,
        })
    }

    pub fn actor_leave(&self, actor_id: &str) -> Value {
        let trimmed = actor_id.trim();
        if trimmed.is_empty() {
            return json!({ "ok": false, "error": "actor_leave requires actor_id" });
        }
        let mut req = Map::new();
        req.insert("actor_id".to_string(), Value::String(trimmed.to_string()));
        self.kick_actor(&req)
    }

    pub fn ai_desktops_enabled(&self) -> bool {
        crate::computer_rpc::desks::are_on_in(&self.data_dir_resolved())
    }

    pub fn save_capabilities_preferences(&self, req: &Map<String, Value>) -> Value {
        use std::os::unix::fs::OpenOptionsExt;
        use std::os::unix::io::AsRawFd;

        static CAPABILITIES_SETTINGS_LOCK: std::sync::OnceLock<Mutex<()>> = std::sync::OnceLock::new();
        struct FlockGuard(fs::File);
        impl Drop for FlockGuard {
            fn drop(&mut self) {
                unsafe {
                    libc::flock(self.0.as_raw_fd(), libc::LOCK_UN);
                }
            }
        }

        let _process_guard = CAPABILITIES_SETTINGS_LOCK
            .get_or_init(|| Mutex::new(()))
            .lock()
            .unwrap_or_else(|e| e.into_inner());

        let data_dir = self.data_dir_resolved();
        let path = data_dir.join(crate::memory_store::DEFAULT_CAPABILITIES_SETTINGS_FILENAME);
        if let Err(e) = fs::create_dir_all(&data_dir) {
            return json!({ "ok": false, "error": format!("failed to create settings directory {}: {e}", data_dir.display()) });
        }

        let lock_path = data_dir.join(format!("{}.lock", crate::memory_store::DEFAULT_CAPABILITIES_SETTINGS_FILENAME));
        let lock_file = match fs::OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .mode(0o600)
            .open(&lock_path)
        {
            Ok(f) => f,
            Err(e) => {
                return json!({ "ok": false, "error": format!("failed to open settings lock {}: {e}", lock_path.display()) });
            }
        };
        loop {
            let rc = unsafe { libc::flock(lock_file.as_raw_fd(), libc::LOCK_EX) };
            if rc == 0 {
                break;
            }
            let err = std::io::Error::last_os_error();
            if err.kind() != std::io::ErrorKind::Interrupted {
                return json!({ "ok": false, "error": format!("failed to lock settings file {}: {err}", lock_path.display()) });
            }
        }
        let _flock_guard = FlockGuard(lock_file);

        // A save must preserve unknown keys and leave damaged preferences untouched.
        let mut doc = match fs::read(&path) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound
                && fs::symlink_metadata(&path).is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound) =>
            {
                Map::new()
            }
            Err(e) => {
                return json!({ "ok": false, "error": format!("failed to read settings {}: {e}", path.display()) });
            }
            Ok(bytes) => match serde_json::from_slice::<Value>(&bytes) {
                Ok(Value::Object(doc)) => doc,
                Ok(_) => {
                    return json!({ "ok": false, "error": format!("expected a JSON object in {}", path.display()) });
                }
                Err(e) => {
                    return json!({ "ok": false, "error": format!("failed to parse settings {}: {e}", path.display()) });
                }
            },
        };
        for key in [
            "livestream_camera_quiet_mode",
            "long_horizon_fts5_enabled",
            "remember_quiet_turns",
            "coordinator_voice_engine_id",
            crate::computer_rpc::desks::AI_DESKTOPS_SETTING_KEY,
            crate::lists::arrive::SORTED_BY,
        ] {
            if let Some(v) = req.get(key) {
                doc.insert(key.to_string(), v.clone());
            }
        }
        let text = match serde_json::to_string_pretty(&Value::Object(doc.clone())) {
            Ok(t) => t,
            Err(e) => {
                return json!({ "ok": false, "error": format!("failed to serialize capabilities settings: {e}") });
            }
        };
        if let Err(e) = crate::harness_attach::atomic_write_text(&path, &text, 0o600) {
            return json!({ "ok": false, "error": format!("failed to save capabilities settings: {e}") });
        }
        json!({ "ok": true, "preferences": Value::Object(doc) })
    }

    pub fn space_layer_control_op(&self, op: &str, req: &Map<String, Value>) -> Value {
        let dir = self.data_dir_resolved();
        let _ = fs::create_dir_all(&dir);
        match op {
            "space_layer_publish" => {
                if let Some(item) = req.get("item").and_then(|v| v.as_object()) {
                    let item_id = item
                        .get("item_id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("layer-item")
                        .to_string();
                    let layer_id = item
                        .get("layer_id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("default")
                        .to_string();
                    let path = dir.join("space-layers.json");
                    let mut store: Map<String, Value> = fs::read_to_string(&path)
                        .ok()
                        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
                        .and_then(|v| v.as_object().cloned())
                        .unwrap_or_default();
                    store.insert(item_id.clone(), Value::Object(item.clone()));
                    if let Ok(text) = serde_json::to_string_pretty(&Value::Object(store)) {
                        let _ = fs::write(&path, text);
                    }
                    return json!({
                        "ok": true,
                        "published": true,
                        "item_id": item_id,
                        "layer_id": layer_id,
                    });
                }
                json!({ "ok": true, "published": false })
            }
            "space_layer_grant" | "space_layer_revoke" => {
                let path = dir.join("space-layer-grants.json");
                let mut grants: Map<String, Value> = fs::read_to_string(&path)
                    .ok()
                    .and_then(|s| serde_json::from_str::<Value>(&s).ok())
                    .and_then(|v| v.as_object().cloned())
                    .unwrap_or_default();
                let actor = req
                    .get("actor_id")
                    .or_else(|| req.get("grantee_actor_id"))
                    .or_else(|| req.get("requester_actor_id"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("actor:local")
                    .to_string();
                let space_id = req
                    .get("space_id")
                    .and_then(|v| v.as_str())
                    .unwrap_or("default")
                    .to_string();
                let key = format!("{space_id}:{actor}");
                if op == "space_layer_grant" {
                    grants.insert(key, Value::Object(req.clone()));
                } else {
                    grants.remove(&key);
                }
                if let Ok(text) = serde_json::to_string_pretty(&Value::Object(grants)) {
                    let _ = fs::write(&path, text);
                }
                json!({ "ok": true, "op": op, "space_id": space_id, "actor_id": actor })
            }
            "space_layer_sync" => {
                let path = dir.join("space-layers.json");
                let store: Value = fs::read_to_string(&path)
                    .ok()
                    .and_then(|s| serde_json::from_str::<Value>(&s).ok())
                    .unwrap_or_else(|| json!({}));
                json!({ "ok": true, "items": store })
            }
            _ => json!({ "ok": true, "op": op }),
        }
    }

    /// A test's service never looks at the programs of the computer it runs on.
    pub(crate) fn may_look_at_this_computer() -> bool {
        !cfg!(test) && std::env::var("XDIVE_DISABLE_HOST_DISCOVERY").as_deref() != Ok("1")
    }

    /// The names the person likes best for AIs (`~/.xdive/seat-names.json`), and what the people here are called.
    pub(crate) fn names_here(&self) -> Arc<crate::chats::NamesHere> {
        self.chats.names_here(|| self.look_up_names_here())
    }

    /// Whoever has a profile on this computer, and the one who is signed in on it: somebody new has no profile with their name yet.
    fn people_here(&self) -> Vec<String> {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let own = guard.profiles.values().filter(|one| one["actor_kind"] == "human").filter_map(|one| one["display_name"].as_str());
        let signed_in = if Self::may_look_at_this_computer() { crate::platform::who_is_signed_in() } else { None };
        own.map(String::from).chain(signed_in).collect()
    }

    fn look_up_names_here(&self) -> crate::chats::NamesHere {
        let favorite_names: Vec<crate::identities::FavoriteName> = fs::read_to_string(self.data_dir_resolved().join("seat-names.json"))
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| v.get("names").and_then(|n| n.as_array()).cloned())
            .map(|arr| {
                arr.into_iter()
                    .filter_map(|item| {
                        if let Some(s) = item.as_str() {
                            Some(crate::identities::FavoriteName {
                                name: s.trim().to_string(),
                                sex: None,
                            })
                        } else {
                            let name = item.get("name")?.as_str()?.trim().to_string();
                            let sex = item
                                .get("sex")
                                .and_then(|x| x.as_str())
                                .map(|s| s.trim().to_ascii_lowercase())
                                .filter(|s| !s.is_empty());
                            Some(crate::identities::FavoriteName { name, sex })
                        }
                    })
                    .collect()
            })
            .unwrap_or_default();
        (favorite_names, self.people_here())
    }

    /// Who is on this computer, as far as it's known. When it's time xDive looks again on a thread of its own: on a busy computer that
    /// takes a second. Only the very first look is waited for, and the one after something here changed.
    fn discover_local_actors_cached(&self) -> Vec<Value> {
        let anew = {
            let mut cache = self.discovered_actors_cache.lock().unwrap_or_else(|e| e.into_inner());
            let (now, anew) = (Instant::now(), self.discovered_anew.load(Ordering::Acquire));
            match cache.0 {
                Some(until) if now < until || crate::title_resolver::is_under_way(&self.discovering) => return cache.1.clone(),
                Some(_) => {
                    // Said before the look, so that a connection that comes meanwhile can still ask for the next one soon.
                    cache.0 = Some(now + crate::title_resolver::SLOW_BEAT);
                    let known = cache.1.clone();
                    drop(cache);
                    if let Some(state) = self.surfaces_party.owner() {
                        let _ = std::thread::Builder::new().name("xdive-who-is-here".into()).spawn(move || {
                            let _one = state.discovering.lock();
                            state.discover_local_actors(anew);
                        });
                        return known;
                    }
                }
                None => {}
            }
            anew
        };
        self.discover_local_actors(anew)
    }

    /// What a look found, unless something here changed since it began.
    pub(crate) fn keep_discovered(&self, rows: &[Value], anew: u64) {
        let mut cache = self.discovered_actors_cache.lock().unwrap_or_else(|e| e.into_inner());
        if self.discovered_anew.load(Ordering::Acquire) == anew {
            cache.1 = rows.to_vec();
            cache.0.get_or_insert(Instant::now() + crate::title_resolver::SLOW_BEAT);
        }
    }

    fn discover_local_actors(&self, anew: u64) -> Vec<Value> {
        if !Self::may_look_at_this_computer() {
            return Vec::new();
        }
        let Some(ref ad) = self.engines.actor_discovery else {
            return Vec::new();
        };

        let mut roots: Vec<String> = Vec::new();
        if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
            let agy_base = home
                .join(".t3")
                .join("userdata")
                .join("providers")
                .join("antigravity");
            if let Ok(rd) = fs::read_dir(&agy_base) {
                for entry in rd.flatten() {
                    let brain = entry.path().join("antigravity-acp").join("brain");
                    if brain.is_dir() {
                        roots.push(brain.display().to_string());
                    }
                }
            }
            let gemini_brain = home.join(".gemini").join("antigravity").join("brain");
            if gemini_brain.is_dir() {
                roots.push(gemini_brain.display().to_string());
            }
        }
        roots.sort();
        roots.dedup();

        let wall_now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs_f64())
            .unwrap_or(0.0);
        let mono_now = self.monotonic_s();

        self.find_the_apps_they_are_in();

        // The AIs that Antigravity runs, from its folders.
        let mut raw_rows: Vec<Value> = Vec::new();
        if !roots.is_empty() {
            let req = json!({
                "roots": roots,
                "wall_now": wall_now,
                "mono_now": mono_now,
                "active_window_s": 14400.0,
                "working_window_s": 180.0,
                "idle_inline_window_s": 1800.0,
                "idle_drawer_window_s": 14400.0,
                "parent_tail_bytes": 1_048_576,
            });
            if let Ok(resp) = ad.discover_antigravity(&req) {
                if let Some(arr) = resp.get("actors").and_then(|v| v.as_array()) {
                    raw_rows.extend(arr.iter().cloned());
                }
            }
        }

        // An AI at work in a chat program is here too, even when it never connected to xdive.
        let known: HashSet<String> = self
            .connected_chats()
            .into_iter()
            .flat_map(|(_, names)| names.into_values())
            .chain(raw_rows.iter().filter_map(|r| r.get("session_id")?.as_str().map(String::from)))
            .collect();
        for row in self.ais_at_work() {
            let text = |key: &str| row.get(key).and_then(Value::as_str).unwrap_or("");
            let (id, session) = (text("id"), text("session"));
            if id.is_empty() || known.contains(id) || known.contains(session) || text("state") == "finished" {
                continue;
            }
            raw_rows.push(json!({
                "id": format!("session:{id}"),
                "session_id": if session.is_empty() { id } else { session },
                "provider": text("provider"),
                "status": "working",
                "lifecycle": "active",
                "ephemeral": row.get("parent").is_some_and(Value::is_string),
                "source": text("source"),
                "where_map": row.get("known_as"),
            }));
        }

        let likes = self.names_here();
        let live_keys: Vec<String> = raw_rows
            .iter()
            .filter_map(|r| {
                r.get("session_id")
                    .and_then(|v| v.as_str())
                    .map(|sid| format!("session:{sid}"))
                    .or_else(|| r.get("id").and_then(|v| v.as_str()).map(String::from))
            })
            .chain(self.all_who_stay())
            .collect();

        let mut seen_ids: HashSet<String> = HashSet::new();
        let mut discovered: Vec<Value> = Vec::new();
        for row in &raw_rows {
            let Some(obj) = row.as_object() else { continue };
            let id = obj.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
            if id.is_empty() || !seen_ids.insert(id.clone()) {
                continue;
            }
            let session_id_str = obj
                .get("session_id")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty());
            let provider = obj
                .get("provider")
                .and_then(|v| v.as_str())
                .unwrap_or("antigravity")
                .to_string();
            let harness_id = obj
                .get("harness_id")
                .and_then(|v| v.as_str())
                .unwrap_or(&provider)
                .to_string();
            let mut where_map_val = obj.get("where_map").filter(|w| w.is_object()).cloned().unwrap_or_else(|| json!({}));
            if let Some(wm_obj) = where_map_val.as_object_mut() {
                self.enrich_where_with_t3_thread(wm_obj, &id, session_id_str);
            }
            let where_hash: std::collections::HashMap<String, String> = where_map_val
                .as_object()
                .map(|m| {
                    m.iter()
                        .filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_string())))
                        .collect()
                })
                .unwrap_or_default();

            let source = obj.get("source").and_then(Value::as_str).unwrap_or("antigravity");
            let names = crate::chats::names_of_seen(&id, session_id_str, source, where_hash.get("T3CODE_THREAD_ID").map(String::as_str));
            let resolved_title = self
                .title_resolver
                .lookup_title(session_id_str, Some(id.as_str()), Some(&where_hash))
                .map(|rt| rt.title);

            let ident = self.identities.identity_of_chat(
                &names,
                None,
                crate::identities::ResolveIdentityReq {
                    provider: Some(provider.clone()),
                    explicit_name: None,
                    session_title: resolved_title.clone(),
                    favorites: likes.0.clone(),
                    people: likes.1.clone(),
                    live_keys: live_keys.clone(),
                    ..Default::default()
                },
            );

            let (canonical_key, seat_name, avatar_seed, is_pinned) = match ident {
                Ok(i) => (
                    i.canonical_key,
                    i.call_name,
                    Some(i.avatar_seed),
                    i.pinned,
                ),
                Err(_) => (
                    names[0].clone(),
                    obj.get("name").and_then(|v| v.as_str()).unwrap_or(&provider).to_string(),
                    None,
                    false,
                ),
            };

            let status = obj
                .get("status")
                .and_then(|v| v.as_str())
                .unwrap_or("idle")
                .to_string();
            let idle_s = obj
                .get("idle_s")
                .or_else(|| obj.get("recent_activity_age_s"))
                .and_then(|v| v.as_f64())
                .unwrap_or(0.0);
            let mut lifecycle = obj
                .get("lifecycle")
                .and_then(|v| v.as_str())
                .unwrap_or_else(|| {
                    if status == "working" {
                        "active"
                    } else if idle_s <= 1800.0 {
                        "idle_ready"
                    } else if idle_s <= 14400.0 {
                        "dormant"
                    } else {
                        "archived"
                    }
                })
                .to_string();
            if lifecycle != "active"
                && (is_pinned
                    || self.title_resolver.is_open_in_host(&id)
                    || session_id_str
                        .map(|s| self.title_resolver.is_open_in_host(s))
                        .unwrap_or(false))
            {
                lifecycle = "idle_ready".to_string();
            }
            if lifecycle == "archived" {
                continue;
            }
            let ephemeral = obj.get("ephemeral").and_then(|v| v.as_bool()).unwrap_or(false);
            let working_on = obj.get("working_on").cloned().unwrap_or(Value::Null);
            let session_id = obj.get("session_id").cloned().unwrap_or(Value::Null);
            let cwd = obj.get("cwd").cloned().unwrap_or(Value::Null);
            let is_working = status == "working" || lifecycle == "active";
            let on_call = matches!(lifecycle.as_str(), "active" | "idle_ready");
            discovered.push(json!({
                "id": id,
                "client": id,
                "seat_key": canonical_key,
                "canonical_key": canonical_key,
                "name": seat_name,
                "chosen": seat_name,
                "given": seat_name,
                "session_title": resolved_title,
                "avatar_seed": avatar_seed,
                "kind": provider,
                "provider": provider,
                "harness_id": harness_id,
                "harness_kind": "turn",
                "capabilities": ["mailbox", "mcp_attach"],
                "has_stream_slot": false,
                "status": status,
                "lifecycle": lifecycle,
                "idle_s": (idle_s * 100.0).round() / 100.0,
                "ephemeral": ephemeral,
                "on_call": on_call,
                "pinned": is_pinned,
                "speaking": false,
                "present": if is_working { 1 } else { 0 },
                "held": is_working,
                "working_on": working_on,
                "cwd": cwd,
                "where": where_map_val,
                "session_id": session_id,
                "source": source,
            }));
        }

        self.keep_discovered(&discovered, anew);
        discovered
    }
}

impl ServiceState {

    fn pure_active_listener_ids(&self, listeners: &BTreeMap<String, Listener>, now_s: f64) -> HashSet<String> {
        listeners.values().filter(|l| self.is_active_listener(listeners, l, now_s)).map(|l| l.client.clone()).collect()
    }

    fn is_active_listener(&self, listeners: &BTreeMap<String, Listener>, l: &Listener, now_s: f64) -> bool {
        let held = listeners.get(l.base_client()).is_some_and(|base| base.present > 0);
        (now_s - l.active_s) <= self.config.listener_ttl_s || l.waiting > 0 || held
    }

    // ---------------------------------------------------------------- WorkerMailbox / Wake Status

    pub fn set_worker_busy(&self, chat: &str, busy: bool) -> Result<Value, ServiceError> {
        let chat = chat.trim();
        if chat.is_empty() {
            return Err(ServiceError::BadRequest(
                "worker_busy requires chat or client".to_string(),
            ));
        }
        let now_ms = now_unix_ms();
        {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            guard.known_chats.insert(chat.to_string());
        }

        if let Some(wake) = &self.engines.wake_hearing {
            let scoped = self.scoped_chat(chat);
            if let Ok(resp) = wake.mailbox_op(&json!({
                "op": "set_worker_busy",
                "chat": scoped,
                "busy": busy,
                "now_ms": now_ms,
            })) {
                if resp.get("ok") == Some(&Value::Bool(true)) {
                    if let Some(snap) = resp.get("snapshot").cloned() {
                        return Ok(json!({
                            "ok": true,
                            "mailbox": self.unscope_snapshot(snap, chat),
                        }));
                    }
                }
            }
        }

        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        let snap = guard.fallback_mailbox.set_worker_busy(chat, busy, now_ms);
        Ok(json!({
            "ok": true,
            "mailbox": snap,
        }))
    }

    pub fn mark_worker_idle(&self, chat: &str) -> Result<Value, ServiceError> {
        let chat = chat.trim();
        if chat.is_empty() {
            return Err(ServiceError::BadRequest(
                "worker_idle requires chat or client".to_string(),
            ));
        }
        let now_ms = now_unix_ms();
        {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            guard.known_chats.insert(chat.to_string());
        }

        if let Some(wake) = &self.engines.wake_hearing {
            let scoped = self.scoped_chat(chat);
            let _ = wake.mailbox_op(&json!({
                "op": "set_worker_busy",
                "chat": scoped,
                "busy": false,
                "now_ms": now_ms,
            }));
            if let Ok(drain_resp) = wake.mailbox_op(&json!({
                "op": "drain_next_for_idle",
                "chat": scoped,
                "now_ms": now_ms,
            })) {
                if drain_resp.get("ok") == Some(&Value::Bool(true)) {
                    let snap = self.mailbox_state(Some(chat));
                    return Ok(json!({
                        "ok": true,
                        "error": Value::Null,
                        "drained": drain_resp.get("next").cloned().unwrap_or(Value::Null),
                        "mailbox": snap,
                    }));
                }
            }
        }

        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        let (drained, snap) = guard.fallback_mailbox.mark_idle(chat, now_ms);
        Ok(json!({
            "ok": true,
            "error": Value::Null,
            "drained": drained,
            "mailbox": snap,
        }))
    }

    pub fn mailbox_state(&self, chat: Option<&str>) -> Value {
        let now_ms = now_unix_ms();
        if let Some(wake) = &self.engines.wake_hearing {
            if let Some(c) = chat {
                let scoped = self.scoped_chat(c);
                if let Ok(resp) = wake.mailbox_op(&json!({
                    "op": "mailbox_state",
                    "chat": scoped,
                    "now_ms": now_ms,
                })) {
                    if resp.get("ok") == Some(&Value::Bool(true)) {
                        if let Some(st) = resp.get("state").cloned() {
                            return self.unscope_snapshot(st, c);
                        }
                    }
                }
            } else {
                let known: Vec<String> = {
                    let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
                    let mut v: Vec<String> = guard.known_chats.iter().cloned().collect();
                    v.sort();
                    v
                };
                let mut map = Map::new();
                let mut ok = true;
                for c in known {
                    let scoped = self.scoped_chat(&c);
                    match wake.mailbox_op(&json!({
                        "op": "mailbox_state",
                        "chat": scoped,
                        "now_ms": now_ms,
                    })) {
                        Ok(resp) if resp.get("ok") == Some(&Value::Bool(true)) => {
                            if let Some(st) = resp.get("state").cloned() {
                                map.insert(c.clone(), self.unscope_snapshot(st, &c));
                            }
                        }
                        _ => {
                            ok = false;
                            break;
                        }
                    }
                }
                if ok {
                    return Value::Object(map);
                }
            }
        }

        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        guard.fallback_mailbox.state(chat, now_ms)
    }

    pub fn wake_status(&self, chat: Option<&str>) -> Value {
        let actors_val = self.list_actors(None);
        let open_sessions = actors_val
            .get("actors")
            .cloned()
            .unwrap_or_else(|| Value::Array(Vec::new()));
        json!({
            "ok": true,
            "mailbox": self.mailbox_state(chat),
            "active_spawns": crate::wake::list_active_spawns(false),
            "open_sessions": open_sessions,
        })
    }

    /// Direct raw wrapper for `libwake_hearing_engine.dylib` `wake_mailbox_op_json` (with fallback).
    pub fn wake_mailbox_raw(&self, req: &Value) -> Value {
        wake_mailbox_call(&self.engines.wake_hearing, &self.inner, req)
    }

    /// Enriches `where_map` with `T3CODE_THREAD_ID` when a native provider actor (e.g. `agy:<uuid>`,
    /// `claude:<uuid>`, `codex:<uuid>`) is hosted inside a live T3 Code thread, so `wake::route_for`
    /// selects `t3 thread send` and messages appear directly in the T3 Code chat.
    pub fn enrich_where_with_t3_thread(
        &self,
        where_map: &mut Map<String, Value>,
        actor_id: &str,
        session_id: Option<&str>,
    ) {
        if where_map
            .get("T3CODE_THREAD_ID")
            .and_then(|v| v.as_str())
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false)
        {
            return;
        }
        let mut candidates: Vec<String> = Vec::new();
        if !actor_id.trim().is_empty() {
            candidates.push(actor_id.trim().to_string());
        }
        if let Some(sid) = session_id.map(str::trim).filter(|s| !s.is_empty()) {
            candidates.push(sid.to_string());
        }
        for key in ["AGY_CONVERSATION_ID", "CLAUDE_CODE_SESSION_ID", "CODEX_SESSION_ID"] {
            if let Some(val) = where_map
                .get(key)
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                candidates.push(val.to_string());
            }
        }
        for cand in candidates {
            if let Some(t3_tid) = self.title_resolver.t3_thread_id_for(&cand) {
                if crate::wake::is_safe_id(&t3_tid) {
                    where_map.insert("T3CODE_THREAD_ID".to_string(), Value::String(t3_tid));
                    return;
                }
            }
        }
    }

    /// The names by which the program of this row finds its chat again.
    fn where_of(&self, row: &Value, rules: &Value, catalog: &[Value]) -> Map<String, Value> {
        let non_empty = |key: &str| {
            row.get(key)
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
        };
        let sid = non_empty("backing_session_id").or_else(|| non_empty("session_id"));
        let harness = non_empty("backing_harness_id")
            .or_else(|| non_empty("harness_id"))
            .or_else(|| non_empty("kind"));
        let mut where_map = crate::wake::where_for_actor(
            row.get("where"),
            sid,
            harness,
            non_empty("provider"),
            rules,
            catalog,
        );
        self.enrich_where_with_t3_thread(&mut where_map, row["id"].as_str().unwrap_or(""), sid);
        where_map
    }

    fn can_be_woken(&self, row: &Value, rules: &Value, catalog: &[Value]) -> bool {
        crate::wake::resolve_command(&self.where_of(row, rules, catalog), rules, catalog, true, None, None).is_some()
    }

    /// Resolve a target actor ID (or name) to `(actor_id, display_name, where_map, the folder it works in)` across
    /// connected MCP listeners AND discovered local CLI/IDE actors.
    pub fn resolve_actor_where(&self, target: &str) -> (String, String, Map<String, Value>, Option<PathBuf>) {
        let wanted = target.trim();
        let (rules, catalog) = crate::wake::load_runtime_rules_and_catalog(None);
        let actors_val = self.list_actors(None);
        if let Some(arr) = actors_val.get("actors").and_then(|v| v.as_array()) {
            if let Some(row) = crate::chats::who_is(arr, wanted) {
                let id = row.get("id").and_then(|v| v.as_str()).unwrap_or("");
                let name = row.get("name").and_then(|v| v.as_str()).unwrap_or(id);
                let where_map = self.where_of(row, &rules, &catalog);
                return (id.to_string(), name.to_string(), where_map, row["cwd"].as_str().map(PathBuf::from));
            }
        }
        (wanted.to_string(), wanted.to_string(), Map::new(), None)
    }

    /// B-39: Wake or steer one or more target actors by spawning their DATA-resolved CLI command
    /// (`claude --resume`, `codex exec resume`, `agy --conversation`, `t3 thread send`, etc.)
    /// asynchronously on background threads backed by `WorkerMailbox` coalescing.
    pub fn app_notes(&self) -> crate::app_notes::AppNotes {
        crate::app_notes::AppNotes::new(&self.data_dir_resolved())
    }

    /// The person's notes for the app in use, to go with a request; empty when there are none.
    pub fn app_notes_block(&self) -> String {
        self.app_notes().block_for(&self.computer_rpc().apps_in_use())
    }

    pub(crate) fn owner_name(&self) -> Option<String> {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let profile = guard.active_profile_id.as_ref().and_then(|id| guard.profiles.get(id))
            .filter(|p| p["actor_kind"] == "human")
            .or_else(|| guard.profiles.values().find(|p| p["actor_kind"] == "human"))?;
        profile["display_name"].as_str().map(str::to_owned)
    }

    pub(crate) fn words_for_ai(&self, text: &str, modality: &str, speaker: Option<&crate::voice::speaker_gate::Speaker>, aloud: bool) -> String {
        if modality != "voice" { return crate::wake::written_words(text, modality); }
        let heard = json!({ "text": text, "modality": modality, "speaker": speaker, "answers_aloud": aloud, "heard_at": now_iso_utc() });
        let (rules, _) = crate::wake::load_runtime_rules_and_catalog(None);
        let message = crate::wake::format_wake_message(&heard, "", Some(false), None, None, None, &rules, None);
        message["message"].as_str().unwrap_or(text).to_string()
    }

    /// Whoever listens gets the same line as a chat that wakes later.
    pub fn tell(&self, text: &str, targets: &[String], modality: Option<&str>) -> Vec<Value> {
        self.tell_among(text, targets, modality.unwrap_or("text"), modality.is_some(), &self.room_keys(targets), None)
    }

    pub(crate) fn tell_among(&self, text: &str, targets: &[String], modality: &str, wakes: bool, among: &[String],
        speaker: Option<&crate::voice::speaker_gate::Speaker>) -> Vec<Value> {
        self.tell_among_at(text, targets, modality, wakes, among, speaker, self.current_turn_number())
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn tell_among_at(
        &self,
        text: &str,
        targets: &[String],
        modality: &str,
        wakes: bool,
        among: &[String],
        speaker: Option<&crate::voice::speaker_gate::Speaker>,
        started_at_turn: u64,
    ) -> Vec<Value> {
        let bare = text;
        let text = format!("{text}{}{}", crate::wake::how_to_see_it(text), self.app_notes_block());
        let line = self.words_for_ai(&text, modality, speaker, modality == "voice" && self.voice_runtime().speaks_replies());
        if targets.is_empty() {
            self.enqueue_heard_line_with_turn(&line, targets, started_at_turn);
            return Vec::new();
        }
        let mut told = Vec::new();
        for target in targets {
            self.tells_in_room(target, among);
            let mut words = line.clone();
            let key = self.line_key(target, &mut None);
            // Its quick half answers out loud, so what that hands on to its chat doesn't ask for it a second time.
            let is_taken = || match modality {
                "voice" => self.quick_half_takes(target, bare, &line, || self.words_for_ai(&text, modality, speaker, false)),
                "text" | "typed" => self.quick_half_reads(target, bare, &line),
                _ => false,
            };
            if wakes && !self.voice_runtime().listens_now(&key) && is_taken() {
                told.push(json!({ "actor_id": target, "mode": "answers_at_once" }));
                continue;
            }
            if matches!(modality, "voice" | "text" | "typed") {
                self.room().add_notice(&key, &mut words);
                if wakes { self.add_untold(&key, &mut words); }
            }
            let who = std::slice::from_ref(target);
            let listening = !self.voice_runtime()
                .enqueue_heard_line_at(&words, std::slice::from_ref(&key), started_at_turn).is_empty();
            if !wakes { continue; }
            if listening {
                let mut receipt = json!({ "actor_id": target, "mode": "heard" });
                // A named target can change hands before the dispatch is pruned.
                if self.exact_turn_key(target) != key.to_ascii_lowercase() {
                    receipt["canonical_key"] = json!(key);
                }
                told.push(receipt);
            } else {
                let (rules, catalog) = crate::wake::load_runtime_rules_and_catalog(None);
                told.extend(self.dispatch_with_rules_at(who, &words, modality, rules, catalog, started_at_turn));
            }
        }
        told
    }

    /// Queues what the person said for the AIs that listen. Whom it is for is decided here and once, by the lasting key of
    /// their chat: by the time somebody listens, a name or a connection can be another's. Back come those that listen now.
    pub fn enqueue_heard_line(&self, text: &str, targets: &[String]) -> Vec<String> {
        self.enqueue_heard_line_with_turn(text, targets, self.current_turn_number())
    }

    /// Same as `enqueue_heard_line`, tagging the queued utterance with the caller's explicit `started_at_turn`
    /// so concurrent user turns can never overwrite an earlier turn's turn number.
    pub fn enqueue_heard_line_with_turn(&self, text: &str, targets: &[String], started_at_turn: u64) -> Vec<String> {
        let mut listed: Option<Value> = None;
        let keys: Vec<String> = targets.iter().map(|who| self.line_key(who, &mut listed)).collect();
        let mut each = keys.clone();
        each.sort();
        each.dedup();
        let have_it = self.voice_runtime().enqueue_heard_line_at(text, &each, started_at_turn);
        targets.iter().zip(keys).filter(|(_, key)| have_it.contains(key)).map(|(who, _)| who.clone()).collect()
    }

    /// What stands on a line for this AI: the lasting key of its chat.
    pub(crate) fn line_key(&self, who: &str, listed: &mut Option<Value>) -> String {
        let key = self.chats().key_of(who).or_else(|| {
            let rows = listed.get_or_insert_with(|| self.list_actors(None))["actors"].as_array()?;
            Some(crate::chats::who_is(rows, who)?["canonical_key"].as_str()?.to_string())
        });
        let known = || [who.to_string(), format!("client:{who}")].iter().find_map(|name| self.identities().resolve_alias(name));
        key.or_else(known).unwrap_or_else(|| crate::chats::only_a_name(who))
    }

    /// Who an AI is, with the name of its chat: one that is connected, was only seen at work, or has left.
    pub(crate) fn who(&self, client: &str) -> Option<crate::identities::PeerIdentity> {
        self.identities.get_identity(&self.line_key(client, &mut None))
    }

    /// What a woken chat answered in writing stands beside its cursor, and with "Speak replies" on its first sentences are spoken
    /// (`answers` in `wake.json`). One that said something out loud itself since it was woken has answered already.
    fn say_its_answer(self: &Arc<Self>, actor_id: &str, answer: &str, went_wrong: Option<&str>, woken_ms: i64, started_at_turn: u64, rules: &Value, voice_requested: bool) {
        self.clear_spoken_turn(actor_id, started_at_turn);
        if crate::said::is_a_dash(answer) {
            return self.kept_quiet(actor_id);
        }
        if self.is_actor_kicked(actor_id) {
            return;
        }
        if self.chats.spoke_since(&self.line_key(actor_id, &mut None), woken_ms) || self.quick_half_tells(actor_id, answer, went_wrong, rules, voice_requested) {
            return;
        }
        let Some((actor, aloud)) = self.shows_answer(actor_id, answer, started_at_turn, rules, voice_requested) else { return };
        let state = Arc::clone(self);
        // Speaking takes a while, and what the person writes meanwhile doesn't wait for it.
        // Re-check staleness right before playing speech so stale-turn suppression applies ONLY to audio.
        let _ = std::thread::Builder::new()
            .name("xdive-say-answer".to_string())
            .spawn(move || {
                if started_at_turn > 0 && state.has_newer_words(&actor, started_at_turn) {
                    return;
                }
                state.says_in_turn(&aloud, &actor, started_at_turn, voice_requested);
            });
    }

    /// The whole answer stands beside its cursor, also when it has been told something newer meanwhile. Gives back who says what of it.
    fn shows_answer(&self, actor_id: &str, answer: &str, started_at_turn: u64, rules: &Value, voice_requested: bool) -> Option<(String, String)> {
        let added = self.chats().key_of(actor_id).filter(|key| key.starts_with("peer:"));
        let effective_actor = added.as_deref().unwrap_or(actor_id);
        if self.is_actor_muted(Some(effective_actor)) {
            return None;
        }
        let speaker_name = self
            .who(effective_actor)
            .map(|w| w.call_name)
            .or_else(|| self.who_stays(effective_actor).map(|peer| peer.name))
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| {
                if matches!(effective_actor, "" | "client") {
                    "Peer".to_string()
                } else {
                    effective_actor.to_string()
                }
            });
        let most = rules["answers"]["spoken_letters"].as_u64().unwrap_or(240) as usize;
        let is_late_now = started_at_turn > 0 && self.has_newer_words(effective_actor, started_at_turn);
        let can_speak = self.voice_runtime().speaks_replies();
        if voice_requested && !can_speak && !is_late_now {
            self.explain_speech_silence(Some(("speak_replies_off", "Speak replies is off in xDive's voice settings")));
        }
        let spoken = if can_speak && !is_late_now {
            crate::wake::first_sentences(answer, most)
        } else {
            ""
        };
        let aloud = crate::voice::fast_reply::sanitize_spoken_reply(spoken);

        // Written answers are published before waiting for the playback turn.
        let audience = self.device_sync().output_plan(&Value::Null).desk_audience;
        if !effective_actor.is_empty() {
            let room_words = if aloud.is_empty() { crate::wake::first_sentences(answer, most) } else { &aloud };
            self.spoke_in_room(effective_actor, &speaker_name, room_words);
        }
        crate::voice::fast_reply::show_reply_to(self, effective_actor, &speaker_name, answer, None, &audience);

        (!aloud.is_empty()).then(|| (effective_actor.to_string(), aloud))
    }

    /// The whole answer stands beside its cursor, and its first sentences are said. It takes as long as saying them. When it isn't `aloud`,
    /// they can still read it, and nobody talks over what they are at now.
    pub(crate) fn says_answer(&self, actor_id: &str, answer: &str, started_at_turn: u64, rules: &Value, aloud: bool, voice_requested: bool) {
        if let Some((actor, words)) = self.shows_answer(actor_id, answer, started_at_turn, rules, voice_requested).filter(|_| aloud) {
            self.says_in_turn(&words, &actor, started_at_turn, voice_requested);
        }
    }

    /// Says these words of an answer when it's its turn, unless they have told it something newer by then.
    fn says_in_turn(&self, words: &str, actor: &str, started_at_turn: u64, voice_requested: bool) {
        let turn = if started_at_turn == 0 { self.current_turn_number() } else { started_at_turn };
        let is_wanted = || !self.has_newer_words(actor, turn);
        let _ = self.say_reply_if(words, None, Some(actor), false, voice_requested, turn, &is_wanted);
    }

    pub fn dispatch_wake_or_steer(
        &self,
        targets: &[String],
        text: &str,
        modality: &str,
    ) -> Vec<Value> {
        let (rules, catalog) = crate::wake::load_runtime_rules_and_catalog(None);
        let words = self.words_for_ai(text, modality, None, modality == "voice" && self.voice_runtime().speaks_replies());
        self.dispatch_with_rules(targets, &words, modality, rules, catalog)
    }

    pub(crate) fn dispatch_with_rules(
        &self, targets: &[String], text: &str, modality: &str, rules: Value, catalog: Vec<Value>,
    ) -> Vec<Value> {
        self.dispatch_with_rules_at(targets, text, modality, rules, catalog, self.current_turn_number())
    }

    pub(crate) fn dispatch_with_rules_at(
        &self, targets: &[String], text: &str, modality: &str, rules: Value, catalog: Vec<Value>,
        started_at_turn: u64,
    ) -> Vec<Value> {
        let run_limit = crate::wake::run_limit(&rules, false);
        let sp = crate::wake::search_path(None, &rules);
        let mut receipts: Vec<Value> = Vec::new();

        for raw_target in targets {
            if self.is_actor_kicked(raw_target) {
                receipts.push(json!({
                    "actor_id": raw_target,
                    "mode": "skipped_kicked",
                    "kicked": true,
                    "reason": "kicked",
                }));
                continue;
            }
            let (actor_id, display_name, mut where_map, folder) = self.resolve_actor_where(raw_target);
            let mut post_keys = vec![actor_id.clone(), display_name.clone()];
            for field in ["thread_id", "session_id", "client", "id"] {
                if let Some(s) = where_map.get(field).and_then(|v| v.as_str()) {
                    post_keys.push(s.to_string());
                }
            }
            if {
                let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
                crate::hub_ops::is_kicked_by_keys(&guard.kicked_actors, &post_keys)
            } {
                receipts.push(json!({
                    "actor_id": actor_id,
                    "mode": "skipped_kicked",
                    "kicked": true,
                    "reason": "kicked",
                }));
                continue;
            }
            let peer = self.who_stays(&actor_id);
            let mut own = None;
            let mut harness = None;
            let mut argv = crate::wake::resolve_command(&where_map, &rules, &catalog, true, None, None);
            if where_map.is_empty() {
                let Some(peer) = &peer else {
                    receipts.push(json!({ "actor_id": actor_id, "mode": "inbox_only", "reason": "no_where_route" }));
                    continue;
                };
                let adapter = peer.adapter_id.as_deref().unwrap_or(&peer.provider);
                own = peer.adapter_id.as_deref().and_then(|id| self.own_adapter(id));
                let own_command = own.as_ref().and_then(|a| a["command"].as_str()).map(split_command).filter(|words| !words.is_empty());
                let is_own = own_command.is_some();
                let mut effective_harness = adapter.to_string();
                let voice = peer.voice_transport_id.as_deref().unwrap_or(adapter);
                let engine = self.voice_runtime.voice_for_delivery(voice);
                let connected = self.peer_streams.lock().ok()
                    .and_then(|g| g.get(&peer.id).and_then(|slot| slot.current_transport()));
                if !is_own && (peer.backing_harness_id.is_some() || engine.is_some() ||
                        peer.voice_transport_id.is_some() || connected.is_some()) {
                    let accepts_text = connected.as_ref().map(|t| t.descriptor().session_policy.supports_text_turns)
                        .or_else(|| engine.as_ref()?.get("supports_text_turns")?.as_bool());
                    if peer.backing_harness_id.is_some() || accepts_text == Some(false) {
                        effective_harness = self.resolve_backing_harness_for_voice_peer(peer);
                        if let Some(bsid) = peer
                            .backing_session_id
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .or_else(|| peer.session_id.as_deref().map(str::trim).filter(|s| !s.is_empty()))
                        {
                            where_map = crate::wake::where_for_actor(
                                None,
                                Some(bsid),
                                Some(&effective_harness),
                                None,
                                &rules,
                                &catalog,
                            );
                        }
                    } else {
                        if let Some(transport) = connected {
                            let elsewhere = self.device_sync().replies_play_on().is_some();
                            if !elsewhere {
                                self.record_actor_turn_number(&peer.id, started_at_turn);
                            }
                            let delivered = !elsewhere && transport.send_text(text).is_ok();
                            if !elsewhere && !delivered {
                                self.complete_actor_turn_number(&peer.id, started_at_turn);
                            }
                            let mut receipt = json!({
                                "actor_id": peer.id,
                                "mode": "live_ws_stream",
                                "handled_by": "peer_streams",
                                "delivered": delivered,
                                "turn_number": started_at_turn,
                            });
                            if elsewhere { receipt["reason"] = json!("replies_elsewhere"); }
                            receipts.push(receipt);
                            continue;
                        }
                        receipts.push(json!({
                            "actor_id": peer.id,
                            "mode": "setup_required",
                            "reason": if peer.endpoint_url.is_some() {
                                "stream_endpoint_unreachable"
                            } else {
                                "no_live_stream_endpoint"
                            },
                        }));
                        continue;
                    }
                }

                argv = if !where_map.is_empty() {
                    harness = Some(effective_harness.clone());
                    crate::wake::resolve_command(&where_map, &rules, &catalog, true, None, None)
                } else if let Some(mut words) = own_command {
                    Self::resolve_binary_path(&words[0], Some(&sp)).map(|bin| {
                        words[0] = bin.to_string_lossy().into_owned();
                        let values = HashMap::from([
                            ("project".to_string(), peer.workdir.clone().unwrap_or_else(|| ".".into())),
                            ("title".to_string(), peer.name.clone()),
                        ]);
                        crate::wake::interpolate_argv(&words, &values, true)
                    })
                } else {
                    own = None;
                    harness = Some(effective_harness.clone());
                    crate::wake::resolve_spawn_command(&rules, &catalog, peer.workdir.as_deref(), Some(&peer.name), Some(&effective_harness), None, None, None, None, None)
                };
                if argv.is_none() {
                    receipts.push(json!({
                        "actor_id": peer.id, "mode": "setup_required",
                        "reason": if is_own { "binary_not_found" } else { "no_command" },
                        "backing_harness_id": effective_harness,
                        "turn_number": started_at_turn,
                    }));
                    continue;
                }
            }
            let Some(argv) = argv else {
                receipts.push(json!({
                    "actor_id": actor_id,
                    "mode": "inbox_only",
                    "reason": "binary_not_found",
                    "backing_harness_id": peer.as_ref().and_then(|p| p.backing_harness_id.clone()),
                    "backing_session_id": peer.as_ref().and_then(|p| p.backing_session_id.clone()),
                }));
                continue;
            };
            let route = crate::wake::route_for(&where_map, &rules, &catalog, true, None, None);
            let steer_opt = crate::wake::resolve_other_command("steer", &where_map, &rules, &catalog, None, None);
            let mut anew = peer.as_ref().and_then(|_| crate::wake::resolve_other_command("anew", &where_map, &rules, &catalog, None, None));

            let words = text.to_string();
            let voice_requested = modality == "voice";
            let ok_codes: Vec<i32> = route
                .as_ref()
                .and_then(|r| r.get("ok_exit_codes"))
                .and_then(|v| v.as_array())
                .map(|arr| arr.iter().filter_map(|x| x.as_i64().map(|n| n as i32)).collect())
                .filter(|v: &Vec<i32>| !v.is_empty())
                .unwrap_or_else(|| vec![0]);
            let blocks_until_complete = route
                .as_ref()
                .and_then(|r| r.get("blocks_until_turn_complete"))
                .and_then(|v| v.as_bool())
                .unwrap_or(true);

            // One that xdive starts has a new connection for each turn, and is still one chat: what is said to it waits for its turn.
            let key_bg = self.line_key(&actor_id, &mut None);
            self.record_actor_turn_number(&actor_id, started_at_turn);
            self.record_actor_turn_number(&key_bg, started_at_turn);
            let scoped = self.scoped_chat(&key_bg);
            {
                let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
                guard.known_chats.insert(key_bg.clone());
            }
            let wake_bg = self.engines.wake_hearing.clone();
            let voice_bg = Arc::clone(&self.voice_runtime);
            let app = harness.as_deref().or_else(|| route.as_ref()?["harness_id"].as_str()).and_then(|id| crate::wake::name_of_app(id, &rules, &catalog));
            let inner = Arc::clone(&self.inner);
            let identities = Arc::clone(&self.identities);
            let catalog = catalog.clone();
            let is_xdive_partner = peer.as_ref().is_some_and(Self::is_xdive_partner);
            let local_url = self.local_http_url();
            let peer_id = peer.map(|peer| peer.id);
            let says = rules["failures"]["says"].as_str().unwrap_or("{why}").replace("{app}", app.as_deref().unwrap_or(&display_name));
            let service_bg = Arc::clone(&self.surfaces_party);
            let mailbox_turn_numbers_bg = Arc::clone(&self.mailbox_queued_turn_numbers);
            let data_dir_bg = self.data_dir_resolved();
            let actor_bg = actor_id.clone();
            let rules_bg = rules.clone();
            let sp_bg = sp.clone();
            let door = route.as_ref().and_then(|row| row.get("door"))
                .filter(|_| modality != crate::wake::FROM_AN_AI).cloned();
            let by_command = {
                let (words, actor_id, key_bg) = (words.clone(), actor_id.clone(), key_bg.clone());
                move || {
                    let (mb, superseded_ep) = {
                        let mut q_turn_numbers = mailbox_turn_numbers_bg.lock().unwrap_or_else(|e| e.into_inner());
                        let mb = wake_mailbox_call(&wake_bg, &inner, &json!({
                            "op": "enqueue_or_dispatch",
                            "chat": scoped,
                            "words": words,
                            "argv": argv,
                            "now_ms": now_unix_ms(),
                            "has_steer": steer_opt.is_some(),
                            "max_chars": 8000,
                            "include_monotonic_offsets": true,
                        }));
                        let superseded = if mb["action"].as_str() == Some("coalesced") && started_at_turn > 0 {
                            ServiceState::upsert_coalesced_turn_number(&mut q_turn_numbers, &scoped, started_at_turn, voice_requested)
                        } else {
                            None
                        };
                        (mb, superseded)
                    };
                    let action = mb["action"].as_str().unwrap_or("dispatch");
                    if action == "coalesced" {
                        if let Some(prev_ep) = superseded_ep {
                            if let Some(state) = service_bg.owner() {
                                state.complete_actor_turn_number(&actor_id, prev_ep);
                                state.complete_actor_turn_number(&key_bg, prev_ep);
                                state.release_actor_user_turn_grant(&actor_id, prev_ep);
                            }
                        }
                        return json!({ "actor_id": actor_id, "mode": "coalesced", "turn_number": started_at_turn });
                    }
                    let is_steer = action == "steer";
                    let launch_argv = if is_steer { steer_opt.unwrap_or(argv) } else { argv };
                    let launch_words = mb["words"].as_str().unwrap_or(&words).to_string();
                    let receipt = if own.is_some() {
                        json!({ "actor_id": actor_id, "mode": "wake", "dispatched": true, "turn_number": started_at_turn })
                    } else {
                        json!({ "actor_id": actor_id, "mode": if is_steer { "steer" } else { "wake" }, "argv": launch_argv, "turn_number": started_at_turn })
                    };
                    let _ = std::thread::Builder::new()
                        .name(format!("xdive-wake-{}", actor_id.chars().take(16).collect::<String>()))
                        .spawn(move || {
                            let mut todo_argv = launch_argv;
                            let mut todo_words = Some(launch_words);
                            let mut active_turn_number = started_at_turn;
                            let mut voice_for_this_turn = voice_requested;
                            let mut is_first = true;
                            let mut sent_ms = now_unix_ms();
                            let is_over = |began_ms: i64, next: &str| {
                                if let Some(state) = service_bg.owner() { state.live_halves().turn_is_over(&key_bg, began_ms, next); }
                            };
                            while let Some(w) = todo_words.take() {
                                // A message can have been queued before the first turn told us which chat to continue.
                                let mut starting = harness.is_some();
                                if let Some(id) = &peer_id {
                                    let session = {
                                        let guard = inner.read().unwrap_or_else(|e| e.into_inner());
                                        let Some(peer) = guard.spawned_peers.get(id) else {
                                            drop(guard);
                                            if let Some(state) = service_bg.owner() { state.clear_spoken_turn(&actor_bg, active_turn_number); }
                                            break;
                                        };
                                        peer.backing_session_id
                                            .as_deref()
                                            .map(str::trim)
                                            .filter(|s| !s.is_empty())
                                            .or_else(|| peer.session_id.as_deref().map(str::trim).filter(|s| !s.is_empty()))
                                            .map(String::from)
                                    };
                                    if let (Some(app), Some(session)) = (&harness, session) {
                                        let place = crate::wake::where_for_actor(None, Some(&session), Some(app), None, &rules_bg, &catalog);
                                        if let Some(next) = crate::wake::resolve_command(&place, &rules_bg, &catalog, true, None, None) {
                                            todo_argv = next;
                                            anew = crate::wake::resolve_other_command("anew", &place, &rules_bg, &catalog, None, None);
                                            starting = false;
                                        }
                                    }
                                }
                                sent_ms = now_unix_ms();
                                // What was said while it answered it may have heard by listening. Then there is nothing left to send it.
                                let has_it = !std::mem::take(&mut is_first) && !voice_bg.is_news(&key_bg, &w);
                                let local_session = !has_it && ServiceState::should_inject_local_session_env(
                                    own.as_ref(),
                                    harness.as_deref(),
                                    route.as_ref(),
                                    &todo_argv,
                                    Some(&sp_bg),
                                );
                                // A separately started session may still use its explicitly supplied address.
                                let manual_url = local_session && !is_xdive_partner && std::env::var("XDIVE_LOCAL_LLM_URL").is_ok_and(|url| !url.trim().is_empty());
                                let choice = (local_session && !manual_url).then(|| crate::voice::thinks_with::chosen_now(&voice_bg));
                                let session = local_session.then(|| service_bg.owner()).flatten()
                                    .map(|state| state.grants.for_turn(&actor_bg, active_turn_number));
                                let scoped_local_env = local_session.then(|| {
                                    let mut envs = ServiceState::local_session_child_env_for(choice.as_ref(), &local_url, &data_dir_bg);
                                    if let Some(owner) = service_bg.owner() {
                                        envs.push(("XDIVE_CONTROL_SOCKET".into(), owner.socket_path().to_string_lossy().into_owned()));
                                        if let Some(ref token) = owner.config().token {
                                            envs.push(("XDIVE_CONTROL_TOKEN".into(), token.clone()));
                                        }
                                        if let Some(session) = &session {
                                            envs.push(("XDIVE_CLIENT_ID".into(), session.connection.clone()));
                                        }
                                    }
                                    envs
                                });
                                let asks = local_session.then(|| service_bg.owner().map_or_else(
                                    || crate::voice::thinks_with::asks_its_own_session(choice.as_ref(), crate::voice::thinks_with::HOW_IT_TALKS, &w, None),
                                    |state| state.asks_its_own_session(choice.as_ref(), &w, active_turn_number),
                                ));
                                let progress = matches!(choice, Some(crate::voice::thinks_with::Choice::ThisMac)).then(|| {
                                    let (done, wait) = mpsc::channel::<()>();
                                    let owner = Arc::clone(&service_bg);
                                    let turn_number = active_turn_number;
                                    let _ = std::thread::Builder::new().name("xdive-preparing-voice".into()).spawn(move || {
                                        if wait.recv_timeout(Duration::from_millis(700)) == Err(mpsc::RecvTimeoutError::Timeout) {
                                            if let Some(state) = owner.owner() {
                                                state.preparing_local_answer(turn_number, voice_for_this_turn);
                                            }
                                        }
                                    });
                                    done
                                });
                                let (res, mut failed) = if has_it { (None, None) } else {
                                    voice_bg.send_as_message(&key_bg, &w, || {
                                        let (res, failed) = crate::wake::go_on(&todo_argv, anew.as_ref(), |argv| {
                                            let is_here = || peer_id.as_ref().is_none_or(|id| inner.read().unwrap_or_else(|e| e.into_inner()).spawned_peers.contains_key(id));
                                            let who = peer_id.as_deref().map(|id| (id, &is_here as &dyn Fn() -> bool));
                                            let res = crate::wake::run_for_with_env(
                                                argv,
                                                Some(asks.as_deref().unwrap_or(&w)),
                                                run_limit,
                                                Some(&sp_bg),
                                                folder.as_deref(),
                                                who,
                                                own.as_ref(),
                                                scoped_local_env.as_deref(),
                                            );
                                            let failed = res.why_not(&ok_codes, &rules_bg);
                                            (res, failed)
                                        });
                                        let went_well = failed.is_none();
                                        ((Some(res), failed), went_well)
                                    })
                                };
                                drop(session);
                                drop(progress);
                                if is_steer {
                                    if let Some(state) = service_bg.owner() {
                                        if failed.is_none() {
                                            // The steer delivered this turn INTO the already-running session:
                                            // promote the active run's turn_number to `active_turn_number` so its next
                                            // `xdive_say` answering both messages in one run is not refused.
                                            state.promote_steered_actor_turn_number(&actor_bg, active_turn_number);
                                        } else {
                                            state.complete_actor_turn_number(&actor_bg, active_turn_number);
                                            state.complete_actor_turn_number(&key_bg, active_turn_number);
                                            state.release_actor_user_turn_grant(&actor_bg, active_turn_number);
                                            state.clear_spoken_turn(&actor_bg, active_turn_number);
                                        }
                                    }
                                    break;
                                }
                                if let Some(id) = &peer_id {
                                    let mut guard = inner.write().unwrap_or_else(|e| e.into_inner());
                                    // Never put it back, or answer for it, after the person took it out.
                                    let Some(peer) = guard.spawned_peers.get_mut(id) else {
                                        drop(guard);
                                        if let Some(state) = service_bg.owner() { state.clear_spoken_turn(&actor_bg, active_turn_number); }
                                        break;
                                    };
                                    if let Some(res) = res.as_ref().filter(|_| {
                                        starting
                                            && failed.is_none()
                                            && (peer.session_id.is_none() || peer.backing_session_id.is_none())
                                    }) {
                                        if let Err(why) = peer.keep_chat(&res.stdout, harness.as_deref(), &catalog, &identities) {
                                            eprintln!("xdive-service: could not save the chat of {id}: {why}");
                                        }
                                    }
                                }
                                // A program that ends before its chat has answered has no answer. One that failed says why.
                                let learned = choice.as_ref().and_then(|choice| {
                                    let said = res.as_ref().and_then(|res| serde_json::from_str(res.stdout.trim()).ok()).unwrap_or_default();
                                    crate::voice::thinks_with::learns_from_its_own_session(choice, &said)
                                }).filter(|_| failed.is_some());
                                let in_plain_words = learned.is_some();
                                if let Some(why) = &learned { failed = Some(why.words.clone()); }
                                let answer = match &failed {
                                    Some(why) if in_plain_words => Some(why.clone()),
                                    Some(why) => Some(says.replace("{why}", why)),
                                    None if harness.is_some() || own.is_some() => res.as_ref().and_then(crate::wake::SubprocessResult::first_answer),
                                    None => route.as_ref().filter(|_| blocks_until_complete).and_then(|route| res.as_ref()?.answer(route)),
                                };
                                let (step, next_ep) = {
                                    let mut q_turn_numbers = mailbox_turn_numbers_bg.lock().unwrap_or_else(|e| e.into_inner());
                                    let mut step = wake_mailbox_call(
                                        &wake_bg,
                                        &inner,
                                        &json!({
                                            "op": "finish_dispatch_and_next",
                                            "chat": scoped,
                                            "now_ms": now_unix_ms(),
                                            "failed": failed,
                                            "blocks_until_turn_complete": blocks_until_complete,
                                            "include_monotonic_offsets": true,
                                        }),
                                    );
                                    // What was said while this turn went wrong still waits, and gets a try of its own.
                                    if failed.is_some() && step["action"] != "dispatch_next" {
                                        step = wake_mailbox_call(&wake_bg, &inner, &json!({ "op": "drain_next_for_idle", "chat": scoped, "now_ms": now_unix_ms(), "include_monotonic_offsets": true }));
                                    }
                                    let next_ep = if matches!(step["action"].as_str(), Some("dispatch_next" | "dispatch")) {
                                        q_turn_numbers.remove(&scoped)
                                    } else {
                                        None
                                    };
                                    (step, next_ep)
                                };
                                let goes_on = matches!(step["action"].as_str(), Some("dispatch_next" | "dispatch"));
                                is_over(sent_ms, step["words"].as_str().filter(|_| goes_on).unwrap_or_default());
                                if let Some(state) = service_bg.owner() {
                                    if let Some(why) = learned.filter(|_| is_xdive_partner) {
                                        if crate::voice::fast_reply::show_reply(&state, "xdive", "xdive", &why.words, Some(why.cause), voice_for_this_turn)
                                            && !state.is_turn_number_stale(Some(active_turn_number))
                                        {
                                            let state = Arc::clone(&state);
                                            let turn_number = active_turn_number;
                                            let _ = std::thread::Builder::new().name("xdive-say-problem".into()).spawn(move || {
                                                state.say_reply_if(&why.words, None, None, false, voice_for_this_turn, turn_number, &|| !state.is_turn_number_stale(Some(turn_number)));
                                            });
                                        }
                                        state.clear_spoken_turn(&actor_bg, active_turn_number);
                                    } else if let Some(answer) = answer {
                                        state.say_its_answer(&actor_bg, &answer, failed.as_deref(), sent_ms, active_turn_number, &rules_bg, voice_for_this_turn);
                                    } else {
                                        state.clear_spoken_turn(&actor_bg, active_turn_number);
                                    }
                                    let removed = state.complete_actor_turn_number(&actor_bg, active_turn_number)
                                        | state.complete_actor_turn_number(&key_bg, active_turn_number);
                                    state.release_actor_user_turn_grant(&actor_bg, active_turn_number);
                                    // If a steer promoted this run past `active_turn_number` and no further queued
                                    // turn is starting, retire the promoted turn number now that the run finished.
                                    if !removed && !matches!(step["action"].as_str(), Some("dispatch_next" | "dispatch")) {
                                        state.complete_latest_actor_turn(&actor_bg);
                                    }
                                }
                                if goes_on {
                                    todo_words = step["words"].as_str().map(String::from);
                                    if let Some(next) = step["argv"].as_array().filter(|args| !args.is_empty()) {
                                        todo_argv = next.iter().filter_map(|v| v.as_str().map(String::from)).collect();
                                    }
                                    voice_for_this_turn = next_ep.is_some_and(|(_, voice)| voice);
                                    if let Some((next_ep, _)) = next_ep {
                                        active_turn_number = next_ep;
                                    }
                                }
                            }
                            is_over(sent_ms, "");
                        });
                    receipt
                }
            };
            let Some(door) = door else {
                receipts.push(by_command());
                continue;
            };
            let service = Arc::clone(&self.surfaces_party);
            let voice = Arc::clone(&self.voice_runtime);
            let rules = rules.clone();
            let actor = actor_id.clone();
            let was_news = voice.is_news(&key_bg, &words);
            let key_door = key_bg.clone();
            let started = std::thread::Builder::new().name("xdive-door".into()).spawn(move || {
                let retire_door = || {
                    if let Some(state) = service.owner() {
                        state.complete_actor_turn_number(&actor, started_at_turn);
                        state.complete_actor_turn_number(&key_door, started_at_turn);
                        state.release_actor_user_turn_grant(&actor, started_at_turn);
                        state.clear_spoken_turn(&actor, started_at_turn);
                        state.live_halves().is_through_with(&key_door, &words);
                    }
                };
                let still_new = || !was_news || voice.is_news(&key_door, &words);
                if !still_new() {
                    retire_door();
                    return;
                }
                let sent = voice.send_as_message(&key_door, &words, || {
                    let sent = crate::doors::go_in(&door, &where_map, &words, |answer| {
                        if let Some(state) = service.owner() {
                            state.say_its_answer(&actor, &answer.text, None, answer.woken_ms, started_at_turn, &rules, voice_requested);
                        }
                    }).is_ok();
                    (sent, sent)
                });
                if !sent && still_new() {
                    by_command();
                } else {
                    retire_door();
                }
            });
            if started.is_err() {
                self.complete_actor_turn_number(&actor_id, started_at_turn);
                self.complete_actor_turn_number(&key_bg, started_at_turn);
                self.release_actor_user_turn_grant(&actor_id, started_at_turn);
                self.clear_spoken_turn(&actor_id, started_at_turn);
            }
            receipts.push(json!({
                "actor_id": actor_id,
                "mode": if started.is_ok() { "door" } else { "inbox_only" },
            }));
        }
        receipts
    }

    /// B-39/B-40: Spawn a new headless parallel worker subprocess (`claude --print`, `codex exec`, `t3 thread start`, etc.).
    pub fn spawn_parallel_worker(
        &self,
        project: Option<&str>,
        title: Option<&str>,
        harness: Option<&str>,
        words: &str,
        actor: &str,
        wait: bool,
    ) -> Result<Value, ServiceError> {
        let (rules, catalog) = crate::wake::load_runtime_rules_and_catalog(None);
        let argv = crate::wake::resolve_spawn_command(
            &rules, &catalog, project, title, harness, None, None, None, None, None,
        )
        .ok_or_else(|| {
            let name = harness.and_then(|id| crate::wake::name_of_app(id, &rules, &catalog)).or(harness.map(String::from));
            ServiceError::BadRequest(format!("{} isn't on this computer.", name.as_deref().unwrap_or("An AI that xDive can start")))
        })?;
        let sp = crate::wake::search_path(None, &rules);
        let spawn_id = crate::wake::next_spawn_id();
        let started_ms = now_unix_ms();
        let _ = crate::wake::spawn_register(
            spawn_id.clone(),
            actor.to_string(),
            harness.map(String::from),
            started_ms,
        );
        let run_limit = crate::wake::run_limit(&rules, wait);
        let folder = project.map(PathBuf::from);

        if wait {
            let res = crate::wake::run_subprocess_once(&argv, Some(words), run_limit, Some(&sp), folder.as_deref());
            let fin_ms = now_unix_ms();
            if let Some(why) = res.why_not(&[0], &rules) {
                let _ = crate::wake::spawn_update(&spawn_id, None, Some("failed"), None, Some(&why), Some(fin_ms));
                return Err(ServiceError::Internal(why));
            }
            let tid = crate::wake::parse_spawn_output(&res.stdout).unwrap_or_else(|| spawn_id.clone());
            let snap = crate::wake::spawn_update(&spawn_id, None, Some("completed"), Some(&tid), None, Some(fin_ms));
            return Ok(snap.unwrap_or_else(|| json!({ "spawn_id": spawn_id, "thread_id": tid, "status": "completed" })));
        }

        let sid_bg = spawn_id.clone();
        let words_bg = words.to_string();
        let argv_bg = argv.clone();
        let _ = std::thread::Builder::new()
            .name(format!("xdive-spawn-{}", actor.chars().take(16).collect::<String>()))
            .spawn(move || {
                let _ = crate::wake::spawn_update(&sid_bg, None, Some("running"), None, None, None);
                let res = crate::wake::run_subprocess_once(&argv_bg, Some(&words_bg), run_limit, Some(&sp), folder.as_deref());
                let fin_ms = now_unix_ms();
                if let Some(why) = res.why_not(&[0], &rules) {
                    let st = if res.timed_out { "timed_out" } else { "failed" };
                    let _ = crate::wake::spawn_update(&sid_bg, None, Some(st), None, Some(&why), Some(fin_ms));
                } else {
                    let tid = crate::wake::parse_spawn_output(&res.stdout);
                    let _ = crate::wake::spawn_update(&sid_bg, None, Some("completed"), tid.as_deref(), None, Some(fin_ms));
                }
            });

        Ok(json!({
            "spawn_id": spawn_id,
            "thread_id": spawn_id,
            "status": "starting",
            "actor": actor,
            "argv": argv,
        }))
    }

    /// Calls an AI of this app into the room, where it stays when its program has ended, also after xdive starts again. For this
    /// person it is one AI: called again it comes back as who it was.
    pub(crate) fn call_to_stay(&self, project: Option<&str>, harness: &str, words: &str, actor: &str) -> Result<Value, ServiceError> {
        let is_it = |peer: &&SpawnedPeer| !peer.id.starts_with("peer:") && peer.session_id.is_some() && peer.adapter_id.as_deref() == Some(harness) && peer.workdir.as_deref() == project;
        let was_here = self.inner.read().unwrap_or_else(|e| e.into_inner()).spawned_peers.values().find(is_it).cloned();
        if let Some(peer) = was_here.as_ref().filter(|peer| self.comes_back(peer, words)) {
            return Ok(json!({ "thread_id": peer.session_id, "status": "completed" }));
        }
        let came = self.spawn_parallel_worker(project, None, Some(harness), words, actor, true)?;
        let (_, catalog) = crate::wake::load_runtime_rules_and_catalog(None);
        let session = came["thread_id"].as_str().unwrap_or("");
        let name = crate::chats::name_of_chat(harness, session, &catalog);
        let key = self.identities.resolve_alias(&name).unwrap_or(name);
        // One that didn't come to xdive can't be written to either.
        let listed = self.list_actors(None);
        let Some(row) = listed["actors"].as_array().and_then(|rows| rows.iter().find(|row| row["canonical_key"] == key.as_str())) else { return Ok(came) };
        if let Some(gone) = was_here {
            self.stop_peer(&gone.id)?;
        }
        let text = |field: &str| row[field].as_str().unwrap_or("").to_string();
        let peer = SpawnedPeer {
            id: key.clone(),
            name: text("name"),
            harness_kind: "turn".to_string(),
            adapter_id: Some(harness.to_string()),
            provider: text("provider"),
            model: None,
            endpoint_url: None,
            protocol_dialect: None,
            api_key_env: None,
            room_id: text("room_id"),
            ephemeral_role: None,
            modalities: extract_string_list(row.get("modalities")).unwrap_or_default(),
            operated_targets: Vec::new(),
            budget_cap: None,
            capabilities: extract_string_list(row.get("capabilities")).unwrap_or_default(),
            workdir: project.map(String::from),
            session_id: Some(session.to_string()),
            voice_transport_id: None,
            backing_harness_id: Some(harness.to_string()),
            backing_session_id: Some(session.to_string()),
            backing_model: None,
            context_profile: None,
            status: "idle".to_string(),
            created_at_ms: now_unix_ms(),
        };
        let saved = serde_json::to_value(&peer).map_err(|e| ServiceError::Internal(e.to_string()))?;
        self.identities.save_spawned_peer(&key, &saved).map_err(ServiceError::Internal)?;
        self.inner.write().unwrap_or_else(|e| e.into_inner()).spawned_peers.insert(key, peer);
        Ok(came)
    }

    /// Its chat goes on with these words. False: it can't.
    fn comes_back(&self, peer: &SpawnedPeer, words: &str) -> bool {
        let (rules, catalog) = crate::wake::load_runtime_rules_and_catalog(None);
        let (_, _, place, folder) = self.resolve_actor_where(&peer.id);
        let Some(argv) = crate::wake::resolve_command(&place, &rules, &catalog, true, None, None) else { return false };
        let anew = crate::wake::resolve_other_command("anew", &place, &rules, &catalog, None, None);
        let path = crate::wake::search_path(None, &rules);
        let run = |argv: &[String]| {
            let res = crate::wake::run_subprocess_once(argv, Some(words), crate::wake::run_limit(&rules, true), Some(&path), folder.as_deref());
            let why = res.why_not(&[0], &rules);
            (res, why)
        };
        crate::wake::go_on(&argv, anew.as_ref(), run).1.is_none()
    }

    // ---------------------------------------------------------------- Placed Items (Canonical `libturn_router.dylib` `placed_items_op_json`)

    fn fallback_put_placed_item(
        items: &mut Vec<Value>,
        arg: &Map<String, Value>,
    ) -> Result<Value, ServiceError> {
        let space = arg
            .get("space")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        let valid_prefix = |p: &str| {
            matches!(
                p,
                "screen" | "window" | "element" | "canvas" | "frame" | "page" | "space"
            )
        };
        let space_ok = match space.split_once(':') {
            Some((prefix, target)) => valid_prefix(prefix) && !target.trim().is_empty(),
            None => valid_prefix(space),
        };
        if !space_ok {
            return Err(ServiceError::BadRequest(
                "space must be a non-empty addressed space (for example screen, window:<app>, canvas:<id>, frame:<id>, or page:<id>).".to_string(),
            ));
        }
        let kind = arg
            .get("item_kind")
            .or_else(|| arg.get("kind"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        if kind.is_empty() {
            return Err(ServiceError::BadRequest(
                "item_kind must be a non-empty kind name.".to_string(),
            ));
        }
        let made_by = arg
            .get("made_by")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        if made_by.is_empty() {
            return Err(ServiceError::BadRequest(
                "made_by must identify the actor placing the item.".to_string(),
            ));
        }
        let persistence = arg
            .get("persistence")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("persistent");
        if !matches!(persistence, "persistent" | "ephemeral" | "until_cleared") {
            return Err(ServiceError::BadRequest(
                "persistence must be one of persistent, ephemeral, until_cleared.".to_string(),
            ));
        }
        let layer = arg
            .get("layer")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(DEFAULT_ACTIVE_LAYER);
        let item_id = arg
            .get("item_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| {
                let seq = NEXT_ITEM_SEQ.fetch_add(1, Ordering::Relaxed);
                format!("placed:{kind}:{}-{seq}", now_unix_ms())
            });
        let payload = if let Some(p) = arg.get("payload") {
            p.clone()
        } else if let Some(t) = arg.get("text") {
            json!({ "text": t.as_str().map(String::from).unwrap_or_else(|| t.to_string()) })
        } else {
            Value::Object(Map::new())
        };
        let at = arg.get("at").filter(|v| v.is_object()).cloned().unwrap_or(Value::Null);
        let placed = json!({
            "item_id": item_id,
            "space": space,
            "kind": kind,
            "layer": layer,
            "persistence": persistence,
            "made_by": made_by,
            "at": at,
            "payload": payload,
            "placed_at": now_iso_utc(),
        });
        let pid = placed["item_id"].as_str().unwrap_or("");
        items.retain(|it| it.get("item_id").and_then(|v| v.as_str()) != Some(pid));
        items.push(placed.clone());
        Ok(placed)
    }

    pub fn put_placed_item(
        &self,
        req: &Map<String, Value>,
        fallback_actor: &str,
    ) -> Result<Value, ServiceError> {
        let mut arg = req.clone();
        let has_made_by = arg
            .get("made_by")
            .and_then(|v| v.as_str())
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false);
        if !has_made_by && !fallback_actor.trim().is_empty() {
            arg.insert(
                "made_by".to_string(),
                Value::String(fallback_actor.trim().to_string()),
            );
        }
        // Without a layer it lands on the one in use.
        if opt_trimmed_string(arg.get("layer")).is_none() {
            arg.insert("layer".to_string(), Value::String(self.active_layer_path()));
        }

        // The card that has this number now, when it asked something that is still open.
        let mut asked_before = None;
        let (placed, count) = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            let number = arg.get("item_id").and_then(Value::as_str).unwrap_or_default().trim();
            if guard.decisions.get(number).is_some_and(|open| open.chosen_id.is_none()) {
                asked_before = Some(guard.placed_items.iter().find(|item| item["item_id"] == number).cloned());
            }
            if let Some(router) = &self.engines.turn_router {
                if let Some(ffi_res) = router.placed_items_op(&json!({
                    "op": "put",
                    "items": guard.placed_items,
                    "arg": Value::Object(arg.clone()),
                })) {
                    let resp = ffi_res
                        .map_err(|e| ServiceError::Internal(format!("placed_items ffi error: {e}")))?;
                    if resp.get("ok") != Some(&Value::Bool(true)) {
                        let msg = resp
                            .get("error")
                            .and_then(|v| v.as_str())
                            .unwrap_or("placed_items put refused")
                            .to_string();
                        return Err(ServiceError::BadRequest(msg));
                    }
                    let placed = resp.get("placed").cloned().unwrap_or(Value::Null);
                    if let Some(next_items) = resp.get("items").and_then(|v| v.as_array()) {
                        *guard.placed_items = next_items.clone();
                    }
                    (placed, guard.placed_items.len())
                } else {
                    let placed = Self::fallback_put_placed_item(&mut guard.placed_items, &arg)?;
                    (placed, guard.placed_items.len())
                }
            } else {
                let placed = Self::fallback_put_placed_item(&mut guard.placed_items, &arg)?;
                (placed, guard.placed_items.len())
            }
        };

        // Also mirror decision-kind items into the unified decision store so `decision_respond`
        // works seamlessly whether created via `put`, `decision_put`, or `POST /api/decisions`.
        let item_id = placed
            .get("item_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let made_by = placed
            .get("made_by")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let payload = placed.get("payload").cloned().unwrap_or_else(|| json!({}));
        // What the page draws when it's there.
        let payload = payload.get("recipe").filter(|recipe| recipe.is_object()).cloned().unwrap_or(payload);

        let mut taken = asked_before.is_some();
        if is_question(&placed) {
            let mut dec_body = Map::new();
            dec_body.insert("decision_id".to_string(), Value::String(item_id.clone()));
            dec_body.insert("item_id".to_string(), Value::String(item_id.clone()));
            dec_body.insert("made_by".to_string(), Value::String(made_by));
            if let Some(title) = req
                .get("title")
                .or_else(|| payload.get("title"))
                .and_then(|v| v.as_str())
            {
                dec_body.insert("title".to_string(), Value::String(title.to_string()));
            }
            if let Some(summary) = req
                .get("summary")
                .or_else(|| req.get("text"))
                .or_else(|| payload.get("summary"))
                .or_else(|| payload.get("text"))
                .and_then(|v| v.as_str())
            {
                dec_body.insert("summary".to_string(), Value::String(summary.to_string()));
            }
            for key in [
                "worker_id",
                "confidence",
                "choices",
                "source_refs",
            ] {
                if let Some(val) = req.get(key).or_else(|| payload.get(key)) {
                    dec_body.insert(key.to_string(), val.clone());
                }
            }
            taken = self.ask_in_words(&dec_body, Some(&placed)).is_err();
        }
        if taken {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            guard.placed_items.retain(|item| item["item_id"] != item_id.as_str());
            guard.placed_items.extend(asked_before.flatten());
            return Err(number_taken());
        }

        self.tell_sticker(&placed);
        Ok(json!({
            "placed": placed,
            "count": count,
        }))
    }

    pub fn list_placed_items(&self, filt: &Map<String, Value>) -> Value {
        let mut arg = filt.clone();
        if !arg.contains_key("kind") {
            if let Some(k) = arg.get("item_kind").cloned() {
                arg.insert("kind".to_string(), k);
            }
        }

        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        if let Some(router) = &self.engines.turn_router {
            if let Some(Ok(resp)) = router.placed_items_op(&json!({
                "op": "list",
                "items": guard.placed_items,
                "arg": Value::Object(arg.clone()),
            })) {
                if resp.get("ok") == Some(&Value::Bool(true)) {
                    return json!({
                        "items": resp.get("items").cloned().unwrap_or_else(|| Value::Array(Vec::new())),
                    });
                }
            }
        }

        // Minimal safe fallback only if `libturn_router.dylib` is absent
        fn field<'a>(row: &'a Value, k: &str) -> Option<&'a str> {
            row.get(k).and_then(|v| v.as_str())
        }
        let actor_ids: Option<HashSet<&str>> = arg
            .get("actor_ids")
            .and_then(|v| v.as_array())
            .filter(|a| !a.is_empty())
            .map(|a| a.iter().filter_map(|v| v.as_str()).collect());
        let items: Vec<Value> = guard
            .placed_items
            .iter()
            .filter(|row| {
                ["item_id", "space", "made_by", "kind", "layer", "persistence"]
                    .iter()
                    .all(|k| {
                        arg.get(*k)
                            .and_then(|v| v.as_str())
                            .filter(|s| !s.is_empty())
                            .map_or(true, |want| field(row, k) == Some(want))
                    })
                    && actor_ids.as_ref().map_or(true, |set| {
                        field(row, "made_by").map_or(false, |m| set.contains(m))
                    })
            })
            .cloned()
            .collect();
        json!({ "items": items })
    }

    pub fn clear_placed_items(&self, filt: &Map<String, Value>) -> Value {
        let mut arg = filt.clone();
        if !arg.contains_key("kind") {
            if let Some(k) = arg.get("item_kind").cloned() {
                arg.insert("kind".to_string(), k);
            }
        }

        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        let before = sticker_ids(&guard.placed_items);
        let cleared = 'cleared: {
        if let Some(router) = &self.engines.turn_router {
            if let Some(Ok(resp)) = router.placed_items_op(&json!({
                "op": "clear",
                "items": guard.placed_items,
                "arg": Value::Object(arg.clone()),
            })) {
                if resp.get("ok") == Some(&Value::Bool(true)) {
                    let removed = resp.get("removed").and_then(|v| v.as_u64()).unwrap_or(0) as usize;
                    if let Some(next_items) = resp.get("items").and_then(|v| v.as_array()) {
                        *guard.placed_items = next_items.clone();
                    }
                    break 'cleared json!({
                        "removed": removed,
                        "count": guard.placed_items.len(),
                    });
                }
            }
        }

        // Minimal safe fallback only if `libturn_router.dylib` is absent
        let keys = ["item_id", "space", "made_by", "kind", "layer", "persistence"];
        let has_filter = keys.iter().any(|k| {
            arg.get(*k)
                .and_then(|v| v.as_str())
                .map(|s| !s.is_empty())
                .unwrap_or(false)
        });
        let count = guard.placed_items.len();
        if !has_filter {
            guard.placed_items.clear();
        } else {
            guard.placed_items.retain(|row| {
                let matches = keys.iter().all(|k| {
                    arg.get(*k)
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                        .map_or(true, |want| row.get(*k).and_then(|v| v.as_str()) == Some(want))
                });
                !matches
            });
        }
        let after = guard.placed_items.len();
        json!({
            "removed": count - after,
            "count": after,
        })
        };
        let left = sticker_ids(&guard.placed_items);
        drop(guard);
        for id in before.difference(&left) {
            self.tell_sticker_gone(id);
        }
        cleared
    }

    pub fn sticker_catalog(&self) -> Value {
        crate::stickers_media::load_sticker_catalog(self)
    }

    /// Converts a canonical `placed_items_engine` record into the board-item shape expected
    /// by `screen-layer-host` WebSocket `item:put` events.
    pub fn placed_item_to_board_event(placed: &Value) -> Value {
        let id = placed
            .get("item_id")
            .or_else(|| placed.get("id"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let kind = placed
            .get("kind")
            .and_then(|v| v.as_str())
            .unwrap_or("card");
        let layer_path = placed
            .get("layer")
            .or_else(|| placed.get("layer_path"))
            .and_then(|v| v.as_str())
            .unwrap_or(DEFAULT_ACTIVE_LAYER);
        let made_by = placed
            .get("made_by")
            .and_then(|v| v.as_str())
            .unwrap_or("person");
        let payload = placed
            .get("payload")
            .or_else(|| placed.get("data"))
            .cloned()
            .unwrap_or_else(|| json!({}));
        let x = placed
            .get("at")
            .and_then(|a| a.get("x"))
            .or_else(|| placed.get("x"))
            .and_then(|v| v.as_f64())
            .unwrap_or(140.0);
        let y = placed
            .get("at")
            .and_then(|a| a.get("y"))
            .or_else(|| placed.get("y"))
            .and_then(|v| v.as_f64())
            .unwrap_or(140.0);
        // A question has to show its answers. 160 by 160 is a sticker's size.
        let (usual_width, usual_height) = if kind.eq_ignore_ascii_case("decision") { (360.0, 240.0) } else { (160.0, 160.0) };
        let width = payload
            .get("width")
            .or_else(|| placed.get("width"))
            .and_then(|v| v.as_f64())
            .unwrap_or(usual_width);
        let height = payload
            .get("height")
            .or_else(|| placed.get("height"))
            .and_then(|v| v.as_f64())
            .unwrap_or(usual_height);
        let rotation_deg = payload
            .get("rotation_deg")
            .or_else(|| placed.get("rotation_deg"))
            .and_then(|v| v.as_f64())
            .unwrap_or(0.0);
        let title = payload
            .get("title")
            .or_else(|| placed.get("title"))
            .and_then(|v| v.as_str())
            .unwrap_or("Sticker");
        json!({
            "id": id,
            "item_id": id,
            "kind": kind,
            "layer_path": layer_path,
            "made_by": made_by,
            "title": title,
            "x": x,
            "y": y,
            "width": width,
            "height": height,
            "rotation_deg": rotation_deg,
            "data": payload,
        })
    }

    /// Places a transparent sticker into the canonical `placed_items_engine` store and broadcasts
    /// live `item:put` sync over WebSocket so every peer in the room sees it immediately.
    pub fn place_sticker(
        &self,
        req: &Map<String, Value>,
        fallback_actor: &str,
    ) -> Result<Value, ServiceError> {
        let incoming_payload = req
            .get("payload")
            .or_else(|| req.get("data"))
            .and_then(|v| v.as_object())
            .cloned()
            .unwrap_or_default();

        let sticker_id = req
            .get("sticker_id")
            .or_else(|| incoming_payload.get("sticker_id"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);

        let mut src = req
            .get("src")
            .or_else(|| req.get("data_uri"))
            .or_else(|| req.get("url"))
            .or_else(|| incoming_payload.get("src"))
            .or_else(|| incoming_payload.get("data_uri"))
            .or_else(|| incoming_payload.get("url"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("")
            .to_string();

        let mut title = req
            .get("title")
            .or_else(|| incoming_payload.get("title"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);

        let mut width = req
            .get("width")
            .or_else(|| incoming_payload.get("width"))
            .and_then(|v| v.as_f64());
        let mut height = req
            .get("height")
            .or_else(|| incoming_payload.get("height"))
            .and_then(|v| v.as_f64());

        let mut local_cache_path: Option<String> = None;
        let mut detected_mime: Option<String> = None;
        let mut detected_animated: Option<bool> = None;

        // Resolve starter/viral sticker catalog defaults if `sticker_id` was supplied.
        if src.is_empty() {
            if let Some(ref sid) = sticker_id {
                let catalog = self.sticker_catalog();
                if let Some(list) = catalog.get("stickers").and_then(|v| v.as_array()) {
                    if let Some(entry) = list.iter().find(|row| {
                        row.get("id").and_then(|v| v.as_str()) == Some(sid.as_str())
                            || row.get("slug").and_then(|v| v.as_str()) == Some(sid.as_str())
                    }) {
                        if let Some(full) = entry
                            .get("url")
                            .or_else(|| entry.get("asset_url"))
                            .or_else(|| entry.get("data_uri"))
                            .and_then(|v| v.as_str())
                        {
                            src = full.to_string();
                        }
                        if let Some(rel_file) = entry.get("file").and_then(|v| v.as_str()) {
                            if let Some(disk_path) = crate::stickers_media::resolve_catalog_file_on_disk(
                                &self.discovery_roots_list(),
                                rel_file,
                            ) {
                                local_cache_path = Some(disk_path.to_string_lossy().into_owned());
                            }
                        }
                        if title.is_none() {
                            title = entry.get("label").and_then(|v| v.as_str()).map(String::from);
                        }
                        if width.is_none() {
                            width = entry
                                .get("default_size")
                                .and_then(|s| s.get("width"))
                                .and_then(|v| v.as_f64());
                        }
                        if height.is_none() {
                            height = entry
                                .get("default_size")
                                .and_then(|s| s.get("height"))
                                .and_then(|v| v.as_f64());
                        }
                        if let Some(m) = entry.get("mime").and_then(|v| v.as_str()) {
                            detected_mime = Some(m.to_string());
                        }
                        if let Some(a) = entry.get("animated").and_then(|v| v.as_bool()) {
                            detected_animated = Some(a);
                        }
                    }
                }
            }
        }

        let src_lower = src.to_ascii_lowercase();
        let src_ok = src_lower.starts_with("data:image/")
            || src_lower.starts_with("https://")
            || src_lower.starts_with("http://")
            || src.starts_with('/')
            || src_lower.starts_with("blob:");
        if !src_ok {
            return Err(ServiceError::BadRequest(
                "sticker requires a valid image src (data:image/*, http(s)://, or catalog sticker_id).".to_string(),
            ));
        }

        let x = req
            .get("at")
            .and_then(|a| a.get("x"))
            .or_else(|| req.get("x"))
            .and_then(|v| v.as_f64())
            .filter(|v| v.is_finite())
            .unwrap_or(180.0);
        let y = req
            .get("at")
            .and_then(|a| a.get("y"))
            .or_else(|| req.get("y"))
            .and_then(|v| v.as_f64())
            .filter(|v| v.is_finite())
            .unwrap_or(180.0);
        let clamped_w = width.filter(|v| v.is_finite()).unwrap_or(168.0).clamp(36.0, 960.0);
        let clamped_h = height.filter(|v| v.is_finite()).unwrap_or(168.0).clamp(36.0, 960.0);
        let rotation_deg = req
            .get("rotation_deg")
            .or_else(|| incoming_payload.get("rotation_deg"))
            .and_then(|v| v.as_f64())
            .filter(|v| v.is_finite())
            .unwrap_or(0.0);
        let mime = detected_mime
            .or_else(|| {
                req.get("mime")
                    .or_else(|| incoming_payload.get("mime"))
                    .and_then(|v| v.as_str())
                    .map(String::from)
            })
            .unwrap_or_else(|| {
                let sl = src.to_ascii_lowercase();
                if sl.starts_with("data:image/gif") || sl.ends_with(".gif") {
                    "image/gif".to_string()
                } else if sl.starts_with("data:image/webp") || sl.ends_with(".webp") {
                    "image/webp".to_string()
                } else if sl.ends_with(".jpg") || sl.ends_with(".jpeg") {
                    "image/jpeg".to_string()
                } else {
                    "image/png".to_string()
                }
            });
        let animated = detected_animated
            .or_else(|| {
                req.get("animated")
                    .or_else(|| incoming_payload.get("animated"))
                    .and_then(|v| v.as_bool())
            })
            .unwrap_or_else(|| mime.eq_ignore_ascii_case("image/gif"));
        let media_kind = req
            .get("media_kind")
            .or_else(|| incoming_payload.get("media_kind"))
            .and_then(|v| v.as_str())
            .unwrap_or_else(|| if animated { "gif" } else { "sticker" })
            .to_string();

        let mut payload = incoming_payload;
        payload.insert("src".to_string(), Value::String(src));
        if let Some(lp) = local_cache_path {
            payload.insert("local_cache_path".to_string(), Value::String(lp));
        }
        // Came through this Mac's own door. Only such a sticker's link is ever asked for.
        payload.insert("own".to_string(), Value::Bool(true));
        payload.insert(
            "title".to_string(),
            Value::String(title.unwrap_or_else(|| "Sticker".to_string())),
        );
        payload.insert("width".to_string(), json!(clamped_w));
        payload.insert("height".to_string(), json!(clamped_h));
        payload.insert("rotation_deg".to_string(), json!(rotation_deg));
        payload.insert("transparent".to_string(), Value::Bool(true));
        payload.insert("animated".to_string(), Value::Bool(animated));
        payload.insert("media_kind".to_string(), Value::String(media_kind));
        payload.insert("mime".to_string(), Value::String(mime));
        for caption_key in ["meme_top", "meme_bottom"] {
            if let Some(txt) = req.get(caption_key).and_then(|v| v.as_str()) {
                if !txt.trim().is_empty() {
                    payload.insert(caption_key.to_string(), Value::String(txt.trim().to_string()));
                }
            }
        }
        if let Some(sid) = sticker_id {
            payload.insert("sticker_id".to_string(), Value::String(sid));
        }

        let space = req
            .get("space")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("screen");
        let layer = opt_trimmed_string(req.get("layer").or_else(|| req.get("layer_path")));
        let persistence = req
            .get("persistence")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("persistent");

        let mut put_req = Map::new();
        if let Some(id) = req
            .get("item_id")
            .or_else(|| req.get("id"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            put_req.insert("item_id".to_string(), Value::String(id.to_string()));
        }
        put_req.insert("space".to_string(), Value::String(space.to_string()));
        put_req.insert("item_kind".to_string(), Value::String("sticker".to_string()));
        put_req.insert("kind".to_string(), Value::String("sticker".to_string()));
        if let Some(layer) = layer {
            put_req.insert("layer".to_string(), Value::String(layer));
        }
        put_req.insert("persistence".to_string(), Value::String(persistence.to_string()));
        if let Some(made_by) = req
            .get("made_by")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            put_req.insert("made_by".to_string(), Value::String(made_by.to_string()));
        }
        put_req.insert("at".to_string(), json!({ "x": x, "y": y }));
        put_req.insert("payload".to_string(), Value::Object(payload));

        let res = self.put_placed_item(&put_req, fallback_actor)?;
        if let Some(placed) = res.get("placed") {
            let board_item = Self::placed_item_to_board_event(placed);
            self.broadcast_ws(&json!({ "type": "item:put", "item": board_item }));
        }
        Ok(res)
    }

    pub fn delete_sticker(&self, item_id: &str) -> Result<Value, ServiceError> {
        let iid = item_id.trim();
        if iid.is_empty() {
            return Err(ServiceError::BadRequest("item_id is required".to_string()));
        }
        let mut filt = Map::new();
        filt.insert("item_id".to_string(), Value::String(iid.to_string()));
        let res = self.clear_placed_items(&filt);
        let removed = res.get("removed").and_then(|v| v.as_u64()).unwrap_or(0);
        if removed > 0 {
            self.broadcast_ws(&json!({ "type": "item:remove", "id": iid }));
        }
        Ok(res)
    }

    // ---------------------------------------------------------------- Decisions & Auto-Approve Rules

    pub fn list_auto_approve_rules(&self) -> Vec<AutoApproveRule> {
        let _lock = self.rules_io_lock.lock().unwrap_or_else(|e| e.into_inner());
        self.read_auto_approve_rules_unlocked()
    }

    fn read_auto_approve_rules_unlocked(&self) -> Vec<AutoApproveRule> {
        let path = &self.config.auto_approve_rules_path;
        let Ok(raw) = fs::read_to_string(path) else {
            return Vec::new();
        };
        let Ok(val) = serde_json::from_str::<Value>(&raw) else {
            return Vec::new();
        };
        if let Some(arr) = val.as_array() {
            return arr
                .iter()
                .filter_map(|v| serde_json::from_value::<AutoApproveRule>(v.clone()).ok())
                .collect();
        }
        if let Some(arr) = val.get("rules").and_then(|v| v.as_array()) {
            return arr
                .iter()
                .filter_map(|v| serde_json::from_value::<AutoApproveRule>(v.clone()).ok())
                .collect();
        }
        Vec::new()
    }

    fn record_auto_approve_rule(
        &self,
        decision: &Decision,
        choice: &DecisionChoice,
        actor: &str,
        modality: &str,
    ) -> Result<AutoApproveRule, ServiceError> {
        let _lock = self.rules_io_lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut rules = self.read_auto_approve_rules_unlocked();

        let pattern = if !decision.rule_pattern.trim().is_empty() {
            decision.rule_pattern.trim().to_string()
        } else if let Some(p) = choice.metadata.get("rule_pattern").and_then(|v| v.as_str()) {
            p.trim().to_string()
        } else if !decision.title.trim().is_empty() {
            decision.title.trim().to_string()
        } else {
            decision.decision_id.clone()
        };

        let tool = decision
            .tool
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| {
                if !decision.made_by.trim().is_empty() {
                    decision.made_by.as_str()
                } else {
                    "proactive-next-step"
                }
            })
            .trim()
            .to_string();

        let action_kind = decision
            .action_kind
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| {
                if !choice.kind.trim().is_empty() {
                    choice.kind.as_str()
                } else {
                    "approve"
                }
            })
            .trim()
            .to_string();

        let digest_input = format!("{tool}|{action_kind}|{pattern}");
        let digest = sha256_hex(digest_input.as_bytes());
        let rule_id = format!("rule:{}", &digest[..12]);

        let row = AutoApproveRule {
            rule_id: rule_id.clone(),
            pattern: pattern.clone(),
            tool,
            action_kind,
            title: if decision.title.is_empty() {
                pattern
            } else {
                decision.title.clone()
            },
            source_decision_id: decision.decision_id.clone(),
            approved_by: actor.to_string(),
            modality: modality.to_string(),
            enabled: true,
            created_at: now_iso_utc(),
        };

        rules.retain(|r| r.rule_id != rule_id);
        rules.push(row.clone());

        let path = &self.config.auto_approve_rules_path;
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)
                .map_err(|e| ServiceError::Internal(format!("create rules dir failed: {e}")))?;
        }
        let tmp_name = format!(
            "{}.{}.tmp",
            path.file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("auto-approve-rules.json"),
            NEXT_ITEM_SEQ.fetch_add(1, Ordering::Relaxed)
        );
        let tmp_path = path.with_file_name(tmp_name);
        let payload = AutoApproveRulesFile { version: 1, rules };
        let mut serialized = serde_json::to_string_pretty(&payload)
            .map_err(|e| ServiceError::Internal(format!("serialize rules failed: {e}")))?;
        serialized.push('\n');
        fs::write(&tmp_path, serialized)
            .map_err(|e| ServiceError::Internal(format!("write rules tmp failed: {e}")))?;
        fs::rename(&tmp_path, path)
            .map_err(|e| ServiceError::Internal(format!("atomic rename rules failed: {e}")))?;

        self.recompile_auto_approve_policy(&payload.rules);

        Ok(row)
    }

    /// `None`: the library is not there. Nobody else is asked then, so whoever wants to know treats it as "ask the person".
    fn dispatch_policy_dylib(&self, req: &Value) -> Option<Result<Value, String>> {
        self.engines.action_gate.as_ref().map(|gate| gate.auto_approve_op(req))
    }

    fn recompile_auto_approve_policy(&self, rules: &[AutoApproveRule]) -> Option<String> {
        let resp = self
            .dispatch_policy_dylib(&json!({
                "op": "compile",
                "rules": rules,
            }))?
            .ok()?;
        if resp.get("ok") != Some(&Value::Bool(true)) {
            return None;
        }
        let new_pid = resp.get("policy_id").and_then(|v| v.as_str())?.to_string();
        let old_pid = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            guard.compiled_policy_id.replace(new_pid.clone())
        };
        if let Some(prev) = old_pid {
            if prev != new_pid {
                let _ = self.dispatch_policy_dylib(&json!({"op": "drop", "policy_id": prev}));
            }
        }
        Some(new_pid)
    }

    /// Mirror top-level taint & speaker-auth provenance fields (`taint`, `taint_sources`,
    /// `speaker_verified`, `speaker_similarity`, `approval_grant_id`) into `action.attributes`
    /// so `libaction_gate.dylib` never loses taint metadata regardless of caller nesting.
    fn normalize_action_taint_provenance(action: &Value) -> Value {
        let mut normalized = action.clone();
        let Some(obj) = normalized.as_object_mut() else {
            return normalized;
        };
        let keys = [
            "taint",
            "taint_sources",
            "speaker_verified",
            "speaker_similarity",
            "approval_grant_id",
        ];
        let mut copied: Vec<(String, Value)> = Vec::new();
        for k in keys {
            if let Some(v) = obj.get(k) {
                if !v.is_null() {
                    copied.push((k.to_string(), v.clone()));
                }
            }
        }
        if !copied.is_empty() {
            let attrs = obj
                .entry("attributes".to_string())
                .or_insert_with(|| Value::Object(Map::new()));
            if let Some(attr_map) = attrs.as_object_mut() {
                for (k, v) in copied {
                    attr_map.entry(k).or_insert(v);
                }
            }
        }
        normalized
    }

    /// Evaluate an open action descriptor via canonical `libaction_gate.dylib` (`auto_approve_op_json`)
    /// using the Decide-Once compiled policy cached from `auto-approve-rules.json`.
    pub fn evaluate_auto_approve(&self, action: &Value) -> Result<Value, ServiceError> {
        let action = Self::normalize_action_taint_provenance(action);
        let known = self.inner.read().unwrap_or_else(|e| e.into_inner()).compiled_policy_id.clone();
        let mut ask = json!({ "op": "evaluate", "policy_id": known, "action": action });
        let mut said = known.and_then(|_| self.dispatch_policy_dylib(&ask));
        if !matches!(&said, Some(Ok(answer)) if answer["ok"] == true) {
            // Compiled rules belong to the whole program, so somebody else may have dropped them. They are compiled again then.
            ask["rules"] = json!(self.list_auto_approve_rules());
            said = self.dispatch_policy_dylib(&ask);
        }
        match said {
            Some(Ok(answer)) if answer["ok"] == true => Ok(answer),
            Some(Ok(answer)) => Err(ServiceError::Internal(format!("action_gate: {}", answer["error"]))),
            Some(Err(e)) => Err(ServiceError::Internal(format!("action_gate ffi error: {e}"))),
            // Fails closed when the library is not there. What came from somewhere untrusted then asks, as if it had been judged so.
            None => Ok(json!({
                "ok": true,
                "verdict": "needs_person",
                "auto_execute": false,
                "needs_person": true,
                "matched": false,
                "rule_id": Value::Null,
                "reason": if ["taint", "taint_sources"].into_iter().any(|key| {
                    let said = action.get(key).or_else(|| action["attributes"].get(key));
                    said.is_some_and(|said| ![json!(null), json!(""), json!("trusted"), json!([])].contains(said))
                }) { "taint_firewall:nobody_could_judge_it" } else { "native_policy_engine_unavailable" },
            })),
        }
    }

    /// Deterministic computer-use safety gate via `libaction_gate.dylib` (`action_gate_eval_json`).
    /// Fail-closed: if the dylib is absent, returns `confirm` with `nobody_checked`. Nobody knows what is risky then, so
    /// everything asks, also where the person turned asking off.
    pub fn evaluate_action_gate(&self, gate_req: &Value) -> Result<Value, ServiceError> {
        if let Some(gate) = &self.engines.action_gate {
            return gate
                .eval_gate(gate_req)
                .map_err(|e| ServiceError::Internal(format!("action_gate_eval ffi error: {e}")));
        }
        Ok(json!({
            "verdict": {
                "action": "confirm",
                "reason": "action_gate_dylib_unavailable",
                "risk": 1.0,
                "backend": "fallback_fail_closed",
                "fast": false,
            },
            "confirmation_tier": "standard",
            "closes_reason": Value::Null,
            "nobody_checked": true,
        }))
    }

    /// The words for the person when nobody can check what AIs do. Only the first who asks gets them, so it is said once.
    pub fn nobody_checks(&self) -> Option<&'static str> {
        let is_missing = self.config.enable_native_engines && self.engines.action_gate.is_none();
        (is_missing && !self.is_told_that_nobody_checks.swap(true, Ordering::Relaxed)).then_some(NOBODY_CHECKS)
    }

    /// As on a Mac that refuses the library that checks steps, and loads all the others.
    #[cfg(test)]
    pub(crate) fn without_the_gate(config: ServiceConfig) -> Self {
        let mut state = Self::new(config);
        state.engines.action_gate = None;
        state.inner.write().unwrap().compiled_policy_id = None;
        state
    }

    /// Direct Decide-Once policy op pass-through (`compile` | `evaluate` | `drop` | `list`)
    /// to canonical `libaction_gate.dylib` (`auto_approve_op_json`).
    pub fn policy_op(&self, req: &Value) -> Result<Value, ServiceError> {
        if let Some(res) = self.dispatch_policy_dylib(req) {
            res.map_err(|e| ServiceError::Internal(format!("action_gate ffi error: {e}")))
        } else {
            Err(ServiceError::NotFound(
                "libaction_gate.dylib is not loaded".to_string(),
            ))
        }
    }

    /// A question from somebody else than the person's own app: words, and never in the place of another one that is still open.
    pub fn ask_in_words(&self, req: &Map<String, Value>, card: Option<&Value>) -> Result<Value, ServiceError> {
        let mut asked = question_in_words(req);
        if let Some(card) = card {
            asked.insert("metadata".to_string(), json!({ ON_A_CARD: what_a_card_shows(card) }));
        }
        self.put_question(&asked, false)
    }

    /// The person pressed an answer on a card. Its maker wrote every word on it, so the press answers what this card asked,
    /// whatever number the card names, only while it shows what it asked, and never with "always".
    pub fn answer_a_card(&self, item_id: &str, choice_id: &str, modality: Option<&str>, actor: Option<&str>) -> Result<Value, ServiceError> {
        let id = item_id.trim();
        let always = |word: &str| word.trim().eq_ignore_ascii_case("always_auto_run");
        {
            let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
            let nothing = || ServiceError::NotFound("This card asked nothing.".to_string());
            let asked = guard.decisions.get(id).ok_or_else(nothing)?;
            let shown = asked.metadata[ON_A_CARD].as_str().ok_or_else(nothing)?;
            let card = guard.placed_items.iter().find(|item| item["item_id"] == id || item["id"] == id);
            if card.map(what_a_card_shows).as_deref() != Some(shown) {
                return Err(ServiceError::Forbidden("This card has changed since it asked. The question waits in xDive's own window.".to_string()));
            }
            let picked = asked.choices.iter().find(|c| c.id == choice_id.trim() || c.kind == choice_id.trim());
            if picked.is_some_and(|c| always(&c.id) || always(&c.kind)) {
                return Err(ServiceError::Forbidden("\"Always\" is only said in xDive's own window, not on a card.".to_string()));
            }
        }
        self.decision_respond(id, choice_id, modality, actor, None)
    }

    pub fn put_decision(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        self.put_question(req, true)
    }

    fn put_question(&self, req: &Map<String, Value>, by_the_app: bool) -> Result<Value, ServiceError> {
        let dec_id = req
            .get("decision_id")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| {
                let seq = NEXT_ITEM_SEQ.fetch_add(1, Ordering::Relaxed);
                format!("decision:{}-{seq}", now_unix_ms())
            });
        let item_id = req
            .get("item_id")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| dec_id.clone());
        let title = req
            .get("title")
            .or_else(|| req.get("question"))
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "Decision Required".to_string());
        let summary = req
            .get("summary")
            .or_else(|| req.get("text"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let made_by = req
            .get("made_by")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "actor:system".to_string());
        let worker_id = req
            .get("worker_id")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let rule_pattern = req
            .get("rule_pattern")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| title.clone());
        let tool = req
            .get("tool")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let action_kind = req
            .get("action_kind")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let confidence = req.get("confidence").and_then(|v| v.as_f64());
        let source_refs = req
            .get("source_refs")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        let choices: Vec<DecisionChoice> = req
            .get("choices")
            .or_else(|| req.get("options"))
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|c| {
                        // An answer can be just its words.
                        let words = c.as_str().map(|w| json!({ "id": w }));
                        let c = words.as_ref().unwrap_or(c);
                        let id = c.get("id").and_then(|v| v.as_str())?.trim().to_string();
                        if id.is_empty() {
                            return None;
                        }
                        let label = c
                            .get("label")
                            .and_then(|v| v.as_str())
                            .unwrap_or(&id)
                            .to_string();
                        let kind = c
                            .get("kind")
                            .and_then(|v| v.as_str())
                            .unwrap_or(&id)
                            .to_string();
                        let variant = c
                            .get("variant")
                            .and_then(|v| v.as_str())
                            .map(String::from);
                        let shortcut = c
                            .get("shortcut")
                            .and_then(|v| v.as_str())
                            .map(String::from);
                        let metadata = c
                            .get("metadata")
                            .and_then(|v| v.as_object())
                            .cloned()
                            .unwrap_or_default();
                        Some(DecisionChoice {
                            id,
                            label,
                            kind,
                            variant,
                            shortcut,
                            metadata,
                        })
                    })
                    .collect()
            })
            .filter(|v: &Vec<DecisionChoice>| !v.is_empty())
            .unwrap_or_else(default_decision_choices);
        let metadata = req
            .get("metadata")
            .filter(|v| v.is_object())
            .cloned()
            .unwrap_or_else(|| Value::Object(Map::new()));

        let decision = Decision {
            decision_id: dec_id.clone(),
            item_id,
            title,
            summary,
            made_by,
            worker_id,
            rule_pattern,
            tool,
            action_kind,
            confidence,
            source_refs,
            choices,
            status: "pending".to_string(),
            chosen_id: None,
            responses: Vec::new(),
            metadata,
            created_at: now_iso_utc(),
        };

        {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            if let Some(open) = guard.decisions.get(&dec_id).filter(|open| !by_the_app && open.chosen_id.is_none()) {
                let same = (&open.title, &open.summary, &open.choices, &open.metadata) == (&decision.title, &decision.summary, &decision.choices, &decision.metadata);
                return if same { Ok(json!({ "ok": true, "decision": open })) } else { Err(number_taken()) };
            }
            guard.decisions.insert(dec_id, decision.clone());
        }

        self.broadcast_ws(&json!({
            "type": "decision:updated",
            "decision": decision,
            "state": self.http_state_snapshot(),
        }));

        Ok(json!({
            "ok": true,
            "decision": decision,
        }))
    }

    pub fn list_decisions(&self, status_filter: Option<&str>) -> Value {
        let decisions: Vec<Decision> = {
            let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
            guard
                .decisions
                .values()
                .filter(|d| match status_filter {
                    None => true,
                    Some("pending") => {
                        d.chosen_id.is_none()
                            && matches!(d.status.as_str(), "pending" | "open" | "")
                    }
                    Some("resolved") => d.chosen_id.is_some(),
                    Some(s) => d.status == s,
                })
                .cloned()
                .collect()
        };
        let rules = self.list_auto_approve_rules();
        json!({
            "ok": true,
            "decisions": decisions,
            "auto_approve_rules": rules,
        })
    }

    pub fn delete_decision(&self, decision_id: &str) -> Result<Value, ServiceError> {
        let needle = decision_id.trim();
        if needle.is_empty() {
            return Err(ServiceError::BadRequest("decision_id required".to_string()));
        }
        let removed = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            if let Some(d) = guard.decisions.remove(needle) {
                Some(d)
            } else if let Some(key) = guard
                .decisions
                .values()
                .find(|d| d.item_id == needle)
                .map(|d| d.decision_id.clone())
            {
                guard.decisions.remove(&key)
            } else {
                None
            }
        };
        let Some(removed_dec) = removed else {
            return Err(ServiceError::NotFound(format!("unknown decision: {needle}")));
        };
        self.broadcast_ws(&json!({
            "type": "decision:deleted",
            "decision_id": removed_dec.decision_id,
            "state": self.http_state_snapshot(),
        }));
        Ok(json!({
            "ok": true,
            "deleted": true,
            "decision_id": removed_dec.decision_id,
        }))
    }

    pub fn clear_decisions(&self) -> Value {
        let removed_count = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            let n = guard.decisions.len();
            guard.decisions.clear();
            n
        };
        self.broadcast_ws(&json!({
            "type": "decisions:cleared",
            "removed": removed_count,
            "state": self.http_state_snapshot(),
        }));
        json!({
            "ok": true,
            "removed": removed_count,
        })
    }

    pub fn clear_desk_events(&self) -> Value {
        let removed_count = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            let n = guard.desk_events.len();
            guard.desk_events.clear();
            n
        };
        self.broadcast_ws(&json!({
            "type": "desk:cleared",
            "removed": removed_count,
            "state": self.http_state_snapshot(),
        }));
        json!({
            "ok": true,
            "removed": removed_count,
        })
    }

    pub fn decision_respond(
        &self,
        decision_id: &str,
        choice_id: &str,
        modality: Option<&str>,
        actor: Option<&str>,
        metadata: Option<Value>,
    ) -> Result<Value, ServiceError> {
        let raw_dec_id = decision_id.trim();
        let cid = choice_id.trim();
        if raw_dec_id.is_empty() {
            return Err(ServiceError::NotFound("unknown decision: (missing)".to_string()));
        }
        if cid.is_empty() {
            return Err(ServiceError::BadRequest(
                "decision_respond requires choice_id".to_string(),
            ));
        }

        let norm_modality = modality
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("click")
            .to_string();
        let norm_actor = actor
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("actor:local")
            .to_string();

        // Only a decision that was already asked can be answered. A response never creates one,
        // so nothing can ask and answer in one call.
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        let resolved_id = if guard.decisions.contains_key(raw_dec_id) {
            raw_dec_id.to_string()
        } else if let Some(alt_id) = guard
            .decisions
            .values()
            .find(|d| d.item_id == raw_dec_id)
            .map(|d| d.decision_id.clone())
        {
            alt_id
        } else {
            return Err(ServiceError::NotFound(format!(
                "unknown decision: {raw_dec_id}"
            )));
        };

        let decision = guard
            .decisions
            .get_mut(&resolved_id)
            .ok_or_else(|| ServiceError::NotFound(format!("unknown decision: {resolved_id}")))?;
        // Not by comparing with who asked: anyone can write that name, and the person's own answer would be refused.
        if !matches!(norm_actor.as_str(), "actor:local" | "user" | "person" | "actor:person") && !crate::grants::resolve_user_session(self, Some(&norm_actor)).may(crate::grants::Grant::AnswerQuestions) {
            return Err(ServiceError::Forbidden("Only the person can answer a question.".to_string()));
        }

        let choice = decision
            .choices
            .iter()
            .find(|c| c.id == cid || c.kind == cid)
            .cloned()
            .ok_or_else(|| {
                ServiceError::BadRequest(format!(
                    "unknown choice '{cid}' for decision '{resolved_id}'"
                ))
            })?;

        let choice_kind = if !choice.kind.trim().is_empty() {
            choice.kind.trim().to_lowercase()
        } else {
            choice.id.trim().to_lowercase()
        };

        // The page inside the app sends an answer over more than one line. The same one counts once, until it is asked anew.
        let again = decision.chosen_id.as_deref() == Some(choice.id.as_str());
        let before = decision.clone();
        let mut worker_jump = Value::Null;
        match choice_kind.as_str() {
            "always_auto_run" | "approve" | "approved" => {
                decision.status = "approved".to_string();
                decision.chosen_id = Some(choice.id.clone());
            }
            "jump_to_worker" => {
                worker_jump = json!({
                    "worker_id": decision.worker_id,
                    "decision_id": resolved_id,
                    "actor": norm_actor,
                    "modality": norm_modality,
                });
                decision.status = "jumped".to_string();
                decision.chosen_id = Some(choice.id.clone());
            }
            "dismiss" | "dismissed" | "reject" | "rejected" => {
                decision.status = "dismissed".to_string();
                decision.chosen_id = Some(choice.id.clone());
            }
            _ => {
                decision.status = choice.id.clone();
                decision.chosen_id = Some(choice.id.clone());
            }
        }

        let response_record = DecisionResponseRecord {
            decision_id: resolved_id.clone(),
            choice_id: choice.id.clone(),
            choice_kind: choice_kind.clone(),
            choice_label: if choice.label.is_empty() {
                choice.id.clone()
            } else {
                choice.label.clone()
            },
            modality: norm_modality.clone(),
            actor: norm_actor.clone(),
            at: now_iso_utc(),
            metadata: metadata.unwrap_or_else(|| Value::Object(Map::new())),
        };
        if !again {
            decision.responses.push(response_record.clone());
        }
        let decision_snapshot = decision.clone();
        drop(guard);

        let auto_rule = if choice_kind != "always_auto_run" {
            None
        } else if again {
            self.list_auto_approve_rules().into_iter().find(|rule| rule.source_decision_id == resolved_id)
        } else {
            let kept = self.record_auto_approve_rule(&decision_snapshot, &choice, &norm_actor, &norm_modality);
            if kept.is_err() {
                // Nothing was done, so the question is open as before, and the next press counts.
                let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
                if let Some(now) = guard.decisions.get_mut(&resolved_id).filter(|now| now.chosen_id == decision_snapshot.chosen_id) {
                    *now = before;
                }
            }
            Some(kept?)
        };

        let execution = if again {
            json!({ "executed": false, "ok": true, "kind": "recorded", "summary": "Answered already" })
        } else {
            crate::decision_exec::execute_decision_action(self, &decision_snapshot, &choice, &choice_kind)
        };

        let result = json!({
            "ok": true,
            "decision_id": resolved_id,
            "choice_id": choice.id,
            "choice_kind": choice_kind,
            "status": decision_snapshot.status,
            "modality": norm_modality,
            "actor": norm_actor,
            "response": response_record,
            "decision": decision_snapshot,
            "auto_rule": auto_rule,
            "worker_jump": worker_jump,
            "execution": execution,
        });
        if again {
            return Ok(result);
        }
        self.broadcast_ws(&json!({
            "type": "decision:resolved",
            "decision_id": result["decision_id"],
            "choice_id": result["choice_id"],
            "choice_kind": result["choice_kind"],
            "decision": result["decision"],
            "execution": result["execution"],
            "state": self.http_state_snapshot(),
        }));
        Ok(result)
    }

    // ---------------------------------------------------------------- WebSocket Fan-Out Broadcast

    pub fn subscribe_ws(&self) -> (u64, mpsc::Receiver<String>) {
        self.subscribe_ws_for_surface(None)
    }

    /// Only an explicit /ws binding may receive a surface's private output.
    /// Desk SSE and ordinary WebSocket subscriptions stay unbound.
    pub fn subscribe_ws_for_surface(&self, surface: Option<&str>) -> (u64, mpsc::Receiver<String>) {
        let surface = surface.filter(|s| !s.trim().is_empty()).map(str::to_owned);
        let id = NEXT_WS_SUBSCRIBER_ID.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = mpsc::channel();
        if let Ok(mut guard) = self.ws_subscribers.lock() {
            guard.push(WsSubscriber { id, surface: surface.clone(), tx });
        }
        if let Some(payload) = surface.as_deref().and_then(|id| self.device_sync().note_surface_connected(id)) {
            self.voice_runtime().leave_this_mac();
            self.broadcast_ws(&json!({"type":"devices.attention_changed","payload":payload}));
        }
        (id, rx)
    }

    pub fn unsubscribe_ws(&self, id: u64) {
        if let Ok(mut guard) = self.ws_subscribers.lock() {
            let surface = guard.iter().find(|sub| sub.id == id).and_then(|sub| sub.surface.clone());
            guard.retain(|sub| sub.id != id);
            if let Some(surface) = surface.filter(|name| !guard.iter().any(|s| s.surface.as_ref() == Some(name))) {
                self.device_sync().note_surface_disconnected(&surface);
            }
        }
    }

    pub(crate) fn ws_subscriber_count(&self) -> usize {
        self.ws_subscribers.lock().map(|g| g.len()).unwrap_or(0)
    }

    pub(crate) fn ask_what_ais_do(&self, req: &Value) -> Result<Value, String> {
        if !Self::may_look_at_this_computer() {
            return Err("this service does not look at this computer".to_string());
        }
        self.ask_the_records(req)
    }

    /// `tool:actor-rows-from-ai-sessions` reads what the AIs' own programs keep.
    pub(crate) fn ask_the_records(&self, req: &Value) -> Result<Value, String> {
        let engine = self.engines.actor_discovery.as_ref().ok_or("libactor_discovery.dylib not loaded")?;
        engine.call(engine.doing_json, req)
    }

    /// Every AI connected now, with the names its program gives its chat (`{"T3CODE_THREAD_ID": "…"}`).
    pub(crate) fn connected_chats(&self) -> Vec<(String, HashMap<String, String>)> {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let names = |l: &Listener| l.where_map.iter().filter_map(|(k, v)| Some((k.clone(), v.as_str()?.to_string()))).collect();
        guard.listeners.values().filter(|l| l.present > 0).map(|l| (l.client.clone(), names(l))).collect()
    }

    /// Count subscribers that accepted the message. Rendering is a separate acknowledgement.
    pub fn broadcast_ws(&self, message: &Value) -> usize {
        self.moments.message(message);
        self.send_ws(None, message)
    }

    pub fn send_ws_to_surface(&self, surface_id: &str, message: &Value) -> usize {
        if surface_id.trim().is_empty() { return 0; }
        self.send_ws(Some(surface_id), message)
    }

    pub(crate) fn send_speech_to_surface(&self, surface: &str, message: &Value) -> bool {
        if surface.is_empty() { return false; }
        let Ok(mut subscribers) = self.ws_subscribers.lock() else { return false; };
        let text = message.to_string();
        while let Some(index) = subscribers.iter().rposition(|sub| sub.surface.as_deref() == Some(surface)) {
            if subscribers[index].tx.send(text.clone()).is_ok() { return true; }
            subscribers.remove(index);
        }
        false
    }

    fn send_ws(&self, surface: Option<&str>, message: &Value) -> usize {
        let Ok(serialized) = serde_json::to_string(message) else { return 0 };
        let Ok(mut guard) = self.ws_subscribers.lock() else { return 0 };
        let mut sent = 0;
        guard.retain(|sub| {
            if surface.is_some() && sub.surface.as_deref() != surface { return true; }
            let accepted = sub.tx.send(serialized.clone()).is_ok();
            sent += usize::from(accepted);
            accepted
        });
        sent
    }

    // ---------------------------------------------------------------- Coordinator Desk Ring Buffer

    pub fn list_desk_events(&self, after_seq: Option<u64>, limit: Option<usize>) -> Value {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let mut filtered: Vec<DeskEvent> = guard
            .desk_events
            .iter()
            .filter(|ev| after_seq.map(|s| ev.seq > s).unwrap_or(true))
            .cloned()
            .collect();
        let total = guard.desk_events.len();
        let latest_seq = guard.desk_events.back().map(|ev| ev.seq).unwrap_or(0);
        if let Some(lim) = limit {
            if filtered.len() > lim {
                let start = filtered.len() - lim;
                filtered = filtered.split_off(start);
            }
        }
        json!({
            "ok": true,
            "events": filtered,
            "total": total,
            "latest_seq": latest_seq,
            "max_events": DESK_EVENTS_MAX,
        })
    }

    pub fn append_or_update_desk_event(&self, raw: &Map<String, Value>) -> Result<Value, ServiceError> {
        let text = raw
            .get("text")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let source_refs = raw
            .get("source_refs")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        let mentions = raw
            .get("mentions")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        let worker_id = raw
            .get("worker_id")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let decision_id = raw
            .get("decision_id")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let reply_to = raw
            .get("reply_to")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());

        let opens = opt_trimmed_string(raw.get("opens"));

        if text.trim().is_empty() && source_refs.is_empty() && worker_id.is_none() {
            return Err(ServiceError::BadRequest(
                "desk event requires non-empty text, worker_id, or source_refs".to_string(),
            ));
        }

        let role = raw.get("role").and_then(|v| v.as_str()).unwrap_or("");
        let mine = raw
            .get("mine")
            .and_then(|v| v.as_bool())
            .unwrap_or(role == "user");
        let actor_id = raw
            .get("actor_id")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| {
                if mine {
                    "user".to_string()
                } else if !role.is_empty() {
                    role.to_string()
                } else {
                    "coordinator".to_string()
                }
            });
        let actor_name = raw
            .get("actor_name")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| {
                if mine {
                    "You".to_string()
                } else if actor_id == "coordinator" || actor_id == "assistant" {
                    "Coordinator".to_string()
                } else {
                    actor_id.clone()
                }
            });
        let modality = raw
            .get("modality")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "typed".to_string());
        let mut speaker_id = raw
            .get("speaker_id")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let mut speaker_name = raw
            .get("speaker_name")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty() && !Self::is_generic_speaker_label(s));
        let mut speaker_verified = raw.get("speaker_verified").and_then(|v| v.as_bool());
        let speaker = raw.get("speaker").filter(|s| mine && modality == "voice" && s.is_object()).cloned();
        if let Some(checked) = &speaker {
            speaker_name = checked["name"].as_str().map(str::to_owned);
            speaker_verified = Some(checked["sure"] == true && checked["checked"] == true);
        } else if mine && (speaker_name.is_none() || speaker_id.is_none()) {
            if let Some(resolved) = self.resolve_turn_speaker_identity(
                speaker_id.as_deref(),
                speaker_name.as_deref(),
                speaker_verified,
            ) {
                if speaker_id.is_none() {
                    speaker_id = resolved.speaker_id;
                }
                if speaker_name.is_none() {
                    speaker_name = Some(resolved.display_name);
                }
                if speaker_verified.is_none() && modality == "voice" && resolved.verified_voice_signature {
                    speaker_verified = Some(true);
                }
            }
        }
        let partial = raw.get("partial").and_then(|v| v.as_bool()).unwrap_or(false);
        let ts_iso = raw
            .get("ts_iso")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(now_iso_utc);
        let explicit_id = raw
            .get("id")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());

        let now_ms = now_unix_ms();
        let (stored, updated) = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());

            // 1. Update in-place if an explicit ID matches an existing event.
            let matched_idx = explicit_id
                .as_ref()
                .and_then(|eid| guard.desk_events.iter().position(|ev| &ev.id == eid))
                .or_else(|| {
                    // 2. For streaming voice without a stable ID, reuse the trailing partial bubble
                    // from the same speaker side (`ev.mine == mine`) + modality so live partials update cleanly.
                    if modality == "voice" {
                        guard.desk_events.iter().rposition(|ev| {
                            ev.partial && ev.mine == mine && ev.modality == "voice"
                        })
                    } else {
                        None
                    }
                })
                .or_else(|| {
                    // 3. 6-second finalized same-speaker voice dedup guard (prevents dual-writer duplicates
                    // even if actor_id differs between "user" and "actor:person"!).
                    if !partial && modality == "voice" {
                        let norm = text.trim();
                        guard.desk_events.iter().rposition(|ev| {
                            !ev.partial
                                && ev.mine == mine
                                && ev.modality == "voice"
                                && ev.text.trim().eq_ignore_ascii_case(norm)
                                && (now_ms - ev.created_at_ms).abs() <= 6_000
                        })
                    } else {
                        None
                    }
                });

            if let Some(idx) = matched_idx {
                let ev = &mut guard.desk_events[idx];
                ev.ts_iso = ts_iso;
                ev.created_at_ms = now_ms;
                ev.actor_id = actor_id;
                ev.actor_name = actor_name;
                ev.mine = mine;
                ev.modality = modality;
                ev.text = text;
                ev.partial = partial;
                if speaker_id.is_some() {
                    ev.speaker_id = speaker_id;
                }
                if speaker.is_some() || speaker_name.is_some() {
                    ev.speaker_name = speaker_name;
                }
                if speaker.is_some() { ev.speaker = speaker; }
                if speaker_verified.is_some() {
                    ev.speaker_verified = speaker_verified;
                }
                if worker_id.is_some() {
                    ev.worker_id = worker_id;
                }
                if decision_id.is_some() {
                    ev.decision_id = decision_id;
                }
                if reply_to.is_some() {
                    ev.reply_to = reply_to;
                }
                if opens.is_some() {
                    ev.opens = opens;
                }
                if !source_refs.is_empty() {
                    ev.source_refs = source_refs;
                }
                if !mentions.is_empty() {
                    ev.mentions = mentions;
                }
                (ev.clone(), true)
            } else {
                let seq = guard.next_desk_seq;
                guard.next_desk_seq += 1;
                let id = explicit_id.unwrap_or_else(|| format!("desk:{seq}"));
                let ev = DeskEvent {
                    id,
                    seq,
                    ts_iso,
                    created_at_ms: now_ms,
                    actor_id,
                    actor_name,
                    mine,
                    modality,
                    text,
                    partial,
                    speaker_id,
                    speaker_name,
                    speaker_verified,
                    speaker,
                    worker_id,
                    decision_id,
                    reply_to,
                    opens,
                    source_refs,
                    mentions,
                };
                guard.desk_events.push_back(ev.clone());
                while guard.desk_events.len() > DESK_EVENTS_MAX {
                    guard.desk_events.pop_front();
                }
                (ev, false)
            }
        };

        self.broadcast_ws(&json!({
            "type": "desk:event",
            "event": stored,
            "updated": updated,
        }));

        Ok(json!({
            "ok": true,
            "event": stored,
            "updated": updated,
        }))
    }

    pub fn send_desk_message(&self, raw: &Map<String, Value>) -> Result<Value, ServiceError> {
        let text = raw
            .get("text")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();
        let links: Vec<String> = raw
            .get("links")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .unwrap_or_default();
        let raw_target_actor_ids: Vec<String> = raw
            .get("target_actor_ids")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .unwrap_or_default();
        let had_explicit_targets = !raw_target_actor_ids.is_empty();
        let (target_actor_ids, skipped_kicked) = self.filter_kicked_targets(&raw_target_actor_ids);

        if text.is_empty() && links.is_empty() {
            return Err(ServiceError::BadRequest(
                "desk send requires non-empty text or links".to_string(),
            ));
        }

        let mut event_obj = Map::new();
        if let Some(id) = raw.get("id").cloned() {
            event_obj.insert("id".to_string(), id);
        }
        event_obj.insert("actor_id".to_string(), Value::String("user".to_string()));
        event_obj.insert("actor_name".to_string(), Value::String("You".to_string()));
        event_obj.insert("mine".to_string(), Value::Bool(true));
        event_obj.insert(
            "modality".to_string(),
            raw.get("modality")
                .cloned()
                .unwrap_or_else(|| Value::String("typed".to_string())),
        );
        event_obj.insert("text".to_string(), Value::String(text.clone()));
        event_obj.insert("partial".to_string(), Value::Bool(false));
        if target_actor_ids.len() == 1 {
            event_obj.insert(
                "worker_id".to_string(),
                Value::String(target_actor_ids[0].clone()),
            );
        }
        if let Some(reply_to) = raw.get("reply_to").cloned() {
            event_obj.insert("reply_to".to_string(), reply_to);
        }
        if let Some(mentions) = raw.get("mentions").cloned() {
            event_obj.insert("mentions".to_string(), mentions);
        }
        if !links.is_empty() {
            let refs = links
                .iter()
                .map(|url| json!({ "label": url, "url": url }))
                .collect();
            event_obj.insert("source_refs".to_string(), Value::Array(refs));
        }

        // The web composer can send dictation, but it cannot certify a voice.
        let spoken = event_obj["modality"] == "voice";
        if spoken {
            event_obj.insert("speaker".into(), json!(crate::voice::speaker_gate::Speaker::default()));
        }
        let stored = self.append_or_update_desk_event(&event_obj)?;

        let routed = self
            .route_turn(&json!({
                "text": text,
                "modality": if spoken { "voice" } else { "typed" },
                "target_actor_ids": target_actor_ids,
            }))
            .ok();

        let should_forward = raw
            .get("forward_upstream")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        let all_targets_kicked = had_explicit_targets && target_actor_ids.is_empty();
        if should_forward && !all_targets_kicked {
            self.tell(&text, &target_actor_ids, Some(if spoken { "voice" } else { "text" }));
        }

        let mut resp = json!({
            "ok": true,
            "event": stored["event"],
            "updated": stored["updated"],
            "target_actor_ids": target_actor_ids,
            "routed": routed,
            "forwarded_upstream": false,
        });
        if !skipped_kicked.is_empty() {
            resp["skipped_kicked"] = json!(skipped_kicked);
        }
        Ok(resp)
    }

    // ---------------------------------------------------------------- Turn Router (Native FFI)

    pub fn route_turn(&self, req: &Value) -> Result<Value, ServiceError> {
        if let Some(router) = &self.engines.turn_router {
            router
                .route(req)
                .map_err(|e| ServiceError::Internal(format!("turn_router ffi error: {e}")))
        } else {
            Err(ServiceError::NotFound(
                "libturn_router.dylib is not loaded".to_string(),
            ))
        }
    }

    // ---------------------------------------------------------------- Space Layer Engine (libspace_layer_engine.dylib)

    pub fn space_layer_filter(&self, req: &Value) -> Result<Value, ServiceError> {
        let Some(sl) = &self.engines.space_layer else {
            return Err(ServiceError::Internal(
                "libspace_layer_engine.dylib is not loaded".to_string(),
            ));
        };
        // Without items of its own, a caller is asking about the layers saved on this Mac.
        let mut full = req.as_object().cloned().unwrap_or_default();
        full.entry("now").or_insert_with(|| json!(now_unix_ms() as f64 / 1000.0));
        let from_disk = !full.contains_key("items");
        if from_disk {
            let saved: Map<String, Value> = fs::read_to_string(self.data_dir_resolved().join("space-layers.json"))
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
                .unwrap_or_default();
            full.insert("items".to_string(), saved.into_iter().map(|(_, item)| item).collect());
            if let Some(space) = full.get("space_id").cloned() {
                full.entry("space_ids").or_insert_with(|| json!([space]));
            }
        }
        let full = Value::Object(full);
        let mut reply = sl
            .filter_layers(&full)
            .map_err(|e| ServiceError::Internal(format!("space_layer_engine ffi error: {e}")))?;
        if let Some(e) = reply.get("error").and_then(|v| v.as_str()) {
            return Err(ServiceError::BadRequest(e.to_string()));
        }
        if from_disk {
            let kept: Vec<Value> = reply["kept_indices"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|i| full["items"].get(i.as_u64()? as usize).cloned())
                .collect();
            reply["items"] = json!(kept);
        }
        Ok(reply)
    }

    pub fn space_layer_algebra(&self, req: &Value) -> Result<Value, ServiceError> {
        let Some(sl) = &self.engines.space_layer else {
            return Err(ServiceError::Internal(
                "libspace_layer_engine.dylib is not loaded".to_string(),
            ));
        };
        sl.layer_algebra(req)
            .map_err(|e| ServiceError::Internal(format!("space_layer_engine ffi error: {e}")))
    }

    pub fn space_layer_merge(&self, req: &Value) -> Result<Value, ServiceError> {
        let Some(sl) = &self.engines.space_layer else {
            return Err(ServiceError::Internal(
                "libspace_layer_engine.dylib is not loaded".to_string(),
            ));
        };
        sl.merge_lww(req)
            .map_err(|e| ServiceError::Internal(format!("space_layer_engine ffi error: {e}")))
    }

    pub fn space_layer_member(&self, req: &Value) -> Result<Value, ServiceError> {
        let Some(sl) = &self.engines.space_layer else {
            return Err(ServiceError::Internal(
                "libspace_layer_engine.dylib is not loaded".to_string(),
            ));
        };
        sl.member_now(req)
            .map_err(|e| ServiceError::Internal(format!("space_layer_engine ffi error: {e}")))
    }

    pub fn space_layer_cursors(&self, req: &Value) -> Result<Value, ServiceError> {
        let Some(sl) = &self.engines.space_layer else {
            return Err(ServiceError::Internal(
                "libspace_layer_engine.dylib is not loaded".to_string(),
            ));
        };
        sl.cursor_algebra(req)
            .map_err(|e| ServiceError::Internal(format!("space_layer_engine ffi error: {e}")))
    }

    // ---------------------------------------------------------------- Marks Engine (libmarks_engine.dylib)

    pub fn marks_engine_loaded(&self) -> bool {
        self.engines.marks.is_some()
    }

    pub fn marks_parse(&self, req: &Value) -> Result<Value, ServiceError> {
        let Some(mk) = &self.engines.marks else {
            return Err(ServiceError::Internal(
                "libmarks_engine.dylib is not loaded".to_string(),
            ));
        };
        mk.parse(req)
            .map_err(|e| ServiceError::Internal(format!("marks_engine ffi error: {e}")))
    }

    pub fn marks_to_frame(&self, req: &Value) -> Result<Value, ServiceError> {
        let Some(mk) = &self.engines.marks else {
            return Err(ServiceError::Internal(
                "libmarks_engine.dylib is not loaded".to_string(),
            ));
        };
        mk.to_frame(req)
            .map_err(|e| ServiceError::Internal(format!("marks_engine ffi error: {e}")))
    }

    pub fn marks_format_line(&self, req: &Value) -> Result<Value, ServiceError> {
        let Some(mk) = &self.engines.marks else {
            return Err(ServiceError::Internal(
                "libmarks_engine.dylib is not loaded".to_string(),
            ));
        };
        mk.format_line(req)
            .map_err(|e| ServiceError::Internal(format!("marks_engine ffi error: {e}")))
    }

    pub fn marks_normalize_op(&self, req: &Value) -> Result<Value, ServiceError> {
        let Some(mk) = &self.engines.marks else {
            return Err(ServiceError::Internal(
                "libmarks_engine.dylib is not loaded".to_string(),
            ));
        };
        mk.normalize_op(req)
            .map_err(|e| ServiceError::Internal(format!("marks_engine ffi error: {e}")))
    }

    pub fn marks_attention_region(&self, req: &Value) -> Result<Value, ServiceError> {
        let Some(mk) = &self.engines.marks else {
            return Err(ServiceError::Internal(
                "libmarks_engine.dylib is not loaded".to_string(),
            ));
        };
        mk.attention_region(req)
            .map_err(|e| ServiceError::Internal(format!("marks_engine ffi error: {e}")))
    }

    // ---------------------------------------------------------------- Screen-Layer Subsystem Accessors

    pub fn discovery_roots_list(&self) -> Vec<PathBuf> {
        discovery_roots()
    }

    pub fn data_dir_resolved(&self) -> PathBuf {
        self.data_dir_path()
            .unwrap_or_else(crate::computer_rpc::desks::default_data_dir)
    }

    pub fn screen_items_store(&self) -> &RwLock<crate::screen_items_ops::ItemsMarksStore> {
        &self.screen_items
    }

    pub fn screen_drafts_store(&self) -> &RwLock<crate::screen_drafts::DraftsPatchesStore> {
        &self.screen_drafts
    }

    pub fn screen_safety_store(&self) -> &RwLock<crate::screen_safety_a11y::SafetyA11yStore> {
        &self.screen_safety
    }

    pub fn screen_audio_store(&self) -> &RwLock<crate::screen_audio_share::AudioShareStore> {
        &self.screen_audio
    }

    pub fn active_layer_path(&self) -> String {
        self.inner
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .active_layer_path
            .clone()
    }

    pub fn list_layers_raw(&self) -> Vec<Value> {
        self.inner
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .layers
            .clone()
    }

    pub fn ensure_layer_exists(&self, layer_path: &str, made_by: &str, name: Option<&str>) {
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        crate::screen_layer::ensure_layer_in(&mut guard.layers, layer_path, made_by, name);
    }

    pub fn list_comments_for_item(&self, item_id: &str) -> Vec<crate::screen_layer::BoardComment> {
        self.inner
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .comments_by_item
            .get(item_id)
            .cloned()
            .unwrap_or_default()
    }

    /// Everything on the screen that is there again after a restart, each under the name of its file.
    pub(crate) fn each_kept(&self, visit: &mut dyn FnMut(&'static str, &mut dyn Keep)) {
        visit("lines", &mut self.screen_items.write().unwrap_or_else(|e| e.into_inner()).marks);
        {
            let mut own = self.screen_safety.write().unwrap_or_else(|e| e.into_inner());
            visit("pens", &mut own.styles);
            visit("tools", &mut own.tools);
            visit("replays", &mut own.sessions);
        }
        let mut board = self.inner.write().unwrap_or_else(|e| e.into_inner());
        visit("shown-folders", &mut board.shown_folders);
        visit("items", &mut board.placed_items);
        visit("layers", &mut board.layers);
        visit("links", &mut board.links);
        visit("comments", &mut board.comments_by_item);
    }

    /// Lines taken off long ago, questions nobody waits for any more, captions, and what a friend put there.
    pub(crate) fn forget_what_is_over(&self, now: f64) {
        let mut items = self.screen_items.write().unwrap_or_else(|e| e.into_inner());
        if !items.marks.is_empty() {
            crate::on_your_screen::forget_long_gone(&mut items.marks, now);
        }
        let mut board = self.inner.write().unwrap_or_else(|e| e.into_inner());
        if !board.placed_items.is_empty() {
            board.placed_items.retain(|item| item["persistence"] != "ephemeral" && item["kind"] != "voice-line" && !is_question(item));
        }
    }

    /// A step back can still bring up yesterday's page. A page on the board never expires.
    pub(crate) fn tidy_shown_pages(&self) {
        let Ok(data) = self.data_dir_resolved().canonicalize() else { return };
        let pages = data.join("shown-pages");
        if !pages.symlink_metadata().is_ok_and(|m| m.is_dir()) {
            return;
        }
        let Ok(entries) = fs::read_dir(pages) else { return };
        let mut old = HashSet::new();
        for entry in entries.flatten() {
            let Ok(info) = entry.metadata() else { continue };
            let age = info.modified().ok().and_then(|t| t.elapsed().ok());
            if info.is_dir() && age.is_some_and(|d| d.as_secs() > 86400) {
                old.insert(entry.path());
            }
        }
        if old.is_empty() {
            return;
        }
        let mut board = self.inner.write().unwrap_or_else(|e| e.into_inner());
        for item in board.placed_items.iter() {
            let Some(url) = item["data"]["url"].as_str() else { continue };
            let Some((_, rest)) = url.split_once("/shown/") else { continue };
            if let Some(folder) = board.shown_folders.get(rest.split('/').next().unwrap_or("")) {
                for dir in folder.ancestors() {
                    old.remove(dir);
                }
            }
        }
        old.retain(|dir| fs::remove_dir_all(dir).is_ok());
        if !old.is_empty() {
            board.shown_folders.retain(|_, folder| !folder.ancestors().any(|dir| old.contains(dir)));
        }
    }

    pub(crate) fn shown_folder(&self, key: &str) -> Option<PathBuf> {
        self.inner.read().unwrap_or_else(|e| e.into_inner()).shown_folders.get(key).cloned()
    }

    /// The name a folder is served under. Nobody can guess it, and it stays the same.
    pub(crate) fn key_for_folder(&self, folder: PathBuf) -> String {
        let mut board = self.inner.write().unwrap_or_else(|e| e.into_inner());
        if let Some((key, _)) = board.shown_folders.iter().find(|(_, path)| **path == folder) {
            return key.clone();
        }
        let key = crate::surfaces_party::random_hex(16);
        board.shown_folders.insert(key.clone(), folder);
        key
    }

    pub fn snapshot_placed_items(&self) -> Vec<Value> {
        self.inner
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .placed_items
            .clone()
    }

    pub fn get_placed_item(&self, item_id: &str) -> Option<Value> {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        guard
            .placed_items
            .iter()
            .find(|it| {
                it.get("id").and_then(|v| v.as_str()) == Some(item_id)
                    || it.get("item_id").and_then(|v| v.as_str()) == Some(item_id)
            })
            .cloned()
    }

    pub fn upsert_board_item(&self, item: Value) -> Value {
        let id = item.get("id").or_else(|| item.get("item_id")).and_then(Value::as_str).unwrap_or("").to_owned();
        self.upsert_board_item_with(&id, |_| item).1
    }

    /// Work from the last saved item under the same lock. Two answers arriving together get different versions.
    pub(crate) fn upsert_board_item_with(
        &self,
        id: &str,
        make: impl FnOnce(Option<&Value>) -> Value,
    ) -> (Option<Value>, Value) {
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        let is_it = |it: &Value| !id.is_empty() && (it["id"] == id || it["item_id"] == id);
        let previous = guard.placed_items.iter().find(|it| is_it(it)).cloned();
        let mut item = make(previous.as_ref());
        if let Some(before) = &previous {
            keep_own(before, &mut item);
            guard.placed_items.retain(|it| !is_it(it));
        }
        guard.placed_items.push(item.clone());
        drop(guard);
        self.tell_sticker(&item);
        (previous, item)
    }

    pub fn mutate_board_item<F>(&self, item_id: &str, f: F) -> Option<Value>
    where
        F: FnOnce(&mut Map<String, Value>),
    {
        let changed = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            let row = guard.placed_items.iter_mut().find(|it| {
                it.get("id").and_then(|v| v.as_str()) == Some(item_id)
                    || it.get("item_id").and_then(|v| v.as_str()) == Some(item_id)
            })?;
            f(row.as_object_mut()?);
            row.clone()
        };
        self.tell_sticker(&changed);
        Some(changed)
    }

    pub fn remove_board_item(&self, item_id: &str) -> Option<Value> {
        let removed = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            let pos = guard.placed_items.iter().position(|it| {
                it.get("id").and_then(|v| v.as_str()) == Some(item_id)
                    || it.get("item_id").and_then(|v| v.as_str()) == Some(item_id)
            })?;
            guard.placed_items.remove(pos)
        };
        if is_sticker(&removed) {
            self.tell_sticker_gone(item_id);
        }
        Some(removed)
    }

    /// Every sticker as it is stored now, for an app that has just connected.
    pub(crate) fn sticker_rows(&self) -> Vec<Value> {
        self.snapshot_placed_items().into_iter().filter(is_sticker).collect()
    }

    /// The app never asks about stickers: each one is sent when it is stored or changes.
    fn tell_sticker(&self, row: &Value) {
        if is_sticker(row) {
            self.computer_rpc.tell_app("sticker.show", row.clone());
        }
    }

    fn tell_sticker_gone(&self, id: &str) {
        self.computer_rpc.tell_app("sticker.clear", json!({ "id": id }));
    }

    pub fn get_lead_mode(&self) -> Value {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        json!({
            "ok": true,
            "lead_mode": guard.lead_mode.clone(),
        })
    }

    pub fn get_targeted_actors(&self) -> Value {
        self.whom_they_picked(&self.inner.read().unwrap_or_else(|e| e.into_inner()))
    }

    /// By the ids they have now, and by their lasting keys, which the app's list knows them by.
    fn whom_they_picked(&self, guard: &InnerState) -> Value {
        let mut told = crate::hub_ops::targeted_actors_payload(&self.ids_now(guard, &guard.picked));
        told["picked"] = json!(Self::keys_they_count_on(&guard.picked));
        told
    }

    pub fn targeted_actor_ids_snapshot(&self) -> Vec<String> {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        self.ids_now(&guard, &guard.picked)
    }

    /// The ids these have now: that of their row, or else their lasting key. It is asked with every piece of sound, so nobody is listed for it.
    fn ids_now(&self, guard: &InnerState, chosen: &[CountedOn]) -> Vec<String> {
        let now_s = self.monotonic_s();
        let is_here = |l: &Listener| l.present > 0 || self.is_active_listener(&guard.listeners, l, now_s) || self.chats.is_here_between_turns(&l.client);
        let is_seen = |id: &str| self.discovered_actors_cache.lock().unwrap_or_else(|e| e.into_inner()).1.iter().any(|row| row["id"] == id);
        let id_now = |one: &CountedOn| {
            let is_its = |id: &str| self.chats.key_of(id).is_none_or(|key| key == one.key || one.key.starts_with("seat:"));
            let has_row = |id: &&str| guard.listeners.get(*id).is_some_and(is_here) || guard.spawned_peers.contains_key(*id) || is_seen(id);
            let last = one.row["id"].as_str().filter(|id| is_its(id)).filter(has_row);
            let other = || guard.listeners.values().filter(|l| self.chats.key_of(&l.client).as_ref() == Some(&one.key) && is_here(l)).max_by(|a, b| (a.present > 0).cmp(&(b.present > 0)).then(a.active_s.total_cmp(&b.active_s)));
            last.or_else(|| other().map(|l| l.client.as_str())).or((!one.in_a_group).then_some(&one.key)).map(str::to_string)
        };
        let ids: Vec<String> = chosen.iter().filter_map(id_now).collect();
        // The last one in the group went. No word for it is for everybody.
        if ids.is_empty() && !chosen.is_empty() { vec![crate::hub_ops::NOBODY.to_string()] } else { ids }
    }

    /// These, as they are kept.
    fn picked(&self, who: &[String], in_a_group: bool) -> Vec<CountedOn> {
        let listed = if crate::hub_ops::is_somebody(who) { self.list_actors(None) } else { Value::Null };
        let rows = listed["actors"].as_array().map_or(&[][..], Vec::as_slice);
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let pick = |id: &String| {
            let is = crate::chats::who_is(rows, id).map(CountedOn::of);
            let key = is.as_ref().map(|is| is.key.clone()).or_else(|| self.chats.key_of(id)).or_else(|| self.identities.resolve_alias(id)).unwrap_or_else(|| id.clone());
            let one = guard.picked.iter().find(|one| one.key == key).cloned().or(is).unwrap_or(CountedOn { key, row: Value::Null, in_a_group });
            CountedOn { in_a_group: in_a_group && one.key != crate::hub_ops::NOBODY, ..one }
        };
        let mut picked = who.iter().map(pick).collect();
        Self::each_once(&mut picked);
        picked
    }

    pub fn set_targeted_actors(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        self.clicked(req, Instant::now())
    }

    /// Whom they clicked last counts, also when it takes longer to look up the one before.
    pub(crate) fn clicked(&self, req: &Map<String, Value>, at: Instant) -> Result<Value, ServiceError> {
        let raw = req.get("targeted_actor_ids").or_else(|| req.get("actor_ids"));
        let cleaned = crate::hub_ops::normalize_targeted_actor_ids(raw)
            .map_err(ServiceError::BadRequest)?;
        let (mut allowed, _skipped) = self.filter_kicked_targets(&cleaned);
        let is_for_nobody = req.get("nobody").and_then(Value::as_bool) == Some(true);
        if allowed.is_empty() && (is_for_nobody || !cleaned.is_empty()) {
            allowed.push(crate::hub_ops::NOBODY.to_string());
        }
        let picked = self.picked(&allowed, req.get("group") == Some(&Value::Bool(true)));
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        if guard.clicked_at.is_some_and(|last| last > at) { return Ok(self.whom_they_picked(&guard)); }
        guard.clicked_at = Some(at);
        let whom = |chosen: &[CountedOn]| chosen.iter().map(|one| (one.key.clone(), one.in_a_group)).collect::<Vec<_>>();
        if whom(&guard.picked) != whom(&picked) {
            self.save_picked(&picked);
            let before = std::mem::replace(&mut guard.picked, picked);
            guard.chosen_before.retain(|(until, _)| until.elapsed() < std::time::Duration::from_secs(600));
            guard.chosen_before.push((Instant::now(), before));
        }
        Ok(self.whom_they_picked(&guard))
    }

    /// From `then` on they talk with these. Whatever they have clicked since counts more.
    pub(crate) fn talks_with(&self, who: &[String], then: Instant) -> bool {
        let picked = self.picked(who, false);
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        if guard.chosen_before.last().is_some_and(|(until, _)| *until > then) { return false; }
        self.save_picked(&picked);
        let before = std::mem::replace(&mut guard.picked, picked);
        guard.chosen_before.push((then, before));
        true
    }

    /// Whom the person had chosen at that moment. What they said then is for those, also when they have clicked somebody else since.
    pub fn chosen_at(&self, then: Instant) -> Vec<String> {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let before = guard.chosen_before.iter().find(|(until, _)| then < *until);
        self.ids_now(&guard, before.map_or(&guard.picked, |(_, chosen)| chosen))
    }

    pub fn get_actor_filter(&self) -> Value {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let visible = crate::flow_dispatch::visible_placed_items(
            &guard.placed_items,
            guard.actor_filter.as_ref(),
        );
        json!({
            "filter": guard.actor_filter.clone(),
            "visible_count": visible.len(),
        })
    }

    pub fn set_actor_filter(&self, req: &Map<String, Value>) -> Value {
        let next = crate::flow_dispatch::normalize_actor_filter(&Value::Object(req.clone()));
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        guard.actor_filter = next.clone();
        let visible = crate::flow_dispatch::visible_placed_items(
            &guard.placed_items,
            guard.actor_filter.as_ref(),
        );
        json!({
            "filter": next,
            "visible_count": visible.len(),
        })
    }

    pub fn set_lead_mode(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let now_s = (now_unix_ms() as f64) / 1000.0;
        let updated = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            let next = crate::screen_layer::normalize_lead_mode(
                req,
                guard.lead_mode.as_object(),
                now_s,
            )
            .map_err(ServiceError::BadRequest)?;
            guard.lead_mode = next.clone();
            next
        };
        self.broadcast_ws(&json!({
            "type": "lead_mode",
            "lead_mode": updated,
        }));
        Ok(json!({
            "ok": true,
            "lead_mode": updated,
        }))
    }

    // ---------------------------------------------------------------- Screen-Layer Hot-Path State (Layers, Links, Comments, Speech Focus, Captions)

    pub fn list_layers(&self) -> Value {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        json!({
            "ok": true,
            "layers": guard.layers,
            "activeLayerPath": guard.active_layer_path,
            "active_layer": guard.active_layer_path,
        })
    }

    pub fn mutate_layers(&self, body: &Map<String, Value>, default_action: &str) -> Value {
        let (resp, broadcast_msg) = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            let inner = &mut *guard;
            let (_pub_layer, resp) = crate::screen_layer::apply_layers_op(
                &mut inner.layers,
                &mut inner.active_layer_path,
                body,
                default_action,
            );
            let bmsg = json!({
                "type": "layers",
                "layers": inner.layers,
                "activeLayerPath": inner.active_layer_path,
            });
            (resp, bmsg)
        };
        self.broadcast_ws(&broadcast_msg);
        resp
    }

    pub fn list_links(&self, item_id: Option<&str>) -> Value {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let links: Vec<&crate::screen_layer::BoardLink> = match item_id.filter(|s| !s.is_empty()) {
            Some(iid) => guard
                .links
                .iter()
                .filter(|l| l.from_id == iid || l.to_id == iid)
                .collect(),
            None => guard.links.iter().collect(),
        };
        json!({
            "ok": true,
            "links": links,
        })
    }

    pub fn create_link(&self, body: &Map<String, Value>) -> Result<Value, ServiceError> {
        let from_id = body
            .get("from_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        let to_id = body
            .get("to_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        if from_id.is_empty() || to_id.is_empty() {
            return Err(ServiceError::BadRequest(
                "from_id and to_id are required".to_string(),
            ));
        }
        if from_id == to_id {
            return Err(ServiceError::BadRequest(
                "cannot link an item to itself".to_string(),
            ));
        }
        let label = body
            .get("label")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();
        let made_by = body
            .get("made_by")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("actor:local")
            .trim()
            .to_string();
        let id = body
            .get("id")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(|s| s.trim().to_string())
            .unwrap_or_else(|| {
                let seq = NEXT_ITEM_SEQ.fetch_add(1, Ordering::Relaxed);
                format!("link:{:08x}", (now_unix_ms() as u64).wrapping_add(seq) & 0xffff_ffff)
            });

        let link = crate::screen_layer::BoardLink {
            id: id.clone(),
            from_id: from_id.to_string(),
            to_id: to_id.to_string(),
            label,
            made_by,
            created_at: now_iso_utc(),
        };
        {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            guard.links.retain(|l| l.id != id);
            guard.links.push(link.clone());
        }
        let link_val = serde_json::to_value(&link).unwrap_or(Value::Null);
        self.broadcast_ws(&json!({
            "type": "link:created",
            "link": link_val,
        }));
        Ok(json!({
            "ok": true,
            "link": link,
        }))
    }

    pub fn delete_link(&self, link_id: &str) -> Result<Value, ServiceError> {
        let lid = link_id.trim();
        if lid.is_empty() {
            return Err(ServiceError::NotFound("unknown link: ".to_string()));
        }
        let removed = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            let before = guard.links.len();
            guard.links.retain(|l| l.id != lid);
            guard.links.len() < before
        };
        if !removed {
            return Err(ServiceError::NotFound(format!("unknown link: {lid}")));
        }
        self.broadcast_ws(&json!({
            "type": "link:deleted",
            "id": lid,
        }));
        Ok(json!({
            "ok": true,
            "removed": true,
            "id": lid,
        }))
    }

    pub fn list_item_comments(&self, item_id: &str) -> Value {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let comments = guard
            .comments_by_item
            .get(item_id)
            .cloned()
            .unwrap_or_default();
        json!({
            "ok": true,
            "item_id": item_id,
            "comments": comments,
        })
    }

    pub fn add_item_comment(
        &self,
        item_id: &str,
        body: &Map<String, Value>,
    ) -> Result<Value, ServiceError> {
        let iid = item_id.trim();
        if iid.is_empty() {
            return Err(ServiceError::NotFound("unknown item: ".to_string()));
        }
        let text = body
            .get("text")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        if text.is_empty() {
            return Err(ServiceError::BadRequest(
                "comment text must be non-empty".to_string(),
            ));
        }
        let made_by = body
            .get("made_by")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("actor:local")
            .trim()
            .to_string();
        let parent_comment_id = body
            .get("parent_comment_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let id = body
            .get("id")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(|s| s.trim().to_string())
            .unwrap_or_else(|| {
                let seq = NEXT_ITEM_SEQ.fetch_add(1, Ordering::Relaxed);
                format!("comment:{:08x}", (now_unix_ms() as u64).wrapping_add(seq) & 0xffff_ffff)
            });

        let comment = crate::screen_layer::BoardComment {
            id,
            item_id: iid.to_string(),
            text: text.to_string(),
            made_by,
            parent_comment_id,
            created_at: now_iso_utc(),
        };
        let all_for_item = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            let entry = guard.comments_by_item.entry(iid.to_string()).or_default();
            entry.retain(|c| c.id != comment.id);
            entry.push(comment.clone());
            entry.clone()
        };
        let comment_val = serde_json::to_value(&comment).unwrap_or(Value::Null);
        self.broadcast_ws(&json!({
            "type": "comment:added",
            "item_id": iid,
            "comment": comment_val,
        }));
        Ok(json!({
            "ok": true,
            "comment": comment,
            "comments": all_for_item,
        }))
    }

    pub fn get_speech_focus(&self) -> Value {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        json!({
            "ok": true,
            "speech_focus": guard.speech_focus,
            "clutter_budget": guard.clutter_budget,
        })
    }

    pub fn update_speech_focus(&self, body: &Map<String, Value>) -> Value {
        let utterance = body
            .get("utterance")
            .or_else(|| body.get("text"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let actor = body
            .get("actor")
            .and_then(|v| v.as_str())
            .unwrap_or("actor:person");
        let keywords: Option<Vec<String>> = body
            .get("keywords")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(String::from))
                    .collect()
            });
        let now_ms = body.get("now_ms").and_then(|v| v.as_i64());

        let (focus, budget) = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            let min_len = guard
                .clutter_budget
                .get("min_keyword_length")
                .and_then(|v| v.as_u64())
                .unwrap_or(3) as usize;
            let focus = crate::screen_layer::extract_speech_focus(
                utterance,
                actor,
                keywords.as_deref(),
                min_len,
                now_ms,
            );
            guard.speech_focus = focus.clone();
            (focus, guard.clutter_budget.clone())
        };
        self.broadcast_ws(&json!({
            "type": "speech:focus",
            "speech_focus": focus,
            "clutter_budget": budget,
        }));
        json!({
            "ok": true,
            "speech_focus": focus,
            "clutter_budget": budget,
        })
    }

    pub fn add_room_caption(&self, body: &Map<String, Value>) -> Result<Value, ServiceError> {
        let clean_text = body
            .get("text")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        if clean_text.is_empty() {
            return Err(ServiceError::BadRequest("text is required".to_string()));
        }
        let sid = body
            .get("speaker_id")
            .or_else(|| body.get("made_by"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("actor:unknown");
        let display = body
            .get("speaker")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(sid);
        let layer_path = body
            .get("layer_path")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("/workspace/captions");
        let ts = body
            .get("timestamp")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(now_iso_utc);

        let existing_count = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            crate::screen_layer::ensure_layer_in(&mut guard.layers, layer_path, sid, Some("Captions"));
            guard
                .placed_items
                .iter()
                .filter(|it| {
                    it.get("kind").and_then(|v| v.as_str()) == Some("voice-line")
                        && it.get("layer_path").and_then(|v| v.as_str()) == Some(layer_path)
                })
                .count()
        };

        let px = body.get("x").and_then(|v| v.as_f64()).unwrap_or(80.0);
        let py = body
            .get("y")
            .and_then(|v| v.as_f64())
            .unwrap_or_else(|| 80.0 + (existing_count as f64) * 140.0);
        let word_count = clean_text.split_whitespace().count();
        let duration_s = ((word_count as f64) / 2.5).round().max(1.0) as i64;
        let seq = NEXT_ITEM_SEQ.fetch_add(1, Ordering::Relaxed);
        let item_id = format!("caption:{seq}");

        let item = json!({
            "id": item_id,
            "item_id": item_id,
            "kind": "voice-line",
            "title": format!("{display} caption"),
            "x": px,
            "y": py,
            "width": 440.0,
            "height": 190.0,
            "layer_path": layer_path,
            "made_by": sid,
            "data": {
                "speaker": display,
                "madeBy": sid,
                "text": clean_text,
                "transcript": clean_text,
                "timestamp": ts,
                "durationSeconds": duration_s,
                "segments": [{"start": 0, "end": duration_s, "text": clean_text}],
            },
        });
        let deaf_captions_enabled = self
            .screen_safety_store()
            .read()
            .map(|s| {
                s.deaf_captions
                    .get("enabled")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false)
            })
            .unwrap_or(false);
        let place_on_board = body
            .get("place_on_board")
            .and_then(|v| v.as_bool())
            .unwrap_or(deaf_captions_enabled);

        if place_on_board {
            {
                let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
                guard.placed_items.push(item.clone());
            }
            self.broadcast_ws(&json!({ "type": "item:put", "item": item }));
        }
        self.broadcast_ws(&json!({ "type": "caption:added", "item": item }));
        let ev = json!({
            "id": item_id,
            "mine": false,
            "actor_id": sid,
            "speaker_id": sid,
            "speaker_name": display,
            "text": clean_text,
            "modality": "voice",
            "partial": false,
            "timestamp": ts,
        });
        self.broadcast_ws(&json!({ "type": "desk:event", "event": ev }));
        Ok(json!({
            "ok": true,
            "item": item,
        }))
    }

    pub fn parse_unified_diff_op(&self, body: &Map<String, Value>) -> Result<Value, ServiceError> {
        let diff_text = body
            .get("diff")
            .or_else(|| body.get("diff_text"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        if diff_text.is_empty() {
            return Err(ServiceError::BadRequest("diff is required".to_string()));
        }
        let files = crate::screen_layer::parse_unified_diff(diff_text);
        Ok(json!({
            "ok": true,
            "count": files.len(),
            "files": files,
        }))
    }

    // ---------------------------------------------------------------- Full HTTP State Snapshot

    pub fn http_state_snapshot(&self) -> Value {
        let (
            placed_items,
            desk_events,
            layers,
            active_layer_path,
            links,
            comments_by_item,
            clutter_budget,
            speech_focus,
            lead_mode,
        ) = {
            let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
            (
                guard.placed_items.clone(),
                guard.desk_events.iter().cloned().collect::<Vec<DeskEvent>>(),
                guard.layers.clone(),
                guard.active_layer_path.clone(),
                guard.links.clone(),
                guard.comments_by_item.clone(),
                guard.clutter_budget.clone(),
                guard.speech_focus.clone(),
                guard.lead_mode.clone(),
            )
        };
        let decisions_val = self.list_decisions(None);
        let actors_val = self.list_actors(None);
        let mailbox = self.mailbox_state(None);
        let rules = self.list_auto_approve_rules();
        let (marks, reasons_by_item, seen_by_item, reactions_by_item) = self
            .screen_items
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .snapshot_fields();
        let (screen_recipes, drafts) = {
            let d = self.screen_drafts.read().unwrap_or_else(|e| e.into_inner());
            (d.recipe_trees.clone(), d.drafts.clone())
        };
        let (
            styles,
            tools,
            spotlight,
            window_anchors,
            kill_switch,
            spend,
            touched_files,
            privacy_mask,
            single_focus,
            low_vision,
            deaf_captions,
            read_aloud,
            layer_memory,
            sessions,
        ) = {
            let s = self.screen_safety.read().unwrap_or_else(|e| e.into_inner());
            (
                s.styles.clone(),
                s.tools.clone(),
                s.spotlight.clone(),
                s.window_anchors.clone(),
                s.kill_switch.clone(),
                s.spend_ledger.clone(),
                s.touched_files.clone(),
                s.privacy_mask.clone(),
                s.single_focus.clone(),
                s.low_vision.clone(),
                s.deaf_captions.clone(),
                s.read_aloud.clone(),
                s.layer_memory.clone(),
                s.sessions.clone(),
            )
        };
        let (silenced_layers, sound_effects, work_moods, share_links) = {
            let a = self.screen_audio.read().unwrap_or_else(|e| e.into_inner());
            (
                a.silenced_layers.clone(),
                a.sound_effects.clone(),
                a.work_moods.clone(),
                a.share_links.values().filter(|g| !g.revoked).cloned().collect::<Vec<_>>(),
            )
        };
        let mut snap = Map::new();
        snap.insert("ok".to_string(), Value::Bool(true));
        snap.insert("service".to_string(), Value::String(SERVICE_NAME.to_string()));
        snap.insert("version".to_string(), Value::String(SERVICE_VERSION.to_string()));
        snap.insert("uptime_ms".to_string(), json!(self.uptime_ms()));
        snap.insert("operations".to_string(), json!(marks));
        snap.insert("marks".to_string(), json!(marks));
        snap.insert("styles".to_string(), json!(styles));
        snap.insert("tools".to_string(), json!(tools));
        // The page reads `layer_path`, `x` and `y`; without them everything lands on one layer in one corner.
        let board: Vec<Value> = placed_items
            .iter()
            .map(|it| if it.get("layer_path").is_some() { it.clone() } else { Self::placed_item_to_board_event(it) })
            .collect();
        snap.insert("items".to_string(), json!(board));
        snap.insert("placed_items".to_string(), json!(placed_items));
        snap.insert("links".to_string(), json!(links));
        snap.insert("comments_by_item".to_string(), json!(comments_by_item));
        snap.insert("reactions_by_item".to_string(), json!(reactions_by_item));
        snap.insert("reasons_by_item".to_string(), json!(reasons_by_item));
        snap.insert("seen_by_item".to_string(), json!(seen_by_item));
        snap.insert("screen_recipes".to_string(), json!(screen_recipes));
        snap.insert("drafts".to_string(), json!(drafts));
        snap.insert("desk_events".to_string(), json!(desk_events));
        snap.insert(
            "actors".to_string(),
            actors_val
                .get("actors")
                .cloned()
                .unwrap_or_else(|| Value::Array(Vec::new())),
        );
        snap.insert(
            "decisions".to_string(),
            decisions_val
                .get("decisions")
                .cloned()
                .unwrap_or_else(|| Value::Array(Vec::new())),
        );
        snap.insert("auto_approve_rules".to_string(), json!(rules));
        snap.insert("mailbox".to_string(), mailbox);
        snap.insert("layers".to_string(), json!(layers));
        snap.insert("activeLayerPath".to_string(), Value::String(active_layer_path.clone()));
        snap.insert("active_layer".to_string(), Value::String(active_layer_path));
        snap.insert("clutter_budget".to_string(), clutter_budget);
        snap.insert("speech_focus".to_string(), speech_focus);
        snap.insert("spotlight".to_string(), spotlight);
        snap.insert("window_anchors".to_string(), json!(window_anchors));
        snap.insert("silenced_layers".to_string(), json!(silenced_layers));
        snap.insert("sound_effects".to_string(), json!(sound_effects));
        snap.insert("work_moods".to_string(), json!(work_moods));
        snap.insert("share_links".to_string(), json!(share_links));
        snap.insert("kill_switch".to_string(), kill_switch);
        snap.insert("spend".to_string(), spend);
        snap.insert("touched_files".to_string(), json!(touched_files));
        snap.insert("privacy_mask".to_string(), privacy_mask);
        snap.insert("single_focus".to_string(), single_focus);
        snap.insert("low_vision".to_string(), low_vision);
        snap.insert("deaf_captions".to_string(), deaf_captions);
        snap.insert("read_aloud".to_string(), read_aloud);
        snap.insert("layer_memory".to_string(), layer_memory);
        snap.insert("sessions".to_string(), json!(sessions));
        snap.insert("lead_mode".to_string(), lead_mode);
        if let Some(active_speaker) = self.resolve_owner_voice_profile() {
            snap.insert("active_speaker".to_string(), json!(active_speaker));
        }
        snap.insert("native_engines".to_string(), self.engines.summary());
        Value::Object(snap)
    }

    // ------------------------------------------------------------------ Verified Speaker & Owner Profile Resolution

    fn is_generic_speaker_label(raw: &str) -> bool {
        let lower = raw.trim().to_ascii_lowercase();
        lower.is_empty()
            || matches!(
                lower.as_str(),
                "you" | "user" | "me" | "owner" | "actor:person" | "actor:unknown" | "unknown" | "speaker"
            )
    }

    fn voice_prints_file_path() -> Option<PathBuf> {
        if let Ok(explicit) = std::env::var("XDIVE_VOICE_PRINTS_PATH") {
            let trimmed = explicit.trim();
            if !trimmed.is_empty() {
                return Some(PathBuf::from(trimmed));
            }
        }
        if let Ok(xdg) = std::env::var("XDG_DATA_HOME") {
            let trimmed = xdg.trim();
            if !trimmed.is_empty() {
                return Some(
                    PathBuf::from(trimmed)
                        .join("people-prints")
                        .join("voice-print.json"),
                );
            }
        }
        std::env::var_os("HOME").map(|home| {
            PathBuf::from(home)
                .join(".local")
                .join("share")
                .join("people-prints")
                .join("voice-print.json")
        })
    }

    fn read_voice_prints_map() -> Option<Map<String, Value>> {
        let path = Self::voice_prints_file_path()?;
        let raw = fs::read_to_string(&path).ok()?;
        serde_json::from_str::<Value>(&raw)
            .ok()
            .and_then(|v| v.as_object().cloned())
    }

    fn voice_print_has_samples(rec: &Map<String, Value>) -> bool {
        let count = rec
            .get("enrolled_samples_count")
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        if count > 0 {
            return true;
        }
        rec.get("samples")
            .and_then(|v| v.as_array())
            .map(|a| !a.is_empty())
            .unwrap_or(false)
    }

    /// Resolves the active owner/speaker identity strictly from enrolled voice-print DATA
    /// (`~/.local/share/people-prints/voice-print.json` where `me: true`) and/or the active
    /// human person profile (`actor-profiles.json`). Zero hardcoded names.
    pub fn resolve_owner_voice_profile(&self) -> Option<ResolvedSpeakerIdentity> {
        let voice_prints = Self::read_voice_prints_map();
        if let Some(ref vp) = voice_prints {
            for (slug, val) in vp {
                let Some(rec) = val.as_object() else {
                    continue;
                };
                if rec.get("me").and_then(|v| v.as_bool()) != Some(true) {
                    continue;
                }
                let display = rec
                    .get("name")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !Self::is_generic_speaker_label(s));
                if let Some(name) = display {
                    let person_id = rec
                        .get("person")
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or(slug.as_str())
                        .to_string();
                    return Some(ResolvedSpeakerIdentity {
                        speaker_id: Some(person_id),
                        display_name: name.to_string(),
                        verified_voice_signature: Self::voice_print_has_samples(rec),
                        source: "voice-print".to_string(),
                    });
                }
            }
        }

        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        let active_profile = guard
            .active_profile_id
            .as_deref()
            .and_then(|id| guard.profiles.get(id))
            .and_then(|v| v.as_object())
            .or_else(|| {
                guard.profiles.values().find_map(|v| {
                    let obj = v.as_object()?;
                    let kind = obj.get("actor_kind").and_then(|k| k.as_str()).unwrap_or("");
                    if kind == "human" {
                        Some(obj)
                    } else {
                        None
                    }
                })
            });

        if let Some(profile) = active_profile {
            let name = profile
                .get("display_name")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !Self::is_generic_speaker_label(s))?;
            let pid = profile
                .get("actor_id")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from);
            let calibrated = profile
                .get("voice_signature")
                .and_then(|v| v.get("calibrated"))
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            return Some(ResolvedSpeakerIdentity {
                speaker_id: pid,
                display_name: name.to_string(),
                verified_voice_signature: calibrated,
                source: "person-profile".to_string(),
            });
        }
        None
    }

    pub fn resolve_turn_speaker_identity(
        &self,
        explicit_id: Option<&str>,
        explicit_name: Option<&str>,
        explicit_verified: Option<bool>,
    ) -> Option<ResolvedSpeakerIdentity> {
        let clean_name = explicit_name
            .map(str::trim)
            .filter(|s| !Self::is_generic_speaker_label(s));
        let clean_id = explicit_id
            .map(str::trim)
            .filter(|s| !s.is_empty() && !Self::is_generic_speaker_label(s));

        if let Some(name) = clean_name {
            let owner = self.resolve_owner_voice_profile();
            let matches_owner_voice = owner.as_ref().is_some_and(|o| {
                o.verified_voice_signature
                    && (o.display_name.eq_ignore_ascii_case(name)
                        || (clean_id.is_some() && o.speaker_id.as_deref() == clean_id))
            });
            return Some(ResolvedSpeakerIdentity {
                speaker_id: clean_id
                    .map(String::from)
                    .or_else(|| owner.and_then(|o| o.speaker_id)),
                display_name: name.to_string(),
                verified_voice_signature: explicit_verified.unwrap_or(matches_owner_voice),
                source: "turn-speaker".to_string(),
            });
        }

        if let Some(sid) = clean_id {
            if let Some(vp) = Self::read_voice_prints_map() {
                for (slug, val) in &vp {
                    let Some(rec) = val.as_object() else {
                        continue;
                    };
                    let person = rec.get("person").and_then(|v| v.as_str()).unwrap_or(slug);
                    if slug.eq_ignore_ascii_case(sid) || person.eq_ignore_ascii_case(sid) {
                        if let Some(name) = rec
                            .get("name")
                            .and_then(|v| v.as_str())
                            .map(str::trim)
                            .filter(|s| !Self::is_generic_speaker_label(s))
                        {
                            return Some(ResolvedSpeakerIdentity {
                                speaker_id: Some(person.to_string()),
                                display_name: name.to_string(),
                                verified_voice_signature: explicit_verified
                                    .unwrap_or_else(|| Self::voice_print_has_samples(rec)),
                                source: "voice-print".to_string(),
                            });
                        }
                    }
                }
            }
            let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
            if let Some(profile) = guard.profiles.get(sid).and_then(|v| v.as_object()) {
                if let Some(name) = profile
                    .get("display_name")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !Self::is_generic_speaker_label(s))
                {
                    let calibrated = profile
                        .get("voice_signature")
                        .and_then(|v| v.get("calibrated"))
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false);
                    return Some(ResolvedSpeakerIdentity {
                        speaker_id: Some(sid.to_string()),
                        display_name: name.to_string(),
                        verified_voice_signature: explicit_verified.unwrap_or(calibrated),
                        source: "person-profile".to_string(),
                    });
                }
            }
        }

        self.resolve_owner_voice_profile()
    }

    pub fn resolve_speaker_for_desk_event(&self, event_id: &str) -> Option<ResolvedSpeakerIdentity> {
        let (explicit_id, explicit_name, explicit_verified) = {
            let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
            guard
                .desk_events
                .iter()
                .rev()
                .find(|ev| ev.id == event_id)
                .map(|ev| {
                    (
                        ev.speaker_id.clone(),
                        ev.speaker_name.clone(),
                        ev.speaker_verified,
                    )
                })
                .unwrap_or((None, None, None))
        };
        self.resolve_turn_speaker_identity(
            explicit_id.as_deref(),
            explicit_name.as_deref(),
            explicit_verified,
        )
    }

    // ------------------------------------------------------------------ Wave 7 Stateful Stores (Profiles, Voice Gate)

    fn data_dir_path(&self) -> Option<PathBuf> {
        self.config
            .auto_approve_rules_path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .map(Path::to_path_buf)
    }

    fn persist_profiles_unlocked(&self, profiles: &Map<String, Value>, active_id: Option<&str>, voice_gate: bool) {
        if let Some(dir) = self.data_dir_path() {
            let path = dir.join("actor-profiles.json");
            let _ = crate::profiles::save_profiles_file(
                &path,
                &Value::Object(profiles.clone()),
                active_id,
                Some(voice_gate),
            );
        }
    }

    pub fn profiles_list_stateful(&self) -> Value {
        let guard = self.inner.read().unwrap();
        let profiles_vec: Vec<Value> = guard.profiles.values().cloned().collect();
        let empty = Map::new();
        crate::hub_ops::profiles_list_summary(
            &profiles_vec,
            guard.active_profile_id.as_deref(),
            guard.voice_gate_enabled,
            &empty,
            &empty,
        )
    }

    pub fn profile_stateful_op(
        &self,
        action: &str,
        req: &Map<String, Value>,
        fallback_kind: Option<&str>,
    ) -> Result<Value, ServiceError> {
        let mut guard = self.inner.write().unwrap();
        let out = crate::hub_lifecycle::profile_state_op(
            action,
            guard.profiles.clone(),
            guard.active_profile_id.clone(),
            req,
            fallback_kind,
            None,
        )
        .map_err(ServiceError::BadRequest)?;
        if out.get("changed").and_then(|v| v.as_bool()) == Some(true) {
            if let Some(m) = out.get("profiles").and_then(|v| v.as_object()) {
                guard.profiles = m.clone();
            }
            guard.active_profile_id = out
                .get("active_profile_id")
                .and_then(|v| v.as_str())
                .map(String::from);
            self.persist_profiles_unlocked(
                &guard.profiles,
                guard.active_profile_id.as_deref(),
                guard.voice_gate_enabled,
            );
        }
        Ok(out.get("response").cloned().unwrap_or_else(|| json!({ "ok": true })))
    }

    pub fn get_voice_gate(&self) -> Value {
        let guard = self.inner.read().unwrap();
        json!({
            "ok": true,
            "enabled": guard.voice_gate_enabled,
            "voice_gate_enabled": guard.voice_gate_enabled,
        })
    }

    pub fn set_voice_gate(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let enabled =
            crate::hub_lifecycle::voice_gate_validate(req).map_err(ServiceError::BadRequest)?;
        let knows_a_voice = self.voice_runtime().knows_a_voice();
        // Microphone routing and verified target snapshots read the gate under
        // the streams lock. Retire old inboxes before either can see it off.
        let mut streams = self.peer_streams.lock().unwrap_or_else(|e| e.into_inner());
        let mut guard = self.inner.write().unwrap();
        if knows_a_voice && guard.voice_gate_enabled != enabled {
            self.live_input_generation.fetch_add(1, Ordering::AcqRel);
        }
        guard.voice_gate_enabled = enabled;
        if !enabled {
            for slot in streams.values_mut() {
                slot.discard_verified_audio();
            }
        }
        drop(streams);
        self.persist_profiles_unlocked(
            &guard.profiles,
            guard.active_profile_id.as_deref(),
            guard.voice_gate_enabled,
        );
        Ok(json!({
            "ok": true,
            "enabled": enabled,
            "voice_gate_enabled": enabled,
            "updated_sessions": 0,
        }))
    }
}

#[cfg(test)]
mod unit_tests {
    use super::*;

    #[test]
    fn sha256_matches_standard_vectors() {
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn who_speaks_out_loud_is_told_when_nobody_heard_it_and_so_is_the_person() {
        let dir = std::env::temp_dir().join(format!("xdive-say-aloud-{}", std::process::id()));
        let data = dir.join("tools/talk-to-my-ais-by-voice/read-data");
        fs::create_dir_all(&data).unwrap();
        let is_gone = Arc::new(AtomicBool::new(false));
        let gone = Arc::clone(&is_gone);
        let how = move |_: &crate::endpoint_cfg::stand_in::Question| {
            if gone.load(Ordering::Acquire) {
                (500, br#"{"error":"failed","rendered_frames":0}"#.to_vec())
            } else {
                (200, b"{}".to_vec())
            }
        };
        let (url, asked) = crate::endpoint_cfg::stand_in::server_at("127.0.0.1", how);
        // It knows only this voice: a real one may run on this computer, and nothing is ever heard of a test.
        let engines = json!({ "default_selection_policy": { "fallback_engine_id": "test" }, "engines": [{ "id": "test", "label": "Test", "default_base_url": url }] });
        fs::write(data.join("tts-engines.json"), engines.to_string()).unwrap();
        let mut cfg = ServiceConfig::default();
        cfg.enable_native_engines = false;
        cfg.auto_approve_rules_path = dir.join("rules.json");
        let mut state = ServiceState::new(cfg);
        let echo = Arc::clone(state.tts_echo());
        state.voice_runtime = Arc::new(crate::voice::VoiceRuntime::new_with_config_path(vec![dir.clone()], echo, dir.join("voice-config.json")));
        state.voice_runtime.use_mock_speakers(vec![url]);
        let state = Arc::new(state);
        let (app, shown) = mpsc::channel();
        state.computer_rpc().attach_session("app", app);
        state.set_voice_volume(json!({ "volume": 0.5 }).as_object().unwrap()).unwrap();
        let say = |words: &str| {
            let said = crate::socket::dispatch_op(&state, "say", json!({ "text": words, "voice": "ann" }).as_object().unwrap(), None, None).unwrap();
            json!([said["spoken"], said["words"]])
        };

        assert_eq!(say("Hello."), json!([true, "Sent to the voice server (playback could not be verified on this server; do not repeat unless asked)."]));
        let line = asked.lock().unwrap().iter().find(|it| it.what.ends_with("/audio/say")).unwrap().json();
        assert_eq!(line, json!({ "input": "Hello.", "voice": "ann", "volume": 0.5 }));
        is_gone.store(true, Ordering::Release);
        assert_eq!(say("Hello?"), json!([false, "Test gave no sound. Saved for the next time a device wakes."]));
        let told: Vec<Value> = shown.try_iter().map(|it: String| serde_json::from_str::<Value>(&it).unwrap()).filter(|it| it["type"] == "error").map(|it| it["data"]["message"].clone()).collect();
        assert_eq!(told, ["Test gave no sound, so I can't say it out loud. You can change that in Settings > Voice."]);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_spoken_prompt_allows_the_ais_own_say_during_quiet_hours_until_the_chat_ends() {
        let (dir, state) = make_isolated_peer_state("spoken-quiet");
        let state = Arc::new(state);
        let targets = ["mcp_robin".to_owned()];
        let actor = targets[0].as_str();
        state.register_present(actor, json!({"name":"Robin"}).as_object().unwrap()).unwrap();
        let phone = json!({"sink_id":"phone","surface_id":"phone","capabilities":["speech.text"],"transport":{"kind":"xdive_ws_surface"}});
        assert_eq!(state.device_sync().output_op("sink_register", &phone).0, 200);
        let (_, phone) = state.subscribe_ws_for_surface(Some("phone"));
        state.device_sync().device_attention_set("phone").unwrap();
        fs::write(dir.join("chimes-schedules.json"), json!({"schedules":[{"enabled":true,"start_hhmm":"00:00","end_hhmm":"00:00",
            "days":["sun","mon","tue","wed","thu","fri","sat"],"posture":"dnd"}]}).to_string()).unwrap();
        let ask = |modality| {
            let turn_number = state.open_user_turn(&targets, false, false);
            state.hand_over_with_turn(&crate::said::Said { speaker: None, called_by_name: false, room: &[],
                text: "How is it going?", modality, from: None, event_id: None, for_all: false, wakes: false,
                answered: false }, &targets, Some(turn_number));
            let heard = state.voice_runtime().hear(&state.room_keys(&targets), Duration::ZERO, || false);
            assert!(heard.is_some());
            state.complete_actor_turn_number(actor, turn_number);
            turn_number
        };
        let say = || crate::socket::dispatch_op(&state, "say", json!({"text":"The update"}).as_object().unwrap(), Some(actor), None).unwrap();
        let spoken = ask("voice");
        let typed = ask("text");
        let answer = say();
        assert_eq!(answer["state"], "dispatched_to_sink", "{answer}");
        assert_eq!(phone.try_iter().filter(|event| event.contains("output:dispatch")).count(), 1);
        // The first chat turn can finish without ending a newer spoken request.
        let newer = ask("voice");
        state.say_its_answer(actor, "-", None, now_unix_ms(), spoken, &Value::Null, true);
        assert!(state.was_asked_out_loud(actor));
        state.say_its_answer(actor, "-", None, now_unix_ms(), newer, &Value::Null, true);
        assert_eq!(say()["receipt"]["audio"]["error_code"], "quiet_hours");
        assert!(ask("text") > typed);
        assert_eq!(say()["receipt"]["audio"]["error_code"], "quiet_hours");
        assert!(phone.try_iter().all(|event| !event.contains("output:dispatch")));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_listening_ai_returns_to_quiet_hours_when_it_listens_again() {
        let (dir, state) = make_isolated_peer_state("listen-quiet");
        let state = Arc::new(state);
        let targets = ["mcp_robin".to_owned()];
        let actor = targets[0].as_str();
        state.register_present(actor, json!({"name":"Robin"}).as_object().unwrap()).unwrap();
        let phone = json!({"sink_id":"phone","surface_id":"phone","capabilities":["speech.text"],"transport":{"kind":"xdive_ws_surface"}});
        assert_eq!(state.device_sync().output_op("sink_register", &phone).0, 200);
        let (_, phone) = state.subscribe_ws_for_surface(Some("phone"));
        state.device_sync().device_attention_set("phone").unwrap();
        fs::write(dir.join("chimes-schedules.json"), json!({"schedules":[{"enabled":true,"start_hhmm":"00:00","end_hhmm":"00:00",
            "days":["sun","mon","tue","wed","thu","fri","sat"],"posture":"dnd"}]}).to_string()).unwrap();

        let turn_number = state.open_user_turn(&targets, false, false);
        state.hand_over_with_turn(&crate::said::Said {
            speaker: None, called_by_name: false, room: &[], text: "How is it going?",
            modality: "voice", from: None, event_id: None, for_all: false, wakes: false, answered: false,
        }, &targets, Some(turn_number));
        let listen = || crate::socket::dispatch_op(&state, "listen", json!({"timeout_s":0.0}).as_object().unwrap(), Some(actor), None).unwrap();
        let say = |text: &str| crate::socket::dispatch_op(&state, "say", json!({"text":text}).as_object().unwrap(), Some(actor), None).unwrap();

        assert_eq!(listen()["heard"], true);
        let reply = say("Here is the update");
        assert_eq!(reply["state"], "dispatched_to_sink", "{reply}");
        assert_eq!(phone.try_iter().filter(|event| event.contains("output:dispatch")).count(), 1);

        // Listening again retires the heard turn, so speaking unprompted respects quiet hours.
        assert_eq!(listen(), Value::Null);
        let unprompted = say("Something on my own");
        assert_eq!(unprompted["receipt"]["audio"]["error_code"], "quiet_hours", "{unprompted}");
        assert!(phone.try_iter().all(|event| !event.contains("output:dispatch")));
        fs::remove_dir_all(dir).unwrap();
    }

    /// The voice has told its outputs, then it can't make the sound and answers nothing more. Whoever stands in is heard all the same.
    #[test]
    fn another_voice_stands_in_when_the_picked_one_no_longer_tells_its_outputs() {
        for picked_by_hand in [false, true] {
            let (dir, mut state) = make_isolated_peer_state(&format!("dies-{picked_by_hand}"));
            let dead = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let dies = Arc::clone(&dead);
            let (one, _) = crate::endpoint_cfg::stand_in::server_at("127.0.0.1", move |question| {
                if question.what.ends_with("/audio/say") {
                    dies.store(true, Ordering::Release);
                    return (500, json!({"error":"failed","rendered_frames":0}).to_string().into_bytes());
                }
                if dies.load(Ordering::Acquire) || !question.what.ends_with("/audio/devices") { return (503, Vec::new()); }
                (200, json!({"default_uid":"speaker","target_uid":picked_by_hand.then_some("speaker"),"devices":[{"device_uid":"speaker",
                    "sink_class":"physical_shared","alive":true,"system_muted":false,"system_volume":0.7}]}).to_string().into_bytes())
            });
            let (two, asked) = crate::endpoint_cfg::stand_in::server_at("127.0.0.1", |question| {
                if question.what.ends_with("/audio/speech") { (200, b"RIFF and what follows".to_vec()) } else { (404, Vec::new()) }
            });
            let data = dir.join("tools/talk-to-my-ais-by-voice/read-data");
            fs::create_dir_all(&data).unwrap();
            fs::write(data.join("tts-engines.json"), json!({"default_selection_policy":{"fallback_engine_id":"two"},
                "engines":[{"id":"one","default_base_url":one},{"id":"two","default_base_url":two}]}).to_string()).unwrap();
            fs::write(dir.join("voice-config.json"), json!({"tts_engine_id":"one"}).to_string()).unwrap();
            let echo = Arc::clone(state.tts_echo());
            state.voice_runtime = Arc::new(crate::voice::VoiceRuntime::new_with_config_path(vec![dir.clone()], echo, dir.join("voice-config.json")));
            state.voice_runtime.use_mock_speakers(vec![one, two]);
            let said = crate::socket::dispatch_op(&state, "say", json!({"text":"Are you there?"}).as_object().unwrap(), None, None).unwrap();
            assert!(dead.load(Ordering::Acquire), "the picked voice wasn't asked first");
            // It can't name an output, so it never speaks for one they picked by hand. No player runs in a test.
            let made = asked.lock().unwrap().iter().any(|question| question.what.ends_with("/audio/speech"));
            assert_eq!(made, !picked_by_hand, "{said}");
            assert_ne!(said["receipt"]["audio"]["error_code"], "route_changed", "{said}");
            fs::remove_dir_all(dir).unwrap();
        }
    }

    #[test]
    fn say_and_say_reply_if_use_each_ais_speaking_speed() {
        let (dir, state) = make_isolated_peer_state("actor-speed");
        let (url, asked) = crate::endpoint_cfg::stand_in::server_at("127.0.0.1", |_| (200, b"{}".to_vec()));
        fs::write(dir.join("custom-voice-engines.json"), json!({"tts_engines":[{"id":"pretend","default_base_url":url}]}).to_string()).unwrap();
        fs::write(dir.join("voice-config.json"), json!({"tts_engine_id":"pretend","speech_rate":1.1,"speech_rate_by_actor":{"mcp_robin":1.5}}).to_string()).unwrap();
        state.voice_runtime().use_mock_speakers(vec![url]);
        let said = crate::socket::dispatch_op(&state, "say", json!({"text":"One"}).as_object().unwrap(), Some("mcp_robin"), None).unwrap();
        assert_eq!(said["spoken"], true, "{said}");
        assert!(state.say_reply_if("Two", None, Some("mcp_robin"), false, true, 0, &|| true).ok);
        assert!(state.say_reply_if("Three", None, Some("mcp_wren"), false, true, 0, &|| true).ok);
        let speeds: Vec<_> = asked.lock().unwrap().iter().filter(|call| call.what.ends_with("/audio/say"))
            .map(|call| call.json()["speed"].clone()).collect();
        assert_eq!(speeds, [json!(1.5), json!(1.5), json!(1.1)]);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_page_that_just_opened_gets_each_item_on_its_own_layer_and_place() {
        let mut cfg = ServiceConfig::default();
        cfg.enable_native_engines = false;
        let state = ServiceState::new(cfg);
        let item = json!({ "item_id": "n1", "space": "screen", "kind": "note", "layer": "layer:mine", "made_by": "actor:me",
            "at": { "x": 410.0, "y": 95.0 }, "payload": { "text": "hi" } });
        state.put_placed_item(item.as_object().unwrap(), "actor:me").unwrap();
        let hide = json!({ "path": "layer:mine", "visible": false });
        state.mutate_layers(hide.as_object().unwrap(), "update");

        let page = state.http_state_snapshot();
        let shown = &page["items"][0];
        assert_eq!((shown["layer_path"].as_str(), shown["x"].as_f64(), shown["y"].as_f64()), (Some("layer:mine"), Some(410.0), Some(95.0)));
        let layer = page["layers"].as_array().unwrap().iter().find(|l| l["path"] == "layer:mine").expect("the layer keeps its name");
        assert_eq!(layer["visible"], false);
    }

    #[test]
    fn placed_decision_defaults_to_card_size_while_stickers_and_given_sizes_stay() {
        let decision = ServiceState::placed_item_to_board_event(&json!({
            "item_id": "ask:1",
            "kind": "decision",
            "payload": { "title": "Tea or coffee?", "choices": ["Tea", "Coffee"] }
        }));
        assert_eq!((decision["width"].as_f64(), decision["height"].as_f64()), (Some(360.0), Some(240.0)));

        let sticker = ServiceState::placed_item_to_board_event(&json!({
            "item_id": "sticker:1",
            "kind": "sticker",
            "payload": { "title": "Hi" }
        }));
        assert_eq!((sticker["width"].as_f64(), sticker["height"].as_f64()), (Some(160.0), Some(160.0)));

        let sized = ServiceState::placed_item_to_board_event(&json!({
            "item_id": "ask:2",
            "kind": "decision",
            "payload": { "title": "Sized", "width": 420.0, "height": 310.0 }
        }));
        assert_eq!((sized["width"].as_f64(), sized["height"].as_f64()), (Some(420.0), Some(310.0)));

        let top_sized = ServiceState::placed_item_to_board_event(&json!({
            "item_id": "ask:3",
            "kind": "decision",
            "width": 500.0,
            "height": 280.0
        }));
        assert_eq!((top_sized["width"].as_f64(), top_sized["height"].as_f64()), (Some(500.0), Some(280.0)));
    }

    #[test]
    fn iso_timestamp_is_valid_rfc3339() {
        let ts = now_iso_utc();
        assert!(ts.ends_with('Z'));
        assert_eq!(ts.len(), 27);
        assert_eq!(&ts[4..5], "-");
        assert_eq!(&ts[7..8], "-");
        assert_eq!(&ts[10..11], "T");
    }

    #[test]
    fn desk_events_update_partial_in_place_and_bound_ring_to_256() {
        let mut cfg = ServiceConfig::default();
        cfg.enable_native_engines = false;
        let state = ServiceState::new(cfg);
        let (sub_id, rx) = state.subscribe_ws();

        // Streaming partial voice updates in place, then seals cleanly.
        let p1 = state
            .append_or_update_desk_event(
                json!({
                    "role": "user",
                    "modality": "voice",
                    "text": "check the",
                    "partial": true
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        assert_eq!(p1["updated"], false);
        let first_id = p1["event"]["id"].as_str().unwrap().to_string();

        let p2 = state
            .append_or_update_desk_event(
                json!({
                    "role": "user",
                    "modality": "voice",
                    "text": "check the build status",
                    "partial": false
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        assert_eq!(p2["updated"], true);
        assert_eq!(p2["event"]["id"].as_str().unwrap(), first_id);
        assert_eq!(p2["event"]["partial"], false);

        let listed = state.list_desk_events(None, None);
        assert_eq!(listed["events"].as_array().unwrap().len(), 1);

        // Broadcast reached WS subscriber.
        let frame1: Value = serde_json::from_str(&rx.try_recv().unwrap()).unwrap();
        assert_eq!(frame1["type"], "desk:event");

        // send_desk_message stores typed turn and broadcasts it.
        let sent = state
            .send_desk_message(
                json!({
                    "text": "steer @alpha",
                    "target_actor_ids": ["worker-alpha"],
                    "forward_upstream": false
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        assert_eq!(sent["ok"], true);
        assert_eq!(sent["event"]["mine"], true);
        assert_eq!(sent["event"]["worker_id"], "worker-alpha");

        // Ring buffer caps cleanly at DESK_EVENTS_MAX (256).
        for i in 0..300 {
            state
                .append_or_update_desk_event(
                    json!({
                        "actor_id": "coordinator",
                        "text": format!("msg-{i}"),
                        "partial": false
                    })
                    .as_object()
                    .unwrap(),
                )
                .unwrap();
        }
        let after = state.list_desk_events(None, None);
        assert_eq!(after["events"].as_array().unwrap().len(), DESK_EVENTS_MAX);
        assert_eq!(
            after["events"].as_array().unwrap().last().unwrap()["text"],
            "msg-299"
        );
        let snap = state.http_state_snapshot();
        assert_eq!(snap["desk_events"].as_array().unwrap().len(), DESK_EVENTS_MAX);

        state.unsubscribe_ws(sub_id);
    }

    #[test]
    fn normalize_action_taint_provenance_forwards_taint_and_speaker_fields() {
        let raw = json!({
            "tool": "mailer",
            "action_kind": "send",
            "pattern": "Send invoice",
            "taint": "untrusted_data",
            "taint_sources": ["ambient_audio"],
            "speaker_verified": false,
            "speaker_similarity": 0.42,
            "approval_grant_id": "grant:abc"
        });
        let norm = ServiceState::normalize_action_taint_provenance(&raw);
        let attrs = norm.get("attributes").and_then(|v| v.as_object()).unwrap();
        assert_eq!(attrs.get("taint").and_then(|v| v.as_str()), Some("untrusted_data"));
        assert_eq!(attrs.get("speaker_verified").and_then(|v| v.as_bool()), Some(false));
        assert_eq!(attrs.get("approval_grant_id").and_then(|v| v.as_str()), Some("grant:abc"));
        assert_eq!(
            attrs.get("taint_sources").and_then(|v| v.as_array()).map(|a| a.len()),
            Some(1)
        );
    }

    #[test]
    fn sticker_catalog_loads_open_data_starter_pack() {
        let state = ServiceState::new(ServiceConfig::default());
        let cat = state.sticker_catalog();
        assert_eq!(cat["ok"], Value::Bool(true));
        let stickers = cat["stickers"].as_array().expect("stickers array");
        assert!(stickers.len() >= 48, "expected 48 viral stickers across 2 packs");
        assert!(stickers.iter().any(|s| s["id"] == "y2k-chrome-3d:y2k-soap-bubble"));
        assert!(stickers.iter().any(|s| s["id"] == "unhinged-meme-stickers:meme-let-him-cook"));
        assert!(!stickers.iter().any(|s| s["id"] == "sticker:ship-it"));
    }

    #[test]
    fn place_and_delete_sticker_reuses_placed_items_engine_and_broadcasts_ws() {
        let state = ServiceState::new(ServiceConfig::default());
        let (sub_id, rx) = state.subscribe_ws();

        let req = json!({
            "item_id": "sticker:test-1",
            "src": "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=",
            "title": "Ship It",
            "x": 240.0,
            "y": 180.0,
            "width": 168.0,
            "height": 112.0,
            "layer": "layer:demo",
            "made_by": "actor:brian"
        });
        let placed = state
            .place_sticker(req.as_object().unwrap(), "person")
            .expect("place_sticker succeeds");
        assert_eq!(placed["count"], json!(1));
        assert_eq!(placed["placed"]["kind"], json!("sticker"));
        assert_eq!(placed["placed"]["payload"]["transparent"], Value::Bool(true));

        let listed = state.list_placed_items(&Map::new());
        assert_eq!(listed["items"].as_array().unwrap().len(), 1);

        let ev_put_raw = rx.try_recv().expect("ws broadcast item:put");
        let ev_put: Value = serde_json::from_str(&ev_put_raw).expect("valid ws json");
        assert_eq!(ev_put["type"], json!("item:put"));
        assert_eq!(ev_put["item"]["id"], json!("sticker:test-1"));
        assert_eq!(ev_put["item"]["kind"], json!("sticker"));

        let del = state.delete_sticker("sticker:test-1").expect("delete_sticker succeeds");
        assert_eq!(del["removed"], json!(1));
        assert_eq!(del["count"], json!(0));

        let ev_rem_raw = rx.try_recv().expect("ws broadcast item:remove");
        let ev_rem: Value = serde_json::from_str(&ev_rem_raw).expect("valid ws json");
        assert_eq!(ev_rem["type"], json!("item:remove"));
        assert_eq!(ev_rem["id"], json!("sticker:test-1"));

        state.unsubscribe_ws(sub_id);
    }

    #[test]
    fn the_app_hears_of_every_sticker_as_it_is_stored() {
        let state = ServiceState::new(ServiceConfig::default());
        let (tx, rx) = std::sync::mpsc::channel();
        state.computer_rpc().attach_session_owned("app", true, tx);
        let heard = || -> Vec<Value> { rx.try_iter().map(|raw| serde_json::from_str(&raw).unwrap()).collect() };

        // A link nothing answers: it is stored as it is, so nobody fetched it.
        let req = json!({ "item_id": "sticker:pushed", "made_by": "actor:ai", "src": "https://pictures.invalid/a.gif", "x": 10.0, "y": 20.0 });
        let started = std::time::Instant::now();
        state.place_sticker(req.as_object().unwrap(), "actor:ai").expect("placed");
        let first = rx.recv_timeout(std::time::Duration::from_millis(100)).expect("sticker.show");
        eprintln!("MEASURED stored to sent: {:?}", started.elapsed());
        let first: Value = serde_json::from_str(&first).unwrap();
        assert_eq!(first["type"], "sticker.show");
        assert_eq!(first["data"]["item_id"], "sticker:pushed");
        assert_eq!(first["data"]["payload"]["src"], "https://pictures.invalid/a.gif");
        assert_eq!(first["data"]["payload"]["own"], true);
        heard();

        // The screen layer saves it again without saying whose it is; it stays yours until the picture changes.
        state.upsert_board_item(json!({ "id": "sticker:pushed", "item_id": "sticker:pushed", "kind": "sticker", "data": { "src": "https://pictures.invalid/a.gif" } }));
        assert_eq!(heard()[0]["data"]["data"]["own"], true);
        state.upsert_board_item(json!({ "id": "sticker:pushed", "item_id": "sticker:pushed", "kind": "sticker", "data": { "src": "https://pictures.invalid/other.gif" } }));
        assert_eq!(heard()[0]["data"]["data"]["own"], Value::Null);

        state.mutate_board_item("sticker:pushed", |m| { m.insert("x".into(), json!(99.0)); }).expect("moved");
        let moved = heard();
        assert_eq!((moved[0]["type"].clone(), moved[0]["data"]["x"].clone()), (json!("sticker.show"), json!(99.0)));
        assert_eq!(state.sticker_rows().len(), 1);

        // Other things on the screen are not stickers.
        state.upsert_board_item(json!({ "id": "note:1", "kind": "note" }));
        state.remove_board_item("note:1");
        assert!(heard().is_empty());

        state.delete_sticker("sticker:pushed").expect("deleted");
        let gone = heard();
        assert_eq!((gone.len(), gone[0]["type"].clone(), gone[0]["data"]["id"].clone()), (1, json!("sticker.clear"), json!("sticker:pushed")));

        // Clearing everything says each one that left.
        for id in ["sticker:a", "sticker:b"] {
            state.put_placed_item(json!({ "item_id": id, "kind": "sticker", "space": "screen" }).as_object().unwrap(), "actor:ai").expect("put");
        }
        heard();
        state.clear_placed_items(&Map::new());
        let cleared: Vec<Value> = heard().iter().map(|f| f["data"]["id"].clone()).collect();
        assert_eq!(cleared, [json!("sticker:a"), json!("sticker:b")]);
    }

    #[test]
    fn place_sticker_resolves_starter_sticker_id_and_rejects_unsafe_src() {
        let state = ServiceState::new(ServiceConfig::default());
        let ok_req = json!({
            "sticker_id": "y2k-chrome-3d:y2k-soap-bubble",
            "x": 320.0,
            "y": 210.0,
            "made_by": "actor:claude"
        });
        let res = state
            .place_sticker(ok_req.as_object().unwrap(), "actor:claude")
            .expect("viral sticker id resolves");
        let src = res["placed"]["payload"]["src"].as_str().unwrap_or("");
        assert!(src.contains("/api/stickers/asset/y2k-chrome-3d/y2k-soap-bubble.webp"));
        assert!(res["placed"]["payload"]["local_cache_path"].as_str().is_some());
        assert_eq!(res["placed"]["made_by"], json!("actor:claude"));

        let bad_req = json!({
            "src": "javascript:alert(1)",
            "x": 100.0,
            "y": 100.0
        });
        assert!(state.place_sticker(bad_req.as_object().unwrap(), "person").is_err());
    }

    /// The person talks on, to this AI or to another one, while an AI still works on what they asked before. What it brings is theirs all the same.
    #[test]
    fn what_an_ai_worked_on_reaches_a_person_who_talked_on_meanwhile() {
        let (dir, state) = make_isolated_peer_state("late-answer");
        let state = Arc::new(state);
        let (_, events) = state.subscribe_ws();
        let comes = |words: &str| std::iter::from_fn(|| events.recv_timeout(std::time::Duration::from_secs(2)).ok()).any(|event| event.contains(words));
        let brings = |words: &str, asked| state.say_its_answer("bot", words, None, now_unix_ms(), asked, &json!({}), false);
        let asked = state.open_user_turn(&["bot".to_string()], false, false);
        brings("This came at once.", asked);
        assert!(comes("This came at once."), "nobody said anything in between");
        state.open_user_turn(&["another".to_string()], false, false);
        brings("The song is ready.", asked);
        assert!(comes("The song is ready."), "they had only said something to another AI");
        state.revoke_user_turn();
        brings("The film is ready too.", asked);
        assert!(comes("The film is ready too."), "they had only cut off another AI");
        state.open_user_turn(&["bot".to_string()], false, false);
        brings("The first page is written.", asked);
        assert!(comes("The first page is written."), "it was told something newer, and they still want to read what it did");
        let _ = fs::remove_dir_all(dir);
    }

    /// An AI that says something itself is heard, unless it has been told something newer or to stop.
    #[test]
    fn an_ai_can_speak_by_itself_after_the_person_talked_with_others() {
        let (dir, state) = make_isolated_peer_state("speaks-later");
        let says = || crate::socket::dispatch_op(&state, "say", json!({ "text": "It is done.", "synthesize_only": true }).as_object().unwrap(), Some("bot"), None).unwrap()["stale_turn"] != true;
        let asked = state.open_user_turn(&["bot".to_string()], false, false);
        assert!(says());
        state.open_user_turn(&["another".to_string()], false, false);
        assert!(says(), "still at work, and they talked with another AI");
        state.complete_actor_turn_number("bot", asked);
        state.revoke_user_turn();
        assert!(says(), "long done, and they cut off another AI");
        state.open_user_turn(&["bot".to_string()], false, false);
        state.revoke_user_turn();
        assert!(!says(), "they told it to stop");
        let _ = fs::remove_dir_all(dir);
    }

    /// A chat at work on one message can hear a second one in the same run. What it says then answers both, so it isn't refused.
    /// When they tell it to stop, it still stops.
    #[test]
    fn a_chat_that_heard_a_second_message_mid_run_can_still_say_its_answer() {
        let (dir, state) = make_isolated_peer_state("mid-run-heard");
        let says = || {
            crate::socket::dispatch_op(
                &state,
                "say",
                json!({ "text": "Both done.", "synthesize_only": true })
                    .as_object()
                    .unwrap(),
                Some("bot"),
                None,
            )
            .unwrap()["stale_turn"]
                != true
        };

        // 1. Steered mid-run: Turn 1 started, Turn 2 steered into the same run -> `promote_steered_actor_turn_number`
        let _ep1 = state.open_user_turn(&["bot".to_string()], false, false);
        let ep2 = state.open_user_turn(&["bot".to_string()], false, false);
        state.promote_steered_actor_turn_number("bot", ep2);
        assert!(says(), "steered chat answering both Turn 1 and Turn 2 in one run must be heard");
        state.complete_latest_actor_turn("bot");

        // 2. Woken on Turn 1, calls `listen` mid-run and hears Turn 2 -> `begin_heard_turn` advances to `ep4`
        let _ep3 = state.open_user_turn(&["bot".to_string()], false, false);
        let ep4 = state.open_user_turn(&["bot".to_string()], false, false);
        let _ = state.enqueue_heard_line("second message while working", &["bot".to_string()]);
        let heard = crate::socket::dispatch_op(
            &state,
            "listen",
            json!({ "name": "bot", "timeout_s": 0.2 }).as_object().unwrap(),
            Some("bot"),
            None,
        )
        .unwrap();
        assert_eq!(heard["heard"], true);
        assert_eq!(heard["turn_number"], json!(ep4));
        assert!(says(), "chat that heard Turn 2 mid-run via listen must be heard on say");

        // 3. Explicit cut-off (`revoke_user_turn`) still stops it!
        state.revoke_user_turn();
        assert!(!says(), "cut-off after mid-run promotion must still fence stale say");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_reply_to_a_device_is_dropped_when_its_turn_changes_before_dispatch() {
        let (dir, state) = make_isolated_peer_state("stale-device");
        let actor = "peer:rosa";
        let actors = [actor.to_owned()];
        let turn_number = state.open_user_turn(&actors, false, false);
        let store = state.device_sync();
        let sink = json!({"sink_id":"phone","surface_id":"phone","capabilities":["speech.text"],
            "transport":{"kind":"xdive_ws_surface"}});
        assert_eq!(store.output_op("sink_register", &sink).0, 200);
        store.device_attention_set("phone").unwrap();
        let (_, phone) = state.subscribe_ws_for_surface(Some("phone"));
        let waiting = store.surface_playback.lock().unwrap();
        let (entered, behind) = mpsc::channel();
        std::thread::scope(|scope| {
            let state = &state;
            let done = scope.spawn(move || state.say_reply_if("This is old.", None, Some(actor),
                false, true, turn_number, &|| {
                    let fresh = !state.has_newer_words(actor, turn_number);
                    let _ = entered.send(());
                    fresh
                }));
            behind.recv_timeout(std::time::Duration::from_secs(5)).unwrap();
            state.open_user_turn(&actors, false, false);
            drop(waiting);
            let said = done.join().unwrap();
            assert!(said.was_withheld() && said.audio.held_reply_id.is_none(), "{said:?}");
        });
        assert!(!phone.try_iter().any(|event| event.contains("output:dispatch")));
        fs::remove_dir_all(dir).unwrap();
    }

    /// Bug 5: Written late answers from `say_its_answer` are ALWAYS published synchronously as `desk:event`
    /// even when a newer same-actor turn has already arrived (stale-turn suppression applies ONLY to speech).
    #[test]
    fn late_written_answer_is_published_synchronously_even_when_same_actor_has_newer_turn() {
        let (dir, state) = make_isolated_peer_state("late-written-sync");
        let state = Arc::new(state);
        let (_, events) = state.subscribe_ws();
        let ep1 = state.open_user_turn(&["bot".to_string()], false, false);
        let _ep2 = state.open_user_turn(&["bot".to_string()], false, false);
        assert!(state.has_newer_words("bot", ep1));
        state.say_its_answer(
            "bot",
            "Finished Turn 1 report even though Turn 2 arrived.",
            None,
            now_unix_ms(),
            ep1,
            &json!({}),
            false,
        );
        // Written desk:event MUST already be in the broadcast channel synchronously!
        let got = events
            .recv_timeout(std::time::Duration::from_millis(200))
            .expect("written late answer must be published synchronously without async drop");
        assert!(
            got.contains("Finished Turn 1 report even though Turn 2 arrived."),
            "expected written late answer in desk:event, got: {got}"
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_dash_is_neither_said_nor_shown() {
        let (dir, state) = make_isolated_peer_state("dash");
        let state = Arc::new(state);
        let (_, events) = state.subscribe_ws();
        state.say_its_answer("bot", " - ", None, now_unix_ms(), 0, &Value::Null, false);
        let said = crate::socket::dispatch_op(&state, "say", json!({ "text": "\u{2014}" }).as_object().unwrap(), Some("bot"), None).unwrap();
        assert_eq!(said["spoken"], false);
        assert!(events.recv_timeout(std::time::Duration::from_millis(150)).is_err());
        let _ = fs::remove_dir_all(dir);
    }

    /// Review #7 Fault 4: Monotonic active-grant replacement rejects any older turn number attempting
    /// to overwrite a newer active turn grant.
    #[test]
    fn review7_fault4_monotonic_active_user_turn_grant_rejects_older_turn_number() {
        let (dir, state) = make_isolated_peer_state("r7-f4-grant");
        let ep1 = state.open_user_turn(&["actor-old".to_string()], true, true);
        let ep2 = state.open_user_turn(&["actor-new".to_string()], true, true);
        assert!(ep2 > ep1);
        {
            let mut guard = state.active_user_turn.lock().unwrap();
            let older_grant = ActiveUserTurnGrant {
                turn_number: ep1,
                session_id: Some("sess-old".to_string()),
                actor_grants: HashSet::from(["actor-old".to_string()]),
                allow_foreign_leave: true,
                allow_call_end: true,
                granted_at: Instant::now(),
            };
            assert!(
                !ServiceState::install_active_user_turn_monotonic(&mut guard.call, ep1, Some(older_grant)),
                "older turn_number must NEVER overwrite newer active_user_turn grant"
            );
            assert_eq!(guard.call.as_ref().map(|g| g.turn_number), Some(ep2));
        }
        assert!(state.has_user_turn_grant(Some("actor-new"), Some(ep2), true, true));
        assert!(!state.has_user_turn_grant(Some("actor-old"), Some(ep1), true, true));
        let _ = fs::remove_dir_all(dir);
    }

    /// Review #7 Fault 5: A rejected stale `say` MUST NOT mark `spoke_since` so the subsequent
    /// valid written answer is still published synchronously by `say_its_answer`.
    #[test]
    fn review7_fault5_stale_say_does_not_mark_spoke_since_or_discard_written_answer() {
        let (dir, state) = make_isolated_peer_state("r7-f5-spoke");
        let state = Arc::new(state);
        state
            .register_present("mcp_r7_bot", json!({ "name": "R7Bot" }).as_object().unwrap())
            .unwrap();
        state.touch_client("mcp_r7_bot", None, None);
        let key = state.line_key("mcp_r7_bot", &mut None);
        let ep1 = state.open_user_turn(&["mcp_r7_bot".to_string()], false, false);
        let ep2 = state.open_user_turn(&["mcp_r7_bot".to_string()], false, false);
        let woken_ms = now_unix_ms();

        // Stale Turn 1 `say` (non-synthesize_only!) must be rejected AND must NOT call `chats().spoke`.
        for field in ["turn_number", "turn_epoch"] { // OP-W5 compatibility for existing callers.
            let ask = Map::from_iter([
                ("text".into(), json!("Stale turn 1 speech.")),
                (field.into(), json!(ep1)),
            ]);
            let stale = crate::socket::dispatch_op(&state, "say", &ask, Some("mcp_r7_bot"), None)
                .unwrap();
            assert_eq!(stale["stale_turn"], true, "{field}");
        }
        assert!(
            !state.chats().spoke_since(&key, woken_ms),
            "rejected stale say MUST NOT record spoke_since!"
        );

        // Subsequent valid Turn 2 written answer must be published synchronously (never dropped!).
        let (_, events) = state.subscribe_ws();
        let mut patch = Map::new();
        patch.insert("speak_replies".to_string(), Value::Bool(false));
        let _ = state.voice_runtime().voice_settings_set(&patch);
        state.say_its_answer(
            "mcp_r7_bot",
            "Valid Turn 2 written reply.",
            None,
            woken_ms,
            ep2,
            &json!({}),
            false,
        );
        let got = events
            .recv_timeout(std::time::Duration::from_millis(200))
            .expect("valid written answer must be published after rejected stale say");
        assert!(
            got.contains("Valid Turn 2 written reply."),
            "expected valid written reply in desk:event, got: {got}"
        );
        let _ = fs::remove_dir_all(dir);
    }

    /// Review #7 Fault 6: Room `has_answered` bookkeeping runs whenever an answer is published
    /// (written OR spoken), even when speech is disabled (`speak_replies = false`) or suppressed
    /// (`is_late_now = true`), so previous private audience restrictions are NOT retained on
    /// subsequent shared turns!
    #[test]
    fn review7_fault6_written_answer_without_speech_updates_room_has_answered_and_clears_private_audience() {
        for on_the_phone in [false, true] { a_written_answer_updates_the_room(on_the_phone); }
    }

    /// Which AIs know an answer doesn't depend on where it plays.
    fn a_written_answer_updates_the_room(on_the_phone: bool) {
        let (dir, state) = make_isolated_peer_state(&format!("r7-f6-room-{on_the_phone}"));
        let state = Arc::new(state);
        if on_the_phone {
            let phone = json!({ "sink_id": "phone", "surface_id": "phone", "capabilities": ["speech.text"], "transport": { "kind": "xdive_ws_surface" } });
            assert_eq!(state.device_sync().output_op("sink_register", &phone).0, 200);
            state.device_sync().device_attention_set("phone").unwrap();
            assert!(state.device_sync().replies_play_on().is_some());
        }
        state
            .register_present("bot-emma", json!({ "name": "Emma" }).as_object().unwrap())
            .unwrap();
        state
            .register_present("bot-max", json!({ "name": "Max" }).as_object().unwrap())
            .unwrap();
        // Disable spoken replies so `aloud` is empty on every `say_its_answer`.
        let mut patch = Map::new();
        patch.insert("speak_replies".to_string(), Value::Bool(false));
        let _ = state.voice_runtime().voice_settings_set(&patch);

        let emma = ["bot-emma".to_string()];
        let max = ["bot-max".to_string()];
        let both = ["bot-emma".to_string(), "bot-max".to_string()];
        let emma_key = state.line_key("bot-emma", &mut None);
        let max_key = state.line_key("bot-max", &mut None);

        // 1. Private turn to Emma alone -> audience restricted to `[emma]`.
        let ep1 = state.open_user_turn(&emma, false, false);
        state.hand_over_with_turn(
            &crate::said::Said {
                speaker: None,
                called_by_name: false,
                room: &emma,
                text: "Private question for Emma.",
                modality: "text",
                from: None,
                event_id: None,
                for_all: false,
                wakes: false,
                answered: false,
            },
            &emma,
            Some(ep1),
        );
        let _ = state.voice_runtime().hear(&state.room_keys(&emma), std::time::Duration::ZERO, || false);
        assert_eq!(state.may_know_what_it_says("bot-emma"), Some(vec![emma_key.clone()]));

        // 2. Emma publishes a WRITTEN-ONLY answer (`speak_replies = false` -> `aloud == ""`).
        state.say_its_answer("bot-emma", "Private written answer.", None, now_unix_ms(), ep1, &json!({}), false);

        // 3. Subsequent SHARED turn to Emma in `[emma, max]` MUST NOT retain `[emma]`-only audience!
        let ep2 = state.open_user_turn(&emma, false, false);
        state.hand_over_with_turn(
            &crate::said::Said {
                speaker: None,
                called_by_name: false,
                room: &both,
                text: "Shared question for the room.",
                modality: "text",
                from: None,
                event_id: None,
                for_all: false,
                wakes: false,
                answered: false,
            },
            &emma,
            Some(ep2),
        );
        let _ = state.voice_runtime().hear(&state.room_keys(&emma), std::time::Duration::ZERO, || false);
        let may_know_shared = state.may_know_what_it_says("bot-emma").unwrap();
        assert!(
            may_know_shared.contains(&emma_key) && may_know_shared.contains(&max_key),
            "shared turn after written-only private answer must reset audience to [emma, max], got: {may_know_shared:?}"
        );

        // 4. Emma publishes a WRITTEN-ONLY shared answer -> Max hears shared answer, never private one!
        state.say_its_answer("bot-emma", "Shared written answer.", None, now_unix_ms(), ep2, &json!({}), false);
        state.hand_over(
            &crate::said::Said {
                speaker: None,
                called_by_name: false,
                room: &both,
                text: "Max, your turn.",
                modality: "text",
                from: None,
                event_id: None,
                for_all: false,
                wakes: false,
                answered: false,
            },
            &max,
        );
        let max_heard = state
            .voice_runtime()
            .hear(&state.room_keys(&max), std::time::Duration::ZERO, || false)
            .unwrap()
            .text;
        assert!(
            max_heard.contains("Emma: Shared written answer."),
            "Max must see Emma's shared written answer in room context: {max_heard}"
        );
        assert!(
            !max_heard.contains("Private written answer"),
            "Max must NEVER see Emma's earlier private written answer: {max_heard}"
        );
        let _ = fs::remove_dir_all(dir);
    }

    /// A cough cuts off whoever speaks, as words do. Once it's clear that no words came with it, they go on.
    #[test]
    fn after_a_cough_an_ai_goes_on_speaking() {
        let (dir, state) = make_isolated_peer_state("cough");
        let bot = ["bot".to_string()];
        let says = || crate::socket::dispatch_op(&state, "say", json!({ "text": "It is done.", "synthesize_only": true }).as_object().unwrap(), Some("bot"), None).unwrap()["stale_turn"] != true;
        let asked = state.open_user_turn(&bot, true, true);
        let may_hang_up = || state.has_user_turn_grant(Some("bot"), None, false, true) && !state.is_turn_number_stale(Some(asked));
        state.a_sound_cuts_off();
        state.a_sound_cuts_off();
        assert!(state.is_cut_off() && !may_hang_up(), "nobody knows yet what it was");
        std::thread::scope(|scope| {
            let line = scope.spawn(says);
            std::thread::sleep(std::time::Duration::from_millis(200));
            assert!(!line.is_finished(), "what it says meanwhile waits until that's clear");
            state.no_words_came();
            assert!(line.join().unwrap(), "two coughs");
        });
        assert!(!state.is_cut_off() && says() && may_hang_up(), "as if nothing had been");
        // They say something over it and cough. The cough is written down first.
        let words = state.a_clip_comes();
        state.a_sound_cuts_off();
        state.a_clip_comes();
        state.no_words_came();
        assert!(state.is_cut_off(), "the words may still come");
        state.words_came();
        drop(words);
        state.no_words_came();
        assert!(!says() && !may_hang_up(), "they came");
        state.complete_actor_turn_number("bot", asked);
        let asked = state.open_user_turn(&bot, false, false);
        state.a_sound_cuts_off();
        state.voice_runtime().be_quiet();
        state.no_words_came();
        assert!(!says(), "it was a stop, and then they coughed");
        state.complete_actor_turn_number("bot", asked);
        let asked = state.open_user_turn(&bot, false, false);
        assert!(says());
        state.revoke_user_turn();
        state.no_words_came();
        assert!(!says(), "they told it to stop, and coughed after that");
        state.complete_actor_turn_number("bot", asked);
        state.open_user_turn(&bot, false, false);
        assert!(says());
        state.a_sound_cuts_off();
        state.open_user_turn(&["another".to_string()], false, false);
        state.no_words_came();
        assert!(!says(), "the sound was the beginning of words, and then somebody coughed");
        let _ = fs::remove_dir_all(dir);
    }

    fn make_isolated_peer_state(tag: &str) -> (PathBuf, ServiceState) {
        let dir = std::env::temp_dir().join(format!(
            "xdive-peer-test-{tag}-{}-{}",
            std::process::id(),
            NEXT_SPAWNED_PEER_SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let cfg = ServiceConfig {
            socket_path: dir.join("control.sock"),
            http_port: 0,
            enable_native_engines: false,
            auto_approve_rules_path: dir.join("auto-approve-rules.json"),
            ..Default::default()
        };
        (dir, ServiceState::new(cfg))
    }

    #[test]
    fn save_capabilities_preferences_initializes_missing_files() {
        let (dir, state) = make_isolated_peer_state("capabilities-new");
        let path = dir.join(crate::memory_store::DEFAULT_CAPABILITIES_SETTINGS_FILENAME);
        let patch = json!({ "ai_desktops_enabled": false });
        assert!(!path.exists());
        let result = state.save_capabilities_preferences(patch.as_object().unwrap());
        assert_eq!(result["ok"], true, "{result}");
        let saved: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        assert_eq!(saved, patch);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn save_capabilities_preferences_preserves_unreadable_or_invalid_files() {
        let (dir, state) = make_isolated_peer_state("capabilities-invalid");
        let path = dir.join(crate::memory_store::DEFAULT_CAPABILITIES_SETTINGS_FILENAME);
        let expect_error = || {
            let patch = json!({ "ai_desktops_enabled": false });
            let result = state.save_capabilities_preferences(patch.as_object().unwrap());
            assert_eq!(result["ok"], false, "{result}");
            assert!(result["error"].as_str().is_some_and(|s| !s.is_empty()));
        };
        for raw in [b"".as_slice(), br#"{"sibling":42,"#, b"  ", b"[]", b"null", b"false", b"\xff"] {
            fs::write(&path, raw).unwrap();
            expect_error();
            assert_eq!(fs::read(&path).unwrap(), raw);
        }
        // A self-referencing symlink fails to read even under a privileged test runner.
        fs::remove_file(&path).unwrap();
        std::os::unix::fs::symlink(&path, &path).unwrap();
        expect_error();
        assert_eq!(fs::read_link(&path).unwrap(), path);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn probe_reads_the_state_and_gives_up_when_it_is_stuck() {
        use crate::ws::{handle_websocket, read_ws_frame_ex, WsFrameEx};
        use std::io::{BufRead, BufReader};
        use std::net::{TcpListener, TcpStream};
        use std::time::Duration;
        let (dir, state) = make_isolated_peer_state("probe");
        let state = Arc::new(state);
        let probe = || {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let client = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
            client.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            let server = listener.accept().unwrap().0;
            let state = Arc::clone(&state);
            let task = std::thread::spawn(move || handle_websocket(server, state, "/v1/xdive-probe", "test", None));
            let mut response = BufReader::with_capacity(1, client);
            let mut line = String::new();
            while response.read_line(&mut line).unwrap() > 2 { line.clear(); }
            let mut stream = response.into_inner();
            let frame = read_ws_frame_ex(&mut stream).unwrap();
            task.join().unwrap();
            matches!(frame, Some(WsFrameEx::Close(1008, why)) if why == "expected /v1/session")
        };
        let busy = state.inner.write().unwrap();
        assert!(!probe());
        drop(busy);
        assert!(probe());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn partial_dispatch_retires_the_original_named_grant_and_only_its_turn_number() {
        let (dir, state) = make_isolated_peer_state("named-partial-dispatch");
        let spawn = |name: &str| {
            let req = json!({"name": name, "harness_kind": "stream", "adapter_id": "duplex_qwen3_4b"});
            state.spawn_peer(req.as_object().unwrap()).unwrap()["peer"]["id"]
                .as_str().unwrap().to_owned()
        };
        let inactive = spawn("Inactive");
        let active = spawn("Active");
        let targets = ["Inactive".to_owned(), "Active".to_owned()];
        let older = state.open_user_turn(std::slice::from_ref(&inactive), true, true);
        let opened = state.open_user_turn_for_dispatch(None, &targets, true, true);
        let turn_number = opened.turn_number;
        assert!(state.has_user_turn_grant(Some(&inactive), Some(turn_number), true, true));
        // A direct stream now owns the spelling used to open the turn.
        crate::voice::session_ws::allocate_peer_stream(state.peer_streams(), "Inactive");
        assert_ne!(state.canonical_turn_key("Inactive"), state.exact_turn_key(&inactive));
        let receipt = json!({"dispatched": [{"actor_id": active, "mode": "wake"}]});
        state.prune_inactive_turn_targets(&opened, &receipt);
        assert!(!state.has_user_turn_grant(Some(&inactive), Some(turn_number), true, true));
        assert!(state.has_user_turn_grant(Some(&active), Some(turn_number), true, true));
        assert!(!state.complete_actor_turn_number(&inactive, turn_number));
        assert!(state.complete_actor_turn_number(&inactive, older));
        assert!(state.complete_actor_turn_number(&active, turn_number));
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn superseded_dispatch_retires_the_original_actor_after_its_name_changes_hands() {
        let (dir, state) = make_isolated_peer_state("superseded-dispatch");
        let spawn = |name: &str| {
            let req = json!({"name": name, "harness_kind": "stream", "adapter_id": "duplex_qwen3_4b"});
            state.spawn_peer(req.as_object().unwrap()).unwrap()["peer"]["id"]
                .as_str().unwrap().to_owned()
        };
        let original = spawn("Receiver");
        let replacement = spawn("Other");
        let opened = state.open_user_turn_for_dispatch(None, &["Receiver".to_owned()], true, true);
        assert_eq!(state.actor_turn_number(&original), Some(opened.turn_number));

        state.rename_peer_identity(&original, json!({"name": "Renamed"}).as_object().unwrap()).unwrap();
        state.rename_peer_identity(&replacement, json!({"name": "Receiver"}).as_object().unwrap()).unwrap();
        assert_eq!(state.resolve_call_actor_id("Receiver"), replacement);
        let newer = state.open_user_turn(&[original.clone(), replacement.clone()], true, true);
        let receipt = json!({"dispatched": [{"actor_id": replacement, "mode": "wake"}]});
        state.prune_inactive_turn_targets(&opened, &receipt);

        assert_eq!(state.actor_turn_number(&original), Some(newer));
        assert_eq!(state.actor_turn_number(&replacement), Some(newer));
        assert!(state.has_user_turn_grant(Some(&original), Some(newer), true, true));
        assert!(state.has_user_turn_grant(Some(&replacement), Some(newer), true, true));
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn stopping_a_peer_preserves_a_sibling_named_after_its_id() {
        let (dir, state) = make_isolated_peer_state("colliding-name");
        let spawn = |name: &str| {
            let req = json!({"name": name, "harness_kind": "stream", "adapter_id": "duplex_qwen3_4b"});
            state.spawn_peer(req.as_object().unwrap()).unwrap()["peer"]["id"]
                .as_str().unwrap().to_owned()
        };
        let target = spawn("Target");
        let sibling = spawn(&target);
        let actors = [target.clone(), sibling.clone()];
        let target_key = state.canonical_turn_key(&target);
        let sibling_key = state.canonical_turn_key(&sibling);
        assert_ne!(target_key, sibling_key);
        assert_eq!(state.who_stays(&sibling).unwrap().name, target);
        let first = state.open_user_turn(&actors, true, true);
        state.release_actor_user_turn_grant(&target, first);
        assert!(state.has_user_turn_grant(Some(&sibling), Some(first), true, true));
        assert!(!state.has_user_turn_grant(Some(&target), Some(first), true, true));

        let turn_number = state.open_user_turn(&actors, true, true);
        state.stop_peer(&target).unwrap();
        assert!(state.has_user_turn_grant(Some(&sibling), Some(turn_number), true, true));
        assert!(!state.has_user_turn_grant(Some(&target), Some(turn_number), true, true));
        let grants = state.active_user_turn.lock().unwrap();
        let remaining = &grants.call.as_ref().unwrap().actor_grants;
        assert_eq!(remaining.len(), 1);
        assert!(remaining.contains(&sibling_key));
        assert!(!state.actor_turn_numbers.lock().unwrap().contains_key(&target_key));
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn direct_stream_stop_and_late_release_never_target_a_siblings_display_name() {
        let (dir, state) = make_isolated_peer_state("direct-name-collision");
        let direct = "direct-stream";
        let req = json!({"name": direct, "harness_kind": "stream", "adapter_id": "duplex_qwen3_4b"});
        let sibling = state.spawn_peer(req.as_object().unwrap()).unwrap()["peer"]["id"]
            .as_str().unwrap().to_owned();
        assert_eq!(state.resolve_call_actor_id(direct), sibling);
        crate::voice::session_ws::allocate_peer_stream(state.peer_streams(), direct);
        let actors = [direct.to_owned(), sibling.clone()];
        let first = state.open_user_turn(&actors, true, true);
        state.release_actor_user_turn_grant(direct, first);
        assert!(!state.has_user_turn_grant(Some(direct), Some(first), true, true));
        assert!(state.has_user_turn_grant(Some(&sibling), Some(first), true, true));

        let turn_number = state.open_user_turn(&actors, true, true);
        assert!(state.has_user_turn_grant(Some(direct), Some(turn_number), true, true));
        assert_eq!(state.stop_peer(direct).unwrap()["removed"], true);
        state.stop_peer(direct).unwrap();
        state.release_actor_user_turn_grant(direct, turn_number);
        assert!(!state.has_user_turn_grant(Some(direct), Some(turn_number), true, true));
        assert!(state.has_user_turn_grant(Some(&sibling), Some(turn_number), true, true));
        assert_eq!(state.actor_turn_number(&sibling), Some(first));
        assert!(!state.actor_turn_numbers.lock().unwrap().contains_key(&state.exact_turn_key(direct)));
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn stop_peer_cannot_split_grant_publication_from_turn_number_recording() {
        let (dir, state) = make_isolated_peer_state("stop-publication");
        let peer = "direct-stream";
        crate::voice::session_ws::allocate_peer_stream(state.peer_streams(), peer);
        let key = state.canonical_turn_key(peer);
        let before = state.current_turn_number();
        std::thread::scope(|scope| {
            // Stall recording after allocation. A published grant would now be
            // visible to a racing stop even though its queue is still empty.
            let queues = state.actor_turn_numbers.lock().unwrap();
            let opening = scope.spawn(|| state.open_user_turn(&[peer.to_owned()], true, true));
            let deadline = Instant::now() + std::time::Duration::from_secs(5);
            while state.current_turn_number() == before && Instant::now() < deadline {
                std::thread::yield_now();
            }
            let allocated = state.current_turn_number() > before;
            let locked = matches!(state.active_user_turn.try_lock(), Err(std::sync::TryLockError::WouldBlock));
            let stopping = scope.spawn(|| state.stop_peer(peer).unwrap());
            drop(queues);
            opening.join().unwrap();
            stopping.join().unwrap();
            assert!(allocated && locked, "turn publication must hold the grant through recording");
        });
        assert!(!state.actor_turn_numbers.lock().unwrap().contains_key(&key));
        assert!(state.active_user_turn.lock().unwrap().call.is_none());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn multi_stream_peer_slots_coexist_concurrently() {
        let (dir, state) = make_isolated_peer_state("multi-stream");

        let s1 = state
            .spawn_peer(
                json!({
                    "name": "Stream Alpha",
                    "harness_kind": "stream",
                    "adapter_id": "duplex_qwen3_4b",
                    "room_id": "studio-1"
                })
                .as_object()
                .unwrap(),
            )
            .expect("spawn stream 1");
        let s1_id = s1["peer"]["id"].as_str().unwrap().to_string();

        let s2 = state
            .spawn_peer(
                json!({
                    "name": "Stream Beta",
                    "harness_kind": "stream",
                    "adapter_id": "cascaded_local_splash_kokoro",
                    "room_id": "studio-1"
                })
                .as_object()
                .unwrap(),
            )
            .expect("spawn stream 2");
        let s2_id = s2["peer"]["id"].as_str().unwrap().to_string();

        let t1 = state
            .spawn_peer(
                json!({
                    "name": "Turn Gamma",
                    "harness_kind": "turn",
                    "adapter_id": "custom-mcp",
                    "room_id": "studio-1"
                })
                .as_object()
                .unwrap(),
            )
            .expect("spawn turn 1");
        let t1_id = t1["peer"]["id"].as_str().unwrap().to_string();

        assert_eq!(state.peer_stream_count(), 2);
        let listed = state.list_actors(None);
        let actors = listed["actors"].as_array().unwrap();
        for id in [&s1_id, &s2_id, &t1_id] {
            let row = actors
                .iter()
                .find(|a| a.get("id").and_then(|v| v.as_str()) == Some(id.as_str()))
                .expect("spawned peer must appear in list_actors");
            assert_eq!(row["speaking"], false);
            assert_eq!(row["on_call"], true);
        }

        // Stop one streaming peer and verify the other streaming peer & turn peer survive!
        let stopped = state.stop_peer(&s1_id).expect("stop stream 1");
        assert_eq!(stopped["removed"], true);
        assert_eq!(state.peer_stream_count(), 1);
        assert!(state.peer_stream_ids().contains(&s2_id));

        let listed_after = state.list_actors(None);
        let actors_after = listed_after["actors"].as_array().unwrap();
        assert!(!actors_after.iter().any(|a| a["id"] == s1_id));
        assert!(actors_after.iter().any(|a| a["id"] == s2_id));
        assert!(actors_after.iter().any(|a| a["id"] == t1_id));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn voice_peer_defaults_to_local_session_without_t3_lockin() {
        let (dir, state) = make_isolated_peer_state("voice-no-t3-lockin");
        let spawned = state
            .spawn_peer(
                json!({
                    "name": "Linda",
                    "harness_kind": "stream",
                    "adapter_id": "cascaded_local_splash_kokoro",
                    "provider": "local"
                })
                .as_object()
                .unwrap(),
            )
            .expect("spawn local voice peer");
        let peer_id = spawned["peer"]["id"].as_str().unwrap().to_string();
        let peer = state.inner.read().unwrap().spawned_peers.get(&peer_id).cloned().unwrap();
        assert_eq!(state.resolve_backing_harness_for_voice_peer(&peer), "local-session-harness");

        let explicit = state
            .spawn_peer(
                json!({
                    "name": "Claude Peer",
                    "harness_kind": "stream",
                    "adapter_id": "cascaded_local_splash_kokoro",
                    "backing_harness_id": "claude-code"
                })
                .as_object()
                .unwrap(),
            )
            .expect("spawn explicit harness peer");
        let explicit_id = explicit["peer"]["id"].as_str().unwrap().to_string();
        let explicit_peer = state.inner.read().unwrap().spawned_peers.get(&explicit_id).cloned().unwrap();
        assert_eq!(state.resolve_backing_harness_for_voice_peer(&explicit_peer), "claude-code");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn unseen_custom_data_adapter_spawns_without_code_changes() {
        let (dir, state) = make_isolated_peer_state("unseen-adapter");
        let spawned = state
            .spawn_peer(
                json!({
                    "name": "Unseen Stream",
                    "harness_kind": "stream",
                    "adapter_id": "unseen-open-stream-99",
                    "protocol_dialect": "openai_realtime",
                    "endpoint_url": "wss://example.invalid/v1",
                    "model": "unseen-model-x"
                })
                .as_object()
                .unwrap(),
            )
            .expect("unseen custom adapter must spawn cleanly");
        assert_eq!(spawned["ok"], true);
        let peer_id = spawned["peer"]["id"].as_str().unwrap().to_string();
        assert_eq!(spawned["peer"]["adapter_id"], "unseen-open-stream-99");
        assert_eq!(spawned["peer"]["model"], "unseen-model-x");

        let listed = state.list_actors(None);
        let row = listed["actors"]
            .as_array()
            .unwrap()
            .iter()
            .find(|a| a["id"] == peer_id)
            .expect("unseen adapter peer must appear in actors");
        assert_eq!(row["adapter_id"], "unseen-open-stream-99");
        assert_eq!(row["protocol_dialect"], "openai_realtime");
        assert_eq!(row["endpoint_url"], "wss://example.invalid/v1");
        assert_eq!(row["model"], "unseen-model-x");
        assert_eq!(state.peer_stream_count(), 1);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_custom_harness_runs_its_command_with_the_message_and_only_its_own_key() {
        let (dir, state) = make_isolated_peer_state("own-command");
        let script = dir.join("my harness.sh");
        let out = dir.join("out");
        fs::write(&script, format!("#!/bin/sh\nprintf '%s|' \"$@\" \"$XDIVE_T1_API_KEY\" \"$XDIVE_T2_API_KEY\" \"$BYO_API_KEY_XDIVE_T3\" \"$XDIVE_SHELL_API_KEY\" > '{0}.part'\nmv '{0}.part' '{0}'\n", out.display())).unwrap();
        fs::set_permissions(&script, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        std::env::set_var("XDIVE_APP_KEYS", "XDIVE_T1_API_KEY,XDIVE_T2_API_KEY");
        std::env::set_var("XDIVE_SHELL_API_KEY", "shell");
        std::env::set_var("XDIVE_T1_API_KEY", "mine");
        std::env::set_var("XDIVE_T2_API_KEY", "someone-elses");
        std::env::set_var("BYO_API_KEY_XDIVE_T3", "for-a-server-of-the-persons-own");
        crate::voice::thinks_with::take_the_keys_of_servers();
        let script_env = r#"printf '%s|' "$XDIVE_T1_API_KEY" "$XDIVE_T2_API_KEY" "$XDIVE_SHELL_API_KEY""#;
        let ran = crate::wake::run_subprocess_once(&["/bin/sh", "-c", script_env].map(String::from), None, std::time::Duration::from_secs(3), None, None);
        assert_eq!(ran.stdout, "||shell|");

        // Opening an existing chat can also start the program directly.
        let catalog = dir.join("catalog.json");
        let opened = dir.join("opened");
        let step = json!({ "kind": "cli_exec", "argv": ["/bin/sh", "-c", format!(r#"{script_env} > "$0""#), opened] });
        let harness = json!({ "id": "test-cli", "open_session": { "steps": [step] } });
        fs::write(&catalog, json!({ "harnesses": [harness] }).to_string()).unwrap();
        let answer = crate::harness_attach::open_actor_in_harness(&Map::new(), "test-cli", Some(&[harness]), Some(&[]), None, Some(&dir), Some(&catalog), false, true, &[]).unwrap();
        assert_eq!(answer["step_kind"], "cli_exec");
        assert_eq!(fs::read_to_string(opened).unwrap(), "||shell|");

        let command = format!("'{}' --say \"two words\"", script.display());
        state
            .add_custom_adapter(&json!({ "id": "custom-mine", "name": "Mine", "harness_kind": "turn", "command": command, "api_key_env": "XDIVE_T1_API_KEY" }))
            .unwrap();
        let add = |id: &str| {
            let spawned = state.spawn_peer(json!({ "adapter_id": id, "harness_kind": "turn" }).as_object().unwrap()).unwrap();
            spawned["peer"]["id"].as_str().unwrap().to_string()
        };
        let sent = state.dispatch_wake_or_steer(&[add("custom-mine")], "hi there", "text");
        assert_eq!(sent[0]["mode"], "wake", "{sent:?}");
        for _ in 0..200 {
            if out.exists() {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
        assert_eq!(fs::read_to_string(&out).unwrap(), "--say|two words|hi there|mine||||");
        for name in ["XDIVE_APP_KEYS", "XDIVE_T1_API_KEY", "XDIVE_T2_API_KEY", "XDIVE_SHELL_API_KEY"] { std::env::remove_var(name); }

        // One with nothing to run can't be reached, and a pack from the internet can't bring a command.
        state.import_catalog_pack(&json!({ "pack_id": "p", "adapters": [{ "id": "from-pack", "harness_kind": "turn", "command": command }] })).unwrap();
        for id in ["nothing-to-run", "from-pack"] {
            let peer = add(id);
            let sent = state.dispatch_wake_or_steer(&[peer.clone()], "hi", "text");
            assert_eq!(sent[0]["mode"], "setup_required", "{id}: {sent:?}");
            let ask = json!({ "text": "hi", "targeted_actor_ids": [peer] });
            let reply = crate::socket::dispatch_op(&state, "actor_steer", ask.as_object().unwrap(), None, None).unwrap();
            assert_eq!(reply["delivered"], false);
            assert!(reply["error"].as_str().unwrap().contains("command"), "{reply}");
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn ephemeral_role_assign_and_clear_on_any_peer() {
        let (dir, state) = make_isolated_peer_state("ephemeral-role");
        let spawned = state
            .spawn_peer(
                json!({
                    "name": "Peer A",
                    "harness_kind": "turn",
                    "adapter_id": "custom-acp"
                })
                .as_object()
                .unwrap(),
            )
            .expect("spawn peer A");
        let peer_id = spawned["peer"]["id"].as_str().unwrap().to_string();
        assert!(spawned["peer"]["ephemeral_role"].is_null());

        let set_res = state
            .set_peer_role(&peer_id, Some("referee"))
            .expect("assign referee role");
        assert_eq!(set_res["ok"], true);
        assert_eq!(set_res["ephemeral_role"], "referee");

        let actors_with_role = state.list_actors(None);
        let row_with_role = actors_with_role["actors"]
            .as_array()
            .unwrap()
            .iter()
            .find(|a| a["id"] == peer_id)
            .unwrap();
        assert_eq!(row_with_role["ephemeral_role"], "referee");
        assert_ne!(row_with_role["ephemeral_role"], "Coordinator");

        let clear_res = state.set_peer_role(&peer_id, None).expect("clear role");
        assert!(clear_res["ephemeral_role"].is_null());

        let actors_cleared = state.list_actors(None);
        let row_cleared = actors_cleared["actors"]
            .as_array()
            .unwrap()
            .iter()
            .find(|a| a["id"] == peer_id)
            .unwrap();
        assert!(row_cleared["ephemeral_role"].is_null());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn unseen_harness_kind_modality_and_operated_target_roundtrip() {
        let (dir, state) = make_isolated_peer_state("enum-dissolution");
        // Register an unseen harness_kind in <data_dir>/peer-adapters.json and verify catalog surfaces it dynamically.
        fs::write(
            dir.join("peer-adapters.json"),
            serde_json::to_string_pretty(&json!([
                {
                    "id": "bci-arm-adapter",
                    "name": "Neural BCI Arm",
                    "harness_kind": "continuous-reactive-v9",
                    "modalities": ["neural-bci"],
                    "operated_targets": ["humanoid-arm-01"],
                    "capabilities": ["telemetry_stream"]
                }
            ]))
            .unwrap(),
        )
        .unwrap();
        let catalog = state.peer_catalog_payload();
        assert_eq!(catalog["ok"], true);
        assert_eq!(catalog["allow_custom"], true);
        assert!(catalog["groups"]
            .as_array()
            .unwrap()
            .iter()
            .any(|g| g["kind"] == "continuous-reactive-v9"));

        let spawned = state
            .spawn_peer(
                json!({
                    "name": "Arm Peer",
                    "harness_kind": "continuous-reactive-v9",
                    "adapter_id": "bci-arm-adapter",
                    "modalities": ["neural-bci"],
                    "operated_targets": ["humanoid-arm-01"],
                    "budget_cap": { "max_usd": 0.5, "max_seconds": 60 }
                })
                .as_object()
                .unwrap(),
            )
            .expect("spawn unseen harness_kind peer");
        let peer_id = spawned["peer"]["id"].as_str().unwrap().to_string();
        assert_eq!(spawned["peer"]["harness_kind"], "continuous-reactive-v9");
        assert_eq!(spawned["peer"]["modalities"], json!(["neural-bci"]));
        assert_eq!(
            spawned["peer"]["operated_targets"],
            json!(["humanoid-arm-01"])
        );
        assert_eq!(
            spawned["peer"]["budget_cap"],
            json!({ "max_usd": 0.5, "max_seconds": 60 })
        );

        let role_set = state
            .set_peer_role(&peer_id, Some("observer"))
            .expect("set observer role");
        assert_eq!(role_set["ephemeral_role"], "observer");
        let role_clr = state.set_peer_role(&peer_id, None).expect("clear role");
        assert!(role_clr["ephemeral_role"].is_null());

        let stopped = state.stop_peer(&peer_id).expect("stop unseen peer");
        assert_eq!(stopped["removed"], true);
        let _ = fs::remove_dir_all(&dir);
    }
}
