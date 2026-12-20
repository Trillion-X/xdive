"""Thin L101 glue delegating V80-3 Moment Tours & V80-4 Unified Actor Profiles to native Rust `xdive-daemon`."""

from __future__ import annotations

import os
from pathlib import Path

from .. import tools_root
from .._budag import rust_daemon_op

_MOMENT_TOUR_REL = Path("let-an-ai-write-a-guided-tour-for-the-moment/do-work/compose-moment-tour.mjs")
_PERSON_PROFILE_REL = Path("person-profile/do-work/person-profile.mjs")


def _registry_tools_dir() -> Path:
    return Path(os.environ.get("XDIVE_TOOL_REGISTRY") or (Path.home() / "dev" / "tool-registry")) / "tools"


def _resolve_script(rel: Path, label: str) -> Path:
    for base in (tools_root.root(), _registry_tools_dir()):
        cand = base / rel
        if cand.exists():
            return cand
    raise FileNotFoundError(f"canonical {label} script not found under {tools_root.root()} or {_registry_tools_dir()}")


def moment_tour_script_path() -> Path:
    return _resolve_script(_MOMENT_TOUR_REL, "let-an-ai-write-a-guided-tour-for-the-moment")


def person_profile_script_path() -> Path:
    return _resolve_script(_PERSON_PROFILE_REL, "person-profile")


def _read_data_dir(rel: Path) -> str | None:
    for base in (tools_root.root(), _registry_tools_dir()):
        rd = base / rel.parts[0] / "read-data"
        if rd.is_dir():
            return str(rd.resolve())
    return None


def default_tools_dir() -> Path:
    reg_tools = _registry_tools_dir()
    return reg_tools if reg_tools.is_dir() else tools_root.root()


def discover_capabilities(tools_dir: str | Path | None = None) -> list[dict]:
    return list(rust_daemon_op("moment_tours_discover", tools_dir=str(Path(tools_dir) if tools_dir is not None else default_tools_dir()))["capabilities"])


def moment_tour_brief(
    person_profile: dict | None = None,
    current_context: dict | None = None,
    *,
    tools_dir: str | Path | None = None,
    capabilities: list[dict] | None = None,
    max_demos: int | None = None,
) -> dict:
    req: dict = {"person_profile": person_profile, "current_context": current_context or {}, "read_data_dir": _read_data_dir(_MOMENT_TOUR_REL)}
    if capabilities is not None:
        req["capabilities"] = capabilities
    else:
        req["tools_dir"] = str(Path(tools_dir) if tools_dir is not None else default_tools_dir())
    if max_demos is not None:
        req["max_demos"] = max_demos
    return dict(rust_daemon_op("moment_tours_brief", **req)["result"])


def compile_moment_tour(spec: dict, *, earlier: dict | None = None, authored_by: str | None = None) -> dict:
    return dict(rust_daemon_op("moment_tours_compile", spec=spec, earlier=earlier, authored_by=authored_by, read_data_dir=_read_data_dir(_MOMENT_TOUR_REL))["result"])


def _slugify(value: str, max_len: int = 48) -> str:
    return str(rust_daemon_op("profile_slugify", value=str(value or ""), max_len=int(max_len))["slug"])


def _now_iso() -> str:
    return str(rust_daemon_op("profile_now_iso")["iso"])


def _check_forbidden_keys(obj, label: str = "input") -> None:
    rust_daemon_op("profile_check_forbidden_keys", obj=obj, label=label)


def create_profile(
    display_name: str,
    *,
    actor_id: str | None = None,
    actor_kind: str = "human",
    talk_shortcut: str | None = None,
    preferred_tts_engine: str | None = None,
    tts_tone: str | None = None,
) -> dict:
    req = {k: v for k, v in (("display_name", display_name), ("actor_kind", actor_kind), ("actor_id", actor_id), ("talk_shortcut", talk_shortcut), ("preferred_tts_engine", preferred_tts_engine), ("tts_tone", tts_tone)) if v is not None}
    return dict(rust_daemon_op("profile_create", req=req, read_data_dir=_read_data_dir(_PERSON_PROFILE_REL))["profile"])


def update_calibration(profile: dict, kind: str, data: dict) -> dict:
    return dict(rust_daemon_op("profile_update_calibration", profile=profile, kind=kind, data=data, read_data_dir=_read_data_dir(_PERSON_PROFILE_REL))["profile"])


def set_custom_gesture(profile: dict, gesture_id: str, action_spec: dict) -> dict:
    return dict(rust_daemon_op("profile_set_gesture", profile=profile, gesture_id=gesture_id, action_spec=action_spec, read_data_dir=_read_data_dir(_PERSON_PROFILE_REL))["profile"])


def list_returnable_setups(profile: dict) -> dict:
    return dict(rust_daemon_op("profile_list_setups", profile=profile, read_data_dir=_read_data_dir(_PERSON_PROFILE_REL))["result"])


def validate_profile(profile: dict) -> dict:
    return dict(rust_daemon_op("profile_validate", profile=profile, read_data_dir=_read_data_dir(_PERSON_PROFILE_REL))["result"])


def get_tts_engine_config(engine_id: str = "caramel-2") -> dict:
    return dict(rust_daemon_op("profile_tts_config", engine_id=engine_id, read_data_dir=_read_data_dir(_PERSON_PROFILE_REL))["engine"])


def default_profiles_path() -> Path:
    override = os.environ.get("XDIVE_PROFILES_FILE")
    return Path(override) if override else Path.home() / ".xdive" / "actor-profiles.json"


def default_dynamic_tours_path() -> Path:
    override = os.environ.get("XDIVE_DYNAMIC_TOURS_FILE")
    return Path(override) if override else Path.home() / ".xdive" / "moment-tours.json"


def load_profiles_file(path: Path) -> tuple[dict[str, dict], str | None]:
    out = rust_daemon_op("profile_load_file", path=str(path))
    return dict(out["profiles"]), out["active_profile_id"]


def load_profiles_voice_gate(path: Path) -> bool | None:
    try:
        val = rust_daemon_op("profile_load_file", path=str(path)).get("voice_gate_enabled")
    except ValueError:
        return None
    return val if isinstance(val, bool) else None


def save_profiles_file(path: Path, profiles: dict[str, dict], active_profile_id: str | None, *, voice_gate_enabled: bool | None = None) -> None:
    rust_daemon_op("profile_save_file", path=str(path), profiles=profiles, active_profile_id=active_profile_id, voice_gate_enabled=voice_gate_enabled)


def load_dynamic_tours_file(path: Path) -> dict[str, dict]:
    return dict(rust_daemon_op("dynamic_tours_load_file", path=str(path))["tours"])


def save_dynamic_tours_file(path: Path, tours: dict[str, dict]) -> None:
    rust_daemon_op("dynamic_tours_save_file", path=str(path), tours=tours)
