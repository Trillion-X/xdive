"""Thin app glue loading canonical model provider adapters from tools/route-model-calls.

All provider implementations live in `tools/route-model-calls/src/providers/`
(synced from `Trillion-X/tool-registry`). This shim configures xdive's runtime
hooks (redaction, key normalization, command quoting, client metadata, env var
aliases), exposes every submodule under `xdive.providers.<name>` so existing
imports and monkeypatches keep working unchanged, and retains xdive's
`get_provider("vendor:model", config)` dispatcher backed by `vendors.json`.
"""

from __future__ import annotations

import importlib
import inspect
import sys
from pathlib import Path
from typing import Any

from .. import __version__
from ..act.keys import normalize_key
from ..commands import MAX_TYPE_CHARS, MAX_WAIT_MS, NORM1000, model_space, quote
from ..config import Config, ConfigError, _is_loopback, split_spec, ws_proxy
from ..redact import redact, redact_provider_text
from ..tools_root import root
from ..vendors import model_optional, planner_modules

_ROUTE_SRC = str(root() / "route-model-calls" / "src")
if _ROUTE_SRC not in sys.path:
    sys.path.insert(0, _ROUTE_SRC)

import providers as _canonical_providers  # noqa: E402

_canonical_providers.configure(
    app_name="xdive",
    client_name="xdive",
    client_title="xdive",
    client_version=__version__,
    service_name="xdive",
    user_agent="xdive/0.1",
    config_hint="in the app, Settings > Models; in ~/.config/xdive/config.toml",
    default_data_dir=Path.home() / ".xdive",
    cache_key_prefix="xdive",
    openrouter_title="xdive",
    codex_tool_name="xdive_commands",
    demo_script=('wait 200\nclick 200 200\ntype "hello from xdive"\ndone "finished the scripted demo"\n'),
    codex_bin_envs=("XDIVE_CODEX_BIN", "MODEL_CODEX_BIN"),
    fake_script_envs=("XDIVE_FAKE_SCRIPT_FILE", "MODEL_FAKE_SCRIPT_FILE"),
    fake_ttft_envs=("XDIVE_FAKE_TTFT_MS", "MODEL_FAKE_TTFT_MS"),
    fake_chunk_envs=("XDIVE_FAKE_CHUNK_MS", "MODEL_FAKE_CHUNK_MS"),
    fake_unreliable_envs=("XDIVE_FAKE_UNRELIABLE", "MODEL_FAKE_UNRELIABLE"),
    is_loopback=_is_loopback,
    redact=redact,
    redact_provider_text=redact_provider_text,
    ws_proxy=ws_proxy,
    quote=quote,
    model_space=model_space,
    normalize_key=normalize_key,
    norm1000=NORM1000,
    max_type_chars=MAX_TYPE_CHARS,
    max_wait_ms=MAX_WAIT_MS,
)

for _name in _canonical_providers.SUBMODULES:
    if _name == "_runtime":
        continue
    _mod = _canonical_providers.load_submodule(_name)
    globals()[_name] = _mod
    sys.modules[f"{__name__}.{_name}"] = _mod

# Keep module-level compatibility constants aligned with xdive branding.
_http_mod = sys.modules[f"{__name__}._http"]
_http_mod.USER_AGENT = "xdive/0.1"  # type: ignore[attr-defined]

_chatgpt_mod = sys.modules[f"{__name__}.chatgpt"]
_chatgpt_mod.TOOL_NAME = "xdive_commands"  # type: ignore[attr-defined]
if hasattr(_chatgpt_mod, "TOOL_SPEC") and isinstance(_chatgpt_mod.TOOL_SPEC, dict):
    _chatgpt_mod.TOOL_SPEC["name"] = "xdive_commands"
if hasattr(_chatgpt_mod, "_tool_preamble"):
    _chatgpt_mod.TOOL_PREAMBLE = _chatgpt_mod._tool_preamble()  # type: ignore[attr-defined]

_base_mod = sys.modules[f"{__name__}.base"]
Frame = _base_mod.Frame
Message = _base_mod.Message
Provider = _base_mod.Provider
ProviderError = _base_mod.ProviderError
StreamTiming = _base_mod.StreamTiming
ToolSpec = _base_mod.ToolSpec

# vendor alias -> module name inside xdive.providers (read from src/xdive/vendors.json)
VENDORS: dict[str, str] = planner_modules()

__all__ = [
    "get_provider",
    "instantiate",
    "VENDORS",
    "Provider",
    "Message",
    "Frame",
    "ToolSpec",
    "StreamTiming",
    "ProviderError",
]


def instantiate(module: Any, suffix: str, rest: str, config: Config, **extra: Any) -> Any:
    """Call module.create(rest, config) or fall back to a `*<suffix>` class."""
    create = getattr(module, "create", None)
    if callable(create):
        return create(rest, config, **extra) if extra else create(rest, config)
    for _, cls in inspect.getmembers(module, inspect.isclass):
        if cls.__module__ == module.__name__ and cls.__name__.endswith(suffix):
            params = inspect.signature(cls).parameters
            kwargs: dict[str, Any] = {}
            if "model" in params:
                kwargs["model"] = rest
            if "config" in params:
                kwargs["config"] = config
            kwargs.update({k: v for k, v in extra.items() if k in params})
            return cls(**kwargs)
    raise ValueError(f"{module.__name__} has no create() or *{suffix} class")


def get_provider(spec: str, config: Config | None = None) -> Provider:
    config = config or Config()
    vendor, model = split_spec(spec)
    mod_name = VENDORS.get(vendor)
    if mod_name is None:
        raise ConfigError(f"unknown provider vendor {vendor!r}; known: {', '.join(sorted(VENDORS))}")
    if not model and not model_optional(vendor):  # a row's model_optional (vendors.json): chatgpt names no model
        raise ConfigError(f"provider spec {spec!r} needs a model, e.g. {vendor}:<model>")
    try:
        module = importlib.import_module(f"{__name__}.{mod_name}")
    except ModuleNotFoundError as exc:
        raise ConfigError(f"provider {vendor!r} is not available in this build ({exc.name})") from exc
    extra = {"vendor": vendor} if mod_name == "openai_compatible" else {}
    return instantiate(module, "Provider", model, config, **extra)
