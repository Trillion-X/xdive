//! Pattern 1: Structured Error Taxonomy for `keep-a-space-board`.

use serde::{Deserialize, Serialize};
use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpaceBoardErrorCode {
    // 1xxx: Configuration & Ingress Guards
    InvalidConfig,
    NonFiniteValue,
    InvalidDimensions,
    UnsupportedUnit,

    // 2xxx: Catalogue Spatial Placement
    UnsupportedMountSurface,
    UnknownBookmark,
    FloorMountRequired,
    OutOfRoomBounds,
    InsufficientFrontClearance,
    CollisionWithExistingItem,
    NoCollisionFreeSlot,
    UnknownAnchor,

    // 3xxx: 3D Model Validation & LOD Budgets
    UnsupportedExtension,
    MissingAsset,
    InvalidMagicHeader,
    TruncatedGlbHeader,
    UnsupportedGltfVersion,
    GlbLengthMismatch,
    InvalidGltfJson,
    InvalidGltfSchema,
    InvalidObjData,
    UnknownLodTier,
    TriangleBudgetExceeded,
    ByteBudgetExceeded,
    TextureBudgetExceeded,
    MissingItemKind,

    // 4xxx: Layer I/O (Export / Import / Recipe / Mind Map)
    UnsupportedExportFormat,
    UnsupportedImportFormat,
    UndetectableBoardFormat,
    InvalidRecipeSchema,
    FfmpegUnavailable,
    VideoExportFailed,
    EmptyUtterance,

    // 5xxx: Space Board Store & Persistence
    ItemNotFound,
    ItemLocked,
    InvalidLayoutMode,
    IoError,
    SerializationError,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SpaceBoardError {
    pub code: SpaceBoardErrorCode,
    pub reason_code: String,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub details: Option<serde_json::Value>,
}

impl SpaceBoardError {
    pub fn new(
        code: SpaceBoardErrorCode,
        reason_code: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        Self {
            code,
            reason_code: reason_code.into(),
            message: message.into(),
            details: None,
        }
    }

    pub fn with_details(mut self, details: serde_json::Value) -> Self {
        self.details = Some(details);
        self
    }

    pub fn code_string(&self) -> &'static str {
        match self.code {
            SpaceBoardErrorCode::InvalidConfig => "E1001",
            SpaceBoardErrorCode::NonFiniteValue => "E1002",
            SpaceBoardErrorCode::InvalidDimensions => "E1003",
            SpaceBoardErrorCode::UnsupportedUnit => "E1004",

            SpaceBoardErrorCode::UnsupportedMountSurface => "E2001",
            SpaceBoardErrorCode::UnknownBookmark => "E2002",
            SpaceBoardErrorCode::FloorMountRequired => "E2003",
            SpaceBoardErrorCode::OutOfRoomBounds => "E2004",
            SpaceBoardErrorCode::InsufficientFrontClearance => "E2005",
            SpaceBoardErrorCode::CollisionWithExistingItem => "E2006",
            SpaceBoardErrorCode::NoCollisionFreeSlot => "E2007",
            SpaceBoardErrorCode::UnknownAnchor => "E2008",

            SpaceBoardErrorCode::UnsupportedExtension => "E3001",
            SpaceBoardErrorCode::MissingAsset => "E3002",
            SpaceBoardErrorCode::InvalidMagicHeader => "E3003",
            SpaceBoardErrorCode::TruncatedGlbHeader => "E3004",
            SpaceBoardErrorCode::UnsupportedGltfVersion => "E3005",
            SpaceBoardErrorCode::GlbLengthMismatch => "E3006",
            SpaceBoardErrorCode::InvalidGltfJson => "E3007",
            SpaceBoardErrorCode::InvalidGltfSchema => "E3008",
            SpaceBoardErrorCode::InvalidObjData => "E3009",
            SpaceBoardErrorCode::UnknownLodTier => "E3010",
            SpaceBoardErrorCode::TriangleBudgetExceeded => "E3011",
            SpaceBoardErrorCode::ByteBudgetExceeded => "E3012",
            SpaceBoardErrorCode::TextureBudgetExceeded => "E3013",
            SpaceBoardErrorCode::MissingItemKind => "E3014",

            SpaceBoardErrorCode::UnsupportedExportFormat => "E4001",
            SpaceBoardErrorCode::UnsupportedImportFormat => "E4002",
            SpaceBoardErrorCode::UndetectableBoardFormat => "E4003",
            SpaceBoardErrorCode::InvalidRecipeSchema => "E4004",
            SpaceBoardErrorCode::FfmpegUnavailable => "E4005",
            SpaceBoardErrorCode::VideoExportFailed => "E4006",
            SpaceBoardErrorCode::EmptyUtterance => "E4007",

            SpaceBoardErrorCode::ItemNotFound => "E5001",
            SpaceBoardErrorCode::ItemLocked => "E5002",
            SpaceBoardErrorCode::InvalidLayoutMode => "E5003",
            SpaceBoardErrorCode::IoError => "E5004",
            SpaceBoardErrorCode::SerializationError => "E5005",
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(
            self.code,
            SpaceBoardErrorCode::IoError | SpaceBoardErrorCode::VideoExportFailed
        )
    }

    pub fn is_fatal(&self) -> bool {
        matches!(
            self.code,
            SpaceBoardErrorCode::InvalidConfig | SpaceBoardErrorCode::MissingItemKind
        )
    }

    pub fn remediation(&self) -> &'static str {
        match self.code {
            SpaceBoardErrorCode::InvalidConfig => "Fix SpaceBoardConfig bounds and re-validate",
            SpaceBoardErrorCode::NonFiniteValue => "Supply finite numeric coordinates and dimensions",
            SpaceBoardErrorCode::InvalidDimensions => "Supply strictly positive dimensions",
            SpaceBoardErrorCode::UnsupportedUnit => "Use a length unit configured in catalogue-placement.json",
            SpaceBoardErrorCode::UnsupportedMountSurface => "Use a configured mount_surface (floor, wall, tabletop, ceiling)",
            SpaceBoardErrorCode::UnknownBookmark => "Add the bookmark before placing or fit-checking it",
            SpaceBoardErrorCode::FloorMountRequired => "Place floor-mounted items at z_m = 0.0",
            SpaceBoardErrorCode::OutOfRoomBounds => "Move or rotate the item to stay inside room bounds",
            SpaceBoardErrorCode::InsufficientFrontClearance => "Leave required front walkway clearance for this category",
            SpaceBoardErrorCode::CollisionWithExistingItem => "Move the item or use find_non_colliding_position",
            SpaceBoardErrorCode::NoCollisionFreeSlot => "Choose a smaller item or free space in the room",
            SpaceBoardErrorCode::UnknownAnchor => "Use a valid anchor name (center, north_wall, south_wall, east_wall, west_wall, nw_corner, ne_corner, sw_corner, se_corner)",
            SpaceBoardErrorCode::UnsupportedExtension => "Use a 3D extension registered in model3d-item-policy.json",
            SpaceBoardErrorCode::MissingAsset => "Verify the 3D asset file exists at the provided path",
            SpaceBoardErrorCode::InvalidMagicHeader => "Provide a valid binary file matching its extension magic header",
            SpaceBoardErrorCode::TruncatedGlbHeader => "Provide a complete >= 12 byte GLB/VRM binary",
            SpaceBoardErrorCode::UnsupportedGltfVersion => "Export the model as glTF 2.0",
            SpaceBoardErrorCode::GlbLengthMismatch => "Re-export the GLB so its header length matches byte size",
            SpaceBoardErrorCode::InvalidGltfJson | SpaceBoardErrorCode::InvalidGltfSchema => "Provide valid glTF 2.0 JSON with an 'asset' object",
            SpaceBoardErrorCode::InvalidObjData => "Provide valid Wavefront OBJ UTF-8 text containing at least one vertex ('v ')",
            SpaceBoardErrorCode::UnknownLodTier => "Use a configured LOD tier from model3d-item-policy.json",
            SpaceBoardErrorCode::TriangleBudgetExceeded => "Decimate mesh triangles to fit the selected LOD tier",
            SpaceBoardErrorCode::ByteBudgetExceeded => "Compress asset or select a higher LOD tier budget",
            SpaceBoardErrorCode::TextureBudgetExceeded => "Downscale textures to fit the LOD max_texture_px budget",
            SpaceBoardErrorCode::MissingItemKind => "Ensure item-kinds.json defines the required item kind",
            SpaceBoardErrorCode::UnsupportedExportFormat => "Use one of: recipe, png, pdf, video",
            SpaceBoardErrorCode::UnsupportedImportFormat => "Use one of: auto, excalidraw, figma, miro",
            SpaceBoardErrorCode::UndetectableBoardFormat => "Pass fmt explicitly as 'excalidraw', 'figma', or 'miro'",
            SpaceBoardErrorCode::InvalidRecipeSchema => "Ensure recipe JSON conforms to trillion.screen-layer.recipe.v1",
            SpaceBoardErrorCode::FfmpegUnavailable => "Install ffmpeg on PATH to enable MP4 video export",
            SpaceBoardErrorCode::VideoExportFailed => "Inspect ffmpeg stderr and retry video export",
            SpaceBoardErrorCode::EmptyUtterance => "Provide non-empty voice utterance text",
            SpaceBoardErrorCode::ItemNotFound => "Check item_id exists on the board",
            SpaceBoardErrorCode::ItemLocked => "Unlock the item as the lock owner before mutating it",
            SpaceBoardErrorCode::InvalidLayoutMode => "Use layout 'grid', 'flow', or 'timeline'",
            SpaceBoardErrorCode::IoError => "Check filesystem permissions and retry",
            SpaceBoardErrorCode::SerializationError => "Check JSON structure and field types",
        }
    }

    pub fn to_json_value(&self) -> serde_json::Value {
        serde_json::json!({
            "error": true,
            "code": self.code_string(),
            "reason_code": self.reason_code,
            "message": self.message,
            "remediation": self.remediation(),
            "retryable": self.is_retryable(),
            "fatal": self.is_fatal(),
            "details": self.details,
        })
    }
}

impl fmt::Display for SpaceBoardError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{}:{}] {}", self.code_string(), self.reason_code, self.message)
    }
}

impl std::error::Error for SpaceBoardError {}

/// Pattern 12: Ingress finite number guard.
#[inline]
pub fn require_finite(val: f64, name: &str) -> Result<f64, SpaceBoardError> {
    if !val.is_finite() {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::NonFiniteValue,
            "non_finite_value",
            format!("{name} must be finite, got {val}"),
        ));
    }
    Ok(val)
}

/// Pattern 12: Ingress strictly-positive finite guard.
#[inline]
pub fn require_positive(val: f64, name: &str) -> Result<f64, SpaceBoardError> {
    if !val.is_finite() || val <= 0.0 {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidDimensions,
            "invalid_positive_value",
            format!("{name} must be finite and > 0, got {val}"),
        ));
    }
    Ok(val)
}
