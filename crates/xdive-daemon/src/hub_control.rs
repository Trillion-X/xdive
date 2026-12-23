//! Native arm64 Rust Hub Control Router, Dispatch/Trigger Planner & Endpoint Manager (`xdive-daemon`).
//!
//! Single authority for:
//! - Process-unique monotonic Task ID block allocator (`next_task_id_block`, public #1159)
//! - Atomic Windows loopback control endpoint writer with CSPRNG token (`write_windows_control_endpoint`)
//! - Unified 60+ op control-channel classifier & request normalizer (`classify_control_op`)
//! - Busy-dispatch planner (`plan_busy_dispatch`) & bridge dispatch receipt builder (`bridge_dispatch_receipt`)
//! - Batched trigger action preparer & response builder (`prepare_trigger_batch`, `build_trigger_response`)
//! - Handler request/response normalizers (`normalize_handler_args`, `clear_placed_diff`, `split_env_paths`)

use crate::hub_lifecycle::{control_preprocess, worker_chat_id};
use crate::hub_ops::{parse_act_draw_lines, prepare_trigger_action_heard};
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::fs;
use std::io::Read;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;
use std::time::{SystemTime, UNIX_EPOCH};

const TASK_ID_BLOCK: u64 = 100_000;
const TASK_ID_PREFIX_MASK: u64 = (1u64 << 35) - 1;

static PROCESS_TASK_BASE: OnceLock<u64> = OnceLock::new();
static HUB_TASK_BLOCK_SEQ: AtomicU64 = AtomicU64::new(0);
static ENDPOINT_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

const ASYNC_HANDLER_OPS: &[&str] = &[
    "proactive_suggest",
    "proactive_decide",
    "tour",
    "moment_tour_brief",
    "moment_tour_publish",
    "profile_get",
    "profiles_list",
    "profile_select",
    "profile_create",
    "profile_rename",
    "profile_voice_enroll",
    "voice_gate_set",
    "profile_set_gesture",
    "profile_returnable_setups",
    "harnesses_list",
    "action_ladder_resolve",
    "action_ladder_config",
    "installed_harnesses",
    "actor_open_in",
    "harness_open_prefs_get",
    "harness_open_prefs_set",
    "actor_rename",
    "attach_all_harnesses",
    "invite_chat_line",
    "actor_leave",
    "kick",
    "actor_kick",
    "unkick",
    "actor_unkick",
    "reinvite",
    "actor_reinvite",
    "invite",
    "actor_invite",
    "kicked_actors",
    "actors_live",
    "set_targeted_actors",
    "get_targeted_actors",
    "byo_models_list",
    "byo_models_save",
    "byo_models_remove",
];

const SPACE_LAYER_OPS: &[&str] = &[
    "space_layer_grant",
    "space_layer_revoke",
    "space_layer_publish",
    "space_layer_sync",
    "space_layer_filter",
    "gesture_bindings_resolve",
];

const LAYER_ALGEBRA_OPS: &[&str] = &[
    "layer_set_opacity",
    "layer_select",
    "layer_merge",
    "layer_flatten",
    "layer_group",
    "layer_duplicate",
    "layer_reorder",
    "layer_view_all",
    "layer_set_look",
];

const SESSION_REPLAY_OPS: &[&str] = &["session_save", "session_list", "session_replay"];

const SHARED_SURFACE_OPS: &[&str] = &[
    "surface_share",
    "surface_publish",
    "surface_join",
    "surface_acl",
    "trigger_fire",
    "chime",
    "surface_list",
    "surface_routes",
    "surface_draw",
    "surface_stop",
    "surface_revoke",
    "share_grant",
    "share_revoke",
    "share_access",
    "share_list",
];

const PARTY_DROP_OPS: &[&str] = &[
    "party_status",
    "party_set_mode",
    "party_knock",
    "party_respond",
    "roster_list",
    "roster_upsert",
    "drop_send",
    "drop_list",
    "drop_ack",
];

// ------------------------------------------------------------------ Randomness & Task ID Blocks

fn fill_random_bytes(buf: &mut [u8]) {
    if let Ok(mut f) = fs::File::open("/dev/urandom") {
        if f.read_exact(buf).is_ok() {
            return;
        }
    }
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(1);
    let mut state: u64 = (nanos as u64)
        ^ ((nanos >> 64) as u64)
        ^ ((std::process::id() as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15))
        ^ ENDPOINT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    for b in buf.iter_mut() {
        state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        *b = (state >> 56) as u8;
    }
}

fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

/// Allocate the starting task id for a new Hub instance (monotonic non-overlapping 100k blocks < 2^53).
pub fn next_task_id_block() -> u64 {
    let base = *PROCESS_TASK_BASE.get_or_init(|| {
        let mut raw = [0u8; 8];
        fill_random_bytes(&mut raw);
        let prefix = u64::from_le_bytes(raw) & TASK_ID_PREFIX_MASK;
        prefix * TASK_ID_BLOCK
    });
    let block_idx = HUB_TASK_BLOCK_SEQ.fetch_add(1, Ordering::Relaxed);
    base + block_idx * TASK_ID_BLOCK + 1
}

/// Atomically write Windows loopback control endpoint `{port, token}` via temp file + rename.
pub fn write_windows_control_endpoint(
    path: &Path,
    port: u16,
    explicit_token: Option<&str>,
) -> Result<Value, String> {
    let token = match explicit_token.map(str::trim).filter(|s| !s.is_empty()) {
        Some(t) => t.to_string(),
        None => {
            let mut raw = [0u8; 32];
            fill_random_bytes(&mut raw);
            hex_encode(&raw)
        }
    };
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("create endpoint dir failed: {e}"))?;
        }
    }
    let seq = ENDPOINT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("control.json");
    let tmp_path = path.with_file_name(format!("{file_name}.{}.{seq}.tmp", std::process::id()));
    let payload = serde_json::to_string(&json!({ "port": port, "token": token }))
        .map_err(|e| format!("serialize endpoint failed: {e}"))?;
    if let Err(e) = fs::write(&tmp_path, payload.as_bytes()) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("write endpoint tmp failed: {e}"));
    }
    if let Err(e) = fs::rename(&tmp_path, path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("rename endpoint failed: {e}"));
    }
    Ok(json!({
        "ok": true,
        "port": port,
        "token": token,
        "path": path.to_string_lossy(),
    }))
}

// ------------------------------------------------------------------ Unified Control Op Router

fn strip_op_key(req: &Map<String, Value>) -> Map<String, Value> {
    let mut out = Map::new();
    for (k, v) in req {
        if k != "op" {
            out.insert(k.clone(), v.clone());
        }
    }
    out
}

fn non_empty_str<'a>(val: Option<&'a Value>) -> Option<&'a str> {
    val.and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty())
}

/// Preprocess + classify any Hub control socket request in one single FFI round-trip.
pub fn classify_control_op(
    raw_line: &str,
    token: Option<&str>,
    has_sessions: bool,
    session_count: usize,
    draw_verbs: &[String],
    has_bridge: bool,
) -> Result<Value, String> {
    let pre = control_preprocess(raw_line, token)?;
    let op = pre
        .get("op")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let client = pre.get("client").and_then(|v| v.as_str()).map(String::from);
    let kind = pre.get("kind").and_then(|v| v.as_str()).map(String::from);
    let where_val = pre.get("where").cloned().unwrap_or(Value::Null);
    let req_obj = pre
        .get("req")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();

    let mut out = Map::new();
    out.insert("ok".to_string(), Value::Bool(true));
    out.insert("op".to_string(), Value::String(op.clone()));
    out.insert(
        "client".to_string(),
        client.clone().map(Value::String).unwrap_or(Value::Null),
    );
    out.insert(
        "kind".to_string(),
        kind.clone().map(Value::String).unwrap_or(Value::Null),
    );
    out.insert("where".to_string(), where_val);
    out.insert("req".to_string(), Value::Object(req_obj.clone()));

    let op_str = op.as_str();
    match op_str {
        "status" | "hello" => {
            out.insert("route".to_string(), Value::String("status".to_string()));
        }
        "present" => {
            out.insert("route".to_string(), Value::String("present".to_string()));
        }
        "listen" => {
            out.insert("route".to_string(), Value::String("listen".to_string()));
        }
        "mic" => {
            let raw_how = req_obj
                .get("how")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .or(client.as_deref().filter(|s| !s.is_empty()))
                .unwrap_or("control");
            let how: String = raw_how.chars().take(40).collect();
            out.insert("route".to_string(), Value::String("mic".to_string()));
            out.insert(
                "mic_state".to_string(),
                req_obj.get("state").cloned().unwrap_or(Value::Null),
            );
            out.insert("mic_how".to_string(), Value::String(how));
        }
        "whoami" => {
            if client.is_none() {
                out.insert("route".to_string(), Value::String("error".to_string()));
                out.insert(
                    "error_message".to_string(),
                    Value::String("whoami needs a client".to_string()),
                );
            } else {
                out.insert("route".to_string(), Value::String("whoami".to_string()));
            }
        }
        "put" => {
            out.insert("route".to_string(), Value::String("put".to_string()));
        }
        "clear_placed" => {
            out.insert("route".to_string(), Value::String("clear_placed".to_string()));
            out.insert("filter".to_string(), Value::Object(strip_op_key(&req_obj)));
        }
        "list_placed" => {
            out.insert("route".to_string(), Value::String("list_placed".to_string()));
            out.insert("filter".to_string(), Value::Object(strip_op_key(&req_obj)));
        }
        "set_actor_filter" => {
            out.insert(
                "route".to_string(),
                Value::String("set_actor_filter".to_string()),
            );
        }
        "get_actor_filter" => {
            out.insert(
                "route".to_string(),
                Value::String("get_actor_filter".to_string()),
            );
        }
        "decision_respond" => {
            out.insert(
                "route".to_string(),
                Value::String("decision_respond".to_string()),
            );
        }
        "profile_set_calibration" => {
            out.insert(
                "route".to_string(),
                Value::String("profile_set_calibration".to_string()),
            );
        }
        "actor_steer" => {
            out.insert("route".to_string(), Value::String("actor_steer".to_string()));
        }
        "trigger" => {
            out.insert("route".to_string(), Value::String("trigger".to_string()));
        }
        "worker_busy" => match worker_chat_id(&req_obj, client.as_deref(), "worker_busy") {
            Ok(chat) => {
                out.insert("route".to_string(), Value::String("worker_busy".to_string()));
                out.insert("chat_id".to_string(), Value::String(chat));
                let busy = req_obj.get("busy").and_then(|v| v.as_bool()).unwrap_or(true);
                out.insert("busy".to_string(), Value::Bool(busy));
            }
            Err(e) => {
                out.insert("route".to_string(), Value::String("error".to_string()));
                out.insert("error_message".to_string(), Value::String(e));
            }
        },
        "worker_idle" => match worker_chat_id(&req_obj, client.as_deref(), "worker_idle") {
            Ok(chat) => {
                out.insert("route".to_string(), Value::String("worker_idle".to_string()));
                out.insert("chat_id".to_string(), Value::String(chat));
            }
            Err(e) => {
                out.insert("route".to_string(), Value::String("error".to_string()));
                out.insert("error_message".to_string(), Value::String(e));
            }
        },
        "wake_status" => {
            out.insert("route".to_string(), Value::String("wake_status".to_string()));
            let chat_id = non_empty_str(req_obj.get("chat")).map(String::from);
            out.insert(
                "chat_id".to_string(),
                chat_id.map(Value::String).unwrap_or(Value::Null),
            );
            let include_finished = req_obj
                .get("include_finished")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            out.insert(
                "include_finished".to_string(),
                Value::Bool(include_finished),
            );
        }
        "lead_mode" => {
            out.insert("route".to_string(), Value::String("lead_mode".to_string()));
        }
        "profile_resolve" => {
            out.insert(
                "route".to_string(),
                Value::String("profile_resolve".to_string()),
            );
        }
        other if ASYNC_HANDLER_OPS.contains(&other) => {
            out.insert(
                "route".to_string(),
                Value::String("async_handler".to_string()),
            );
            out.insert("handler".to_string(), Value::String(format!("handle_{other}")));
        }
        other if SPACE_LAYER_OPS.contains(&other) => {
            out.insert("route".to_string(), Value::String("space_layer".to_string()));
        }
        other if LAYER_ALGEBRA_OPS.contains(&other) => {
            out.insert(
                "route".to_string(),
                Value::String("layer_algebra".to_string()),
            );
        }
        other if SESSION_REPLAY_OPS.contains(&other) => {
            out.insert(
                "route".to_string(),
                Value::String("session_replay".to_string()),
            );
        }
        other if SHARED_SURFACE_OPS.contains(&other) => {
            out.insert(
                "route".to_string(),
                Value::String("shared_surface".to_string()),
            );
            if other == "surface_publish" {
                let mut pub_req = req_obj.clone();
                let sk = req_obj
                    .get("surface_kind")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .or(kind.as_deref().filter(|s| !s.is_empty()))
                    .unwrap_or("display");
                pub_req.insert("kind".to_string(), Value::String(sk.to_string()));
                out.insert("prepared_req".to_string(), Value::Object(pub_req));
            } else if other == "surface_draw" {
                let mut draw_req = req_obj.clone();
                let dk = req_obj
                    .get("draw_kind")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .or(kind.as_deref().filter(|s| !s.is_empty()))
                    .unwrap_or("");
                draw_req.insert("kind".to_string(), Value::String(dk.to_string()));
                out.insert("prepared_req".to_string(), Value::Object(draw_req));
            }
        }
        other if PARTY_DROP_OPS.contains(&other) => {
            out.insert("route".to_string(), Value::String("party_drop".to_string()));
        }
        other => {
            let draw_set: HashSet<String> = draw_verbs.iter().map(|s| s.to_ascii_lowercase()).collect();
            let lines_arr = req_obj.get("lines").and_then(|v| v.as_array());
            if other == "act" && !has_sessions {
                if let Some(lines) = lines_arr {
                    let (all_draw, _) = parse_act_draw_lines(lines, &draw_set);
                    if all_draw {
                        out.insert(
                            "route".to_string(),
                            Value::String("act_offline_draw".to_string()),
                        );
                        return Ok(Value::Object(out));
                    }
                }
            }
            if !has_sessions {
                out.insert("route".to_string(), Value::String("offline".to_string()));
            } else if session_count > 1 {
                out.insert("route".to_string(), Value::String("error".to_string()));
                out.insert(
                    "error_message".to_string(),
                    Value::String("connect only one app for MCP control".to_string()),
                );
            } else {
                out.insert(
                    "route".to_string(),
                    Value::String("session_forward".to_string()),
                );
                let enrich = matches!(other, "act" | "run_task");
                out.insert("enrich_actor".to_string(), Value::Bool(enrich));
                let draw_lines = if other == "act" && has_bridge {
                    lines_arr
                        .map(|lines| {
                            let (_, dl) = parse_act_draw_lines(lines, &draw_set);
                            Value::Array(dl.into_iter().map(Value::String).collect())
                        })
                        .unwrap_or_else(|| json!([]))
                } else {
                    json!([])
                };
                out.insert("draw_lines".to_string(), draw_lines);
            }
        }
    }

    Ok(Value::Object(out))
}

// ------------------------------------------------------------------ Dispatch & Trigger Planners

/// Compute `chat_key`, `harness`, `mode`, and full receipt for `Hub._bridge_dispatch_actor`.
pub fn bridge_dispatch_receipt(
    actor: &Value,
    route: Option<&Value>,
    busy_now: bool,
    has_wake_cmd: bool,
    has_steer_cmd: bool,
    has_spawn_cmd: bool,
    scheduled: Option<bool>,
) -> Value {
    let chat_key = non_empty_str(actor.get("client_id"))
        .or_else(|| non_empty_str(actor.get("id")))
        .or_else(|| non_empty_str(actor.get("name")))
        .unwrap_or("worker")
        .to_string();
    let harness = route
        .and_then(|r| non_empty_str(r.get("harness_id")))
        .or_else(|| non_empty_str(actor.get("harness_id")))
        .or_else(|| non_empty_str(actor.get("provider")))
        .map(String::from);
    let mode = if busy_now {
        if has_steer_cmd {
            "steer"
        } else {
            "dispatch_or_spawn"
        }
    } else if has_wake_cmd {
        "wake"
    } else if has_spawn_cmd {
        "spawn"
    } else {
        "inbox_only"
    };
    let sched = scheduled.unwrap_or(false);
    json!({
        "ok": true,
        "chat": chat_key,
        "harness": harness,
        "mode": mode,
        "busy": busy_now,
        "has_wake_cmd": has_wake_cmd,
        "has_steer_cmd": has_steer_cmd,
        "scheduled": sched,
        "dispatched": sched && mode != "inbox_only",
    })
}

/// Interpret `decide_dispatch` output when a target actor/listener is busy (`steer` | `spawn` | `fallback`).
pub fn plan_busy_dispatch(
    plan: Option<&Value>,
    name: &str,
    text: &str,
    has_steer_cmd: bool,
    worker_suffix: bool,
    route: Option<&Value>,
) -> Value {
    let first_action = plan
        .and_then(|p| p.get("actions"))
        .and_then(|a| a.as_array())
        .and_then(|arr| arr.first());
    let raw_decision = first_action
        .and_then(|a| a.get("decision"))
        .and_then(|v| v.as_str());
    let decision = match raw_decision {
        Some("steer") if has_steer_cmd => "steer",
        Some("spawn") => "spawn",
        _ => "fallback",
    };
    let default_actor = if worker_suffix {
        format!("{name}-worker")
    } else {
        "worker".to_string()
    };
    let spawn_actor = first_action
        .and_then(|a| non_empty_str(a.get("actor")))
        .map(String::from)
        .unwrap_or(default_actor);
    let spawn_title: String = if text.is_empty() {
        "Voice task".to_string()
    } else {
        text.chars().take(60).collect()
    };
    let harness = route
        .and_then(|r| r.get("harness_id"))
        .and_then(|v| v.as_str())
        .map(String::from);
    json!({
        "ok": true,
        "decision": decision,
        "spawn_actor": spawn_actor,
        "spawn_title": spawn_title,
        "harness": harness,
    })
}

/// Prepare all trigger actions in one batch call instead of N FFI calls.
pub fn prepare_trigger_batch(actions: &[Value], trigger: &Value, now_iso: &str) -> Vec<Value> {
    let empty_map = Map::new();
    let trigger_map = trigger.as_object().unwrap_or(&empty_map);
    actions
        .iter()
        .map(|act| {
            let act_map = act.as_object().unwrap_or(&empty_map);
            let spec = prepare_trigger_action_heard(act_map, trigger_map, now_iso);
            json!({
                "decision": act.get("decision").cloned().unwrap_or(Value::Null),
                "session_id": act.get("session_id").cloned().unwrap_or(Value::Null),
                "actor": act.get("actor").cloned().unwrap_or(Value::Null),
                "reason": act.get("reason").cloned().unwrap_or(Value::Null),
                "heard": spec.get("heard").cloned().unwrap_or(Value::Null),
                "title": spec.get("title").cloned().unwrap_or(Value::Null),
            })
        })
        .collect()
}

/// Build canonical `Hub.handle_trigger` response dict (omits `"steered"` when empty).
pub fn build_trigger_response(
    modality: &Value,
    actions: &Value,
    woken: &Value,
    spawned: &Value,
    steered: Option<&Value>,
) -> Value {
    let mut out = Map::new();
    out.insert("ok".to_string(), Value::Bool(true));
    out.insert("modality".to_string(), modality.clone());
    out.insert("actions".to_string(), actions.clone());
    out.insert("woken".to_string(), woken.clone());
    out.insert("spawned".to_string(), spawned.clone());
    if let Some(st) = steered.filter(|v| v.as_array().map(|a| !a.is_empty()).unwrap_or(false)) {
        out.insert("steered".to_string(), st.clone());
    }
    Value::Object(out)
}

// ------------------------------------------------------------------ Handler Arg Normalizers & Helpers

pub fn normalize_handler_args(handler: &str, req: &Value, extra: Option<&Value>) -> Value {
    let obj = req.as_object();
    match handler {
        "actors_live" => {
            let refresh = obj
                .and_then(|m| m.get("refresh"))
                .map(|v| *v != Value::Bool(false))
                .unwrap_or(true);
            let publish = obj
                .and_then(|m| m.get("publish"))
                .map(|v| match v {
                    Value::Bool(b) => *b,
                    Value::Null => false,
                    _ => true,
                })
                .unwrap_or(true);
            let provider = obj
                .and_then(|m| m.get("provider"))
                .and_then(|v| v.as_str())
                .map(String::from);
            let ephemeral = obj.and_then(|m| m.get("ephemeral")).and_then(|v| v.as_bool());
            let include_dissolving = obj
                .and_then(|m| m.get("include_dissolving"))
                .map(|v| *v != Value::Bool(false))
                .unwrap_or(true);
            json!({
                "ok": true,
                "args": {
                    "refresh": refresh,
                    "publish": publish,
                    "provider": provider,
                    "ephemeral": ephemeral,
                    "include_dissolving": include_dissolving,
                }
            })
        }
        "attach_all_harnesses" => {
            let home = obj
                .and_then(|m| m.get("home"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from);
            let dry_run = obj
                .and_then(|m| m.get("dry_run"))
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let harnesses = obj
                .and_then(|m| m.get("harnesses"))
                .filter(|v| v.is_array())
                .cloned();
            json!({
                "ok": true,
                "args": { "home": home, "dry_run": dry_run, "harnesses": harnesses }
            })
        }
        "harnesses_list" => {
            let path_env = obj.and_then(|m| m.get("path_env")).and_then(|v| v.as_str()).map(String::from);
            let apps_dir = obj
                .and_then(|m| m.get("apps_dir"))
                .filter(|v| v.is_string() || v.is_array())
                .cloned();
            let extra_harnesses = obj
                .and_then(|m| m.get("extra_harnesses"))
                .filter(|v| v.is_array())
                .cloned();
            let env = obj.and_then(|m| m.get("env")).filter(|v| v.is_object()).cloned();
            json!({
                "ok": true,
                "args": {
                    "path_env": path_env,
                    "apps_dir": apps_dir,
                    "extra_harnesses": extra_harnesses,
                    "env": env,
                }
            })
        }
        "action_ladder_resolve" => {
            let task = obj
                .and_then(|m| m.get("task"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let domain = obj.and_then(|m| m.get("domain")).and_then(|v| v.as_str()).map(String::from);
            let app = obj.and_then(|m| m.get("app")).and_then(|v| v.as_str()).map(String::from);
            let available_interfaces = obj.and_then(|m| m.get("available_interfaces")).cloned();
            let failed_rungs = obj.and_then(|m| m.get("failed_rungs")).cloned();
            let extra_rungs = obj
                .and_then(|m| m.get("extra_rungs"))
                .filter(|v| v.is_array())
                .cloned();
            let config = obj.and_then(|m| m.get("config")).filter(|v| v.is_object()).cloned();
            json!({
                "ok": true,
                "args": {
                    "task": task,
                    "domain": domain,
                    "app": app,
                    "available_interfaces": available_interfaces,
                    "failed_rungs": failed_rungs,
                    "extra_rungs": extra_rungs,
                    "config": config,
                }
            })
        }
        "moment_tour_brief" => {
            let active_profile_id = extra
                .and_then(|e| e.get("active_profile_id"))
                .and_then(|v| v.as_str());
            let actor_id = obj
                .and_then(|m| m.get("actor_id"))
                .and_then(|v| v.as_str())
                .or(active_profile_id)
                .map(String::from);
            let current_context = obj
                .and_then(|m| m.get("current_context"))
                .filter(|v| v.is_object())
                .cloned()
                .unwrap_or_else(|| json!({}));
            let capabilities = obj
                .and_then(|m| m.get("capabilities"))
                .filter(|v| v.is_array())
                .cloned();
            json!({
                "ok": true,
                "args": {
                    "has_inline_profile": obj.and_then(|m| m.get("person_profile")).map(|v| !v.is_null()).unwrap_or(false),
                    "actor_id": actor_id,
                    "current_context": current_context,
                    "tools_dir": obj.and_then(|m| m.get("tools_dir")).cloned().unwrap_or(Value::Null),
                    "capabilities": capabilities,
                    "max_demos": obj.and_then(|m| m.get("max_demos")).cloned().unwrap_or(Value::Null),
                }
            })
        }
        "profile_resolve" => {
            let active_profile_id = extra
                .and_then(|e| e.get("active_profile_id"))
                .and_then(|v| v.as_str());
            let target = obj
                .and_then(|m| m.get("profile"))
                .filter(|v| !v.is_null())
                .or_else(|| obj.and_then(|m| m.get("profile_id")).filter(|v| !v.is_null()))
                .or_else(|| obj.and_then(|m| m.get("actor_id")).filter(|v| !v.is_null()))
                .cloned()
                .unwrap_or_else(|| Value::String(active_profile_id.unwrap_or("base:default").to_string()));
            let now_dt = obj
                .and_then(|m| m.get("now_dt"))
                .filter(|v| !v.is_null())
                .or_else(|| obj.and_then(|m| m.get("now")).filter(|v| !v.is_null()))
                .cloned()
                .unwrap_or(Value::Null);
            json!({
                "ok": true,
                "args": {
                    "target": target,
                    "overlays": obj.and_then(|m| m.get("overlays")).cloned().unwrap_or(Value::Null),
                    "context": obj.and_then(|m| m.get("context")).cloned().unwrap_or(Value::Null),
                    "now_dt": now_dt,
                }
            })
        }
        "decision_resolved_event" => {
            let mut ev = Map::new();
            ev.insert("type".to_string(), Value::String("decision:resolved".to_string()));
            for k in [
                "decision_id",
                "choice_id",
                "status",
                "modality",
                "actor",
                "auto_rule",
                "worker_jump",
            ] {
                if let Some(v) = obj.and_then(|m| m.get(k)) {
                    ev.insert(k.to_string(), v.clone());
                }
            }
            json!({ "ok": true, "event": Value::Object(ev) })
        }
        _ => json!({ "ok": false, "error": format!("unknown handler normalizer: {handler}") }),
    }
}

pub fn clear_placed_diff(prev_items: &[Value], next_items: &[Value]) -> Vec<String> {
    let next_ids: HashSet<&str> = next_items
        .iter()
        .filter_map(|it| it.get("item_id").and_then(|v| v.as_str()))
        .collect();
    let mut removed: Vec<String> = Vec::new();
    for it in prev_items {
        if let Some(id) = it.get("item_id").and_then(|v| v.as_str()) {
            if !id.is_empty() && !next_ids.contains(id) && !removed.iter().any(|r| r == id) {
                removed.push(id.to_string());
            }
        }
    }
    removed
}

pub fn split_env_paths(raw: Option<&str>, pathsep: &str, home: Option<&str>) -> Option<Vec<String>> {
    let s = raw.filter(|r| !r.is_empty())?;
    let sep = if pathsep.is_empty() { ":" } else { pathsep };
    let out: Vec<String> = s
        .split(sep)
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .map(|p| {
            if let Some(rest) = p.strip_prefix("~/") {
                if let Some(h) = home {
                    return Path::new(h).join(rest).to_string_lossy().into_owned();
                }
            } else if p == "~" {
                if let Some(h) = home {
                    return h.to_string();
                }
            }
            p.to_string()
        })
        .collect();
    Some(out)
}

pub fn should_drop_probe_log(
    message: &str,
    has_exc: bool,
    is_invalid_upgrade: bool,
    is_invalid_message: bool,
    cause_is_eof: bool,
) -> bool {
    if message != "opening handshake failed" || !has_exc {
        return false;
    }
    is_invalid_upgrade || (is_invalid_message && cause_is_eof)
}

// ------------------------------------------------------------------ FFI & Daemon Dispatcher

pub fn dispatch_hub_control_op(op: &str, req: &Value) -> Option<Value> {
    match op {
        "hub_next_task_id_block" => Some(json!({
            "ok": true,
            "start": next_task_id_block(),
        })),
        "hub_write_windows_control_endpoint" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if path.is_empty() {
                return Some(json!({ "ok": false, "error": "path is required" }));
            }
            let port = req.get("port").and_then(|v| v.as_u64()).unwrap_or(0) as u16;
            let token = req.get("token").and_then(|v| v.as_str());
            match write_windows_control_endpoint(Path::new(path), port, token) {
                Ok(res) => Some(res),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_classify_control_op" => {
            let raw_line = req.get("raw_line").and_then(|v| v.as_str()).unwrap_or("");
            let token = req.get("token").and_then(|v| v.as_str());
            let has_sessions = req
                .get("has_sessions")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let session_count = req
                .get("session_count")
                .and_then(|v| v.as_u64())
                .unwrap_or(if has_sessions { 1 } else { 0 }) as usize;
            let draw_verbs: Vec<String> = req
                .get("draw_verbs")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| v.as_str().map(String::from))
                        .collect()
                })
                .unwrap_or_default();
            let has_bridge = req
                .get("has_bridge")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            match classify_control_op(
                raw_line,
                token,
                has_sessions,
                session_count,
                &draw_verbs,
                has_bridge,
            ) {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_bridge_dispatch_receipt" => {
            let actor = req.get("actor").unwrap_or(&Value::Null);
            let route = req.get("route").filter(|v| v.is_object());
            let busy_now = req.get("busy_now").and_then(|v| v.as_bool()).unwrap_or(false);
            let has_wake_cmd = req
                .get("has_wake_cmd")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let has_steer_cmd = req
                .get("has_steer_cmd")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let has_spawn_cmd = req
                .get("has_spawn_cmd")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let scheduled = req.get("scheduled").and_then(|v| v.as_bool());
            Some(bridge_dispatch_receipt(
                actor,
                route,
                busy_now,
                has_wake_cmd,
                has_steer_cmd,
                has_spawn_cmd,
                scheduled,
            ))
        }
        "hub_plan_busy_dispatch" => {
            let plan = req.get("plan").filter(|v| v.is_object());
            let name = req.get("name").and_then(|v| v.as_str()).unwrap_or("worker");
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let has_steer_cmd = req
                .get("has_steer_cmd")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let worker_suffix = req
                .get("worker_suffix")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let route = req.get("route").filter(|v| v.is_object());
            Some(plan_busy_dispatch(
                plan,
                name,
                text,
                has_steer_cmd,
                worker_suffix,
                route,
            ))
        }
        "hub_prepare_trigger_batch" => {
            let actions = req
                .get("actions")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let trigger = req.get("trigger").unwrap_or(&Value::Null);
            let now_iso = req.get("now_iso").and_then(|v| v.as_str()).unwrap_or("");
            Some(json!({
                "ok": true,
                "items": prepare_trigger_batch(&actions, trigger, now_iso),
            }))
        }
        "hub_build_trigger_response" => {
            let modality = req.get("modality").unwrap_or(&Value::Null);
            let actions = req.get("actions").unwrap_or(&Value::Null);
            let woken = req.get("woken").unwrap_or(&Value::Null);
            let spawned = req.get("spawned").unwrap_or(&Value::Null);
            let steered = req.get("steered");
            Some(json!({
                "ok": true,
                "response": build_trigger_response(modality, actions, woken, spawned, steered),
            }))
        }
        "hub_normalize_handler_args" => {
            let handler = req.get("handler").and_then(|v| v.as_str()).unwrap_or("");
            let inner = req.get("req").unwrap_or(&Value::Null);
            let extra = req.get("extra");
            Some(normalize_handler_args(handler, inner, extra))
        }
        "hub_clear_placed_diff" => {
            let prev = req
                .get("prev_items")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let next = req
                .get("next_items")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            Some(json!({
                "ok": true,
                "removed_ids": clear_placed_diff(&prev, &next),
            }))
        }
        "hub_split_env_paths" => {
            let raw = req.get("raw").and_then(|v| v.as_str());
            let pathsep = req.get("pathsep").and_then(|v| v.as_str()).unwrap_or(":");
            let home = req.get("home").and_then(|v| v.as_str());
            Some(json!({
                "ok": true,
                "paths": split_env_paths(raw, pathsep, home),
            }))
        }
        "hub_should_drop_probe_log" => {
            let message = req.get("message").and_then(|v| v.as_str()).unwrap_or("");
            let has_exc = req.get("has_exc").and_then(|v| v.as_bool()).unwrap_or(false);
            let is_invalid_upgrade = req
                .get("is_invalid_upgrade")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let is_invalid_message = req
                .get("is_invalid_message")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let cause_is_eof = req
                .get("cause_is_eof")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            Some(json!({
                "ok": true,
                "drop": should_drop_probe_log(
                    message,
                    has_exc,
                    is_invalid_upgrade,
                    is_invalid_message,
                    cause_is_eof,
                ),
            }))
        }
        _ => None,
    }
}

// ------------------------------------------------------------------ Unit Tests

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn task_id_blocks_are_monotonic_nonzero_and_json_safe() {
        let a = next_task_id_block();
        let b = next_task_id_block();
        assert!(a >= 1);
        assert_eq!(b - a, TASK_ID_BLOCK);
        assert!(b < (1u64 << 53));
    }

    #[test]
    fn classify_control_op_routes_all_categories_and_enforces_rules() {
        let draw = vec!["circle".to_string(), "arrow".to_string()];

        let st = classify_control_op(r#"{"op":"status"}"#, None, false, 0, &draw, false).unwrap();
        assert_eq!(st["route"], "status");

        let mic = classify_control_op(
            r#"{"op":"mic","state":"paused","how":"0123456789012345678901234567890123456789EXTRA"}"#,
            None,
            false,
            0,
            &draw,
            false,
        )
        .unwrap();
        assert_eq!(mic["route"], "mic");
        assert_eq!(mic["mic_how"].as_str().unwrap().len(), 40);

        let ah = classify_control_op(
            r#"{"op":"profiles_list","client":"c1"}"#,
            None,
            false,
            0,
            &draw,
            false,
        )
        .unwrap();
        assert_eq!(ah["route"], "async_handler");
        assert_eq!(ah["handler"], "handle_profiles_list");

        let surf = classify_control_op(
            r#"{"op":"surface_publish","kind":"window"}"#,
            None,
            false,
            0,
            &draw,
            false,
        )
        .unwrap();
        assert_eq!(surf["route"], "shared_surface");
        assert_eq!(surf["prepared_req"]["kind"], "window");

        // Offline draw-only act bypass
        let act_draw = classify_control_op(
            r#"{"op":"act","lines":["circle 100 100 40"]}"#,
            None,
            false,
            0,
            &draw,
            false,
        )
        .unwrap();
        assert_eq!(act_draw["route"], "act_offline_draw");

        // Multi-session refusal preserves client for hearing.touch before raising
        let multi = classify_control_op(
            r#"{"op":"observe","client":"mcp_1"}"#,
            None,
            true,
            2,
            &draw,
            false,
        )
        .unwrap();
        assert_eq!(multi["route"], "error");
        assert_eq!(multi["client"], "mcp_1");
        assert_eq!(
            multi["error_message"],
            "connect only one app for MCP control"
        );
    }

    #[test]
    fn busy_dispatch_and_trigger_batch_match_hub_contract() {
        let plan = json!({ "actions": [{ "decision": "spawn", "actor": "" }] });
        let out = plan_busy_dispatch(
            Some(&plan),
            "Claude",
            "Run the full test suite",
            false,
            true,
            Some(&json!({"harness_id": "claude-code"})),
        );
        assert_eq!(out["decision"], "spawn");
        assert_eq!(out["spawn_actor"], "Claude-worker");
        assert_eq!(out["harness"], "claude-code");

        let resp = build_trigger_response(
            &json!("voice"),
            &json!([]),
            &json!([]),
            &json!([]),
            Some(&json!([])),
        );
        assert!(resp.get("steered").is_none());
    }

    #[test]
    fn windows_control_endpoint_atomic_roundtrip() {
        let dir = std::env::temp_dir().join(format!("xdive-wce-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let p = dir.join("control-8765.json");
        let res = write_windows_control_endpoint(&p, 54321, None).unwrap();
        let tok = res["token"].as_str().unwrap();
        assert_eq!(tok.len(), 64);
        let parsed: Value = serde_json::from_str(&fs::read_to_string(&p).unwrap()).unwrap();
        assert_eq!(parsed["port"], 54321);
        assert_eq!(parsed["token"], tok);
        let _ = fs::remove_file(&p);
        let _ = fs::remove_dir(&dir);
    }

    #[test]
    fn classify_control_op_routes_kick_unkick_reinvite_invite() {
        for op in [
            "kick",
            "actor_kick",
            "actor_leave",
            "unkick",
            "actor_unkick",
            "reinvite",
            "actor_reinvite",
            "invite",
            "actor_invite",
            "kicked_actors",
        ] {
            let line = serde_json::to_string(&json!({ "op": op, "actor_id": "bot-1" })).unwrap();
            let res = classify_control_op(&line, None, false, 0, &[], false).unwrap();
            assert_eq!(res["route"], "async_handler", "op={op}");
            assert_eq!(res["handler"], format!("handle_{op}"), "op={op}");
        }
    }
}
