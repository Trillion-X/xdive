//! Pure deterministic pixel-locked coordinate math for shared screens and surfaces.
//!
//! 100% numeric parity with `do-work/surface_coords.py`, `do-work/surface_coords.mjs`,
//! and `app/Sources/XdiveClient/UI/SurfaceTileBridge.swift`.
//!
//! Architecture patterns enforced:
//! - Pattern 1: Structured Error Taxonomy (`SurfaceBridgeError`)
//! - Pattern 12: Data Integrity Guards (strict NaN/Infinity & positive-dimension checks at ingress)
//! - Pattern 81: Open overlay primitive mapper registry (String keys + extensible custom handlers)

use crate::errors::{assert_finite, assert_positive, SurfaceBridgeError, SurfaceBridgeErrorCode};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::BTreeMap;
use std::sync::Arc;

const BOUND_EPS: f64 = 1e-9;

#[inline]
pub fn clamp01(value: f64) -> f64 {
    if !value.is_finite() {
        return 0.0;
    }
    value.clamp(0.0, 1.0)
}

/// Rendered video rectangle inside a viewer container using `object-fit: contain`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct ContainedRect {
    pub offset_x: f64,
    pub offset_y: f64,
    pub render_w: f64,
    pub render_h: f64,
    pub scale: f64,
}

/// Host surface bounds mirroring `surface_coords.py#SurfaceBounds` and `SurfaceTileBridge.swift#SurfaceCoordBounds`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct SurfaceBounds {
    pub origin_x: f64,
    pub origin_y: f64,
    pub width_pt: f64,
    pub height_pt: f64,
    pub backing_scale: f64,
    pub stream_w: f64,
    pub stream_h: f64,
}

impl SurfaceBounds {
    pub fn new(
        origin_x: f64,
        origin_y: f64,
        width_pt: f64,
        height_pt: f64,
        backing_scale: f64,
        stream_w: Option<f64>,
        stream_h: Option<f64>,
    ) -> Result<Self, SurfaceBridgeError> {
        let ox = assert_finite(origin_x, "origin_x")?;
        let oy = assert_finite(origin_y, "origin_y")?;
        let wp = assert_positive(width_pt, "width_pt")?;
        let hp = assert_positive(height_pt, "height_pt")?;
        let bs = assert_positive(backing_scale, "backing_scale")?;
        let sw = assert_positive(stream_w.unwrap_or(wp * bs), "stream_w")?;
        let sh = assert_positive(stream_h.unwrap_or(hp * bs), "stream_h")?;
        Ok(Self {
            origin_x: ox,
            origin_y: oy,
            width_pt: wp,
            height_pt: hp,
            backing_scale: bs,
            stream_w: sw,
            stream_h: sh,
        })
    }

    pub fn validate(&self) -> Result<(), SurfaceBridgeError> {
        let _ = Self::new(
            self.origin_x,
            self.origin_y,
            self.width_pt,
            self.height_pt,
            self.backing_scale,
            Some(self.stream_w),
            Some(self.stream_h),
        )?;
        Ok(())
    }
}

/// Viewer viewport dimensions supporting `{width, height}`, `{viewer_w, viewer_h}`, `{w, h}`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct ViewerRect {
    pub width: f64,
    pub height: f64,
}

impl ViewerRect {
    pub fn from_json(val: &Value) -> Result<Self, SurfaceBridgeError> {
        let obj = val.as_object().ok_or_else(|| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::InvalidBounds,
                "INVALID_VIEWER_RECT",
                "viewer_rect must be a JSON object",
            )
        })?;
        let w = pick_f64_req(obj, &["width", "viewer_w", "w"], "viewer_w")?;
        let h = pick_f64_req(obj, &["height", "viewer_h", "h"], "viewer_h")?;
        Ok(Self {
            width: assert_positive(w, "viewer_w")?,
            height: assert_positive(h, "viewer_h")?,
        })
    }
}

fn missing_field(name: &str) -> SurfaceBridgeError {
    SurfaceBridgeError::new(
        SurfaceBridgeErrorCode::MissingField,
        "MISSING_FIELD",
        format!("missing required numeric field '{name}'"),
    )
}

fn pick_f64_opt(obj: &Map<String, Value>, keys: &[&str]) -> Result<Option<f64>, SurfaceBridgeError> {
    for &k in keys {
        if let Some(v) = obj.get(k) {
            if v.is_null() {
                continue;
            }
            if v.is_boolean() || !v.is_number() {
                return Err(SurfaceBridgeError::new(
                    SurfaceBridgeErrorCode::NonFiniteValue,
                    "NON_NUMERIC_VALUE",
                    format!("{k} must be a finite number, got {v}"),
                ));
            }
            let f = v.as_f64().ok_or_else(|| {
                SurfaceBridgeError::new(
                    SurfaceBridgeErrorCode::NonFiniteValue,
                    "NON_FINITE_VALUE",
                    format!("{k} must be a finite number, got {v}"),
                )
            })?;
            return Ok(Some(assert_finite(f, k)?));
        }
    }
    Ok(None)
}

fn pick_f64_req(obj: &Map<String, Value>, keys: &[&str], name: &str) -> Result<f64, SurfaceBridgeError> {
    pick_f64_opt(obj, keys)?.ok_or_else(|| missing_field(name))
}

/// Normalize a JSON object (camelCase or snake_case, matching Python/JS/Swift) into `SurfaceBounds`.
pub fn normalize_surface_bounds(val: &Value) -> Result<SurfaceBounds, SurfaceBridgeError> {
    let obj = val.as_object().ok_or_else(|| {
        SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::InvalidBounds,
            "INVALID_BOUNDS",
            "surface_bounds must be a JSON object",
        )
    })?;
    let origin_x = pick_f64_opt(obj, &["originX", "origin_x"])?.unwrap_or(0.0);
    let origin_y = pick_f64_opt(obj, &["originY", "origin_y"])?.unwrap_or(0.0);
    let backing_scale = pick_f64_opt(obj, &["backingScale", "backing_scale"])?.unwrap_or(1.0);
    let width_pt = pick_f64_req(obj, &["widthPt", "width_pt", "width"], "width_pt")?;
    let height_pt = pick_f64_req(obj, &["heightPt", "height_pt", "height"], "height_pt")?;
    let stream_w = pick_f64_opt(obj, &["streamW", "stream_w"])?;
    let stream_h = pick_f64_opt(obj, &["streamH", "stream_h"])?;
    SurfaceBounds::new(
        origin_x,
        origin_y,
        width_pt,
        height_pt,
        backing_scale,
        stream_w,
        stream_h,
    )
}

/// Compute the rendered video rectangle inside a viewer container using `object-fit: contain`.
pub fn compute_contained_rect(
    viewer_w: f64,
    viewer_h: f64,
    stream_w: f64,
    stream_h: f64,
) -> Result<ContainedRect, SurfaceBridgeError> {
    let vw = assert_positive(viewer_w, "viewer_w")?;
    let vh = assert_positive(viewer_h, "viewer_h")?;
    let sw = assert_positive(stream_w, "stream_w")?;
    let sh = assert_positive(stream_h, "stream_h")?;

    let scale = (vw / sw).min(vh / sh);
    let render_w = sw * scale;
    let render_h = sh * scale;
    let offset_x = (vw - render_w) / 2.0;
    let offset_y = (vh - render_h) / 2.0;
    Ok(ContainedRect {
        offset_x,
        offset_y,
        render_w,
        render_h,
        scale,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct ViewerToNormalizedResult {
    pub u: f64,
    pub v: f64,
    pub inside_video: bool,
    pub render_rect: ContainedRect,
}

/// Map viewer viewport `(vx, vy)` into normalized `(u, v)` accounting for letterboxing/pillarboxing.
pub fn viewer_to_normalized(
    vx: f64,
    vy: f64,
    viewer_w: f64,
    viewer_h: f64,
    stream_w: f64,
    stream_h: f64,
    clamp: bool,
) -> Result<ViewerToNormalizedResult, SurfaceBridgeError> {
    let x = assert_finite(vx, "vx")?;
    let y = assert_finite(vy, "vy")?;
    let rect = compute_contained_rect(viewer_w, viewer_h, stream_w, stream_h)?;
    let raw_u = (x - rect.offset_x) / rect.render_w;
    let raw_v = (y - rect.offset_y) / rect.render_h;
    let inside_video = (-BOUND_EPS..=1.0 + BOUND_EPS).contains(&raw_u)
        && (-BOUND_EPS..=1.0 + BOUND_EPS).contains(&raw_v);
    let u = if clamp || inside_video {
        clamp01(raw_u)
    } else {
        raw_u
    };
    let v = if clamp || inside_video {
        clamp01(raw_v)
    } else {
        raw_v
    };
    Ok(ViewerToNormalizedResult {
        u,
        v,
        inside_video,
        render_rect: rect,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct NormalizedToViewerResult {
    pub vx: f64,
    pub vy: f64,
    pub render_rect: ContainedRect,
}

/// Map normalized `(u, v)` into viewer viewport `(vx, vy)`.
pub fn normalized_to_viewer(
    u: f64,
    v: f64,
    viewer_w: f64,
    viewer_h: f64,
    stream_w: f64,
    stream_h: f64,
    clamp: bool,
) -> Result<NormalizedToViewerResult, SurfaceBridgeError> {
    let fu = assert_finite(u, "u")?;
    let fv = assert_finite(v, "v")?;
    let nu = if clamp { clamp01(fu) } else { fu };
    let nv = if clamp { clamp01(fv) } else { fv };
    let rect = compute_contained_rect(viewer_w, viewer_h, stream_w, stream_h)?;
    Ok(NormalizedToViewerResult {
        vx: rect.offset_x + nu * rect.render_w,
        vy: rect.offset_y + nv * rect.render_h,
        render_rect: rect,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct MappedHostPoint {
    pub u: f64,
    pub v: f64,
    pub screen_x: f64,
    pub screen_y: f64,
    pub local_x: f64,
    pub local_y: f64,
    pub pixel_x: f64,
    pub pixel_y: f64,
    pub stream_x: f64,
    pub stream_y: f64,
}

/// Map normalized `(u, v)` to host desktop logical points, Retina pixels, and stream pixels.
pub fn normalized_to_host(
    u: f64,
    v: f64,
    bounds: &SurfaceBounds,
    clamp: bool,
) -> Result<MappedHostPoint, SurfaceBridgeError> {
    bounds.validate()?;
    let fu = assert_finite(u, "u")?;
    let fv = assert_finite(v, "v")?;
    let nu = if clamp { clamp01(fu) } else { fu };
    let nv = if clamp { clamp01(fv) } else { fv };

    let local_x = nu * bounds.width_pt;
    let local_y = nv * bounds.height_pt;
    let screen_x = bounds.origin_x + local_x;
    let screen_y = bounds.origin_y + local_y;
    let pixel_x = local_x * bounds.backing_scale;
    let pixel_y = local_y * bounds.backing_scale;
    let stream_x = nu * bounds.stream_w;
    let stream_y = nv * bounds.stream_h;
    Ok(MappedHostPoint {
        u: nu,
        v: nv,
        screen_x,
        screen_y,
        local_x,
        local_y,
        pixel_x,
        pixel_y,
        stream_x,
        stream_y,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct HostToNormalizedResult {
    pub u: f64,
    pub v: f64,
    pub inside_surface: bool,
}

/// Map global host screen points `(screen_x, screen_y)` back to normalized `(u, v)`.
pub fn host_to_normalized(
    screen_x: f64,
    screen_y: f64,
    bounds: &SurfaceBounds,
    clamp: bool,
) -> Result<HostToNormalizedResult, SurfaceBridgeError> {
    bounds.validate()?;
    let sx = assert_finite(screen_x, "screen_x")?;
    let sy = assert_finite(screen_y, "screen_y")?;
    let raw_u = (sx - bounds.origin_x) / bounds.width_pt;
    let raw_v = (sy - bounds.origin_y) / bounds.height_pt;
    let inside_surface = (-BOUND_EPS..=1.0 + BOUND_EPS).contains(&raw_u)
        && (-BOUND_EPS..=1.0 + BOUND_EPS).contains(&raw_v);
    let u = if clamp || inside_surface {
        clamp01(raw_u)
    } else {
        raw_u
    };
    let v = if clamp || inside_surface {
        clamp01(raw_v)
    } else {
        raw_v
    };
    Ok(HostToNormalizedResult {
        u,
        v,
        inside_surface,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct ViewerToHostResult {
    #[serde(flatten)]
    pub host: MappedHostPoint,
    pub inside_video: bool,
    pub render_rect: ContainedRect,
}

/// Combined viewer `(vx, vy)` -> normalized `(u, v)` -> host coordinates.
pub fn viewer_to_host(
    vx: f64,
    vy: f64,
    viewer: ViewerRect,
    bounds: &SurfaceBounds,
    clamp: bool,
) -> Result<ViewerToHostResult, SurfaceBridgeError> {
    bounds.validate()?;
    let norm = viewer_to_normalized(
        vx,
        vy,
        viewer.width,
        viewer.height,
        bounds.stream_w,
        bounds.stream_h,
        clamp,
    )?;
    let host = normalized_to_host(norm.u, norm.v, bounds, true)?;
    Ok(ViewerToHostResult {
        host,
        inside_video: norm.inside_video,
        render_rect: norm.render_rect,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct HostToViewerResult {
    pub vx: f64,
    pub vy: f64,
    pub render_rect: ContainedRect,
    pub u: f64,
    pub v: f64,
    pub inside_surface: bool,
}

/// Combined host `(screen_x, screen_y)` -> normalized `(u, v)` -> viewer `(vx, vy)`.
pub fn host_to_viewer(
    screen_x: f64,
    screen_y: f64,
    viewer: ViewerRect,
    bounds: &SurfaceBounds,
    clamp: bool,
) -> Result<HostToViewerResult, SurfaceBridgeError> {
    bounds.validate()?;
    let norm = host_to_normalized(screen_x, screen_y, bounds, clamp)?;
    let vpos = normalized_to_viewer(
        norm.u,
        norm.v,
        viewer.width,
        viewer.height,
        bounds.stream_w,
        bounds.stream_h,
        clamp,
    )?;
    Ok(HostToViewerResult {
        vx: vpos.vx,
        vy: vpos.vy,
        render_rect: vpos.render_rect,
        u: norm.u,
        v: norm.v,
        inside_surface: norm.inside_surface,
    })
}

// ---------------------------------------------------------------------------
// Pattern 81: Open Overlay Primitive Mapper Registry (ZERO closed enum)
// ---------------------------------------------------------------------------

pub type PrimitiveMapperFn =
    Arc<dyn Fn(&Map<String, Value>, &SurfaceBounds) -> Result<Value, SurfaceBridgeError> + Send + Sync>;

pub struct OverlayPrimitiveRegistry {
    handlers: BTreeMap<String, PrimitiveMapperFn>,
}

impl Default for OverlayPrimitiveRegistry {
    fn default() -> Self {
        let mut reg = Self {
            handlers: BTreeMap::new(),
        };
        let point_mapper: PrimitiveMapperFn = Arc::new(|ev, b| {
            let u = pick_f64_req(ev, &["u"], "u")?;
            let v = pick_f64_req(ev, &["v"], "v")?;
            let pt = normalized_to_host(u, v, b, true)?;
            Ok(merge_point(ev, &pt))
        });
        for k in ["cursor", "pointer", "label"] {
            reg.register(k, Arc::clone(&point_mapper));
        }

        reg.register(
            "circle",
            Arc::new(|ev, b| {
                let u = pick_f64_req(ev, &["u"], "u")?;
                let v = pick_f64_req(ev, &["v"], "v")?;
                let pt = normalized_to_host(u, v, b, true)?;
                let radius_norm = assert_positive(
                    pick_f64_opt(ev, &["radius_norm", "radiusNorm"])?.unwrap_or(0.03),
                    "radius_norm",
                )?;
                let mut out = merge_point_map(ev, &pt);
                out.insert(
                    "radius_pt".into(),
                    Value::from(radius_norm * b.width_pt.min(b.height_pt)),
                );
                out.insert(
                    "radius_stream".into(),
                    Value::from(radius_norm * b.stream_w.min(b.stream_h)),
                );
                Ok(Value::Object(out))
            }),
        );

        let segment_mapper: PrimitiveMapperFn = Arc::new(|ev, b| {
            let u1 = pick_f64_req(ev, &["u1"], "u1")?;
            let v1 = pick_f64_req(ev, &["v1"], "v1")?;
            let u2 = pick_f64_req(ev, &["u2"], "u2")?;
            let v2 = pick_f64_req(ev, &["v2"], "v2")?;
            let p1 = normalized_to_host(u1, v1, b, true)?;
            let p2 = normalized_to_host(u2, v2, b, true)?;
            let mut out = ev.clone();
            out.insert("screen_x1".into(), Value::from(p1.screen_x));
            out.insert("screen_y1".into(), Value::from(p1.screen_y));
            out.insert("screen_x2".into(), Value::from(p2.screen_x));
            out.insert("screen_y2".into(), Value::from(p2.screen_y));
            out.insert("stream_x1".into(), Value::from(p1.stream_x));
            out.insert("stream_y1".into(), Value::from(p1.stream_y));
            out.insert("stream_x2".into(), Value::from(p2.stream_x));
            out.insert("stream_y2".into(), Value::from(p2.stream_y));
            Ok(Value::Object(out))
        });
        for k in ["arrow", "line"] {
            reg.register(k, Arc::clone(&segment_mapper));
        }

        reg.register(
            "box",
            Arc::new(|ev, b| {
                let u = pick_f64_req(ev, &["u"], "u")?;
                let v = pick_f64_req(ev, &["v"], "v")?;
                let p = normalized_to_host(u, v, b, true)?;
                let w_norm = assert_positive(
                    pick_f64_req(ev, &["w_norm", "wNorm"], "w_norm")?,
                    "w_norm",
                )?;
                let h_norm = assert_positive(
                    pick_f64_req(ev, &["h_norm", "hNorm"], "h_norm")?,
                    "h_norm",
                )?;
                let mut out = merge_point_map(ev, &p);
                out.insert("width_pt".into(), Value::from(w_norm * b.width_pt));
                out.insert("height_pt".into(), Value::from(h_norm * b.height_pt));
                out.insert("width_stream".into(), Value::from(w_norm * b.stream_w));
                out.insert("height_stream".into(), Value::from(h_norm * b.stream_h));
                Ok(Value::Object(out))
            }),
        );

        reg.register(
            "stroke",
            Arc::new(|ev, b| {
                let pts = ev
                    .get("points")
                    .and_then(|v| v.as_array())
                    .filter(|arr| arr.len() >= 2)
                    .ok_or_else(|| {
                        SurfaceBridgeError::new(
                            SurfaceBridgeErrorCode::InvalidStrokePoints,
                            "INVALID_STROKE_POINTS",
                            "stroke requires at least 2 normalized points",
                        )
                    })?;
                let mut mapped_points = Vec::with_capacity(pts.len());
                for pt in pts {
                    let (u, v) = if let Some(arr) = pt.as_array() {
                        if arr.len() < 2 {
                            return Err(SurfaceBridgeError::new(
                                SurfaceBridgeErrorCode::InvalidStrokePoints,
                                "INVALID_STROKE_POINT",
                                format!("invalid stroke point: {pt}"),
                            ));
                        }
                        if arr[0].is_boolean() || !arr[0].is_number() || arr[1].is_boolean() || !arr[1].is_number() {
                            return Err(SurfaceBridgeError::new(
                                SurfaceBridgeErrorCode::NonFiniteValue,
                                "NON_NUMERIC_STROKE_POINT",
                                format!("stroke point coordinates must be numeric: {pt}"),
                            ));
                        }
                        let u = arr[0].as_f64().ok_or_else(|| missing_field("stroke.u"))?;
                        let v = arr[1].as_f64().ok_or_else(|| missing_field("stroke.v"))?;
                        (u, v)
                    } else if let Some(obj) = pt.as_object() {
                        let u = pick_f64_req(obj, &["u"], "stroke.u")?;
                        let v = pick_f64_req(obj, &["v"], "stroke.v")?;
                        (u, v)
                    } else {
                        return Err(SurfaceBridgeError::new(
                            SurfaceBridgeErrorCode::InvalidStrokePoints,
                            "INVALID_STROKE_POINT",
                            format!("invalid stroke point: {pt}"),
                        ));
                    };
                    let mp = normalized_to_host(u, v, b, true)?;
                    let mp_val = serde_json::to_value(mp).map_err(|e| {
                        SurfaceBridgeError::new(
                            SurfaceBridgeErrorCode::SerializationError,
                            "SERIALIZE_ERROR",
                            e.to_string(),
                        )
                    })?;
                    mapped_points.push(mp_val);
                }
                let mut out = ev.clone();
                out.insert("mapped_points".into(), Value::Array(mapped_points));
                Ok(Value::Object(out))
            }),
        );

        let passthrough: PrimitiveMapperFn = Arc::new(|ev, _b| Ok(Value::Object(ev.clone())));
        for k in ["erase", "clear"] {
            reg.register(k, Arc::clone(&passthrough));
        }
        reg
    }
}

impl OverlayPrimitiveRegistry {
    pub fn register(&mut self, kind: impl Into<String>, handler: PrimitiveMapperFn) {
        self.handlers.insert(kind.into().to_ascii_lowercase(), handler);
    }

    pub fn map_overlay_primitive_to_host(
        &self,
        event: &Value,
        bounds: &SurfaceBounds,
    ) -> Result<Value, SurfaceBridgeError> {
        bounds.validate()?;
        let obj = event.as_object().ok_or_else(|| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::MissingField,
                "INVALID_EVENT",
                "overlay event must be a JSON object",
            )
        })?;
        let kind = obj
            .get("kind")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        let handler = self.handlers.get(&kind).ok_or_else(|| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::UnsupportedOverlayPrimitive,
                "UNSUPPORTED_OVERLAY_PRIMITIVE",
                format!("unsupported overlay primitive kind: '{kind}'"),
            )
        })?;
        handler(obj, bounds)
    }
}

fn merge_point_map(ev: &Map<String, Value>, pt: &MappedHostPoint) -> Map<String, Value> {
    let mut out = ev.clone();
    out.insert("u".into(), Value::from(pt.u));
    out.insert("v".into(), Value::from(pt.v));
    out.insert("screen_x".into(), Value::from(pt.screen_x));
    out.insert("screen_y".into(), Value::from(pt.screen_y));
    out.insert("local_x".into(), Value::from(pt.local_x));
    out.insert("local_y".into(), Value::from(pt.local_y));
    out.insert("pixel_x".into(), Value::from(pt.pixel_x));
    out.insert("pixel_y".into(), Value::from(pt.pixel_y));
    out.insert("stream_x".into(), Value::from(pt.stream_x));
    out.insert("stream_y".into(), Value::from(pt.stream_y));
    out
}

fn merge_point(ev: &Map<String, Value>, pt: &MappedHostPoint) -> Value {
    Value::Object(merge_point_map(ev, pt))
}

/// Convenience helper using the default open primitive registry.
pub fn map_overlay_primitive_to_host(
    event: &Value,
    bounds: &SurfaceBounds,
) -> Result<Value, SurfaceBridgeError> {
    OverlayPrimitiveRegistry::default().map_overlay_primitive_to_host(event, bounds)
}
