"""Thin L101 glue delegating V80-7 harness probing, BYO model validation/CRUD, and atomic persistence to Rust `xdive-daemon`."""

from __future__ import annotations

import os
from pathlib import Path

from .. import tools_root
from .._budag import rust_daemon_op

_HARNESSES_AND_BYO_REL = Path("route-model-calls/do-work/harnesses-and-byo.mjs")


def _registry_tools_dir() -> Path:
    reg = Path(os.environ.get("XDIVE_TOOL_REGISTRY") or (Path.home() / "dev" / "tool-registry"))
    return reg / "tools"


def harnesses_and_byo_script_path() -> Path:
    bundled = tools_root.root() / _HARNESSES_AND_BYO_REL
    if bundled.exists():
        return bundled
    candidate = _registry_tools_dir() / _HARNESSES_AND_BYO_REL
    if candidate.exists():
        return candidate
    raise FileNotFoundError(f"canonical route-model-calls harnesses-and-byo script not found at {bundled} or {candidate}")


def _read_data_dir() -> str | None:
    try:
        return str(harnesses_and_byo_script_path().resolve().parents[1] / "read-data")
    except FileNotFoundError:
        return None


def list_harnesses(
    *,
    path_env: str | None = None,
    apps_dir: str | list[str] | None = None,
    extra_harnesses: list[dict] | None = None,
    env: dict[str, str] | None = None,
) -> dict:
    req: dict = {"read_data_dir": _read_data_dir()}
    if path_env is not None:
        req["path_env"] = path_env
    if apps_dir is not None:
        req["apps_dir"] = apps_dir
    if extra_harnesses is not None:
        req["extra_harnesses"] = extra_harnesses
    if env is not None:
        req["env"] = env
    return dict(rust_daemon_op("byo_list_harnesses", **req)["result"])


def list_byo_provider_templates() -> list[dict]:
    return list(rust_daemon_op("byo_list_providers", read_data_dir=_read_data_dir())["providers"])


def validate_custom_model_entry(entry: dict) -> dict:
    return dict(rust_daemon_op("byo_validate_model", entry=entry, read_data_dir=_read_data_dir())["result"])


def upsert_custom_model(store: dict | list | None, entry: dict) -> dict:
    return dict(
        rust_daemon_op("byo_upsert_model", store=store or {"schema_version": 1, "models": []}, entry=entry, read_data_dir=_read_data_dir())["result"]
    )


def remove_custom_model(store: dict | list | None, model_id: str) -> dict:
    return dict(rust_daemon_op("byo_remove_model", store=store or {"schema_version": 1, "models": []}, id=model_id)["result"])


def default_byo_models_path() -> Path:
    override = os.environ.get("XDIVE_BYO_MODELS_FILE")
    return Path(override) if override else Path.home() / ".xdive" / "byo-models.json"


def load_byo_models_file(path: Path) -> dict:
    return dict(rust_daemon_op("byo_models_load_file", path=str(path))["store"])


def save_byo_models_file(path: Path, store: dict) -> None:
    rust_daemon_op("byo_models_save_file", path=str(path), store=store)
