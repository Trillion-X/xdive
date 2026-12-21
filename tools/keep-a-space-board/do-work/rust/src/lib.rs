//! Pure-Rust engine for `tools/keep-a-space-board`.
//!
//! Exports clean Rust library APIs and C-ABI JSON-in/JSON-out functions
//! (`libspace_board_engine.dylib`).

pub mod board_store;
pub mod catalogue_placement;
pub mod config;
pub mod errors;
pub mod layer_io;
pub mod model3d_item;

use base64::Engine as _;
use serde::Deserialize;
use serde_json::{json, Value};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};

fn into_c_string(s: String) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new("{\"error\":true,\"message\":\"nul byte\"}").unwrap())
        .into_raw()
}

fn json_err(msg: &str) -> *mut c_char {
    into_c_string(json!({ "error": true, "message": msg }).to_string())
}

fn ffi_guard<F>(f: F) -> *mut c_char
where
    F: FnOnce() -> *mut c_char,
{
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(ptr) => ptr,
        Err(_) => json_err("internal panic across FFI boundary"),
    }
}

fn to_json_val<T: serde::Serialize>(val: &T) -> Result<Value, errors::SpaceBoardError> {
    serde_json::to_value(val).map_err(|e| {
        errors::SpaceBoardError::new(
            errors::SpaceBoardErrorCode::SerializationError,
            "serialize_failed",
            format!("serialization failed: {e}"),
        )
    })
}

unsafe fn read_c_str(ptr: *const c_char) -> Result<String, String> {
    if ptr.is_null() {
        return Err("null json pointer".into());
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(|s| s.to_string())
        .map_err(|e| format!("invalid utf-8: {e}"))
}

fn parse_optional_policy<T: serde::de::DeserializeOwned + Default>(
    v: &Value,
) -> Result<T, errors::SpaceBoardError> {
    match v.get("policy") {
        None | Some(Value::Null) => Ok(T::default()),
        Some(p) => serde_json::from_value(p.clone()).map_err(|e| {
            errors::SpaceBoardError::new(
                errors::SpaceBoardErrorCode::InvalidConfig,
                "invalid_policy_json",
                format!("malformed policy JSON: {e}"),
            )
        }),
    }
}

/// C-ABI JSON-in/JSON-out: Catalogue spatial placement operations
/// (`to_meters`, `snap_to_grid`, `snap_to_anchor`, `add_bookmark`, `check_fit`,
/// `place_item`, `find_non_colliding_position`, `list_bookmarks`, `list_placements`).
#[no_mangle]
pub unsafe extern "C" fn space_board_catalogue_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let v: Value = match serde_json::from_str(&raw) {
            Ok(val) => val,
            Err(e) => return json_err(&format!("invalid json: {e}")),
        };
        let op = v.get("op").and_then(|x| x.as_str()).unwrap_or("");
        let policy: catalogue_placement::CataloguePolicy = match parse_optional_policy(&v) {
            Ok(p) => p,
            Err(e) => return into_c_string(e.to_json_value().to_string()),
        };

        let store_path = v
            .get("store_path")
            .and_then(|x| x.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(PathBuf::from);

        let res: Result<Value, errors::SpaceBoardError> = (|| match op {
            "to_meters" => {
                let val = v["value"].as_f64().unwrap_or(f64::NAN);
                let unit = v["unit"].as_str().unwrap_or("");
                catalogue_placement::to_meters(val, unit, &policy)
                    .map(|m| json!({ "ok": true, "meters": m }))
            }
            "snap_to_grid" => {
                let x = v["x_m"].as_f64().unwrap_or(f64::NAN);
                let y = v["y_m"].as_f64().unwrap_or(f64::NAN);
                let grid = v["grid_step_m"].as_f64().unwrap_or(0.05);
                catalogue_placement::snap_to_grid(x, y, grid)
                    .map(|(gx, gy)| json!({ "ok": true, "x_m": gx, "y_m": gy }))
            }
            "snap_to_anchor" => {
                let room: catalogue_placement::RoomBounds =
                    serde_json::from_value(v["room"].clone()).map_err(|e| {
                        errors::SpaceBoardError::new(
                            errors::SpaceBoardErrorCode::InvalidConfig,
                            "invalid_room",
                            format!("invalid room: {e}"),
                        )
                    })?;
                catalogue_placement::snap_to_anchor(
                    &room,
                    v["width_m"].as_f64().unwrap_or(f64::NAN),
                    v["depth_m"].as_f64().unwrap_or(f64::NAN),
                    v["yaw_deg"].as_f64().unwrap_or(0.0),
                    v["anchor"].as_str().unwrap_or("center"),
                    v["margin_m"].as_f64().unwrap_or(0.0),
                )
                .map(|(x, y)| json!({ "ok": true, "x_m": x, "y_m": y }))
            }
            "add_bookmark" => {
                let mut store = catalogue_placement::CataloguePlacementStore::new(store_path, policy)?;
                let tags: Vec<String> = v
                    .get("tags")
                    .and_then(|x| x.as_array())
                    .map(|a| a.iter().filter_map(|i| i.as_str().map(String::from)).collect())
                    .unwrap_or_default();
                let bm = store.add_bookmark(
                    v["title"].as_str().unwrap_or(""),
                    v["category"].as_str().unwrap_or(""),
                    v["mount_kind"].as_str().unwrap_or("floor"),
                    v["width"].as_f64().unwrap_or(f64::NAN),
                    v["depth"].as_f64().unwrap_or(f64::NAN),
                    v["height"].as_f64().unwrap_or(f64::NAN),
                    v["unit"].as_str().unwrap_or("m"),
                    v["source_url"].as_str().unwrap_or(""),
                    v["model_ref"].as_str().unwrap_or(""),
                    v["model_blake3"].as_str().unwrap_or(""),
                    v["made_by"].as_str().unwrap_or("actor:user"),
                    tags,
                    v.get("bookmark_id").and_then(|x| x.as_str()).map(String::from),
                )?;
                Ok(json!({ "ok": true, "bookmark": to_json_val(&bm)? }))
            }
            "check_fit" => {
                let store = catalogue_placement::CataloguePlacementStore::new(store_path, policy)?;
                let room: catalogue_placement::RoomBounds =
                    serde_json::from_value(v["room"].clone()).map_err(|e| {
                        errors::SpaceBoardError::new(
                            errors::SpaceBoardErrorCode::InvalidConfig,
                            "invalid_room",
                            format!("invalid room: {e}"),
                        )
                    })?;
                let fit = store.check_fit(
                    v["bookmark_id"].as_str().unwrap_or(""),
                    &room,
                    v["x_m"].as_f64().unwrap_or(f64::NAN),
                    v["y_m"].as_f64().unwrap_or(f64::NAN),
                    v["z_m"].as_f64().unwrap_or(0.0),
                    v["yaw_deg"].as_f64().unwrap_or(0.0),
                    v["enforce_clearance"].as_bool().unwrap_or(true),
                )?;
                Ok(json!({ "ok": true, "fit": to_json_val(&fit)? }))
            }
            "place_item" => {
                let mut store = catalogue_placement::CataloguePlacementStore::new(store_path, policy)?;
                let room: catalogue_placement::RoomBounds =
                    serde_json::from_value(v["room"].clone()).map_err(|e| {
                        errors::SpaceBoardError::new(
                            errors::SpaceBoardErrorCode::InvalidConfig,
                            "invalid_room",
                            format!("invalid room: {e}"),
                        )
                    })?;
                let placed = store.place_item(
                    v["bookmark_id"].as_str().unwrap_or(""),
                    &room,
                    v["made_by"].as_str().unwrap_or("actor:user"),
                    v["x_m"].as_f64().unwrap_or(f64::NAN),
                    v["y_m"].as_f64().unwrap_or(f64::NAN),
                    v["z_m"].as_f64().unwrap_or(0.0),
                    v["yaw_deg"].as_f64().unwrap_or(0.0),
                    v["enforce_clearance"].as_bool().unwrap_or(true),
                    v.get("placement_id").and_then(|x| x.as_str()).map(String::from),
                )?;
                Ok(json!({ "ok": true, "placement": placed }))
            }
            "find_non_colliding_position" => {
                let store = catalogue_placement::CataloguePlacementStore::new(store_path, policy)?;
                let room: catalogue_placement::RoomBounds =
                    serde_json::from_value(v["room"].clone()).map_err(|e| {
                        errors::SpaceBoardError::new(
                            errors::SpaceBoardErrorCode::InvalidConfig,
                            "invalid_room",
                            format!("invalid room: {e}"),
                        )
                    })?;
                let (nx, ny) = store.find_non_colliding_position(
                    v["bookmark_id"].as_str().unwrap_or(""),
                    &room,
                    v["preferred_x_m"].as_f64().unwrap_or(0.0),
                    v["preferred_y_m"].as_f64().unwrap_or(0.0),
                    v["z_m"].as_f64().unwrap_or(0.0),
                    v["yaw_deg"].as_f64().unwrap_or(0.0),
                    v["step_m"].as_f64().unwrap_or(0.2),
                    v["enforce_clearance"].as_bool().unwrap_or(true),
                )?;
                Ok(json!({ "ok": true, "x_m": nx, "y_m": ny }))
            }
            "list_bookmarks" => {
                let store = catalogue_placement::CataloguePlacementStore::new(store_path, policy)?;
                Ok(json!({ "ok": true, "bookmarks": to_json_val(&store.bookmarks)? }))
            }
            "list_placements" => {
                let store = catalogue_placement::CataloguePlacementStore::new(store_path, policy)?;
                let room_id = v.get("room_id").and_then(|x| x.as_str());
                let rows: Vec<_> = store
                    .placements
                    .values()
                    .filter(|p| room_id.map_or(true, |r| p.room_id == r))
                    .collect();
                Ok(json!({ "ok": true, "placements": to_json_val(&rows)? }))
            }
            other => Err(errors::SpaceBoardError::new(
                errors::SpaceBoardErrorCode::InvalidConfig,
                "unknown_catalogue_op",
                format!("unknown catalogue op: {other}"),
            )),
        })();

        match res {
            Ok(val) => into_c_string(val.to_string()),
            Err(e) => into_c_string(e.to_json_value().to_string()),
        }
    })
}

/// C-ABI JSON-in/JSON-out: 3D model header inspection, LOD validation, and layer projection.
#[no_mangle]
pub unsafe extern "C" fn space_board_model3d_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        #[derive(Deserialize)]
        struct Model3DCReq {
            op: String,
            #[serde(default)]
            policy: Option<model3d_item::Model3DPolicy>,
            #[serde(default)]
            tier: Option<String>,
            #[serde(default)]
            triangles: u64,
            #[serde(default)]
            byte_size: u64,
            #[serde(default = "default_tex")]
            max_texture_px: u32,
            #[serde(default)]
            bounds_extents_m: Option<[f64; 3]>,
            #[serde(default)]
            scale: Option<[f64; 3]>,
            #[serde(default)]
            viewport_px: Option<[u32; 2]>,
            #[serde(default)]
            anchor_norm: Option<[f64; 2]>,
            #[serde(default)]
            file_path: Option<String>,
        }
        fn default_tex() -> u32 {
            1024
        }

        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: Model3DCReq = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let policy = req.policy.unwrap_or_default();
        let res: Result<Value, errors::SpaceBoardError> = match req.op.as_str() {
            "validate_lod" => model3d_item::validate_lod_budget(
                req.tier.as_deref().unwrap_or("overlay_card"),
                req.triangles,
                req.byte_size,
                req.max_texture_px,
                &policy,
            )
            .and_then(|r| to_json_val(&r)),
            "project_rect" => model3d_item::project_to_layer_rect(
                req.bounds_extents_m.unwrap_or([0.8, 1.6, 0.6]),
                req.scale.unwrap_or([1.0, 1.0, 1.0]),
                req.viewport_px.unwrap_or([1920, 1080]),
                req.anchor_norm.unwrap_or([0.5, 0.5]),
                &policy,
            )
            .and_then(|r| to_json_val(&r)),
            "inspect_header" => {
                let p = req.file_path.as_deref().unwrap_or("");
                model3d_item::inspect_model_header(Path::new(p), &policy)
                    .and_then(|r| to_json_val(&r))
            }
            other => Err(errors::SpaceBoardError::new(
                errors::SpaceBoardErrorCode::InvalidConfig,
                "unknown_model3d_op",
                format!("unknown model3d op: {other}"),
            )),
        };
        match res {
            Ok(val) => into_c_string(val.to_string()),
            Err(e) => into_c_string(e.to_json_value().to_string()),
        }
    })
}

/// C-ABI JSON-in/JSON-out: Detect/import external board payloads, validate recipes, build voice mindmaps, and export PNG/PDF/recipe.
#[no_mangle]
pub unsafe extern "C" fn space_board_layer_io_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let v: Value = match serde_json::from_str(&raw) {
            Ok(val) => val,
            Err(e) => return json_err(&format!("invalid json: {e}")),
        };
        let op = v.get("op").and_then(|x| x.as_str()).unwrap_or("");
        let res: Result<Value, errors::SpaceBoardError> = (|| match op {
            "detect_format" => layer_io::detect_external_board_format(&v["payload"])
                .map(|fmt| json!({ "ok": true, "format": fmt })),
            "validate_recipe" => {
                layer_io::validate_layer_recipe(&v["recipe"])?;
                Ok(json!({ "ok": true, "valid": true }))
            }
            "import_and_export_recipe" => {
                let mut store =
                    board_store::SpaceBoardStore::new(None, board_store::ItemKindRegistry::default())?;
                let mut marks = board_store::MarksStore::new();
                let lp = v.get("layer_path").and_then(|x| x.as_str()).unwrap_or("/imported");
                let fmt = v.get("fmt").and_then(|x| x.as_str()).unwrap_or("auto");
                let made_by = v.get("made_by").and_then(|x| x.as_str()).unwrap_or("actor:importer");
                let imp = layer_io::import_external_board(
                    &mut store,
                    &mut marks,
                    &v["payload"],
                    fmt,
                    lp,
                    made_by,
                    60.0,
                    60.0,
                )?;
                let exp = layer_io::export_layer(&store, &marks, lp, "recipe", None, None, 640, 360, 6, 1.0)?;
                Ok(json!({ "ok": true, "import": imp, "export": exp }))
            }
            "export_png_b64" | "export_pdf_b64" => {
                let mut store =
                    board_store::SpaceBoardStore::new(None, board_store::ItemKindRegistry::default())?;
                let mut marks = board_store::MarksStore::new();
                let lp = v.get("layer_path").and_then(|x| x.as_str()).unwrap_or("/imported");
                let made_by = v.get("made_by").and_then(|x| x.as_str()).unwrap_or("actor:importer");
                if !v["payload"].is_null() {
                    let fmt = v.get("fmt").and_then(|x| x.as_str()).unwrap_or("auto");
                    let _ = layer_io::import_external_board(
                        &mut store,
                        &mut marks,
                        &v["payload"],
                        fmt,
                        lp,
                        made_by,
                        60.0,
                        60.0,
                    )?;
                }
                let width = v.get("width").and_then(|x| x.as_u64()).unwrap_or(640) as u32;
                let height = v.get("height").and_then(|x| x.as_u64()).unwrap_or(360) as u32;
                let target_fmt = if op == "export_png_b64" { "png" } else { "pdf" };
                let exp = layer_io::export_layer(&store, &marks, lp, target_fmt, None, None, width, height, 6, 1.0)?;
                let b64 = base64::engine::general_purpose::STANDARD.encode(&exp.bytes);
                Ok(json!({
                    "ok": true,
                    "format": exp.format,
                    "byte_count": exp.bytes.len(),
                    "sha256": exp.sha256,
                    "data_b64": b64,
                }))
            }
            "voice_mindmap" => {
                let mut store =
                    board_store::SpaceBoardStore::new(None, board_store::ItemKindRegistry::default())?;
                let transcript = v.get("transcript").and_then(|x| x.as_str()).unwrap_or("");
                let made_by = v.get("made_by").and_then(|x| x.as_str()).unwrap_or("actor:user");
                let lp = v.get("layer_path").and_then(|x| x.as_str()).unwrap_or("/");
                let map_id = v.get("map_id").and_then(|x| x.as_str());
                let title = v.get("title").and_then(|x| x.as_str());
                let cx = v.get("center_x").and_then(|x| x.as_f64()).unwrap_or(500.0);
                let cy = v.get("center_y").and_then(|x| x.as_f64()).unwrap_or(300.0);
                let out = layer_io::build_voice_ramble_mindmap(
                    &mut store, transcript, made_by, lp, map_id, title, cx, cy,
                )?;
                Ok(json!({ "ok": true, "mindmap": out }))
            }
            other => Err(errors::SpaceBoardError::new(
                errors::SpaceBoardErrorCode::InvalidConfig,
                "unknown_layer_io_op",
                format!("unknown layer_io op: {other}"),
            )),
        })();
        match res {
            Ok(val) => into_c_string(val.to_string()),
            Err(e) => into_c_string(e.to_json_value().to_string()),
        }
    })
}

/// C-ABI JSON-in/JSON-out: `board_store` pure helpers and store operations
/// (`progress_music`, `sketch_strokes`, `board_game_new`, `board_game_move`,
/// `spatial_audio`, `parse_voice_move`, `put`, `list`, `search`, `auto_arrange`, `create_slide_from_layer`).
#[no_mangle]
pub unsafe extern "C" fn space_board_store_op_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let v: Value = match serde_json::from_str(&raw) {
            Ok(val) => val,
            Err(e) => return json_err(&format!("invalid json: {e}")),
        };
        let op = v.get("op").and_then(|x| x.as_str()).unwrap_or("");
        let store_path = v
            .get("store_path")
            .and_then(|x| x.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(PathBuf::from);

        let res: Result<Value, errors::SpaceBoardError> = (|| match op {
            "progress_music" => {
                let ratio = v
                    .get("progress")
                    .or_else(|| v.get("progress_ratio"))
                    .or_else(|| v.get("percent"))
                    .and_then(|x| x.as_f64())
                    .unwrap_or(0.0);
                let normalized = if v.get("percent").is_some() && ratio > 1.0 {
                    ratio / 100.0
                } else {
                    ratio
                };
                let tier = board_store::resolve_progress_music_tier(normalized, v.get("profiles"))?;
                Ok(json!({ "ok": true, "tier": tier }))
            }
            "sketch_strokes" => {
                let prompt = v
                    .get("utterance")
                    .or_else(|| v.get("prompt"))
                    .and_then(|x| x.as_str())
                    .unwrap_or("");
                let x = v.get("x").and_then(|x| x.as_f64()).unwrap_or(0.0);
                let y = v.get("y").and_then(|x| x.as_f64()).unwrap_or(0.0);
                let w = v.get("width").and_then(|x| x.as_f64()).unwrap_or(280.0);
                let h = v.get("height").and_then(|x| x.as_f64()).unwrap_or(200.0);
                let out = board_store::build_sketch_strokes(prompt, x, y, w, h, v.get("shapes_data"))?;
                Ok(json!({ "ok": true, "sketch": out }))
            }
            "board_game_new" => {
                let game = v.get("game").and_then(|x| x.as_str()).unwrap_or("tic-tac-toe");
                let human = v.get("human_actor").and_then(|x| x.as_str()).unwrap_or("actor:human");
                let ai = v.get("ai_actor").and_then(|x| x.as_str()).unwrap_or("actor:ai");
                let state = board_store::board_game_new(game, human, ai)?;
                Ok(json!({ "ok": true, "state": state }))
            }
            "board_game_move" => {
                let mv = v.get("move").unwrap_or(&Value::Null);
                let actor = v.get("actor").and_then(|x| x.as_str());
                let ai_reply = v.get("ai_reply").and_then(|x| x.as_bool()).unwrap_or(true);
                let state = board_store::board_game_move(&v["state"], mv, actor, ai_reply)?;
                Ok(json!({ "ok": true, "state": state }))
            }
            "spatial_audio" => {
                let vw = v.get("viewport_w").and_then(|x| x.as_f64()).unwrap_or(1440.0);
                let vh = v.get("viewport_h").and_then(|x| x.as_f64()).unwrap_or(900.0);
                let params = board_store::compute_spatial_audio_params(&v["item"], vw, vh)?;
                Ok(json!({ "ok": true, "audio": params }))
            }
            "parse_voice_move" => {
                let transcript = v["transcript"].as_str().unwrap_or("");
                let items = v
                    .get("items")
                    .and_then(|x| x.as_array())
                    .cloned()
                    .unwrap_or_default();
                let parsed = board_store::parse_voice_move_command(transcript, &items);
                Ok(json!({ "ok": true, "command": parsed }))
            }
            "put" => {
                let mut store =
                    board_store::SpaceBoardStore::new(store_path, board_store::ItemKindRegistry::default())?;
                let req = board_store::PutItemRequest {
                    kind: v["kind"].as_str().unwrap_or("").into(),
                    title: v.get("title").and_then(|x| x.as_str()).map(String::from),
                    x: v.get("x").and_then(|x| x.as_f64()).unwrap_or(0.0),
                    y: v.get("y").and_then(|x| x.as_f64()).unwrap_or(0.0),
                    width: v.get("width").and_then(|x| x.as_f64()),
                    height: v.get("height").and_then(|x| x.as_f64()),
                    layer_path: v.get("layer_path").and_then(|x| x.as_str()).unwrap_or("/").into(),
                    made_by: v.get("made_by").and_then(|x| x.as_str()).unwrap_or("actor:user").into(),
                    data: v.get("data").cloned().unwrap_or_else(|| json!({})),
                    item_id: v.get("item_id").and_then(|x| x.as_str()).map(String::from),
                    reason: v.get("reason").and_then(|x| x.as_str()).map(String::from),
                    step_id: v.get("step_id").and_then(|x| x.as_str()).map(String::from),
                    job_id: v.get("job_id").and_then(|x| x.as_str()).map(String::from),
                    ttl_mode: v.get("ttl_mode").and_then(|x| x.as_str()).map(String::from),
                    fade_policy: v.get("fade_policy").cloned(),
                };
                let item = store.put(req)?;
                Ok(json!({ "ok": true, "item": item }))
            }
            "search" => {
                let store =
                    board_store::SpaceBoardStore::new(store_path, board_store::ItemKindRegistry::default())?;
                let query = v.get("query").and_then(|x| x.as_str()).unwrap_or("");
                let mode = v.get("mode").and_then(|x| x.as_str()).unwrap_or("words");
                let lp = v.get("layer_path").and_then(|x| x.as_str());
                let results = store.search(query, mode, lp);
                Ok(json!({ "ok": true, "results": results }))
            }
            other => Err(errors::SpaceBoardError::new(
                errors::SpaceBoardErrorCode::InvalidConfig,
                "unknown_store_op",
                format!("unknown store op: {other}"),
            )),
        })();

        match res {
            Ok(val) => into_c_string(val.to_string()),
            Err(e) => into_c_string(e.to_json_value().to_string()),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_board_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::board_store::*;
    use crate::catalogue_placement::*;
    use crate::errors::SpaceBoardErrorCode;
    use crate::layer_io::*;
    use crate::model3d_item::*;

    #[test]
    fn catalogue_placement_collision_clearance_snapping_and_persistence() {
        let dir = tempfile::tempdir().unwrap();
        let store_path = dir.path().join("catalogue.json");
        let mut store =
            CataloguePlacementStore::new(Some(store_path.clone()), CataloguePolicy::default())
                .unwrap();

        let bm = store
            .add_bookmark(
                "Ergonomic Desk",
                "table",
                "floor",
                160.0,
                80.0,
                75.0,
                "cm",
                "https://example.com/desk",
                "files://desk.glb",
                "abc123",
                "actor:brian",
                vec!["office".into()],
                None,
            )
            .unwrap();
        assert!(bm.bookmark_id.starts_with("cat:"));
        assert_eq!(bm.dimensions_m.width, 1.6);
        assert_eq!(bm.dimensions_m.depth, 0.8);

        let room = RoomBounds {
            room_id: "office".into(),
            width_m: 4.0,
            depth_m: 3.5,
            height_m: 2.8,
        };

        // Floor mount at z != 0 fails closed
        assert_eq!(
            store
                .check_fit(&bm.bookmark_id, &room, 0.5, 0.2, 0.5, 0.0, true)
                .unwrap_err()
                .code,
            SpaceBoardErrorCode::FloorMountRequired
        );

        // Snap to north wall & place
        let (sx, sy) = snap_to_anchor(&room, 1.6, 0.8, 0.0, "north_wall", 0.1).unwrap();
        let (gx, gy) = snap_to_grid(sx, sy, 0.05).unwrap();
        let op1 = store
            .place_item(&bm.bookmark_id, &room, "actor:brian", gx, gy, 0.0, 0.0, true, None)
            .unwrap();
        assert_eq!(op1["op"], "place_catalogue_item");
        assert_eq!(op1["kind"], "model-3d");

        // Overlapping placement refused with collision error
        assert_eq!(
            store
                .check_fit(&bm.bookmark_id, &room, gx, gy, 0.0, 0.0, true)
                .unwrap_err()
                .code,
            SpaceBoardErrorCode::CollisionWithExistingItem
        );

        // Collision-avoiding search finds a clean slot automatically
        let (nx, ny) = store
            .find_non_colliding_position(&bm.bookmark_id, &room, gx, gy, 0.0, 0.0, 0.2, true)
            .unwrap();
        assert!(store
            .check_fit(&bm.bookmark_id, &room, nx, ny, 0.0, 0.0, true)
            .is_ok());

        // Reload from disk preserves bookmarks & placements
        let reloaded =
            CataloguePlacementStore::new(Some(store_path), CataloguePolicy::default()).unwrap();
        assert_eq!(reloaded.bookmarks.len(), 1);
        assert_eq!(reloaded.placements.len(), 1);
    }

    #[test]
    fn model3d_glb_usdz_obj_validation_lod_and_transform_aabb() {
        let dir = tempfile::tempdir().unwrap();
        let policy = Model3DPolicy::default();
        let kinds = ItemKindRegistry::default();

        let mut glb = Vec::new();
        glb.extend_from_slice(b"glTF");
        glb.extend_from_slice(&2u32.to_le_bytes());
        glb.extend_from_slice(&20u32.to_le_bytes());
        glb.extend_from_slice(&[0u8; 8]);
        let glb_path = dir.path().join("chair.glb");
        std::fs::write(&glb_path, &glb).unwrap();

        let item = build_model3d_screen_layer_item(
            "m3d-1",
            "Chair",
            &glb_path,
            "actor:brian",
            12_000,
            1024,
            "overlay_card",
            [0.8, 1.2, 0.8],
            [0.5, 0.5],
            [1920, 1080],
            &policy,
            &kinds,
        )
        .unwrap();
        assert_eq!(item["kind"], "model-3d");
        assert_eq!(item["asset"]["gltf_version"], 2);
        assert_eq!(item["lod"]["passed"], true);

        let mut bad_glb = glb.clone();
        bad_glb[8..12].copy_from_slice(&999u32.to_le_bytes());
        assert_eq!(
            inspect_model_bytes(".glb", &bad_glb, &policy).unwrap_err().code,
            SpaceBoardErrorCode::GlbLengthMismatch
        );

        let usdz = [0x50u8, 0x4b, 0x03, 0x04, 0x14, 0x00];
        let info_u = inspect_model_bytes(".usdz", &usdz, &policy).unwrap();
        assert_eq!(info_u.stage_renderer, "quicklook-stage");

        let obj = b"# cube\nv 0.0 0.0 0.0\nv 1.0 0.0 0.0\nv 0.0 1.0 0.0\nf 1 2 3\n";
        let info_o = inspect_model_bytes(".obj", obj, &policy).unwrap();
        assert_eq!(info_o.mime, "model/obj");

        assert_eq!(
            validate_lod_budget("thumbnail_glance", 99_000, 1024, 512, &policy)
                .unwrap_err()
                .code,
            SpaceBoardErrorCode::TriangleBudgetExceeded
        );

        let tf = Transform3D {
            position: [1.0, 2.0, 3.0],
            rotation_deg: [0.0, 90.0, 0.0],
            scale: [2.0, 1.0, 1.0],
        };
        let (wmin, wmax) = tf.transform_aabb([0.0, 0.0, 0.0], [1.0, 1.0, 0.5]).unwrap();
        assert_eq!(wmin, [1.0, 2.0, 1.0]);
        assert_eq!(wmax, [1.5, 3.0, 3.0]);
    }

    #[test]
    fn layer_io_excalidraw_figma_miro_import_and_recipe_png_pdf_export() {
        let mut store = SpaceBoardStore::new(None, ItemKindRegistry::default()).unwrap();
        let mut marks = MarksStore::new();

        let excal = json!({
            "type": "excalidraw",
            "elements": [
                { "id": "r1", "type": "rectangle", "x": 10, "y": 20, "width": 200, "height": 100, "name": "Start" },
                { "id": "t1", "type": "text", "x": 300, "y": 40, "width": 180, "height": 80, "text": "Finish" },
                {
                    "id": "a1",
                    "type": "arrow",
                    "x": 210,
                    "y": 70,
                    "points": [[0, 0], [90, 10]],
                    "startBinding": { "elementId": "r1" },
                    "endBinding": { "elementId": "t1" },
                    "strokeColor": "#ffaa00"
                }
            ]
        });
        assert_eq!(detect_external_board_format(&excal).unwrap(), "excalidraw");
        let imp_ex = import_external_board(&mut store, &mut marks, &excal, "auto", "/ex", "actor:brian", 60.0, 60.0).unwrap();
        assert_eq!(imp_ex["counts"]["items"], 2);
        assert_eq!(imp_ex["counts"]["marks"], 1);
        assert_eq!(imp_ex["counts"]["links"], 1);

        let exp_recipe = export_layer(&store, &marks, "/ex", "recipe", None, None, 640, 360, 6, 1.0).unwrap();
        validate_layer_recipe(exp_recipe.recipe.as_ref().unwrap()).unwrap();
        assert_eq!(exp_recipe.item_count, 2);
        assert_eq!(exp_recipe.mark_count, 1);
        assert_eq!(exp_recipe.link_count, 1);

        let exp_png = export_layer(&store, &marks, "/ex", "png", None, None, 320, 180, 6, 1.0).unwrap();
        assert!(exp_png.bytes.starts_with(b"\x89PNG\r\n\x1a\n"));

        let exp_pdf = export_layer(&store, &marks, "/ex", "pdf", None, None, 640, 360, 6, 1.0).unwrap();
        assert!(exp_pdf.bytes.starts_with(b"%PDF-1.4\n"));
        assert!(String::from_utf8_lossy(&exp_pdf.bytes).ends_with("%%EOF\n"));

        let figma = json!({
            "document": {
                "type": "DOCUMENT",
                "children": [{
                    "type": "CANVAS",
                    "children": [
                        { "id": "f1", "type": "FRAME", "name": "Hero", "absoluteBoundingBox": { "x": 100, "y": 50, "width": 400, "height": 200 } },
                        { "id": "f2", "type": "TEXT", "name": "Heading", "characters": "Hello", "absoluteBoundingBox": { "x": 120, "y": 70, "width": 200, "height": 60 } },
                        { "id": "f3", "type": "LINE", "name": "Divider", "absoluteBoundingBox": { "x": 100, "y": 260, "width": 400, "height": 2 } }
                    ]
                }]
            }
        });
        let imp_fig = import_external_board(&mut store, &mut marks, &figma, "auto", "/fig", "actor:ai", 40.0, 40.0).unwrap();
        assert_eq!(imp_fig["counts"]["items"], 2);
        assert_eq!(imp_fig["counts"]["marks"], 1);

        let miro = json!({
            "data": [
                { "id": "m1", "type": "sticky_note", "position": { "x": 0, "y": 0 }, "geometry": { "width": 200, "height": 150 }, "data": { "content": "Idea A" } },
                { "id": "m2", "type": "card", "position": { "x": 300, "y": 0 }, "geometry": { "width": 220, "height": 150 }, "data": { "title": "Spec B" } },
                { "id": "c1", "type": "connector", "startItem": { "id": "m1" }, "endItem": { "id": "m2" }, "captions": [{ "content": "leads to" }] }
            ]
        });
        let imp_miro = import_external_board(&mut store, &mut marks, &miro, "auto", "/miro", "actor:ai", 20.0, 20.0).unwrap();
        assert_eq!(imp_miro["counts"]["items"], 2);
        assert_eq!(imp_miro["counts"]["links"], 1);

        let mm1 = build_voice_ramble_mindmap(
            &mut store,
            "Launch plan. Build Rust engine, then run tests, and also ship docs",
            "actor:ai",
            "/mm",
            Some("mm-launch"),
            None,
            500.0,
            300.0,
        )
        .unwrap();
        assert!(mm1["total_nodes"].as_u64().unwrap() >= 3);
        let mm2 = build_voice_ramble_mindmap(
            &mut store,
            "Finally celebrate",
            "actor:ai",
            "/mm",
            Some("mm-launch"),
            None,
            500.0,
            300.0,
        )
        .unwrap();
        assert_eq!(
            mm2["total_nodes"].as_u64().unwrap(),
            mm1["total_nodes"].as_u64().unwrap() + 1
        );
    }

    #[test]
    fn board_store_auto_arrange_privacy_mask_and_voice_move_helpers() {
        let mut store = SpaceBoardStore::new(None, ItemKindRegistry::default()).unwrap();
        let n1 = store
            .put(PutItemRequest {
                kind: "note".into(),
                title: Some("Alpha Card".into()),
                x: 50.0,
                y: 50.0,
                width: Some(200.0),
                height: Some(120.0),
                layer_path: "/ws".into(),
                made_by: "actor:brian".into(),
                ..Default::default()
            })
            .unwrap();
        let n2 = store
            .put(PutItemRequest {
                kind: "note".into(),
                title: Some("Beta Card".into()),
                x: 50.0,
                y: 50.0,
                width: Some(200.0),
                height: Some(120.0),
                layer_path: "/ws".into(),
                made_by: "actor:brian".into(),
                ..Default::default()
            })
            .unwrap();
        store
            .link_items(n1["id"].as_str().unwrap(), n2["id"].as_str().unwrap(), "next", "actor:brian")
            .unwrap();

        let arranged = store
            .auto_arrange("flow", Some("/ws"), 80.0, 80.0, 30.0, 30.0, 3, "actor:brian")
            .unwrap();
        assert_eq!(arranged["moved_count"], 2);
        let a1 = store.get(n1["id"].as_str().unwrap()).unwrap();
        let a2 = store.get(n2["id"].as_str().unwrap()).unwrap();
        assert!(a2["x"].as_f64().unwrap() > a1["x"].as_f64().unwrap());

        store
            .put(PutItemRequest {
                kind: "privacy-mask".into(),
                title: Some("Secrets".into()),
                x: a1["x"].as_f64().unwrap(),
                y: a1["y"].as_f64().unwrap(),
                width: Some(250.0),
                height: Some(150.0),
                layer_path: "/ws".into(),
                made_by: "actor:brian".into(),
                ..Default::default()
            })
            .unwrap();
        let all = store.list(Some("/ws"), None);
        let for_ai = store.redact_items_for_viewer(&all, "ai");
        let ai_n1 = for_ai.iter().find(|it| it["id"] == n1["id"]).unwrap();
        assert_eq!(ai_n1["masked"], true);
        assert_eq!(ai_n1["title"], "[MASKED PRIVATE AREA]");

        let mv = parse_voice_move_command("move Alpha Card right 120px", &all).unwrap();
        assert_eq!(mv["mode"], "delta");
        assert_eq!(mv["dx"], 120.0);

        let audio = compute_spatial_audio_params(&a1, 1440.0, 900.0).unwrap();
        assert!(audio["gain"].as_f64().unwrap() >= 0.25);
    }

    #[test]
    fn regression_utf8_hex_png_cap_lock_security_and_malformed_policy() {
        // 1. Hostile multi-byte UTF-8 input in parse_hex_rgb MUST NEVER panic
        assert_eq!(parse_hex_rgb(Some("€"), (11, 22, 33)), (11, 22, 33));
        assert_eq!(parse_hex_rgb(Some("#€€€"), (11, 22, 33)), (11, 22, 33));
        assert_eq!(parse_hex_rgb(Some("#€€€€€€"), (11, 22, 33)), (11, 22, 33));
        assert_eq!(parse_hex_rgb(Some("#0f8"), (0, 0, 0)), (0, 255, 136));

        // 2. PNG export enforces SpaceBoardConfig::max_export_dimension_px (8192)
        let err = render_layer_png_bytes(&[], &[], &[], 9000, 9000, (10, 10, 10)).unwrap_err();
        assert_eq!(err.code, SpaceBoardErrorCode::InvalidDimensions);
        let err_zero = render_layer_png_bytes(&[], &[], &[], 0, 100, (10, 10, 10)).unwrap_err();
        assert_eq!(err_zero.code, SpaceBoardErrorCode::InvalidDimensions);

        // 3. Lock ownership security: non-maker cannot lock, rotate, patch_data, resize, crop, remove, unlock
        let mut store = SpaceBoardStore::new(None, ItemKindRegistry::default()).unwrap();
        let item = store
            .put(PutItemRequest {
                kind: "note".into(),
                title: Some("Guarded".into()),
                x: 10.0,
                y: 20.0,
                width: Some(120.0),
                height: Some(80.0),
                layer_path: "/sec".into(),
                made_by: "actor:alice".into(),
                ..Default::default()
            })
            .unwrap();
        let id = item["id"].as_str().unwrap();

        // Non-maker cannot lock
        assert_eq!(
            store.lock(id, "actor:mallory").unwrap_err().code,
            SpaceBoardErrorCode::ItemLocked
        );
        // Maker locks
        store.lock(id, "actor:alice").unwrap();
        // Non-maker refused on EVERY mutating op
        assert_eq!(
            store.move_item(id, 50.0, 50.0, "actor:mallory", None).unwrap_err().code,
            SpaceBoardErrorCode::ItemLocked
        );
        assert_eq!(
            store.rotate(id, 45.0, "actor:mallory").unwrap_err().code,
            SpaceBoardErrorCode::ItemLocked
        );
        assert_eq!(
            store.patch_data(id, json!({"text": "pwned"}), "actor:mallory", false).unwrap_err().code,
            SpaceBoardErrorCode::ItemLocked
        );
        assert_eq!(
            store.resize(id, 200.0, 200.0, "actor:mallory").unwrap_err().code,
            SpaceBoardErrorCode::ItemLocked
        );
        assert_eq!(
            store.crop(id, 0.0, 0.0, 0.5, 0.5, "ratio", false, "actor:mallory").unwrap_err().code,
            SpaceBoardErrorCode::ItemLocked
        );
        assert_eq!(
            store.remove(id, "actor:mallory").unwrap_err().code,
            SpaceBoardErrorCode::ItemLocked
        );
        assert_eq!(
            store.unlock(id, "actor:mallory").unwrap_err().code,
            SpaceBoardErrorCode::ItemLocked
        );
        // Maker can rotate, patch_data, and unlock
        store.rotate(id, 30.0, "actor:alice").unwrap();
        store.patch_data(id, json!({"text": "ok"}), "actor:alice", false).unwrap();
        store.unlock(id, "actor:alice").unwrap();
        // After unlock, mallory can mutate
        store.rotate(id, 60.0, "actor:mallory").unwrap();

        // 4. Malformed "policy" JSON rejected by space_board_catalogue_json FFI
        let bad_req = CString::new(r#"{"op":"to_meters","value":10,"unit":"m","policy":"not-an-object"}"#).unwrap();
        unsafe {
            let ptr = space_board_catalogue_json(bad_req.as_ptr());
            let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
            space_board_free_string(ptr);
            let v: Value = serde_json::from_str(&s).unwrap();
            assert_eq!(v["error"], true);
            assert_eq!(v["reason_code"], "invalid_policy_json");
        }
    }

    #[test]
    fn board_store_full_l101_parity_helpers_and_methods() {
        // Pure helpers
        let tier = resolve_progress_music_tier(0.72, None).unwrap();
        assert!((tier["progress"].as_f64().unwrap() - 0.72).abs() < 1e-6);
        assert!(tier["bpm"].as_i64().unwrap() > 0);

        let sk_house = build_sketch_strokes("draw a house please", 10.0, 20.0, 280.0, 200.0, None).unwrap();
        assert_eq!(sk_house["matched_shapes"], json!(["house"]));
        assert!(sk_house["strokes_world"].as_array().unwrap().len() >= 2);
        let sk_cloud = build_sketch_strokes("abstract cloud", 10.0, 20.0, 280.0, 200.0, None).unwrap();
        assert_eq!(sk_cloud["matched_shapes"], json!(["cloud"]));
        let sk_fallback = build_sketch_strokes("quantum widget", 10.0, 20.0, 280.0, 200.0, None).unwrap();
        assert_eq!(sk_fallback["matched_shapes"], json!(["geometric-fallback"]));

        // Tic-tac-toe + Chess
        let ttt = board_game_new("tic-tac-toe", "actor:brian", "actor:ai").unwrap();
        let ttt2 = board_game_move(&ttt, &json!({"cell": 4}), Some("actor:brian"), true).unwrap();
        assert_eq!(ttt2["board"][4], "X");
        assert!(ttt2["moves"].as_array().unwrap().len() >= 2);
        let chess = board_game_new("chess", "actor:brian", "actor:ai").unwrap();
        let chess2 = board_game_move(&chess, &json!({"from": "e2", "to": "e4"}), Some("actor:brian"), true).unwrap();
        assert_eq!(chess2["moves"].as_array().unwrap().len(), 2);
        assert!(board_game_move(&chess, &json!({"from": "e2", "to": "e5"}), Some("actor:brian"), false).is_err());

        // Full store methods
        let mut store = SpaceBoardStore::new(None, ItemKindRegistry::default()).unwrap();
        let it = store
            .put(PutItemRequest {
                kind: "note".into(),
                title: Some("Sprint Launch Plan".into()),
                x: 100.0,
                y: 120.0,
                width: Some(240.0),
                height: Some(160.0),
                layer_path: "/team".into(),
                made_by: "actor:brian".into(),
                data: json!({"text": "Ship Rust parity", "transcript": "voice memo"}),
                step_id: Some("step-1".into()),
                job_id: Some("job-42".into()),
                ttl_mode: Some("job".into()),
                fade_policy: Some(json!({"mode": "slow"})),
                ..Default::default()
            })
            .unwrap();
        let id = it["id"].as_str().unwrap();
        assert!(it.get("supports_improve").is_some());
        assert!(it.get("interactive").is_some());
        assert!(it.get("resizable").is_some());
        assert_eq!(it["ttl_mode"], "job");
        assert_eq!(it["fade_policy"]["mode"], "slow");

        // select_by_actor, act_on_selected, move_by, undo_by_actor, redo_by_actor
        store.select_by_actor("actor:brian", Some("actor:brian"), Some("/team")).unwrap();
        let acted = store
            .act_on_selected("move_by", "actor:brian", 25.0, -10.0, None, None, None, None, None, None, None)
            .unwrap();
        assert_eq!(acted["selected_count"], 1);
        assert_eq!(store.get(id).unwrap()["x"], 125.0);
        assert_eq!(store.get(id).unwrap()["y"], 110.0);
        let undone = store.undo_by_actor("actor:brian", 1, None).unwrap();
        assert_eq!(undone.len(), 1);
        assert_eq!(store.get(id).unwrap()["x"], 100.0);
        let redone = store.redo_by_actor("actor:brian", 1, None).unwrap();
        assert_eq!(redone.len(), 1);
        assert_eq!(store.get(id).unwrap()["x"], 125.0);

        // react toggle + comments + all_comments
        let r1 = store.react(id, "🔥", "actor:brian", 1, true).unwrap();
        assert_eq!(r1["score"], 1);
        let r2 = store.react(id, "🔥", "actor:brian", 1, true).unwrap();
        assert_eq!(r2["score"], 0);
        store.add_comment(id, "Looks solid", "actor:jibran", None).unwrap();
        assert_eq!(store.all_comments().len(), 1);

        // pin_to_window + sync_window_bounds + pin_to_media_moment + list_filtered
        store
            .pin_to_window(
                id,
                "win-1",
                &json!({"x": 100.0, "y": 100.0, "width": 800.0, "height": 600.0}),
                None,
                Some("actor:brian"),
            )
            .unwrap();
        let synced = store
            .sync_window_bounds(
                "win-1",
                &json!({"x": 200.0, "y": 250.0, "width": 800.0, "height": 600.0}),
                0.0,
                0.0,
                "actor:brian",
            )
            .unwrap();
        assert_eq!(synced.len(), 1);
        assert_eq!(store.get(id).unwrap()["x"], 225.0);
        store.pin_to_media_moment(id, "vid-9", 10.0, 20.0, "actor:brian").unwrap();
        assert_eq!(store.list_filtered(Some("/team"), None, Some("vid-9"), Some(15.0), true).len(), 1);
        assert_eq!(store.list_filtered(Some("/team"), None, Some("vid-9"), Some(30.0), true).len(), 1);
        assert_eq!(store.list_filtered(Some("/team"), None, Some("vid-9"), Some(31.0), true).len(), 0);

        // search words / look / sound
        assert_eq!(store.search("Rust parity", "words", Some("/team")).len(), 1);
        assert_eq!(store.search("voice memo", "sound", Some("/team")).len(), 1);
        assert_eq!(store.search("note", "look", Some("/team")).len(), 1);

        // create_slide_from_layer + promote_to_task + character_action
        let slide = store
            .create_slide_from_layer("/team", Some("Deck 1"), "/team", "actor:brian", None, 40.0)
            .unwrap();
        assert_eq!(slide["kind"], "slide-frame");
        let task = store
            .promote_to_task(id, "actor:brian", None, "todo", Some("actor:brian"), Some("high"), Some("2026-12-25"), None)
            .unwrap();
        assert_eq!(task["ok"], true);
        assert_eq!(task["task_item"]["kind"], "calendar-task");
        let task_id = task["task_item"]["id"].as_str().unwrap();
        let char_it = store.put(PutItemRequest {
            kind: "character".into(),
            title: Some("Nova".into()),
            x: 10.0,
            y: 10.0,
            layer_path: "/team".into(),
            made_by: "actor:brian".into(),
            ..Default::default()
        }).unwrap();
        let acted_char = store
            .character_action(
                char_it["id"].as_str().unwrap(),
                "react",
                "actor:brian",
                None,
                None,
                None,
                Some("happy"),
                Some("hi"),
            )
            .unwrap();
        assert_eq!(acted_char["data"]["state"], "react");
        assert_eq!(acted_char["data"]["speech"], "hi");

        // share links, pin_reason, record_seen, list_created_on_date, unlink_items, expire_job
        let link_row = store
            .create_layer_share_link("/team", "actor:brian", "view", None, Some("Team share"))
            .unwrap();
        let tok = link_row["token"].as_str().unwrap();
        assert_eq!(store.resolve_layer_share_link(tok, None).unwrap()["layer_path"], "/team");
        assert!(store.revoke_layer_share_link(tok, "actor:brian").unwrap());
        assert!(store.resolve_layer_share_link(tok, None).is_none());

        store.pin_reason(id, "why it matters", "actor:brian", None, &[]).unwrap();
        assert_eq!(store.list_reasons(id).len(), 1);
        store.record_seen(id, "actor:jibran", "mac", None).unwrap();
        assert_eq!(store.list_seen(id).len(), 1);

        let today = &it["created_at"].as_str().unwrap()[..10];
        assert!(!store.list_created_on_date(Some(today), Some("/team")).is_empty());

        let base_links = store.list_links(Some(id)).len();
        let l = store.link_items(id, task_id, "spawned", "actor:brian").unwrap();
        assert_eq!(store.list_links(Some(id)).len(), base_links + 1);
        store.unlink_items(l["id"].as_str().unwrap(), Some("actor:brian")).unwrap();
        assert_eq!(store.list_links(Some(id)).len(), base_links);

        let expired = store.expire_job("job-42", "actor:system").unwrap();
        assert_eq!(expired, vec![id.to_string()]);
        assert!(store.get(id).is_none());
    }

    #[test]
    fn c_abi_space_board_round_trip() {
        let req = CString::new(r#"{"op":"to_meters","value":120,"unit":"cm"}"#).unwrap();
        unsafe {
            let ptr = space_board_catalogue_json(req.as_ptr());
            let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
            space_board_free_string(ptr);
            let v: Value = serde_json::from_str(&s).unwrap();
            assert!((v["meters"].as_f64().unwrap() - 1.2).abs() < 1e-9);
        }

        let sreq = CString::new(r#"{"op":"board_game_new","game":"tic-tac-toe"}"#).unwrap();
        unsafe {
            let ptr = space_board_store_op_json(sreq.as_ptr());
            let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
            space_board_free_string(ptr);
            let v: Value = serde_json::from_str(&s).unwrap();
            assert_eq!(v["ok"], true);
            assert_eq!(v["state"]["gameType"], "tic-tac-toe");
        }
    }
}
