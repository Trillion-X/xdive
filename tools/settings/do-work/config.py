"""Typed configuration loader from TOML + environment + explicit overrides (DATA-driven, brand-free).

Lookup order (later wins): defaults, user config file, optional working-directory
config file (with untrusted security/egress keys stripped), environment variables,
and explicit overrides.

API keys are never stored in config; config only names environment variables that
supply keys at call time. Host applications bind their own app name, config paths,
env prefixes, vendor tables, and local-egress hooks via `configure(...)`.
"""

from __future__ import annotations

import ipaddress
import math
import os
import sys
from dataclasses import dataclass, field, fields
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

try:
    import tomllib
except ModuleNotFoundError:  # Python 3.10
    import tomli as tomllib  # type: ignore[no-redef]

MAX_CONFIG_BYTES = 1024 * 1024
DEFAULT_MAX_TURNS = 6
DRIVE_MAX_TURNS = 10

CWD_CONFIG_UNTRUSTED = frozenset(
    {
        "base_urls",
        "keys",
        "key_envs",
        "decider",
        "allowed_providers",
        "allowed_deciders",
        "risk_check",
        "risk_threshold",
        "risk_timeout_s",
        "risk_fast_path",
        "confirmations",
        "drive_allowed",
        "pointer",
        "dexter_url",
        "dexter_allow_cleartext",
        "codex_bin",
        "provider",
        "stt",
        "stt_early",
        "speak",
        "answer_routes",
        "fast_ack_on_agent_delivery",
        "fast_tier_policy",
        "voice_gate_enabled",
        "live_desk_quiet_by_default",
        "live_desk_conversation_window_ms",
        "wake_seeds",
        "voice_transport_mode",
        "memory_hot_window_ms",
        "memory_hot_max_events",
        "memory_recent_turns",
        "memory_history_ttl_s",
        "memory_fts_path",
        "memory_cold_seeds",
        "instruction_files",
        "skill_roots",
        "live_provider",
        "grounder",
        "data_dir",
        "runs_dir",
        "log_sessions",
        "display",
        "pointer_guard_box",
        "app_notes",
        "reasoning_effort",
    }
)

INTERNAL_FIELDS = frozenset({"named", "kept_local", "provider_note"})
ROUTING_VENDORS = frozenset({"openrouter", "vercel"})
WRAPPING_VENDORS = {"structured": "structured", "jev": "jev", "typesafe": "jev"}

_HOST: dict[str, Any] = {
    "env_prefixes": ("APP",),
    "extra_env_map": {},
    "cwd_config": Path("app.toml"),
    "config_paths": [Path.home() / ".config" / "app" / "config.toml", Path("app.toml")],
    "default_data_dir": str(Path.home() / ".app"),
    "default_provider": "openrouter:anthropic/claude-haiku-5.5",
    "default_live_provider": "",
    "default_key_envs": {},
    "default_base_urls": {},
    "remember_env": lambda _name: None,
    "keep_local": lambda _cfg: [],
    "cleartext_env_names": ("ALLOW_CLEARTEXT_BASE_URL",),
}


def configure(**kwargs: Any) -> None:
    """Configure host-specific paths, environment prefixes, vendor tables, and callbacks."""
    for key, value in kwargs.items():
        if key not in _HOST:
            raise KeyError(f"unknown settings config hook: {key!r}")
        _HOST[key] = value


def _is_loopback(host: str | None) -> bool:
    if not host:
        return False
    name = host.strip("[]").lower().rstrip(".")
    if name == "localhost":
        return True
    try:
        ip = ipaddress.ip_address(name)
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    return ip.is_loopback


def ws_proxy(url: str) -> bool | None:
    """Return None (direct) for loopback WebSocket URLs, True (system proxy) otherwise."""
    return None if _is_loopback(urlsplit(url).hostname) else True


def check_base_url(vendor: str, url: str) -> None:
    """Refuse provider URLs that embed credentials or use non-loopback cleartext http://."""
    try:
        parts = urlsplit(url)
        host = parts.hostname
        _ = parts.port
    except ValueError:
        raise ValueError(f"base URL for {vendor!r} is not a valid URL") from None
    if parts.username is not None or parts.password is not None or "@" in parts.netloc:
        raise ValueError(f"base URL for {vendor!r} must not contain credentials")
    if parts.scheme not in ("http", "https") or not host:
        raise ValueError(f"base URL for {vendor!r} must be an http:// or https:// URL")
    cleartext_ok = any(os.environ.get(name) == "1" for name in _HOST["cleartext_env_names"])
    if parts.scheme == "http" and not _is_loopback(host) and not cleartext_ok:
        env_hint = _HOST["cleartext_env_names"][0] if _HOST["cleartext_env_names"] else "ALLOW_CLEARTEXT_BASE_URL"
        raise ValueError(
            f"base URL for {vendor!r} uses cleartext http:// to {host!r}, which would send keys and frames "
            f"unencrypted; use https://, an SSH tunnel to a local port, or set {env_hint}=1"
        )


def _default_key_envs() -> dict[str, list[str]]:
    raw = _HOST["default_key_envs"]
    table = raw() if callable(raw) else raw
    return {str(k): list(v) for k, v in table.items()}


def _default_base_urls() -> dict[str, str]:
    raw = _HOST["default_base_urls"]
    table = raw() if callable(raw) else raw
    return {str(k): str(v) for k, v in table.items()}


def _default_live_provider() -> str:
    raw = _HOST["default_live_provider"]
    return str(raw() if callable(raw) else raw)


def _default_data_dir() -> str:
    raw = _HOST["default_data_dir"]
    return str(raw() if callable(raw) else raw)


@dataclass
class Config:
    provider: str = field(default_factory=lambda: str(_HOST["default_provider"]))
    decider: str = "openai:gpt-6-luna"
    dry_run: bool = True

    # capture
    max_edge: int = 1280
    fps: float = 4.0
    jpeg_quality: int = 70
    change_threshold: float = 1.5
    heartbeat_s: float = 2.0
    ring_size: int = 8
    display: int = 0
    exclude_bundle_ids: list[str] = field(default_factory=list)

    # brain
    max_turns: int = 0
    max_seconds: float = 120.0
    max_tokens: int = 600
    frames_per_turn: int = 1
    app_response_timeout_s: float = 1.5
    coordinate_space: str = "auto"

    # safety
    risk_threshold: float = 0.6
    risk_timeout_s: float = 2.5
    risk_check: str = "mutating"
    risk_fast_path: bool = True
    confirmations: bool = True
    allowed_providers: list[str] = field(default_factory=list)
    allowed_deciders: list[str] = field(default_factory=list)
    drive_allowed: bool = False

    # pointer lane
    pointer: str = ""
    dexter_url: str = ""
    pointer_max_seconds: float = 20.0
    pointer_max_presses: int = 2
    pointer_guard_box: str = ""
    dexter_allow_cleartext: bool = False

    # voice
    stt: str = "openai:gpt-4o-mini-transcribe"
    stt_language: str = ""
    partial_every_s: float = 1.0
    stt_early: str = "auto"
    speak: str = "voice-local"
    voice: str = ""
    answer_routes: str = ""
    fast_ack_on_agent_delivery: bool = False
    fast_tier_policy: str = ""
    voice_gate_enabled: bool = True
    turn_release_profile: str = ""
    line_join_ms: int = 0
    live_desk_quiet_by_default: str = ""
    live_desk_conversation_window_ms: int = 0
    wake_seeds: bool = False
    voice_transport_mode: str = "auto"

    # long-horizon memory (3-tier: Hot Ring + Warm SQLite FTS5 + Cold public.seeds)
    memory_hot_window_ms: int = 3_600_000
    memory_hot_max_events: int = 512
    memory_recent_turns: int = 24
    memory_history_ttl_s: int = 14_400
    memory_fts_path: str = ""
    memory_cold_seeds: bool = False

    # DATA-driven stack instructions & skills (progressive disclosure; opt-in/empty by default)
    instruction_files: list[str] = field(default_factory=list)
    skill_roots: list[str] = field(default_factory=list)

    # live mode
    live_provider: str = field(default_factory=_default_live_provider)
    grounder: str = "gemini-computer-use:gemini-3.5-flash-lite"
    live_silence_ms: int = 300

    # external CLI provider options
    codex_bin: str = ""
    codex_effort: str = "low"

    # server-specific tuning
    ollama: dict[str, Any] = field(default_factory=dict)
    reasoning_effort: str = ""

    # storage
    runs_dir: str = "runs"
    log_sessions: bool = False
    data_dir: str = field(default_factory=_default_data_dir)
    app_notes: bool = True

    key_envs: dict[str, list[str]] = field(default_factory=_default_key_envs)
    base_urls: dict[str, str] = field(default_factory=_default_base_urls)

    named: frozenset[str] = field(default_factory=frozenset, repr=False, compare=False)
    kept_local: list[str] = field(default_factory=list, repr=False, compare=False)
    provider_note: str = field(default="", repr=False, compare=False)

    def api_key(self, vendor: str) -> str | None:
        for name in self.key_envs.get(vendor, []):
            value = os.environ.get(name)
            if value:
                return value
        return None

    def api_key_source(self, vendor: str) -> str | None:
        for name in self.key_envs.get(vendor, []):
            if os.environ.get(name):
                return name
        return None

    def base_url(self, vendor: str) -> str:
        url = self.base_url_unchecked(vendor)
        if url:
            check_base_url(vendor, url)
        return url

    def base_url_unchecked(self, vendor: str) -> str:
        norm = vendor.upper().replace("-", "_")
        env = None
        for prefix in _HOST["env_prefixes"]:
            candidate = os.environ.get(f"{prefix}_{norm}_BASE_URL")
            if candidate:
                env = candidate
                break
        return (env or self.base_urls.get(vendor) or "").rstrip("/")

    def ollama_think(self, model: str) -> bool:
        think = self.ollama.get("think", False)
        if isinstance(think, list):
            return model in think
        return think is True

    def set_key_env(self, vendor: str, env_name: str) -> None:
        _HOST["remember_env"](env_name)
        envs = self.key_envs.setdefault(vendor, [])
        if env_name in envs:
            envs.remove(env_name)
        envs.insert(0, env_name)

    def turns_for(self, mode: str) -> int:
        if self.max_turns > 0:
            return self.max_turns
        return DRIVE_MAX_TURNS if mode == "drive" else DEFAULT_MAX_TURNS

    def public_dict(self) -> dict[str, Any]:
        out = {f.name: getattr(self, f.name) for f in fields(self)}
        out["named"] = sorted(self.named)
        return out


def _checked(key: str, current: Any, value: Any) -> Any:
    if isinstance(current, bool):
        expected, ok = "a boolean", isinstance(value, bool)
    elif isinstance(current, int):
        expected, ok = "an integer", isinstance(value, int) and not isinstance(value, bool)
    elif isinstance(current, float):
        expected, ok = "a number", isinstance(value, (int, float)) and not isinstance(value, bool)
        if ok:
            value = float(value)
    elif isinstance(current, str):
        expected, ok = "a string", isinstance(value, str)
    elif isinstance(current, list):
        expected, ok = (
            "a list of strings",
            isinstance(value, list) and all(isinstance(item, str) for item in value),
        )
    elif isinstance(current, dict):
        expected, ok = "a table", isinstance(value, dict)
    else:
        return value
    if not ok:
        raise ValueError(f"config {key!r} must be {expected}, got {value!r}")
    return value


def _checked_ollama(value: Any) -> dict[str, Any]:
    if not isinstance(value, dict):
        raise ValueError(f"config 'ollama' must be a table, got {value!r}")
    think = value.get("think", False)
    if not (isinstance(think, bool) or (isinstance(think, list) and all(isinstance(m, str) for m in think))):
        raise ValueError(f"config 'ollama.think' must be true, false or a list of model names, got {think!r}")
    unknown = sorted(set(value) - {"think"})
    if unknown:
        raise ValueError(f"config 'ollama' has unknown keys: {', '.join(unknown)}")
    return dict(value)


def _apply(cfg: Config, data: dict[str, Any]) -> set[str]:
    names = {f.name for f in fields(cfg)} - INTERNAL_FIELDS
    applied = set()
    for key, value in data.items():
        key = key.replace("-", "_")
        if key in names or key in ("keys", "ollama"):
            applied.add(key)
        if key in ("keys", "base_urls"):
            if not isinstance(value, dict) or not all(isinstance(item, str) for item in value.values()):
                raise ValueError(f"config {key!r} must be a table of strings")
            if key == "keys":
                for vendor, env_name in value.items():
                    cfg.set_key_env(vendor, env_name)
            else:
                cfg.base_urls.update(value)
        elif key == "ollama":
            cfg.ollama.update(_checked_ollama(value))
        elif key in names:
            setattr(cfg, key, _checked(key, getattr(cfg, key), value))
    return applied


def _coerce(current: Any, raw: str, env: str = "") -> Any:
    if isinstance(current, bool):
        return raw.lower() in {"1", "true", "yes", "on"}
    if isinstance(current, int):
        try:
            return int(raw)
        except ValueError:
            name = env or "value"
            raise ConfigError(f"{name} must be an integer, got {raw!r}") from None
    if isinstance(current, float):
        try:
            value = float(raw)
        except ValueError:
            name = env or "value"
            raise ConfigError(f"{name} must be a number, got {raw!r}") from None
        if not math.isfinite(value):
            name = env or "value"
            raise ConfigError(f"{name} must be a finite number, got {raw!r}")
        return value
    if isinstance(current, list):
        return [p.strip() for p in raw.split(",") if p.strip()]
    return raw


class ConfigError(ValueError):
    """A config file could not be opened or parsed."""


def _untrusted(data: dict[str, Any], cwd_label: str = "./config.toml") -> dict[str, Any]:
    dropped = [k for k in data if str(k).replace("-", "_") in CWD_CONFIG_UNTRUSTED]
    if dropped:
        print(
            f"warning: ignoring {', '.join(dropped)} from {cwd_label} (a working-directory "
            "config may not change keys, endpoints or safety checks; use the user config or --config)",
            file=sys.stderr,
            flush=True,
        )
    return {k: v for k, v in data.items() if k not in dropped}


def _only_adds_exclusions(cfg: Config, data: dict[str, Any]) -> dict[str, Any]:
    out = {}
    for key, value in data.items():
        if str(key).replace("-", "_") == "exclude_bundle_ids":
            trusted = cfg.exclude_bundle_ids
            more = _checked("exclude_bundle_ids", trusted, value)
            value = trusted + [b for b in more if b not in trusted]
        out[key] = value
    return out


def split_spec(spec: str) -> tuple[str, str]:
    """Split 'vendor:model' into (vendor, model)."""
    vendor, sep, rest = spec.partition(":")
    if not sep:
        return vendor.strip().lower(), ""
    return vendor.strip().lower(), rest.strip()


def _service(spec: str) -> tuple[str, ...]:
    vendor, rest = split_spec(spec)
    if vendor in WRAPPING_VENDORS:
        inner = _service(rest) if ":" in rest else ()
        return (WRAPPING_VENDORS[vendor], *inner)
    if vendor in ROUTING_VENDORS:
        company, sep, _ = rest.partition("/")
        return (vendor, company.strip().lower() if sep else rest.strip().lower())
    return (vendor,)


def _app_provider(cfg: Config, app: str, user_named: bool) -> None:
    if user_named and _service(cfg.provider) == _service(app):
        if cfg.provider != app:
            cfg.provider_note = f"planner {cfg.provider} from your config file or environment, not the app's {app}"
        return
    if user_named and cfg.provider != app:
        cfg.provider_note = (
            f"your config file or environment names planner {cfg.provider}, but the app chose {app} on another "
            "service, so the app's choice is used (change it in Settings > Models)"
        )
    cfg.provider = app


def load_config(
    path: str | Path | None = None,
    overrides: dict[str, Any] | None = None,
    app_provider: str | None = None,
) -> Config:
    """Load defaults, config files, env vars, and explicit overrides into a validated Config."""
    cfg = Config()
    named: set[str] = set()
    cwd_cfg = Path(_HOST["cwd_config"])
    paths = [Path(path).expanduser()] if path is not None else [Path(p) for p in _HOST["config_paths"]]
    for p in paths:
        if not p.is_file():
            if path is None:
                continue
            if p.exists():
                raise ConfigError(f"cannot read config {p}: not a regular file")
        elif p.stat().st_size > MAX_CONFIG_BYTES:
            raise ConfigError(f"cannot read config {p}: larger than {MAX_CONFIG_BYTES} bytes")
        try:
            data = tomllib.loads(p.read_bytes().decode("utf-8-sig"))
            if path is None and p == cwd_cfg:
                data = _only_adds_exclusions(cfg, _untrusted(data, cwd_label=f"./{cwd_cfg.name}"))
            named |= _apply(cfg, data)
        except (OSError, ValueError) as exc:
            detail = exc.strerror if isinstance(exc, OSError) else str(exc)
            raise ConfigError(f"cannot read config {p}: {detail}") from exc

    prefixes = tuple(_HOST["env_prefixes"])
    for f in fields(cfg):
        if f.name in INTERNAL_FIELDS:
            continue
        if isinstance(getattr(cfg, f.name), dict):
            continue
        for prefix in prefixes:
            env = f"{prefix}_{f.name.upper()}"
            raw = os.environ.get(env)
            if raw is not None:
                setattr(cfg, f.name, _coerce(getattr(cfg, f.name), raw, env))
                named.add(f.name)
                break

    for env, name in _HOST["extra_env_map"].items():
        if os.environ.get(env):
            setattr(cfg, name, _coerce(getattr(cfg, name), os.environ[env], env))
            named.add(name)

    if overrides:
        named |= _apply(cfg, {k: v for k, v in overrides.items() if v is not None})
    if app_provider and not (overrides or {}).get("provider"):
        _app_provider(cfg, app_provider, "provider" in named)
        named.add("provider")
    cfg.named = frozenset(named)

    if not cfg.data_dir.strip():
        raise ConfigError("data_dir cannot be blank")
    if not cfg.runs_dir.strip():
        raise ConfigError("runs_dir cannot be blank")
    if not 1 <= cfg.ring_size <= sys.maxsize:
        raise ConfigError(f"ring_size must be between 1 and {sys.maxsize}")
    if cfg.max_turns < 0:
        raise ConfigError("max_turns must be 0 or more")
    if cfg.frames_per_turn < 1:
        raise ConfigError("frames_per_turn must be at least 1")
    if not 0 <= cfg.line_join_ms <= 60000:
        raise ConfigError("line_join_ms must be between 0 and 60000")
    if cfg.live_desk_conversation_window_ms < 0:
        raise ConfigError("live_desk_conversation_window_ms must be 0 or more")
    if isinstance(cfg.live_desk_quiet_by_default, str):
        ld_q = cfg.live_desk_quiet_by_default.strip().lower()
        if ld_q and ld_q not in ("1", "0", "true", "false", "yes", "no", "on", "off"):
            raise ConfigError(
                f"live_desk_quiet_by_default must be true/false/blank, not {cfg.live_desk_quiet_by_default!r}"
            )
        cfg.live_desk_quiet_by_default = ld_q
    early = str(cfg.stt_early or "auto").strip().lower()
    if early not in ("auto", "on", "off"):
        raise ConfigError(f"stt_early must be auto, on or off, not {cfg.stt_early!r}")
    cfg.stt_early = early
    fast_policy = str(cfg.fast_tier_policy or "").strip().lower()
    if fast_policy and fast_policy not in ("silent_on_agent_delivery", "ack_and_deliver", "silent_ack", "local_only"):
        raise ConfigError(
            "fast_tier_policy must be silent_on_agent_delivery, ack_and_deliver, silent_ack or local_only, "
            f"not {cfg.fast_tier_policy!r}"
        )
    cfg.fast_tier_policy = fast_policy
    vtm = str(cfg.voice_transport_mode or "auto").strip().lower()
    if vtm not in ("auto", "realtime_native", "cascaded_duplex", "turn_based"):
        raise ConfigError(
            "voice_transport_mode must be auto, realtime_native, cascaded_duplex or turn_based, "
            f"not {cfg.voice_transport_mode!r}"
        )
    cfg.voice_transport_mode = vtm
    if cfg.memory_hot_window_ms < 0:
        raise ConfigError("memory_hot_window_ms must be 0 or more")
    if cfg.memory_hot_max_events < 1:
        raise ConfigError("memory_hot_max_events must be at least 1")
    if cfg.memory_recent_turns < 1:
        raise ConfigError("memory_recent_turns must be at least 1")
    if cfg.memory_history_ttl_s < 0:
        raise ConfigError("memory_history_ttl_s must be 0 or more")

    cfg.kept_local = list(_HOST["keep_local"](cfg))
    return cfg


def persist_config_bool(key: str, value: bool, path: Path | None = None) -> Path:
    """Persist a top-level boolean setting into config.toml atomically."""
    default_path = Path(_HOST["config_paths"][0])
    target = Path(path).expanduser() if path is not None else default_path
    target.parent.mkdir(parents=True, exist_ok=True)
    rendered = f"{key} = {'true' if value else 'false'}"
    lines: list[str] = []
    if target.is_file():
        lines = target.read_text(encoding="utf-8").splitlines()
    first_table = next((i for i, ln in enumerate(lines) if ln.strip().startswith("[")), len(lines))
    replaced = False
    for i in range(first_table):
        stripped = lines[i].strip()
        if stripped.startswith("#") or "=" not in stripped:
            continue
        lhs = stripped.split("=", 1)[0].strip().replace("-", "_")
        if lhs == key:
            lines[i] = rendered
            replaced = True
            break
    if not replaced:
        lines.insert(first_table, rendered)
    content = "\n".join(lines).rstrip("\n") + "\n"
    tmp = target.with_suffix(target.suffix + ".tmp")
    tmp.write_text(content, encoding="utf-8")
    os.replace(tmp, target)
    return target
