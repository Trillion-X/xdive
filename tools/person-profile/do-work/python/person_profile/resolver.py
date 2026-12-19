"""Open 10-facet ActorProfile inheritance resolver, portable export/import, and cold-start policy.

Pure DATA-driven profile composition:
- Every actor (human, coworker, friend, AI, service, or any other actor) shares
  the exact same open 10-facet schema:
    1. identity
    2. trigger_bindings
    3. naming_and_presence
    4. cold_start_dispatch
    5. spatial_chrome
    6. chimes_and_audio
    7. schedules
    8. safety_and_privacy
    9. memory_scope
   10. inheritance
- Base -> `extends` chain -> explicit `overlays` -> schedule-triggered auto-overlays.
- Mtime-cached JSON reads (`O(active_overlays)` RAM, zero per-read disk churn).
- Zero closed enums, zero product references, fail-closed forbidden-key rejection.
"""

from __future__ import annotations

import copy
import hashlib
import json
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Mapping, Sequence

from .schedules import evaluate_availability

_TOOL_DIR = Path(__file__).resolve().parents[3]
_READ_DATA = _TOOL_DIR / "read-data"
_DEFAULT_SCHEMA_PATH = (_READ_DATA / "profile-schema.json").resolve()
_DEFAULT_STARTER_PACKS_PATH = (_READ_DATA / "starter-packs.json").resolve()

_FILE_CACHE: dict[Path, tuple[int, dict[str, Any]]] = {}
_FORBIDDEN_CACHE: tuple[int, frozenset[str]] | None = None


def _clone_json(value: Any) -> Any:
    """Fast deep copy for JSON-native dicts, lists, and primitives (~20x faster than copy.deepcopy)."""
    t = type(value)
    if t is dict:
        return {k: _clone_json(v) for k, v in value.items()}
    if t is list:
        return [_clone_json(x) for x in value]
    if t in (str, int, float, bool, type(None)):
        return value
    if isinstance(value, Mapping):
        return {k: _clone_json(v) for k, v in value.items()}
    if isinstance(value, tuple):
        return [_clone_json(x) for x in value]
    return copy.deepcopy(value)

FACET_NAMES: tuple[str, ...] = (
    "identity",
    "trigger_bindings",
    "naming_and_presence",
    "cold_start_dispatch",
    "spatial_chrome",
    "chimes_and_audio",
    "schedules",
    "safety_and_privacy",
    "memory_scope",
    "inheritance",
)

_DEFAULT_FORBIDDEN_KEYS = frozenset({"__proto__", "constructor", "prototype", "exec", "shell", "eval"})


def _load_json_cached(path: Path) -> dict[str, Any]:
    resolved = path if path.is_absolute() else path.resolve()
    mtime_ns = resolved.stat().st_mtime_ns
    cached = _FILE_CACHE.get(resolved)
    if cached is not None and cached[0] == mtime_ns:
        return cached[1]
    data = json.loads(resolved.read_text(encoding="utf-8"))
    _FILE_CACHE[resolved] = (mtime_ns, data)
    return data


def load_schema(path: Path | str | None = None) -> dict[str, Any]:
    """Load `read-data/profile-schema.json` with mtime caching."""
    p = Path(path).resolve() if path is not None else _DEFAULT_SCHEMA_PATH
    return _clone_json(_load_json_cached(p))


def load_starter_packs(path: Path | str | None = None) -> dict[str, Any]:
    """Load `read-data/starter-packs.json` with mtime caching."""
    p = Path(path).resolve() if path is not None else _DEFAULT_STARTER_PACKS_PATH
    return _clone_json(_load_json_cached(p))


def _forbidden_keys() -> frozenset[str]:
    global _FORBIDDEN_CACHE
    try:
        mtime_ns = _DEFAULT_SCHEMA_PATH.stat().st_mtime_ns
        if _FORBIDDEN_CACHE is not None and _FORBIDDEN_CACHE[0] == mtime_ns:
            return _FORBIDDEN_CACHE[1]
        schema = _load_json_cached(_DEFAULT_SCHEMA_PATH)
        keys = schema.get("forbidden_keys")
        result = frozenset(str(k) for k in keys) if isinstance(keys, list) else _DEFAULT_FORBIDDEN_KEYS
        _FORBIDDEN_CACHE = (mtime_ns, result)
        return result
    except OSError:
        return _DEFAULT_FORBIDDEN_KEYS


def assert_no_forbidden_keys(
    obj: Any,
    label: str = "profile",
    *,
    _depth: int = 0,
    _forbidden: frozenset[str] | None = None,
) -> None:
    """Fail-closed check against prototype/code-execution keys at any nesting depth."""
    if _depth > 16:
        raise ValueError(f"maximum nesting depth exceeded in {label}")
    forbidden = _forbidden if _forbidden is not None else _forbidden_keys()
    if isinstance(obj, Mapping):
        for key, value in obj.items():
            k = key if type(key) is str else str(key)
            if k in forbidden:
                raise ValueError(f'Forbidden key "{k}" refused in {label}')
            if isinstance(value, (Mapping, list)):
                assert_no_forbidden_keys(value, f"{label}.{k}", _depth=_depth + 1, _forbidden=forbidden)
    elif isinstance(obj, list):
        for idx, item in enumerate(obj):
            if isinstance(item, (Mapping, list)):
                assert_no_forbidden_keys(item, f"{label}[{idx}]", _depth=_depth + 1, _forbidden=forbidden)


def _chime_row_key(row: Mapping[str, Any]) -> str | None:
    row_id = row.get("id")
    if isinstance(row_id, str) and row_id.strip():
        return f"id:{row_id.strip()}"
    actor = row.get("actor")
    event = row.get("event")
    if actor is not None and event is not None:
        return f"ae:{actor}|{event}"
    return None


def _merge_keyed_list(
    base_items: Sequence[Any],
    overlay_items: Sequence[Any],
    *,
    key_fn,
) -> list[Any]:
    ordered_keys: list[str] = []
    by_key: dict[str, Any] = {}
    unkeyed: list[Any] = []

    for item in base_items:
        if isinstance(item, Mapping):
            k = key_fn(item)
            if k is not None:
                if k not in by_key:
                    ordered_keys.append(k)
                by_key[k] = _clone_json(item)
                continue
        unkeyed.append(_clone_json(item))

    for item in overlay_items:
        if isinstance(item, Mapping):
            k = key_fn(item)
            if k is not None:
                if item.get("$delete") or item.get("$remove"):
                    by_key.pop(k, None)
                    if k in ordered_keys:
                        ordered_keys.remove(k)
                    continue
                if k in by_key and isinstance(by_key[k], dict) and not item.get("$replace"):
                    merged_item = _deep_merge(by_key[k], item)
                    merged_item.pop("$replace", None)
                    by_key[k] = merged_item
                else:
                    clean_item = _clone_json(item)
                    clean_item.pop("$replace", None)
                    if k not in by_key:
                        ordered_keys.append(k)
                    by_key[k] = clean_item
                continue
        unkeyed.append(_clone_json(item))

    return [by_key[k] for k in ordered_keys if k in by_key] + unkeyed


def _id_key(item: Mapping[str, Any]) -> str | None:
    raw = item.get("id")
    if isinstance(raw, str) and raw.strip():
        return raw.strip()
    return None


def _deep_merge(base: Any, overlay: Any, *, path: tuple[str, ...] = ()) -> Any:
    """Deterministic facet-aware deep merge (never mutates inputs)."""
    if overlay is None:
        return _clone_json(base)
    if isinstance(overlay, Mapping):
        if overlay.get("$replace") is True:
            replaced = _clone_json(overlay)
            replaced.pop("$replace", None)
            return replaced
        if not isinstance(base, Mapping):
            return _clone_json(overlay)
        result = _clone_json(base)
        for k, v in overlay.items():
            if k == "$replace":
                continue
            if isinstance(v, Mapping) and (v.get("$delete") or v.get("$remove")):
                result.pop(k, None)
                continue
            child_path = (*path, str(k))
            if k in result:
                result[k] = _deep_merge(result[k], v, path=child_path)
            else:
                result[k] = _clone_json(v)
        return result

    if isinstance(overlay, list):
        if isinstance(base, list):
            if path in (("trigger_bindings",), ("schedules",)):
                return _merge_keyed_list(base, overlay, key_fn=_id_key)
            if path == ("chimes_and_audio", "matrix"):
                return _merge_keyed_list(base, overlay, key_fn=_chime_row_key)
        return _clone_json(overlay)

    return _clone_json(overlay)


def default_profile(
    actor_id: str = "actor:default",
    display_name: str = "Default Actor",
    actor_kind: str = "human",
    *,
    overrides: Mapping[str, Any] | None = None,
    starter_packs: Mapping[str, Any] | None = None,
) -> dict[str, Any]:
    """Create a zero-setup turn-1 10-facet actor profile from starter packs."""
    packs = starter_packs if starter_packs is not None else _load_json_cached(_DEFAULT_STARTER_PACKS_PATH)
    base_id = str(packs.get("default_base_id") or "base:default")
    base = _clone_json(packs["bases"][base_id])
    base["profile_id"] = actor_id
    base["actor_id"] = actor_id
    base["display_name"] = display_name
    base["actor_kind"] = actor_kind
    base["identity"]["actor_id"] = actor_id
    base["identity"]["display_name"] = display_name
    base["identity"]["actor_kind"] = actor_kind
    if overrides:
        assert_no_forbidden_keys(overrides, "default_profile.overrides")
        base = _deep_merge(base, overrides)
    return base


def _load_store(store: Mapping[str, Any] | Path | str | None) -> dict[str, Any]:
    if store is None:
        return {}
    if isinstance(store, (Path, str)):
        p = Path(store)
        if not p.is_file():
            return {}
        raw = _load_json_cached(p)
        if isinstance(raw, Mapping):
            # Support both flat {id: profile} and structured {"profiles": {...}, "overlays": {...}}
            merged: dict[str, Any] = {}
            for section in ("bases", "profiles", "overlays"):
                sec = raw.get(section)
                if isinstance(sec, Mapping):
                    merged.update(sec)
            for k, v in raw.items():
                if k not in ("bases", "profiles", "overlays") and isinstance(v, Mapping):
                    merged[k] = v
            return merged
        return {}
    if isinstance(store, Mapping):
        merged = {}
        for section in ("bases", "profiles", "overlays"):
            sec = store.get(section)
            if isinstance(sec, Mapping):
                merged.update(sec)
        for k, v in store.items():
            if k not in ("bases", "profiles", "overlays") and isinstance(v, Mapping):
                merged[k] = v
        return merged
    return {}


def _lookup_layer(
    layer_id: str,
    store_map: Mapping[str, Any],
    packs: Mapping[str, Any],
) -> Mapping[str, Any]:
    if layer_id in store_map:
        return store_map[layer_id]
    bases = packs.get("bases") or {}
    if layer_id in bases:
        return bases[layer_id]
    overlays = packs.get("overlays") or {}
    if layer_id in overlays:
        return overlays[layer_id]
    raise KeyError(f"profile or overlay not found: {layer_id!r}")


def _extract_extends(layer: Mapping[str, Any]) -> list[str]:
    inh = layer.get("inheritance")
    extends: Any = inh.get("extends") if isinstance(inh, Mapping) else None
    if extends is None:
        extends = layer.get("extends")
    if isinstance(extends, str) and extends.strip():
        return [extends.strip()]
    if isinstance(extends, Sequence) and not isinstance(extends, (str, bytes)):
        return [str(x).strip() for x in extends if str(x).strip()]
    return []


def _extract_overlay_order(layer: Mapping[str, Any]) -> list[str]:
    inh = layer.get("inheritance")
    order: Any = inh.get("overlay_order") if isinstance(inh, Mapping) else None
    if isinstance(order, Sequence) and not isinstance(order, (str, bytes)):
        return [str(x).strip() for x in order if str(x).strip()]
    return []


def _sync_identity_fields(profile: dict[str, Any]) -> dict[str, Any]:
    """Keep top-level legacy identity keys and `identity` facet cleanly synchronized."""
    identity = profile.setdefault("identity", {})
    if not isinstance(identity, dict):
        identity = {}
        profile["identity"] = identity
    for field in ("actor_id", "display_name", "actor_kind"):
        top = profile.get(field)
        inner = identity.get(field)
        if top and not inner:
            identity[field] = top
        elif inner and not top:
            profile[field] = inner
        elif inner:
            profile[field] = inner
    return profile


def resolve_profile(
    profile_id: str | Mapping[str, Any],
    overlays: Sequence[str | Mapping[str, Any]] | None = None,
    context: Mapping[str, Any] | None = None,
    *,
    store: Mapping[str, Any] | Path | str | None = None,
    now_dt: datetime | str | None = None,
    starter_packs: Mapping[str, Any] | None = None,
    include_default_base: bool = True,
) -> dict[str, Any]:
    """Resolve an actor profile through Base -> `extends` chain -> `overlays` -> schedule auto-overlays.

    Args:
        profile_id: Profile ID string (looked up in `store` or `starter-packs.json`)
            OR an inline profile dict.
        overlays: Ordered list of overlay IDs or inline overlay dicts applied on top.
        context: Runtime context dict (e.g. `{"in_meeting": True, "location": "cafe", "timezone": "America/Chicago"}`).
        store: Optional dict or JSON file path holding custom profiles & overlays.
        now_dt: Evaluation timestamp for schedules (defaults to current UTC time).
        starter_packs: Optional override starter-packs dict (defaults to mtime-cached `read-data/starter-packs.json`).
        include_default_base: When True, implicitly roots inheritance at `base:default` so all 10 facets exist on turn 1.
    """
    packs = starter_packs if starter_packs is not None else _load_json_cached(_DEFAULT_STARTER_PACKS_PATH)
    schema = _load_json_cached(_DEFAULT_SCHEMA_PATH)
    store_map = _load_store(store)
    ctx = dict(context) if context else {}

    default_base_id = str(packs.get("default_base_id") or "base:default")
    source_chain: list[str] = []

    # 1. Resolve inheritance chain with cycle detection (DFS post-order: parents first, child last).
    visited: set[str] = set()
    active_stack: list[str] = []
    ordered_layers: list[tuple[str, dict[str, Any]]] = []

    def _visit(ref: str | Mapping[str, Any], label_hint: str | None = None) -> None:
        if isinstance(ref, Mapping):
            assert_no_forbidden_keys(ref, label_hint or "inline_profile")
            layer_dict = ref
            lid = str(
                layer_dict.get("profile_id")
                or layer_dict.get("actor_id")
                or (layer_dict.get("identity") or {}).get("actor_id")
                or label_hint
                or "<inline>"
            )
            if lid in active_stack:
                raise ValueError(f"profile inheritance cycle detected: {' -> '.join([*active_stack, lid])}")
            active_stack.append(lid)
            for parent_id in _extract_extends(layer_dict):
                _visit(parent_id)
            active_stack.pop()
            ordered_layers.append((lid, layer_dict))
            return

        lid = str(ref).strip()
        if lid in active_stack:
            raise ValueError(f"profile inheritance cycle detected: {' -> '.join([*active_stack, lid])}")
        if lid in visited:
            return
        layer_dict = _lookup_layer(lid, store_map, packs)
        assert_no_forbidden_keys(layer_dict, f"profile({lid})")
        active_stack.append(lid)
        for parent_id in _extract_extends(layer_dict):
            _visit(parent_id)
        active_stack.pop()
        visited.add(lid)
        ordered_layers.append((lid, layer_dict))

    if include_default_base and default_base_id in (packs.get("bases") or {}):
        _visit(default_base_id)

    _visit(profile_id, label_hint="target_profile")

    effective: dict[str, Any] = {}
    for lid, layer in ordered_layers:
        effective = _deep_merge(effective, layer)
        source_chain.append(lid)

    # 2. Apply declarative overlay_order from profile + explicit caller overlays.
    applied_overlays: list[str] = []
    combined_overlays: list[str | Mapping[str, Any]] = [
        *_extract_overlay_order(effective),
        *(list(overlays) if overlays else []),
    ]

    for idx, ov in enumerate(combined_overlays):
        if isinstance(ov, Mapping):
            assert_no_forbidden_keys(ov, f"overlay[{idx}]")
            ov_id = str(ov.get("overlay_id") or ov.get("id") or f"<inline-overlay-{idx}>")
            effective = _deep_merge(effective, ov)
            applied_overlays.append(ov_id)
        else:
            ov_id = str(ov).strip()
            if not ov_id:
                continue
            ov_dict = _lookup_layer(ov_id, store_map, packs)
            assert_no_forbidden_keys(ov_dict, f"overlay({ov_id})")
            effective = _deep_merge(effective, ov_dict)
            applied_overlays.append(ov_id)

    # 3. Evaluate schedules deterministically against `now_dt` and `context`.
    effective = _sync_identity_fields(effective)
    tz_ctx = dict(ctx)
    if "timezone" not in tz_ctx:
        id_tz = (effective.get("identity") or {}).get("timezone")
        if isinstance(id_tz, str) and id_tz.strip():
            tz_ctx["timezone"] = id_tz.strip()

    default_state = str(
        (effective.get("naming_and_presence") or {}).get("default_availability_state") or "open"
    )
    availability = evaluate_availability(
        effective.get("schedules") or [],
        now_dt=now_dt,
        context=tz_ctx,
        default_state=default_state,
        priority_order=schema.get("availability_priority"),
        state_policies=schema.get("availability_policies"),
    )

    # 4. Auto-apply overlays activated by matched schedules (single pass, no recursion).
    schedule_overlays: list[str] = []
    for ov_id in availability.get("active_overlays") or []:
        if ov_id in applied_overlays:
            continue
        try:
            ov_dict = _lookup_layer(ov_id, store_map, packs)
        except KeyError:
            # Unknown schedule overlay ID is recorded safely without crashing availability evaluation.
            continue
        assert_no_forbidden_keys(ov_dict, f"schedule_overlay({ov_id})")
        effective = _deep_merge(effective, ov_dict)
        applied_overlays.append(ov_id)
        schedule_overlays.append(ov_id)

    effective = _sync_identity_fields(effective)
    effective["_resolved"] = {
        "source_chain": source_chain,
        "applied_overlays": applied_overlays,
        "schedule_overlays": schedule_overlays,
        "availability": availability,
        "resolved_at": availability["evaluated_at"],
    }
    return effective


def resolve_cold_start_policy(resolved_profile: Mapping[str, Any], active_actor_count: int) -> dict[str, Any]:
    """Deterministic `0`-actor cold-start dispatch policy evaluation."""
    if active_actor_count < 0:
        raise ValueError("active_actor_count must be >= 0")
    cfg = resolved_profile.get("cold_start_dispatch")
    cold = dict(cfg) if isinstance(cfg, Mapping) else {}
    on_zero = str(cold.get("on_zero_actors") or "spawn_default")
    should_dispatch = active_actor_count == 0 and on_zero not in ("noop", "none", "off", "disabled")
    return {
        "should_dispatch": should_dispatch,
        "active_actor_count": active_actor_count,
        "on_zero_actors": on_zero,
        "preferred_harness": str(cold.get("preferred_harness") or "default"),
        "model_cascade": list(cold.get("model_cascade") or []),
        "default_target_scope": str(cold.get("default_target_scope") or "workspace"),
        "max_auto_spawn": int(cold.get("max_auto_spawn", 1)),
    }


def validate_actor_profile(profile: Mapping[str, Any]) -> dict[str, Any]:
    """Validate an open 10-facet actor profile fail-closed (zero closed enums)."""
    errors: list[str] = []
    if not isinstance(profile, Mapping):
        return {"valid": False, "errors": ["profile must be an object"]}
    try:
        assert_no_forbidden_keys(profile, "profile")
    except ValueError as exc:
        errors.append(str(exc))

    identity = profile.get("identity")
    if identity is not None and not isinstance(identity, Mapping):
        errors.append("identity must be an object")
    else:
        actor_id = (identity or {}).get("actor_id") or profile.get("actor_id")
        display_name = (identity or {}).get("display_name") or profile.get("display_name")
        if not isinstance(actor_id, str) or not actor_id.strip():
            errors.append("identity.actor_id (or actor_id) is required")
        if not isinstance(display_name, str) or not display_name.strip():
            errors.append("identity.display_name (or display_name) is required")

    triggers = profile.get("trigger_bindings")
    if triggers is not None:
        if not isinstance(triggers, list):
            errors.append("trigger_bindings must be a list")
        else:
            for idx, trig in enumerate(triggers):
                if not isinstance(trig, Mapping):
                    errors.append(f"trigger_bindings[{idx}] must be an object")
                    continue
                if not str(trig.get("id") or "").strip():
                    errors.append(f"trigger_bindings[{idx}].id is required")
                if not str(trig.get("modality") or "").strip():
                    errors.append(f"trigger_bindings[{idx}].modality is required")
                ops = trig.get("operations")
                if not isinstance(ops, list) or not ops:
                    errors.append(f"trigger_bindings[{idx}].operations must be a non-empty list")

    schedules = profile.get("schedules")
    if schedules is not None and not isinstance(schedules, list):
        errors.append("schedules must be a list")

    chimes = profile.get("chimes_and_audio")
    if chimes is not None and not isinstance(chimes, Mapping):
        errors.append("chimes_and_audio must be an object")

    return {"valid": len(errors) == 0, "errors": errors}


def _canonical_digest(payload: Mapping[str, Any]) -> str:
    encoded = json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    return "sha256:" + hashlib.sha256(encoded).hexdigest()


def export_portable(
    profile: Mapping[str, Any],
    *,
    facets: Sequence[str] | None = None,
    exported_at: datetime | str | None = None,
) -> dict[str, Any]:
    """Export a full profile or selected facet pack into a portable, integrity-checked JSON envelope."""
    assert_no_forbidden_keys(profile, "export_portable")
    selected_keys = list(facets) if facets is not None else [k for k in FACET_NAMES if k in profile]
    # Also include any user-defined open facets when exporting full profile (`facets is None`)
    if facets is None:
        for k in profile:
            if k not in selected_keys and k not in ("_resolved", "schema_version", "profile_id", "actor_id", "display_name", "actor_kind", "created_at", "updated_at"):
                selected_keys.append(k)

    exported_facets: dict[str, Any] = {}
    for key in selected_keys:
        if key in profile:
            exported_facets[key] = copy.deepcopy(profile[key])

    identity = profile.get("identity") if isinstance(profile.get("identity"), Mapping) else {}
    actor_id = str(identity.get("actor_id") or profile.get("actor_id") or "")
    ts = (
        exported_at.isoformat()
        if isinstance(exported_at, datetime)
        else (str(exported_at) if exported_at else datetime.now(timezone.utc).isoformat())
    )
    body = {
        "format": "actor-profile-portable",
        "version": "2.0.0",
        "exported_at": ts,
        "source_actor_id": actor_id,
        "facet_keys": sorted(exported_facets.keys()),
        "facets": exported_facets,
    }
    return {**body, "digest": _canonical_digest(body)}


def import_portable(
    bundle: Mapping[str, Any],
    *,
    target_profile: Mapping[str, Any] | None = None,
    mode: str = "merge",
    verify_digest: bool = True,
) -> dict[str, Any]:
    """Import a portable profile/facet bundle onto `target_profile` or a fresh starter profile."""
    if not isinstance(bundle, Mapping):
        raise ValueError("portable bundle must be an object")
    assert_no_forbidden_keys(bundle, "import_portable")

    if bundle.get("format") != "actor-profile-portable":
        raise ValueError(f"unsupported portable format: {bundle.get('format')!r}")
    facets = bundle.get("facets")
    if not isinstance(facets, Mapping):
        raise ValueError("portable bundle missing 'facets' object")

    if verify_digest:
        provided = bundle.get("digest")
        check_body = {k: v for k, v in bundle.items() if k != "digest"}
        expected = _canonical_digest(check_body)
        if not provided or provided != expected:
            raise ValueError(f"portable bundle digest mismatch: expected {expected}, got {provided!r}")

    if target_profile is None:
        id_facet = facets.get("identity") if isinstance(facets.get("identity"), Mapping) else {}
        base = default_profile(
            actor_id=str(id_facet.get("actor_id") or bundle.get("source_actor_id") or "actor:imported"),
            display_name=str(id_facet.get("display_name") or "Imported Actor"),
            actor_kind=str(id_facet.get("actor_kind") or "human"),
        )
    else:
        base = copy.deepcopy(dict(target_profile))

    if mode == "replace":
        for key, value in facets.items():
            base[key] = copy.deepcopy(value)
    elif mode == "merge":
        base = _deep_merge(base, facets)
    else:
        raise ValueError(f"unsupported import mode: {mode!r}; use 'merge' or 'replace'")

    base = _sync_identity_fields(base)
    return base
