//! Core thread-safe state machines for `xdive-daemon`:
//! - Native dynamic loader (`dlopen`/`dlsym`) for:
//!   - `libwake_hearing_engine.dylib` (`wake_mailbox_op_json`, `hearing_roster_op_json`)
//!   - `libturn_router.dylib` (`turn_router_route_json`, `placed_items_op_json`, fallback `policy_op_json`)
//!   - `libaction_gate.dylib` (canonical Decide-Once `auto_approve_op_json` / `policy_op_json`)
//!   with minimal fail-safe fallback only when a dylib path is absent.
//! - Hearing listener presence & actor roster (`present`, `whoami`, `actors` / `actors_live`).
//! - WorkerMailbox busy/idle/wake-status tracking (`worker_busy`, `worker_idle`, `wake_status`).
//! - Canonical placed-item store delegated to `libturn_router.dylib` `placed_items_op_json`.
//! - Unified modality-agnostic decisions, atomic idempotent `auto-approve-rules.json` persistence,
//!   and Decide-Once policy evaluation delegated to `libaction_gate.dylib` `auto_approve_op_json`.

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet, HashSet, VecDeque};
use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::{c_char, c_int, c_void};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Mutex, RwLock};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

pub const DAEMON_NAME: &str = "xdive-daemon";
pub const DAEMON_VERSION: &str = env!("CARGO_PKG_VERSION");
pub const DEFAULT_LISTENER_TTL_S: f64 = 30.0;
pub const DEFAULT_ACTIVE_LAYER: &str = "/workspace/default";
pub const DESK_EVENTS_MAX: usize = 256;

const MAX_NAME_CHARS: usize = 64;

static NEXT_INSTANCE_ID: AtomicU64 = AtomicU64::new(1);
static NEXT_ITEM_SEQ: AtomicU64 = AtomicU64::new(1);
static NEXT_WS_SUBSCRIBER_ID: AtomicU64 = AtomicU64::new(1);

// ------------------------------------------------------------------ POSIX dynamic library loader

const RTLD_LOCAL: c_int = 0x4;
const RTLD_NOW: c_int = 0x2;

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
    // 1. Relative to executable inside app bundle (Contents/MacOS/xdive-daemon -> Contents/Frameworks/ & Contents/Resources/brain/tools/...)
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
                        "xdive-daemon: dlopen failed for {}: {}",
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

struct TurnRouterDylib {
    handle: *mut c_void,
    path: PathBuf,
    route_json: JsonFfiFn,
    placed_items_op_json: Option<JsonFfiFn>,
    policy_op_json: Option<JsonFfiFn>,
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
                        "xdive-daemon: dlopen failed for {}: {}",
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
                let s_policy = dlsym(handle, c"policy_op_json".as_ptr());
                return Some(Self {
                    handle,
                    path: path.clone(),
                    route_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_route),
                    placed_items_op_json: if s_placed.is_null() {
                        None
                    } else {
                        Some(std::mem::transmute::<*mut c_void, JsonFfiFn>(s_placed))
                    },
                    policy_op_json: if s_policy.is_null() {
                        None
                    } else {
                        Some(std::mem::transmute::<*mut c_void, JsonFfiFn>(s_policy))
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

    fn policy_op(&self, req: &Value) -> Option<Result<Value, String>> {
        self.policy_op_json.map(|f| self.call_json(f, req))
    }
}

struct ActionGateDylib {
    handle: *mut c_void,
    path: PathBuf,
    auto_approve_op_json: JsonFfiFn,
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
                        "xdive-daemon: dlopen failed for {}: {}",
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
                let s_free = dlsym(handle, c"action_gate_free_string".as_ptr());
                if s_op.is_null() || s_free.is_null() {
                    dlclose(handle);
                    continue;
                }
                return Some(Self {
                    handle,
                    path: path.clone(),
                    auto_approve_op_json: std::mem::transmute::<*mut c_void, JsonFfiFn>(s_op),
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
                        "xdive-daemon: dlopen failed for {}: {}",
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

pub struct NativeEngines {
    wake_hearing: Option<WakeHearingDylib>,
    turn_router: Option<TurnRouterDylib>,
    action_gate: Option<ActionGateDylib>,
    space_layer: Option<SpaceLayerDylib>,
}

impl NativeEngines {
    pub fn discover(
        wake_override: Option<&Path>,
        turn_router_override: Option<&Path>,
        action_gate_override: Option<&Path>,
        space_layer_override: Option<&Path>,
        enable_native: bool,
    ) -> Self {
        if !enable_native {
            return Self {
                wake_hearing: None,
                turn_router: None,
                action_gate: None,
                space_layer: None,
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

        Self {
            wake_hearing: WakeHearingDylib::try_load(&wake_candidates),
            turn_router: TurnRouterDylib::try_load(&router_candidates),
            action_gate: ActionGateDylib::try_load(&gate_candidates),
            space_layer: SpaceLayerDylib::try_load(&space_candidates),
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
        })
    }
}

// ------------------------------------------------------------------ Time & SHA-256 helpers (zero deps)

pub fn now_epoch_ms() -> i64 {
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

/// Pure-Rust FIPS 180-4 SHA-256 returning lowercase 64-char hex digest.
/// Matches Python `hashlib.sha256(...).hexdigest()` byte-for-byte.
pub fn sha256_hex(input: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];

    let bit_len = (input.len() as u64).wrapping_mul(8);
    let mut msg = Vec::with_capacity(((input.len() + 9 + 63) / 64) * 64);
    msg.extend_from_slice(input);
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[4 * i],
                chunk[4 * i + 1],
                chunk[4 * i + 2],
                chunk[4 * i + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    let mut out = String::with_capacity(64);
    for word in h {
        use std::fmt::Write;
        let _ = write!(&mut out, "{word:08x}");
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
pub enum DaemonError {
    BadRequest(String),
    NotFound(String),
    Unauthorized(String),
    Internal(String),
}

impl DaemonError {
    pub fn message(&self) -> &str {
        match self {
            Self::BadRequest(s)
            | Self::NotFound(s)
            | Self::Unauthorized(s)
            | Self::Internal(s) => s,
        }
    }

    pub fn http_status(&self) -> u16 {
        match self {
            Self::BadRequest(_) => 400,
            Self::NotFound(_) => 404,
            Self::Unauthorized(_) => 401,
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
        json!({
            "id": self.client,
            "client": self.client,
            "name": self.effective_name(),
            "chosen": self.chosen,
            "given": self.given,
            "kind": self.kind,
            "provider": self.provider.as_deref().or(self.kind.as_deref()).unwrap_or("mcp"),
            "ephemeral": self.ephemeral,
            "working_on": self.working_on,
            "present": self.present,
            "held": held,
            "on_call": on_call,
            "status": if on_call { "connected" } else { "recent" },
            "idle_s": (idle_s * 1000.0).round() / 1000.0,
            "where": self.where_map,
        })
    }
}

fn clean_name(raw: Option<&Value>) -> Result<Option<String>, DaemonError> {
    let Some(val) = raw else {
        return Ok(None);
    };
    if val.is_null() {
        return Ok(None);
    }
    let Some(s) = val.as_str() else {
        return Err(DaemonError::BadRequest(format!(
            "name must be text of at most {MAX_NAME_CHARS} characters"
        )));
    };
    if s.chars().count() > MAX_NAME_CHARS {
        return Err(DaemonError::BadRequest(format!(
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

#[derive(Debug, Clone, Serialize, Deserialize)]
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

// ------------------------------------------------------------------ Daemon Configuration & State

#[derive(Debug, Clone)]
pub struct DaemonConfig {
    pub socket_path: PathBuf,
    pub http_host: String,
    pub http_port: u16,
    pub auto_approve_rules_path: PathBuf,
    pub wake_engine_dylib: Option<PathBuf>,
    pub turn_router_dylib: Option<PathBuf>,
    pub action_gate_dylib: Option<PathBuf>,
    pub space_layer_dylib: Option<PathBuf>,
    pub token: Option<String>,
    pub owner_token: Option<String>,
    pub app_provider: Option<String>,
    pub screen_layer_dir: Option<PathBuf>,
    pub upstream_http: Option<String>,
    pub upstream_socket: Option<PathBuf>,
    pub upstream_screen_layer_http: Option<String>,
    pub upstream_cmd_json: Option<String>,
    pub screen_layer_url_file: Option<PathBuf>,
    pub enable_native_engines: bool,
    pub listener_ttl_s: f64,
}

impl Default for DaemonConfig {
    fn default() -> Self {
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/tmp"));
        let xdive_dir = home.join(".xdive");
        Self {
            socket_path: xdive_dir.join("control-8765.sock"),
            http_host: "127.0.0.1".to_string(),
            http_port: 8766,
            auto_approve_rules_path: xdive_dir.join("auto-approve-rules.json"),
            wake_engine_dylib: None,
            turn_router_dylib: None,
            action_gate_dylib: None,
            space_layer_dylib: None,
            token: None,
            owner_token: None,
            app_provider: None,
            screen_layer_dir: None,
            upstream_http: None,
            upstream_socket: None,
            upstream_screen_layer_http: None,
            upstream_cmd_json: None,
            screen_layer_url_file: None,
            enable_native_engines: true,
            listener_ttl_s: DEFAULT_LISTENER_TTL_S,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeskEvent {
    pub id: String,
    pub seq: u64,
    pub ts_iso: String,
    pub actor_id: String,
    pub actor_name: String,
    pub mine: bool,
    pub modality: String,
    pub text: String,
    pub partial: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worker_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub decision_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<String>,
    #[serde(default)]
    pub source_refs: Vec<Value>,
    #[serde(default)]
    pub mentions: Vec<Value>,
}

struct InnerState {
    listeners: BTreeMap<String, Listener>,
    placed_items: Vec<Value>,
    decisions: BTreeMap<String, Decision>,
    desk_events: VecDeque<DeskEvent>,
    next_desk_seq: u64,
    fallback_mailbox: FallbackMailboxStore,
    known_chats: HashSet<String>,
    compiled_policy_id: Option<String>,
    layers: Vec<Value>,
    active_layer_path: String,
    links: Vec<crate::screen_layer::BoardLink>,
    comments_by_item: BTreeMap<String, Vec<crate::screen_layer::BoardComment>>,
    clutter_budget: Value,
    speech_focus: Value,
    lead_mode: Value,
    targeted_actor_ids: Vec<String>,
    actor_filter: Option<Value>,
    profiles: Map<String, Value>,
    active_profile_id: Option<String>,
    voice_gate_enabled: bool,
    dynamic_tours: Map<String, Value>,
    byo_models_store: Value,
    tour_state: Option<Value>,
}

pub struct DaemonState {
    instance_id: u64,
    started_at: Instant,
    config: DaemonConfig,
    actual_http_port: RwLock<u16>,
    engines: NativeEngines,
    inner: RwLock<InnerState>,
    rules_io_lock: Mutex<()>,
    ws_subscribers: Mutex<Vec<(u64, mpsc::Sender<String>)>>,
}

impl Drop for DaemonState {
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

impl DaemonState {
    pub fn new(config: DaemonConfig) -> Self {
        let instance_id = NEXT_INSTANCE_ID.fetch_add(1, Ordering::Relaxed);
        let engines = NativeEngines::discover(
            config.wake_engine_dylib.as_deref(),
            config.turn_router_dylib.as_deref(),
            config.action_gate_dylib.as_deref(),
            config.space_layer_dylib.as_deref(),
            config.enable_native_engines,
        );
        let initial_port = config.http_port;
        let clutter_budget =
            crate::screen_layer::load_clutter_budget_from_roots(&discovery_roots());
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
        let init_dynamic_tours = data_dir
            .as_deref()
            .and_then(|d| crate::profiles::load_dynamic_tours_file(&d.join("moment-tours.json")).ok())
            .and_then(|v| v.get("tours").and_then(|t| t.as_object()).cloned())
            .unwrap_or_default();
        let init_byo_store = data_dir
            .as_deref()
            .and_then(|d| crate::hub_ops::byo_models_load_file(&d.join("byo-models.json")).ok())
            .unwrap_or_else(|| json!({ "schema_version": 1, "models": [] }));
        let state = Self {
            instance_id,
            started_at: Instant::now(),
            config,
            actual_http_port: RwLock::new(initial_port),
            engines,
            inner: RwLock::new(InnerState {
                listeners: BTreeMap::new(),
                placed_items: Vec::new(),
                decisions: BTreeMap::new(),
                desk_events: VecDeque::with_capacity(DESK_EVENTS_MAX),
                next_desk_seq: 1,
                fallback_mailbox: FallbackMailboxStore::default(),
                known_chats: HashSet::new(),
                compiled_policy_id: None,
                layers: crate::screen_layer::default_layers_vec(),
                active_layer_path: DEFAULT_ACTIVE_LAYER.to_string(),
                links: Vec::new(),
                comments_by_item: BTreeMap::new(),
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
                targeted_actor_ids: Vec::new(),
                actor_filter: None,
                profiles: init_profiles,
                active_profile_id: init_active_profile,
                voice_gate_enabled: init_voice_gate,
                dynamic_tours: init_dynamic_tours,
                byo_models_store: init_byo_store,
                tour_state: None,
            }),
            rules_io_lock: Mutex::new(()),
            ws_subscribers: Mutex::new(Vec::new()),
        };
        let initial_rules = state.list_auto_approve_rules();
        if !initial_rules.is_empty() {
            state.recompile_auto_approve_policy(&initial_rules);
        }
        state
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

    pub fn owner_token(&self) -> Option<&str> {
        self.config.owner_token.as_deref()
    }

    pub fn metrics_payload(&self) -> Value {
        let status = self.status_payload();
        json!({
            "ok": true,
            "daemon": DAEMON_NAME,
            "version": DAEMON_VERSION,
            "engine": "rust",
            "pid": std::process::id(),
            "uptime_ms": self.started_at.elapsed().as_millis() as u64,
            "http_url": self.http_url(),
            "socket_path": self.config.socket_path.display().to_string(),
            "app_provider": self.config.app_provider,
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
            "desk" | "desk/" | "coordinator-desk.html" => {
                ("coordinator-desk.html", "text/html; charset=utf-8")
            }
            "coordinator-desk.js" | "desk/coordinator-desk.js" => {
                ("coordinator-desk.js", "application/javascript; charset=utf-8")
            }
            "coordinator-desk.css" | "desk/coordinator-desk.css" => {
                ("coordinator-desk.css", "text/css; charset=utf-8")
            }
            _ => return None,
        };
        let mut dirs: Vec<PathBuf> = Vec::new();
        if let Some(d) = &self.config.screen_layer_dir {
            dirs.push(d.clone());
        }
        let roots = discovery_roots();
        for root in roots {
            dirs.push(root.join("tools/screens/show/built"));
            dirs.push(root.join("app/Sources/XdiveClient/Resources/ScreenLayer"));
            dirs.push(root.join("Contents/Resources/ScreenLayer"));
            dirs.push(root.join("Contents/Resources/brain/tools/screens/show/built"));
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

    pub fn config(&self) -> &DaemonConfig {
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

    pub fn verify_token(&self, presented: Option<&str>) -> Result<(), DaemonError> {
        let Some(expected) = self.config.token.as_deref() else {
            return Ok(());
        };
        match presented {
            Some(tok) if constant_time_eq(tok.as_bytes(), expected.as_bytes()) => Ok(()),
            _ => Err(DaemonError::Unauthorized("unauthorized".to_string())),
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
            "daemon": DAEMON_NAME,
            "version": DAEMON_VERSION,
            "pid": std::process::id(),
            "uptime_ms": self.uptime_ms(),
            "sessions": 0,
            "actors": actors_count,
            "present_connections": present_connections,
            "placed_items": placed_count,
            "decisions": decisions_count,
            "voice_gate_enabled": false,
            "screen_layer_url": self.http_url(),
            "screen_layer_ws_url": self.ws_url(),
            "http_url": self.http_url(),
            "http_port": self.http_port(),
            "socket_path": self.config.socket_path.display().to_string(),
            "upstream_http": self.config.upstream_http,
            "upstream_socket": self.config.upstream_socket.as_ref().map(|p| p.display().to_string()),
            "native_engines": self.engines.summary(),
        })
    }

    pub fn health_payload(&self) -> Value {
        json!({
            "ok": true,
            "status": "healthy",
            "daemon": DAEMON_NAME,
            "version": DAEMON_VERSION,
            "pid": std::process::id(),
            "uptime_ms": self.uptime_ms(),
            "socket_path": self.config.socket_path.display().to_string(),
            "http_port": self.http_port(),
            "native_engines": self.engines.summary(),
        })
    }

    // ---------------------------------------------------------------- hearing / presence / actors

    pub fn touch_client(
        &self,
        client: &str,
        kind: Option<&str>,
        where_map: Option<&Map<String, Value>>,
    ) {
        let now_s = self.monotonic_s();
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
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
    }

    pub fn register_present(
        &self,
        client: &str,
        req: &Map<String, Value>,
    ) -> Result<(), DaemonError> {
        let now_s = self.monotonic_s();
        let chosen_name = clean_name(req.get("name"))?;
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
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

        if let Some(ago) = req.get("ago_s").and_then(|v| v.as_f64()) {
            if ago.is_finite() && (0.0..=(30.0 * 86_400.0)).contains(&ago) {
                conn.active_s = now_s - ago;
            }
        }
        conn.present += 1;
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
        Ok(())
    }

    pub fn release_present(&self, client: &str) {
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        if let Some(conn) = guard.listeners.get_mut(client) {
            conn.present = conn.present.saturating_sub(1);
        }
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

    pub fn list_actors(&self, req: Option<&Map<String, Value>>) -> Value {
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

        let alive_ids: Vec<String> = if snapshots.is_empty() {
            Vec::new()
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

        let provider_filter = req
            .and_then(|r| r.get("provider"))
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_lowercase());
        let ephemeral_filter = req.and_then(|r| r.get("ephemeral")).and_then(|v| v.as_bool());

        let mut actors = Vec::new();
        let mut providers = BTreeSet::new();
        let mut on_call_count = 0usize;

        for cid in alive_ids {
            let Some(l) = guard.listeners.get(&cid) else {
                continue;
            };
            let held = guard
                .listeners
                .get(l.base_client())
                .map(|base| base.present > 0)
                .unwrap_or(false);
            let prov = l
                .provider
                .as_deref()
                .or(l.kind.as_deref())
                .unwrap_or("mcp")
                .to_string();
            if let Some(ref pf) = provider_filter {
                if prov.to_lowercase() != *pf {
                    continue;
                }
            }
            if let Some(ef) = ephemeral_filter {
                if l.ephemeral != ef {
                    continue;
                }
            }
            providers.insert(prov);
            if l.present > 0 || held || l.waiting > 0 {
                on_call_count += 1;
            }
            actors.push(l.to_actor_row(held, now_s));
        }

        let count = actors.len();
        json!({
            "ok": true,
            "actors": actors,
            "count": count,
            "on_call_count": on_call_count,
            "providers": providers.into_iter().collect::<Vec<_>>(),
        })
    }

    fn pure_active_listener_ids(&self, listeners: &BTreeMap<String, Listener>, now_s: f64) -> Vec<String> {
        let mut out = Vec::new();
        for l in listeners.values() {
            let held = listeners
                .get(l.base_client())
                .map(|base| base.present > 0)
                .unwrap_or(false);
            let alive = (now_s - l.active_s) <= self.config.listener_ttl_s || l.waiting > 0 || held;
            if alive {
                out.push(l.client.clone());
            }
        }
        out
    }

    // ---------------------------------------------------------------- WorkerMailbox / Wake Status

    pub fn set_worker_busy(&self, chat: &str, busy: bool) -> Result<Value, DaemonError> {
        let chat = chat.trim();
        if chat.is_empty() {
            return Err(DaemonError::BadRequest(
                "worker_busy requires chat or client".to_string(),
            ));
        }
        let now_ms = now_epoch_ms();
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

    pub fn mark_worker_idle(&self, chat: &str) -> Result<Value, DaemonError> {
        let chat = chat.trim();
        if chat.is_empty() {
            return Err(DaemonError::BadRequest(
                "worker_idle requires chat or client".to_string(),
            ));
        }
        let now_ms = now_epoch_ms();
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
        let now_ms = now_epoch_ms();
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
            "active_spawns": [],
            "open_sessions": open_sessions,
        })
    }

    // ---------------------------------------------------------------- Placed Items (Canonical `libturn_router.dylib` `placed_items_op_json`)

    fn fallback_put_placed_item(
        items: &mut Vec<Value>,
        arg: &Map<String, Value>,
    ) -> Result<Value, DaemonError> {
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
            return Err(DaemonError::BadRequest(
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
            return Err(DaemonError::BadRequest(
                "item_kind must be a non-empty kind name.".to_string(),
            ));
        }
        let made_by = arg
            .get("made_by")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        if made_by.is_empty() {
            return Err(DaemonError::BadRequest(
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
            return Err(DaemonError::BadRequest(
                "persistence must be one of persistent, ephemeral, until_cleared.".to_string(),
            ));
        }
        let layer = arg
            .get("layer")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("overlay");
        let item_id = arg
            .get("item_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| {
                let seq = NEXT_ITEM_SEQ.fetch_add(1, Ordering::Relaxed);
                format!("placed:{kind}:{}-{seq}", now_epoch_ms())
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
    ) -> Result<Value, DaemonError> {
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

        let (placed, count) = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            if let Some(router) = &self.engines.turn_router {
                if let Some(ffi_res) = router.placed_items_op(&json!({
                    "op": "put",
                    "items": guard.placed_items,
                    "arg": Value::Object(arg.clone()),
                })) {
                    let resp = ffi_res
                        .map_err(|e| DaemonError::Internal(format!("placed_items ffi error: {e}")))?;
                    if resp.get("ok") != Some(&Value::Bool(true)) {
                        let msg = resp
                            .get("error")
                            .and_then(|v| v.as_str())
                            .unwrap_or("placed_items put refused")
                            .to_string();
                        return Err(DaemonError::BadRequest(msg));
                    }
                    let placed = resp.get("placed").cloned().unwrap_or(Value::Null);
                    if let Some(next_items) = resp.get("items").and_then(|v| v.as_array()) {
                        guard.placed_items = next_items.clone();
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
        let raw_kind = placed
            .get("kind")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let made_by = placed
            .get("made_by")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let payload = placed.get("payload").cloned().unwrap_or_else(|| json!({}));

        let is_decision = raw_kind.eq_ignore_ascii_case("decision")
            || raw_kind.eq_ignore_ascii_case("proactive_suggestion")
            || item_id.starts_with("decision:")
            || item_id.starts_with("proactive:")
            || payload.get("choices").and_then(|v| v.as_array()).is_some();

        if is_decision {
            let mut dec_body = Map::new();
            dec_body.insert("decision_id".to_string(), Value::String(item_id.clone()));
            dec_body.insert("item_id".to_string(), Value::String(item_id));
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
                "rule_pattern",
                "tool",
                "action_kind",
                "confidence",
                "choices",
                "source_refs",
                "metadata",
            ] {
                if let Some(val) = req.get(key).or_else(|| payload.get(key)) {
                    dec_body.insert(key.to_string(), val.clone());
                }
            }
            let _ = self.put_decision(&dec_body);
        }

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
        if let Some(router) = &self.engines.turn_router {
            if let Some(Ok(resp)) = router.placed_items_op(&json!({
                "op": "clear",
                "items": guard.placed_items,
                "arg": Value::Object(arg.clone()),
            })) {
                if resp.get("ok") == Some(&Value::Bool(true)) {
                    let removed = resp.get("removed").and_then(|v| v.as_u64()).unwrap_or(0) as usize;
                    if let Some(next_items) = resp.get("items").and_then(|v| v.as_array()) {
                        guard.placed_items = next_items.clone();
                    }
                    return json!({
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
        let before = guard.placed_items.len();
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
            "removed": before - after,
            "count": after,
        })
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
    ) -> Result<AutoApproveRule, DaemonError> {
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
                .map_err(|e| DaemonError::Internal(format!("create rules dir failed: {e}")))?;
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
            .map_err(|e| DaemonError::Internal(format!("serialize rules failed: {e}")))?;
        serialized.push('\n');
        fs::write(&tmp_path, serialized)
            .map_err(|e| DaemonError::Internal(format!("write rules tmp failed: {e}")))?;
        fs::rename(&tmp_path, path)
            .map_err(|e| DaemonError::Internal(format!("atomic rename rules failed: {e}")))?;

        self.recompile_auto_approve_policy(&payload.rules);

        Ok(row)
    }

    fn dispatch_policy_dylib(&self, req: &Value) -> Option<Result<Value, String>> {
        if let Some(gate) = &self.engines.action_gate {
            return Some(gate.auto_approve_op(req));
        }
        if let Some(router) = &self.engines.turn_router {
            if let Some(res) = router.policy_op(req) {
                return Some(res);
            }
        }
        None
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
    pub fn evaluate_auto_approve(&self, action: &Value) -> Result<Value, DaemonError> {
        let action = Self::normalize_action_taint_provenance(action);
        let mut policy_id = {
            let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
            guard.compiled_policy_id.clone()
        };
        if policy_id.is_none() {
            let rules = self.list_auto_approve_rules();
            policy_id = self.recompile_auto_approve_policy(&rules);
        }

        let eval_req = if let Some(pid) = policy_id {
            json!({
                "op": "evaluate",
                "policy_id": pid,
                "action": action,
            })
        } else {
            json!({
                "op": "evaluate",
                "rules": self.list_auto_approve_rules(),
                "action": action,
            })
        };

        if let Some(res) = self.dispatch_policy_dylib(&eval_req) {
            return res.map_err(|e| DaemonError::Internal(format!("action_gate ffi error: {e}")));
        }

        // Minimal fail-closed fallback only when no compiled policy dylib is loaded
        Ok(json!({
            "ok": true,
            "verdict": "needs_person",
            "auto_execute": false,
            "needs_person": true,
            "matched": false,
            "rule_id": Value::Null,
            "reason": "native_policy_engine_unavailable",
        }))
    }

    /// Direct Decide-Once policy op pass-through (`compile` | `evaluate` | `drop` | `list`)
    /// to canonical `libaction_gate.dylib` (`auto_approve_op_json`).
    pub fn policy_op(&self, req: &Value) -> Result<Value, DaemonError> {
        if let Some(res) = self.dispatch_policy_dylib(req) {
            res.map_err(|e| DaemonError::Internal(format!("action_gate ffi error: {e}")))
        } else {
            Err(DaemonError::NotFound(
                "libaction_gate.dylib is not loaded".to_string(),
            ))
        }
    }

    pub fn put_decision(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let dec_id = req
            .get("decision_id")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| {
                let seq = NEXT_ITEM_SEQ.fetch_add(1, Ordering::Relaxed);
                format!("decision:{}-{seq}", now_epoch_ms())
            });
        let item_id = req
            .get("item_id")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| dec_id.clone());
        let title = req
            .get("title")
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
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|c| {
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
                .filter(|d| status_filter.map_or(true, |s| d.status == s))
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

    pub fn decision_respond(
        &self,
        decision_id: &str,
        choice_id: &str,
        modality: Option<&str>,
        actor: Option<&str>,
        metadata: Option<Value>,
        extra_req: Option<&Map<String, Value>>,
    ) -> Result<Value, DaemonError> {
        let raw_dec_id = decision_id.trim();
        let cid = choice_id.trim();
        if raw_dec_id.is_empty() {
            return Err(DaemonError::NotFound("unknown decision: (missing)".to_string()));
        }
        if cid.is_empty() {
            return Err(DaemonError::BadRequest(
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

        // Lookup decision (by decision_id or by board item_id). If caller supplied inline
        // creation fields (`title`/`rule_pattern`/`tool`) for a direct ad-hoc decision response,
        // materialize it cleanly; otherwise return 404 NotFound matching screen_layer_bridge.py.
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
        } else if let Some(extra) = extra_req.filter(|m| {
            m.get("rule_pattern").is_some()
                || m.get("title").is_some()
                || m.get("auto_create").and_then(|v| v.as_bool()) == Some(true)
        }) {
            let title = extra
                .get("title")
                .and_then(|v| v.as_str())
                .unwrap_or(raw_dec_id)
                .to_string();
            let rule_pattern = extra
                .get("rule_pattern")
                .and_then(|v| v.as_str())
                .unwrap_or(&title)
                .to_string();
            let dec = Decision {
                decision_id: raw_dec_id.to_string(),
                item_id: raw_dec_id.to_string(),
                title,
                summary: extra
                    .get("summary")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                made_by: extra
                    .get("made_by")
                    .and_then(|v| v.as_str())
                    .unwrap_or(&norm_actor)
                    .to_string(),
                worker_id: extra
                    .get("worker_id")
                    .and_then(|v| v.as_str())
                    .map(String::from),
                rule_pattern,
                tool: extra
                    .get("tool")
                    .and_then(|v| v.as_str())
                    .map(String::from),
                action_kind: extra
                    .get("action_kind")
                    .and_then(|v| v.as_str())
                    .map(String::from),
                confidence: extra.get("confidence").and_then(|v| v.as_f64()),
                source_refs: Vec::new(),
                choices: default_decision_choices(),
                status: "pending".to_string(),
                chosen_id: None,
                responses: Vec::new(),
                metadata: Value::Object(Map::new()),
                created_at: now_iso_utc(),
            };
            guard.decisions.insert(raw_dec_id.to_string(), dec);
            raw_dec_id.to_string()
        } else {
            return Err(DaemonError::NotFound(format!(
                "unknown decision: {raw_dec_id}"
            )));
        };

        let decision = guard
            .decisions
            .get_mut(&resolved_id)
            .ok_or_else(|| DaemonError::NotFound(format!("unknown decision: {resolved_id}")))?;

        let choice = decision
            .choices
            .iter()
            .find(|c| c.id == cid || c.kind == cid)
            .cloned()
            .ok_or_else(|| {
                DaemonError::BadRequest(format!(
                    "unknown choice '{cid}' for decision '{resolved_id}'"
                ))
            })?;

        let choice_kind = if !choice.kind.trim().is_empty() {
            choice.kind.trim().to_lowercase()
        } else {
            choice.id.trim().to_lowercase()
        };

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
        decision.responses.push(response_record.clone());
        let decision_snapshot = decision.clone();
        drop(guard);

        let auto_rule = if choice_kind == "always_auto_run" {
            Some(self.record_auto_approve_rule(
                &decision_snapshot,
                &choice,
                &norm_actor,
                &norm_modality,
            )?)
        } else {
            None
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
        });
        self.broadcast_ws(&json!({
            "type": "decision:resolved",
            "decision_id": result["decision_id"],
            "choice_id": result["choice_id"],
            "choice_kind": result["choice_kind"],
            "decision": result["decision"],
            "state": self.http_state_snapshot(),
        }));
        Ok(result)
    }

    // ---------------------------------------------------------------- WebSocket Fan-Out Broadcast

    pub fn subscribe_ws(&self) -> (u64, mpsc::Receiver<String>) {
        let id = NEXT_WS_SUBSCRIBER_ID.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = mpsc::channel();
        if let Ok(mut guard) = self.ws_subscribers.lock() {
            guard.push((id, tx));
        }
        (id, rx)
    }

    pub fn unsubscribe_ws(&self, id: u64) {
        if let Ok(mut guard) = self.ws_subscribers.lock() {
            guard.retain(|(sub_id, _)| *sub_id != id);
        }
    }

    pub fn broadcast_ws(&self, message: &Value) {
        let Ok(serialized) = serde_json::to_string(message) else {
            return;
        };
        if let Ok(mut guard) = self.ws_subscribers.lock() {
            guard.retain(|(_, tx)| tx.send(serialized.clone()).is_ok());
        }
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

    pub fn append_or_update_desk_event(&self, raw: &Map<String, Value>) -> Result<Value, DaemonError> {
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

        if text.trim().is_empty() && source_refs.is_empty() && worker_id.is_none() {
            return Err(DaemonError::BadRequest(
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

        let (stored, updated) = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());

            // 1. Update in-place if an explicit ID matches an existing event.
            let matched_idx = explicit_id
                .as_ref()
                .and_then(|eid| guard.desk_events.iter().position(|ev| &ev.id == eid))
                .or_else(|| {
                    // 2. For streaming voice without a stable ID, reuse the trailing partial bubble
                    // from the same speaker + modality so live partials update in-place cleanly.
                    if modality == "voice" {
                        guard.desk_events.iter().rposition(|ev| {
                            ev.partial && ev.actor_id == actor_id && ev.modality == "voice"
                        })
                    } else {
                        None
                    }
                });

            if let Some(idx) = matched_idx {
                let ev = &mut guard.desk_events[idx];
                ev.ts_iso = ts_iso;
                ev.actor_id = actor_id;
                ev.actor_name = actor_name;
                ev.mine = mine;
                ev.modality = modality;
                ev.text = text;
                ev.partial = partial;
                if worker_id.is_some() {
                    ev.worker_id = worker_id;
                }
                if decision_id.is_some() {
                    ev.decision_id = decision_id;
                }
                if reply_to.is_some() {
                    ev.reply_to = reply_to;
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
                    actor_id,
                    actor_name,
                    mine,
                    modality,
                    text,
                    partial,
                    worker_id,
                    decision_id,
                    reply_to,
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

    pub fn send_desk_message(&self, raw: &Map<String, Value>) -> Result<Value, DaemonError> {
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
        let target_actor_ids: Vec<String> = raw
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

        if text.is_empty() && links.is_empty() {
            return Err(DaemonError::BadRequest(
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

        let stored = self.append_or_update_desk_event(&event_obj)?;

        let routed = self
            .route_turn(&json!({
                "text": text,
                "modality": "typed",
                "target_actor_ids": target_actor_ids,
            }))
            .ok();

        let should_forward = raw
            .get("forward_upstream")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        let mut forwarded = false;
        if should_forward {
            if let Some(upstream_sock) = self.config.upstream_socket.clone() {
                let op_payload = if !target_actor_ids.is_empty() {
                    json!({
                        "op": "actor_steer",
                        "targeted_actor_ids": target_actor_ids,
                        "text": text,
                        "modality": "text",
                    })
                } else {
                    json!({
                        "op": "ask",
                        "text": text,
                        "modality": "text",
                    })
                };
                if let Ok(line) = serde_json::to_string(&op_payload) {
                    forwarded = true;
                    let _ = std::thread::Builder::new()
                        .name("xdive-desk-forward".to_string())
                        .spawn(move || {
                            let _ = crate::socket::forward_socket_line(&upstream_sock, &line);
                        });
                }
            }
        }

        Ok(json!({
            "ok": true,
            "event": stored["event"],
            "updated": stored["updated"],
            "target_actor_ids": target_actor_ids,
            "routed": routed,
            "forwarded_upstream": forwarded,
        }))
    }

    // ---------------------------------------------------------------- Turn Router (Native FFI)

    pub fn route_turn(&self, req: &Value) -> Result<Value, DaemonError> {
        if let Some(router) = &self.engines.turn_router {
            router
                .route(req)
                .map_err(|e| DaemonError::Internal(format!("turn_router ffi error: {e}")))
        } else {
            Err(DaemonError::NotFound(
                "libturn_router.dylib is not loaded".to_string(),
            ))
        }
    }

    // ---------------------------------------------------------------- Space Layer Engine (libspace_layer_engine.dylib)

    pub fn space_layer_filter(&self, req: &Value) -> Result<Value, DaemonError> {
        let Some(sl) = &self.engines.space_layer else {
            return Err(DaemonError::Internal(
                "libspace_layer_engine.dylib is not loaded".to_string(),
            ));
        };
        sl.filter_layers(req)
            .map_err(|e| DaemonError::Internal(format!("space_layer_engine ffi error: {e}")))
    }

    pub fn space_layer_algebra(&self, req: &Value) -> Result<Value, DaemonError> {
        let Some(sl) = &self.engines.space_layer else {
            return Err(DaemonError::Internal(
                "libspace_layer_engine.dylib is not loaded".to_string(),
            ));
        };
        sl.layer_algebra(req)
            .map_err(|e| DaemonError::Internal(format!("space_layer_engine ffi error: {e}")))
    }

    pub fn space_layer_merge(&self, req: &Value) -> Result<Value, DaemonError> {
        let Some(sl) = &self.engines.space_layer else {
            return Err(DaemonError::Internal(
                "libspace_layer_engine.dylib is not loaded".to_string(),
            ));
        };
        sl.merge_lww(req)
            .map_err(|e| DaemonError::Internal(format!("space_layer_engine ffi error: {e}")))
    }

    pub fn space_layer_member(&self, req: &Value) -> Result<Value, DaemonError> {
        let Some(sl) = &self.engines.space_layer else {
            return Err(DaemonError::Internal(
                "libspace_layer_engine.dylib is not loaded".to_string(),
            ));
        };
        sl.member_now(req)
            .map_err(|e| DaemonError::Internal(format!("space_layer_engine ffi error: {e}")))
    }

    pub fn space_layer_cursors(&self, req: &Value) -> Result<Value, DaemonError> {
        let Some(sl) = &self.engines.space_layer else {
            return Err(DaemonError::Internal(
                "libspace_layer_engine.dylib is not loaded".to_string(),
            ));
        };
        sl.cursor_algebra(req)
            .map_err(|e| DaemonError::Internal(format!("space_layer_engine ffi error: {e}")))
    }

    pub fn get_lead_mode(&self) -> Value {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        json!({
            "ok": true,
            "lead_mode": guard.lead_mode.clone(),
        })
    }

    pub fn get_targeted_actors(&self) -> Value {
        let guard = self.inner.read().unwrap_or_else(|e| e.into_inner());
        crate::hub_ops::targeted_actors_payload(&guard.targeted_actor_ids)
    }

    pub fn set_targeted_actors(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let raw = req.get("targeted_actor_ids").or_else(|| req.get("actor_ids"));
        let cleaned = crate::hub_ops::normalize_targeted_actor_ids(raw)
            .map_err(DaemonError::BadRequest)?;
        let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
        guard.targeted_actor_ids = cleaned.clone();
        Ok(crate::hub_ops::targeted_actors_payload(&cleaned))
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

    pub fn set_lead_mode(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let now_s = (now_epoch_ms() as f64) / 1000.0;
        let updated = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            let next = crate::screen_layer::normalize_lead_mode(
                req,
                guard.lead_mode.as_object(),
                now_s,
            )
            .map_err(DaemonError::BadRequest)?;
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

    pub fn create_link(&self, body: &Map<String, Value>) -> Result<Value, DaemonError> {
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
            return Err(DaemonError::BadRequest(
                "from_id and to_id are required".to_string(),
            ));
        }
        if from_id == to_id {
            return Err(DaemonError::BadRequest(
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
                format!("link:{:08x}", (now_epoch_ms() as u64).wrapping_add(seq) & 0xffff_ffff)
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

    pub fn delete_link(&self, link_id: &str) -> Result<Value, DaemonError> {
        let lid = link_id.trim();
        if lid.is_empty() {
            return Err(DaemonError::NotFound("unknown link: ".to_string()));
        }
        let removed = {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            let before = guard.links.len();
            guard.links.retain(|l| l.id != lid);
            guard.links.len() < before
        };
        if !removed {
            return Err(DaemonError::NotFound(format!("unknown link: {lid}")));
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
    ) -> Result<Value, DaemonError> {
        let iid = item_id.trim();
        if iid.is_empty() {
            return Err(DaemonError::NotFound("unknown item: ".to_string()));
        }
        let text = body
            .get("text")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        if text.is_empty() {
            return Err(DaemonError::BadRequest(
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
                format!("comment:{:08x}", (now_epoch_ms() as u64).wrapping_add(seq) & 0xffff_ffff)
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

    pub fn add_room_caption(&self, body: &Map<String, Value>) -> Result<Value, DaemonError> {
        let clean_text = body
            .get("text")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        if clean_text.is_empty() {
            return Err(DaemonError::BadRequest("text is required".to_string()));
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
        {
            let mut guard = self.inner.write().unwrap_or_else(|e| e.into_inner());
            guard.placed_items.push(item.clone());
        }
        self.broadcast_ws(&json!({ "type": "item:put", "item": item }));
        self.broadcast_ws(&json!({ "type": "caption:added", "item": item }));
        Ok(json!({
            "ok": true,
            "item": item,
        }))
    }

    pub fn parse_unified_diff_op(&self, body: &Map<String, Value>) -> Result<Value, DaemonError> {
        let diff_text = body
            .get("diff")
            .or_else(|| body.get("diff_text"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        if diff_text.is_empty() {
            return Err(DaemonError::BadRequest("diff is required".to_string()));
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

        json!({
            "ok": true,
            "daemon": DAEMON_NAME,
            "version": DAEMON_VERSION,
            "uptime_ms": self.uptime_ms(),
            "items": placed_items,
            "placed_items": placed_items,
            "links": links,
            "comments_by_item": comments_by_item,
            "desk_events": desk_events,
            "actors": actors_val.get("actors").cloned().unwrap_or_else(|| Value::Array(Vec::new())),
            "decisions": decisions_val.get("decisions").cloned().unwrap_or_else(|| Value::Array(Vec::new())),
            "auto_approve_rules": rules,
            "mailbox": mailbox,
            "layers": layers,
            "activeLayerPath": active_layer_path,
            "active_layer": active_layer_path,
            "clutter_budget": clutter_budget,
            "speech_focus": speech_focus,
            "lead_mode": lead_mode,
            "native_engines": self.engines.summary(),
        })
    }

    // ------------------------------------------------------------------ Wave 7 Stateful Stores (Profiles, Voice Gate, BYO, Dynamic Tours, Tour Session)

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
    ) -> Result<Value, DaemonError> {
        let mut guard = self.inner.write().unwrap();
        let out = crate::hub_lifecycle::profile_state_op(
            action,
            guard.profiles.clone(),
            guard.active_profile_id.clone(),
            req,
            fallback_kind,
            None,
        )
        .map_err(DaemonError::BadRequest)?;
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

    pub fn set_voice_gate(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let enabled =
            crate::hub_lifecycle::voice_gate_validate(req).map_err(DaemonError::BadRequest)?;
        let mut guard = self.inner.write().unwrap();
        guard.voice_gate_enabled = enabled;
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

    pub fn moment_tour_publish_stateful(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let mut guard = self.inner.write().unwrap();
        let out = crate::hub_lifecycle::moment_tour_publish_op(
            req,
            guard.dynamic_tours.clone(),
            None,
        )
        .map_err(DaemonError::BadRequest)?;
        if let Some(m) = out.get("dynamic_tours").and_then(|v| v.as_object()) {
            guard.dynamic_tours = m.clone();
            if let Some(dir) = self.data_dir_path() {
                let _ = crate::profiles::save_dynamic_tours_file(
                    &dir.join("moment-tours.json"),
                    &Value::Object(guard.dynamic_tours.clone()),
                );
            }
        }
        Ok(out.get("response").cloned().unwrap_or_else(|| json!({ "ok": true })))
    }

    pub fn byo_models_stateful_op(
        &self,
        action: &str,
        req: &Map<String, Value>,
    ) -> Result<Value, DaemonError> {
        let mut guard = self.inner.write().unwrap();
        let out = crate::hub_lifecycle::byo_state_op(action, &guard.byo_models_store, req, None)
            .map_err(DaemonError::BadRequest)?;
        if out.get("changed").and_then(|v| v.as_bool()) == Some(true) {
            if let Some(next_store) = out.get("store") {
                guard.byo_models_store = next_store.clone();
                if let Some(dir) = self.data_dir_path() {
                    let _ = crate::hub_ops::byo_models_save_file(
                        &dir.join("byo-models.json"),
                        &guard.byo_models_store,
                    );
                }
            }
        }
        Ok(out.get("response").cloned().unwrap_or_else(|| json!({ "ok": true })))
    }

    pub fn tour_stateful_op(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let mut guard = self.inner.write().unwrap();
        let static_tours: Vec<Value> = req
            .get("static_tours")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        let out = crate::hub_lifecycle::tour_state_op(
            req,
            guard.tour_state.as_ref(),
            &static_tours,
            &guard.dynamic_tours,
        )
        .map_err(DaemonError::BadRequest)?;
        let kind = out.get("kind").and_then(|v| v.as_str()).unwrap_or("");
        match kind {
            "stop" | "finished" => {
                guard.tour_state = None;
                Ok(out.get("response").cloned().unwrap_or_else(|| json!({ "ok": true })))
            }
            "active" => {
                guard.tour_state = out.get("tour_state").cloned().filter(|v| v.is_object());
                Ok(json!({
                    "ok": true,
                    "tour_id": out.get("tour_id").cloned().unwrap_or(Value::Null),
                    "cursor": out.get("cursor").cloned().unwrap_or(Value::Null),
                    "step": out.get("step").cloned().unwrap_or(Value::Null),
                    "finished": false,
                }))
            }
            "demonstrate" => Ok(json!({
                "ok": true,
                "step": out.get("step").cloned().unwrap_or(Value::Null),
            })),
            _ => Ok(out.get("response").cloned().unwrap_or_else(|| json!({ "ok": true }))),
        }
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
        let mut cfg = DaemonConfig::default();
        cfg.enable_native_engines = false;
        let state = DaemonState::new(cfg);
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
        let norm = DaemonState::normalize_action_taint_provenance(&raw);
        let attrs = norm.get("attributes").and_then(|v| v.as_object()).unwrap();
        assert_eq!(attrs.get("taint").and_then(|v| v.as_str()), Some("untrusted_data"));
        assert_eq!(attrs.get("speaker_verified").and_then(|v| v.as_bool()), Some(false));
        assert_eq!(attrs.get("approval_grant_id").and_then(|v| v.as_str()), Some("grant:abc"));
        assert_eq!(
            attrs.get("taint_sources").and_then(|v| v.as_array()).map(|a| a.len()),
            Some(1)
        );
    }
}
