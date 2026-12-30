//! Pure-Rust live Animated GIF, Transparent Sticker, and Viral Meme engine for `xdive-service`.
//!
//! - Zero Python runtime imports or subprocesses.
//! - Open DATA provider config loaded from `tools/place-stickers-and-gifs-on-a-layer/read-data/media-providers.json`.
//! - Serves bundled local packs (`y2k-chrome-3d`, `unhinged-meme-stickers`) and user drop-in packs (`~/.xdive/stickers/`).
//! - Keeps no copy of anything a search finds: the sources forbid it.

use crate::state::ServiceState;

use serde_json::{json, Value};
use std::collections::HashSet;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

const REL_READ_DATA: &str = "tools/place-stickers-and-gifs-on-a-layer/read-data";
const DEFAULT_UA: &str = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";
const DEFAULT_TTL_SECS: u64 = 300;
/// The one line the picker shows when no GIF source can be asked.
const NO_GIF_SOURCE: &str = "No GIF search is set up, but your own files and our stickers work.";

static IMGFLIP_CACHE: OnceLock<Mutex<Option<(Instant, Vec<Value>)>>> = OnceLock::new();

fn imgflip_cache() -> &'static Mutex<Option<(Instant, Vec<Value>)>> {
    IMGFLIP_CACHE.get_or_init(|| Mutex::new(None))
}

fn home_dir() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

pub fn user_stickers_dir() -> PathBuf {
    home_dir().join(".xdive").join("stickers")
}

/// Resolves `tools/place-stickers-and-gifs-on-a-layer/read-data/` across:
/// 1. App bundle (`Contents/Resources/brain/...` and `Resources/brain/...`)
/// 2. Repo (`tools/place-stickers-and-gifs-on-a-layer/read-data/`)
/// 3. Local tool-registry dev checkout fallback
pub fn resolve_read_data_dir(roots: &[PathBuf]) -> Option<PathBuf> {
    let mut candidates = Vec::new();
    for root in roots {
        candidates.push(root.join("Contents/Resources/brain").join(REL_READ_DATA));
        candidates.push(root.join("Resources/brain").join(REL_READ_DATA));
        candidates.push(root.join(REL_READ_DATA));
    }
    let reg_fallback = home_dir()
        .join("dev/tool-registry")
        .join(REL_READ_DATA);
    candidates.push(reg_fallback);

    for dir in candidates {
        if dir.join("sticker-catalog.json").is_file() {
            return Some(dir);
        }
    }
    None
}

fn load_providers_config(roots: &[PathBuf]) -> Value {
    if let Some(dir) = resolve_read_data_dir(roots) {
        if let Ok(raw) = fs::read_to_string(dir.join("media-providers.json")) {
            if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                return v;
            }
        }
    }
    json!({
        "cache_ttl_secs": DEFAULT_TTL_SECS,
        "user_agent": DEFAULT_UA
    })
}

fn provider_ttl(cfg: &Value) -> Duration {
    Duration::from_secs(
        cfg.get("cache_ttl_secs")
            .and_then(|v| v.as_u64())
            .unwrap_or(DEFAULT_TTL_SECS)
            .clamp(10, 3600),
    )
}

fn provider_ua(cfg: &Value) -> String {
    cfg.get("user_agent")
        .and_then(|v| v.as_str())
        .map(String::from)
        .unwrap_or_else(|| DEFAULT_UA.to_string())
}

fn mime_for_ext(ext: &str) -> Option<&'static str> {
    match ext.to_ascii_lowercase().as_str() {
        "png" => Some("image/png"),
        "gif" => Some("image/gif"),
        "webp" => Some("image/webp"),
        "jpg" | "jpeg" => Some("image/jpeg"),
        "svg" => Some("image/svg+xml"),
        _ => None,
    }
}

fn is_safe_segment(seg: &str) -> bool {
    !seg.is_empty()
        && seg.len() <= 160
        && !seg.contains("..")
        && !seg.contains('/')
        && !seg.contains('\\')
        && !seg.contains('\0')
        && !seg.starts_with('.')
}

fn title_from_slug(slug: &str) -> String {
    slug.split(['-', '_', ' '])
        .filter(|p| !p.is_empty())
        .map(|w| {
            let mut chs = w.chars();
            match chs.next() {
                Some(first) => format!("{}{}", first.to_uppercase(), chs.as_str()),
                None => String::new(),
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// Loads all bundled packs (`y2k-chrome-3d`, `unhinged-meme-stickers`) plus any user drop-ins
/// in `~/.xdive/stickers/` (supporting both flat images and pack subdirectories).
pub fn load_sticker_catalog(state: &ServiceState) -> Value {
    let roots = state.discovery_roots_list();
    let base_url = state.http_url();
    let mut packs: Vec<Value> = Vec::new();
    let mut stickers: Vec<Value> = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();

    if let Some(read_data_dir) = resolve_read_data_dir(&roots) {
        if let Ok(raw) = fs::read_to_string(read_data_dir.join("sticker-catalog.json")) {
            if let Ok(parsed) = serde_json::from_str::<Value>(&raw) {
                if let Some(p_arr) = parsed.get("packs").and_then(|v| v.as_array()) {
                    packs.extend(p_arr.iter().cloned());
                }
                if let Some(s_arr) = parsed.get("stickers").and_then(|v| v.as_array()) {
                    for entry in s_arr {
                        let mut item = entry.clone();
                        if let Some(obj) = item.as_object_mut() {
                            let id = obj
                                .get("id")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string();
                            if !id.is_empty() {
                                seen_ids.insert(id);
                            }
                            let rel_asset = obj
                                .get("asset_url")
                                .and_then(|v| v.as_str())
                                .map(String::from)
                                .or_else(|| {
                                    obj.get("file")
                                        .and_then(|v| v.as_str())
                                        .map(|f| format!("/api/stickers/asset/{f}"))
                                });
                            if let Some(rel) = rel_asset {
                                obj.insert("asset_url".to_string(), Value::String(rel.clone()));
                                obj.insert(
                                    "url".to_string(),
                                    Value::String(format!("{base_url}{rel}")),
                                );
                            }
                        }
                        stickers.push(item);
                    }
                }
            }
        }
    }

    // Scan ~/.xdive/stickers/ for zero-recompile user drop-in packs & loose images
    let user_dir = user_stickers_dir();
    if user_dir.is_dir() {
        let mut custom_loose = Vec::new();
        if let Ok(entries) = fs::read_dir(&user_dir) {
            let mut dirs = Vec::new();
            for ent in entries.flatten() {
                let p = ent.path();
                if p.is_dir() {
                    dirs.push(p);
                } else if p.is_file() {
                    custom_loose.push(p);
                }
            }
            dirs.sort();
            custom_loose.sort();

            if !custom_loose.is_empty() {
                let mut count = 0usize;
                for file_path in custom_loose {
                    if let Some(item) =
                        build_user_sticker_entry("custom", &file_path, &base_url, &mut seen_ids)
                    {
                        stickers.push(item);
                        count += 1;
                    }
                }
                if count > 0 {
                    packs.push(json!({
                        "pack_id": "custom",
                        "name": "My Custom Stickers",
                        "short_label": "Custom",
                        "description": "User drop-in stickers from ~/.xdive/stickers/",
                        "media_kind": "sticker",
                        "count": count,
                    }));
                }
            }

            for sub in dirs {
                let Some(pack_name) = sub.file_name().and_then(|n| n.to_str()) else {
                    continue;
                };
                if !is_safe_segment(pack_name) {
                    continue;
                }
                let mut files: Vec<PathBuf> = fs::read_dir(&sub)
                    .ok()
                    .into_iter()
                    .flatten()
                    .flatten()
                    .map(|e| e.path())
                    .filter(|p| p.is_file())
                    .collect();
                files.sort();
                let mut count = 0usize;
                for f in files {
                    if let Some(item) =
                        build_user_sticker_entry(pack_name, &f, &base_url, &mut seen_ids)
                    {
                        stickers.push(item);
                        count += 1;
                    }
                }
                if count > 0 {
                    packs.push(json!({
                        "pack_id": pack_name,
                        "name": title_from_slug(pack_name),
                        "short_label": title_from_slug(pack_name),
                        "description": format!("User drop-in pack from ~/.xdive/stickers/{pack_name}/"),
                        "media_kind": "sticker",
                        "count": count,
                    }));
                }
            }
        }
    }

    json!({
        "ok": true,
        "schema": "trillion.sticker-catalog.v2",
        "pack_id": "viral-stickers-v2",
        "packs": packs,
        "count": stickers.len(),
        "stickers": stickers,
    })
}

fn build_user_sticker_entry(
    pack_id: &str,
    file_path: &Path,
    base_url: &str,
    seen_ids: &mut HashSet<String>,
) -> Option<Value> {
    let fname = file_path.file_name()?.to_str()?;
    if !is_safe_segment(fname) {
        return None;
    }
    let ext = file_path.extension()?.to_str()?.to_ascii_lowercase();
    let mime = mime_for_ext(&ext)?;
    let stem = file_path.file_stem()?.to_str().unwrap_or("sticker");
    let id = format!("{pack_id}:{stem}");
    if !seen_ids.insert(id.clone()) {
        return None;
    }
    let animated = ext == "gif";
    let asset_url = format!("/api/stickers/asset/{pack_id}/{fname}");
    Some(json!({
        "id": id,
        "slug": stem,
        "pack_id": pack_id,
        "label": title_from_slug(stem),
        "category": pack_id,
        "tags": [pack_id, stem],
        "media_kind": if animated { "gif" } else { "sticker" },
        "animated": animated,
        "file": format!("{pack_id}/{fname}"),
        "asset_url": asset_url,
        "url": format!("{base_url}{asset_url}"),
        "mime": mime,
        "transparent": true,
        "default_size": { "width": 168, "height": 168 },
    }))
}

/// Resolves an on-disk sticker asset path for a catalog entry (`file` field like `y2k-chrome-3d/y2k-soap-bubble.png`).
pub fn resolve_catalog_file_on_disk(roots: &[PathBuf], rel_file: &str) -> Option<PathBuf> {
    let parts: Vec<&str> = rel_file.split('/').filter(|s| !s.is_empty()).collect();
    if parts.len() == 2 && is_safe_segment(parts[0]) && is_safe_segment(parts[1]) {
        if let Some(dir) = resolve_read_data_dir(roots) {
            let p = dir.join("stickers").join(parts[0]).join(parts[1]);
            // Ours were PNGs once, and a sticker placed then still asks for that name.
            let now = p.with_extension("webp");
            if let Some(file) = [p, now].into_iter().find(|file| file.is_file()) {
                return Some(file);
            }
        }
        let user_sub = user_stickers_dir().join(parts[0]).join(parts[1]);
        if user_sub.is_file() {
            return Some(user_sub);
        }
        if parts[0] == "custom" {
            let flat = user_stickers_dir().join(parts[1]);
            if flat.is_file() {
                return Some(flat);
            }
        }
    }
    None
}

/// Serves raw PNG/GIF/WebP bytes for `GET /api/stickers/asset/<pack>/<file>` (and `/v1/stickers/asset/<pack>/<file>`).
pub fn try_serve_sticker_asset(state: &ServiceState, req_path: &str) -> Option<(u16, String, Vec<u8>)> {
    if let Some(rest) = req_path
        .strip_prefix("/api/stickers/asset/")
        .or_else(|| req_path.strip_prefix("/v1/stickers/asset/"))
    {
        let parts: Vec<&str> = rest.split('/').filter(|s| !s.is_empty()).collect();
        if parts.len() != 2 || !is_safe_segment(parts[0]) || !is_safe_segment(parts[1]) {
            return Some((
                400,
                "application/json; charset=utf-8".to_string(),
                b"{\"ok\":false,\"error\":\"invalid sticker asset path\"}".to_vec(),
            ));
        }
        let rel = format!("{}/{}", parts[0], parts[1]);
        let roots = state.discovery_roots_list();
        if let Some(disk_path) = resolve_catalog_file_on_disk(&roots, &rel) {
            let ext = disk_path
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or("png");
            let ctype = mime_for_ext(ext).unwrap_or("application/octet-stream");
            if let Ok(bytes) = fs::read(&disk_path) {
                return Some((200, ctype.to_string(), bytes));
            }
        }
        return Some((
            404,
            "application/json; charset=utf-8".to_string(),
            b"{\"ok\":false,\"error\":\"sticker asset not found\"}".to_vec(),
        ));
    }

    None
}

// MARK: - Outbound Pure-Rust HTTP Fetch (system curl TLS, zero Python)

fn fetch_url_text(url: &str, ua: &str, timeout_secs: u64) -> Result<String, String> {
    let trimmed = url.trim();
    if !(trimmed.starts_with("https://") || trimmed.starts_with("http://")) {
        return Err("unsupported URL scheme".to_string());
    }
    // The address is given on its input: with a key in it, it must not stand in the list of running programs.
    let mut curl = Command::new("curl")
        .args(["-fsSL", "--max-time", &timeout_secs.to_string(), "--max-filesize", "4194304", "-A", ua, "-K", "-"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("spawn curl: {e}"))?;
    let address = format!("url = \"{}\"\n", trimmed.replace('\\', "%5C").replace('"', "%22"));
    curl.stdin.take().ok_or("curl takes no input")?.write_all(address.as_bytes()).map_err(|e| format!("give curl the address: {e}"))?;
    let out = curl.wait_with_output().map_err(|e| format!("wait for curl: {e}"))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        return Err(format!("http fetch failed: {}", err.trim()));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

fn url_encode_query(q: &str) -> String {
    let mut out = String::new();
    for b in q.trim().bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char)
            }
            b' ' => out.push_str("%20"),
            _ => out.push_str(&format!("%{:02X}", b)),
        }
    }
    out
}

/// The words of a search the way a page's address has them: `let-him-cook`.
fn slug(q: &str) -> String {
    let words: Vec<_> = q.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).map(str::to_lowercase).collect();
    url_encode_query(&words.join("-"))
}

/// The GIFs that a source's own search page links to. For everybody without a key, until xDive comes with one of its own.
fn gifs_on_a_page(provider: &Value, page: &str, limit: usize) -> Vec<Value> {
    let id = provider["id"].as_str().unwrap_or("page");
    let link = provider["link"].as_str().unwrap_or("https://");
    let mut seen = HashSet::new();
    page.split(|c: char| c.is_whitespace() || "\"'<>\\),;".contains(c))
        .filter(|url| url.starts_with("https://") && url.contains(link) && url.to_ascii_lowercase().ends_with(".gif"))
        .filter_map(|url| {
            let mut parts = url.rsplit('/');
            let (file, gif) = (parts.next()?, parts.next()?);
            // One GIF is linked in several sizes. Their names differ in the last letters only.
            let new = gif.len() >= 8 && seen.insert(gif.chars().take(10).collect::<String>());
            let title = title_from_slug(&file[..file.len() - 4]);
            new.then(|| json!({
                "id": format!("{id}:{gif}"), "title": title, "kind": "gif", "preview_url": url, "url": url,
                "width": 320, "height": 240, "provider": id, "animated": true,
            }))
        })
        .take(limit)
        .collect()
}

/// Fills `{key}`, `{q}` (URL-encoded), `{slug}` and `{limit}` in a provider URL from `media-providers.json`.
pub fn render_provider_url_template(
    template: &str,
    key: Option<&str>,
    query: Option<&str>,
    limit: usize,
) -> String {
    template
        .replace("{key}", key.unwrap_or(""))
        .replace("{q}", &query.map(url_encode_query).unwrap_or_default())
        .replace("{slug}", &query.map(slug).unwrap_or_default())
        .replace("{limit}", &limit.to_string())
}

/// Resolves the concrete request URL for a `gif_providers` entry strictly from `media-providers.json` DATA.
pub fn resolve_gif_provider_url(
    provider: &Value,
    query: Option<&str>,
    limit: usize,
    api_key: Option<&str>,
) -> Option<String> {
    if !provider.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true) {
        return None;
    }
    let needs_key = provider
        .get("env_key")
        .and_then(|v| v.as_str())
        .map(|s| !s.trim().is_empty())
        .unwrap_or(false);
    let clean_key = api_key.map(str::trim).filter(|s| !s.is_empty());
    if needs_key && clean_key.is_none() {
        return None;
    }
    let query = query.map(str::trim).filter(|q| !q.is_empty() && (provider["kind"] != "page" || !slug(q).is_empty()));
    let template = provider.get(if query.is_some() { "search_url" } else { "trending_url" })?.as_str()?;
    let rendered = render_provider_url_template(template, clean_key, query, limit);
    (!rendered.trim().is_empty()).then_some(rendered)
}

/// Resolves the concrete request URL for a `meme_providers` entry strictly from `media-providers.json` DATA.
pub fn resolve_meme_provider_url(
    provider: &Value,
    query: Option<&str>,
    limit: usize,
) -> Option<String> {
    if !provider.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true) {
        return None;
    }
    let trimmed_query = query.map(str::trim).filter(|s| !s.is_empty());
    let template = if trimmed_query.is_some() {
        provider
            .get("search_url")
            .or_else(|| provider.get("trending_url"))
            .and_then(|v| v.as_str())
    } else {
        provider.get("trending_url").and_then(|v| v.as_str())
    }?;
    let rendered = render_provider_url_template(template, None, trimmed_query, limit);
    if rendered.trim().is_empty() {
        None
    } else {
        Some(rendered)
    }
}

fn parse_api_json_gifs(provider_id: &str, v: &Value, limit: usize) -> Vec<Value> {
    match provider_id {
        "klipy" => {
            let rows = v.pointer("/data/data").or_else(|| v.get("data")).and_then(Value::as_array);
            rows.into_iter().flatten().take(limit).filter_map(|row| {
                // A WebP moves the same as a GIF and is a tenth as big.
                let file = |sizes: [&str; 4]| {
                    sizes.into_iter().flat_map(|size| ["webp", "gif"].map(|format| &row["file"][size][format])).find(|file| file["url"].is_string())
                };
                let full = file(["hd", "md", "sm", "xs"])?;
                let small = file(["sm", "xs", "md", "hd"]).unwrap_or(full);
                let id = row["slug"].as_str().map_or_else(|| row["id"].to_string(), String::from);
                Some(json!({
                    "id": format!("klipy:{id}"), "title": row["title"].as_str().unwrap_or("Animated GIF"), "kind": "gif",
                    "preview_url": small["url"], "url": full["url"], "width": full["width"].as_u64().unwrap_or(320),
                    "height": full["height"].as_u64().unwrap_or(240), "provider": provider_id, "animated": true,
                }))
            }).collect()
        }
        "giphy" => {
            let Some(arr) = v.get("data").and_then(|d| d.as_array()) else {
                return Vec::new();
            };
            arr.iter()
                .take(limit)
                .filter_map(|row| {
                    let orig = row.pointer("/images/original/url").and_then(|u| u.as_str())?;
                    let prev = row
                        .pointer("/images/fixed_width/url")
                        .and_then(|u| u.as_str())
                        .unwrap_or(orig);
                    let w = row
                        .pointer("/images/original/width")
                        .and_then(|x| x.as_str())
                        .and_then(|s| s.parse::<u32>().ok())
                        .unwrap_or(320);
                    let h = row
                        .pointer("/images/original/height")
                        .and_then(|x| x.as_str())
                        .and_then(|s| s.parse::<u32>().ok())
                        .unwrap_or(240);
                    Some(json!({
                        "id": format!("giphy:{}", row.get("id").and_then(|x| x.as_str()).unwrap_or("gif")),
                        "title": row.get("title").and_then(|x| x.as_str()).filter(|s| !s.is_empty()).unwrap_or("Animated GIF"),
                        "kind": "gif",
                        "preview_url": prev,
                        "url": orig,
                        "width": w,
                        "height": h,
                        "provider": provider_id,
                        "animated": true,
                    }))
                })
                .collect()
        }
        _ => {
            // Generic open-DATA JSON fallback for custom `api_json` providers declared in `media-providers.json`
            let arr = v
                .get("items")
                .or_else(|| v.get("data"))
                .or_else(|| v.get("results"))
                .and_then(|d| d.as_array());
            let Some(arr) = arr else { return Vec::new() };
            arr.iter()
                .take(limit)
                .filter_map(|row| {
                    let url = row.get("url").and_then(|u| u.as_str())?;
                    let preview = row
                        .get("preview_url")
                        .and_then(|u| u.as_str())
                        .unwrap_or(url);
                    Some(json!({
                        "id": format!("{provider_id}:{}", row.get("id").and_then(|x| x.as_str()).unwrap_or("gif")),
                        "title": row.get("title").and_then(|x| x.as_str()).filter(|s| !s.is_empty()).unwrap_or("Animated GIF"),
                        "kind": "gif",
                        "preview_url": preview,
                        "url": url,
                        "width": row.get("width").and_then(|x| x.as_u64()).unwrap_or(320),
                        "height": row.get("height").and_then(|x| x.as_u64()).unwrap_or(240),
                        "provider": provider_id,
                        "animated": row.get("animated").and_then(|x| x.as_bool()).unwrap_or(true),
                    }))
                })
                .collect()
        }
    }
}

/// A source's key: the person's own, else the one this copy of xDive came with. A release puts that one into the app
/// (`keys/<name>`), and it is never in the code.
fn key_for(provider: &Value, roots: &[PathBuf]) -> Option<String> {
    let name = provider["env_key"].as_str().filter(|name| is_safe_segment(name))?;
    let ours = || roots.iter().find_map(|root| fs::read_to_string(root.join("keys").join(name)).ok());
    std::env::var(name).ok().or_else(ours).map(|key| key.trim().to_string()).filter(|key| !key.is_empty())
}

/// Asks the sources in `gif_providers`, in order, and gives the first one's answer: who it is, and what it found in its own
/// order. Sources are never mixed. `None`: not one of them can be asked.
fn fetch_live_gifs(cfg: &Value, roots: &[PathBuf], query: Option<&str>, limit: usize, ua: &str) -> Option<(Value, Vec<Value>)> {
    let mut asked = None;
    for provider in cfg.get("gif_providers").and_then(|v| v.as_array()).into_iter().flatten() {
        let provider_id = provider.get("id").and_then(|v| v.as_str()).unwrap_or("custom");
        let Some(url) = resolve_gif_provider_url(provider, query, limit, key_for(provider, roots).as_deref()) else {
            continue;
        };
        let source = json!({ "id": provider_id, "search_words": provider["search_words"], "credit": provider["credit"] });
        asked.get_or_insert_with(|| source.clone());
        let Ok(body) = fetch_url_text(&url, ua, 8) else {
            continue;
        };
        let items = if provider["kind"] == "page" {
            gifs_on_a_page(provider, &body, limit)
        } else {
            serde_json::from_str::<Value>(&body).map(|v| parse_api_json_gifs(provider_id, &v, limit)).unwrap_or_default()
        };
        if !items.is_empty() {
            return Some((source, items));
        }
    }
    asked.map(|source| (source, Vec::new()))
}

/// Fetches viral memes by iterating `meme_providers` strictly from `media-providers.json` DATA.
fn fetch_meme_providers(cfg: &Value, ua: &str, ttl: Duration) -> Vec<Value> {
    if let Ok(guard) = imgflip_cache().lock() {
        if let Some((ts, ref cached)) = *guard {
            if ts.elapsed() < ttl {
                return cached.clone();
            }
        }
    }
    let Some(providers) = cfg.get("meme_providers").and_then(|v| v.as_array()) else {
        return Vec::new();
    };
    let mut parsed_items = Vec::new();
    for provider in providers {
        let provider_id = provider
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("meme_provider");
        let Some(url) = resolve_meme_provider_url(provider, None, 100) else {
            continue;
        };
        let Ok(text) = fetch_url_text(&url, ua, 10) else {
            continue;
        };
        let Ok(v) = serde_json::from_str::<Value>(&text) else {
            continue;
        };
        let list = v
            .pointer("/data/memes")
            .or_else(|| v.get("memes"))
            .or_else(|| v.get("items"))
            .and_then(|m| m.as_array());
        if let Some(arr) = list {
            for row in arr {
                let Some(item_url) = row.get("url").and_then(|u| u.as_str()) else {
                    continue;
                };
                let id = row.get("id").and_then(|x| x.as_str()).unwrap_or("meme");
                let name = row
                    .get("name")
                    .or_else(|| row.get("title"))
                    .and_then(|x| x.as_str())
                    .unwrap_or("Meme");
                let w = row.get("width").and_then(|x| x.as_u64()).unwrap_or(600);
                let h = row.get("height").and_then(|x| x.as_u64()).unwrap_or(600);
                parsed_items.push(json!({
                    "id": format!("{provider_id}:{id}"),
                    "title": name,
                    "kind": "meme",
                    "preview_url": item_url,
                    "url": item_url,
                    "width": w,
                    "height": h,
                    "provider": provider_id,
                    "animated": false,
                }));
            }
        }
        if !parsed_items.is_empty() {
            break;
        }
    }
    if !parsed_items.is_empty() {
        if let Ok(mut guard) = imgflip_cache().lock() {
            *guard = Some((Instant::now(), parsed_items.clone()));
        }
    }
    parsed_items
}

fn filter_local_stickers(
    state: &ServiceState,
    query: Option<&str>,
    pack_filter: Option<&str>,
    limit: usize,
) -> Vec<Value> {
    let cat = load_sticker_catalog(state);
    let base_url = state.http_url();
    let q_lower = query.unwrap_or("").trim().to_ascii_lowercase();
    let tokens: Vec<&str> = q_lower.split_whitespace().collect();

    let mut out = Vec::new();
    if let Some(list) = cat.get("stickers").and_then(|v| v.as_array()) {
        for row in list {
            let pid = row.get("pack_id").and_then(|v| v.as_str()).unwrap_or("");
            if let Some(pf) = pack_filter {
                if pid != pf {
                    continue;
                }
            }
            if !tokens.is_empty() {
                let label = row
                    .get("label")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_ascii_lowercase();
                let slug = row
                    .get("slug")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_ascii_lowercase();
                let tags_joined = row
                    .get("tags")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|t| t.as_str())
                            .collect::<Vec<_>>()
                            .join(" ")
                            .to_ascii_lowercase()
                    })
                    .unwrap_or_default();
                let hay = format!("{label} {slug} {pid} {tags_joined}");
                if !tokens.iter().all(|tok| hay.contains(tok)) {
                    continue;
                }
            }
            let asset_rel = row
                .get("asset_url")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let full_url = if asset_rel.starts_with('/') {
                format!("{base_url}{asset_rel}")
            } else {
                asset_rel.to_string()
            };
            out.push(json!({
                "id": row.get("id").and_then(|v| v.as_str()).unwrap_or(""),
                "title": row.get("label").and_then(|v| v.as_str()).unwrap_or("Sticker"),
                "kind": row.get("media_kind").and_then(|v| v.as_str()).unwrap_or("sticker"),
                "pack_id": pid,
                "preview_url": full_url,
                "url": full_url,
                "width": row.get("width").and_then(|v| v.as_u64()).unwrap_or(512),
                "height": row.get("height").and_then(|v| v.as_u64()).unwrap_or(512),
                "provider": pid,
                "animated": row.get("animated").and_then(|v| v.as_bool()).unwrap_or(false),
            }));
            if out.len() >= limit {
                break;
            }
        }
    }
    out
}

pub fn search_media(state: &ServiceState, query: &str, kind_raw: &str, limit_raw: usize) -> Value {
    let q = query.trim();
    if q.is_empty() {
        return trending_media(state, kind_raw, limit_raw);
    }
    let kind = match kind_raw.trim().to_ascii_lowercase().as_str() {
        "gif" | "gifs" => "gif",
        "meme" | "memes" => "meme",
        "sticker" | "stickers" => "sticker",
        _ => "gif",
    };
    let limit = limit_raw.clamp(1, 48);
    let roots = state.discovery_roots_list();
    let cfg = load_providers_config(&roots);
    let ttl = provider_ttl(&cfg);
    let ua = provider_ua(&cfg);
    let (mut message, mut source) = (None, Value::Null);

    let items: Vec<Value> = match kind {
        "gif" => match fetch_live_gifs(&cfg, &roots, Some(q), limit, &ua) {
            Some((from, found)) => {
                source = from;
                found
            }
            None => {
                message = Some(NO_GIF_SOURCE);
                Vec::new()
            }
        },
        "meme" => {
            let mut merged = filter_local_stickers(state, Some(q), Some("unhinged-meme-stickers"), limit);
            let q_lower = q.to_ascii_lowercase();
            let tokens: Vec<&str> = q_lower.split_whitespace().collect();
            let imgflip = fetch_meme_providers(&cfg, &ua, ttl);
            for m in imgflip {
                if merged.len() >= limit {
                    break;
                }
                let title = m
                    .get("title")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_ascii_lowercase();
                if tokens.iter().all(|tok| title.contains(tok)) {
                    merged.push(m);
                }
            }
            merged
        }
        _ => filter_local_stickers(state, Some(q), None, limit),
    };

    json!({
        "ok": true,
        "query": q,
        "kind": kind,
        "count": items.len(),
        "items": items,
        "message": message,
        "source": source,
    })
}

pub fn trending_media(state: &ServiceState, kind_raw: &str, limit_raw: usize) -> Value {
    let kind = match kind_raw.trim().to_ascii_lowercase().as_str() {
        "gif" | "gifs" => "gif",
        "meme" | "memes" => "meme",
        "sticker" | "stickers" => "sticker",
        _ => "gif",
    };
    let limit = limit_raw.clamp(1, 48);
    let roots = state.discovery_roots_list();
    let cfg = load_providers_config(&roots);
    let ttl = provider_ttl(&cfg);
    let ua = provider_ua(&cfg);
    let (mut message, mut source) = (None, Value::Null);

    let items: Vec<Value> = match kind {
        "gif" => match fetch_live_gifs(&cfg, &roots, None, limit, &ua) {
            Some((from, found)) => {
                source = from;
                found
            }
            None => {
                message = Some(NO_GIF_SOURCE);
                Vec::new()
            }
        },
        "meme" => {
            let mut merged = Vec::new();
            let imgflip = fetch_meme_providers(&cfg, &ua, ttl);
            // Interleave viral Imgflip templates with our Unhinged Meme cutouts for rich variety
            let local = filter_local_stickers(state, None, Some("unhinged-meme-stickers"), limit);
            let take_imgflip = (limit * 2 / 3).min(imgflip.len());
            merged.extend(imgflip.into_iter().take(take_imgflip));
            for l in local {
                if merged.len() >= limit {
                    break;
                }
                merged.push(l);
            }
            merged
        }
        _ => filter_local_stickers(state, None, None, limit),
    };

    json!({
        "ok": true,
        "trending": true,
        "kind": kind,
        "count": items.len(),
        "items": items,
        "message": message,
        "source": source,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;

    #[test]
    fn somebody_without_a_key_finds_gifs_too() {
        let written = sticker_cache_written();
        let state = ServiceState::new(ServiceConfig::default());
        let cfg = load_providers_config(&state.discovery_roots_list());
        let sources = cfg["gif_providers"].as_array().expect("gif_providers");
        let open: Vec<_> = sources.iter().filter(|p| p["env_key"].is_null()).collect();
        let asks = |p: &Value, q| resolve_gif_provider_url(p, q, 8, None).expect("asked without a key");
        assert_eq!(asks(open[0], Some("Let him cook!")), "https://tenor.com/search/let-him-cook-gifs");
        assert_eq!(asks(open[0], Some("猫")), "https://tenor.com/search/%E7%8C%AB-gifs");
        assert_eq!(asks(open[0], Some("😂")), "https://tenor.com/", "no word to look for: what is liked now");
        let found = gifs_on_a_page(open[0], r#"<img src="https://tenor.com/logo.gif">
            <img src="https://media.tenor.com/0eLcXZRPxCAAAAAM/happy-dance-cats.gif" alt="Happy Dance"><img src='https://media.tenor.com/0eLcXZRPxCAAAAAC/happy-dance-cats.gif'>
            {"url":"https://media.tenor.com/yWHv9EE2mpcAAAAM/dance-party.gif","still":"https://media.tenor.com/yWHv9EE2mpcAAAAe/dance-party.png"}"#, 10);
        assert_eq!(found.iter().map(|g| g["title"].as_str().unwrap()).collect::<Vec<_>>(), ["Happy Dance Cats", "Dance Party"]);
        assert_eq!(found[1]["url"], json!("https://media.tenor.com/yWHv9EE2mpcAAAAM/dance-party.gif"));
        let found = gifs_on_a_page(open[1], r#"["https://media2.giphy.com/media/v1.Y2lkPTc5/3o7TKSjRrfIPjeiVyM/giphy.gif"]"#, 10);
        assert_eq!((&found[0]["id"], &found[0]["provider"]), (&json!("giphy_public:3o7TKSjRrfIPjeiVyM"), &json!("giphy_public")));
        // Not one source can be asked: the picker is told, and shows it in one line.
        assert!(fetch_live_gifs(&json!({"gif_providers": [{"env_key": "A_KEY_NOBODY_HAS", "search_url": "https://example.invalid"}]}), &[], Some("cat"), 8, "").is_none());
        // Our own stickers are found all the same.
        assert!(search_media(&state, "bubble", "sticker", 8)["count"].as_u64() >= Some(1));
        assert_eq!(sticker_cache_written(), written, "a search wrote to the disk");
    }

    /// KLIPY's answer as its own pages show it (docs.klipy.com/gifs-api/gifs-search-api, read December 24, 2026).
    const KLIPY_ANSWER: &str = r#"{"result":true,"data":{"data":[
        {"id":8041071659142944,"slug":"hello-hi-662","title":"Hello","type":"gif","file":{
            "hd":{"gif":{"url":"https://static.klipy.com/ii/935d/14/af/um0L4dFH.gif","width":498,"height":498,"size":4001918},"webp":{"url":"https://static.klipy.com/ii/935d/14/af/eUbp2uNc.webp","width":498,"height":498,"size":285228}},
            "sm":{"gif":{"url":"https://static.klipy.com/ii/935d/14/af/y6iepZM7.gif","width":220,"height":220,"size":701222},"webp":{"url":"https://static.klipy.com/ii/935d/14/af/SE72470w.webp?c=1","width":220,"height":220,"size":96418}}}},
        {"id":8041071659142945,"slug":"cat-hello-7","title":"Cat hello","type":"gif","file":{"md":{"gif":{"url":"https://static.klipy.com/ii/77/cat.gif","width":320,"height":180,"size":100}}}}
        ],"current_page":1,"per_page":24,"has_next":true}}"#;

    /// The whole way, against a server that gives the recorded answer: the key this xDive came with, the address, the order.
    #[test]
    fn klipy_is_asked_with_our_key_and_its_answer_is_shown_as_it_came() {
        let written = sticker_cache_written();
        use std::io::Read;
        let door = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let at = door.local_addr().unwrap();
        let heard = std::thread::spawn(move || {
            let (mut line, _) = door.accept().unwrap();
            let mut asked = [0u8; 2048];
            let long = line.read(&mut asked).unwrap();
            write!(line, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{KLIPY_ANSWER}", KLIPY_ANSWER.len()).unwrap();
            String::from_utf8_lossy(&asked[..long]).lines().next().unwrap_or("").to_string()
        });
        let root = std::env::temp_dir().join(format!("xdive-klipy-{}", std::process::id()));
        fs::create_dir_all(root.join("keys")).unwrap();
        fs::write(root.join("keys/A_TEST_KEY"), "our-key\n").unwrap();
        let state = ServiceState::new(ServiceConfig::default());
        let mut klipy = load_providers_config(&state.discovery_roots_list())["gif_providers"][0].clone();
        assert_eq!(klipy["id"], "klipy", "it is asked first");
        klipy["env_key"] = json!("A_TEST_KEY");
        klipy["search_url"] = json!(klipy["search_url"].as_str().unwrap().replace("https://api.klipy.com", &format!("http://{at}")));

        let (source, found) = fetch_live_gifs(&json!({ "gif_providers": [klipy] }), &[root.clone()], Some("happy cat"), 24, "").unwrap();
        assert_eq!(heard.join().unwrap(), "GET /api/v1/our-key/gifs/search?q=happy%20cat&per_page=24&content_filter=medium HTTP/1.1");
        assert_eq!((&source["search_words"], &source["credit"]), (&json!("Search KLIPY"), &json!("Powered by KLIPY")));
        assert_eq!(found.iter().map(|gif| gif["id"].as_str().unwrap()).collect::<Vec<_>>(), ["klipy:hello-hi-662", "klipy:cat-hello-7"]);
        // The small moving kind where there is one, each link just as it came.
        assert_eq!(found[0]["url"], "https://static.klipy.com/ii/935d/14/af/eUbp2uNc.webp");
        assert_eq!(found[0]["preview_url"], "https://static.klipy.com/ii/935d/14/af/SE72470w.webp?c=1");
        assert_eq!((&found[1]["url"], &found[1]["width"], &found[1]["height"]), (&json!("https://static.klipy.com/ii/77/cat.gif"), &json!(320), &json!(180)));
        assert_eq!(sticker_cache_written(), written, "a copy was kept");
        let _ = fs::remove_dir_all(root);
    }

    /// When something was last put there. An older xDive may have left its folder on this computer.
    fn sticker_cache_written() -> Option<std::time::SystemTime> {
        fs::metadata(home_dir().join(".xdive").join("sticker-cache")).and_then(|folder| folder.modified()).ok()
    }

    #[test]
    fn catalog_loads_48_viral_stickers_across_two_packs_and_serves_asset() {
        let state = ServiceState::new(ServiceConfig::default());
        let cat = load_sticker_catalog(&state);
        assert_eq!(cat["ok"], Value::Bool(true));
        let stickers = cat["stickers"].as_array().expect("stickers array");
        assert!(stickers.len() >= 48, "expected >=48 viral stickers, got {}", stickers.len());
        assert!(stickers.iter().any(|s| s["id"] == "y2k-chrome-3d:y2k-soap-bubble"));
        assert!(stickers.iter().any(|s| s["id"] == "unhinged-meme-stickers:meme-let-him-cook"));
        assert!(!stickers.iter().any(|s| s["id"] == "sticker:ship-it"));
        // Each of ours says where it came from. Only one that says so can ever be passed on, and five wait to be redrawn.
        assert!(stickers.iter().all(|s| s["licence"]["made_on"].is_string()));
        assert_eq!(stickers.iter().filter(|s| s["licence"]["may_pass_on"] == true).count(), 43);

        // The second is how a sticker that was placed before asks for it.
        for name in ["y2k-soap-bubble.webp", "y2k-soap-bubble.png"] {
            let (status, ctype, bytes) =
                try_serve_sticker_asset(&state, &format!("/api/stickers/asset/y2k-chrome-3d/{name}")).expect("asset response");
            assert_eq!((status, ctype.as_str()), (200, "image/webp"), "{name}");
            assert!(bytes.starts_with(b"RIFF") && &bytes[8..12] == b"WEBP", "{name}");
        }

        // Path traversal rejected
        let (bad_status, _, _) =
            try_serve_sticker_asset(&state, "/api/stickers/asset/../sticker-catalog.json")
                .expect("bad path response");
        assert_eq!(bad_status, 400);
    }

    #[test]
    fn gif_and_meme_provider_urls_are_driven_strictly_from_media_providers_json_data() {
        let state = ServiceState::new(ServiceConfig::default());
        let roots = state.discovery_roots_list();
        let cfg = load_providers_config(&roots);

        let gif_providers = cfg["gif_providers"].as_array().expect("gif_providers array from media-providers.json");
        assert_eq!(gif_providers.iter().filter(|p| p["env_key"].is_string()).count(), 2, "the sources that are asked with a key: {gif_providers:?}");

        let klipy = gif_providers.iter().find(|p| p["id"] == "klipy").expect("klipy provider");
        assert_eq!(
            resolve_gif_provider_url(klipy, Some("happy cat"), 12, Some("SECRET123")).as_deref(),
            Some("https://api.klipy.com/api/v1/SECRET123/gifs/search?q=happy%20cat&per_page=12&content_filter=medium")
        );
        assert_eq!(
            resolve_gif_provider_url(klipy, None, 12, Some("SECRET123")).as_deref(),
            Some("https://api.klipy.com/api/v1/SECRET123/gifs/trending?per_page=12&content_filter=medium")
        );
        assert_eq!(resolve_gif_provider_url(klipy, Some("cat"), 12, None), None);

        // Disabled provider is skipped
        let disabled = json!({
            "id": "disabled_provider",
            "kind": "api_json",
            "search_url": "https://example.invalid/{q}",
            "enabled": false
        });
        assert_eq!(resolve_gif_provider_url(&disabled, Some("cat"), 8, None), None);

        // Custom DATA-only provider resolves without any Rust code change
        let custom = json!({
            "id": "custom_gif_cdn",
            "kind": "api_json",
            "env_key": "CUSTOM_GIF_KEY",
            "search_url": "https://gifs.example.test/v3/find?token={key}&term={q}&n={limit}",
            "trending_url": "https://gifs.example.test/v3/hot?token={key}&n={limit}",
            "enabled": true
        });
        assert_eq!(
            resolve_gif_provider_url(&custom, Some("pixel frog"), 5, Some("tok_99")).as_deref(),
            Some("https://gifs.example.test/v3/find?token=tok_99&term=pixel%20frog&n=5")
        );

        let meme_providers = cfg["meme_providers"].as_array().expect("meme_providers array from media-providers.json");
        assert!(!meme_providers.is_empty());
        let imgflip = meme_providers.iter().find(|p| p["id"] == "imgflip_public").expect("imgflip_public provider");
        assert_eq!(
            resolve_meme_provider_url(imgflip, None, 24).as_deref(),
            Some("https://api.imgflip.com/get_memes")
        );

        // Disabled meme provider is skipped
        let disabled_meme = json!({
            "id": "off_meme",
            "kind": "imgflip_json",
            "trending_url": "https://memes.example.invalid/list",
            "enabled": false
        });
        assert_eq!(resolve_meme_provider_url(&disabled_meme, None, 24), None);
    }
}
