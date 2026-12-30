//! Pure-Rust Phone / iPhone Mirroring / Apple Watch Continuity Engine (`device_sync.rs`).
//!
//! Zero Python runtime dependency and zero external QR crates. Consolidates:
//! - **V21 (`remote_computer_router.py` port)**: Closed-app reachability, 102-byte Wake-on-LAN
//!   magic packets via an awake LAN peer helper, FIFO wake queue, and fail-closed pinned routing.
//! - **V22 (`reply_follow.py` port)**: Monotonic-sequence attention row (`device_attention_get/set`),
//!   keyed mid-reply playback continuation, and once-only offline line outbox (`reply_follow_state`).
//! - **`ledger:item:036` (`build_item_qr_svg`)**: Self-contained ISO/IEC 18004 QR Code (Byte mode,
//!   EC Level M, Versions 1..=12, GF(256) Reed-Solomon, 8-mask penalty selection) rendered to crisp
//!   SVG with `trillion-apps/ios/App/WorkspaceLink.swift`-compatible universal deep links.
//! - **`ledger:item:072` (`canonical_layer_sync_snapshot` / `apply_device_layer_delta`)**:
//!   Canonical Mac / Phone / Watch layer-row sync honoring `device-mirrors-and-sync.json`
//!   (`surfaces: ["mac","phone","watch"]`, `watch_max_cards: 6`, `phone_layout: "responsive-touch-cards"`,
//!   `pixel_stream_fallback: false`).
//! - **`ledger:item:084` (`build_watch_haptic_payload`)**: 1:1 `watch_haptic_feel_moments` matcher
//!   against `trillion-apps/ios/Watch/WatchFeel.swift` + `ios/Shared/FeelPlayer.swift` with
//!   `repeat_gap_ms: 1500` per-feel debounce.
//! - **iPhone Mirroring (`iphone_mirror_target_spec`)**: Zero-config macOS `"iPhone Mirroring"`
//!   (`com.apple.ScreenContinuity`) window-targeting & scale/orientation spec without stealing
//!   Display 1 focus.

use crate::screen_pages::RawHttpResponse;
use crate::state::{now_unix_ms, now_iso_utc, sha256_hex, ServiceState};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant};

pub const REMOTE_PLAYER_LOSS_GRACE_MS: u64 = 10_000;

pub const DEFAULT_PUBLIC_WORKSPACE_ORIGIN: &str = "https://join.goxdive.com";
pub const DEFAULT_URL_SCHEME: &str = "xdive";
pub const WATCH_PAIR_DEFAULT_TTL_S: i64 = 120;
pub const WATCH_ROOM_SCOPES: &[&str] = &[
    "room:read",
    "room:steer",
    "room:approve:low",
    "audio:attention",
    "haptic:recv",
];
pub const IPHONE_MIRRORING_APP_NAME: &str = "iPhone Mirroring";
pub const IPHONE_MIRRORING_BUNDLE_ID: &str = "com.apple.ScreenContinuity";

pub fn default_join_origin() -> String {
    std::env::var("XDIVE_JOIN_ORIGIN")
        .ok()
        .map(|s| s.trim().trim_end_matches('/').to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| DEFAULT_PUBLIC_WORKSPACE_ORIGIN.to_string())
}

pub fn default_url_scheme() -> String {
    std::env::var("XDIVE_URL_SCHEME")
        .ok()
        .map(|s| s.trim().trim_end_matches(':').to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| DEFAULT_URL_SCHEME.to_string())
}

// ============================================================================
// 1. Open-DATA Policy Loading (Zero Hardcoded Closed Enums)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MacWindowMirrorPolicy {
    pub min_scale: f64,
    pub max_scale: f64,
    pub default_scale: f64,
    pub free_placement: bool,
    pub capture_fps: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IphoneMirrorItemPolicy {
    pub transport: String,
    pub orientations: Vec<String>,
    pub default_scale: f64,
    pub global_input: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RemoteLayerPlacementPolicy {
    pub transport: String,
    pub preserves_layer_rows: bool,
    pub origin_audit: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MultiDeviceLayerSyncPolicy {
    pub surfaces: Vec<String>,
    pub transport_mode: String,
    pub pixel_stream_fallback: bool,
    pub watch_max_cards: usize,
    pub phone_layout: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WatchHapticEventSpec {
    #[serde(rename = "type")]
    pub haptic_type: String,
    pub intensity: f64,
    pub sharpness: f64,
    pub duration_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WatchHapticEnvelope {
    pub events: Vec<WatchHapticEventSpec>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WatchHapticMatchOn {
    pub event_kind: String,
    #[serde(default)]
    pub r#match: BTreeMap<String, Value>,
    #[serde(default)]
    pub starts_with: BTreeMap<String, Value>,
    #[serde(default)]
    pub typed: Option<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WatchHapticMomentSpec {
    pub id: String,
    pub on: WatchHapticMatchOn,
    pub feel: String,
    pub haptic: WatchHapticEnvelope,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WatchHapticFeelMomentsPolicy {
    pub contract_source: String,
    pub repeat_gap_ms: u64,
    pub moments: Vec<WatchHapticMomentSpec>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeviceMirrorsAndSyncPolicy {
    pub mac_window_mirror_policy: MacWindowMirrorPolicy,
    pub iphone_mirror_item_policy: IphoneMirrorItemPolicy,
    pub remote_layer_placement_policy: RemoteLayerPlacementPolicy,
    pub multi_device_layer_sync_policy: MultiDeviceLayerSyncPolicy,
    pub watch_haptic_feel_moments: WatchHapticFeelMomentsPolicy,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WolMagicPacketPolicy {
    pub sync_bytes_hex: String,
    pub mac_repetitions: usize,
    pub expected_length_bytes: usize,
    pub default_udp_port: u16,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RemoteComputerReachPolicy {
    pub schema_version: u32,
    pub allowed_actor_kinds: Vec<String>,
    pub computer_states: Vec<String>,
    pub allow_fallback_to_wrong_computer: bool,
    pub wol_magic_packet: WolMagicPacketPolicy,
    pub wake_timeout_ms: u64,
    pub max_queued_lines_per_computer: usize,
    pub reason_codes: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReplyFollowPolicy {
    pub schema_version: u32,
    pub attention_ordering: String,
    pub forbid_wall_clock_tiebreak: bool,
    pub require_holder_match_for_play: bool,
    /// Reasons a device gives by itself. They never undo what the person chose.
    pub automatic_reasons: Vec<String>,
    pub allow_part_replay: bool,
    pub allow_part_skip: bool,
    pub speed_budget_ms: f64,
    pub refusals: BTreeMap<String, String>,
}

#[derive(Debug, Clone)]
pub struct DeviceSyncPolicies {
    pub mirrors_and_sync: DeviceMirrorsAndSyncPolicy,
    pub remote_reach: RemoteComputerReachPolicy,
    pub reply_follow: ReplyFollowPolicy,
}

impl Default for DeviceMirrorsAndSyncPolicy {
    fn default() -> Self {
        serde_json::from_str(include_str!(
            "../../../tools/screens/read-data/device-mirrors-and-sync.json"
        ))
        .expect("embedded device-mirrors-and-sync.json must remain valid JSON")
    }
}

impl Default for RemoteComputerReachPolicy {
    fn default() -> Self {
        serde_json::from_str(include_str!(
            "../../../tools/say-which-device-has-attention/read-data/remote-computer-reach-policy.json"
        ))
        .expect("embedded remote-computer-reach-policy.json must remain valid JSON")
    }
}

impl Default for ReplyFollowPolicy {
    fn default() -> Self {
        serde_json::from_str(include_str!(
            "../../../tools/say-which-device-has-attention/read-data/reply-follow-policy.json"
        ))
        .expect("embedded reply-follow-policy.json must remain valid JSON")
    }
}

impl Default for DeviceSyncPolicies {
    fn default() -> Self {
        Self::load_from_discovery_roots()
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

fn load_json_from_roots<T: for<'de> Deserialize<'de>>(roots: &[PathBuf], rels: &[&str]) -> Option<T> {
    for root in roots {
        for rel in rels {
            let p = root.join(rel);
            if p.is_file() {
                if let Ok(raw) = fs::read_to_string(&p) {
                    if let Ok(parsed) = serde_json::from_str::<T>(&raw) {
                        return Some(parsed);
                    }
                }
            }
        }
    }
    None
}

impl DeviceSyncPolicies {
    pub fn load_from_discovery_roots() -> Self {
        let roots = discovery_roots();
        let mirrors_and_sync = load_json_from_roots(
            &roots,
            &[
                "tools/screens/read-data/device-mirrors-and-sync.json",
                "Contents/Resources/brain/tools/screens/read-data/device-mirrors-and-sync.json",
            ],
        )
        .unwrap_or_default();

        let remote_reach = load_json_from_roots(
            &roots,
            &[
                "tools/say-which-device-has-attention/read-data/remote-computer-reach-policy.json",
                "Contents/Resources/brain/tools/say-which-device-has-attention/read-data/remote-computer-reach-policy.json",
            ],
        )
        .unwrap_or_default();

        let reply_follow = load_json_from_roots(
            &roots,
            &[
                "tools/say-which-device-has-attention/read-data/reply-follow-policy.json",
                "Contents/Resources/brain/tools/say-which-device-has-attention/read-data/reply-follow-policy.json",
            ],
        )
        .unwrap_or_default();

        Self {
            mirrors_and_sync,
            remote_reach,
            reply_follow,
        }
    }
}

// ============================================================================
// 2. Pure-Rust ISO/IEC 18004 QR Code Encoder -> SVG (ledger:item:036)
//    Byte Mode, Error Correction Level M, Versions 1..=12 (up to 287 bytes)
// ============================================================================

struct QrVersionSpec {
    version: u8,
    total_codewords: usize,
    ec_per_block: usize,
    g1_blocks: usize,
    g1_data: usize,
    g2_blocks: usize,
    g2_data: usize,
    align_centers: &'static [usize],
}

// ISO/IEC 18004 Table 9 (Error Correction Level M) + Annex E (Alignment Patterns)
const QR_SPECS_M: &[QrVersionSpec] = &[
    QrVersionSpec { version: 1,  total_codewords: 26,  ec_per_block: 10, g1_blocks: 1, g1_data: 16, g2_blocks: 0, g2_data: 0,  align_centers: &[] },
    QrVersionSpec { version: 2,  total_codewords: 44,  ec_per_block: 16, g1_blocks: 1, g1_data: 28, g2_blocks: 0, g2_data: 0,  align_centers: &[6, 18] },
    QrVersionSpec { version: 3,  total_codewords: 70,  ec_per_block: 26, g1_blocks: 1, g1_data: 44, g2_blocks: 0, g2_data: 0,  align_centers: &[6, 22] },
    QrVersionSpec { version: 4,  total_codewords: 100, ec_per_block: 18, g1_blocks: 2, g1_data: 32, g2_blocks: 0, g2_data: 0,  align_centers: &[6, 26] },
    QrVersionSpec { version: 5,  total_codewords: 134, ec_per_block: 24, g1_blocks: 2, g1_data: 43, g2_blocks: 0, g2_data: 0,  align_centers: &[6, 30] },
    QrVersionSpec { version: 6,  total_codewords: 172, ec_per_block: 16, g1_blocks: 4, g1_data: 27, g2_blocks: 0, g2_data: 0,  align_centers: &[6, 34] },
    QrVersionSpec { version: 7,  total_codewords: 196, ec_per_block: 18, g1_blocks: 4, g1_data: 31, g2_blocks: 0, g2_data: 0,  align_centers: &[6, 22, 38] },
    QrVersionSpec { version: 8,  total_codewords: 242, ec_per_block: 22, g1_blocks: 2, g1_data: 38, g2_blocks: 2, g2_data: 39, align_centers: &[6, 24, 42] },
    QrVersionSpec { version: 9,  total_codewords: 292, ec_per_block: 22, g1_blocks: 3, g1_data: 36, g2_blocks: 2, g2_data: 37, align_centers: &[6, 26, 46] },
    QrVersionSpec { version: 10, total_codewords: 346, ec_per_block: 26, g1_blocks: 4, g1_data: 43, g2_blocks: 1, g2_data: 44, align_centers: &[6, 28, 50] },
    QrVersionSpec { version: 11, total_codewords: 404, ec_per_block: 30, g1_blocks: 1, g1_data: 50, g2_blocks: 4, g2_data: 51, align_centers: &[6, 30, 54] },
    QrVersionSpec { version: 12, total_codewords: 466, ec_per_block: 22, g1_blocks: 6, g1_data: 36, g2_blocks: 2, g2_data: 37, align_centers: &[6, 32, 58] },
];

impl QrVersionSpec {
    fn data_codewords(&self) -> usize {
        self.g1_blocks * self.g1_data + self.g2_blocks * self.g2_data
    }

    fn size(&self) -> usize {
        17 + 4 * (self.version as usize)
    }

    fn char_count_bits(&self) -> usize {
        if self.version <= 9 { 8 } else { 16 }
    }

    fn max_byte_payload(&self) -> usize {
        let total_bits = self.data_codewords() * 8;
        let overhead = 4 + self.char_count_bits();
        total_bits.saturating_sub(overhead) / 8
    }
}

fn gf_mul(mut x: u8, mut y: u8) -> u8 {
    let mut z: u8 = 0;
    for _ in 0..8 {
        if (y & 1) != 0 {
            z ^= x;
        }
        let carry = (x & 0x80) != 0;
        x <<= 1;
        if carry {
            x ^= 0x1d; // x^8 + x^4 + x^3 + x^2 + 1 (0x11d)
        }
        y >>= 1;
    }
    z
}

fn rs_generator_poly(degree: usize) -> Vec<u8> {
    let mut poly = vec![1u8];
    let mut root: u8 = 1;
    for _ in 0..degree {
        let mut next = vec![0u8; poly.len() + 1];
        for (i, &c) in poly.iter().enumerate() {
            next[i] ^= c;
            next[i + 1] ^= gf_mul(c, root);
        }
        poly = next;
        root = gf_mul(root, 2);
    }
    poly
}

fn rs_compute_remainder(data: &[u8], ec_len: usize) -> Vec<u8> {
    let gen = rs_generator_poly(ec_len);
    let mut rem = vec![0u8; ec_len];
    for &b in data {
        let factor = b ^ rem[0];
        rem.copy_within(1..ec_len, 0);
        rem[ec_len - 1] = 0;
        for i in 0..ec_len {
            rem[i] ^= gf_mul(gen[i + 1], factor);
        }
    }
    rem
}

#[derive(Debug, Clone)]
pub struct QrMatrix {
    pub version: u8,
    pub size: usize,
    pub mask: u8,
    pub modules: Vec<bool>, // row-major size * size
}

impl QrMatrix {
    pub fn get(&self, row: usize, col: usize) -> bool {
        self.modules[row * self.size + col]
    }

    pub fn encode_bytes(payload: &[u8]) -> Result<Self, String> {
        let spec = QR_SPECS_M
            .iter()
            .find(|s| payload.len() <= s.max_byte_payload())
            .ok_or_else(|| {
                format!(
                    "QR payload length {} exceeds pure-Rust v1..v12 EC-M capacity ({} bytes)",
                    payload.len(),
                    QR_SPECS_M.last().map(|s| s.max_byte_payload()).unwrap_or(0)
                )
            })?;

        // 1. Build byte-mode data bitstream
        let mut bits: Vec<bool> = Vec::with_capacity(spec.data_codewords() * 8);
        let push_bits = |buf: &mut Vec<bool>, val: u32, count: usize| {
            for i in (0..count).rev() {
                buf.push(((val >> i) & 1) != 0);
            }
        };
        // Byte mode indicator: 0100
        push_bits(&mut bits, 0b0100, 4);
        push_bits(&mut bits, payload.len() as u32, spec.char_count_bits());
        for &b in payload {
            push_bits(&mut bits, b as u32, 8);
        }
        // Terminator (up to 4 zero bits)
        let data_cap_bits = spec.data_codewords() * 8;
        let term = (data_cap_bits - bits.len()).min(4);
        push_bits(&mut bits, 0, term);
        // Align to byte boundary
        while bits.len() % 8 != 0 {
            bits.push(false);
        }
        // Pad codewords 0xEC, 0x11 alternating
        let mut data_cw: Vec<u8> = Vec::with_capacity(spec.data_codewords());
        for chunk in bits.chunks(8) {
            let mut b = 0u8;
            for &bit in chunk {
                b = (b << 1) | u8::from(bit);
            }
            data_cw.push(b);
        }
        let pad_bytes = [0xECu8, 0x11u8];
        let mut pad_idx = 0;
        while data_cw.len() < spec.data_codewords() {
            data_cw.push(pad_bytes[pad_idx % 2]);
            pad_idx += 1;
        }

        // 2. Split into blocks, compute Reed-Solomon EC codewords, and interleave
        let mut blocks: Vec<Vec<u8>> = Vec::with_capacity(spec.g1_blocks + spec.g2_blocks);
        let mut ec_blocks: Vec<Vec<u8>> = Vec::with_capacity(spec.g1_blocks + spec.g2_blocks);
        let mut cursor = 0usize;
        for _ in 0..spec.g1_blocks {
            let slice = data_cw[cursor..cursor + spec.g1_data].to_vec();
            cursor += spec.g1_data;
            ec_blocks.push(rs_compute_remainder(&slice, spec.ec_per_block));
            blocks.push(slice);
        }
        for _ in 0..spec.g2_blocks {
            let slice = data_cw[cursor..cursor + spec.g2_data].to_vec();
            cursor += spec.g2_data;
            ec_blocks.push(rs_compute_remainder(&slice, spec.ec_per_block));
            blocks.push(slice);
        }

        let max_data_len = spec.g1_data.max(spec.g2_data);
        let mut final_cw: Vec<u8> = Vec::with_capacity(spec.total_codewords);
        for i in 0..max_data_len {
            for blk in &blocks {
                if i < blk.len() {
                    final_cw.push(blk[i]);
                }
            }
        }
        for i in 0..spec.ec_per_block {
            for ec in &ec_blocks {
                final_cw.push(ec[i]);
            }
        }
        debug_assert_eq!(final_cw.len(), spec.total_codewords);

        // 3. Draw function patterns & reserve format/version areas
        let size = spec.size();
        let mut modules = vec![false; size * size];
        let mut is_func = vec![false; size * size];

        let set_func = |mods: &mut [bool], func: &mut [bool], r: usize, c: usize, dark: bool| {
            let idx = r * size + c;
            mods[idx] = dark;
            func[idx] = true;
        };

        // Finder patterns (7x7) + 1-module white separator around them
        let draw_finder = |mods: &mut [bool], func: &mut [bool], top: isize, left: isize| {
            for dr in -1..=7isize {
                for dc in -1..=7isize {
                    let rr = top + dr;
                    let cc = left + dc;
                    if rr < 0 || cc < 0 || rr >= size as isize || cc >= size as isize {
                        continue;
                    }
                    let dist = (dr - 3).abs().max((dc - 3).abs());
                    let dark = dist != 2 && dist != 4;
                    set_func(mods, func, rr as usize, cc as usize, dark);
                }
            }
        };
        draw_finder(&mut modules, &mut is_func, 0, 0);
        draw_finder(&mut modules, &mut is_func, 0, (size - 7) as isize);
        draw_finder(&mut modules, &mut is_func, (size - 7) as isize, 0);

        // Timing patterns (row 6 and col 6)
        for i in 8..(size - 8) {
            let dark = i % 2 == 0;
            if !is_func[6 * size + i] {
                set_func(&mut modules, &mut is_func, 6, i, dark);
            }
            if !is_func[i * size + 6] {
                set_func(&mut modules, &mut is_func, i, 6, dark);
            }
        }

        // Alignment patterns (v >= 2)
        for &ar in spec.align_centers {
            for &ac in spec.align_centers {
                // Skip the three corners overlapping finder patterns
                let overlaps_tl = ar <= 8 && ac <= 8;
                let overlaps_tr = ar <= 8 && ac >= size - 9;
                let overlaps_bl = ar >= size - 9 && ac <= 8;
                if overlaps_tl || overlaps_tr || overlaps_bl {
                    continue;
                }
                for dr in -2..=2isize {
                    for dc in -2..=2isize {
                        let rr = (ar as isize + dr) as usize;
                        let cc = (ac as isize + dc) as usize;
                        let dist = dr.abs().max(dc.abs());
                        let dark = dist != 1;
                        set_func(&mut modules, &mut is_func, rr, cc, dark);
                    }
                }
            }
        }

        // Dark module: (4*version + 9, 8) == (size - 8, 8)
        set_func(&mut modules, &mut is_func, size - 8, 8, true);

        // Reserve format info strips (written properly after mask selection)
        for c in 0..=8 {
            if c != 6 {
                is_func[8 * size + c] = true;
            }
        }
        for r in 0..=8 {
            if r != 6 {
                is_func[r * size + 8] = true;
            }
        }
        for c in (size - 8)..size {
            is_func[8 * size + c] = true;
        }
        for r in (size - 7)..size {
            is_func[r * size + 8] = true;
        }

        // Version info blocks (v >= 7)
        if spec.version >= 7 {
            let vbits = qr_version_bits(spec.version);
            for i in 0..18 {
                let dark = ((vbits >> i) & 1) != 0;
                let a = size - 11 + (i % 3);
                let b = i / 3;
                set_func(&mut modules, &mut is_func, a, b, dark);
                set_func(&mut modules, &mut is_func, b, a, dark);
            }
        }

        // 4. Zig-zag place codewords
        let mut bit_idx = 0usize;
        let total_bits = final_cw.len() * 8;
        let mut right = (size as isize) - 1;
        let mut upward = true;
        while right >= 1 {
            if right == 6 {
                right -= 1; // Skip vertical timing column
            }
            for step in 0..size {
                let r = if upward { size - 1 - step } else { step };
                for dc in 0..2isize {
                    let c = (right - dc) as usize;
                    let idx = r * size + c;
                    if !is_func[idx] {
                        let dark = if bit_idx < total_bits {
                            let byte = final_cw[bit_idx / 8];
                            ((byte >> (7 - (bit_idx % 8))) & 1) != 0
                        } else {
                            false // Remainder bits are 0
                        };
                        modules[idx] = dark;
                        bit_idx += 1;
                    }
                }
            }
            upward = !upward;
            right -= 2;
        }

        // 5. Evaluate all 8 masks per ISO/IEC 18004 Section 7.8.3 and pick lowest penalty
        let mut best_mask = 0u8;
        let mut best_penalty = u32::MAX;
        let mut best_modules = modules.clone();

        for mask in 0..8u8 {
            let mut candidate = modules.clone();
            for r in 0..size {
                for c in 0..size {
                    let idx = r * size + c;
                    if !is_func[idx] && qr_mask_invert(mask, r, c) {
                        candidate[idx] = !candidate[idx];
                    }
                }
            }
            qr_write_format_bits(&mut candidate, size, mask);
            let penalty = qr_penalty_score(&candidate, size);
            if penalty < best_penalty {
                best_penalty = penalty;
                best_mask = mask;
                best_modules = candidate;
            }
        }

        Ok(Self {
            version: spec.version,
            size,
            mask: best_mask,
            modules: best_modules,
        })
    }

    pub fn to_svg(&self, quiet_zone: usize) -> String {
        let total = self.size + quiet_zone * 2;
        let mut path = String::with_capacity(self.size * self.size * 4);
        for r in 0..self.size {
            let mut c = 0usize;
            while c < self.size {
                if self.get(r, c) {
                    let start = c;
                    while c < self.size && self.get(r, c) {
                        c += 1;
                    }
                    let run = c - start;
                    let x = start + quiet_zone;
                    let y = r + quiet_zone;
                    path.push_str(&format!("M{x} {y}h{run}v1h-{run}z"));
                } else {
                    c += 1;
                }
            }
        }
        format!(
            "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {total} {total}\" width=\"{px}\" height=\"{px}\" shape-rendering=\"crispEdges\" role=\"img\" aria-label=\"Trillion QR code\"><rect width=\"100%\" height=\"100%\" fill=\"#ffffff\"/><path d=\"{path}\" fill=\"#000000\"/></svg>",
            px = total * 6
        )
    }
}

fn qr_mask_invert(mask: u8, r: usize, c: usize) -> bool {
    match mask {
        0 => (r + c) % 2 == 0,
        1 => r % 2 == 0,
        2 => c % 3 == 0,
        3 => (r + c) % 3 == 0,
        4 => ((r / 2) + (c / 3)) % 2 == 0,
        5 => ((r * c) % 2) + ((r * c) % 3) == 0,
        6 => (((r * c) % 2) + ((r * c) % 3)) % 2 == 0,
        7 => (((r + c) % 2) + ((r * c) % 3)) % 2 == 0,
        _ => false,
    }
}

fn qr_format_bits_ec_m(mask: u8) -> u16 {
    // EC Level M indicator = 0b00; 5-bit data = (0b00 << 3) | (mask & 0x7)
    let data: u16 = u16::from(mask & 0x07);
    let mut rem: u16 = data << 10;
    for bit in (0..5).rev() {
        if (rem & (1 << (bit + 10))) != 0 {
            rem ^= 0x537 << bit;
        }
    }
    ((data << 10) | rem) ^ 0x5412
}

fn qr_version_bits(version: u8) -> u32 {
    let data = u32::from(version);
    let mut rem = data << 12;
    for bit in (0..6).rev() {
        if (rem & (1 << (bit + 12))) != 0 {
            rem ^= 0x1f25 << bit;
        }
    }
    (data << 12) | rem
}

fn qr_write_format_bits(modules: &mut [bool], size: usize, mask: u8) {
    let fmt = qr_format_bits_ec_m(mask);
    let bit = |i: u8| -> bool { ((fmt >> i) & 1) != 0 };

    // Copy 1: around top-left finder
    let tl_cols = [0, 1, 2, 3, 4, 5, 7, 8];
    for (idx, &c) in tl_cols.iter().enumerate() {
        modules[8 * size + c] = bit(14 - idx as u8);
    }
    let tl_rows = [7, 5, 4, 3, 2, 1, 0];
    for (idx, &r) in tl_rows.iter().enumerate() {
        modules[r * size + 8] = bit(6 - idx as u8);
    }

    // Copy 2: bottom-left vertical (bits 14..=8) + top-right horizontal (bits 7..=0)
    for i in 0..7 {
        modules[(size - 1 - i) * size + 8] = bit(14 - i as u8);
    }
    for i in 0..8 {
        modules[8 * size + (size - 8 + i)] = bit(7 - i as u8);
    }
}

fn qr_penalty_score(modules: &[bool], size: usize) -> u32 {
    let mut penalty = 0u32;

    // Rule 1: 5+ consecutive same-color modules in rows & columns
    for r in 0..size {
        let mut run_len = 1u32;
        for c in 1..size {
            if modules[r * size + c] == modules[r * size + c - 1] {
                run_len += 1;
            } else {
                if run_len >= 5 {
                    penalty += 3 + (run_len - 5);
                }
                run_len = 1;
            }
        }
        if run_len >= 5 {
            penalty += 3 + (run_len - 5);
        }
    }
    for c in 0..size {
        let mut run_len = 1u32;
        for r in 1..size {
            if modules[r * size + c] == modules[(r - 1) * size + c] {
                run_len += 1;
            } else {
                if run_len >= 5 {
                    penalty += 3 + (run_len - 5);
                }
                run_len = 1;
            }
        }
        if run_len >= 5 {
            penalty += 3 + (run_len - 5);
        }
    }

    // Rule 2: 2x2 blocks of same color
    for r in 0..(size - 1) {
        for c in 0..(size - 1) {
            let v = modules[r * size + c];
            if v == modules[r * size + c + 1]
                && v == modules[(r + 1) * size + c]
                && v == modules[(r + 1) * size + c + 1]
            {
                penalty += 3;
            }
        }
    }

    // Rule 3: Finder-like 1:1:3:1:1 with 4 light modules on either side
    const P1: [bool; 11] = [true, false, true, true, true, false, true, false, false, false, false];
    const P2: [bool; 11] = [false, false, false, false, true, false, true, true, true, false, true];
    for r in 0..size {
        for c in 0..=size.saturating_sub(11) {
            let slice = &modules[r * size + c..r * size + c + 11];
            if slice == P1 || slice == P2 {
                penalty += 40;
            }
        }
    }
    for c in 0..size {
        for r in 0..=size.saturating_sub(11) {
            let mut m1 = true;
            let mut m2 = true;
            for k in 0..11 {
                let v = modules[(r + k) * size + c];
                if v != P1[k] {
                    m1 = false;
                }
                if v != P2[k] {
                    m2 = false;
                }
            }
            if m1 || m2 {
                penalty += 40;
            }
        }
    }

    // Rule 4: Dark-module balance around 50%
    let dark = modules.iter().filter(|&&b| b).count();
    let total = size * size;
    let pct = (dark * 100) / total;
    let diff = pct.abs_diff(50) / 5;
    penalty += (diff as u32) * 10;

    penalty
}

pub(crate) fn percent_encode(input: &str) -> String {
    let mut out = String::with_capacity(input.len() + 16);
    for b in input.bytes() {
        let unreserved =
            b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~');
        if unreserved {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// **`ledger:item:036`** — Generates a real scannable ISO/IEC 18004 SVG QR code + mobile-compatible
/// deep links that open any placed item (or layer) directly on iPhone without leaking secrets in query strings.
///
/// Fragment-only zero-knowledge E2EE format (passes `signal_server.mjs` Gate H4):
/// - `universal_url`: `<base_url>/pages/screen-item?item_id=<id>[&layer=<layer>][#t=<tok>&k=<e2ee_key>&e=<origin>]`
/// - `app_deep_link`: `<scheme>://open?path=<encoded_path>[#t=<tok>&k=<e2ee_key>&e=<origin>]`
/// - `trillion_deep_link`: `<scheme>://open?item_id=<id>[&layer=<layer>][#t=<tok>&k=<e2ee_key>&e=<origin>]`
///
/// NEVER places `token` or `k` in the query string (`?token=`, `&token=`, `?k=`).
pub fn build_item_qr_svg(
    item_id: &str,
    base_url: Option<&str>,
    token: Option<&str>,
) -> Result<Value, String> {
    build_item_qr_svg_with_layer(item_id, None, base_url, token)
}

pub fn build_item_qr_svg_with_layer(
    item_id: &str,
    layer_path: Option<&str>,
    base_url: Option<&str>,
    token: Option<&str>,
) -> Result<Value, String> {
    build_item_qr_svg_with_options(item_id, layer_path, base_url, token, None, None, None)
}

pub fn build_item_qr_svg_with_options(
    item_id: &str,
    layer_path: Option<&str>,
    base_url: Option<&str>,
    token: Option<&str>,
    e2ee_key: Option<&str>,
    origin_hint: Option<&str>,
    url_scheme: Option<&str>,
) -> Result<Value, String> {
    let started = Instant::now();
    let clean_item = item_id.trim();
    if clean_item.is_empty() {
        return Err("item_id cannot be empty".to_string());
    }

    let resolved_default_origin = default_join_origin();
    let origin = base_url
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&resolved_default_origin)
        .trim_end_matches('/');

    let resolved_default_scheme = default_url_scheme();
    let scheme = url_scheme
        .map(str::trim)
        .map(|s| s.trim_end_matches(':'))
        .filter(|s| !s.is_empty())
        .unwrap_or(&resolved_default_scheme);

    // Non-secret routing query params ONLY.
    let mut qs = format!("item_id={}", percent_encode(clean_item));
    if let Some(layer) = layer_path.map(str::trim).filter(|s| !s.is_empty()) {
        qs.push_str("&layer=");
        qs.push_str(&percent_encode(layer));
    }

    // Secret capability token, E2EE key, and optional origin hint strictly in #fragment (Gate H4).
    let mut frag_parts: Vec<String> = Vec::with_capacity(3);
    if let Some(tok) = token.map(str::trim).filter(|s| !s.is_empty()) {
        frag_parts.push(format!("t={}", percent_encode(tok)));
    }
    if let Some(key) = e2ee_key.map(str::trim).filter(|s| !s.is_empty()) {
        frag_parts.push(format!("k={}", percent_encode(key)));
    }
    if let Some(orig) = origin_hint.map(str::trim).filter(|s| !s.is_empty()) {
        frag_parts.push(format!("e={}", percent_encode(orig)));
    }
    let fragment = if frag_parts.is_empty() {
        String::new()
    } else {
        format!("#{}", frag_parts.join("&"))
    };

    let workspace_path = format!("/pages/screen-item?{qs}");
    let universal_url = format!("{origin}{workspace_path}{fragment}");
    let app_deep_link = format!(
        "{scheme}://open?path={}{fragment}",
        percent_encode(&workspace_path)
    );
    let trillion_deep_link = format!("{scheme}://open?{qs}{fragment}");

    let qr = QrMatrix::encode_bytes(universal_url.as_bytes())?;
    let svg = qr.to_svg(4);
    let latency_us = started.elapsed().as_micros() as u64;

    Ok(json!({
        "ok": true,
        "ledger_item": "ledger:item:036",
        "item_id": clean_item,
        "layer_path": layer_path.map(str::trim).filter(|s| !s.is_empty()),
        "join_origin": origin,
        "url_scheme": scheme,
        "fragment_only_secrets": true,
        "deep_link": universal_url,
        "universal_url": universal_url,
        "app_deep_link": app_deep_link,
        "trillion_deep_link": trillion_deep_link,
        "workspace_path": workspace_path,
        "qr": {
            "standard": "ISO/IEC 18004",
            "version": qr.version,
            "module_count": qr.size,
            "quiet_zone": 4,
            "ec_level": "M",
            "mask": qr.mask,
        },
        "svg": svg,
        "latency_us": latency_us,
        "generated_at": now_iso_utc(),
    }))
}

// ============================================================================
// 3. V21 Remote Computer Router (Port of remote_computer_router.py)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComputerReachError {
    pub code: String,
    pub message: String,
    pub readback_row: Option<Value>,
}

impl std::fmt::Display for ComputerReachError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RegisteredComputer {
    pub computer_id: String,
    pub state: String,
    pub capabilities: Vec<String>,
    pub service_reachable: bool,
    pub lan_segment: String,
    pub mac_address: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct QueuedWakeLine {
    pub line_id: String,
    pub line_text: String,
    pub source_device_id: String,
    pub required_capability: Option<String>,
    pub queued_ms: i64,
    pub made_by: Value,
}

fn hex_to_bytes(hex_str: &str) -> Option<Vec<u8>> {
    if hex_str.len() % 2 != 0 {
        return None;
    }
    let mut out = Vec::with_capacity(hex_str.len() / 2);
    let bytes = hex_str.as_bytes();
    for pair in bytes.chunks_exact(2) {
        let hi = (pair[0] as char).to_digit(16)?;
        let lo = (pair[1] as char).to_digit(16)?;
        out.push(((hi << 4) | lo) as u8);
    }
    Some(out)
}

fn format_reason(template: &str, vars: &[(&str, &str)]) -> String {
    let mut s = template.to_string();
    for (k, v) in vars {
        s = s.replace(&format!("{{{k}}}"), v);
    }
    s
}

/// Build a standard 102-byte Wake-on-LAN magic packet (6x 0xFF + 16x 6-byte MAC).
pub fn build_wol_magic_packet(
    mac_address: &str,
    policy: &RemoteComputerReachPolicy,
) -> Result<Vec<u8>, ComputerReachError> {
    let invalid_msg = policy
        .reason_codes
        .get("invalid_mac_address")
        .cloned()
        .unwrap_or_else(|| "Invalid MAC address".to_string());

    let cleaned: String = mac_address
        .trim()
        .replace([':', '-', '.'], "")
        .to_ascii_lowercase();
    if cleaned.len() != 12 || !cleaned.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(ComputerReachError {
            code: "invalid_mac_address".to_string(),
            message: invalid_msg,
            readback_row: None,
        });
    }

    let sync = hex_to_bytes(&policy.wol_magic_packet.sync_bytes_hex).ok_or_else(|| {
        ComputerReachError {
            code: "invalid_mac_address".to_string(),
            message: invalid_msg.clone(),
            readback_row: None,
        }
    })?;
    let mac_bytes = hex_to_bytes(&cleaned).ok_or_else(|| ComputerReachError {
        code: "invalid_mac_address".to_string(),
        message: invalid_msg.clone(),
        readback_row: None,
    })?;

    let mut packet = Vec::with_capacity(policy.wol_magic_packet.expected_length_bytes);
    packet.extend_from_slice(&sync);
    for _ in 0..policy.wol_magic_packet.mac_repetitions {
        packet.extend_from_slice(&mac_bytes);
    }
    if packet.len() != policy.wol_magic_packet.expected_length_bytes {
        return Err(ComputerReachError {
            code: "invalid_mac_address".to_string(),
            message: invalid_msg,
            readback_row: None,
        });
    }
    Ok(packet)
}

#[derive(Debug, Clone)]
pub struct RemoteComputerRouter {
    pub policy: RemoteComputerReachPolicy,
    computers: BTreeMap<String, RegisteredComputer>,
    pending_wake_queues: BTreeMap<String, Vec<QueuedWakeLine>>,
    readback_rows: Vec<Value>,
    seq: u64,
}

impl RemoteComputerRouter {
    pub fn new(policy: RemoteComputerReachPolicy) -> Self {
        Self {
            policy,
            computers: BTreeMap::new(),
            pending_wake_queues: BTreeMap::new(),
            readback_rows: Vec::new(),
            seq: 0,
        }
    }

    pub fn register_computer(
        &mut self,
        computer_id: &str,
        state: &str,
        capabilities: &[String],
        service_reachable: bool,
        lan_segment: Option<&str>,
        mac_address: Option<&str>,
    ) -> Result<RegisteredComputer, String> {
        let st = state.trim().to_ascii_lowercase();
        if !self.policy.computer_states.iter().any(|s| s == &st) {
            return Err(format!("Unsupported computer state: {state}"));
        }
        let mut caps: BTreeSet<String> = BTreeSet::new();
        for c in capabilities {
            let clean = c.trim().to_ascii_lowercase();
            if !clean.is_empty() {
                caps.insert(clean);
            }
        }
        let row = RegisteredComputer {
            computer_id: computer_id.to_string(),
            state: st,
            capabilities: caps.into_iter().collect(),
            service_reachable,
            lan_segment: lan_segment
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("lan:default")
                .to_string(),
            mac_address: mac_address
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from),
        };
        self.computers.insert(computer_id.to_string(), row.clone());
        Ok(row)
    }

    fn find_wake_helper(&self, target_computer_id: &str, lan_segment: &str) -> Option<RegisteredComputer> {
        for (cid, comp) in &self.computers {
            if cid == target_computer_id {
                continue;
            }
            if comp.lan_segment == lan_segment
                && (comp.state == "awake_app_open" || comp.state == "awake_app_closed")
                && comp.service_reachable
            {
                return Some(comp.clone());
            }
        }
        None
    }

    fn record_readback(&mut self, mut row: Value) -> Value {
        self.seq += 1;
        if let Some(obj) = row.as_object_mut() {
            obj.insert("seq".to_string(), json!(self.seq));
        }
        self.readback_rows.push(row.clone());
        row
    }

    #[allow(clippy::too_many_arguments)]
    pub fn route_line(
        &mut self,
        target_computer_id: &str,
        line_text: &str,
        required_capability: Option<&str>,
        source_device_id: Option<&str>,
        made_by: Option<Value>,
        ts_ms: Option<i64>,
    ) -> Result<Value, ComputerReachError> {
        let now = ts_ms.unwrap_or_else(now_unix_ms);
        let src = source_device_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("device:mobile");
        let actor = made_by.unwrap_or_else(|| {
            json!({ "actor_id": "actor:person", "actor_kind": "person" })
        });

        let cleaned = line_text.trim();
        if cleaned.is_empty() {
            let msg = self
                .policy
                .reason_codes
                .get("empty_line_text")
                .cloned()
                .unwrap_or_else(|| "Spoken or typed line payload cannot be empty.".to_string());
            return Err(ComputerReachError {
                code: "empty_line_text".to_string(),
                message: msg,
                readback_row: None,
            });
        }

        let Some(comp) = self.computers.get(target_computer_id).cloned() else {
            let tpl = self
                .policy
                .reason_codes
                .get("unknown_computer_pin")
                .map(String::as_str)
                .unwrap_or("Requested computer '{computer_id}' is unknown.");
            let msg = format_reason(tpl, &[("computer_id", target_computer_id)]);
            let rb = self.record_readback(json!({
                "outcome": "refused",
                "code": "unknown_computer_pin",
                "target_computer_id": target_computer_id,
                "source_device_id": src,
                "message": msg,
                "ts_ms": now,
                "made_by": actor,
            }));
            return Err(ComputerReachError {
                code: "unknown_computer_pin".to_string(),
                message: msg,
                readback_row: Some(rb),
            });
        };

        let req_cap = required_capability
            .map(|c| c.trim().to_ascii_lowercase())
            .filter(|c| !c.is_empty());
        if let Some(ref cap) = req_cap {
            if !comp.capabilities.iter().any(|c| c == cap) {
                let tpl = self
                    .policy
                    .reason_codes
                    .get("missing_capability")
                    .map(String::as_str)
                    .unwrap_or("Computer '{computer_id}' cannot run capability '{capability}'.");
                let msg = format_reason(
                    tpl,
                    &[("computer_id", target_computer_id), ("capability", cap)],
                );
                let rb = self.record_readback(json!({
                    "outcome": "refused",
                    "code": "missing_capability",
                    "target_computer_id": target_computer_id,
                    "required_capability": cap,
                    "source_device_id": src,
                    "message": msg,
                    "ts_ms": now,
                    "made_by": actor,
                }));
                return Err(ComputerReachError {
                    code: "missing_capability".to_string(),
                    message: msg,
                    readback_row: Some(rb),
                });
            }
        }

        let line_id_full = sha256_hex(
            format!("{target_computer_id}|{src}|{now}|{cleaned}").as_bytes(),
        );
        let line_id = line_id_full[..16].to_string();

        // Path 1: Awake with app open or closed (background service delivery)
        if (comp.state == "awake_app_open" || comp.state == "awake_app_closed")
            && comp.service_reachable
        {
            let channel = if comp.state == "awake_app_open" {
                "foreground_app"
            } else {
                "background_service_closed_app"
            };
            return Ok(self.record_readback(json!({
                "outcome": "delivered",
                "delivery_channel": channel,
                "line_id": line_id,
                "target_computer_id": target_computer_id,
                "source_device_id": src,
                "required_capability": req_cap,
                "line_text": cleaned,
                "sent_ms": now,
                "delivered_ms": now,
                "made_by": actor,
            })));
        }

        // Path 2: Sleeping -> send Wake-on-LAN via awake LAN helper + queue line idempotently
        if comp.state == "sleeping" {
            let Some(helper) = self.find_wake_helper(target_computer_id, &comp.lan_segment) else {
                let tpl = self
                    .policy
                    .reason_codes
                    .get("no_awake_wake_helper")
                    .map(String::as_str)
                    .unwrap_or("Sleeping computer '{computer_id}' has no awake LAN helper on '{lan_segment}'.");
                let msg = format_reason(
                    tpl,
                    &[
                        ("computer_id", target_computer_id),
                        ("lan_segment", &comp.lan_segment),
                    ],
                );
                let rb = self.record_readback(json!({
                    "outcome": "refused",
                    "code": "no_awake_wake_helper",
                    "target_computer_id": target_computer_id,
                    "source_device_id": src,
                    "message": msg,
                    "ts_ms": now,
                    "made_by": actor,
                }));
                return Err(ComputerReachError {
                    code: "no_awake_wake_helper".to_string(),
                    message: msg,
                    readback_row: Some(rb),
                });
            };

            let packet = build_wol_magic_packet(
                comp.mac_address.as_deref().unwrap_or(""),
                &self.policy,
            )?;
            let packet_sha = sha256_hex(&packet);
            let queue = self
                .pending_wake_queues
                .entry(target_computer_id.to_string())
                .or_default();
            if queue.len() < self.policy.max_queued_lines_per_computer {
                queue.push(QueuedWakeLine {
                    line_id: line_id.clone(),
                    line_text: cleaned.to_string(),
                    source_device_id: src.to_string(),
                    required_capability: req_cap.clone(),
                    queued_ms: now,
                    made_by: actor.clone(),
                });
            }
            let queued_depth = queue.len();
            return Ok(self.record_readback(json!({
                "outcome": "wake_requested_and_queued",
                "delivery_channel": "wol_helper_relay",
                "line_id": line_id,
                "target_computer_id": target_computer_id,
                "wake_helper_computer_id": helper.computer_id,
                "wol_packet_bytes": packet.len(),
                "wol_packet_sha256": packet_sha,
                "wol_udp_port": self.policy.wol_magic_packet.default_udp_port,
                "queued_depth": queued_depth,
                "wake_requested_ms": now,
                "made_by": actor,
            })));
        }

        // Path 3: Offline (fail closed, never reroute)
        let tpl = self
            .policy
            .reason_codes
            .get("computer_offline_no_wake")
            .map(String::as_str)
            .unwrap_or("Computer '{computer_id}' is offline and cannot be woken.");
        let msg = format_reason(tpl, &[("computer_id", target_computer_id)]);
        let rb = self.record_readback(json!({
            "outcome": "refused",
            "code": "computer_offline_no_wake",
            "target_computer_id": target_computer_id,
            "source_device_id": src,
            "message": msg,
            "ts_ms": now,
            "made_by": actor,
        }));
        Err(ComputerReachError {
            code: "computer_offline_no_wake".to_string(),
            message: msg,
            readback_row: Some(rb),
        })
    }

    pub fn acknowledge_computer_awake(
        &mut self,
        computer_id: &str,
        new_state: Option<&str>,
        ts_ms: Option<i64>,
    ) -> Result<Vec<Value>, String> {
        let now = ts_ms.unwrap_or_else(now_unix_ms);
        let st = new_state
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "awake_app_closed".to_string());
        if !self.policy.computer_states.iter().any(|s| s == &st) {
            return Err(format!("Unsupported computer state: {st}"));
        }
        let Some(comp) = self.computers.get_mut(computer_id) else {
            return Err(format!("Unknown computer: {computer_id}"));
        };
        comp.state = st;
        comp.service_reachable = true;

        let queued = self
            .pending_wake_queues
            .remove(computer_id)
            .unwrap_or_default();
        let mut flushed = Vec::with_capacity(queued.len());
        for item in queued {
            let wake_wait_ms = (now - item.queued_ms).max(0);
            flushed.push(self.record_readback(json!({
                "outcome": "delivered_after_wake",
                "delivery_channel": "background_service_closed_app",
                "line_id": item.line_id,
                "target_computer_id": computer_id,
                "source_device_id": item.source_device_id,
                "line_text": item.line_text,
                "queued_ms": item.queued_ms,
                "delivered_ms": now,
                "wake_wait_ms": wake_wait_ms,
                "made_by": item.made_by,
            })));
        }
        Ok(flushed)
    }

    pub fn list_computers(&self) -> Vec<RegisteredComputer> {
        self.computers.values().cloned().collect()
    }

    pub fn readback_rows(&self) -> &[Value] {
        &self.readback_rows
    }
}

// ============================================================================
// 4. V22 Reply-Follow Coordinator (Port of reply_follow.py)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AttentionTouch {
    #[serde(default)]
    pub reason: Option<String>,
    #[serde(default)]
    pub companion_input_id: Option<String>,
    pub seq: u64,
    pub device: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct AttentionState {
    pub seq: u64,
    pub holder: Option<String>,
    pub touches: Vec<AttentionTouch>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OutboxLine {
    pub seq: u64,
    pub text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub surface: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OutboxState {
    pub next: u64,
    pub lines: Vec<OutboxLine>,
    pub delivered_through: u64,
}

impl Default for OutboxState {
    fn default() -> Self {
        Self {
            next: 1,
            lines: Vec::new(),
            delivered_through: 0,
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct KeyedReplyPart {
    pub key: usize,
    pub text: String,
    pub voice: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub actor: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub engine: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(alias = "turn_epoch")] // OP-W5 compatibility for previous peers.
    pub(crate) turn_number: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) turn_actor: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(crate) voice_requested: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) mute_actor: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PartDestination {
    surface: String,
    attention_seq: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlaybackAckRecord {
    pub key: usize,
    pub surface: String,
    pub attention_seq: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReplyPlaybackRecord {
    pub parts: Vec<KeyedReplyPart>,
    pub acked: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cancelled_through: Option<i64>,
    pub by: Vec<PlaybackAckRecord>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    offered: BTreeMap<usize, PartDestination>,
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    cancelled_parts: BTreeSet<usize>,
}

impl Default for ReplyPlaybackRecord {
    fn default() -> Self {
        Self {
            parts: Vec::new(),
            acked: -1,
            cancelled_through: None,
            by: Vec::new(),
            offered: BTreeMap::new(),
            cancelled_parts: BTreeSet::new(),
        }
    }
}

impl ReplyPlaybackRecord {
    fn next_key(&self) -> usize {
        let mut key = (self.acked.max(self.cancelled_through.unwrap_or(-1)) + 1) as usize;
        while self.cancelled_parts.contains(&key) { key += 1; }
        key
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct PlaybackState {
    pub replies: BTreeMap<String, ReplyPlaybackRecord>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
pub struct RemotePlayerLossState {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub away_since_ms: Option<i64>,
    #[serde(default)]
    pub ordinary_fallback_to_mac: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback_reason: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct ReplyFollowSnapshot {
    pub attention: AttentionState,
    pub outbox: OutboxState,
    pub playback: PlaybackState,
    /// Pointers only, in arrival order. Parts that were offered to any player never enter this list.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    unsent_speech: Vec<(String, usize, u64, Option<String>)>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub output_preferences: BTreeMap<String, Value>,
    /// Only previously registered players get a grace period on disconnect.
    /// Selecting a device without a player leaves ordinary speech on this Mac.
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    pub playback_surfaces: BTreeSet<String>,
    /// Tracks away-grace timestamps and ordinary-reply Mac fallback per registered
    /// remote surface so loss fallback survives service restarts.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub remote_player_loss: BTreeMap<String, RemotePlayerLossState>,
}

#[derive(Debug, Clone)]
pub struct ReplyFollowCoordinator {
    pub policy: ReplyFollowPolicy,
    pub state: ReplyFollowSnapshot,
    persist_path: Option<PathBuf>,
}

impl ReplyFollowCoordinator {
    pub fn new(policy: ReplyFollowPolicy, persist_path: Option<PathBuf>) -> Self {
        let mut state: ReplyFollowSnapshot = persist_path
            .as_deref()
            .filter(|p| p.is_file())
            .and_then(|p| fs::read_to_string(p).ok())
            .and_then(|raw| serde_json::from_str::<ReplyFollowSnapshot>(&raw).ok())
            .unwrap_or_default();
        // The previous run's turns are older than any new question this run.
        for part in state.playback.replies.values_mut().flat_map(|reply| &mut reply.parts) {
            if part.turn_number.is_some() { part.turn_number = Some(0); }
        }
        Self {
            policy,
            state,
            persist_path,
        }
    }

    fn refusal(&self, key: &str, fallback: &str) -> String {
        self.policy
            .refusals
            .get(key)
            .cloned()
            .unwrap_or_else(|| fallback.to_string())
    }

    pub fn save(&self) -> Result<(), String> {
        let Some(ref path) = self.persist_path else {
            return Ok(()); // explicitly in-memory coordinator
        };
        let failure = |e: std::io::Error| format!("Could not save reply state: {e}");
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(failure)?;
        }
        let tmp = path.with_extension("json.tmp");
        let raw = serde_json::to_string_pretty(&self.state).map_err(|e| e.to_string())?;
        if let Err(e) = fs::write(&tmp, format!("{raw}\n")).and_then(|_| fs::rename(&tmp, path)) {
            let _ = fs::remove_file(&tmp);
            return Err(failure(e));
        }
        Ok(())
    }

    pub fn snapshot(&self) -> Value {
        serde_json::to_value(&self.state).unwrap_or_else(|_| json!({}))
    }

    // --- Attention row (monotonic seq, never wall clock) ---

    pub fn touch(&mut self, surface_id: &str) -> Value {
        self.touch_with_context(surface_id, None, None)
    }

    fn is_automatic(&self, reason: Option<&str>) -> bool {
        reason.is_some_and(|why| self.policy.automatic_reasons.iter().any(|known| known == why))
    }

    fn is_chosen(&self) -> bool {
        let attention = &self.state.attention;
        attention.holder.is_some() && !self.is_automatic(attention.touches.last().and_then(|t| t.reason.as_deref()))
    }

    fn touch_with_context(&mut self, surface_id: &str, reason: Option<&str>, companion_input_id: Option<&str>) -> Value {
        let previous = self.state.attention.holder.clone();
        let is_same = || previous.as_deref() == Some(surface_id)
            && self.state.attention.touches.last().is_some_and(|t| t.companion_input_id.as_deref() == companion_input_id);
        if self.is_automatic(reason) && (self.is_chosen() || is_same()) {
            return self.holder();
        }
        // Every sentence into a microphone may add one, and the whole list is written each time.
        let extra = (self.state.attention.touches.len() + 1).saturating_sub(64);
        self.state.attention.touches.drain(..extra);
        self.state.attention.seq += 1;
        let seq = self.state.attention.seq;
        self.state.attention.holder = Some(surface_id.to_string());
        self.state.attention.touches.push(AttentionTouch {
            seq,
            device: surface_id.to_string(),
            reason: reason.map(String::from),
            companion_input_id: companion_input_id.map(String::from),
        });
        if let Err(error) = self.save() {
            self.state.attention.seq -= 1;
            self.state.attention.holder = previous;
            self.state.attention.touches.pop();
            return json!({"ok":false, "error":error});
        }
        self.holder()
    }

    pub fn holder(&self) -> Value {
        json!({
            "ok": true,
            "seq": self.state.attention.seq,
            "holder": self.state.attention.holder,
            "chosen": self.is_chosen(),
            "has_player": self.state.attention.holder.as_ref().is_some_and(|h| self.state.playback_surfaces.contains(h)),
            "reason": self.state.attention.touches.last().and_then(|t| t.reason.as_deref()),
            "companion_input_id": self.state.attention.touches.last().and_then(|t| t.companion_input_id.as_deref()),
        })
    }

    // --- Keyed playback row (mid-reply device handoff) ---

    pub fn add_part(&mut self, reply_id: &str, text: &str, voice: &str) -> Value {
        self.push_part(reply_id, KeyedReplyPart {
            text: text.to_owned(), voice: voice.to_owned(), ..Default::default()
        }, None)
    }

    fn push_part(&mut self, reply_id: &str, mut part: KeyedReplyPart, offered: Option<PartDestination>) -> Value {
        let reply = self
            .state
            .playback
            .replies
            .entry(reply_id.to_string())
            .or_default();
        let key = reply.parts.len();
        part.key = key;
        reply.parts.push(part);
        if let Some(offered) = offered { reply.offered.insert(key, offered); }
        if let Err(error) = self.save() {
            let replies = &mut self.state.playback.replies;
            if key == 0 { replies.remove(reply_id); }
            else if let Some(reply) = replies.get_mut(reply_id) { reply.parts.pop(); reply.offered.remove(&key); }
            return json!({"ok":false, "error":error});
        }
        json!({ "ok": true, "key": key })
    }

    fn cancel_part(&mut self, id: &str, key: usize) -> bool {
        let Some(reply) = self.state.playback.replies.get_mut(id) else { return false };
        if !reply.cancelled_parts.insert(key) { return true; }
        let part = std::mem::replace(&mut reply.parts[key], KeyedReplyPart { key, ..Default::default() });
        let offered = reply.offered.remove(&key);
        let pending = self.state.unsent_speech.iter().position(|(reply, k, _, _)| reply == id && *k == key)
            .map(|i| (i, self.state.unsent_speech.remove(i)));
        if self.save().is_ok() { return true; }
        let reply = self.state.playback.replies.get_mut(id).unwrap();
        reply.cancelled_parts.remove(&key);
        reply.parts[key] = part;
        if let Some(offered) = offered { reply.offered.insert(key, offered); }
        if let Some((i, pending)) = pending { self.state.unsent_speech.insert(i, pending); }
        false
    }

    pub fn next_part(&self, reply_id: &str, surface_id: Option<&str>) -> Value {
        let Some(reply) = self.state.playback.replies.get(reply_id) else {
            return json!({
                "ok": false,
                "reason": self.refusal("no_such_reply", "no such reply"),
            });
        };
        if let Some(surface) = surface_id {
            if self.policy.require_holder_match_for_play {
                if let Some(ref holder) = self.state.attention.holder {
                    if holder != surface {
                        return json!({
                            "ok": false,
                            "reason": self.refusal("not_attention_holder", "surface does not hold current attention"),
                            "holder": holder,
                            "surface": surface,
                        });
                    }
                }
            }
        }
        let next_idx = reply.next_key();
        let part = reply.parts.get(next_idx).filter(|part| part.actor.is_none()
            || (surface_id.is_some() && surface_id == self.state.attention.holder.as_deref()
                && !reply.offered.contains_key(&next_idx)));
        json!({
            "ok": true,
            "acked": reply.acked,
            "holder": self.state.attention.holder,
            "seq": self.state.attention.seq,
            "part": part,
        })
    }

    pub fn ack_part(&mut self, reply_id: &str, key: i64, surface_id: &str) -> Value {
        if !self.state.playback.replies.contains_key(reply_id) {
            return json!({
                "ok": false,
                "reason": self.refusal("no_such_reply", "no such reply"),
            });
        }
        if self.policy.require_holder_match_for_play {
            if let Some(ref holder) = self.state.attention.holder {
                if holder != surface_id {
                    return json!({
                        "ok": false,
                        "reason": self.refusal("not_attention_holder", "surface does not hold current attention"),
                        "holder": holder,
                        "surface": surface_id,
                    });
                }
            }
        }
        let reason_no_part = self.refusal("no_such_part", "no such part");
        let reason_played = self.refusal("already_played", "already played");
        let reason_ooo = self.refusal("out_of_order", "out of order");
        let attention_seq = self.state.attention.seq;

        let reply = self
            .state
            .playback
            .replies
            .get_mut(reply_id)
            .expect("checked contains_key");
        if key < 0 || (key as usize) >= reply.parts.len() {
            return json!({ "ok": false, "reason": reason_no_part, "key": key });
        }
        if key <= reply.acked {
            return json!({ "ok": false, "reason": reason_played, "key": key, "acked": reply.acked });
        }
        if key as usize != reply.next_key() {
            return json!({ "ok": false, "reason": reason_ooo, "key": key, "acked": reply.acked });
        }
        let part = &reply.parts[key as usize];
        if part.actor.is_some() && !reply.offered.get(&(key as usize)).is_some_and(|offered| {
            offered.surface == surface_id && offered.attention_seq == attention_seq
        }) {
            return json!({"ok":false,"reason":"part was not sent to this surface"});
        }
        let (actor, engine) = (part.actor.clone(), part.engine.clone());
        let previous = reply.acked;
        reply.acked = key;
        reply.by.push(PlaybackAckRecord {
            key: key as usize,
            surface: surface_id.to_string(),
            attention_seq,
        });
        if let Err(error) = self.save() {
            if let Some(reply) = self.state.playback.replies.get_mut(reply_id) {
                reply.acked = previous;
                reply.by.pop();
            }
            return json!({"ok":false, "error":error});
        }
        let mut result = json!({ "ok": true, "key": key, "acked": key, "surface": surface_id });
        if let Some(actor) = actor { result["actor"] = json!(actor); }
        if let Some(engine) = engine { result["engine"] = json!(engine); }
        result
    }

    // --- Offline line outbox ---

    pub fn keep_offline_line(&mut self, text: &str, origin_surface: Option<&str>) -> Value {
        let seq = self.state.outbox.next;
        self.state.outbox.next += 1;
        self.state.outbox.lines.push(OutboxLine {
            seq,
            text: text.to_string(),
            surface: origin_surface.map(String::from),
        });
        if let Err(error) = self.save() {
            self.state.outbox.lines.pop();
            self.state.outbox.next = seq;
            return json!({"ok":false, "error":error});
        }
        json!({ "ok": true, "seq": seq })
    }

    pub fn deliver_on_wake(&mut self) -> Value {
        let through = self.state.outbox.delivered_through;
        let mut due: Vec<OutboxLine> = self
            .state
            .outbox
            .lines
            .iter()
            .filter(|line| line.seq > through)
            .cloned()
            .collect();
        due.sort_by_key(|line| line.seq);
        if let Some(last) = due.last() {
            self.state.outbox.delivered_through = last.seq;
            if let Err(error) = self.save() {
                self.state.outbox.delivered_through = through;
                return json!({"ok":false, "error":error});
            }
        }
        json!({
            "ok": true,
            "delivered": due,
            "delivered_through": self.state.outbox.delivered_through,
        })
    }
}

// ============================================================================
// 5. Canonical Multi-Device Layer-Row Sync (ledger:item:072)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LayerDeltaAuditRow {
    pub sync_rev: u64,
    pub op: String,
    pub origin_surface: String,
    pub made_by: String,
    pub target_id: String,
    pub layer_path: String,
    pub at: String,
}

fn item_id_of(item: &Value) -> String {
    item.get("id")
        .or_else(|| item.get("item_id"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string()
}

fn item_layer_of(item: &Value) -> String {
    item.get("layer_path")
        .or_else(|| item.get("layer"))
        .and_then(|v| v.as_str())
        .unwrap_or("/workspace/default")
        .to_string()
}

fn item_priority_score(item: &Value, active_layer: &str) -> (u8, u8, u8, i64) {
    let urgent = u8::from(
        item.get("urgent").and_then(|v| v.as_bool()).unwrap_or(false)
            || item.get("needs_approval").and_then(|v| v.as_bool()).unwrap_or(false)
            || item.get("flagged").and_then(|v| v.as_bool()).unwrap_or(false)
            || item.get("status").and_then(|v| v.as_str()) == Some("approval_needed"),
    );
    let on_active = u8::from(item_layer_of(item) == active_layer);
    let pinned = u8::from(item.get("pinned").and_then(|v| v.as_bool()).unwrap_or(false));
    let rev = item
        .get("sync_rev")
        .or_else(|| item.get("updated_ms"))
        .and_then(|v| v.as_i64())
        .unwrap_or(0);
    (urgent, on_active, pinned, rev)
}

fn project_item_for_card(item: &Value, base_url: &str, surface: &str) -> Value {
    let id = item_id_of(item);
    let layer = item_layer_of(item);
    let title = item
        .get("title")
        .or_else(|| item.get("label"))
        .or_else(|| item.get("name"))
        .and_then(|v| v.as_str())
        .unwrap_or(&id);
    let summary = item
        .get("summary")
        .or_else(|| item.get("text"))
        .or_else(|| item.get("body"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let kind = item
        .get("kind")
        .or_else(|| item.get("type"))
        .and_then(|v| v.as_str())
        .unwrap_or("card");
    let status = item
        .get("status")
        .and_then(|v| v.as_str())
        .unwrap_or("active");
    let flagged = item.get("flagged").and_then(|v| v.as_bool()).unwrap_or(false)
        || item.get("needs_approval").and_then(|v| v.as_bool()).unwrap_or(false)
        || status == "approval_needed";
    let actions = item
        .get("actions")
        .cloned()
        .unwrap_or_else(|| json!([]));
    let workspace_path = format!(
        "/pages/screen-item?item_id={}&layer={}",
        percent_encode(&id),
        percent_encode(&layer)
    );
    let deep_link = format!("{}{}", base_url.trim_end_matches('/'), workspace_path);

    let mut card = json!({
        "item_id": id,
        "layer_path": layer,
        "title": title,
        "kind": kind,
        "summary": summary,
        "status": status,
        "flagged": flagged,
        "actions": actions,
        "sync_rev": item.get("sync_rev").and_then(|v| v.as_u64()).unwrap_or(0),
        "made_by": item.get("made_by").cloned().unwrap_or_else(|| json!("actor:local")),
        "deep_link": deep_link,
        "workspace_path": workspace_path,
    });
    if surface == "phone" {
        if let Some(obj) = card.as_object_mut() {
            obj.insert("touch_target_min_pt".to_string(), json!(44));
        }
    } else if surface == "watch" {
        if let Some(obj) = card.as_object_mut() {
            // Keep glance summaries compact for Watch face legibility
            let glance: String = summary.chars().take(96).collect();
            obj.insert("summary".to_string(), json!(glance));
        }
    }
    card
}

/// **`ledger:item:072`** — Builds a canonical Mac / Phone / Watch layer-row sync snapshot
/// driven 100% by `device-mirrors-and-sync.json` (`multi_device_layer_sync_policy`) with zero
/// pixel streaming required.
pub fn canonical_layer_sync_snapshot(
    surface: &str,
    layers: &[Value],
    items: &[Value],
    active_layer: &str,
    sync_rev: u64,
    since_rev: Option<u64>,
    base_url: Option<&str>,
    policy: &MultiDeviceLayerSyncPolicy,
) -> Result<Value, String> {
    let norm_surface = surface.trim().to_ascii_lowercase();
    if !policy
        .surfaces
        .iter()
        .any(|s| s.eq_ignore_ascii_case(&norm_surface))
    {
        return Err(format!(
            "Unsupported device surface '{}'; allowed surfaces: {:?}",
            surface, policy.surfaces
        ));
    }

    let default_origin = default_join_origin();
    let origin = base_url
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&default_origin);

    let filtered_items: Vec<&Value> = match since_rev {
        Some(min_rev) => items
            .iter()
            .filter(|it| it.get("sync_rev").and_then(|v| v.as_u64()).unwrap_or(sync_rev) > min_rev)
            .collect(),
        None => items.iter().collect(),
    };

    let (layout, projected_items, truncated_count) = match norm_surface.as_str() {
        "mac" => (
            "spatial-canvas".to_string(),
            filtered_items.into_iter().cloned().collect::<Vec<Value>>(),
            0usize,
        ),
        "phone" => {
            let mut sorted = filtered_items;
            sorted.sort_by(|a, b| {
                item_priority_score(b, active_layer).cmp(&item_priority_score(a, active_layer))
            });
            let cards = sorted
                .into_iter()
                .map(|it| project_item_for_card(it, origin, "phone"))
                .collect::<Vec<Value>>();
            (policy.phone_layout.clone(), cards, 0usize)
        }
        "watch" => {
            let mut sorted = filtered_items;
            sorted.sort_by(|a, b| {
                item_priority_score(b, active_layer).cmp(&item_priority_score(a, active_layer))
            });
            let total = sorted.len();
            let cap = policy.watch_max_cards;
            let truncated = total.saturating_sub(cap);
            let cards = sorted
                .into_iter()
                .take(cap)
                .map(|it| project_item_for_card(it, origin, "watch"))
                .collect::<Vec<Value>>();
            ("glance-cards".to_string(), cards, truncated)
        }
        _ => (
            policy.phone_layout.clone(),
            filtered_items
                .into_iter()
                .map(|it| project_item_for_card(it, origin, &norm_surface))
                .collect::<Vec<Value>>(),
            0usize,
        ),
    };

    Ok(json!({
        "ok": true,
        "ledger_item": "ledger:item:072",
        "surface": norm_surface,
        "supported_surfaces": policy.surfaces,
        "transport_mode": policy.transport_mode,
        "pixel_stream_fallback": policy.pixel_stream_fallback,
        "pixel_stream_required": false,
        "layout": layout,
        "watch_max_cards": policy.watch_max_cards,
        "phone_layout": policy.phone_layout,
        "active_layer": active_layer,
        "sync_rev": sync_rev,
        "since_rev": since_rev,
        "layers": layers,
        "cards": projected_items,
        "card_count": projected_items.len(),
        "total_available": projected_items.len() + truncated_count,
        "truncated_count": truncated_count,
        "synced_at": now_iso_utc(),
    }))
}

/// **`ledger:item:072`** — Applies a canonical layer/item delta mutation from any surface
/// (`mac`, `phone`, `watch`) in pure Rust, preserving layer rows and recording an `origin_audit`
/// entry (`remote_layer_placement_policy`).
pub fn apply_device_layer_delta(
    delta: &Map<String, Value>,
    items: &mut Vec<Value>,
    layers: &mut Vec<Value>,
    active_layer: &mut String,
    sync_rev: &mut u64,
    audit_log: &mut Vec<LayerDeltaAuditRow>,
    policy: &DeviceMirrorsAndSyncPolicy,
) -> Result<Value, String> {
    let origin_surface = delta
        .get("surface")
        .or_else(|| delta.get("origin_surface"))
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "delta requires surface (mac|phone|watch)".to_string())?;

    if !policy
        .multi_device_layer_sync_policy
        .surfaces
        .iter()
        .any(|s| s.eq_ignore_ascii_case(&origin_surface))
    {
        return Err(format!(
            "Unsupported origin surface '{origin_surface}'; allowed: {:?}",
            policy.multi_device_layer_sync_policy.surfaces
        ));
    }

    let op = delta
        .get("op")
        .or_else(|| delta.get("action"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "delta requires op (upsert_item|remove_item|activate_layer|ack_item)".to_string())?;

    let made_by = delta
        .get("made_by")
        .or_else(|| delta.get("actor_id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("actor:person")
        .to_string();

    *sync_rev += 1;
    let rev = *sync_rev;
    let now_str = now_iso_utc();
    let now_ms = now_unix_ms();

    let (target_id, layer_path, applied_item) = match op {
        "upsert_item" => {
            let mut item = delta
                .get("item")
                .cloned()
                .ok_or_else(|| "upsert_item requires item object".to_string())?;
            let obj = item
                .as_object_mut()
                .ok_or_else(|| "item must be a JSON object".to_string())?;
            let id = obj
                .get("id")
                .or_else(|| obj.get("item_id"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| format!("item:{rev:06}"));
            let lp = obj
                .get("layer_path")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| active_layer.clone());
            obj.insert("id".to_string(), json!(id));
            obj.insert("layer_path".to_string(), json!(lp));
            obj.insert("sync_rev".to_string(), json!(rev));
            obj.insert("updated_ms".to_string(), json!(now_ms));
            obj.insert("origin_surface".to_string(), json!(origin_surface));
            obj.entry("made_by".to_string())
                .or_insert_with(|| json!(made_by));

            items.retain(|it| item_id_of(it) != id);
            items.push(item.clone());
            ensure_layer_row(layers, &lp, &made_by);
            (id, lp, Some(item))
        }
        "remove_item" => {
            let id = delta
                .get("item_id")
                .or_else(|| delta.get("id"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "remove_item requires item_id".to_string())?
                .to_string();
            let prev = items
                .iter()
                .position(|it| item_id_of(it) == id)
                .map(|idx| items.remove(idx));
            let lp = prev
                .as_ref()
                .map(item_layer_of)
                .unwrap_or_else(|| active_layer.clone());
            (id, lp, prev)
        }
        "activate_layer" => {
            let lp = delta
                .get("layer_path")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "activate_layer requires layer_path".to_string())?
                .to_string();
            *active_layer = lp.clone();
            ensure_layer_row(layers, &lp, &made_by);
            (lp.clone(), lp, None)
        }
        "ack_item" => {
            let id = delta
                .get("item_id")
                .or_else(|| delta.get("id"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "ack_item requires item_id".to_string())?
                .to_string();
            let status = delta
                .get("status")
                .and_then(|v| v.as_str())
                .unwrap_or("acknowledged");
            let mut found = None;
            for it in items.iter_mut() {
                if item_id_of(it) == id {
                    if let Some(obj) = it.as_object_mut() {
                        obj.insert("status".to_string(), json!(status));
                        obj.insert("flagged".to_string(), json!(false));
                        obj.insert("needs_approval".to_string(), json!(false));
                        obj.insert("sync_rev".to_string(), json!(rev));
                        obj.insert("updated_ms".to_string(), json!(now_ms));
                        obj.insert("acked_on_surface".to_string(), json!(origin_surface));
                    }
                    found = Some(it.clone());
                    break;
                }
            }
            let lp = found
                .as_ref()
                .map(item_layer_of)
                .unwrap_or_else(|| active_layer.clone());
            (id, lp, found)
        }
        other => {
            *sync_rev -= 1;
            return Err(format!("Unsupported delta op: {other}"));
        }
    };

    let audit = if policy.remote_layer_placement_policy.origin_audit {
        let row = LayerDeltaAuditRow {
            sync_rev: rev,
            op: op.to_string(),
            origin_surface: origin_surface.clone(),
            made_by: made_by.clone(),
            target_id: target_id.clone(),
            layer_path: layer_path.clone(),
            at: now_str,
        };
        audit_log.push(row.clone());
        if audit_log.len() > 256 {
            audit_log.remove(0);
        }
        Some(row)
    } else {
        None
    };

    Ok(json!({
        "ok": true,
        "ledger_item": "ledger:item:072",
        "op": op,
        "origin_surface": origin_surface,
        "transport": policy.remote_layer_placement_policy.transport,
        "preserves_layer_rows": policy.remote_layer_placement_policy.preserves_layer_rows,
        "sync_rev": rev,
        "active_layer": active_layer,
        "target_id": target_id,
        "layer_path": layer_path,
        "item": applied_item,
        "origin_audit": audit,
    }))
}

fn ensure_layer_row(layers: &mut Vec<Value>, layer_path: &str, made_by: &str) {
    let exists = layers
        .iter()
        .any(|l| l.get("path").and_then(|v| v.as_str()) == Some(layer_path));
    if !exists {
        layers.push(json!({
            "path": layer_path,
            "name": layer_path.rsplit('/').next().unwrap_or(layer_path),
            "visible": true,
            "made_by": made_by,
        }));
    }
}

// ============================================================================
// 6. Watch Haptic Feel Moments (ledger:item:084)
//    1:1 parity with device-mirrors-and-sync.json + WatchFeel.swift + FeelPlayer.swift
// ============================================================================

#[derive(Debug, Default, Clone)]
pub struct WatchHapticDebounceState {
    last_played_by_feel_ms: BTreeMap<String, i64>,
}

fn value_as_match_str(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Bool(b) => b.to_string(),
        Value::Number(n) => n.to_string(),
        Value::Null => String::new(),
        other => other.to_string(),
    }
}

/// **`ledger:item:084`** — Matches `event_kind` + `urgency` against `device-mirrors-and-sync.json`
/// `watch_haptic_feel_moments` using exact `trillion-apps/ios/Watch/WatchFeel.swift` rules,
/// enforcing `repeat_gap_ms` (1500 ms) per-feel debounce and emitting both raw policy fields
/// (`type`, `intensity`, `sharpness`, `duration_ms`) and `FeelPlayer.swift` fields (`at`, `duration`).
pub fn build_watch_haptic_payload(
    event_kind: &str,
    urgency: &str,
    extra_fields: Option<&BTreeMap<String, String>>,
    now_ms: i64,
    debounce: &mut WatchHapticDebounceState,
    policy: &WatchHapticFeelMomentsPolicy,
) -> Result<Value, String> {
    let mut event_map: BTreeMap<String, String> = BTreeMap::new();
    if let Some(extra) = extra_fields {
        for (k, v) in extra {
            event_map.insert(k.clone(), v.clone());
        }
    }
    event_map.insert("event_kind".to_string(), event_kind.trim().to_string());
    if !urgency.trim().is_empty() {
        event_map.insert("urgency".to_string(), urgency.trim().to_string());
    }

    // Match using exact WatchFeel.swift:54-61 predicate
    let matched = policy.moments.iter().find(|row| {
        if row.on.typed.is_some() {
            return false;
        }
        if row.on.event_kind != event_map.get("event_kind").map(String::as_str).unwrap_or("") {
            return false;
        }
        let match_ok = row.on.r#match.iter().all(|(k, want)| {
            event_map.get(k).map(String::as_str) == Some(value_as_match_str(want).as_str())
        });
        let prefix_ok = row.on.starts_with.iter().all(|(k, want)| {
            let prefix = value_as_match_str(want);
            event_map
                .get(k)
                .map(|actual| actual.starts_with(&prefix))
                .unwrap_or(false)
        });
        match_ok && prefix_ok
    });

    let Some(moment) = matched else {
        return Err(format!(
            "No watch haptic moment matches event_kind='{}' urgency='{}'",
            event_kind, urgency
        ));
    };

    let gap_ms = policy.repeat_gap_ms as i64;
    if let Some(&last_ms) = debounce.last_played_by_feel_ms.get(&moment.feel) {
        let elapsed = now_ms - last_ms;
        if elapsed >= 0 && elapsed < gap_ms {
            return Ok(json!({
                "ok": true,
                "ledger_item": "ledger:item:084",
                "dispatched": false,
                "debounced": true,
                "reason": "repeat_gap_ms",
                "repeat_gap_ms": policy.repeat_gap_ms,
                "elapsed_ms": elapsed,
                "retry_after_ms": gap_ms - elapsed,
                "moment_id": moment.id,
                "feel": moment.feel,
                "contract_source": policy.contract_source,
            }));
        }
    }

    debounce
        .last_played_by_feel_ms
        .insert(moment.feel.clone(), now_ms);

    // Build events carrying BOTH device-mirrors-and-sync.json fields AND FeelPlayer.swift fields
    // (`at` in seconds is mandatory in FeelPlayer.swift:49; `duration` in seconds is optional).
    let mut cursor_s = 0.0_f64;
    let mut events_json: Vec<Value> = Vec::with_capacity(moment.haptic.events.len());
    for (idx, ev) in moment.haptic.events.iter().enumerate() {
        let intensity = ev.intensity.clamp(0.0, 1.0);
        let sharpness = ev.sharpness.clamp(0.0, 1.0);
        let duration_s = (ev.duration_ms as f64) / 1000.0;
        let at_s = (cursor_s * 1000.0).round() / 1000.0;
        events_json.push(json!({
            "type": ev.haptic_type,
            "intensity": intensity,
            "sharpness": sharpness,
            "duration_ms": ev.duration_ms,
            // FeelPlayer.swift contract keys:
            "at": at_s,
            "duration": duration_s,
        }));
        if idx + 1 < moment.haptic.events.len() {
            cursor_s += duration_s + 0.04;
        }
    }

    let feel_player_body = json!({
        "moment": moment.id,
        "feel": moment.feel,
        "events": events_json,
    });

    Ok(json!({
        "ok": true,
        "ledger_item": "ledger:item:084",
        "dispatched": true,
        "debounced": false,
        "moment_id": moment.id,
        "feel": moment.feel,
        "event_kind": event_kind.trim(),
        "urgency": urgency.trim(),
        "repeat_gap_ms": policy.repeat_gap_ms,
        "contract_source": policy.contract_source,
        "haptic": {
            "events": events_json,
        },
        "feel_player_body": feel_player_body,
        "dispatched_at_ms": now_ms,
    }))
}

// ============================================================================
// 7. Zero-Config iPhone Mirroring Target Spec
// ============================================================================

/// Returns the zero-config window-targeting & scale/orientation specification for macOS
/// `"iPhone Mirroring"` (`com.apple.ScreenContinuity`) honoring `iphone_mirror_item_policy`
/// from `device-mirrors-and-sync.json`, guaranteeing zero Display 1 focus steal.
pub fn iphone_mirror_target_spec(
    requested_orientation: Option<&str>,
    requested_scale: Option<f64>,
    layer_path: Option<&str>,
    policy: &DeviceMirrorsAndSyncPolicy,
) -> Result<Value, String> {
    let mirror = &policy.iphone_mirror_item_policy;
    let bounds = &policy.mac_window_mirror_policy;

    let orientation = requested_orientation
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            mirror
                .orientations
                .first()
                .cloned()
                .unwrap_or_else(|| "portrait".to_string())
        });

    if !mirror
        .orientations
        .iter()
        .any(|o| o.eq_ignore_ascii_case(&orientation))
    {
        return Err(format!(
            "Unsupported iPhone Mirroring orientation '{}'; allowed: {:?}",
            orientation, mirror.orientations
        ));
    }

    let raw_scale = requested_scale.unwrap_or(mirror.default_scale);
    if !raw_scale.is_finite() || raw_scale <= 0.0 {
        return Err("scale must be a positive finite number".to_string());
    }
    let scale = raw_scale.clamp(bounds.min_scale, bounds.max_scale);
    let target_layer = layer_path
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("/workspace/default");

    let (aspect_w, aspect_h) = if orientation == "landscape" {
        (19.5_f64, 9.0_f64)
    } else {
        (9.0_f64, 19.5_f64)
    };

    Ok(json!({
        "ok": true,
        "transport": mirror.transport,
        "app_name": IPHONE_MIRRORING_APP_NAME,
        "bundle_id": IPHONE_MIRRORING_BUNDLE_ID,
        "orientation": orientation,
        "allowed_orientations": mirror.orientations,
        "scale": scale,
        "default_scale": mirror.default_scale,
        "min_scale": bounds.min_scale,
        "max_scale": bounds.max_scale,
        "aspect_ratio": { "width": aspect_w, "height": aspect_h },
        "global_input": mirror.global_input,
        "steal_display_1_focus": false,
        "window_match": {
            "owner_names": [IPHONE_MIRRORING_APP_NAME],
            "bundle_ids": [IPHONE_MIRRORING_BUNDLE_ID],
            "require_frontmost": false,
            "ax_scoped_input": true,
            "capture_fps": bounds.capture_fps,
        },
        "placed_item_template": {
            "id": "mirror:iphone-mirroring",
            "kind": "iphone_mirror",
            "title": IPHONE_MIRRORING_APP_NAME,
            "layer_path": target_layer,
            "transport": mirror.transport,
            "orientation": orientation,
            "scale": scale,
            "global_input": mirror.global_input,
            "steal_display_1_focus": false,
        },
    }))
}

// ============================================================================
// 8. Thread-Safe DeviceSyncStore + Service HTTP / Socket Handlers
// ============================================================================

#[derive(Debug, Clone)]
struct WatchPairCodeRecord {
    room_id: String,
    room_url: String,
    e2ee_key: String,
    join_origin: String,
    watch_room_token: String,
    expires_at_ms: i64,
    consumed: bool,
    revoked: bool,
}

#[derive(Debug, Clone)]
struct WatchRoomTokenRecord {
    room_id: String,
    room_url: String,
    join_origin: String,
    device_name: Option<String>,
    minted_at_ms: i64,
    redeemed_at_ms: Option<i64>,
    revoked: bool,
}

fn watch_random_bytes(len: usize) -> Vec<u8> {
    use std::io::Read;
    use std::sync::atomic::{AtomicU64, Ordering};
    static WATCH_SEQ: AtomicU64 = AtomicU64::new(1);
    let mut buf = vec![0u8; len];
    if let Ok(mut f) = fs::File::open("/dev/urandom") {
        if f.read_exact(&mut buf).is_ok() {
            return buf;
        }
    }
    let mut s = (now_unix_ms() as u64)
        ^ ((std::process::id() as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15))
        ^ WATCH_SEQ.fetch_add(1, Ordering::Relaxed);
    for b in buf.iter_mut() {
        s = s.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        *b = (s >> 33) as u8;
    }
    buf
}

fn generate_watch_pair_code() -> String {
    const ALPHABET: &[u8] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    let bytes = watch_random_bytes(6);
    bytes
        .into_iter()
        .map(|b| ALPHABET[(b as usize) % ALPHABET.len()] as char)
        .collect()
}

fn generate_watch_room_token() -> String {
    let bytes = watch_random_bytes(16);
    let mut hex = String::with_capacity(36);
    hex.push_str("wrt_");
    for b in bytes {
        hex.push_str(&format!("{b:02x}"));
    }
    hex
}

#[derive(Debug, Clone, Copy)]
struct AwayTimer {
    since: Instant,
    prior_elapsed: Duration,
}

impl AwayTimer {
    fn now(now: Instant) -> Self {
        Self {
            since: now,
            prior_elapsed: Duration::ZERO,
        }
    }

    fn with_prior(now: Instant, prior_elapsed: Duration) -> Self {
        Self {
            since: now,
            prior_elapsed,
        }
    }

    fn elapsed(&self, now: Instant) -> Duration {
        self.prior_elapsed
            .saturating_add(now.saturating_duration_since(self.since))
    }
}

#[derive(Debug)]
struct EphemeralPlayback {
    destination: PartDestination,
    actor: Option<String>,
    engine: Option<String>,
    expires: Instant,
}

struct DeviceSyncInner {
    sinks: crate::output_router::OutputRouter,
    output_policy: crate::output_router::OutputRoutingPolicy,
    router: RemoteComputerRouter,
    reply_follow: ReplyFollowCoordinator,
    watch_debounce: WatchHapticDebounceState,
    sync_rev: u64,
    audit_log: Vec<LayerDeltaAuditRow>,
    iphone_mirror_binding: Option<Value>,
    watch_pair_codes: BTreeMap<String, WatchPairCodeRecord>,
    watch_room_tokens: BTreeMap<String, WatchRoomTokenRecord>,
    revoked_watch_rooms: BTreeSet<String>,
    remote_away_since: BTreeMap<String, AwayTimer>,
    disconnected_surfaces: BTreeSet<String>,
    remote_loss_grace: Duration,
    fallback_notice_pending: bool,
    ephemeral_playback: BTreeMap<String, EphemeralPlayback>,
}

impl DeviceSyncInner {
    fn is_remote_surface_connected_at(&self, surface_id: &str, now: Instant) -> bool {
        !self.disconnected_surfaces.contains(surface_id)
            && self.sinks.has_live_speech_sink_at(surface_id, now)
    }

    fn mark_surface_away_locked(&mut self, surface: &str, now: Instant, now_ms: i64) {
        if surface == self.sinks.this_mac()
            || !self.reply_follow.state.playback_surfaces.contains(surface)
        {
            return;
        }
        self.remote_away_since
            .entry(surface.to_owned())
            .or_insert_with(|| AwayTimer::now(now));
        let entry = self
            .reply_follow
            .state
            .remote_player_loss
            .entry(surface.to_owned())
            .or_default();
        if entry.away_since_ms.is_none() {
            entry.away_since_ms = Some(now_ms);
            let _ = self.reply_follow.save();
        }
    }

    fn clear_surface_away_locked(&mut self, surface: &str) -> bool {
        self.disconnected_surfaces.remove(surface);
        self.remote_away_since.remove(surface);
        let removed = self.reply_follow.state.remote_player_loss.remove(surface);
        let was_fallback = removed.as_ref().is_some_and(|l| l.ordinary_fallback_to_mac);
        if self.reply_follow.state.attention.holder.as_deref() == Some(surface) {
            self.fallback_notice_pending = false;
        }
        if removed.is_some() {
            let _ = self.reply_follow.save();
        }
        was_fallback
    }

    /// Reconcile expired leases and remote-player away timers for the current holder.
    /// Returns `true` when ordinary-reply Mac fallback transitions from inactive -> active.
    fn reconcile_remote_loss(&mut self) -> bool {
        let now = Instant::now();
        let now_ms = now_unix_ms();
        let expired = self.sinks.expire_and_report_speech_surfaces(now);
        let mac = self.sinks.this_mac().to_owned();
        let mut need_save = false;

        for (surface, expired_at) in expired {
            if surface == mac || !self.reply_follow.state.playback_surfaces.contains(&surface) {
                continue;
            }
            if !self.sinks.has_live_speech_sink_at(&surface, now) {
                let expired_timer = AwayTimer::now(expired_at);
                let elapsed_ms = now.saturating_duration_since(expired_at).as_millis() as i64;
                let since_ms = now_ms.saturating_sub(elapsed_ms);
                self.remote_away_since
                    .entry(surface.clone())
                    .and_modify(|existing| {
                        if expired_timer.elapsed(now) > existing.elapsed(now) {
                            *existing = expired_timer;
                        }
                    })
                    .or_insert(expired_timer);
                let entry = self
                    .reply_follow
                    .state
                    .remote_player_loss
                    .entry(surface)
                    .or_default();
                if entry.away_since_ms.is_none_or(|prev| since_ms < prev) {
                    entry.away_since_ms = Some(since_ms);
                    need_save = true;
                }
            }
        }

        let Some(holder) = self.reply_follow.state.attention.holder.clone() else {
            if need_save {
                let _ = self.reply_follow.save();
            }
            return false;
        };
        if holder == mac || !self.reply_follow.state.playback_surfaces.contains(&holder) {
            if need_save {
                let _ = self.reply_follow.save();
            }
            return false;
        }

        if self.is_remote_surface_connected_at(&holder, now) {
            self.remote_away_since.remove(&holder);
            if self
                .reply_follow
                .state
                .remote_player_loss
                .remove(&holder)
                .is_some()
            {
                need_save = true;
            }
            self.fallback_notice_pending = false;
            if need_save {
                let _ = self.reply_follow.save();
            }
            return false;
        }

        let away_timer = *self
            .remote_away_since
            .entry(holder.clone())
            .or_insert_with(|| AwayTimer::now(now));
        let already_fallback = self
            .reply_follow
            .state
            .remote_player_loss
            .get(&holder)
            .is_some_and(|l| l.ordinary_fallback_to_mac);
        if already_fallback
            || self
                .sinks
                .has_remote_pin(&self.reply_follow.state.output_preferences)
        {
            if need_save {
                let _ = self.reply_follow.save();
            }
            return false;
        }

        if away_timer.elapsed(now) >= self.remote_loss_grace {
            let entry = self
                .reply_follow
                .state
                .remote_player_loss
                .entry(holder)
                .or_default();
            entry.away_since_ms.get_or_insert(now_ms);
            entry.ordinary_fallback_to_mac = true;
            entry.fallback_reason = Some("remote_player_timeout".to_string());
            self.fallback_notice_pending = true;
            let _ = self.reply_follow.save();
            return true;
        }

        if need_save {
            let _ = self.reply_follow.save();
        }
        false
    }

    fn attention_holder(&mut self) -> Value {
        self.reconcile_remote_loss();
        let now = Instant::now();
        let mut out = self.reply_follow.holder();
        let mac = self.sinks.this_mac();
        let has_remote_pin = self
            .sinks
            .has_remote_pin(&self.reply_follow.state.output_preferences);
        let holder = self.reply_follow.state.attention.holder.as_deref();
        let is_remote_player = holder.is_some_and(|h| {
            !h.is_empty() && h != mac && self.reply_follow.state.playback_surfaces.contains(h)
        });
        let player_connected = is_remote_player
            && holder.is_some_and(|h| self.is_remote_surface_connected_at(h, now));
        let loss = holder.and_then(|h| self.reply_follow.state.remote_player_loss.get(h));
        let ordinary_fallback = is_remote_player
            && !player_connected
            && !has_remote_pin
            && loss.is_some_and(|l| l.ordinary_fallback_to_mac);
        let fallback_reason = if ordinary_fallback {
            loss.and_then(|l| l.fallback_reason.as_deref())
        } else {
            None
        };
        let away_since_ms = if is_remote_player && !player_connected {
            loss.and_then(|l| l.away_since_ms).or_else(|| {
                holder.and_then(|h| {
                    self.remote_away_since.get(h).map(|t| {
                        now_unix_ms().saturating_sub(t.elapsed(now).as_millis() as i64)
                    })
                })
            })
        } else {
            None
        };
        if let Some(obj) = out.as_object_mut() {
            obj.insert("player_connected".to_string(), json!(player_connected));
            obj.insert(
                "ordinary_fallback_to_mac".to_string(),
                json!(ordinary_fallback),
            );
            obj.insert("fallback_reason".to_string(), json!(fallback_reason));
            obj.insert("away_since_ms".to_string(), json!(away_since_ms));
        }
        out
    }

    fn attention_payload(&mut self, ordering: &str) -> Value {
        let mut out = self.attention_holder();
        if let Some(obj) = out.as_object_mut() {
            obj.insert(
                "touches".to_string(),
                json!(self.reply_follow.state.attention.touches),
            );
            obj.insert("ordering".to_string(), json!(ordering));
        }
        out
    }

    fn touch_attention_locked(
        &mut self,
        surface: &str,
        reason: Option<&str>,
        companion_input_id: Option<&str>,
    ) -> Value {
        let before_seq = self.reply_follow.state.attention.seq;
        let touched = self
            .reply_follow
            .touch_with_context(surface, reason, companion_input_id);
        if touched["error"].is_string() {
            return touched;
        }
        if self.reply_follow.state.attention.seq != before_seq {
            let now = Instant::now();
            let now_ms = now_unix_ms();
            let mac = self.sinks.this_mac().to_owned();
            self.fallback_notice_pending = false;
            if surface != mac.as_str() && self.reply_follow.state.playback_surfaces.contains(surface) {
                self.remote_away_since.remove(surface);
                self.reply_follow.state.remote_player_loss.remove(surface);
                if !self.is_remote_surface_connected_at(surface, now) {
                    self.remote_away_since
                        .insert(surface.to_owned(), AwayTimer::now(now));
                    self.reply_follow.state.remote_player_loss.insert(
                        surface.to_owned(),
                        RemotePlayerLossState {
                            away_since_ms: Some(now_ms),
                            ordinary_fallback_to_mac: false,
                            fallback_reason: None,
                        },
                    );
                }
                let _ = self.reply_follow.save();
            }
        }
        self.attention_holder()
    }
}

pub struct DeviceSyncStore {
    pub(crate) surface_playback: Mutex<()>,
    /// The attention the person was last told about, when its device couldn't play a line.
    pub(crate) told_elsewhere: std::sync::atomic::AtomicU64,
    /// The same for a live voice, which has its own reason to be silent.
    pub(crate) told_live_is_silent: std::sync::atomic::AtomicU64,
    policies: DeviceSyncPolicies,
    inner: Mutex<DeviceSyncInner>,
}

impl DeviceSyncStore {
    pub fn new(data_dir: Option<&Path>) -> Self {
        Self::with_output_roots(data_dir, &discovery_roots())
    }

    fn with_output_roots(data_dir: Option<&Path>, roots: &[PathBuf]) -> Self {
        let policies = DeviceSyncPolicies::load_from_discovery_roots();
        let persist_path = data_dir.map(|d| d.join("reply-follow-state.json"));
        let router = RemoteComputerRouter::new(policies.remote_reach.clone());
        let reply_follow = ReplyFollowCoordinator::new(policies.reply_follow.clone(), persist_path);
        let output_policy = load_json_from_roots(roots, &[
            "tools/say-which-device-has-attention/read-data/output-routing-policy.json",
            "Contents/Resources/brain/tools/say-which-device-has-attention/read-data/output-routing-policy.json",
        ]).filter(crate::output_router::OutputRoutingPolicy::valid).unwrap_or_default();
        let sinks = crate::output_router::OutputRouter::new(load_json_from_roots(roots, &[
            "tools/say-which-device-has-attention/read-data/output-sinks-catalog.json",
            "Contents/Resources/brain/tools/say-which-device-has-attention/read-data/output-sinks-catalog.json",
        ]).filter(crate::output_router::SinkCatalog::valid).unwrap_or_default());

        let now = Instant::now();
        let now_ms = now_unix_ms();
        let remote_loss_grace = Duration::from_millis(REMOTE_PLAYER_LOSS_GRACE_MS);
        let mac = sinks.this_mac().to_owned();
        let mut remote_away_since = BTreeMap::new();
        for (surface, loss) in &reply_follow.state.remote_player_loss {
            if surface == &mac || loss.ordinary_fallback_to_mac {
                continue;
            }
            if let Some(since_ms) = loss.away_since_ms {
                let prior_ms = now_ms.saturating_sub(since_ms).max(0) as u64;
                remote_away_since.insert(
                    surface.clone(),
                    AwayTimer::with_prior(now, Duration::from_millis(prior_ms)),
                );
            }
        }
        if let Some(holder) = reply_follow.state.attention.holder.as_deref() {
            if holder != mac.as_str()
                && reply_follow.state.playback_surfaces.contains(holder)
                && !reply_follow
                    .state
                    .remote_player_loss
                    .get(holder)
                    .is_some_and(|l| l.ordinary_fallback_to_mac)
                && !remote_away_since.contains_key(holder)
            {
                remote_away_since.insert(holder.to_owned(), AwayTimer::now(now));
            }
        }

        Self {
            policies,
            surface_playback: Mutex::new(()),
            told_elsewhere: Default::default(),
            told_live_is_silent: Default::default(),
            inner: Mutex::new(DeviceSyncInner {
                output_policy,
                sinks,
                router,
                reply_follow,
                watch_debounce: WatchHapticDebounceState::default(),
                sync_rev: 0,
                audit_log: Vec::new(),
                iphone_mirror_binding: None,
                watch_pair_codes: BTreeMap::new(),
                watch_room_tokens: BTreeMap::new(),
                revoked_watch_rooms: BTreeSet::new(),
                remote_away_since,
                disconnected_surfaces: BTreeSet::new(),
                remote_loss_grace,
                fallback_notice_pending: false,
                ephemeral_playback: BTreeMap::new(),
            }),
        }
    }

    pub fn policies(&self) -> &DeviceSyncPolicies {
        &self.policies
    }

    /// Override the grace period before a lost remote player falls back to this Mac
    /// for ordinary replies (defaults to `REMOTE_PLAYER_LOSS_GRACE_MS`, 10s).
    pub fn set_remote_loss_grace(&self, grace: Duration) {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.remote_loss_grace = grace;
    }

    /// Sweep expired sink leases and remote-player away timers.
    /// Returns `Some(attention_payload)` once when ordinary-reply Mac fallback
    /// activates so the caller can broadcast `devices.attention_changed`.
    pub fn poll_remote_player_loss(&self) -> Option<Value> {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.reconcile_remote_loss();
        if !guard.fallback_notice_pending {
            return None;
        }
        guard.fallback_notice_pending = false;
        let payload = guard.attention_payload(&self.policies.reply_follow.attention_ordering);
        (payload["ordinary_fallback_to_mac"] == true).then_some(payload)
    }

    /// Send one event when a loss begins, ends or expires. Don't serialize
    /// the complete touch history on every tick while nothing changes.
    pub(crate) fn poll_output_change(&self, previous_loss: &mut Option<u64>) -> Option<Value> {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.reconcile_remote_loss();
        let attention = &guard.reply_follow.state.attention;
        let loss = attention.holder.as_ref()
            .filter(|holder| guard.remote_away_since.contains_key(*holder))
            .map(|_| attention.seq);
        if !guard.fallback_notice_pending && *previous_loss == loss { return None }
        *previous_loss = loss;
        guard.fallback_notice_pending = false;
        Some(guard.attention_payload(&self.policies.reply_follow.attention_ordering))
    }

    /// Remaining duration until an away registered remote holder falls back to this
    /// Mac for ordinary replies (or `Some(Duration::ZERO)` if due now). Returns `None`
    /// when no remote loss countdown or leased remote player is active.
    pub fn next_remote_loss_deadline(&self) -> Option<Duration> {
        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let holder = guard.reply_follow.state.attention.holder.as_deref()?;
        if holder == guard.sinks.this_mac()
            || !guard.reply_follow.state.playback_surfaces.contains(holder)
            || guard
                .sinks
                .has_remote_pin(&guard.reply_follow.state.output_preferences)
        {
            return None;
        }
        if guard
            .reply_follow
            .state
            .remote_player_loss
            .get(holder)
            .is_some_and(|l| l.ordinary_fallback_to_mac)
        {
            return guard.fallback_notice_pending.then_some(Duration::ZERO);
        }
        let now = Instant::now();
        if guard.is_remote_surface_connected_at(holder, now) {
            return guard
                .sinks
                .next_speech_lease_expiry(holder)
                .map(|deadline| deadline.saturating_duration_since(now));
        }
        let elapsed = guard
            .remote_away_since
            .get(holder)
            .map(|t| t.elapsed(now))
            .unwrap_or(Duration::ZERO);
        Some(guard.remote_loss_grace.saturating_sub(elapsed))
    }

    /// Record genuine user activity on this Mac (e.g. Mac UI action, typed input,
    /// push-to-talk, explicit local control op — not ambient room mic VAD or AI calls).
    ///
    /// When the current attention holder is a registered remote player that is away
    /// and not remotely pinned, immediately activates persisted ordinary-reply Mac
    /// fallback and returns `Some(attention_payload)` so the caller can broadcast
    /// `devices.attention_changed`.
    pub fn note_mac_use(&self, reason: &str) -> Option<Value> {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let transitioned_by_timeout = guard.reconcile_remote_loss();
        let now = Instant::now();
        let now_ms = now_unix_ms();
        let Some(holder) = guard.reply_follow.state.attention.holder.clone() else {
            return None;
        };
        if holder == guard.sinks.this_mac()
            || !guard.reply_follow.state.playback_surfaces.contains(&holder)
            || guard.is_remote_surface_connected_at(&holder, now)
            || guard
                .sinks
                .has_remote_pin(&guard.reply_follow.state.output_preferences)
        {
            return None;
        }
        let already_fallback = guard
            .reply_follow
            .state
            .remote_player_loss
            .get(&holder)
            .is_some_and(|l| l.ordinary_fallback_to_mac);
        if already_fallback {
            if transitioned_by_timeout || guard.fallback_notice_pending {
                guard.fallback_notice_pending = false;
                return Some(
                    guard.attention_payload(&self.policies.reply_follow.attention_ordering),
                );
            }
            return None;
        }
        let clean_reason = reason.trim();
        let why = if clean_reason.is_empty() {
            "mac_use"
        } else {
            clean_reason
        };
        let entry = guard
            .reply_follow
            .state
            .remote_player_loss
            .entry(holder)
            .or_default();
        entry.away_since_ms.get_or_insert(now_ms);
        entry.ordinary_fallback_to_mac = true;
        entry.fallback_reason = Some(why.to_string());
        guard.fallback_notice_pending = false;
        let _ = guard.reply_follow.save();
        Some(guard.attention_payload(&self.policies.reply_follow.attention_ordering))
    }

    /// Notify that the last bound WebSocket for `surface_id` disconnected.
    /// Starts the ~10-second remote-player loss grace timer even if the sink lease
    /// TTL has not expired yet.
    pub fn note_surface_disconnected(&self, surface_id: &str) {
        let clean = surface_id.trim();
        if clean.is_empty() {
            return;
        }
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if clean == guard.sinks.this_mac()
            || !guard.reply_follow.state.playback_surfaces.contains(clean)
        {
            return;
        }
        let now = Instant::now();
        let now_ms = now_unix_ms();
        guard.disconnected_surfaces.insert(clean.to_owned());
        guard.mark_surface_away_locked(clean, now, now_ms);
    }

    /// Notify that a bound WebSocket for `surface_id` connected.
    /// If `surface_id` holds attention and has a live speech sink lease, clears
    /// ordinary Mac fallback and returns `Some(attention_payload)` when playback
    /// transitions back from this Mac to `surface_id` (caller should call
    /// `voice_runtime().leave_this_mac()` and broadcast `devices.attention_changed`).
    pub fn note_surface_connected(&self, surface_id: &str) -> Option<Value> {
        let clean = surface_id.trim();
        if clean.is_empty() {
            return None;
        }
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if clean == guard.sinks.this_mac() {
            return None;
        }
        let was_local = {
            let attention = guard.attention_holder();
            guard
                .sinks
                .elsewhere(&attention, &guard.reply_follow.state.output_preferences)
                .is_none()
        };
        guard.disconnected_surfaces.remove(clean);
        let now = Instant::now();
        if guard.sinks.has_live_speech_sink_at(clean, now) {
            if guard.clear_surface_away_locked(clean) {
                self.told_elsewhere
                    .store(0, std::sync::atomic::Ordering::Release);
            }
        }
        let attention = guard.attention_holder();
        let now_elsewhere = guard
            .sinks
            .elsewhere(&attention, &guard.reply_follow.state.output_preferences)
            .is_some();
        if was_local && now_elsewhere {
            Some(guard.attention_payload(&self.policies.reply_follow.attention_ordering))
        } else {
            None
        }
    }

    pub(crate) fn note_surface_dispatched_ok(&self, surface_id: &str) {
        let _ = self.note_surface_connected(surface_id);
    }

    pub fn device_attention_get(&self) -> Value {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.attention_payload(&self.policies.reply_follow.attention_ordering)
    }

    pub fn attention_seq(&self) -> u64 {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).reply_follow.state.attention.seq
    }

    pub fn output_policy(&self) -> crate::output_router::OutputRoutingPolicy {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).output_policy.clone()
    }

    pub fn output_op(&self, op: &str, req: &Value) -> (u16, Value) {
        if op == "output_plan" {
            return (200, json!({"ok":true,"plan":self.output_plan(req)}));
        }
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.reconcile_remote_loss();
        if op == "sink_list" {
            let DeviceSyncInner { sinks, output_policy, reply_follow, .. } = &mut *guard;
            return sinks.operation(op, req, output_policy, &mut reply_follow.state.output_preferences);
        }
        let req_row = req.get("sink").unwrap_or(req);
        let req_id = req_row["sink_id"].as_str().or(req_row["id"].as_str()).unwrap_or("");
        let prior_speech_surface = guard.sinks.speech_surface(req_id).map(str::to_owned);

        if matches!(op, "sink_set_policy" | "sink_register") {
            let (result, registered_surface, was_fallback) = {
                let DeviceSyncInner { sinks, output_policy, reply_follow, .. } = &mut *guard;
                // The lease and persisted preferences must always describe the same pin.
                let mut staged = sinks.clone();
                let previous = reply_follow.state.output_preferences.clone();
                let previous_loss = reply_follow.state.remote_player_loss.clone();
                let result = staged.operation(op, req, output_policy, &mut reply_follow.state.output_preferences);
                let mut registered_surface = None;
                let mut was_fallback = false;
                if result.0 == 200 {
                    let mut added = None;
                    if op == "sink_register" {
                        if let Some(surface) = result.1["sink_id"]
                            .as_str()
                            .and_then(|id| staged.speech_surface(id))
                            .map(str::to_owned)
                        {
                            if reply_follow.state.playback_surfaces.insert(surface.clone()) {
                                added = Some(surface.clone());
                            }
                            let now = Instant::now();
                            if surface.as_str() != staged.this_mac() {
                                if staged.has_live_speech_sink_at(&surface, now) {
                                    was_fallback = previous_loss
                                        .get(&surface)
                                        .is_some_and(|l| l.ordinary_fallback_to_mac);
                                    reply_follow.state.remote_player_loss.remove(&surface);
                                } else {
                                    reply_follow
                                        .state
                                        .remote_player_loss
                                        .entry(surface.clone())
                                        .or_default()
                                        .away_since_ms
                                        .get_or_insert_with(now_unix_ms);
                                }
                            }
                            registered_surface = Some(surface);
                        }
                    }
                    let loss_changed = reply_follow.state.remote_player_loss != previous_loss;
                    let save = if op == "sink_set_policy" || added.is_some() || loss_changed {
                        reply_follow.save()
                    } else {
                        Ok(())
                    };
                    if let Err(error) = save {
                        if let Some(surface) = added {
                            reply_follow.state.playback_surfaces.remove(&surface);
                        }
                        reply_follow.state.output_preferences = previous;
                        reply_follow.state.remote_player_loss = previous_loss;
                        return (500, json!({"ok":false, "error":error, "error_code":"PERSISTENCE_FAILED"}));
                    }
                    *sinks = staged;
                }
                (result, registered_surface, was_fallback)
            };
            if result.0 == 200 {
                if let Some(surface) = registered_surface {
                    let now = Instant::now();
                    if surface.as_str() != guard.sinks.this_mac() {
                        if guard.sinks.has_live_speech_sink_at(&surface, now) {
                            guard.disconnected_surfaces.remove(&surface);
                            guard.remote_away_since.remove(&surface);
                            if guard.reply_follow.state.attention.holder.as_deref()
                                == Some(surface.as_str())
                            {
                                guard.fallback_notice_pending = false;
                            }
                            if was_fallback {
                                self.told_elsewhere
                                    .store(0, std::sync::atomic::Ordering::Release);
                            }
                        } else {
                            guard
                                .remote_away_since
                                .entry(surface)
                                .or_insert_with(|| AwayTimer::now(now));
                        }
                    }
                }
            }
            return result;
        }

        let result = {
            let DeviceSyncInner { sinks, output_policy, reply_follow, .. } = &mut *guard;
            sinks.operation(op, req, output_policy, &mut reply_follow.state.output_preferences)
        };
        if result.0 == 200 {
            if let Some(surface) = prior_speech_surface {
                let now = Instant::now();
                let now_ms = now_unix_ms();
                if surface.as_str() != guard.sinks.this_mac()
                    && guard.reply_follow.state.playback_surfaces.contains(&surface)
                {
                    if !guard.sinks.has_live_speech_sink_at(&surface, now) {
                        guard.mark_surface_away_locked(&surface, now, now_ms);
                    } else if op != "sink_unregister" && !guard.disconnected_surfaces.contains(&surface)
                    {
                        if guard.clear_surface_away_locked(&surface) {
                            self.told_elsewhere
                                .store(0, std::sync::atomic::Ordering::Release);
                        }
                    }
                }
            }
        }
        result
    }

    pub fn sync_local_audio_sinks(&self, devices: &Value) {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let DeviceSyncInner { sinks, output_policy, reply_follow, .. } = &mut *guard;
        sinks.sync_local_audio_sinks(devices, output_policy, &reply_follow.state.output_preferences);
    }

    pub fn plan_with_inventory(&self, req: &Value, devices: &Value) -> crate::output_router::RoutingPlan {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let attention = guard.attention_holder();
        let DeviceSyncInner { sinks, output_policy, reply_follow, .. } = &mut *guard;
        sinks.sync_local_audio_sinks(devices, output_policy, &reply_follow.state.output_preferences);
        sinks.plan(output_policy, req, &attention, &reply_follow.state.output_preferences)
    }

    pub fn output_plan(&self, req: &Value) -> crate::output_router::RoutingPlan {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let attention = guard.attention_holder();
        let DeviceSyncInner { sinks, output_policy, reply_follow, .. } = &mut *guard;
        sinks.plan(output_policy, req, &attention, &reply_follow.state.output_preferences)
    }

    /// The device replies play on, when this Mac must stay quiet.
    pub fn replies_play_on(&self) -> Option<String> {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let attention = guard.attention_holder();
        guard
            .sinks
            .elsewhere(&attention, &guard.reply_follow.state.output_preferences)
    }

    pub(crate) fn this_mac(&self) -> String {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).sinks.this_mac().to_owned()
    }

    /// The CoreAudio UID pinned by the user on this Mac, if any.
    pub(crate) fn pinned_local_audio_uid(&self) -> Option<String> {
        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.reply_follow.state.output_preferences.iter()
            .find(|(id, policy)| id.starts_with("ca:") && policy["pinned_by_user"] == true)
            .and_then(|(id, _)| id.strip_prefix("ca:"))
            .filter(|uid| !uid.trim().is_empty())
            .map(str::to_owned)
    }

    pub(crate) fn cancel_pending_parts(&self) {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.ephemeral_playback.clear();
        let follow = &mut guard.reply_follow;
        let mut changed = !follow.state.unsent_speech.is_empty();
        follow.state.unsent_speech.clear();
        for reply in follow.state.playback.replies.values_mut() {
            let last = reply.parts.len() as i64 - 1;
            if last > reply.acked.max(reply.cancelled_through.unwrap_or(-1)) {
                reply.cancelled_through = Some(last);
                changed = true;
            }
        }
        if changed {
            if let Err(error) = follow.save() {
                eprintln!("Could not persist cancelled playback: {error}");
            }
        }
    }

    pub(crate) fn mark_unsent_speech(&self, id: &str, key: usize, seq: u64, actor: Option<&str>, mac_fallback: bool) {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let follow = &mut guard.reply_follow;
        if follow.state.attention.seq != seq { return }
        // A successful send stays claimed even if the acknowledgement is lost.
        let offered = follow.state.playback.replies.get_mut(id).and_then(|reply| reply.offered.remove(&key));
        if mac_fallback { follow.state.unsent_speech.push((id.into(), key, seq, actor.map(str::to_owned))); }
        if follow.save().is_err() {
            if mac_fallback { follow.state.unsent_speech.pop(); }
            if let (Some(reply), Some(offered)) = (follow.state.playback.replies.get_mut(id), offered) {
                reply.offered.insert(key, offered);
            }
        }
    }

    pub(crate) fn has_unsent_speech(&self) -> bool {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        !guard.reply_follow.state.unsent_speech.is_empty()
            && guard.attention_holder()["ordinary_fallback_to_mac"] == true
    }

    pub(crate) fn claim_unsent_speech(&self, seq: u64, stale: &dyn Fn(&KeyedReplyPart) -> bool,
        can_play: &dyn Fn(&KeyedReplyPart) -> bool) -> Option<(KeyedReplyPart, Option<String>)> {
        let _turn = self.surface_playback.lock().unwrap_or_else(|e| e.into_inner());
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if guard.attention_holder()["ordinary_fallback_to_mac"] != true
            || guard.reply_follow.state.attention.seq != seq { return None }
        let follow = &mut guard.reply_follow;
        let mut i = 0;
        while let Some((id, key, selected, _)) = follow.state.unsent_speech.get(i) {
            let part = follow.state.playback.replies.get(id).and_then(|reply| {
                (*selected == seq && *key == reply.next_key())
                    .then(|| reply.parts.get(*key)).flatten().cloned()
            });
            let expired = part.as_ref().is_some_and(stale);
            if !expired && part.as_ref().is_some_and(|part| !can_play(part)) {
                i += 1;
                continue;
            }
            let pending = follow.state.unsent_speech.remove(i);
            if part.is_some() {
                if !follow.cancel_part(&pending.0, pending.1) {
                    follow.state.unsent_speech.insert(i, pending);
                    return None;
                }
                if !expired { return part.map(|part| (part, pending.3)); }
            }
        }
        let _ = follow.save();
        None
    }

    pub(crate) fn drop_older_speech(&self, who: &str, turn_number: u64) {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let follow = &mut guard.reply_follow;
        let stale: Vec<_> = follow.state.playback.replies.iter().flat_map(|(id, reply)| {
            reply.parts.iter().skip(reply.next_key()).filter_map(move |part| {
                (part.turn_actor.as_deref() == Some(who) && part.turn_number.is_some_and(|old| old < turn_number))
                    .then(|| (id.clone(), part.key))
            })
        }).collect();
        for (id, key) in stale { follow.cancel_part(&id, key); }
    }

    pub(crate) fn cancel_unsent_part(&self, id: &str, key: usize) {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.reply_follow.cancel_part(id, key);
    }

    pub(crate) fn queue_output_part(&self, reply_id: &str, mut part: KeyedReplyPart, surface: &str, seq: u64, offer: bool) -> Option<KeyedReplyPart> {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let follow = &mut guard.reply_follow;
        let attention = &follow.state.attention;
        if reply_id.is_empty() || attention.seq != seq || attention.holder.as_deref() != Some(surface) {
            return None;
        }
        let destination = offer.then(|| PartDestination { surface: surface.to_owned(), attention_seq: seq });
        part.key = follow.push_part(reply_id, part.clone(), destination)["key"].as_u64()? as usize;
        Some(part)
    }

    /// Ephemeral replies have receipts in memory only, and only for the device that got the text.
    pub(crate) fn remember_ephemeral_playback(&self, id: &str, part: &KeyedReplyPart, surface: &str, seq: u64) {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let now = Instant::now();
        guard.ephemeral_playback.retain(|_, record| record.expires > now);
        if guard.ephemeral_playback.len() >= 128 { return; }
        guard.ephemeral_playback.insert(id.to_owned(), EphemeralPlayback {
            destination: PartDestination { surface: surface.to_owned(), attention_seq: seq },
            actor: part.actor.clone(), engine: part.engine.clone(), expires: now + Duration::from_secs(120),
        });
    }

    pub fn keep_offline_line(&self, text: &str, origin: Option<&str>) -> Value {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).reply_follow.keep_offline_line(text, origin)
    }

    pub fn device_attention_set(&self, surface_id: &str) -> Result<Value, String> {
        self.device_attention_set_with_context(surface_id, None, None)
    }

    pub fn device_attention_set_with_context(&self, surface_id: &str, reason: Option<&str>, companion_input_id: Option<&str>) -> Result<Value, String> {
        let clean = surface_id.trim();
        if clean.is_empty() {
            return Err("surface_id cannot be empty".to_string());
        }
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let result = guard.touch_attention_locked(clean, reason, companion_input_id);
        if let Some(error) = result["error"].as_str() { return Err(error.into()); }
        Ok(result)
    }

    pub fn reply_follow_state(&self) -> Value {
        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        json!({
            "ok": true,
            "policy": {
                "attention_ordering": self.policies.reply_follow.attention_ordering,
                "forbid_wall_clock_tiebreak": self.policies.reply_follow.forbid_wall_clock_tiebreak,
                "require_holder_match_for_play": self.policies.reply_follow.require_holder_match_for_play,
            },
            "state": guard.reply_follow.snapshot(),
        })
    }

    pub fn reply_follow_op(&self, req: &Map<String, Value>) -> Value {
        self.reply_follow_op_with_freshness(req, &|_| false, &|_| None)
    }

    fn reply_follow_op_with_freshness(&self, req: &Map<String, Value>, stale: &dyn Fn(&KeyedReplyPart) -> bool,
        silence: &dyn Fn(&KeyedReplyPart) -> Option<&'static str>) -> Value {
        let op = req
            .get("action")
            .or_else(|| req.get("op"))
            .and_then(|v| v.as_str())
            .unwrap_or("state");
        let _turn = matches!(op, "next_part" | "ack_part" | "start_part").then(|| self.surface_playback.lock().unwrap_or_else(|e| e.into_inner()));
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        match op {
            "touch" | "device_attention_set" => {
                let surface = req
                    .get("surface_id")
                    .or_else(|| req.get("device"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                if surface.trim().is_empty() {
                    return json!({ "ok": false, "error": "surface_id is required" });
                }
                guard.touch_attention_locked(surface.trim(), req.get("reason").and_then(Value::as_str), req.get("companion_input_id").and_then(Value::as_str))
            }
            "holder" | "device_attention_get" => guard.attention_holder(),
            "add_part" => {
                let reply_id = req.get("reply_id").and_then(|v| v.as_str()).unwrap_or("");
                let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
                let voice = req.get("voice").and_then(|v| v.as_str()).unwrap_or("");
                if reply_id.is_empty() {
                    return json!({ "ok": false, "error": "reply_id is required" });
                }
                guard.reply_follow.add_part(reply_id, text, voice)
            }
            "next_part" => {
                let reply_id = req.get("reply_id").and_then(Value::as_str).unwrap_or("");
                let surface = req.get("surface_id").and_then(Value::as_str);
                let follow = &mut guard.reply_follow;
                let next = loop {
                    let next = follow.next_part(reply_id, surface);
                    let Some(key) = next["part"]["key"].as_u64().map(|key| key as usize) else { break next };
                    let part = &follow.state.playback.replies[reply_id].parts[key];
                    if !stale(part) {
                        if let Some(reason) = silence(part) { return json!({"ok":false,"reason":reason}); }
                        break next;
                    }
                    if !follow.cancel_part(reply_id, key) {
                        return json!({"ok":false,"error":"Could not discard a superseded reply"});
                    }
                };
                if let Some(key) = next["part"]["key"].as_u64().map(|k| k as usize) {
                    let pending = follow.state.unsent_speech.iter().position(|(id, k, _, _)| id == reply_id && *k == key)
                        .map(|i| (i, follow.state.unsent_speech.remove(i)));
                    let offered = surface.zip(next["part"]["actor"].as_str()).map(|(surface, _)| PartDestination {
                        surface: surface.to_owned(), attention_seq: follow.state.attention.seq
                    });
                    let reply = follow.state.playback.replies.get_mut(reply_id).expect("part was found");
                    let offering = offered.is_some();
                    if let Some(offered) = offered { reply.offered.insert(key, offered); }
                    let saved = if pending.is_some() || offering { follow.save() } else { Ok(()) };
                    if let Err(error) = saved {
                        if let Some((i, pending)) = pending { follow.state.unsent_speech.insert(i, pending); }
                        if offering { follow.state.playback.replies.get_mut(reply_id).unwrap().offered.remove(&key); }
                        return json!({"ok":false,"error":error});
                    }
                }
                next
            }
            "start_part" | "ack_part" => {
                let reply_id = req.get("reply_id").and_then(Value::as_str).unwrap_or("");
                let key = req.get("key").and_then(Value::as_i64).unwrap_or(-1);
                let surface = req.get("surface_id").and_then(Value::as_str).unwrap_or("");
                let attention = &guard.reply_follow.state.attention;
                let seq = attention.seq;
                let holder = attention.holder.as_deref() == Some(surface);
                let current = |destination: &PartDestination| {
                    holder && destination.surface == surface && destination.attention_seq == seq
                        && req.get("attention_seq").and_then(Value::as_u64).is_none_or(|given| given == seq)
                };
                if op == "start_part" {
                    let Some(part) = usize::try_from(key).ok().and_then(|key| {
                        let reply = guard.reply_follow.state.playback.replies.get(reply_id)?;
                        (key == reply.next_key()
                            && reply.offered.get(&key).is_some_and(current)).then(|| reply.parts.get(key)).flatten()
                    }) else { return json!({"ok":false,"reason":"part was not sent to this surface"}); };
                    if stale(part) {
                        guard.reply_follow.cancel_part(reply_id, key as usize);
                        return json!({"ok":false,"reason":"part was superseded"});
                    }
                    if let Some(reason) = silence(part) { return json!({"ok":false,"reason":reason}); }
                    return json!({"ok":true,"part":part});
                }
                if let Some(ephemeral) = guard.ephemeral_playback.get(reply_id) {
                    if key != 0 || ephemeral.expires <= Instant::now() || !current(&ephemeral.destination) {
                        return json!({"ok":false,"reason":"part was not sent to this surface"});
                    }
                    let part = guard.ephemeral_playback.remove(reply_id).unwrap();
                    return json!({"ok":true,"key":0,"surface":surface,"actor":part.actor,"engine":part.engine});
                }
                if req.get("attention_seq").and_then(Value::as_u64).is_some_and(|given| given != seq) {
                    return json!({"ok":false,"reason":"attention moved to another device"});
                }
                guard.reply_follow.ack_part(reply_id, key, surface)
            }
            "keep_offline_line" => {
                let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
                let origin = req
                    .get("origin_surface")
                    .or_else(|| req.get("surface_id"))
                    .and_then(|v| v.as_str());
                guard.reply_follow.keep_offline_line(text, origin)
            }
            "deliver_on_wake" => guard.reply_follow.deliver_on_wake(),
            _ => json!({ "ok": true, "state": guard.reply_follow.snapshot() }),
        }
    }

    pub fn remote_computer_route(&self, req: &Map<String, Value>) -> Value {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let action = req
            .get("action")
            .and_then(|v| v.as_str())
            .unwrap_or("route_line");
        match action {
            "register" => {
                let cid = req.get("computer_id").and_then(|v| v.as_str()).unwrap_or("");
                let st = req.get("state").and_then(|v| v.as_str()).unwrap_or("awake_app_open");
                let caps: Vec<String> = req
                    .get("capabilities")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|v| v.as_str().map(String::from))
                            .collect()
                    })
                    .unwrap_or_default();
                let reachable = req
                    .get("service_reachable")
                    .or_else(|| req.get("daemon_reachable")) // OP-W5 compatibility for previous peers.
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);
                let lan = req.get("lan_segment").and_then(|v| v.as_str());
                let mac = req.get("mac_address").and_then(|v| v.as_str());
                match guard
                    .router
                    .register_computer(cid, st, &caps, reachable, lan, mac)
                {
                    Ok(row) => json!({ "ok": true, "computer": row }),
                    Err(e) => json!({ "ok": false, "error": e }),
                }
            }
            "acknowledge_awake" => {
                let cid = req.get("computer_id").and_then(|v| v.as_str()).unwrap_or("");
                let new_state = req.get("new_state").and_then(|v| v.as_str());
                let ts_ms = req.get("ts_ms").and_then(|v| v.as_i64());
                match guard.router.acknowledge_computer_awake(cid, new_state, ts_ms) {
                    Ok(flushed) => json!({ "ok": true, "flushed": flushed }),
                    Err(e) => json!({ "ok": false, "error": e }),
                }
            }
            "list" => json!({
                "ok": true,
                "computers": guard.router.list_computers(),
                "readback_rows": guard.router.readback_rows(),
            }),
            _ => {
                let target = req
                    .get("target_computer_id")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let text = req
                    .get("line_text")
                    .or_else(|| req.get("text"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let cap = req.get("required_capability").and_then(|v| v.as_str());
                let src = req.get("source_device_id").and_then(|v| v.as_str());
                let made_by = req.get("made_by").cloned();
                let ts_ms = req.get("ts_ms").and_then(|v| v.as_i64());
                match guard
                    .router
                    .route_line(target, text, cap, src, made_by, ts_ms)
                {
                    Ok(row) => json!({ "ok": true, "readback": row }),
                    Err(err) => json!({
                        "ok": false,
                        "code": err.code,
                        "error": err.message,
                        "readback": err.readback_row,
                    }),
                }
            }
        }
    }

    pub fn dispatch_watch_haptic(
        &self,
        event_kind: &str,
        urgency: &str,
        extra: Option<&BTreeMap<String, String>>,
        now_ms: Option<i64>,
    ) -> Result<Value, String> {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        build_watch_haptic_payload(
            event_kind,
            urgency,
            extra,
            now_ms.unwrap_or_else(now_unix_ms),
            &mut guard.watch_debounce,
            &self.policies.mirrors_and_sync.watch_haptic_feel_moments,
        )
    }

    pub fn bind_iphone_mirror(
        &self,
        orientation: Option<&str>,
        scale: Option<f64>,
        layer_path: Option<&str>,
    ) -> Result<Value, String> {
        let spec = iphone_mirror_target_spec(
            orientation,
            scale,
            layer_path,
            &self.policies.mirrors_and_sync,
        )?;
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.iphone_mirror_binding = Some(spec.clone());
        Ok(spec)
    }

    pub fn current_sync_rev(&self) -> u64 {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).sync_rev
    }

    pub fn next_sync_rev(&self) -> u64 {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.sync_rev += 1;
        guard.sync_rev
    }

    pub fn watch_pair_mint(
        &self,
        room_id: &str,
        room_url: Option<&str>,
        e2ee_key: Option<&str>,
        ttl_s: Option<i64>,
        now_ms: Option<i64>,
    ) -> Result<Value, (u16, Value)> {
        let clean_room = room_id.trim();
        if clean_room.is_empty() {
            return Err((400, json!({ "ok": false, "error": "room_id is required" })));
        }
        let join_origin = default_join_origin();
        let resolved_room_url = room_url
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| format!("{join_origin}/r/{clean_room}"));
        let resolved_key = e2ee_key.map(str::trim).unwrap_or("").to_string();
        let clamped_ttl_s = ttl_s.unwrap_or(WATCH_PAIR_DEFAULT_TTL_S).clamp(10, 600);
        let now = now_ms.unwrap_or_else(now_unix_ms);
        let expires_at_ms = now + clamped_ttl_s * 1000;

        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        // Fresh mint re-opens pairing for this room without reviving previously revoked tokens.
        guard.revoked_watch_rooms.remove(clean_room);

        let mut pair_code = generate_watch_pair_code();
        for _ in 0..8 {
            if !guard.watch_pair_codes.contains_key(&pair_code) {
                break;
            }
            pair_code = generate_watch_pair_code();
        }
        let watch_room_token = generate_watch_room_token();

        guard.watch_pair_codes.insert(
            pair_code.clone(),
            WatchPairCodeRecord {
                room_id: clean_room.to_string(),
                room_url: resolved_room_url.clone(),
                e2ee_key: resolved_key.clone(),
                join_origin: join_origin.clone(),
                watch_room_token: watch_room_token.clone(),
                expires_at_ms,
                consumed: false,
                revoked: false,
            },
        );
        guard.watch_room_tokens.insert(
            watch_room_token.clone(),
            WatchRoomTokenRecord {
                room_id: clean_room.to_string(),
                room_url: resolved_room_url.clone(),
                join_origin: join_origin.clone(),
                device_name: None,
                minted_at_ms: now,
                redeemed_at_ms: None,
                revoked: false,
            },
        );

        Ok(json!({
            "ok": true,
            "action": "mint",
            "pair_code": pair_code,
            "expires_at_ms": expires_at_ms,
            "ttl_s": clamped_ttl_s,
            "room_id": clean_room,
            "room_url": resolved_room_url,
            "join_origin": join_origin,
            "watch_room_token": watch_room_token,
            "token_kind": "room_bearer",
            "scopes": WATCH_ROOM_SCOPES,
        }))
    }

    pub fn watch_pair_redeem(
        &self,
        pair_code: &str,
        device_name: Option<&str>,
        now_ms: Option<i64>,
    ) -> Result<Value, (u16, Value)> {
        let code = pair_code.trim().to_ascii_uppercase();
        if code.is_empty() {
            return Err((400, json!({ "ok": false, "error": "pair_code is required" })));
        }
        let dev = device_name
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("Apple Watch")
            .to_string();
        let now = now_ms.unwrap_or_else(now_unix_ms);

        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let (is_revoked_flag, room_id_check, is_consumed, expires_at_ms) = {
            let Some(rec) = guard.watch_pair_codes.get(&code) else {
                return Err((404, json!({ "ok": false, "error": "PAIR_CODE_NOT_FOUND" })));
            };
            (rec.revoked, rec.room_id.clone(), rec.consumed, rec.expires_at_ms)
        };
        if is_revoked_flag || guard.revoked_watch_rooms.contains(&room_id_check) {
            return Err((410, json!({ "ok": false, "error": "ROOM_REVOKED" })));
        }
        if is_consumed {
            return Err((410, json!({ "ok": false, "error": "PAIR_CODE_CONSUMED" })));
        }
        if now >= expires_at_ms {
            return Err((410, json!({ "ok": false, "error": "PAIR_CODE_EXPIRED" })));
        }

        let (out_token, out_room_id, out_room_url, out_e2ee_key, out_origin) = {
            let rec = guard.watch_pair_codes.get_mut(&code).expect("code checked above");
            rec.consumed = true;
            (
                rec.watch_room_token.clone(),
                rec.room_id.clone(),
                rec.room_url.clone(),
                rec.e2ee_key.clone(),
                rec.join_origin.clone(),
            )
        };

        if let Some(tok_rec) = guard.watch_room_tokens.get_mut(&out_token) {
            tok_rec.device_name = Some(dev.clone());
            tok_rec.redeemed_at_ms = Some(now);
        }

        Ok(json!({
            "ok": true,
            "action": "redeem",
            "watch_room_token": out_token,
            "room_id": out_room_id,
            "room_url": out_room_url,
            "e2ee_key": out_e2ee_key,
            "join_origin": out_origin,
            "device_name": dev,
            "token_kind": "room_bearer",
            "scopes": WATCH_ROOM_SCOPES,
        }))
    }

    pub fn revoke_watch_room(&self, room_id: &str) -> Value {
        let clean_room = room_id.trim();
        let now = now_unix_ms();
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if !clean_room.is_empty() {
            guard.revoked_watch_rooms.insert(clean_room.to_string());
        }
        let mut revoked_codes = 0usize;
        for rec in guard.watch_pair_codes.values_mut() {
            if rec.room_id == clean_room && !rec.revoked {
                rec.revoked = true;
                revoked_codes += 1;
            }
        }
        let mut revoked_tokens = 0usize;
        for tok in guard.watch_room_tokens.values_mut() {
            if tok.room_id == clean_room && !tok.revoked {
                tok.revoked = true;
                revoked_tokens += 1;
            }
        }
        json!({
            "ok": true,
            "action": "revoke",
            "room_id": clean_room,
            "revoked_codes": revoked_codes,
            "revoked_tokens": revoked_tokens,
            "revoked_at_ms": now,
        })
    }

    pub fn watch_pair_verify(&self, token: &str) -> Result<Value, (u16, Value)> {
        let clean = token.trim();
        if clean.is_empty() {
            return Err((400, json!({ "ok": false, "error": "watch_room_token is required" })));
        }
        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let Some(rec) = guard.watch_room_tokens.get(clean) else {
            return Err((404, json!({ "ok": false, "error": "WATCH_TOKEN_NOT_FOUND" })));
        };
        if rec.revoked || guard.revoked_watch_rooms.contains(&rec.room_id) {
            return Err((410, json!({ "ok": false, "error": "ROOM_REVOKED" })));
        }
        Ok(json!({
            "ok": true,
            "action": "verify",
            "valid": true,
            "room_id": rec.room_id,
            "room_url": rec.room_url,
            "join_origin": rec.join_origin,
            "device_name": rec.device_name,
            "minted_at_ms": rec.minted_at_ms,
            "redeemed_at_ms": rec.redeemed_at_ms,
            "token_kind": "room_bearer",
            "scopes": WATCH_ROOM_SCOPES,
        }))
    }
}

// ============================================================================
// 9. Ready-to-Wire HTTP & Socket Handlers for Wave 3 Integration
// ============================================================================

fn parse_query_map(query: &str) -> BTreeMap<String, String> {
    let mut map = BTreeMap::new();
    for pair in query.trim_start_matches('?').split('&') {
        if pair.is_empty() {
            continue;
        }
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        map.insert(percent_decode(k), percent_decode(v));
    }
    map
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (
                (bytes[i + 1] as char).to_digit(16),
                (bytes[i + 2] as char).to_digit(16),
            ) {
                out.push(((hi << 4) | lo) as u8);
                i += 3;
                continue;
            }
        } else if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn parse_body_obj(body: &[u8]) -> Result<Map<String, Value>, (u16, Value)> {
    if body.is_empty() {
        return Ok(Map::new());
    }
    let Ok(val) = serde_json::from_slice::<Value>(body) else {
        return Err((400, json!({ "ok": false, "error": "invalid JSON body" })));
    };
    let Some(obj) = val.as_object().cloned() else {
        return Err((400, json!({ "ok": false, "error": "body must be a JSON object" })));
    };
    Ok(obj)
}

/// `GET /api/devices/qr?item_id=...&layer=...&base_url=...&format=json|svg` (`ledger:item:036`)
pub fn handle_get_devices_qr(state: &ServiceState, query: &str) -> RawHttpResponse {
    let q = parse_query_map(query);
    let item_id = q
        .get("item_id")
        .or_else(|| q.get("id"))
        .map(String::as_str)
        .unwrap_or("");
    let layer = q
        .get("layer")
        .or_else(|| q.get("layer_path"))
        .map(String::as_str)
        .map(String::from)
        .or_else(|| {
            state
                .get_placed_item(item_id)
                .and_then(|it| it.get("layer_path").and_then(|v| v.as_str()).map(String::from))
        });
    let base_url = q.get("base_url").map(String::as_str);
    let token = q.get("token").map(String::as_str);
    let e2ee_key = q
        .get("k")
        .or_else(|| q.get("e2ee_key"))
        .map(String::as_str);
    let origin_hint = q
        .get("e")
        .or_else(|| q.get("origin"))
        .map(String::as_str);
    let url_scheme = q.get("scheme").map(String::as_str);
    let want_svg = q.get("format").map(|s| s.eq_ignore_ascii_case("svg")).unwrap_or(false);

    match build_item_qr_svg_with_options(
        item_id,
        layer.as_deref(),
        base_url,
        token,
        e2ee_key,
        origin_hint,
        url_scheme,
    ) {
        Ok(payload) => {
            if want_svg {
                let svg = payload.get("svg").and_then(|v| v.as_str()).unwrap_or("");
                RawHttpResponse {
                    status: 200,
                    content_type: "image/svg+xml; charset=utf-8".to_string(),
                    headers: vec![("cache-control".to_string(), "no-store".to_string())],
                    body: svg.as_bytes().to_vec(),
                }
            } else {
                let body = serde_json::to_vec(&payload).unwrap_or_default();
                RawHttpResponse {
                    status: 200,
                    content_type: "application/json; charset=utf-8".to_string(),
                    headers: vec![("cache-control".to_string(), "no-store".to_string())],
                    body,
                }
            }
        }
        Err(err) => RawHttpResponse::json_error(400, json!({ "ok": false, "error": err })),
    }
}

/// `GET /api/devices/sync?surface=mac|phone|watch&since_rev=...` (`ledger:item:072`)
pub fn handle_get_devices_sync(
    store: &DeviceSyncStore,
    state: &ServiceState,
    query: &str,
) -> (u16, Value) {
    let q = parse_query_map(query);
    let surface = q.get("surface").map(String::as_str).unwrap_or("phone");
    let since_rev = q.get("since_rev").and_then(|s| s.parse::<u64>().ok());
    let base_url = q.get("base_url").map(String::as_str);
    let layers = state.list_layers_raw();
    let items = state.snapshot_placed_items();
    let active_layer = state.active_layer_path();
    let sync_rev = store.current_sync_rev();
    match canonical_layer_sync_snapshot(
        surface,
        &layers,
        &items,
        &active_layer,
        sync_rev,
        since_rev,
        base_url,
        &store.policies.mirrors_and_sync.multi_device_layer_sync_policy,
    ) {
        Ok(val) => (200, val),
        Err(err) => (400, json!({ "ok": false, "error": err })),
    }
}

/// `POST /api/devices/sync` (`ledger:item:072` canonical delta apply + WS broadcast)
pub fn handle_post_devices_sync(
    store: &DeviceSyncStore,
    state: &ServiceState,
    body: &[u8],
) -> (u16, Value) {
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return e,
    };
    let mut items = state.snapshot_placed_items();
    let mut layers = state.list_layers_raw();
    let mut active_layer = state.active_layer_path();

    let result = {
        let mut guard = store.inner.lock().unwrap_or_else(|e| e.into_inner());
        let DeviceSyncInner {
            ref mut sync_rev,
            ref mut audit_log,
            ..
        } = *guard;
        apply_device_layer_delta(
            &obj,
            &mut items,
            &mut layers,
            &mut active_layer,
            sync_rev,
            audit_log,
            &store.policies.mirrors_and_sync,
        )
    };

    match result {
        Ok(resp) => {
            // Propagate mutated item/layer back into ServiceState
            let op = resp.get("op").and_then(|v| v.as_str()).unwrap_or("");
            let made_by = obj
                .get("made_by")
                .and_then(|v| v.as_str())
                .unwrap_or("actor:person");
            match op {
                "upsert_item" | "ack_item" => {
                    if let Some(item) = resp.get("item").filter(|v| v.is_object()) {
                        let lp = item_layer_of(item);
                        state.ensure_layer_exists(&lp, made_by, None);
                        state.upsert_board_item(item.clone());
                    }
                }
                "remove_item" => {
                    if let Some(id) = resp.get("target_id").and_then(|v| v.as_str()) {
                        state.remove_board_item(id);
                    }
                }
                "activate_layer" => {
                    state.ensure_layer_exists(&active_layer, made_by, None);
                    let mut m = Map::new();
                    m.insert("path".to_string(), json!(active_layer));
                    state.mutate_layers(&m, "activate");
                }
                _ => {}
            }
            state.broadcast_ws(&json!({
                "type": "devices.layer_sync_delta",
                "payload": resp,
            }));
            (200, resp)
        }
        Err(err) => (400, json!({ "ok": false, "error": err })),
    }
}

/// `POST /api/devices/watch-haptic` (`ledger:item:084`)
pub fn handle_post_devices_watch_haptic(
    store: &DeviceSyncStore,
    state: &ServiceState,
    body: &[u8],
) -> (u16, Value) {
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return e,
    };
    let event_kind = obj
        .get("event_kind")
        .and_then(|v| v.as_str())
        .unwrap_or("ai_needs_you");
    let urgency = obj
        .get("urgency")
        .and_then(|v| v.as_str())
        .unwrap_or("normal");
    let now_ms = obj.get("now_ms").and_then(|v| v.as_i64());
    let extra: BTreeMap<String, String> = obj
        .iter()
        .filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_string())))
        .collect();

    match store.dispatch_watch_haptic(event_kind, urgency, Some(&extra), now_ms) {
        Ok(payload) => {
            if payload.get("dispatched") == Some(&Value::Bool(true)) {
                state.broadcast_ws(&json!({
                    "type": "devices.watch_haptic",
                    "payload": payload,
                }));
            }
            (200, payload)
        }
        Err(err) => (400, json!({ "ok": false, "error": err })),
    }
}

/// `POST /api/devices/iphone-mirror` (zero-config `"iPhone Mirroring"` target binding)
pub fn handle_post_devices_iphone_mirror(
    store: &DeviceSyncStore,
    state: &ServiceState,
    body: &[u8],
) -> (u16, Value) {
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return e,
    };
    let orientation = obj.get("orientation").and_then(|v| v.as_str());
    let scale = obj.get("scale").and_then(|v| v.as_f64());
    let layer_path = obj
        .get("layer_path")
        .and_then(|v| v.as_str())
        .map(String::from)
        .unwrap_or_else(|| state.active_layer_path());
    let place_item = obj
        .get("place_item")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);

    match store.bind_iphone_mirror(orientation, scale, Some(&layer_path)) {
        Ok(spec) => {
            if place_item {
                if let Some(tpl) = spec.get("placed_item_template") {
                    state.ensure_layer_exists(&layer_path, "actor:person", None);
                    state.upsert_board_item(tpl.clone());
                }
            }
            state.broadcast_ws(&json!({
                "type": "devices.iphone_mirror_bound",
                "payload": spec,
            }));
            (200, spec)
        }
        Err(err) => (400, json!({ "ok": false, "error": err })),
    }
}

/// Broadcast the preference immediately. Only a device with a speech player takes over playback.
pub(crate) fn move_attention(store: &DeviceSyncStore, state: &ServiceState, req: &Map<String, Value>) -> Result<Value, String> {
    let field = |key: &str| req.get(key).and_then(Value::as_str);
    let (was_elsewhere, seq) = (store.replies_play_on().is_some(), store.attention_seq());
    let surface = field("surface_id").or_else(|| field("device")).unwrap_or("");
    let now = store.device_attention_set_with_context(surface, field("reason"), field("companion_input_id"))?;
    if now["seq"] != seq {
        state.broadcast_ws(&json!({ "type": "devices.attention_changed", "payload": now }));
        if !was_elsewhere && store.replies_play_on().is_some() {
            state.voice_runtime().leave_this_mac();
        }
    }
    Ok(now)
}

fn reply_follow(store: &DeviceSyncStore, state: &ServiceState, req: &Map<String, Value>) -> Value {
    match req.get("action").or_else(|| req.get("op")).and_then(Value::as_str) {
        Some("touch" | "device_attention_set") => {
            move_attention(store, state, req).unwrap_or_else(|error| json!({ "ok": false, "error": error }))
        }
        Some("start_part" | "next_part" | "ack_part") => {
            let action = req.get("action").or_else(|| req.get("op")).and_then(Value::as_str);
            let mut result = store.reply_follow_op_with_freshness(req, &|part| state.speech_part_is_stale(part),
                &|part| state.kept_speech_silence(part));
            if result["ok"] != true { return result; }
            if action == Some("ack_part") {
                let voice = req.get("played_voice").and_then(Value::as_str).filter(|voice| !voice.trim().is_empty());
                if req.get("played").and_then(Value::as_bool) != Some(false) {
                    if let (Some(actor), Some(engine), Some(voice)) = (result["actor"].as_str(), result["engine"].as_str(), voice) {
                        if req.get("played_engine").and_then(Value::as_str).is_none_or(|played| played == engine) {
                            state.note_surface_voice(actor, engine, voice);
                        }
                    }
                }
            } else if result["part"]["actor"].is_string() {
                if let Some(text) = result["part"]["text"].as_str() {
                    let voice = req.get("played_voice").and_then(Value::as_str)
                        .or(result["part"]["voice"].as_str()).unwrap_or_default();
                    state.tts_echo().mark_remote_tts(voice, text);
                }
                if action == Some("start_part") { result.as_object_mut().unwrap().remove("part"); }
            }
            result
        }
        _ => store.reply_follow_op(req),
    }
}

/// `GET /api/devices/attention` / `POST /api/devices/attention`
pub fn handle_get_devices_attention(store: &DeviceSyncStore) -> (u16, Value) {
    (200, store.device_attention_get())
}

pub fn handle_post_devices_attention(
    store: &DeviceSyncStore,
    state: &ServiceState,
    body: &[u8],
) -> (u16, Value) {
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return e,
    };
    match move_attention(store, state, &obj) {
        Ok(resp) => (200, resp),
        Err(err) => (400, json!({ "ok": false, "error": err })),
    }
}

/// `POST /api/devices/route` (V21 remote computer router)
pub fn handle_post_devices_route(store: &DeviceSyncStore, body: &[u8]) -> (u16, Value) {
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return e,
    };
    let resp = store.remote_computer_route(&obj);
    let status = if resp.get("ok") == Some(&Value::Bool(true)) {
        200
    } else {
        422
    };
    (status, resp)
}

/// `GET/POST /api/devices/reply-follow` (V22 reply-follow state, keyed playback, offline outbox)
pub fn handle_get_devices_reply_follow(store: &DeviceSyncStore) -> (u16, Value) {
    (200, store.reply_follow_state())
}

pub fn handle_post_devices_reply_follow(store: &DeviceSyncStore, state: &ServiceState, body: &[u8]) -> (u16, Value) {
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return e,
    };
    let resp = reply_follow(store, state, &obj);
    let status = if resp.get("ok") == Some(&Value::Bool(true)) {
        200
    } else {
        409
    };
    (status, resp)
}

/// `POST /api/devices/watch-pair` & `POST /v1/devices/watch-pair`
/// Actions: `mint`, `redeem`, `revoke`, `verify`. Decoupled `room_bearer` token.
pub fn handle_post_devices_watch_pair(
    store: &DeviceSyncStore,
    state: &ServiceState,
    auth_header: Option<&str>,
    body: &[u8],
) -> (u16, Value) {
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return e,
    };
    let action = obj
        .get("action")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("");
    let now_ms = obj.get("now_ms").and_then(|v| v.as_i64());

    match action {
        "mint" => {
            let room_id = obj.get("room_id").and_then(|v| v.as_str()).unwrap_or("");
            let room_url = obj.get("room_url").and_then(|v| v.as_str());
            let e2ee_key = obj.get("e2ee_key").and_then(|v| v.as_str());
            let ttl_s = obj.get("ttl_s").and_then(|v| v.as_i64());
            match store.watch_pair_mint(room_id, room_url, e2ee_key, ttl_s, now_ms) {
                Ok(v) => (200, v),
                Err(e) => e,
            }
        }
        "redeem" => {
            let pair_code = obj.get("pair_code").and_then(|v| v.as_str()).unwrap_or("");
            let device_name = obj.get("device_name").and_then(|v| v.as_str());
            match store.watch_pair_redeem(pair_code, device_name, now_ms) {
                Ok(v) => {
                    state.broadcast_ws(&json!({
                        "type": "devices.watch_paired",
                        "payload": {
                            "room_id": v["room_id"],
                            "device_name": v["device_name"],
                            "token_kind": v["token_kind"],
                        },
                    }));
                    (200, v)
                }
                Err(e) => e,
            }
        }
        "revoke" => {
            let room_id = obj.get("room_id").and_then(|v| v.as_str()).unwrap_or("");
            if room_id.trim().is_empty() {
                return (400, json!({ "ok": false, "error": "room_id is required" }));
            }
            let resp = store.revoke_watch_room(room_id);
            state.broadcast_ws(&json!({
                "type": "devices.watch_revoked",
                "payload": resp,
            }));
            (200, resp)
        }
        "verify" => {
            let bearer = auth_header.and_then(|h| {
                h.strip_prefix("Bearer ")
                    .or_else(|| h.strip_prefix("bearer "))
                    .map(str::trim)
            });
            let token = obj
                .get("watch_room_token")
                .or_else(|| obj.get("token"))
                .and_then(|v| v.as_str())
                .or(bearer)
                .unwrap_or("");
            match store.watch_pair_verify(token) {
                Ok(v) => (200, v),
                Err(e) => e,
            }
        }
        _ => (
            400,
            json!({
                "ok": false,
                "error": format!("unsupported watch-pair action '{}'; expected mint, redeem, revoke, or verify", action),
            }),
        ),
    }
}

/// Unified Unix-socket control op dispatcher for Wave 3 `socket.rs` integration.
pub fn handle_socket_op(
    store: &DeviceSyncStore,
    state: &ServiceState,
    op: &str,
    req: &Map<String, Value>,
) -> Option<Value> {
    match op {
        "device_attention_get" => Some(store.device_attention_get()),
        "device_attention_set" => Some(move_attention(store, state, req).unwrap_or_else(|error| json!({ "ok": false, "error": error }))),
        "remote_computer_route" => Some(store.remote_computer_route(req)),
        "reply_follow_state" => Some(store.reply_follow_state()),
        "reply_follow_op" => Some(reply_follow(store, state, req)),
        "device_item_qr" => {
            let item_id = req.get("item_id").and_then(|v| v.as_str()).unwrap_or("");
            let layer = req.get("layer_path").and_then(|v| v.as_str());
            let base_url = req.get("base_url").and_then(|v| v.as_str());
            let token = req.get("token").and_then(|v| v.as_str());
            Some(
                match build_item_qr_svg_with_layer(item_id, layer, base_url, token) {
                    Ok(v) => v,
                    Err(e) => json!({ "ok": false, "error": e }),
                },
            )
        }
        "device_layer_sync_snapshot" => {
            let surface = req
                .get("surface")
                .and_then(|v| v.as_str())
                .unwrap_or("phone");
            let since_rev = req.get("since_rev").and_then(|v| v.as_u64());
            let base_url = req.get("base_url").and_then(|v| v.as_str());
            Some(
                match canonical_layer_sync_snapshot(
                    surface,
                    &state.list_layers_raw(),
                    &state.snapshot_placed_items(),
                    &state.active_layer_path(),
                    store.current_sync_rev(),
                    since_rev,
                    base_url,
                    &store.policies.mirrors_and_sync.multi_device_layer_sync_policy,
                ) {
                    Ok(v) => v,
                    Err(e) => json!({ "ok": false, "error": e }),
                },
            )
        }
        "device_layer_sync_delta" => {
            let body = serde_json::to_vec(req).unwrap_or_default();
            Some(handle_post_devices_sync(store, state, &body).1)
        }
        "device_watch_haptic" => {
            let body = serde_json::to_vec(req).unwrap_or_default();
            Some(handle_post_devices_watch_haptic(store, state, &body).1)
        }
        "device_iphone_mirror" => {
            let body = serde_json::to_vec(req).unwrap_or_default();
            Some(handle_post_devices_iphone_mirror(store, state, &body).1)
        }
        _ => None,
    }
}

// ============================================================================
// 10. Thorough Unit Tests
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;

    fn gf_poly_eval(coeffs: &[u8], x: u8) -> u8 {
        let mut acc = 0u8;
        for &c in coeffs {
            acc = gf_mul(acc, x) ^ c;
        }
        acc
    }

    #[test]
    fn qr_encoder_svg_validity_iso_invariants_and_rs_syndrome_zero() {
        let payload = build_item_qr_svg(
            "item:card-42",
            Some("https://app.trillionxpursuits.com"),
            Some("tok_abc123"),
        )
        .expect("QR build should succeed");

        assert_eq!(payload["ok"], true);
        assert_eq!(payload["ledger_item"], "ledger:item:036");
        let deep_link = payload["deep_link"].as_str().unwrap();
        // Zero-knowledge fragment format (passes signal_server.mjs Gate H4): NEVER ?token= or &token=
        assert!(deep_link.starts_with("https://app.trillionxpursuits.com/pages/screen-item?"));
        assert!(deep_link.contains("item_id=item%3Acard-42"));
        assert!(deep_link.contains("#t=tok_abc123"));
        assert!(!deep_link.contains("?token="));
        assert!(!deep_link.contains("&token="));
        assert!(!deep_link.contains("?k="));
        // Default URL scheme is parameterized `xdive://` (zero forced Trillion-X lock-in)
        assert_eq!(payload["url_scheme"], "xdive");
        assert_eq!(payload["fragment_only_secrets"], true);
        assert!(payload["app_deep_link"]
            .as_str()
            .unwrap()
            .starts_with("xdive://open?path=%2Fpages%2Fscreen-item%3F"));
        assert!(payload["app_deep_link"]
            .as_str()
            .unwrap()
            .ends_with("#t=tok_abc123"));
        assert!(payload["trillion_deep_link"]
            .as_str()
            .unwrap()
            .starts_with("xdive://open?item_id=item%3Acard-42#t=tok_abc123"));

        let svg = payload["svg"].as_str().unwrap();
        assert!(svg.starts_with("<svg xmlns=\"http://www.w3.org/2000/svg\""));
        assert!(svg.contains("shape-rendering=\"crispEdges\""));
        assert!(svg.contains("<rect width=\"100%\" height=\"100%\" fill=\"#ffffff\"/>"));
        assert!(svg.contains("<path d=\"M"));
        assert!(svg.ends_with("</svg>"));

        // Verify matrix structural invariants (finders, timing, dark module)
        let matrix = QrMatrix::encode_bytes(deep_link.as_bytes()).unwrap();
        let n = matrix.size;
        assert_eq!(n, 17 + 4 * matrix.version as usize);
        // Top-left 7x7 finder outer ring + 3x3 center dark, inner ring light
        for i in 0..7 {
            assert!(matrix.get(0, i));
            assert!(matrix.get(6, i));
            assert!(matrix.get(i, 0));
            assert!(matrix.get(i, 6));
        }
        assert!(matrix.get(3, 3));
        assert!(!matrix.get(1, 1));
        assert!(!matrix.get(7, 7)); // white separator
        // Dark module at (4*version + 9, 8) == (n - 8, 8)
        assert!(matrix.get(n - 8, 8));
        // Timing pattern alternating on row 6 and col 6
        for i in 8..(n - 8) {
            assert_eq!(matrix.get(6, i), i % 2 == 0);
            assert_eq!(matrix.get(i, 6), i % 2 == 0);
        }

        // Verify Reed-Solomon syndrome == 0 on a direct codeword check
        let data = b"https://app.trillionxpursuits.com/pages/screen-item?item_id=42";
        let ec = rs_compute_remainder(data, 18);
        let mut full = data.to_vec();
        full.extend_from_slice(&ec);
        let mut root = 1u8;
        for _ in 0..18 {
            assert_eq!(gf_poly_eval(&full, root), 0, "RS syndrome must be zero");
            root = gf_mul(root, 2);
        }

        // Verify v1 (short), v7 (version-info BCH blocks), and v10 (16-bit char count) all encode cleanly
        let m_v1 = QrMatrix::encode_bytes(b"trillion://x").unwrap();
        assert_eq!(m_v1.version, 1);
        assert_eq!(m_v1.size, 21);
        let long_v7 = format!("https://app.trillionxpursuits.com/pages/screen-item?item_id=card&token={}", "a".repeat(50));
        let m_v7 = QrMatrix::encode_bytes(long_v7.as_bytes()).unwrap();
        assert!(m_v7.version >= 7 && m_v7.version <= 9);
        let long_v10 = format!("https://app.trillionxpursuits.com/pages/screen-item?item_id=card&token={}", "b".repeat(130));
        let m_v10 = QrMatrix::encode_bytes(long_v10.as_bytes()).unwrap();
        assert!(m_v10.version >= 10);

        // Empty item_id must fail closed
        assert!(build_item_qr_svg("   ", None, None).is_err());
    }

    #[test]
    fn canonical_layer_sync_mac_phone_watch_and_watch_six_card_cap() {
        let policy = DeviceMirrorsAndSyncPolicy::default();
        let layers = vec![
            json!({ "path": "/workspace/default", "name": "default", "visible": true }),
            json!({ "path": "/workspace/inbox", "name": "inbox", "visible": true }),
        ];
        // Build 10 items, with item-9 flagged urgent so it must sort to top on Watch
        let mut items: Vec<Value> = (1..=10)
            .map(|i| {
                json!({
                    "id": format!("item:{i}"),
                    "title": format!("Card {i}"),
                    "summary": format!("Detail for card {i}"),
                    "layer_path": if i <= 7 { "/workspace/default" } else { "/workspace/inbox" },
                    "flagged": i == 9,
                    "sync_rev": i as u64,
                })
            })
            .collect();

        // Watch surface: strictly capped at watch_max_cards (6)
        let watch = canonical_layer_sync_snapshot(
            "watch",
            &layers,
            &items,
            "/workspace/default",
            10,
            None,
            None,
            &policy.multi_device_layer_sync_policy,
        )
        .unwrap();
        assert_eq!(watch["surface"], "watch");
        assert_eq!(watch["transport_mode"], "canonical-layer-rows");
        assert_eq!(watch["pixel_stream_fallback"], false);
        assert_eq!(watch["pixel_stream_required"], false);
        assert_eq!(watch["watch_max_cards"], 6);
        assert_eq!(watch["card_count"], 6);
        assert_eq!(watch["truncated_count"], 4);
        assert_eq!(watch["total_available"], 10);
        // Flagged item:9 must be promoted to card 0 on Watch!
        assert_eq!(watch["cards"][0]["item_id"], "item:9");

        // Phone surface: responsive-touch-cards, all 10 cards, 44pt touch target
        let phone = canonical_layer_sync_snapshot(
            "phone",
            &layers,
            &items,
            "/workspace/default",
            10,
            None,
            None,
            &policy.multi_device_layer_sync_policy,
        )
        .unwrap();
        assert_eq!(phone["layout"], "responsive-touch-cards");
        assert_eq!(phone["card_count"], 10);
        assert_eq!(phone["cards"][0]["touch_target_min_pt"], 44);

        // Incremental delta via since_rev=8 returns only rev 9 & 10
        let phone_delta = canonical_layer_sync_snapshot(
            "phone",
            &layers,
            &items,
            "/workspace/default",
            10,
            Some(8),
            None,
            &policy.multi_device_layer_sync_policy,
        )
        .unwrap();
        assert_eq!(phone_delta["card_count"], 2);

        // Unknown surface refused fail-closed
        assert!(canonical_layer_sync_snapshot(
            "smart-fridge",
            &layers,
            &items,
            "/workspace/default",
            10,
            None,
            None,
            &policy.multi_device_layer_sync_policy,
        )
        .is_err());

        // Apply delta from watch (ack_item on item:9) + verify origin_audit
        let mut layers_mut = layers.clone();
        let mut active = "/workspace/default".to_string();
        let mut sync_rev = 10u64;
        let mut audit = Vec::new();
        let delta_req: Map<String, Value> = serde_json::from_value(json!({
            "surface": "watch",
            "op": "ack_item",
            "item_id": "item:9",
            "status": "approved",
            "made_by": "actor:jibran",
        }))
        .unwrap();
        let res = apply_device_layer_delta(
            &delta_req,
            &mut items,
            &mut layers_mut,
            &mut active,
            &mut sync_rev,
            &mut audit,
            &policy,
        )
        .unwrap();
        assert_eq!(res["ok"], true);
        assert_eq!(sync_rev, 11);
        assert_eq!(res["item"]["status"], "approved");
        assert_eq!(res["item"]["flagged"], false);
        assert_eq!(audit.len(), 1);
        assert_eq!(audit[0].origin_surface, "watch");
    }

    #[test]
    fn watch_haptic_moments_feel_player_parity_and_1500ms_debounce() {
        let policy = DeviceMirrorsAndSyncPolicy::default().watch_haptic_feel_moments;
        let mut debounce = WatchHapticDebounceState::default();

        // 1. Approval needed fires immediately at t=10_000ms
        let first = build_watch_haptic_payload(
            "ai_needs_you",
            "approval",
            None,
            10_000,
            &mut debounce,
            &policy,
        )
        .unwrap();
        assert_eq!(first["dispatched"], true);
        assert_eq!(first["debounced"], false);
        assert_eq!(first["moment_id"], "ai-needs-approval");
        assert_eq!(first["feel"], "approval-needed");
        let events = first["feel_player_body"]["events"].as_array().unwrap();
        assert_eq!(events.len(), 2);
        // Must have FeelPlayer.swift mandatory `at` and `duration` fields
        assert_eq!(events[0]["at"], 0.0);
        assert_eq!(events[0]["duration"], 0.1);
        assert_eq!(events[0]["type"], "directionUp");
        assert!(events[1]["at"].as_f64().unwrap() > 0.1);
        assert_eq!(events[1]["type"], "click");

        // 2. Same feel 500ms later MUST be debounced (< repeat_gap_ms 1500)
        let second = build_watch_haptic_payload(
            "ai_needs_you",
            "approval",
            None,
            10_500,
            &mut debounce,
            &policy,
        )
        .unwrap();
        assert_eq!(second["dispatched"], false);
        assert_eq!(second["debounced"], true);
        assert_eq!(second["retry_after_ms"], 1000);

        // 3. Different feel ("urgent-handoff") is NOT blocked by "approval-needed"
        let urgent = build_watch_haptic_payload(
            "ai_needs_you",
            "urgent",
            None,
            10_600,
            &mut debounce,
            &policy,
        )
        .unwrap();
        assert_eq!(urgent["dispatched"], true);
        assert_eq!(urgent["feel"], "urgent-handoff");

        // 4. Original feel allowed again once >= 1500ms have elapsed (11_500ms)
        let third = build_watch_haptic_payload(
            "ai_needs_you",
            "approval",
            None,
            11_500,
            &mut debounce,
            &policy,
        )
        .unwrap();
        assert_eq!(third["dispatched"], true);
        assert_eq!(third["debounced"], false);

        // 5. Unknown event/urgency fails closed
        assert!(build_watch_haptic_payload(
            "unknown_event",
            "normal",
            None,
            12_000,
            &mut debounce,
            &policy
        )
        .is_err());
    }

    #[test]
    fn remote_computer_router_parity_wol_and_fail_closed() {
        let policy = RemoteComputerReachPolicy::default();
        let pkt = build_wol_magic_packet("aa:bb:cc:dd:ee:ff", &policy).unwrap();
        assert_eq!(pkt.len(), 102);
        assert_eq!(&pkt[0..6], &[0xff; 6]);
        assert_eq!(&pkt[6..12], &[0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff]);
        assert_eq!(&pkt[96..102], &[0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff]);
        // Exact SHA-256 parity with tools/say-which-device-has-attention/do-work/remote_computer_router.py
        assert_eq!(
            sha256_hex(&pkt),
            "0923e2e1c289566664dcd785faff620cd061a978d273409bdc43529b4ca93afc"
        );
        assert!(build_wol_magic_packet("not-a-mac", &policy).is_err());

        let mut router = RemoteComputerRouter::new(policy);
        router
            .register_computer(
                "mac-studio",
                "sleeping",
                &["video".into(), "xcode".into()],
                false,
                Some("lan:office"),
                Some("AA:BB:CC:DD:EE:FF"),
            )
            .unwrap();
        router
            .register_computer(
                "mac-mini-helper",
                "awake_app_closed",
                &["relay".into()],
                true,
                Some("lan:office"),
                None,
            )
            .unwrap();
        router
            .register_computer(
                "offline-box",
                "offline",
                &["video".into()],
                false,
                Some("lan:office"),
                None,
            )
            .unwrap();

        // Awake app-closed delivers via background_service_closed_app
        let delivered = router
            .route_line(
                "mac-mini-helper",
                "ping helper",
                Some("relay"),
                Some("device:iphone"),
                None,
                Some(1_000),
            )
            .unwrap();
        assert_eq!(delivered["outcome"], "delivered");
        assert_eq!(delivered["delivery_channel"], "background_service_closed_app");

        // Sleeping computer wakes via LAN helper and queues line
        let queued = router
            .route_line(
                "mac-studio",
                "render launch cut",
                Some("video"),
                Some("device:iphone"),
                None,
                Some(2_000),
            )
            .unwrap();
        assert_eq!(queued["outcome"], "wake_requested_and_queued");
        assert_eq!(queued["wake_helper_computer_id"], "mac-mini-helper");
        assert_eq!(queued["wol_packet_bytes"], 102);
        assert_eq!(queued["queued_depth"], 1);

        // Acknowledge awake flushes FIFO
        let flushed = router
            .acknowledge_computer_awake("mac-studio", Some("awake_app_closed"), Some(5_500))
            .unwrap();
        assert_eq!(flushed.len(), 1);
        assert_eq!(flushed[0]["outcome"], "delivered_after_wake");
        assert_eq!(flushed[0]["wake_wait_ms"], 3_500);

        // Fail-closed: missing capability never reroutes
        let cap_err = router
            .route_line("mac-studio", "do cuda", Some("cuda"), None, None, Some(6_000))
            .unwrap_err();
        assert_eq!(cap_err.code, "missing_capability");
        assert!(cap_err.readback_row.is_some());

        // Fail-closed: offline computer never reroutes
        let off_err = router
            .route_line("offline-box", "hello", None, None, None, Some(6_100))
            .unwrap_err();
        assert_eq!(off_err.code, "computer_offline_no_wake");

        // Fail-closed: unknown computer never reroutes
        let unk_err = router
            .route_line("ghost-mac", "hello", None, None, None, Some(6_200))
            .unwrap_err();
        assert_eq!(unk_err.code, "unknown_computer_pin");
    }

    #[test]
    fn reply_follow_monotonic_attention_mid_reply_handoff_and_outbox() {
        let mut rf = ReplyFollowCoordinator::new(ReplyFollowPolicy::default(), None);

        // Monotonic attention
        assert_eq!(rf.touch("mac")["seq"], 1);
        assert_eq!(rf.holder()["holder"], "mac");

        // Keyed reply parts
        assert_eq!(rf.add_part("r1", "Part zero", "kokoro")["key"], 0);
        assert_eq!(rf.add_part("r1", "Part one", "kokoro")["key"], 1);

        // Phone cannot play while Mac holds attention
        let denied = rf.next_part("r1", Some("phone"));
        assert_eq!(denied["ok"], false);
        assert_eq!(denied["reason"], "surface does not hold current attention");

        // Mac plays and acks part 0
        assert_eq!(rf.next_part("r1", Some("mac"))["part"]["key"], 0);
        assert_eq!(rf.ack_part("r1", 0, "mac")["ok"], true);
        // Replay of part 0 refused
        assert_eq!(rf.ack_part("r1", 0, "mac")["reason"], "already played");

        // Person picks up phone mid-reply -> attention moves monotonically (seq 2)
        assert_eq!(rf.touch("phone")["seq"], 2);
        // Mac is now blocked; Phone picks up seamlessly at part 1!
        assert_eq!(rf.next_part("r1", Some("mac"))["ok"], false);
        assert_eq!(rf.next_part("r1", Some("phone"))["part"]["key"], 1);
        assert_eq!(rf.ack_part("r1", 1, "phone")["ok"], true);

        // Offline outbox delivers each kept line exactly once in order
        assert_eq!(rf.keep_offline_line("First note", Some("phone"))["seq"], 1);
        assert_eq!(rf.keep_offline_line("Second note", Some("watch"))["seq"], 2);
        let first_flush = rf.deliver_on_wake();
        assert_eq!(first_flush["delivered"].as_array().unwrap().len(), 2);
        assert_eq!(first_flush["delivered_through"], 2);
        let second_flush = rf.deliver_on_wake();
        assert_eq!(second_flush["delivered"].as_array().unwrap().len(), 0);
    }

    #[test]
    fn iphone_mirror_target_spec_zero_config_and_no_display1_steal() {
        let policy = DeviceMirrorsAndSyncPolicy::default();
        let def = iphone_mirror_target_spec(None, None, None, &policy).unwrap();
        assert_eq!(def["transport"], "iphone-mirroring");
        assert_eq!(def["app_name"], "iPhone Mirroring");
        assert_eq!(def["bundle_id"], "com.apple.ScreenContinuity");
        assert_eq!(def["orientation"], "portrait");
        assert_eq!(def["scale"], 0.5);
        assert_eq!(def["global_input"], false);
        assert_eq!(def["steal_display_1_focus"], false);
        assert_eq!(def["window_match"]["require_frontmost"], false);

        // Landscape + scale clamped to max_scale (2.0)
        let land = iphone_mirror_target_spec(
            Some("landscape"),
            Some(4.0),
            Some("/workspace/demo"),
            &policy,
        )
        .unwrap();
        assert_eq!(land["orientation"], "landscape");
        assert_eq!(land["scale"], 2.0);
        assert_eq!(land["placed_item_template"]["layer_path"], "/workspace/demo");

        // Invalid orientation refused
        assert!(iphone_mirror_target_spec(Some("upside-down"), None, None, &policy).is_err());
    }

    #[test]
    fn qr_fragment_only_default_join_origin_and_custom_scheme() {
        assert_eq!(DEFAULT_PUBLIC_WORKSPACE_ORIGIN, "https://join.goxdive.com");
        assert_eq!(DEFAULT_URL_SCHEME, "xdive");

        let payload = build_item_qr_svg_with_options(
            "room:alpha",
            Some("/workspace/live"),
            None,
            Some("tok_secret_1"),
            Some("k_e2ee_xyz"),
            Some("https://relay.example.com"),
            None,
        )
        .expect("QR options build should succeed");

        let u = payload["universal_url"].as_str().unwrap();
        assert!(u.starts_with("https://join.goxdive.com/pages/screen-item?item_id=room%3Aalpha&layer=%2Fworkspace%2Flive#"));
        assert!(u.contains("t=tok_secret_1"));
        assert!(u.contains("k=k_e2ee_xyz"));
        assert!(u.contains("e=https%3A%2F%2Frelay.example.com"));
        let query_part = u.split('#').next().unwrap();
        let frag_part = u.split('#').nth(1).unwrap();
        assert!(!u.contains("?token="));
        assert!(!u.contains("&token="));
        assert!(!u.contains("?k="));
        assert!(!query_part.contains("&k="));
        assert!(frag_part.contains("t=tok_secret_1"));
        assert!(frag_part.contains("k=k_e2ee_xyz"));
        assert!(frag_part.contains("e=https%3A%2F%2Frelay.example.com"));
        // Query portion before `#` must contain zero secret keys
        assert!(!query_part.contains("tok_secret_1"));
        assert!(!query_part.contains("k_e2ee_xyz"));

        let custom = build_item_qr_svg_with_options(
            "room:beta",
            None,
            Some("https://custom.goxdive.com"),
            Some("tok2"),
            Some("key2"),
            None,
            Some("myhost"),
        )
        .unwrap();
        assert_eq!(custom["url_scheme"], "myhost");
        assert!(custom["app_deep_link"]
            .as_str()
            .unwrap()
            .starts_with("myhost://open?path="));
        assert!(custom["app_deep_link"]
            .as_str()
            .unwrap()
            .ends_with("#t=tok2&k=key2"));
    }

    #[test]
    fn watch_pair_mint_redeem_single_use_expiry_and_revoke() {
        let store = DeviceSyncStore::new(None);

        // Mint room bearer pair code
        let minted = store
            .watch_pair_mint(
                "room_watch_1",
                Some("https://join.goxdive.com/r/room_watch_1"),
                Some("e2ee_key_abc"),
                Some(120),
                Some(1_000_000),
            )
            .unwrap();
        let code = minted["pair_code"].as_str().unwrap().to_string();
        assert_eq!(code.len(), 6);
        assert!(code.chars().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit()));
        assert_eq!(minted["expires_at_ms"], 1_120_000);
        assert_eq!(minted["token_kind"], "room_bearer");
        let tok = minted["watch_room_token"].as_str().unwrap().to_string();

        // Unknown code -> 404
        let (st404, _) = store.watch_pair_redeem("ZZZZZZ", None, Some(1_001_000)).unwrap_err();
        assert_eq!(st404, 404);

        // Redeem once (case-insensitive) -> 200
        let redeemed = store
            .watch_pair_redeem(&code.to_ascii_lowercase(), Some("Apple Watch Ultra"), Some(1_010_000))
            .unwrap();
        assert_eq!(redeemed["watch_room_token"], tok);
        assert_eq!(redeemed["room_id"], "room_watch_1");
        assert_eq!(redeemed["e2ee_key"], "e2ee_key_abc");
        assert_eq!(redeemed["token_kind"], "room_bearer");
        assert_eq!(redeemed["device_name"], "Apple Watch Ultra");

        // Replay consumed code -> 410
        let (st_reused, err_reused) = store
            .watch_pair_redeem(&code, Some("Replay"), Some(1_020_000))
            .unwrap_err();
        assert_eq!(st_reused, 410);
        assert_eq!(err_reused["error"], "PAIR_CODE_CONSUMED");

        // Verify valid token -> 200
        let ok_ver = store.watch_pair_verify(&tok).unwrap();
        assert_eq!(ok_ver["valid"], true);

        // Expired pending code -> 410
        let minted_exp = store
            .watch_pair_mint("room_watch_2", None, None, Some(60), Some(1_000_000))
            .unwrap();
        let exp_code = minted_exp["pair_code"].as_str().unwrap();
        let (st_exp, err_exp) = store
            .watch_pair_redeem(exp_code, None, Some(1_060_000))
            .unwrap_err();
        assert_eq!(st_exp, 410);
        assert_eq!(err_exp["error"], "PAIR_CODE_EXPIRED");

        // Mint second pending code for room_watch_1, then revoke room_watch_1
        let minted_pending = store
            .watch_pair_mint("room_watch_1", None, None, Some(120), Some(1_020_000))
            .unwrap();
        let pending_code = minted_pending["pair_code"].as_str().unwrap();
        let revoked = store.revoke_watch_room("room_watch_1");
        assert_eq!(revoked["ok"], true);
        assert!(revoked["revoked_tokens"].as_u64().unwrap() >= 2);
        assert!(revoked["revoked_codes"].as_u64().unwrap() >= 1);

        // Subsequent verify and redeem return 410 ROOM_REVOKED
        let (st_rev_tok, _) = store.watch_pair_verify(&tok).unwrap_err();
        assert_eq!(st_rev_tok, 410);
        let (st_rev_code, err_rev_code) = store
            .watch_pair_redeem(pending_code, None, Some(1_025_000))
            .unwrap_err();
        assert_eq!(st_rev_code, 410);
        assert_eq!(err_rev_code["error"], "ROOM_REVOKED");
    }

    #[test]
    fn watch_haptic_all_nine_moments_and_debounce() {
        let policy = DeviceMirrorsAndSyncPolicy::default().watch_haptic_feel_moments;
        assert_eq!(policy.moments.len(), 9);
        assert_eq!(policy.repeat_gap_ms, 1500);
        let mut debounce = WatchHapticDebounceState::default();

        let cases: &[(&str, &str, Option<(&str, &str)>, &str)] = &[
            ("ai_needs_you", "normal", None, "ai-needs-you-notice"),
            ("ai_needs_you", "approval", None, "ai-needs-approval"),
            ("ai_needs_you", "urgent", None, "ai-urgent-handoff"),
            ("xdive_confirm_pill", "", Some(("state", "confirmed")), "xdive-confirm-pill-ok"),
            ("xdive_room_peer", "", Some(("state", "joined")), "xdive-peer-arrived"),
            ("xdive_silent_speech", "", Some(("state", "matched")), "xdive-silent-cue-ack"),
            ("xdive_voice_steer", "", Some(("state", "queued_offline")), "xdive-voice-queued"),
            ("xdive_attention", "", Some(("state", "paused")), "xdive-barge-in-paused"),
            ("xdive_room_error", "error", None, "xdive-room-error"),
        ];

        for (i, (event_kind, urgency, extra_kv, expected_id)) in cases.iter().enumerate() {
            let mut extra = BTreeMap::new();
            if let Some((k, v)) = extra_kv {
                extra.insert((*k).to_string(), (*v).to_string());
            }
            let t = 50_000 + (i as i64) * 10;
            let res = build_watch_haptic_payload(
                event_kind,
                urgency,
                Some(&extra),
                t,
                &mut debounce,
                &policy,
            )
            .expect(expected_id);
            assert_eq!(res["dispatched"], true, "{expected_id} should dispatch");
            assert_eq!(res["moment_id"], *expected_id);

            // Within 1500ms repeat_gap_ms, identical moment must debounce
            let dup = build_watch_haptic_payload(
                event_kind,
                urgency,
                Some(&extra),
                t + 400,
                &mut debounce,
                &policy,
            )
            .unwrap();
            assert_eq!(dup["dispatched"], false, "{expected_id} should debounce");
            assert_eq!(dup["debounced"], true);
        }
    }
}

#[test]
fn malformed_output_files_use_embedded_routing_and_audio_capabilities() {
    let root = std::env::temp_dir().join(format!("xdive-routing-files-{}", std::process::id()));
    let data = root.join("tools/say-which-device-has-attention/read-data");
    std::fs::create_dir_all(&data).unwrap();
    let policy: Value = serde_json::from_str(include_str!("../../../tools/say-which-device-has-attention/read-data/output-routing-policy.json")).unwrap();
    let catalog: Value = serde_json::from_str(include_str!("../../../tools/say-which-device-has-attention/read-data/output-sinks-catalog.json")).unwrap();
    for case in ["missing_profile", "empty_event", "bad_type", "empty_capabilities"] {
        let (mut p, mut c) = (policy.clone(), catalog.clone());
        p["lease_ttl_ms"] = json!(4321);
        c["local_audio"]["surface_id"] = json!("test-surface");
        match case {
            "missing_profile" => p["profiles"] = json!({}),
            "empty_event" => p["visual_fallback"]["event"] = json!("  "),
            "bad_type" => {
                p["visual_fallback"] = json!([]);
                c["local_audio"]["capabilities"] = json!([false]);
            }
            _ => c["local_audio"]["capabilities"] = json!([]),
        }
        std::fs::write(data.join("output-routing-policy.json"), p.to_string()).unwrap();
        std::fs::write(data.join("output-sinks-catalog.json"), c.to_string()).unwrap();
        let store = DeviceSyncStore::with_output_roots(None, std::slice::from_ref(&root));
        let loaded = store.output_policy();
        assert_eq!(loaded.visual_fallback.event, "desk:event");
        assert_eq!(loaded.lease_ttl_ms, if case == "empty_capabilities" { 4321 } else { 15000 });
        let plan = store.plan_with_inventory(&json!({}), &json!({"devices":[{"device_uid":"speaker","alive":true}]}));
        assert_eq!(plan.candidates[0].sink.surface_id, if matches!(case, "empty_capabilities" | "bad_type") { "mac" } else { "test-surface" });
    }
    std::fs::remove_dir_all(root).unwrap();
}
