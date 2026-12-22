//! Pure-Rust live Animated GIF, Transparent Sticker, and Viral Meme engine for `xdive-daemon`.
//!
//! - Zero Python runtime imports or subprocesses.
//! - Open DATA provider config loaded from `tools/place-stickers-and-gifs-on-a-layer/read-data/media-providers.json`.
//! - Serves bundled local packs (`y2k-chrome-3d`, `unhinged-meme-stickers`), user drop-in packs (`~/.xdive/stickers/`),
//!   and BLAKE3-cached placed remote GIFs/memes (`~/.xdive/sticker-cache/<blake3>.<ext>`).

use crate::state::{DaemonError, DaemonState};

// Pure-Rust BLAKE3-256 (moved from deleted routines.rs; sole remaining caller).
const BLAKE3_IV: [u32; 8] = [
    0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C, 0x1F83D9AB,
    0x5BE0CD19,
];
const BLAKE3_MSG_PERM: [usize; 16] = [2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8];
const BLAKE3_CHUNK_LEN: usize = 1024;
const BLAKE3_BLOCK_LEN: usize = 64;
const BLAKE3_FLAG_CHUNK_START: u32 = 1 << 0;
const BLAKE3_FLAG_CHUNK_END: u32 = 1 << 1;
const BLAKE3_FLAG_PARENT: u32 = 1 << 2;
const BLAKE3_FLAG_ROOT: u32 = 1 << 3;

#[inline]
fn blake3_g(state: &mut [u32; 16], a: usize, b: usize, c: usize, d: usize, mx: u32, my: u32) {
    state[a] = state[a].wrapping_add(state[b]).wrapping_add(mx);
    state[d] = (state[d] ^ state[a]).rotate_right(16);
    state[c] = state[c].wrapping_add(state[d]);
    state[b] = (state[b] ^ state[c]).rotate_right(12);
    state[a] = state[a].wrapping_add(state[b]).wrapping_add(my);
    state[d] = (state[d] ^ state[a]).rotate_right(8);
    state[c] = state[c].wrapping_add(state[d]);
    state[b] = (state[b] ^ state[c]).rotate_right(7);
}

#[inline]
fn blake3_round(state: &mut [u32; 16], m: &[u32; 16]) {
    blake3_g(state, 0, 4, 8, 12, m[0], m[1]);
    blake3_g(state, 1, 5, 9, 13, m[2], m[3]);
    blake3_g(state, 2, 6, 10, 14, m[4], m[5]);
    blake3_g(state, 3, 7, 11, 15, m[6], m[7]);
    blake3_g(state, 0, 5, 10, 15, m[8], m[9]);
    blake3_g(state, 1, 6, 11, 12, m[10], m[11]);
    blake3_g(state, 2, 7, 8, 13, m[12], m[13]);
    blake3_g(state, 3, 4, 9, 14, m[14], m[15]);
}

#[inline]
fn blake3_permute(m: &mut [u32; 16]) {
    let mut permuted = [0u32; 16];
    for i in 0..16 {
        permuted[i] = m[BLAKE3_MSG_PERM[i]];
    }
    *m = permuted;
}

fn blake3_compress(
    chaining_value: &[u32; 8],
    block_words: &[u32; 16],
    counter: u64,
    block_len: u32,
    flags: u32,
) -> [u32; 16] {
    let mut state = [
        chaining_value[0], chaining_value[1], chaining_value[2], chaining_value[3],
        chaining_value[4], chaining_value[5], chaining_value[6], chaining_value[7],
        BLAKE3_IV[0], BLAKE3_IV[1], BLAKE3_IV[2], BLAKE3_IV[3],
        counter as u32, (counter >> 32) as u32, block_len, flags,
    ];
    let mut block = *block_words;
    for r in 0..7 {
        blake3_round(&mut state, &block);
        if r < 6 {
            blake3_permute(&mut block);
        }
    }
    for i in 0..8 {
        state[i] ^= state[i + 8];
        state[i + 8] ^= chaining_value[i];
    }
    state
}

fn blake3_words_from_le_bytes(bytes: &[u8; 64]) -> [u32; 16] {
    let mut out = [0u32; 16];
    for i in 0..16 {
        let base = i * 4;
        out[i] = u32::from_le_bytes([bytes[base], bytes[base + 1], bytes[base + 2], bytes[base + 3]]);
    }
    out
}

#[derive(Clone, Copy)]
struct Blake3Output {
    input_cv: [u32; 8],
    block_words: [u32; 16],
    counter: u64,
    block_len: u32,
    flags: u32,
}

impl Blake3Output {
    fn chaining_value(&self) -> [u32; 8] {
        let out = blake3_compress(&self.input_cv, &self.block_words, self.counter, self.block_len, self.flags);
        let mut cv = [0u32; 8];
        cv.copy_from_slice(&out[..8]);
        cv
    }
    fn root_bytes(&self) -> [u8; 32] {
        let out = blake3_compress(&self.input_cv, &self.block_words, 0, self.block_len, self.flags | BLAKE3_FLAG_ROOT);
        let mut bytes = [0u8; 32];
        for (i, w) in out[..8].iter().enumerate() {
            bytes[i * 4..i * 4 + 4].copy_from_slice(&w.to_le_bytes());
        }
        bytes
    }
}

struct Blake3ChunkState {
    chaining_value: [u32; 8],
    chunk_counter: u64,
    block: [u8; BLAKE3_BLOCK_LEN],
    block_len: u8,
    blocks_compressed: u8,
}

impl Blake3ChunkState {
    fn new(chunk_counter: u64) -> Self {
        Self { chaining_value: BLAKE3_IV, chunk_counter, block: [0u8; BLAKE3_BLOCK_LEN], block_len: 0, blocks_compressed: 0 }
    }
    fn len(&self) -> usize {
        BLAKE3_BLOCK_LEN * (self.blocks_compressed as usize) + (self.block_len as usize)
    }
    fn start_flag(&self) -> u32 {
        if self.blocks_compressed == 0 { BLAKE3_FLAG_CHUNK_START } else { 0 }
    }
    fn update(&mut self, mut input: &[u8]) {
        while !input.is_empty() {
            if self.block_len as usize == BLAKE3_BLOCK_LEN {
                let words = blake3_words_from_le_bytes(&self.block);
                let out = blake3_compress(&self.chaining_value, &words, self.chunk_counter, BLAKE3_BLOCK_LEN as u32, self.start_flag());
                self.chaining_value.copy_from_slice(&out[..8]);
                self.blocks_compressed += 1;
                self.block = [0u8; BLAKE3_BLOCK_LEN];
                self.block_len = 0;
            }
            let want = BLAKE3_BLOCK_LEN - (self.block_len as usize);
            let take = want.min(input.len());
            self.block[self.block_len as usize..self.block_len as usize + take].copy_from_slice(&input[..take]);
            self.block_len += take as u8;
            input = &input[take..];
        }
    }
    fn output(&self) -> Blake3Output {
        Blake3Output {
            input_cv: self.chaining_value,
            block_words: blake3_words_from_le_bytes(&self.block),
            counter: self.chunk_counter,
            block_len: self.block_len as u32,
            flags: self.start_flag() | BLAKE3_FLAG_CHUNK_END,
        }
    }
}

fn blake3_hex(mut input: &[u8]) -> String {
    let mut chunk_state = Blake3ChunkState::new(0);
    let mut cv_stack: Vec<[u32; 8]> = Vec::new();
    while !input.is_empty() {
        if chunk_state.len() == BLAKE3_CHUNK_LEN {
            let mut new_cv = chunk_state.output().chaining_value();
            let mut total_chunks = chunk_state.chunk_counter + 1;
            while total_chunks & 1 == 0 {
                if let Some(left_cv) = cv_stack.pop() {
                    let mut words = [0u32; 16];
                    words[..8].copy_from_slice(&left_cv);
                    words[8..].copy_from_slice(&new_cv);
                    new_cv = Blake3Output {
                        input_cv: BLAKE3_IV, block_words: words, counter: 0,
                        block_len: BLAKE3_BLOCK_LEN as u32, flags: BLAKE3_FLAG_PARENT,
                    }.chaining_value();
                }
                total_chunks >>= 1;
            }
            cv_stack.push(new_cv);
            chunk_state = Blake3ChunkState::new(chunk_state.chunk_counter + 1);
        }
        let want = BLAKE3_CHUNK_LEN - chunk_state.len();
        let take = want.min(input.len());
        chunk_state.update(&input[..take]);
        input = &input[take..];
    }
    let mut output = chunk_state.output();
    while let Some(left_cv) = cv_stack.pop() {
        let mut words = [0u32; 16];
        words[..8].copy_from_slice(&left_cv);
        words[8..].copy_from_slice(&output.chaining_value());
        output = Blake3Output {
            input_cv: BLAKE3_IV, block_words: words, counter: 0,
            block_len: BLAKE3_BLOCK_LEN as u32, flags: BLAKE3_FLAG_PARENT,
        };
    }
    let digest = output.root_bytes();
    let mut hex = String::with_capacity(64);
    for b in digest {
        hex.push_str(&format!("{b:02x}"));
    }
    hex
}
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

const REL_READ_DATA: &str = "tools/place-stickers-and-gifs-on-a-layer/read-data";
const DEFAULT_UA: &str = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";
const DEFAULT_TTL_SECS: u64 = 300;
const DEFAULT_MAX_DOWNLOAD_BYTES: usize = 12 * 1024 * 1024;

#[derive(Clone, Debug)]
pub struct CachedMedia {
    pub local_path: PathBuf,
    pub cache_filename: String,
    pub asset_url: String,
    pub original_url: String,
    pub mime: String,
    pub animated: bool,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub byte_len: usize,
}

static SEARCH_CACHE: OnceLock<Mutex<HashMap<String, (Instant, Value)>>> = OnceLock::new();
static IMGFLIP_CACHE: OnceLock<Mutex<Option<(Instant, Vec<Value>)>>> = OnceLock::new();

fn search_cache() -> &'static Mutex<HashMap<String, (Instant, Value)>> {
    SEARCH_CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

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

pub fn sticker_cache_dir() -> PathBuf {
    home_dir().join(".xdive").join("sticker-cache")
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
        "max_download_bytes": DEFAULT_MAX_DOWNLOAD_BYTES,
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
pub fn load_sticker_catalog(state: &DaemonState) -> Value {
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
            if p.is_file() {
                return Some(p);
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

/// Serves raw PNG/GIF/WebP bytes for:
/// - `GET /api/stickers/asset/<pack>/<file>` (and `/v1/stickers/asset/<pack>/<file>`)
/// - `GET /api/stickers/cache/<file>` (and `/v1/stickers/cache/<file>`)
pub fn try_serve_sticker_asset(state: &DaemonState, req_path: &str) -> Option<(u16, String, Vec<u8>)> {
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

    if let Some(fname) = req_path
        .strip_prefix("/api/stickers/cache/")
        .or_else(|| req_path.strip_prefix("/v1/stickers/cache/"))
    {
        if !is_safe_segment(fname) {
            return Some((
                400,
                "application/json; charset=utf-8".to_string(),
                b"{\"ok\":false,\"error\":\"invalid cache asset name\"}".to_vec(),
            ));
        }
        let disk_path = sticker_cache_dir().join(fname);
        if disk_path.is_file() {
            let ext = disk_path
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or("gif");
            let ctype = mime_for_ext(ext).unwrap_or("application/octet-stream");
            if let Ok(bytes) = fs::read(&disk_path) {
                return Some((200, ctype.to_string(), bytes));
            }
        }
        return Some((
            404,
            "application/json; charset=utf-8".to_string(),
            b"{\"ok\":false,\"error\":\"cached media not found\"}".to_vec(),
        ));
    }

    None
}

// MARK: - Outbound Pure-Rust HTTP Fetch (system curl TLS, zero Python)

fn fetch_url_bytes(url: &str, ua: &str, max_bytes: usize, timeout_secs: u64) -> Result<Vec<u8>, String> {
    let trimmed = url.trim();
    if !(trimmed.starts_with("https://") || trimmed.starts_with("http://")) {
        return Err("unsupported URL scheme".to_string());
    }
    let out = Command::new("curl")
        .args([
            "-fsSL",
            "--max-time",
            &timeout_secs.to_string(),
            "--max-filesize",
            &max_bytes.to_string(),
            "-A",
            ua,
            trimmed,
        ])
        .output()
        .map_err(|e| format!("spawn curl: {e}"))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        return Err(format!("http fetch failed: {}", err.trim()));
    }
    if out.stdout.len() > max_bytes {
        return Err("downloaded media exceeds size limit".to_string());
    }
    Ok(out.stdout)
}

fn fetch_url_text(url: &str, ua: &str, timeout_secs: u64) -> Result<String, String> {
    let bytes = fetch_url_bytes(url, ua, 4 * 1024 * 1024, timeout_secs)?;
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}

fn slugify_query(q: &str) -> String {
    let mut out = String::new();
    let mut prev_dash = false;
    for ch in q.trim().chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
            prev_dash = false;
        } else if !prev_dash && !out.is_empty() {
            out.push('-');
            prev_dash = true;
        }
    }
    out.trim_matches('-').to_string()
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

/// Extracts real `https://media.tenor.com/.../*.gif` URLs from Tenor search/trending HTML.
pub fn parse_tenor_html_gifs(html: &str, kind: &str, limit: usize) -> Vec<Value> {
    let mut results = Vec::new();
    let mut seen_stems: HashSet<String> = HashSet::new();
    let needle = "https://media.tenor.com/";
    let mut pos = 0usize;

    while let Some(idx) = html[pos..].find(needle) {
        let start = pos + idx;
        let rest = &html[start..];
        let end_rel = rest
            .find(|c: char| matches!(c, '"' | '\'' | ' ' | '<' | '>' | '\\' | ')' | '\n' | '\r'))
            .unwrap_or(rest.len());
        let raw_url = &rest[..end_rel];
        pos = start + end_rel.max(needle.len());

        let clean_url = raw_url.trim_end_matches([',', ';']);
        let lower = clean_url.to_ascii_lowercase();
        let wants_gif_only = kind == "gif";
        if wants_gif_only {
            if !lower.ends_with(".gif") {
                continue;
            }
        } else if !(lower.ends_with(".gif") || lower.ends_with(".webp")) {
            continue;
        }
        // Skip tiny icons or avatars if any
        if lower.contains("favicon") || lower.contains("logo") {
            continue;
        }

        // Extract Tenor media id + slug from https://media.tenor.com/<id>/<slug>.gif
        let after = &clean_url[needle.len()..];
        let mut segs = after.split('/');
        let media_id = segs.next().unwrap_or("");
        let filename = segs.next().unwrap_or("");
        if media_id.len() < 8 || filename.is_empty() {
            continue;
        }
        // Normalize dedupe stem (first 10 chars of Tenor ID identify the same GIF across sizes)
        let dedupe_key = media_id[..media_id.len().min(10)].to_string();
        if !seen_stems.insert(dedupe_key) {
            continue;
        }
        let stem = filename
            .rsplit_once('.')
            .map(|(s, _)| s)
            .unwrap_or(filename);
        let title = {
            let t = title_from_slug(stem);
            if t.is_empty() {
                "Animated GIF".to_string()
            } else {
                t
            }
        };
        let is_gif = lower.ends_with(".gif");
        results.push(json!({
            "id": format!("tenor:{media_id}"),
            "title": title,
            "kind": kind,
            "preview_url": clean_url,
            "url": clean_url,
            "width": 320,
            "height": 240,
            "provider": if kind == "sticker" { "tenor_public_stickers" } else { "tenor_public" },
            "animated": is_gif || lower.ends_with(".webp"),
        }));
        if results.len() >= limit {
            break;
        }
    }

    results
}

/// Extracts real `https://media*.giphy.com/media/.../giphy.gif` URLs from GIPHY search HTML.
pub fn parse_giphy_html_gifs(html: &str, kind: &str, limit: usize) -> Vec<Value> {
    let mut results = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    let mut pos = 0usize;
    let needle = "giphy.com/media/";

    while let Some(idx) = html[pos..].find(needle) {
        let abs = pos + idx;
        let prefix_start = abs.saturating_sub(24);
        let slice = &html[prefix_start..];
        if let Some(http_idx) = slice.rfind("https://") {
            let url_start = prefix_start + http_idx;
            let rest = &html[url_start..];
            let end_rel = rest
                .find(|c: char| matches!(c, '"' | '\'' | ' ' | '<' | '>' | '\\' | ')'))
                .unwrap_or(rest.len());
            let candidate = &rest[..end_rel];
            pos = url_start + end_rel.max(8);

            let lower = candidate.to_ascii_lowercase();
            if !lower.ends_with(".gif") {
                continue;
            }
            if !seen.insert(candidate.to_string()) {
                continue;
            }
            let id_seg = candidate
                .split("/media/")
                .nth(1)
                .and_then(|s| s.split('/').next())
                .unwrap_or("gif");
            results.push(json!({
                "id": format!("giphy:{id_seg}"),
                "title": "GIPHY Animated GIF",
                "kind": kind,
                "preview_url": candidate,
                "url": candidate,
                "width": 320,
                "height": 240,
                "provider": "giphy_public",
                "animated": true,
            }));
            if results.len() >= limit {
                break;
            }
        } else {
            pos = abs + needle.len();
        }
    }
    results
}

/// Interpolates `{key}`, `{q}` (URL-encoded), `{slug}` (hyphen-slugified), and `{limit}` in a
/// provider URL template loaded from `media-providers.json`.
pub fn render_provider_url_template(
    template: &str,
    key: Option<&str>,
    query: Option<&str>,
    limit: usize,
) -> String {
    let encoded_q = query.map(url_encode_query).unwrap_or_default();
    let slug = query.map(slugify_query).unwrap_or_default();
    template
        .replace("{key}", key.unwrap_or(""))
        .replace("{q}", &encoded_q)
        .replace("{slug}", &slug)
        .replace("{limit}", &limit.to_string())
}

/// Resolves the concrete request URL for a `gif_providers` entry strictly from `media-providers.json` DATA.
pub fn resolve_gif_provider_url(
    provider: &Value,
    query: Option<&str>,
    kind: &str,
    limit: usize,
    api_key: Option<&str>,
) -> Option<String> {
    if !provider.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true) {
        return None;
    }
    let provider_kind = provider.get("kind").and_then(|v| v.as_str()).unwrap_or("");
    if provider_kind == "api_json" && kind != "gif" {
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

    let trimmed_query = query.map(str::trim).filter(|s| !s.is_empty());
    let has_slug = trimmed_query
        .map(slugify_query)
        .map(|s| !s.is_empty())
        .unwrap_or(false);

    let template = if kind == "sticker" {
        if has_slug {
            provider
                .get("sticker_search_url")
                .or_else(|| provider.get("search_url"))
                .and_then(|v| v.as_str())
        } else {
            provider
                .get("sticker_trending_url")
                .or_else(|| provider.get("trending_url"))
                .and_then(|v| v.as_str())
        }
    } else if trimmed_query.is_some() && (provider_kind == "api_json" || has_slug) {
        provider.get("search_url").and_then(|v| v.as_str())
    } else {
        provider.get("trending_url").and_then(|v| v.as_str())
    }?;

    let rendered = render_provider_url_template(template, clean_key, trimmed_query, limit);
    if rendered.trim().is_empty() {
        None
    } else {
        Some(rendered)
    }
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
            let list = v
                .get("data")
                .and_then(|d| d.get("data").or(Some(d)))
                .and_then(|a| a.as_array());
            let Some(arr) = list else { return Vec::new() };
            arr.iter()
                .take(limit)
                .filter_map(|row| {
                    let gif_url = row
                        .pointer("/file/md/gif/url")
                        .or_else(|| row.pointer("/file/hd/gif/url"))
                        .or_else(|| row.get("url"))
                        .and_then(|u| u.as_str())?;
                    let preview = row
                        .pointer("/file/sm/gif/url")
                        .or_else(|| row.pointer("/file/md/gif/url"))
                        .and_then(|u| u.as_str())
                        .unwrap_or(gif_url);
                    Some(json!({
                        "id": format!("klipy:{}", row.get("id").and_then(|x| x.as_str()).unwrap_or("gif")),
                        "title": row.get("title").and_then(|x| x.as_str()).unwrap_or("Animated GIF"),
                        "kind": "gif",
                        "preview_url": preview,
                        "url": gif_url,
                        "width": 320,
                        "height": 240,
                        "provider": provider_id,
                        "animated": true,
                    }))
                })
                .collect()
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
        "tenor" => {
            let Some(arr) = v.get("results").and_then(|d| d.as_array()) else {
                return Vec::new();
            };
            arr.iter()
                .take(limit)
                .filter_map(|row| {
                    let gif = row.pointer("/media_formats/gif/url").and_then(|u| u.as_str())?;
                    let tiny = row
                        .pointer("/media_formats/tinygif/url")
                        .and_then(|u| u.as_str())
                        .unwrap_or(gif);
                    let dims = row.pointer("/media_formats/gif/dims").and_then(|d| d.as_array());
                    let w = dims.and_then(|d| d.first()).and_then(|x| x.as_u64()).unwrap_or(320);
                    let h = dims.and_then(|d| d.get(1)).and_then(|x| x.as_u64()).unwrap_or(240);
                    Some(json!({
                        "id": format!("tenor:{}", row.get("id").and_then(|x| x.as_str()).unwrap_or("gif")),
                        "title": row.get("content_description").and_then(|x| x.as_str()).filter(|s| !s.is_empty()).unwrap_or("Animated GIF"),
                        "kind": "gif",
                        "preview_url": tiny,
                        "url": gif,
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

/// Fetches live GIFs or stickers by iterating `gif_providers` strictly from `media-providers.json` DATA.
fn fetch_live_gifs(cfg: &Value, query: Option<&str>, kind: &str, limit: usize, ua: &str) -> Vec<Value> {
    let Some(providers) = cfg.get("gif_providers").and_then(|v| v.as_array()) else {
        return Vec::new();
    };

    for provider in providers {
        let provider_id = provider.get("id").and_then(|v| v.as_str()).unwrap_or("custom");
        let provider_kind = provider.get("kind").and_then(|v| v.as_str()).unwrap_or("");
        let api_key = provider
            .get("env_key")
            .and_then(|v| v.as_str())
            .and_then(|env_name| std::env::var(env_name).ok());
        let Some(url) = resolve_gif_provider_url(provider, query, kind, limit, api_key.as_deref()) else {
            continue;
        };

        let timeout = if provider_kind == "api_json" { 8 } else { 10 };
        let Ok(body) = fetch_url_text(&url, ua, timeout) else {
            continue;
        };

        let items = match provider_kind {
            "api_json" => serde_json::from_str::<Value>(&body)
                .map(|v| parse_api_json_gifs(provider_id, &v, limit))
                .unwrap_or_default(),
            "tenor_html_fallback" => parse_tenor_html_gifs(&body, kind, limit),
            "giphy_html_fallback" => parse_giphy_html_gifs(&body, kind, limit),
            _ => Vec::new(),
        };
        if !items.is_empty() {
            return items;
        }
    }

    Vec::new()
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
    state: &DaemonState,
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

pub fn search_media(state: &DaemonState, query: &str, kind_raw: &str, limit_raw: usize) -> Value {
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

    let cache_key = format!("search|{kind}|{}|{limit}", q.to_ascii_lowercase());
    if let Ok(guard) = search_cache().lock() {
        if let Some((ts, val)) = guard.get(&cache_key) {
            if ts.elapsed() < ttl {
                return val.clone();
            }
        }
    }

    let items: Vec<Value> = match kind {
        "gif" => fetch_live_gifs(&cfg, Some(q), "gif", limit, &ua),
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
        _ => {
            // sticker: local packs first, then live Tenor stickers
            let mut merged = filter_local_stickers(state, Some(q), None, limit);
            if merged.len() < limit {
                let remote = fetch_live_gifs(&cfg, Some(q), "sticker", limit - merged.len(), &ua);
                merged.extend(remote);
            }
            merged
        }
    };

    let payload = json!({
        "ok": true,
        "query": q,
        "kind": kind,
        "count": items.len(),
        "items": items,
    });

    if !items.is_empty() {
        if let Ok(mut guard) = search_cache().lock() {
            if guard.len() > 256 {
                guard.clear();
            }
            guard.insert(cache_key, (Instant::now(), payload.clone()));
        }
    }

    payload
}

pub fn trending_media(state: &DaemonState, kind_raw: &str, limit_raw: usize) -> Value {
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

    let cache_key = format!("trending|{kind}|{limit}");
    if let Ok(guard) = search_cache().lock() {
        if let Some((ts, val)) = guard.get(&cache_key) {
            if ts.elapsed() < ttl {
                return val.clone();
            }
        }
    }

    let items: Vec<Value> = match kind {
        "gif" => fetch_live_gifs(&cfg, None, "gif", limit, &ua),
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

    let payload = json!({
        "ok": true,
        "trending": true,
        "kind": kind,
        "count": items.len(),
        "items": items,
    });

    if !items.is_empty() {
        if let Ok(mut guard) = search_cache().lock() {
            if guard.len() > 256 {
                guard.clear();
            }
            guard.insert(cache_key, (Instant::now(), payload.clone()));
        }
    }

    payload
}

// MARK: - BLAKE3 Media Caching & Magic-Byte Sniffing

fn sniff_image_format(bytes: &[u8]) -> Option<(&'static str, &'static str, bool, Option<(u32, u32)>)> {
    if bytes.len() < 12 {
        return None;
    }
    // GIF87a / GIF89a
    if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        let w = u16::from_le_bytes([bytes[6], bytes[7]]) as u32;
        let h = u16::from_le_bytes([bytes[8], bytes[9]]) as u32;
        return Some(("gif", "image/gif", true, Some((w, h))));
    }
    // PNG
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") && bytes.len() >= 24 {
        let w = u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]);
        let h = u32::from_be_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]);
        return Some(("png", "image/png", false, Some((w, h))));
    }
    // WEBP
    if bytes.starts_with(b"RIFF") && &bytes[8..12] == b"WEBP" {
        let animated = bytes.windows(4).any(|w| w == b"ANIM");
        return Some(("webp", "image/webp", animated, None));
    }
    // JPEG
    if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        return Some(("jpg", "image/jpeg", false, None));
    }
    None
}

pub fn is_remote_http_url(url: &str) -> bool {
    let lower = url.trim().to_ascii_lowercase();
    if !(lower.starts_with("https://") || lower.starts_with("http://")) {
        return false;
    }
    !(lower.starts_with("http://127.0.0.1")
        || lower.starts_with("http://localhost")
        || lower.starts_with("http://[::1]"))
}

/// Downloads any remote `.gif`/`.png`/`.webp`/`.jpg` URL, verifies image magic bytes,
/// caches it under `~/.xdive/sticker-cache/<blake3>.<ext>`, and returns local + loopback metadata.
pub fn cache_remote_media_url(state: &DaemonState, url: &str) -> Result<CachedMedia, DaemonError> {
    let roots = state.discovery_roots_list();
    let cfg = load_providers_config(&roots);
    let ua = provider_ua(&cfg);
    let max_bytes = cfg
        .get("max_download_bytes")
        .and_then(|v| v.as_u64())
        .map(|n| n as usize)
        .unwrap_or(DEFAULT_MAX_DOWNLOAD_BYTES);

    let bytes = fetch_url_bytes(url, &ua, max_bytes, 15)
        .map_err(|e| DaemonError::BadRequest(format!("failed to download media URL: {e}")))?;

    let (ext, mime, animated, dims) = sniff_image_format(&bytes).ok_or_else(|| {
        DaemonError::BadRequest(
            "URL did not return a valid GIF, PNG, WebP, or JPEG image".to_string(),
        )
    })?;

    let hash = blake3_hex(&bytes);
    let cache_dir = sticker_cache_dir();
    fs::create_dir_all(&cache_dir)
        .map_err(|e| DaemonError::Internal(format!("create sticker cache dir: {e}")))?;
    let cache_filename = format!("{hash}.{ext}");
    let local_path = cache_dir.join(&cache_filename);
    if !local_path.is_file() {
        let tmp = cache_dir.join(format!(".{cache_filename}.tmp"));
        fs::write(&tmp, &bytes)
            .map_err(|e| DaemonError::Internal(format!("write cached media: {e}")))?;
        let _ = fs::rename(&tmp, &local_path);
    }

    let asset_url = format!("{}/api/stickers/cache/{cache_filename}", state.http_url());
    Ok(CachedMedia {
        local_path,
        cache_filename,
        asset_url,
        original_url: url.trim().to_string(),
        mime: mime.to_string(),
        animated,
        width: dims.map(|(w, _)| w),
        height: dims.map(|(_, h)| h),
        byte_len: bytes.len(),
    })
}

/// Handles `POST /api/stickers/place-url`: caches remote media URL via BLAKE3 to `~/.xdive/sticker-cache/`
/// and places it onto the active spatial layer through canonical `place_sticker`.
pub fn place_sticker_url(
    state: &DaemonState,
    req: &Map<String, Value>,
    fallback_actor: &str,
) -> Result<Value, DaemonError> {
    let mut forwarded = req.clone();
    forwarded.insert("kind".to_string(), Value::String("sticker".to_string()));
    state.place_sticker(&forwarded, fallback_actor)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::DaemonConfig;

    #[test]
    fn parses_tenor_public_html_gifs_and_deduplicates() {
        let sample = r#"
            <img src="https://media.tenor.com/0eLcXZRPxCAAAAAM/happy-dance-cats.gif" alt="Happy Dance">
            <img src="https://media.tenor.com/0eLcXZRPxCAAAAAC/happy-dance-cats.gif" alt="Happy Dance HD">
            <img src="https://media.tenor.com/yWHv9EE2mpcAAAAM/dance-party.gif" alt="Dance">
        "#;
        let items = parse_tenor_html_gifs(sample, "gif", 10);
        assert_eq!(items.len(), 2);
        assert_eq!(items[0]["animated"], Value::Bool(true));
        assert_eq!(items[0]["title"], json!("Happy Dance Cats"));
        assert_eq!(items[0]["provider"], json!("tenor_public"));
        assert_eq!(items[1]["title"], json!("Dance Party"));
    }

    #[test]
    fn sniffs_gif_and_png_magic_bytes_cleanly() {
        let gif = b"GIF89a\x40\x01\xf0\x00\x00\x00\x00\x00";
        let (ext, mime, anim, dims) = sniff_image_format(gif).expect("gif");
        assert_eq!(ext, "gif");
        assert_eq!(mime, "image/gif");
        assert!(anim);
        assert_eq!(dims, Some((320, 240)));

        let bad = b"<html><body>Not an image</body></html>";
        assert!(sniff_image_format(bad).is_none());
    }

    #[test]
    fn catalog_loads_48_viral_stickers_across_two_packs_and_serves_asset() {
        let state = DaemonState::new(DaemonConfig::default());
        let cat = load_sticker_catalog(&state);
        assert_eq!(cat["ok"], Value::Bool(true));
        let stickers = cat["stickers"].as_array().expect("stickers array");
        assert!(stickers.len() >= 48, "expected >=48 viral stickers, got {}", stickers.len());
        assert!(stickers.iter().any(|s| s["id"] == "y2k-chrome-3d:y2k-soap-bubble"));
        assert!(stickers.iter().any(|s| s["id"] == "unhinged-meme-stickers:meme-let-him-cook"));
        assert!(!stickers.iter().any(|s| s["id"] == "sticker:ship-it"));

        let (status, ctype, bytes) =
            try_serve_sticker_asset(&state, "/api/stickers/asset/y2k-chrome-3d/y2k-soap-bubble.png")
                .expect("asset response");
        assert_eq!(status, 200);
        assert_eq!(ctype, "image/png");
        assert!(bytes.starts_with(b"\x89PNG\r\n\x1a\n"));

        // Path traversal rejected
        let (bad_status, _, _) =
            try_serve_sticker_asset(&state, "/api/stickers/asset/../sticker-catalog.json")
                .expect("bad path response");
        assert_eq!(bad_status, 400);
    }

    #[test]
    fn gif_and_meme_provider_urls_are_driven_strictly_from_media_providers_json_data() {
        let state = DaemonState::new(DaemonConfig::default());
        let roots = state.discovery_roots_list();
        let cfg = load_providers_config(&roots);

        let gif_providers = cfg["gif_providers"].as_array().expect("gif_providers array from media-providers.json");
        assert!(gif_providers.len() >= 5, "expected >=5 gif_providers, got {}", gif_providers.len());

        let klipy = gif_providers.iter().find(|p| p["id"] == "klipy").expect("klipy provider");
        assert_eq!(
            resolve_gif_provider_url(klipy, Some("happy cat"), "gif", 12, Some("SECRET123")).as_deref(),
            Some("https://api.klipy.com/api/v1/SECRET123/gifs/search?q=happy%20cat&per_page=12")
        );
        assert_eq!(
            resolve_gif_provider_url(klipy, None, "gif", 12, Some("SECRET123")).as_deref(),
            Some("https://api.klipy.com/api/v1/SECRET123/gifs/trending?per_page=12")
        );
        assert_eq!(resolve_gif_provider_url(klipy, Some("cat"), "gif", 12, None), None);
        assert_eq!(resolve_gif_provider_url(klipy, Some("cat"), "sticker", 12, Some("SECRET123")), None);

        let tenor_pub = gif_providers.iter().find(|p| p["id"] == "tenor_public").expect("tenor_public provider");
        assert_eq!(
            resolve_gif_provider_url(tenor_pub, Some("let him cook!"), "gif", 10, None).as_deref(),
            Some("https://tenor.com/search/let-him-cook-gifs")
        );
        assert_eq!(
            resolve_gif_provider_url(tenor_pub, Some("let him cook!"), "sticker", 10, None).as_deref(),
            Some("https://tenor.com/search/let-him-cook-stickers")
        );
        assert_eq!(
            resolve_gif_provider_url(tenor_pub, None, "sticker", 10, None).as_deref(),
            Some("https://tenor.com/search/trending-stickers")
        );

        // Disabled provider is skipped
        let disabled = json!({
            "id": "disabled_provider",
            "kind": "tenor_html_fallback",
            "search_url": "https://example.invalid/{slug}",
            "enabled": false
        });
        assert_eq!(resolve_gif_provider_url(&disabled, Some("cat"), "gif", 8, None), None);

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
            resolve_gif_provider_url(&custom, Some("pixel frog"), "gif", 5, Some("tok_99")).as_deref(),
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
