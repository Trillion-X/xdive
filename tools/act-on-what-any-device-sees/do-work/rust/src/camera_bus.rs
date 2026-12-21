//! OBS-safe SharedCameraBus coordinator (`camera_bus.py` 100% parity + 1000x upgrades).
//! - Strictly excludes OBS Virtual Camera, Sony, Cam Link, Elgato, Canon EOS, Blackmagic, NDI,
//!   and any user-configured open-DATA exclusion patterns (case-insensitive substring + glob `*`/`?`).
//! - Refcounts subscribers so hands, eye gaze, blink, face blendshapes, head motion, and lip reading
//!   share ONE open camera session with zero-copy `Arc<FramePayload>` fan-out and immediate release
//!   when subscriber count drops to 0.
//! - Pattern 2 lifecycle (`Stopped` <-> `Active` <-> `Idle`), Pattern 5 validated config,
//!   Pattern 30 bounded `VecDeque` recent-frame ring buffer, Pattern 81 open modality/provider keys.

use crate::error::{check_finite, VisionEngineError};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeSet, HashMap, VecDeque};
use std::fs;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

pub const DEFAULT_MAX_RECENT_FRAMES: usize = 64;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CameraDevice {
    pub unique_id: String,
    pub name: String,
    #[serde(default)]
    pub model_id: String,
    #[serde(default)]
    pub is_built_in: bool,
    #[serde(default)]
    pub is_external: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CameraResolution {
    #[serde(default = "default_res_w")]
    pub width: u32,
    #[serde(default = "default_res_h")]
    pub height: u32,
}

fn default_res_w() -> u32 {
    640
}
fn default_res_h() -> u32 {
    480
}

impl Default for CameraResolution {
    fn default() -> Self {
        Self {
            width: default_res_w(),
            height: default_res_h(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CameraBusSettings {
    #[serde(default)]
    pub preferred_device_uid: Option<String>,
    #[serde(default = "default_true")]
    pub fallback_to_builtin: bool,
    #[serde(default = "default_exclude_patterns")]
    pub exclude_device_patterns: Vec<String>,
    #[serde(default)]
    pub resolution: CameraResolution,
    #[serde(default = "default_pixel_format")]
    pub pixel_format: String,
    #[serde(default = "default_fps_active")]
    pub fps_active: f64,
    #[serde(default = "default_fps_idle")]
    pub fps_idle: f64,
    #[serde(default = "default_idle_after_ms")]
    pub idle_after_ms: f64,
    #[serde(default = "default_true")]
    pub stop_camera_when_zero_subscribers: bool,
    #[serde(default = "default_release_timeout_ms")]
    pub release_timeout_ms: f64,
}

fn default_true() -> bool {
    true
}
fn default_pixel_format() -> String {
    "420v".into()
}
fn default_fps_active() -> f64 {
    30.0
}
fn default_fps_idle() -> f64 {
    15.0
}
fn default_idle_after_ms() -> f64 {
    8000.0
}
fn default_release_timeout_ms() -> f64 {
    150.0
}
fn default_exclude_patterns() -> Vec<String> {
    [
        "OBS Virtual",
        "Cam Link",
        "Elgato",
        "Sony",
        "Canon EOS",
        "Blackmagic",
        "NDI",
        "Virtual Camera",
        "Snap Camera",
        "mmhmm",
    ]
    .iter()
    .map(|s| (*s).to_string())
    .collect()
}

impl Default for CameraBusSettings {
    fn default() -> Self {
        Self {
            preferred_device_uid: None,
            fallback_to_builtin: true,
            exclude_device_patterns: default_exclude_patterns(),
            resolution: CameraResolution::default(),
            pixel_format: default_pixel_format(),
            fps_active: default_fps_active(),
            fps_idle: default_fps_idle(),
            idle_after_ms: default_idle_after_ms(),
            stop_camera_when_zero_subscribers: true,
            release_timeout_ms: default_release_timeout_ms(),
        }
    }
}

impl CameraBusSettings {
    pub fn validate(&self) -> Result<(), VisionEngineError> {
        if !self.fps_active.is_finite() || self.fps_active <= 0.0 || self.fps_active > 240.0 {
            return Err(VisionEngineError::InvalidConfig {
                field: "camera_bus.fps_active".into(),
                detail: format!("must be in (0, 240], got {}", self.fps_active),
            });
        }
        if !self.fps_idle.is_finite() || self.fps_idle <= 0.0 || self.fps_idle > self.fps_active {
            return Err(VisionEngineError::InvalidConfig {
                field: "camera_bus.fps_idle".into(),
                detail: format!("must be in (0, fps_active], got {}", self.fps_idle),
            });
        }
        if !self.idle_after_ms.is_finite() || self.idle_after_ms < 0.0 {
            return Err(VisionEngineError::InvalidConfig {
                field: "camera_bus.idle_after_ms".into(),
                detail: format!("must be finite >= 0, got {}", self.idle_after_ms),
            });
        }
        if self.resolution.width == 0 || self.resolution.height == 0 {
            return Err(VisionEngineError::InvalidConfig {
                field: "camera_bus.resolution".into(),
                detail: "width and height must be > 0".into(),
            });
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CameraBusRootConfig {
    #[serde(default = "default_bus_schema")]
    pub schema: String,
    #[serde(default)]
    pub camera_bus: CameraBusSettings,
    #[serde(default)]
    pub active_providers: HashMap<String, String>,
    #[serde(default)]
    pub providers: HashMap<String, Value>,
}

fn default_bus_schema() -> String {
    "trillion.camera-bus.v1".into()
}

impl Default for CameraBusRootConfig {
    fn default() -> Self {
        Self {
            schema: default_bus_schema(),
            camera_bus: CameraBusSettings::default(),
            active_providers: HashMap::new(),
            providers: HashMap::new(),
        }
    }
}

impl CameraBusRootConfig {
    pub fn from_path(path: impl AsRef<Path>) -> Result<Self, VisionEngineError> {
        let p = path.as_ref();
        let raw = fs::read_to_string(p).map_err(|e| VisionEngineError::IoError {
            path: p.display().to_string(),
            detail: e.to_string(),
        })?;
        Self::from_json_str(&raw)
    }

    pub fn from_json_str(raw: &str) -> Result<Self, VisionEngineError> {
        let v: Value = serde_json::from_str(raw).map_err(|e| VisionEngineError::SerializationError {
            detail: e.to_string(),
        })?;
        let cfg: Self = if v.get("camera_bus").and_then(|x| x.as_object()).is_some() {
            serde_json::from_value(v).map_err(|e| VisionEngineError::SerializationError {
                detail: e.to_string(),
            })?
        } else {
            let inner: CameraBusSettings =
                serde_json::from_value(v).map_err(|e| VisionEngineError::SerializationError {
                    detail: e.to_string(),
                })?;
            Self {
                schema: default_bus_schema(),
                camera_bus: inner,
                active_providers: HashMap::new(),
                providers: HashMap::new(),
            }
        };
        cfg.camera_bus.validate()?;
        Ok(cfg)
    }
}

/// Simple glob matcher supporting `*` and `?` (case-insensitive after lowercasing).
fn glob_match(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = text.chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star_idx: Option<usize> = None;
    let mut match_ti = 0usize;
    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star_idx = Some(pi);
            match_ti = ti;
            pi += 1;
        } else if let Some(s) = star_idx {
            pi = s + 1;
            match_ti += 1;
            ti = match_ti;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

/// Return true if `device` matches ANY open-DATA exclusion pattern (case-insensitive).
pub fn is_device_excluded(device: &CameraDevice, exclude_patterns: &[String]) -> bool {
    let haystacks = [
        device.name.to_lowercase(),
        device.model_id.to_lowercase(),
        device.unique_id.to_lowercase(),
    ];
    for raw in exclude_patterns {
        let pat = raw.trim().to_lowercase();
        if pat.is_empty() {
            continue;
        }
        if pat.contains('*') || pat.contains('?') {
            let wrapped = format!("*{pat}*");
            if haystacks.iter().any(|h| glob_match(&wrapped, h)) {
                return true;
            }
        } else if haystacks.iter().any(|h| h.contains(&pat)) {
            return true;
        }
    }
    false
}

/// Select ONE safe camera obeying DATA exclusions (never OBS/Sony/virtual stream cameras).
pub fn select_safe_camera(
    devices: &[CameraDevice],
    config: &CameraBusRootConfig,
) -> Option<CameraDevice> {
    let bus_cfg = &config.camera_bus;
    let eligible: Vec<&CameraDevice> = devices
        .iter()
        .filter(|d| !is_device_excluded(d, &bus_cfg.exclude_device_patterns))
        .collect();
    if eligible.is_empty() {
        return None;
    }
    if let Some(ref pref) = bus_cfg.preferred_device_uid {
        let trimmed = pref.trim();
        if !trimmed.is_empty() {
            if let Some(&d) = eligible.iter().find(|d| d.unique_id == trimmed) {
                return Some(d.clone());
            }
        }
    }
    if bus_cfg.fallback_to_builtin {
        if let Some(&d) = eligible.iter().find(|d| d.is_built_in) {
            return Some(d.clone());
        }
        if let Some(&d) = eligible.iter().find(|d| {
            let low = d.name.to_lowercase();
            low.contains("facetime") || low.contains("macbook") || low.contains("built-in")
        }) {
            return Some(d.clone());
        }
    }
    Some(eligible[0].clone())
}

// ---------------------------------------------------------------------------
// Pattern 2: Camera Bus Lifecycle State
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CameraBusState {
    Stopped,
    Active,
    Idle,
}

impl CameraBusState {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Stopped => "stopped",
            Self::Active => "active",
            Self::Idle => "idle",
        }
    }

    pub fn transition(self, next: Self) -> Result<Self, VisionEngineError> {
        let ok = matches!(
            (self, next),
            (Self::Stopped, Self::Active)
                | (Self::Stopped, Self::Stopped)
                | (Self::Active, Self::Active)
                | (Self::Active, Self::Idle)
                | (Self::Active, Self::Stopped)
                | (Self::Idle, Self::Active)
                | (Self::Idle, Self::Idle)
                | (Self::Idle, Self::Stopped)
        );
        if ok {
            Ok(next)
        } else {
            Err(VisionEngineError::InvalidStateTransition {
                from: self.as_str().into(),
                to: next.as_str().into(),
                reason: "camera bus cannot enter Idle directly from Stopped".into(),
            })
        }
    }
}

#[derive(Debug, Clone)]
pub struct FramePayload {
    pub width: u32,
    pub height: u32,
    pub pixel_format: String,
    pub bytes: Vec<u8>,
}

#[derive(Debug, Clone)]
pub struct FramePacket {
    pub sequence: u64,
    pub timestamp_ms: f64,
    pub device_uid: String,
    pub frame: Arc<FramePayload>, // Zero-copy shared read-only handle across subscribers!
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FrameSummary {
    pub sequence: u64,
    pub timestamp_ms: f64,
    pub device_uid: String,
    pub width: u32,
    pub height: u32,
    pub byte_len: usize,
    pub ref_count: usize,
}

struct SubscriberEntry {
    consumer_id: String,
    modalities: BTreeSet<String>,
    callback: Option<Arc<dyn Fn(&FramePacket) + Send + Sync>>,
}

static SUB_COUNTER: AtomicU64 = AtomicU64::new(1);

pub type ListDevicesFn = Arc<dyn Fn() -> Result<Vec<CameraDevice>, String> + Send + Sync>;
pub type OpenDeviceFn =
    Arc<dyn Fn(&CameraDevice, &CameraBusSettings) -> Result<(), String> + Send + Sync>;
pub type CloseDeviceFn = Arc<dyn Fn(&CameraDevice) + Send + Sync>;

pub struct SharedCameraBus {
    config: CameraBusRootConfig,
    available_devices: Vec<CameraDevice>,
    state: CameraBusState,
    subscribers: HashMap<String, SubscriberEntry>,
    active_device: Option<CameraDevice>,
    sequence: u64,
    open_count: u64,
    close_count: u64,
    current_fps: f64,
    last_activity_ms: f64,
    recent_frames: VecDeque<FrameSummary>,
    max_recent_frames: usize,
    list_devices_fn: Option<ListDevicesFn>,
    open_device_fn: Option<OpenDeviceFn>,
    close_device_fn: Option<CloseDeviceFn>,
}

impl SharedCameraBus {
    pub fn new(
        config: CameraBusRootConfig,
        available_devices: Vec<CameraDevice>,
    ) -> Result<Self, VisionEngineError> {
        config.camera_bus.validate()?;
        let fps = config.camera_bus.fps_active;
        Ok(Self {
            config,
            available_devices,
            state: CameraBusState::Stopped,
            subscribers: HashMap::new(),
            active_device: None,
            sequence: 0,
            open_count: 0,
            close_count: 0,
            current_fps: fps,
            last_activity_ms: 0.0,
            recent_frames: VecDeque::with_capacity(DEFAULT_MAX_RECENT_FRAMES),
            max_recent_frames: DEFAULT_MAX_RECENT_FRAMES,
            list_devices_fn: None,
            open_device_fn: None,
            close_device_fn: None,
        })
    }

    pub fn set_list_devices_fn(&mut self, f: Option<ListDevicesFn>) {
        self.list_devices_fn = f;
    }

    pub fn set_open_device_fn(&mut self, f: Option<OpenDeviceFn>) {
        self.open_device_fn = f;
    }

    pub fn set_close_device_fn(&mut self, f: Option<CloseDeviceFn>) {
        self.close_device_fn = f;
    }

    pub fn with_hooks(
        mut self,
        list_devices_fn: Option<ListDevicesFn>,
        open_device_fn: Option<OpenDeviceFn>,
        close_device_fn: Option<CloseDeviceFn>,
    ) -> Self {
        self.list_devices_fn = list_devices_fn;
        self.open_device_fn = open_device_fn;
        self.close_device_fn = close_device_fn;
        self
    }

    pub fn set_available_devices(&mut self, devices: Vec<CameraDevice>) {
        self.available_devices = devices;
    }

    pub fn is_running(&self) -> bool {
        self.active_device.is_some()
    }

    pub fn state(&self) -> CameraBusState {
        self.state
    }

    pub fn active_device(&self) -> Option<&CameraDevice> {
        self.active_device.as_ref()
    }

    pub fn subscriber_count(&self) -> usize {
        self.subscribers.len()
    }

    pub fn open_count(&self) -> u64 {
        self.open_count
    }

    pub fn close_count(&self) -> u64 {
        self.close_count
    }

    pub fn current_fps(&self) -> f64 {
        self.current_fps
    }

    pub fn active_modalities(&self) -> BTreeSet<String> {
        let mut out = BTreeSet::new();
        for sub in self.subscribers.values() {
            for m in &sub.modalities {
                out.insert(m.clone());
            }
        }
        out
    }

    pub fn recent_frames(&self) -> &VecDeque<FrameSummary> {
        &self.recent_frames
    }

    pub fn subscribe(
        &mut self,
        consumer_id: impl Into<String>,
        modalities: impl IntoIterator<Item = String>,
        now_ms: f64,
        callback: Option<Arc<dyn Fn(&FramePacket) + Send + Sync>>,
    ) -> Result<String, VisionEngineError> {
        let now_ms = check_finite(now_ms, "now_ms")?;
        let seq = SUB_COUNTER.fetch_add(1, Ordering::Relaxed);
        let token = format!("sub:{seq:012x}");
        let mods: BTreeSet<String> = modalities.into_iter().collect();

        if self.active_device.is_none() {
            if let Some(ref list_fn) = self.list_devices_fn {
                let devices = list_fn().map_err(|detail| VisionEngineError::DeviceHookError {
                    detail: format!("list_devices_fn failed: {detail}"),
                })?;
                self.available_devices = devices;
            }
            let chosen = select_safe_camera(&self.available_devices, &self.config).ok_or_else(
                || VisionEngineError::NoSafeCameraAvailable {
                    detail: "No non-excluded camera available (OBS/Sony/virtual stream cameras excluded by DATA)".into(),
                },
            )?;
            let next_state = self.state.transition(CameraBusState::Active)?;
            // Pattern 2 atomicity: invoke hardware open hook BEFORE committing state/subscribers.
            if let Some(ref open_fn) = self.open_device_fn {
                open_fn(&chosen, &self.config.camera_bus).map_err(|detail| {
                    VisionEngineError::DeviceHookError {
                        detail: format!("open_device_fn failed for '{}': {detail}", chosen.unique_id),
                    }
                })?;
            }
            self.state = next_state;
            self.active_device = Some(chosen);
            self.open_count += 1;
        } else {
            self.state = self.state.transition(CameraBusState::Active)?;
        }

        self.current_fps = self.config.camera_bus.fps_active;
        self.last_activity_ms = now_ms;
        self.subscribers.insert(
            token.clone(),
            SubscriberEntry {
                consumer_id: consumer_id.into(),
                modalities: mods,
                callback,
            },
        );
        Ok(token)
    }

    pub fn unsubscribe(&mut self, token: &str) -> bool {
        let removed = self.subscribers.remove(token).is_some();
        if self.subscribers.is_empty() && self.config.camera_bus.stop_camera_when_zero_subscribers {
            self.stop_locked();
        }
        removed
    }

    pub fn publish_frame(
        &mut self,
        frame: Arc<FramePayload>,
        timestamp_ms: f64,
    ) -> Result<Option<FramePacket>, VisionEngineError> {
        let timestamp_ms = check_finite(timestamp_ms, "timestamp_ms")?;
        let Some(ref dev) = self.active_device else {
            return Ok(None);
        };
        if self.subscribers.is_empty() {
            return Ok(None);
        }
        self.sequence += 1;
        let packet = FramePacket {
            sequence: self.sequence,
            timestamp_ms,
            device_uid: dev.unique_id.clone(),
            frame: Arc::clone(&frame),
        };
        let callbacks: Vec<Arc<dyn Fn(&FramePacket) + Send + Sync>> = self
            .subscribers
            .values()
            .filter_map(|s| s.callback.as_ref().map(Arc::clone))
            .collect();
        for cb in &callbacks {
            cb(&packet);
        }
        if self.recent_frames.len() >= self.max_recent_frames {
            self.recent_frames.pop_front();
        }
        self.recent_frames.push_back(FrameSummary {
            sequence: packet.sequence,
            timestamp_ms: packet.timestamp_ms,
            device_uid: packet.device_uid.clone(),
            width: packet.frame.width,
            height: packet.frame.height,
            byte_len: packet.frame.bytes.len(),
            ref_count: Arc::strong_count(&packet.frame),
        });
        Ok(Some(packet))
    }

    pub fn evaluate_idle(&mut self, now_ms: f64) -> Result<bool, VisionEngineError> {
        let now_ms = check_finite(now_ms, "now_ms")?;
        if self.active_device.is_none() || self.subscribers.is_empty() {
            return Ok(false);
        }
        if self.state != CameraBusState::Idle
            && (now_ms - self.last_activity_ms) >= self.config.camera_bus.idle_after_ms
        {
            self.state = self.state.transition(CameraBusState::Idle)?;
            self.current_fps = self.config.camera_bus.fps_idle;
        }
        Ok(self.state == CameraBusState::Idle)
    }

    pub fn note_activity(&mut self, now_ms: f64) -> Result<(), VisionEngineError> {
        let now_ms = check_finite(now_ms, "now_ms")?;
        self.last_activity_ms = now_ms;
        if self.state == CameraBusState::Idle {
            self.state = self.state.transition(CameraBusState::Active)?;
            self.current_fps = self.config.camera_bus.fps_active;
        }
        Ok(())
    }

    pub fn stop_all(&mut self) {
        self.subscribers.clear();
        self.stop_locked();
    }

    fn stop_locked(&mut self) {
        let Some(dev) = self.active_device.take() else {
            return;
        };
        if let Some(ref close_fn) = self.close_device_fn {
            close_fn(&dev);
        }
        self.state = CameraBusState::Stopped;
        self.close_count += 1;
    }

    pub fn status_snapshot(&self) -> Value {
        let consumers: Vec<&str> = self
            .subscribers
            .values()
            .map(|s| s.consumer_id.as_str())
            .collect();
        serde_json::json!({
            "state": self.state.as_str(),
            "is_running": self.is_running(),
            "active_device": self.active_device,
            "subscriber_count": self.subscriber_count(),
            "consumers": consumers,
            "active_modalities": self.active_modalities(),
            "open_count": self.open_count,
            "close_count": self.close_count,
            "current_fps": self.current_fps,
            "sequence": self.sequence,
        })
    }
}
