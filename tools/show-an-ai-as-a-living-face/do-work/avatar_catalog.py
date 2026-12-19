"""Open living-avatar driver catalog, BYO asset importer, and creation recipe builder.

Pure, universal, provider-agnostic, and actor-symmetric (works identically for humans,
friends, coworkers, AIs, scripts, or any other actor). All drivers, platform aliases,
extension hints, presets, and guided creation metadata live in DATA (`read-data/`),
never as closed enums or hardcoded vendor/model names in code.
"""

from __future__ import annotations

import copy
import hashlib
import json
import math
from pathlib import Path
from typing import Any
from urllib.parse import unquote, urlparse

try:
    import blake3 as _blake3  # type: ignore[import-not-found]
except Exception:  # pragma: no cover - optional acceleration
    _blake3 = None

HERE = Path(__file__).resolve().parent
TOOL_ROOT = HERE.parent
READ_DATA_DIR = TOOL_ROOT / "read-data"
DEFAULT_DRIVERS_PATH = READ_DATA_DIR / "avatar-drivers.json"
DEFAULT_STYLES_PATH = READ_DATA_DIR / "styles.json"

FORBIDDEN_KEYS = frozenset({"__proto__", "constructor", "prototype", "exec", "shell", "eval"})
BLOCKED_URI_SCHEMES = frozenset({"javascript", "vbscript", "data"})


def _clean_text(value: Any) -> str:
    return value.strip() if isinstance(value, str) else ""


def _assert_no_forbidden_keys(value: Any, path: str = "root") -> None:
    if isinstance(value, dict):
        for key, item in value.items():
            if str(key) in FORBIDDEN_KEYS:
                raise ValueError(f"forbidden key {key!r} at {path}")
            _assert_no_forbidden_keys(item, f"{path}.{key}")
    elif isinstance(value, list):
        for idx, item in enumerate(value):
            _assert_no_forbidden_keys(item, f"{path}[{idx}]")


def canonical_json(value: Any) -> str:
    """Serialize a JSON-compatible value with sorted keys and no whitespace."""
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def hash_bytes(data: bytes) -> dict[str, Any]:
    """Compute SHA-256 (always) and BLAKE3 (when available) content hashes for raw bytes."""
    sha256_hex = hashlib.sha256(data).hexdigest()
    b3_id = f"1f:{_blake3.blake3(data).hexdigest()}" if _blake3 is not None else None
    return {
        "sha256": sha256_hex,
        "blake3": b3_id,
        "bytes": len(data),
    }


def hash_json(value: Any) -> dict[str, Any]:
    """Compute canonical SHA-256 (and optional BLAKE3) for a JSON value."""
    encoded = canonical_json(value).encode("utf-8")
    digest = hash_bytes(encoded)
    return {
        "sha256": digest["sha256"],
        "blake3": digest["blake3"],
    }


def load_driver_catalog(
    catalog_path: str | Path | None = None,
    extra_drivers: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Load the open avatar driver catalog from DATA, optionally overlaying custom drivers."""
    path = Path(catalog_path) if catalog_path is not None else DEFAULT_DRIVERS_PATH
    data = json.loads(path.read_text(encoding="utf-8"))
    _assert_no_forbidden_keys(data, "catalog")
    if extra_drivers:
        _assert_no_forbidden_keys(extra_drivers, "extra_drivers")
        merged = list(data.get("drivers", []))
        index_by_id = {str(row["id"]): idx for idx, row in enumerate(merged) if isinstance(row, dict) and "id" in row}
        for row in extra_drivers:
            if not isinstance(row, dict) or not _clean_text(row.get("id")):
                raise ValueError("each extra driver row must be a dict with a non-empty 'id'")
            row_copy = copy.deepcopy(row)
            row_id = _clean_text(row_copy["id"])
            row_copy["id"] = row_id
            if row_id in index_by_id:
                merged[index_by_id[row_id]] = row_copy
            else:
                index_by_id[row_id] = len(merged)
                merged.append(row_copy)
        data["drivers"] = merged
    return data


def normalize_platform(platform: str | None, catalog: dict[str, Any] | None = None) -> str:
    """Normalize a platform string using DATA aliases; unknown strings pass through unchanged."""
    raw = _clean_text(platform).lower()
    if not raw:
        return "unknown"
    cat = catalog if catalog is not None else load_driver_catalog()
    aliases = cat.get("platform_aliases") or {}
    return str(aliases.get(raw, raw)).strip().lower()


def _driver_compatibility(
    driver: dict[str, Any],
    asset_kind: str,
    norm_platform: str,
    ram_gb: float,
    local_only: bool,
    catalog: dict[str, Any],
    available_drivers: set[str] | None = None,
) -> tuple[bool, list[str], bool, bool]:
    """Return (compatible, skip_reasons, exact_asset_match, exact_platform_match)."""
    reasons: list[str] = []
    driver_id = _clean_text(driver.get("id"))

    if available_drivers is not None and driver_id not in available_drivers:
        reasons.append("weights_unavailable")

    if local_only and not bool(driver.get("local_capable", False)):
        reasons.append("not_local_capable")

    min_ram = float(driver.get("min_ram_gb", 0) or 0)
    if ram_gb < min_ram:
        reasons.append(f"insufficient_ram:{ram_gb:g}<{min_ram:g}")

    raw_platforms = [str(p).strip().lower() for p in (driver.get("platforms") or [])]
    norm_platforms = {
        "*" if p == "*" else normalize_platform(p, catalog)
        for p in raw_platforms
        if p
    }
    exact_platform = norm_platform in norm_platforms
    if not exact_platform and "*" not in norm_platforms:
        reasons.append(f"unsupported_platform:{norm_platform}")

    input_kinds = {str(k).strip().lower() for k in (driver.get("input_asset_kinds") or []) if str(k).strip()}
    exact_asset = asset_kind in input_kinds
    if not exact_asset and "*" not in input_kinds:
        reasons.append(f"unsupported_asset_kind:{asset_kind}")

    return (len(reasons) == 0, reasons, exact_asset, exact_platform)


def _driver_score(driver: dict[str, Any], exact_asset: bool, exact_platform: bool) -> tuple[float, int, int, int, float, float]:
    raw_priority = driver.get("priority")
    if raw_priority is not None:
        effective_priority = float(raw_priority)
    else:
        effective_priority = 50.0 if exact_asset else 20.0
    return (
        effective_priority,
        1 if exact_asset else 0,
        1 if bool(driver.get("audio_driven", False)) else 0,
        1 if exact_platform else 0,
        float(driver.get("realtime_fps", 0) or 0),
        -float(driver.get("min_ram_gb", 0) or 0),
    )


def select_driver(
    asset_kind: str,
    platform: str,
    ram_gb: float | int,
    preferred_driver_id: str | None = None,
    local_only: bool = True,
    *,
    catalog: dict[str, Any] | None = None,
    available_drivers: list[str] | set[str] | None = None,
) -> dict[str, Any]:
    """Deterministically pick the best matching avatar driver from DATA and walk fallbacks cleanly."""
    cat = catalog if catalog is not None else load_driver_catalog()
    _assert_no_forbidden_keys(cat, "catalog")
    drivers = [row for row in (cat.get("drivers") or []) if isinstance(row, dict) and _clean_text(row.get("id"))]
    by_id = {_clean_text(row["id"]): row for row in drivers}

    norm_asset = _clean_text(asset_kind).lower() or "*"
    norm_platform = normalize_platform(platform, cat)
    try:
        ram_value = float(ram_gb)
    except (TypeError, ValueError):
        ram_value = 0.0
    if not math.isfinite(ram_value) or ram_value < 0:
        ram_value = 0.0

    avail_set = {str(item).strip() for item in available_drivers} if available_drivers is not None else None
    fallback_trace: list[dict[str, str]] = []

    pref = _clean_text(preferred_driver_id)
    if pref and pref.lower() != "auto":
        visited: set[str] = set()
        curr_id: str | None = pref
        while curr_id:
            if curr_id in visited:
                fallback_trace.append({"driver_id": curr_id, "skipped_reason": "fallback_cycle"})
                break
            visited.add(curr_id)
            candidate = by_id.get(curr_id)
            if candidate is None:
                fallback_trace.append({"driver_id": curr_id, "skipped_reason": "unknown_driver"})
                break
            ok, reasons, _, _ = _driver_compatibility(
                candidate, norm_asset, norm_platform, ram_value, bool(local_only), cat, avail_set
            )
            if ok:
                return {
                    "driver_id": _clean_text(candidate["id"]),
                    "driver": copy.deepcopy(candidate),
                    "selected_via": "preferred" if curr_id == pref else "fallback_chain",
                    "normalized_platform": norm_platform,
                    "asset_kind": norm_asset,
                    "ram_gb": ram_value,
                    "local_only": bool(local_only),
                    "fallback_trace": fallback_trace,
                }
            fallback_trace.append({"driver_id": curr_id, "skipped_reason": ",".join(reasons)})
            next_id = _clean_text(candidate.get("fallback_driver_id"))
            curr_id = next_id or None

    compatible: list[tuple[tuple[float, int, int, int, float, float], dict[str, Any]]] = []
    skipped_relevant: list[tuple[float, str, str]] = []

    for row in drivers:
        ok, reasons, exact_asset, exact_platform = _driver_compatibility(
            row, norm_asset, norm_platform, ram_value, bool(local_only), cat, avail_set
        )
        if ok:
            compatible.append((_driver_score(row, exact_asset, exact_platform), row))
        elif exact_asset and (exact_platform or "*" in {str(p).strip() for p in (row.get("platforms") or [])}):
            skipped_relevant.append((float(row.get("priority", 0) or 0), _clean_text(row["id"]), ",".join(reasons)))

    skipped_relevant.sort(key=lambda item: (-item[0], item[1]))
    seen_trace = {item["driver_id"] for item in fallback_trace}
    for _, drv_id, reason in skipped_relevant:
        if drv_id not in seen_trace:
            fallback_trace.append({"driver_id": drv_id, "skipped_reason": reason})
            seen_trace.add(drv_id)

    if not compatible:
        return {
            "driver_id": None,
            "driver": None,
            "selected_via": "none",
            "normalized_platform": norm_platform,
            "asset_kind": norm_asset,
            "ram_gb": ram_value,
            "local_only": bool(local_only),
            "fallback_trace": fallback_trace,
        }

    compatible.sort(key=lambda item: (item[0], _clean_text(item[1]["id"])), reverse=True)
    winner = compatible[0][1]
    return {
        "driver_id": _clean_text(winner["id"]),
        "driver": copy.deepcopy(winner),
        "selected_via": "auto" if not pref or pref.lower() == "auto" else "fallback_auto",
        "normalized_platform": norm_platform,
        "asset_kind": norm_asset,
        "ram_gb": ram_value,
        "local_only": bool(local_only),
        "fallback_trace": fallback_trace,
    }


def list_presets(
    *,
    asset_kind: str | None = None,
    styles_path: str | Path | None = None,
    catalog: dict[str, Any] | None = None,
) -> list[dict[str, Any]]:
    """List open avatar presets from styles.json and catalog extra_presets."""
    cat = catalog if catalog is not None else load_driver_catalog()
    s_path = Path(styles_path) if styles_path is not None else DEFAULT_STYLES_PATH
    presets: list[dict[str, Any]] = []
    seen_ids: set[str] = set()

    if s_path.is_file():
        kind_defaults = cat.get("preset_kind_default_drivers") or {}
        style_rows = json.loads(s_path.read_text(encoding="utf-8"))
        for row in style_rows:
            if not isinstance(row, dict) or not _clean_text(row.get("id")):
                continue
            preset_id = _clean_text(row["id"])
            raw_kind = _clean_text(row.get("kind")).lower() or "procedural"
            licence = row.get("licence")
            license_name = licence.get("name") if isinstance(licence, dict) else licence
            rec_driver = _clean_text(kind_defaults.get(raw_kind)) or "auto"
            presets.append(
                {
                    "preset_id": preset_id,
                    "name": _clean_text(row.get("name")) or preset_id,
                    "asset_kind": raw_kind,
                    "source_ref": f"read-data/styles.json#{preset_id}",
                    "source": copy.deepcopy(row.get("source")) if row.get("source") is not None else None,
                    "recommended_driver_id": rec_driver,
                    "license": license_name,
                    "local_only_ready": True,
                }
            )
            seen_ids.add(preset_id)

    for row in cat.get("extra_presets") or []:
        if not isinstance(row, dict) or not _clean_text(row.get("id")):
            continue
        preset_id = _clean_text(row["id"])
        if preset_id in seen_ids:
            continue
        presets.append(
            {
                "preset_id": preset_id,
                "name": _clean_text(row.get("name")) or preset_id,
                "asset_kind": _clean_text(row.get("asset_kind")).lower() or "procedural",
                "description": _clean_text(row.get("description")),
                "source_ref": _clean_text(row.get("source_ref")) or f"preset:{preset_id}",
                "source": None,
                "recommended_driver_id": _clean_text(row.get("recommended_driver_id")) or "auto",
                "license": "original",
                "local_only_ready": bool(row.get("local_only_ready", True)),
            }
        )
        seen_ids.add(preset_id)

    if asset_kind is not None:
        wanted = _clean_text(asset_kind).lower()
        presets = [p for p in presets if p["asset_kind"] == wanted]

    return presets


def choose_preset_avatar(
    actor_id: str,
    preset_id: str,
    *,
    actor_kind: str | None = None,
    label: str | None = None,
    preferred_driver_id: str | None = None,
    platform: str | None = None,
    ram_gb: float | int | None = None,
    local_only: bool = True,
    made_by: str | None = None,
    metadata: dict[str, Any] | None = None,
    catalog: dict[str, Any] | None = None,
    styles_path: str | Path | None = None,
) -> dict[str, Any]:
    """Bind any preset avatar to any actor (human, friend, coworker, AI, raccoon, etc.)."""
    clean_actor = _clean_text(actor_id)
    if not clean_actor:
        raise ValueError("actor_id must be a non-empty string")
    clean_preset = _clean_text(preset_id)
    if not clean_preset:
        raise ValueError("preset_id must be a non-empty string")
    if metadata is not None:
        _assert_no_forbidden_keys(metadata, "metadata")

    cat = catalog if catalog is not None else load_driver_catalog()
    presets = list_presets(styles_path=styles_path, catalog=cat)
    chosen = next((row for row in presets if row["preset_id"] == clean_preset), None)
    if chosen is None:
        raise ValueError(f"unknown preset_id: {clean_preset!r}")

    pref_driver = _clean_text(preferred_driver_id) or _clean_text(chosen.get("recommended_driver_id")) or "auto"
    resolved_driver = (
        select_driver(
            chosen["asset_kind"],
            platform,
            ram_gb if ram_gb is not None else 16,
            preferred_driver_id=pref_driver,
            local_only=local_only,
            catalog=cat,
        )
        if platform is not None
        else None
    )

    identity_payload = {
        "origin": "preset",
        "preset_id": chosen["preset_id"],
        "asset_kind": chosen["asset_kind"],
        "source_ref": chosen["source_ref"],
    }
    digest = hash_json(identity_payload)
    clean_actor_kind = _clean_text(actor_kind) or "unspecified"

    return {
        "schema_version": "1.0.0",
        "format": "avatar-asset-portable",
        "asset_id": f"avatar:{clean_actor}:{digest['sha256'][:12]}",
        "actor_id": clean_actor,
        "actor_kind": clean_actor_kind,
        "origin": "preset",
        "preset_id": chosen["preset_id"],
        "asset_kind": chosen["asset_kind"],
        "label": _clean_text(label) or chosen["name"],
        "source": {
            "uri": chosen["source_ref"],
            "source_kind": "preset",
            "extension": "",
        },
        "content_identity": {
            "sha256": digest["sha256"],
            "blake3": digest["blake3"],
            "bytes": None,
            "verified_bytes": False,
        },
        "preferred_driver_id": pref_driver,
        "resolved_driver": resolved_driver,
        "made_by": _clean_text(made_by) or clean_actor,
        "profile_attachment_path": "identity.avatar_asset",
        "metadata": copy.deepcopy(metadata) if metadata is not None else {},
    }


def _inspect_source(source_path_or_url: str) -> tuple[str, Path | None, str, str]:
    """Validate source path or URL; return (source_kind, local_path, normalized_uri, extension)."""
    raw = _clean_text(source_path_or_url)
    if not raw:
        raise ValueError("source_path_or_url must be a non-empty string")
    if any(ord(ch) < 32 for ch in raw):
        raise ValueError("source_path_or_url contains control characters")

    parsed = urlparse(raw)
    scheme = (parsed.scheme or "").lower()
    if scheme in BLOCKED_URI_SCHEMES:
        raise ValueError(f"blocked URI scheme: {scheme!r}")

    if scheme in ("http", "https"):
        if not parsed.netloc:
            raise ValueError("remote URL must include a hostname")
        ext = Path(unquote(parsed.path)).suffix.lower()
        return ("remote_url", None, raw, ext)

    if scheme == "file":
        local_path = Path(unquote(parsed.path)).expanduser()
        return ("local_file", local_path, str(local_path), local_path.suffix.lower())

    if scheme and len(scheme) > 1:
        raise ValueError(f"unsupported URI scheme: {scheme!r}")

    local_path = Path(raw).expanduser()
    return ("local_file", local_path, str(local_path), local_path.suffix.lower())


def import_avatar_asset(
    actor_id: str,
    source_path_or_url: str,
    asset_kind: str,
    label: str | None = None,
    *,
    actor_kind: str | None = None,
    preferred_driver_id: str = "auto",
    made_by: str | None = None,
    metadata: dict[str, Any] | None = None,
    catalog: dict[str, Any] | None = None,
    platform: str | None = None,
    ram_gb: float | int | None = None,
    local_only: bool = True,
) -> dict[str, Any]:
    """Validate and register ANY user-supplied avatar asset (photo, video, VRM/GLB, sprite, or custom kind)."""
    clean_actor = _clean_text(actor_id)
    if not clean_actor:
        raise ValueError("actor_id must be a non-empty string")
    if metadata is not None:
        _assert_no_forbidden_keys(metadata, "metadata")

    cat = catalog if catalog is not None else load_driver_catalog()
    source_kind, local_path, normalized_uri, ext = _inspect_source(source_path_or_url)

    clean_kind = _clean_text(asset_kind).lower()
    if not clean_kind:
        raise ValueError("asset_kind must be a non-empty string")
    if clean_kind == "auto":
        ext_map = cat.get("extension_asset_kinds") or {}
        inferred = _clean_text(ext_map.get(ext)).lower()
        if not inferred:
            raise ValueError(f"cannot infer asset_kind from extension {ext!r}; supply an explicit asset_kind")
        clean_kind = inferred

    if source_kind == "local_file":
        assert local_path is not None
        if not local_path.exists() or not local_path.is_file():
            raise FileNotFoundError(f"avatar asset file not found: {local_path}")
        raw_bytes = local_path.read_bytes()
        if len(raw_bytes) == 0:
            raise ValueError(f"avatar asset file is empty: {local_path}")
        digest = hash_bytes(raw_bytes)
        content_identity = {
            "sha256": digest["sha256"],
            "blake3": digest["blake3"],
            "bytes": digest["bytes"],
            "verified_bytes": True,
        }
        default_label = local_path.stem or local_path.name
        canonical_uri = str(local_path.resolve())
    else:
        url_bytes = normalized_uri.encode("utf-8")
        digest = hash_bytes(url_bytes)
        content_identity = {
            "sha256": digest["sha256"],
            "blake3": digest["blake3"],
            "bytes": None,
            "verified_bytes": False,
        }
        default_label = Path(unquote(urlparse(normalized_uri).path)).stem or "Remote Avatar"
        canonical_uri = normalized_uri

    pref_driver = _clean_text(preferred_driver_id) or "auto"
    resolved_driver = (
        select_driver(
            clean_kind,
            platform,
            ram_gb if ram_gb is not None else 16,
            preferred_driver_id=pref_driver,
            local_only=local_only,
            catalog=cat,
        )
        if platform is not None
        else None
    )

    clean_actor_kind = _clean_text(actor_kind) or "unspecified"
    return {
        "schema_version": "1.0.0",
        "format": "avatar-asset-portable",
        "asset_id": f"avatar:{clean_actor}:{content_identity['sha256'][:12]}",
        "actor_id": clean_actor,
        "actor_kind": clean_actor_kind,
        "origin": "byo",
        "asset_kind": clean_kind,
        "label": _clean_text(label) or default_label,
        "source": {
            "uri": canonical_uri,
            "source_kind": source_kind,
            "extension": ext,
        },
        "content_identity": content_identity,
        "preferred_driver_id": pref_driver,
        "resolved_driver": resolved_driver,
        "made_by": _clean_text(made_by) or clean_actor,
        "profile_attachment_path": "identity.avatar_asset",
        "metadata": copy.deepcopy(metadata) if metadata is not None else {},
    }


def build_avatar_creation_recipe(
    actor_id: str,
    description: str,
    style_ref: str | None = None,
    generator_id: str | None = None,
    driver_id: str = "auto",
    *,
    actor_kind: str | None = None,
    asset_kind: str = "photo",
    label: str | None = None,
    platform: str | None = None,
    ram_gb: float | int | None = None,
    local_only: bool = True,
    aspect_ratio: str = "1:1",
    framing: str = "head-and-shoulders",
    made_by: str | None = None,
    metadata: dict[str, Any] | None = None,
    catalog: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Build a provider-agnostic describe-and-create avatar recipe with guided flow metadata."""
    clean_actor = _clean_text(actor_id)
    if not clean_actor:
        raise ValueError("actor_id must be a non-empty string")
    clean_desc = _clean_text(description)
    if not clean_desc:
        raise ValueError("description must be a non-empty string")
    clean_asset_kind = _clean_text(asset_kind).lower()
    if not clean_asset_kind:
        raise ValueError("asset_kind must be a non-empty string")
    if metadata is not None:
        _assert_no_forbidden_keys(metadata, "metadata")

    clean_style_ref: str | None = None
    if style_ref is not None and _clean_text(style_ref):
        candidate_ref = _clean_text(style_ref)
        ref_scheme = (urlparse(candidate_ref).scheme or "").lower()
        if ref_scheme in BLOCKED_URI_SCHEMES:
            raise ValueError(f"blocked URI scheme in style_ref: {ref_scheme!r}")
        clean_style_ref = candidate_ref

    cat = catalog if catalog is not None else load_driver_catalog()
    guided_flow = copy.deepcopy(cat.get("guided_creation_flow") or {})
    clean_generator = _clean_text(generator_id)
    if not clean_generator or clean_generator.lower() == "auto":
        clean_generator = "configured-default"

    clean_driver = _clean_text(driver_id) or "auto"
    resolved_driver = (
        select_driver(
            clean_asset_kind,
            platform,
            ram_gb if ram_gb is not None else 16,
            preferred_driver_id=clean_driver,
            local_only=local_only,
            catalog=cat,
        )
        if platform is not None
        else None
    )

    clean_actor_kind = _clean_text(actor_kind) or "unspecified"
    prompt_spec = {
        "description": clean_desc,
        "style_ref": clean_style_ref,
        "framing": _clean_text(framing) or "head-and-shoulders",
        "aspect_ratio": _clean_text(aspect_ratio) or "1:1",
        "lip_sync_ready_guidance": list(guided_flow.get("lip_sync_framing_tips") or []),
    }

    digest_input = {
        "actor_id": clean_actor,
        "actor_kind": clean_actor_kind,
        "target_asset_kind": clean_asset_kind,
        "generator_id": clean_generator,
        "prompt_spec": prompt_spec,
        "requested_driver_id": clean_driver,
    }
    digest = hash_json(digest_input)

    return {
        "schema_version": "1.0.0",
        "format": "avatar-creation-recipe",
        "recipe_id": f"avatar-recipe:{clean_actor}:{digest['sha256'][:12]}",
        "actor_id": clean_actor,
        "actor_kind": clean_actor_kind,
        "origin": "describe_and_create",
        "label": _clean_text(label) or clean_desc[:64],
        "target_asset_kind": clean_asset_kind,
        "generator": {
            "generator_id": clean_generator,
            "provider_agnostic": True,
        },
        "prompt_spec": prompt_spec,
        "driver": {
            "requested_driver_id": clean_driver,
            "resolved": resolved_driver,
        },
        "guided_flow": guided_flow,
        "content_identity": digest,
        "made_by": _clean_text(made_by) or clean_actor,
        "profile_attachment_path": "identity.avatar_asset",
        "metadata": copy.deepcopy(metadata) if metadata is not None else {},
    }


def attach_avatar_to_profile_identity(
    profile: dict[str, Any],
    avatar_asset: dict[str, Any],
) -> dict[str, Any]:
    """Immutably attach a portable AvatarAsset record to a person-profile dict under identity.avatar_asset."""
    if not isinstance(profile, dict):
        raise ValueError("profile must be a dict")
    if not isinstance(avatar_asset, dict):
        raise ValueError("avatar_asset must be a dict")
    _assert_no_forbidden_keys(profile, "profile")
    _assert_no_forbidden_keys(avatar_asset, "avatar_asset")

    out = copy.deepcopy(profile)
    identity = out.get("identity")
    if not isinstance(identity, dict):
        identity = {}
        out["identity"] = identity
    identity["avatar_asset"] = copy.deepcopy(avatar_asset)
    return out
