//! The bundled model shelf is also a resource in the phone app. Model names,
//! ranking and hardware thresholds belong in that document.
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::Read;
use std::path::PathBuf;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant, SystemTime};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::endpoint_cfg::{is_loopback_host, parse_http_or_https_url, request};

static BUNDLED: LazyLock<Arc<Value>> = LazyLock::new(|| {
    let doc = serde_json::from_str(include_str!(
        "../../../../app/Sources/XdiveRoomKit/Resources/shelf.json"
    ))
    .expect("the bundled model shelf must be valid JSON");
    Arc::new(doc)
});

pub(super) fn bundled() -> &'static Value {
    &BUNDLED
}

const MAX_MANIFEST: usize = 200_000;
const MAX_ENVELOPE: usize = MAX_MANIFEST * 2 + 1_024;

#[derive(Serialize, Deserialize)]
struct Signed {
    key: String,
    signature: String,
    manifest: String,
}

impl Signed {
    fn verified(&self, min_seq: u64) -> Result<Value, String> {
        use crate::voice::session_ws::realtime::base64_decode;
        use ring::signature::{UnparsedPublicKey, ED25519};

        if self.manifest.len() > MAX_MANIFEST || self.signature.len() > 128 || self.key.len() > 64 {
            return Err("The shelf is too large.".into());
        }
        let key = base64_decode(&self.key)?;
        let signature = base64_decode(&self.signature)?;
        UnparsedPublicKey::new(&ED25519, &key)
            .verify(self.manifest.as_bytes(), &signature)
            .map_err(|_| {
                "The shelf signature does not match the supplied public key.".to_string()
            })?;
        let doc: Value = serde_json::from_str(&self.manifest).map_err(|error| error.to_string())?;
        if doc["schema_version"] != 1
            || !doc["recommendations"].is_array()
            || !doc["downloads"].is_object()
        {
            return Err("xDive does not know this shelf format.".into());
        }
        if doc["manifest_seq"].as_u64().is_none_or(|seq| seq < min_seq) {
            return Err("The shelf is older than the one xDive already has.".into());
        }
        super::model_files::validate_downloads(&doc["downloads"])?;
        Ok(doc)
    }
}

fn cache_path() -> PathBuf {
    super::default_coordinator_config_path()
        .with_file_name("catalog")
        .join("shelf.signed.json")
}

fn read_signed(path: &std::path::Path) -> Result<Signed, String> {
    let mut bytes = Vec::new();
    fs::File::open(path)
        .and_then(|file| file.take(MAX_ENVELOPE as u64 + 1).read_to_end(&mut bytes))
        .map_err(|error| error.to_string())?;
    if bytes.len() > MAX_ENVELOPE {
        return Err("The saved shelf is too large.".into());
    }
    serde_json::from_slice(&bytes).map_err(|error| error.to_string())
}

fn bundled_seq() -> u64 {
    bundled()["manifest_seq"]
        .as_u64()
        .expect("bundled shelf has a sequence")
}

#[derive(Default)]
struct Cache {
    source: PathBuf,
    stamp: Option<(SystemTime, u64)>,
    verified: Option<Arc<Value>>,
}

static CACHE: LazyLock<Mutex<Cache>> = LazyLock::new(Mutex::default);

pub(super) fn current() -> Arc<Value> {
    let path = cache_path();
    let stamp = fs::metadata(&path)
        .ok()
        .and_then(|meta| Some((meta.modified().ok()?, meta.len())));
    let mut cache = CACHE.lock().unwrap_or_else(|e| e.into_inner());
    if cache.source != path {
        *cache = Cache {
            source: path.clone(),
            ..Cache::default()
        };
    }
    if let Some(stamp) = stamp.filter(|stamp| Some(*stamp) != cache.stamp) {
        let min = cache
            .verified
            .as_ref()
            .and_then(|doc| doc["manifest_seq"].as_u64())
            .unwrap_or_else(bundled_seq);
        if let Ok(doc) = read_signed(&path).and_then(|signed| signed.verified(min)) {
            cache.verified = Some(Arc::new(doc));
        }
        cache.stamp = Some(stamp);
    }
    cache
        .verified
        .clone()
        .unwrap_or_else(|| Arc::clone(&BUNDLED))
}

/// Imports a feed explicitly trusted by its Ed25519 public key. Keeping the
/// signed bytes together with the signature makes replacement atomic.
pub(super) fn sync(url: &str, key: &str) -> Result<Value, String> {
    let endpoint = parse_http_or_https_url(url).filter(|endpoint| endpoint.is_https);
    if endpoint.is_none()
        || url.contains(['?', '#'])
        || url.bytes().any(|byte| !byte.is_ascii_graphic())
    {
        return Err("Use the HTTPS address of a shelf manifest.".into());
    }
    let get = |url: &str| {
        let (status, bytes) = request(url, "GET", None, &[], Duration::from_secs(8))
            .map_err(|_| "Could not reach the shelf.".to_string())?;
        if status != 200 {
            return Err(format!("The shelf server returned HTTP {status}."));
        }
        String::from_utf8(bytes).map_err(|_| "The shelf response is not UTF-8.".into())
    };
    let signed = Signed {
        key: key.trim().into(),
        manifest: get(url)?,
        signature: get(&format!("{url}.sig"))?,
    };
    let doc = signed.verified(bundled_seq())?;
    let path = cache_path();
    fs::create_dir_all(path.parent().expect("catalog path has a parent"))
        .map_err(|error| error.to_string())?;
    let lock = fs::File::options()
        .create(true)
        .truncate(false)
        .write(true)
        .open(path.with_extension("lock"))
        .map_err(|error| error.to_string())?;
    lock.lock().map_err(|error| error.to_string())?;
    if path.exists() {
        let before = read_signed(&path)?;
        if before.key != signed.key {
            return Err(
                "The public key differs from the key trusted for the current shelf.".into(),
            );
        }
        let current = before.verified(0)?;
        let ordering = doc["manifest_seq"]
            .as_u64()
            .cmp(&current["manifest_seq"].as_u64());
        if ordering.is_lt() || ordering.is_eq() && before.manifest != signed.manifest {
            return Err("The shelf must be newer than the one xDive already has.".into());
        }
    }
    let saved = serde_json::to_string(&signed).map_err(|error| error.to_string())?;
    crate::harness_attach::atomic_write_text(&path, &saved, 0o600)?;
    Ok(json!({ "manifest_seq": doc["manifest_seq"], "saved": path }))
}

pub(super) fn physical_ram_gib() -> f64 {
    static RAM: LazyLock<f64> = LazyLock::new(|| {
        #[cfg(target_vendor = "apple")]
        {
            // On macOS _SC_PHYS_PAGES is not supported on every OS version.
            let mut bytes = 0u64;
            let mut len = size_of::<u64>();
            let status = unsafe {
                libc::sysctlbyname(
                    c"hw.memsize".as_ptr(),
                    (&mut bytes as *mut u64).cast(),
                    &mut len,
                    std::ptr::null_mut(),
                    0,
                )
            };
            if status == 0 && len == size_of::<u64>() {
                return bytes as f64 / 1073741824.0;
            }
        }
        #[cfg(unix)]
        {
            let [pages, size] = [libc::_SC_PHYS_PAGES, libc::_SC_PAGESIZE]
                .map(|what| unsafe { libc::sysconf(what) }.max(0) as f64);
            pages * size / 1073741824.0
        }
        #[cfg(not(unix))]
        {
            0.0
        }
    });
    *RAM
}

fn ranked<'a>(
    shelf: &'a Value,
    job: &'a str,
    os: &'a str,
    arch: &'a str,
    ram: f64,
) -> impl Iterator<Item = &'a str> {
    shelf["recommendations"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(move |row| {
            row["os"].as_str().is_none_or(|want| want == os)
                && row["arch"].as_str().is_none_or(|want| want == arch)
                && row["min_ram_gib"].as_f64().unwrap_or_default() <= ram
        })
        .flat_map(move |row| row["picks"][job].as_array().into_iter().flatten())
        .filter_map(Value::as_str)
}

pub(super) fn picks(job: &str) -> impl Iterator<Item = String> {
    let catalog = current();
    let mut seen = HashSet::new();
    ranked(
        &catalog,
        job,
        std::env::consts::OS,
        std::env::consts::ARCH,
        physical_ram_gib(),
    )
    .filter(|id| seen.insert(*id))
    .map(String::from)
    .collect::<Vec<_>>()
    .into_iter()
}

pub(super) fn rank(job: &str, id: &str) -> usize {
    picks(job).position(|pick| pick == id).unwrap_or(usize::MAX)
}

/// Legacy manifests supplied by a user can still declare their usual engine.
/// The manifests shipped with xDive get all defaults from the shelf.
pub(super) fn legacy_default(all: &Value) -> Option<&str> {
    let policy = &all["default_selection_policy"];
    policy["desktop_macos_arm64"]
        .as_str()
        .or(legacy_fallback(all))
}

pub(super) fn legacy_fallback(all: &Value) -> Option<&str> {
    all["default_selection_policy"]["fallback_engine_id"].as_str()
}

fn rows(value: &Value) -> impl Iterator<Item = &Value> {
    value.as_array().into_iter().flatten()
}

/// A computer sold with 16 GB tells its programs about 15.6 GiB. That is still enough for what needs 16 GB.
fn enough_ram(needs_gb: f64, has_gib: f64) -> bool {
    needs_gb * 1e9 <= has_gib * 1073741824.0
}

pub(super) fn free_local(row: &Value) -> bool {
    row["commercial_safe"] == true
        && row["billing_tier"] == "free_local"
        && row["enabled"] != false
        && row["requires_explicit_user_pick"] != true
        && row["is_own"] != true
        && enough_ram(row["min_ram_gb"].as_f64().unwrap_or_default(), physical_ram_gib())
}

pub(super) fn servers(job: &str) -> impl Iterator<Item = Value> {
    let shelf = current();
    rows(&shelf["servers"][job])
        .filter(|row| {
            free_local(row)
                && local_url(
                    row["base_url"]
                        .as_str()
                        .or(row["default_base_url"].as_str())
                        .unwrap_or_default(),
                )
                && rows(&shelf["auto_licenses"]).any(|license| license == &row["spdx_license"])
                && rows(&bundled()["auto_licenses"]).any(|license| license == &row["spdx_license"])
        })
        .cloned()
        .collect::<Vec<_>>()
        .into_iter()
}

fn local_url(url: &str) -> bool {
    url.bytes().all(|byte| byte.is_ascii_graphic())
        && !url.contains(['?', '#'])
        && parse_http_or_https_url(url).is_some_and(|endpoint| {
            is_loopback_host(&endpoint.host) && endpoint.host.parse::<std::net::IpAddr>().is_ok()
        })
}

type ReadyServers = HashMap<(String, String, Vec<String>), (Instant, bool)>;
static READY: LazyLock<Mutex<ReadyServers>> = LazyLock::new(Mutex::default);

fn allowed_listener(port: u16, allowed: Vec<String>) -> bool {
    // Model identity over loopback is insufficient. An SSH forward also
    // answers at 127.0.0.1. Require a listener from the declared runtime.
    let Some(lsof) = ["/usr/sbin/lsof", "/usr/bin/lsof"]
        .into_iter()
        .find(|path| std::path::Path::new(path).is_file())
    else {
        return false;
    };
    let (send, receive) = std::sync::mpsc::sync_channel(1);
    let started = std::thread::Builder::new().spawn(move || {
        let result = std::process::Command::new(lsof)
            .args([
                "-a",
                "-nP",
                "-b",
                &format!("-iTCP:{port}"),
                "-sTCP:LISTEN",
                "+c",
                "0",
                "-Fc",
            ])
            .stderr(std::process::Stdio::null())
            .output()
            .ok()
            .filter(|output| output.status.success())
            .is_some_and(|output| {
                let commands = String::from_utf8_lossy(&output.stdout);
                let mut names = commands
                    .lines()
                    .filter_map(|line| line.strip_prefix('c'))
                    .peekable();
                names.peek().is_some()
                    && names.all(|name| allowed.iter().any(|expected| expected == name))
            });
        let _ = send.send(result);
    });
    started.is_ok()
        && receive
            .recv_timeout(Duration::from_millis(100))
            .unwrap_or(false)
}

/// An open port alone never identifies a model. Ask for the specific
/// model and check the process that owns the listener.
pub(super) fn serves(row: &Value) -> bool {
    let Some(url) = row["base_url"]
        .as_str()
        .or(row["default_base_url"].as_str())
        .filter(|url| local_url(url))
    else {
        return false;
    };
    let Some(endpoint) = parse_http_or_https_url(url) else {
        return false;
    };
    let Some(model) = row["model"].as_str() else {
        return false;
    };
    let allowed: Vec<String> = rows(&row["local_executables"])
        .filter_map(Value::as_str)
        .map(String::from)
        .collect();
    if allowed.is_empty() {
        return false;
    }
    let key = (url.to_string(), model.to_string(), allowed.clone());
    let now = Instant::now();
    if let Some((at, ready)) = READY.lock().unwrap_or_else(|e| e.into_inner()).get(&key) {
        if now.saturating_duration_since(*at) < Duration::from_secs(15) {
            return *ready;
        }
    }
    let ready = request(
        &format!("{}/models", url.trim_end_matches('/')),
        "GET",
        None,
        &[],
        Duration::from_millis(75),
    )
    .ok()
    .filter(|(status, _)| *status == 200)
    .and_then(|(_, bytes)| serde_json::from_slice::<Value>(&bytes).ok())
    .is_some_and(|reply| rows(&reply["data"]).any(|row| row["id"] == model))
        && allowed_listener(endpoint.port, allowed);
    let mut ready_servers = READY.lock().unwrap_or_else(|e| e.into_inner());
    ready_servers.retain(|_, (at, _)| now.saturating_duration_since(*at) < Duration::from_secs(15));
    ready_servers.insert(key, (now, ready));
    ready
}

pub(super) fn call_engine(all: &Value) -> Option<&Value> {
    let engines = &all["engines"];
    if let Some(id) = legacy_default(all) {
        return rows(engines).find(|row| row["id"] == id && row["enabled"] != false);
    }
    picks("call").find_map(|id| {
        rows(engines).find(|row| {
            row["id"] == id
                && free_local(row)
                && row["wire_dialect"] == "local_cascade_inproc"
                && super::who_gets_the_voice(row).is_none()
        })
    })
}

pub(super) fn inspect() -> Value {
    let recommendations: HashMap<_, _> = [
        "hear",
        "speak",
        "call",
        "think",
        "see",
        "deep",
        "backchannel",
    ]
    .into_iter()
    .map(|job| (job, picks(job).collect::<Vec<_>>()))
    .collect();
    let ready = ["hear", "speak"].map(|job| {
        let servers: Vec<_> = servers(job)
            .filter(serves)
            .map(|row| row["id"].clone())
            .collect();
        (job, servers)
    });
    json!({
        "os": std::env::consts::OS,
        "arch": std::env::consts::ARCH,
        "ram_gib": physical_ram_gib(),
        "ready_servers": serde_json::Map::from_iter(ready.map(|(job, servers)| (job.into(), json!(servers)))),
        "recommendations": recommendations,
        "catalog": current().as_ref(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::signature::{Ed25519KeyPair, KeyPair};

    #[test]
    fn a_computer_sold_with_16_gb_has_enough_for_what_needs_16() {
        assert!(enough_ram(16.0, 15.6) && enough_ram(16.0, 16.0) && enough_ram(0.0, 0.0));
        assert!(!enough_ram(16.0, 11.7) && !enough_ram(24.0, 15.6) && !enough_ram(32.0, 24.0));
    }

    #[test]
    fn tier_rules_rank_by_platform_and_ram_with_data_supplied_ids() {
        let first = |job, os, arch, ram| ranked(bundled(), job, os, arch, ram).next();
        for ram in [16.0, 24.0, 32.0, 36.0, 64.0, 128.0] {
            assert_eq!(
                first("hear", "macos", "aarch64", ram),
                Some("parakeet-ultra")
            );
            assert_eq!(
                first("speak", "macos", "aarch64", ram),
                Some("pokka-mini-q8")
            );
            assert_eq!(
                first("deep", "macos", "aarch64", ram).is_some(),
                ram >= 32.0
            );
            assert_eq!(
                first("duplex", "macos", "aarch64", ram).is_some(),
                ram >= 24.0
            );
        }
        for (os, arch, ram) in [
            ("ios", "aarch64", 6.0),
            ("android", "aarch64", 8.0),
            ("windows", "x86_64", 16.0),
            ("linux", "x86_64", 16.0),
        ] {
            assert_eq!(first("hear", os, arch, ram), Some("peel-listen-1-46mb"));
            assert_eq!(first("speak", os, arch, ram), Some("pokka-mini-q8"));
        }
        let another = json!({ "recommendations": [{ "picks": { "hear": ["unseen-model"] } }] });
        assert_eq!(
            ranked(&another, "hear", "linux", "aarch64", 3.0).next(),
            Some("unseen-model")
        );
    }

    #[test]
    fn signed_updates_reject_mutated_bytes_and_rollback() {
        use crate::voice::session_ws::realtime::base64_encode;

        let key = Ed25519KeyPair::from_seed_unchecked(&[43; 32]).unwrap();
        let doc = json!({
            "schema_version": 1, "manifest_seq": 42,
            "recommendations": [], "downloads": {}
        })
        .to_string();
        let mut signed = Signed {
            key: base64_encode(key.public_key().as_ref()),
            signature: base64_encode(key.sign(doc.as_bytes()).as_ref()),
            manifest: doc,
        };
        assert_eq!(signed.verified(42).unwrap()["manifest_seq"], 42);
        assert!(signed.verified(43).unwrap_err().contains("older"));
        signed.manifest.push(' ');
        assert!(signed.verified(42).unwrap_err().contains("signature"));
    }
}
