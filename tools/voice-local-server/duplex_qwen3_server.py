#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Offline local-only OpenAI-Realtime-compatible WebSocket bridge for aradhye/duplex-qwen3-4b.

Exposes on 127.0.0.1:8793 by default (zero external HTTP requests, zero auto-downloads):
  GET /health   Honestly reports adapter path, base model availability, device (mps/cpu),
                package versions, missing base weights, and audio-bridge readiness.
  WS  /duplex   OpenAI-Realtime-compatible JSON/PCM framing matching `duplex_qwen3_4b_ws`
                in talk-to-my-ais-by-voice/read-data/transport-adapters.json.

IMPORTANT ARCHITECTURAL NOTE:
  `aradhye/duplex-qwen3-4b` (Apache-2.0) is a frame-synchronous *text-token-stream*
  full-duplex conversational core (80 ms / 12.5 Hz clock, one token in and one token out
  per frame). It does NOT bundle a speech codec (e.g. Mimi), STT, or TTS. To serve live
  PCM audio-in/audio-out, an external streaming STT must feed word tokens onto its 80 ms
  input channel and an external streaming TTS must synthesize its output token stream.
  This server never fakes readiness, transcripts, or audio.

Environment overrides (no hardcoded user paths):
  HF_HUB_CACHE               HuggingFace hub cache root (default: ${HF_HOME}/hub or ~/.cache/huggingface/hub)
  HF_HOME                    HuggingFace home directory (default: ~/.cache/huggingface)
  DUPLEX_QWEN3_ADAPTER_DIR   Explicit local path to aradhye/duplex-qwen3-4b snapshot
  DUPLEX_QWEN3_BASE_MODEL_DIR Explicit local path to Qwen/Qwen3-4B-Instruct-2507 snapshot
  XDIVE_DUPLEX_QWEN3_4B_URL  Client endpoint (default: ws://127.0.0.1:8793/duplex)
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import contextlib
import importlib.metadata
import importlib.util
import json
import os
import struct
import sys
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

try:
    from fastapi import FastAPI, WebSocket, WebSocketDisconnect
    from fastapi.responses import JSONResponse
except ImportError:  # pragma: no cover - allows --check when fastapi is absent
    FastAPI = Any  # type: ignore[misc,assignment]
    WebSocket = Any  # type: ignore[misc,assignment]
    WebSocketDisconnect = Exception  # type: ignore[misc,assignment]
    JSONResponse = Any  # type: ignore[misc,assignment]

DEFAULT_ADAPTER_REPO = "aradhye/duplex-qwen3-4b"
DEFAULT_BASE_MODEL_REPO = "Qwen/Qwen3-4B-Instruct-2507"
DEFAULT_HOST = "127.0.0.1"
DEFAULT_PORT = 8793
DEFAULT_AUDIO_RATE = 24000
DEFAULT_TIMING_TEMPERATURE = 1.0
DEFAULT_MAX_FRAMES = 3000
FRAME_S = 0.08
FRAME_MS = 80
MAX_AUDIO_BUFFER_BYTES = DEFAULT_AUDIO_RATE * 2 * 30  # 30s of mono PCM16 @ 24 kHz

# Frame-stream special symbols (matches aradhye/duplex-qwen3-4b/inference.py)
PAD, EPAD, START = -1, -2, -3  # rows 0, 1, 2 of agent_special.weight
T_PAD, T_EPAD, T_WORD = 0, 1, 2  # type_head logit order

REQUIRED_ADAPTER_FILES = (
    "config.json",
    "duplex.pt",
    "adapter/adapter_config.json",
    "adapter/adapter_model.safetensors",
)
OPTIONAL_ADAPTER_FILES = (
    "inference.py",
    "README.md",
    "LICENSE",
    "metrics.jsonl",
)
REQUIRED_BASE_TOKENIZER_FILES = ("tokenizer_config.json",)
TOKENIZER_ANY_FILES = ("tokenizer.json", "vocab.json")
KEY_PACKAGES = (
    "torch",
    "transformers",
    "peft",
    "fastapi",
    "uvicorn",
    "websockets",
    "safetensors",
    "accelerate",
    "sentencepiece",
    "huggingface_hub",
    "numpy",
)


def _hf_hub_cache_dir() -> Path:
    """Resolve the local HuggingFace hub cache directory without hardcoded user paths."""
    env_hub = os.environ.get("HF_HUB_CACHE")
    if env_hub:
        return Path(os.path.expanduser(env_hub))
    env_home = os.environ.get("HF_HOME")
    if env_home:
        return Path(os.path.expanduser(env_home)) / "hub"
    return Path.home() / ".cache" / "huggingface" / "hub"


def _repo_cache_dir(hub_cache: Path, repo_id: str) -> Path:
    return hub_cache / f"models--{repo_id.replace('/', '--')}"


def _iter_snapshots(repo_cache: Path) -> List[Path]:
    snaps_root = repo_cache / "snapshots"
    if not snaps_root.is_dir():
        return []
    snaps = [p for p in snaps_root.iterdir() if p.is_dir()]
    return sorted(snaps, key=lambda p: p.stat().st_mtime, reverse=True)


def _safe_json(path: Path) -> Optional[Dict[str, Any]]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except Exception:
        return None


def _inspect_safetensors_header(path: Path) -> Dict[str, Any]:
    """Read only the JSON header of a .safetensors file (zero weight allocation)."""
    try:
        size_bytes = path.stat().st_size
        with path.open("rb") as f:
            raw_len = f.read(8)
            if len(raw_len) != 8:
                return {"ok": False, "error": "truncated header length", "size_bytes": size_bytes}
            header_len = struct.unpack("<Q", raw_len)[0]
            if header_len > 64 * 1024 * 1024 or 8 + header_len > size_bytes:
                return {"ok": False, "error": "invalid header length", "size_bytes": size_bytes}
            header = json.loads(f.read(header_len).decode("utf-8"))
        keys = [k for k in header.keys() if k != "__metadata__"]
        dtypes = sorted({str(header[k].get("dtype")) for k in keys if isinstance(header[k], dict)})
        return {"ok": True, "size_bytes": size_bytes, "tensor_count": len(keys), "dtypes": dtypes}
    except Exception as exc:
        return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}


def _check_base_weights(snapshot: Path) -> Tuple[bool, List[str], List[str]]:
    """Inspect whether a local base-model snapshot has config, tokenizer, and weight files."""
    present: List[str] = []
    missing: List[str] = []

    if (snapshot / "config.json").is_file():
        present.append("config.json")
    else:
        missing.append("config.json")

    for name in REQUIRED_BASE_TOKENIZER_FILES:
        if (snapshot / name).is_file():
            present.append(name)
        else:
            missing.append(name)

    tok_hits = [name for name in TOKENIZER_ANY_FILES if (snapshot / name).is_file()]
    if tok_hits:
        present.extend(tok_hits)
    else:
        missing.append("tokenizer.json (or vocab.json)")

    st_files = sorted(p.name for p in snapshot.glob("*.safetensors") if p.is_file())
    bin_files = sorted(p.name for p in snapshot.glob("pytorch_model*.bin") if p.is_file())
    if st_files:
        index_path = snapshot / "model.safetensors.index.json"
        if index_path.is_file():
            idx = _safe_json(index_path)
            if idx and isinstance(idx.get("weight_map"), dict):
                expected = sorted(set(idx["weight_map"].values()))
                absent = [w for w in expected if not (snapshot / w).is_file()]
                if absent:
                    missing.append(f"safetensors shards missing: {absent}")
                else:
                    present.append(f"model.safetensors.index.json ({len(expected)} shards)")
            else:
                missing.append("model.safetensors.index.json (invalid JSON)")
        else:
            present.extend(st_files)
    elif bin_files:
        present.extend(bin_files)
    else:
        missing.append("model weights (*.safetensors or pytorch_model*.bin)")

    return (len(missing) == 0), present, missing


def _probe_packages() -> Dict[str, Optional[str]]:
    versions: Dict[str, Optional[str]] = {}
    for pkg in KEY_PACKAGES:
        try:
            versions[pkg] = importlib.metadata.version(pkg)
        except importlib.metadata.PackageNotFoundError:
            versions[pkg] = None
        except Exception:
            spec = importlib.util.find_spec(pkg)
            versions[pkg] = "installed" if spec is not None else None
    return versions


def _detect_device(requested: str = "auto") -> Dict[str, Any]:
    req = (requested or "auto").strip().lower()
    torch_available = importlib.util.find_spec("torch") is not None
    mps_built = False
    mps_available = False
    cuda_available = False
    if torch_available:
        try:
            import torch  # noqa: PLC0415

            mps_built = bool(torch.backends.mps.is_built())
            mps_available = bool(torch.backends.mps.is_available())
            cuda_available = bool(torch.cuda.is_available())
        except Exception:
            pass

    if req == "auto":
        if cuda_available:
            selected = "cuda"
        elif mps_available:
            selected = "mps"
        else:
            selected = "cpu"
    elif req in ("cuda", "mps", "cpu"):
        selected = req
    else:
        selected = "cpu"

    return {
        "requested": req,
        "selected": selected,
        "mps_built": mps_built,
        "mps_available": mps_available,
        "cuda_available": cuda_available,
    }


def _select_dtype_name(device: str, requested: str = "auto") -> str:
    req = (requested or "auto").strip().lower()
    if req in ("bfloat16", "float16", "float32"):
        return req
    if device in ("cuda", "mps"):
        return "bfloat16"
    return "float32"


def resolve_adapter_dir(explicit: Optional[str] = None) -> Tuple[Optional[Path], List[str]]:
    """Find a local aradhye/duplex-qwen3-4b snapshot without hardcoded paths or network calls."""
    searched: List[str] = []
    candidates: List[Path] = []
    if explicit:
        candidates.append(Path(os.path.expanduser(explicit)))
    env_dir = os.environ.get("DUPLEX_QWEN3_ADAPTER_DIR")
    if env_dir:
        candidates.append(Path(os.path.expanduser(env_dir)))
    hub_cache = _hf_hub_cache_dir()
    candidates.extend(_iter_snapshots(_repo_cache_dir(hub_cache, DEFAULT_ADAPTER_REPO)))

    best_partial: Optional[Path] = None
    for cand in candidates:
        searched.append(str(cand))
        if not cand.is_dir():
            continue
        if all((cand / rel).is_file() for rel in REQUIRED_ADAPTER_FILES):
            return cand, searched
        if best_partial is None:
            best_partial = cand

    return best_partial, searched


def resolve_base_model_dir(base_repo: str, explicit: Optional[str] = None) -> Tuple[Optional[Path], List[str]]:
    """Find a local base-model snapshot without hardcoded paths or network calls."""
    searched: List[str] = []
    candidates: List[Path] = []
    if explicit:
        candidates.append(Path(os.path.expanduser(explicit)))
    env_dir = os.environ.get("DUPLEX_QWEN3_BASE_MODEL_DIR")
    if env_dir:
        candidates.append(Path(os.path.expanduser(env_dir)))
    hub_cache = _hf_hub_cache_dir()
    candidates.extend(_iter_snapshots(_repo_cache_dir(hub_cache, base_repo)))

    best_partial: Optional[Path] = None
    for cand in candidates:
        searched.append(str(cand))
        if not cand.is_dir():
            continue
        ok, _, _ = _check_base_weights(cand)
        if ok:
            return cand, searched
        if best_partial is None:
            best_partial = cand

    return best_partial, searched


@dataclass
class LocalInspection:
    hub_cache_dir: str
    adapter_dir: Optional[str]
    adapter_complete: bool
    adapter_files: Dict[str, Any]
    adapter_config: Optional[Dict[str, Any]]
    peft_config: Optional[Dict[str, Any]]
    adapter_safetensors_header: Optional[Dict[str, Any]]
    base_model_repo: str
    base_model_dir: Optional[str]
    base_model_available: bool
    base_model_present_files: List[str]
    base_model_missing_files: List[str]
    device_info: Dict[str, Any]
    planned_dtype: str
    packages: Dict[str, Optional[str]]
    missing: List[str]
    warnings: List[str]
    searched_adapter_paths: List[str]
    searched_base_paths: List[str]


def inspect_local_environment(
    *,
    adapter_dir_override: Optional[str] = None,
    base_model_dir_override: Optional[str] = None,
    requested_device: str = "auto",
    requested_dtype: str = "auto",
) -> LocalInspection:
    """Strictly offline inspection of adapter, base model, device, and packages."""
    hub_cache = _hf_hub_cache_dir()
    missing: List[str] = []
    warnings: List[str] = []

    adapter_path, searched_adapter = resolve_adapter_dir(adapter_dir_override)
    adapter_files: Dict[str, Any] = {}
    adapter_cfg: Optional[Dict[str, Any]] = None
    peft_cfg: Optional[Dict[str, Any]] = None
    st_header: Optional[Dict[str, Any]] = None
    adapter_complete = False

    if adapter_path is not None and adapter_path.is_dir():
        for rel in REQUIRED_ADAPTER_FILES:
            fp = adapter_path / rel
            exists = fp.is_file()
            adapter_files[rel] = {
                "exists": exists,
                "size_bytes": fp.stat().st_size if exists else None,
            }
            if not exists:
                missing.append(f"adapter_file:{rel}")
        for rel in OPTIONAL_ADAPTER_FILES:
            fp = adapter_path / rel
            adapter_files[rel] = {
                "exists": fp.is_file(),
                "size_bytes": fp.stat().st_size if fp.is_file() else None,
            }
        adapter_complete = all(adapter_files[rel]["exists"] for rel in REQUIRED_ADAPTER_FILES)
        adapter_cfg = _safe_json(adapter_path / "config.json")
        peft_cfg = _safe_json(adapter_path / "adapter" / "adapter_config.json")
        st_path = adapter_path / "adapter" / "adapter_model.safetensors"
        if st_path.is_file():
            st_header = _inspect_safetensors_header(st_path)
            if not st_header.get("ok"):
                missing.append(f"adapter_safetensors_invalid:{st_header.get('error')}")
    else:
        missing.append(f"adapter:{DEFAULT_ADAPTER_REPO} (not found in local HF cache {hub_cache})")

    base_repo = (
        (peft_cfg or {}).get("base_model_name_or_path") or (adapter_cfg or {}).get("model") or DEFAULT_BASE_MODEL_REPO
    )
    base_path, searched_base = resolve_base_model_dir(base_repo, base_model_dir_override)
    base_present: List[str] = []
    base_missing: List[str] = []
    base_available = False

    if base_path is not None and base_path.is_dir():
        base_available, base_present, base_missing = _check_base_weights(base_path)
        if not base_available:
            missing.append(f"base_model:{base_repo} incomplete at {base_path}: {base_missing}")
    else:
        missing.append(f"base_model:{base_repo} (not found in local HF cache {hub_cache})")

    packages = _probe_packages()
    for required_pkg in ("torch", "transformers", "peft", "fastapi", "uvicorn", "websockets"):
        if not packages.get(required_pkg):
            missing.append(f"python_package:{required_pkg}")

    # Compatibility warnings from README / adapter_config.json
    tf_ver = packages.get("transformers")
    if tf_ver:
        try:
            parts = [int(p) for p in tf_ver.split(".")[:2]]
            if tuple(parts) < (4, 51) or tuple(parts) >= (5, 40):
                warnings.append(
                    f"transformers {tf_ver} is outside aradhye/duplex-qwen3-4b documented range (>=4.51, <5.40)"
                )
        except Exception:
            pass

    peft_ver = packages.get("peft")
    saved_peft = (peft_cfg or {}).get("peft_version")
    if peft_ver and saved_peft and peft_ver != saved_peft:
        warnings.append(f"installed peft {peft_ver} differs from adapter_config.json peft_version {saved_peft}")

    device_info = _detect_device(requested_device)
    planned_dtype = _select_dtype_name(device_info["selected"], requested_dtype)
    if device_info["selected"] == "mps" and planned_dtype == "bfloat16":
        warnings.append(
            "running on Apple Silicon MPS with bfloat16 base weights (upstream inference.py defaults to float32 on non-CUDA; verify numerical parity once base weights are cached)"
        )
    if requested_device == "mps" and not device_info["mps_available"]:
        warnings.append("MPS requested but torch.backends.mps.is_available() is False; falling back to CPU")
        device_info["selected"] = "cpu"
        planned_dtype = _select_dtype_name("cpu", requested_dtype)

    warnings.append(
        "aradhye/duplex-qwen3-4b is a text-token-stream full-duplex core (80 ms clock); no Mimi/audio codec, STT, or TTS is bundled. External streaming STT/TTS is required for PCM audio I/O."
    )

    return LocalInspection(
        hub_cache_dir=str(hub_cache),
        adapter_dir=str(adapter_path) if adapter_path is not None else None,
        adapter_complete=adapter_complete,
        adapter_files=adapter_files,
        adapter_config=adapter_cfg,
        peft_config=peft_cfg,
        adapter_safetensors_header=st_header,
        base_model_repo=base_repo,
        base_model_dir=str(base_path) if base_path is not None else None,
        base_model_available=base_available,
        base_model_present_files=base_present,
        base_model_missing_files=base_missing,
        device_info=device_info,
        planned_dtype=planned_dtype,
        packages=packages,
        missing=missing,
        warnings=warnings,
        searched_adapter_paths=searched_adapter,
        searched_base_paths=searched_base,
    )


class DuplexEngine:
    """Offline frame-synchronous Duplex-Qwen3-4B runtime (loaded only when base weights exist)."""

    def __init__(
        self,
        adapter_dir: Path,
        base_model_dir: Path,
        device: str,
        dtype_name: str,
    ) -> None:
        # Enforce strict offline mode inside HF libraries
        os.environ.setdefault("HF_HUB_OFFLINE", "1")
        os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")

        import torch  # noqa: PLC0415
        from peft import PeftModel  # noqa: PLC0415
        from transformers import AutoModelForCausalLM, AutoTokenizer  # noqa: PLC0415

        self.torch = torch
        self.device = torch.device(device)
        dtype_map = {
            "bfloat16": torch.bfloat16,
            "float16": torch.float16,
            "float32": torch.float32,
        }
        self.dtype = dtype_map.get(dtype_name, torch.float32)
        self.dtype_name = dtype_name
        self.adapter_dir = adapter_dir
        self.base_model_dir = base_model_dir

        t0 = time.perf_counter()
        self.tok = AutoTokenizer.from_pretrained(str(base_model_dir), local_files_only=True)
        lm = AutoModelForCausalLM.from_pretrained(
            str(base_model_dir),
            local_files_only=True,
            torch_dtype=self.dtype,
        ).to(self.device)
        lm = (
            PeftModel.from_pretrained(
                lm,
                str(adapter_dir / "adapter"),
                local_files_only=True,
            )
            .get_base_model()
            .eval()
        )
        self.body = lm.model
        self.lm_head = lm.lm_head
        self.E = lm.get_input_embeddings().weight  # frozen, tied to lm_head
        state = torch.load(str(adapter_dir / "duplex.pt"), map_location="cpu", weights_only=True)
        self.io = {k: v.to(self.device) for k, v in state.items()}
        self.load_seconds = round(time.perf_counter() - t0, 3)

    def autocast(self):
        if self.device.type == "cuda":
            return self.torch.autocast("cuda", dtype=self.dtype)
        return contextlib.nullcontext()

    def prefix_ids(self, system_prompt: str) -> List[int]:
        ids: List[int] = []
        if system_prompt:
            ids += self.tok.encode(
                f"<|im_start|>system\n{system_prompt}<|im_end|>\n",
                add_special_tokens=False,
            )
        return ids + self.tok.encode("<|im_start|>assistant\n", add_special_tokens=False)

    def encode_heard_text(self, text: str) -> List[int]:
        return self.tok.encode(text, add_special_tokens=False)

    def decode_tokens(self, token_ids: List[int]) -> str:
        return self.tok.decode(token_ids, skip_special_tokens=False)


class DuplexSpeakerSession:
    """One active 80 ms frame-synchronous Speaker state (KV cache + previous token)."""

    def __init__(
        self,
        engine: DuplexEngine,
        system_prompt: str = "",
        timing_temperature: float = DEFAULT_TIMING_TEMPERATURE,
        seed: int = 0,
    ) -> None:
        torch = engine.torch
        self.engine = engine
        self.system_prompt = system_prompt
        self.timing_temperature = float(timing_temperature)
        self.generator = torch.Generator(device="cpu").manual_seed(int(seed))
        self.frame_index = 0
        self.prev = START
        self.past = None
        self.reset(system_prompt)

    def reset(self, system_prompt: Optional[str] = None) -> None:
        torch = self.engine.torch
        if system_prompt is not None:
            self.system_prompt = system_prompt
        ids = torch.tensor(self.engine.prefix_ids(self.system_prompt), device=self.engine.device)
        with torch.no_grad(), self.engine.autocast():
            self.past = self.engine.body(inputs_embeds=self.engine.E[ids][None], use_cache=True).past_key_values
        self.prev = START
        self.frame_index = 0

    def step(self, heard: Optional[int]) -> Dict[str, Any]:
        torch = self.engine.torch
        import torch.nn.functional as F  # noqa: PLC0415

        e = self.engine
        io = e.io
        with torch.no_grad():
            own = io["agent_special.weight"][-self.prev - 1] if self.prev < 0 else e.E[self.prev].float()
            other = io["user_pad"] if heard is None else io["user_table.weight"][int(heard)]
            with e.autocast():
                out = e.body(
                    inputs_embeds=(own + other).to(e.dtype)[None, None],
                    past_key_values=self.past,
                    use_cache=True,
                )
                h = out.last_hidden_state[0, -1]
                kind = F.linear(h.float(), io["type_head.weight"], io["type_head.bias"]).float()
                if self.prev in (PAD, START):
                    kind[T_WORD] = float("-inf")
                if self.prev == EPAD:
                    kind[T_PAD] = kind[T_EPAD] = float("-inf")
                if self.timing_temperature > 0.0:
                    probs = (kind / self.timing_temperature).softmax(-1).cpu()
                    choice = int(torch.multinomial(probs, 1, generator=self.generator).item())
                else:
                    choice = int(kind.argmax().item())
                word_id = int(e.lm_head(h).argmax().item()) if choice == T_WORD else None

            self.past = out.past_key_values
            self.prev = word_id if choice == T_WORD else (PAD if choice == T_PAD else EPAD)
            idx = self.frame_index
            self.frame_index += 1

        kind_name = "WORD" if choice == T_WORD else ("PAD" if choice == T_PAD else "EPAD")
        text = e.decode_tokens([word_id]) if word_id is not None else ""
        return {
            "frame": idx,
            "time_s": round(idx * FRAME_S, 3),
            "kind": kind_name,
            "token_id": word_id if word_id is not None else self.prev,
            "text": text,
        }


class DuplexRuntime:
    """Thread-safe wrapper managing local inspection, optional model loading, and inference."""

    def __init__(
        self,
        inspection: LocalInspection,
        load_model: bool = True,
    ) -> None:
        self.inspection = inspection
        self.engine: Optional[DuplexEngine] = None
        self.load_error: Optional[str] = None
        self.executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="duplex-qwen3")

        if load_model and not inspection.missing and inspection.adapter_dir and inspection.base_model_dir:
            try:
                self.engine = self.executor.submit(
                    DuplexEngine,
                    Path(inspection.adapter_dir),
                    Path(inspection.base_model_dir),
                    inspection.device_info["selected"],
                    inspection.planned_dtype,
                ).result()
            except Exception as exc:
                self.load_error = f"{type(exc).__name__}: {exc}"
                self.engine = None

    @property
    def ready(self) -> bool:
        return self.engine is not None

    def health_payload(self) -> Dict[str, Any]:
        insp = self.inspection
        missing = list(insp.missing)
        if self.load_error:
            missing.append(f"model_load_error:{self.load_error}")
        ready = self.ready
        return {
            "status": "ok" if ready else "degraded",
            "ready": ready,
            "loaded": ready,
            "offline_only": True,
            "engine": "duplex-qwen3-4b",
            "transport_adapter_id": "duplex_qwen3_4b_ws",
            "wire_dialect": "openai_realtime_ws",
            "model": DEFAULT_ADAPTER_REPO,
            "base_model": insp.base_model_repo,
            "modality": "text_token_stream_core",
            "audio_codec_bundled": False,
            "audio_bridge_attached": False,
            "frame_ms": FRAME_MS,
            "frame_hz": round(1000.0 / FRAME_MS, 2),
            "audio_rate": DEFAULT_AUDIO_RATE,
            "output_audio_rate": DEFAULT_AUDIO_RATE,
            "max_frames": (insp.adapter_config or {}).get("args", {}).get("max_frames", DEFAULT_MAX_FRAMES),
            "hub_cache_dir": insp.hub_cache_dir,
            "adapter_dir": insp.adapter_dir,
            "adapter_complete": insp.adapter_complete,
            "adapter_files": insp.adapter_files,
            "adapter_safetensors_header": insp.adapter_safetensors_header,
            "adapter_step": (insp.adapter_config or {}).get("step"),
            "base_model_dir": insp.base_model_dir,
            "base_model_available": insp.base_model_available,
            "base_model_present_files": insp.base_model_present_files,
            "base_model_missing_files": insp.base_model_missing_files,
            "device": self.engine.device.type if self.engine else insp.device_info["selected"],
            "device_info": insp.device_info,
            "dtype": self.engine.dtype_name if self.engine else insp.planned_dtype,
            "load_seconds": self.engine.load_seconds if self.engine else None,
            "packages": insp.packages,
            "missing": missing,
            "warnings": insp.warnings,
            "endpoints": {
                "health": "/health",
                "duplex_ws": "/duplex",
            },
        }


@dataclass
class ClientSessionState:
    session_id: str = field(default_factory=lambda: f"sess_{uuid.uuid4().hex[:16]}")
    instructions: str = ""
    timing_temperature: float = DEFAULT_TIMING_TEMPERATURE
    sample_rate: int = DEFAULT_AUDIO_RATE
    modalities: List[str] = field(default_factory=lambda: ["text", "audio"])
    voice: str = "duplex_qwen3_4b"
    turn_detection: Optional[Dict[str, Any]] = None
    audio_buffer: bytearray = field(default_factory=bytearray)
    audio_chunks_received: int = 0
    total_audio_bytes: int = 0
    heard_token_queue: List[int] = field(default_factory=list)
    speaker: Optional[DuplexSpeakerSession] = None
    active_cancel: Optional[threading.Event] = None
    active_response_id: Optional[str] = None
    items: List[Dict[str, Any]] = field(default_factory=list)

    def to_session_payload(self, runtime: DuplexRuntime) -> Dict[str, Any]:
        return {
            "id": self.session_id,
            "object": "realtime.session",
            "model": DEFAULT_ADAPTER_REPO,
            "base_model": runtime.inspection.base_model_repo,
            "ready": runtime.ready,
            "modality": "text_token_stream_core",
            "audio_bridge_attached": False,
            "modalities": self.modalities,
            "instructions": self.instructions,
            "voice": self.voice,
            "input_audio_format": "pcm16",
            "output_audio_format": "pcm16",
            "sample_rate": self.sample_rate,
            "frame_ms": FRAME_MS,
            "timing_temperature": self.timing_temperature,
            "turn_detection": self.turn_detection,
            "missing": runtime.health_payload()["missing"],
        }


def _event(event_type: str, **payload: Any) -> Dict[str, Any]:
    msg: Dict[str, Any] = {
        "event_id": f"evt_{uuid.uuid4().hex[:16]}",
        "type": event_type,
    }
    msg.update(payload)
    return msg


def _error_event(
    code: str, message: str, *, err_type: str = "invalid_request_error", extra: Optional[Dict[str, Any]] = None
) -> Dict[str, Any]:
    err: Dict[str, Any] = {
        "type": err_type,
        "code": code,
        "message": message,
    }
    if extra:
        err.update(extra)
    return _event("error", error=err)


def build_app(runtime: DuplexRuntime):
    if FastAPI is Any:
        raise RuntimeError("fastapi is required to start the HTTP/WebSocket server")

    app = FastAPI(title="Duplex-Qwen3-4B Local Offline Server", version="0.1.0")

    @app.get("/health")
    def health() -> JSONResponse:
        payload = runtime.health_payload()
        return JSONResponse(status_code=200, content=payload)

    @app.websocket("/duplex")
    async def duplex_ws(ws: WebSocket) -> None:
        await ws.accept()
        state = ClientSessionState(timing_temperature=DEFAULT_TIMING_TEMPERATURE)
        await ws.send_json(_event("session.created", session=state.to_session_payload(runtime)))

        loop = asyncio.get_running_loop()

        def _ensure_speaker() -> DuplexSpeakerSession:
            assert runtime.engine is not None
            if state.speaker is None:
                state.speaker = DuplexSpeakerSession(
                    runtime.engine,
                    system_prompt=state.instructions,
                    timing_temperature=state.timing_temperature,
                )
            return state.speaker

        def _append_pcm_bytes(raw: bytes) -> None:
            if not raw:
                return
            state.audio_chunks_received += 1
            state.total_audio_bytes += len(raw)
            if len(state.audio_buffer) + len(raw) > MAX_AUDIO_BUFFER_BYTES:
                overflow = (len(state.audio_buffer) + len(raw)) - MAX_AUDIO_BUFFER_BYTES
                if overflow >= len(state.audio_buffer):
                    state.audio_buffer.clear()
                else:
                    del state.audio_buffer[:overflow]
            state.audio_buffer.extend(raw[-MAX_AUDIO_BUFFER_BYTES:])

        try:
            while True:
                incoming = await ws.receive()
                if incoming.get("type") == "websocket.disconnect":
                    break

                # Binary PCM16 frame support
                if incoming.get("bytes") is not None:
                    _append_pcm_bytes(incoming["bytes"])
                    continue

                raw_text = incoming.get("text")
                if raw_text is None:
                    continue

                try:
                    msg = json.loads(raw_text)
                except json.JSONDecodeError as exc:
                    await ws.send_json(_error_event("invalid_json", f"Invalid JSON frame: {exc}"))
                    continue

                if not isinstance(msg, dict) or not isinstance(msg.get("type"), str):
                    await ws.send_json(
                        _error_event("invalid_event", "JSON event must be an object with string field 'type'")
                    )
                    continue

                ev_type = msg["type"]

                if ev_type == "ping":
                    await ws.send_json(_event("pong", ts_ms=int(time.time() * 1000)))
                    continue

                if ev_type == "session.update":
                    sess = msg.get("session") if isinstance(msg.get("session"), dict) else {}
                    reset_needed = False
                    if "instructions" in sess and isinstance(sess["instructions"], str):
                        if sess["instructions"] != state.instructions:
                            state.instructions = sess["instructions"]
                            reset_needed = True
                    if "modalities" in sess and isinstance(sess["modalities"], list):
                        state.modalities = [str(m) for m in sess["modalities"]]
                    if "voice" in sess and isinstance(sess["voice"], str):
                        state.voice = sess["voice"]
                    if "sample_rate" in sess and isinstance(sess["sample_rate"], int) and sess["sample_rate"] > 0:
                        state.sample_rate = sess["sample_rate"]
                    if "timing_temperature" in sess:
                        try:
                            temp = float(sess["timing_temperature"])
                            if 0.0 <= temp <= 5.0:
                                state.timing_temperature = temp
                                if state.speaker is not None:
                                    state.speaker.timing_temperature = temp
                        except (TypeError, ValueError):
                            await ws.send_json(
                                _error_event("invalid_param", "timing_temperature must be numeric in [0.0, 5.0]")
                            )
                            continue
                    if "turn_detection" in sess:
                        td = sess["turn_detection"]
                        if td is None or isinstance(td, dict):
                            state.turn_detection = td

                    if reset_needed and state.speaker is not None and runtime.ready:
                        await loop.run_in_executor(runtime.executor, state.speaker.reset, state.instructions)

                    await ws.send_json(_event("session.updated", session=state.to_session_payload(runtime)))
                    continue

                if ev_type == "input_audio_buffer.append":
                    audio_b64 = msg.get("audio")
                    if not isinstance(audio_b64, str):
                        await ws.send_json(
                            _error_event(
                                "missing_audio", "input_audio_buffer.append requires base64 string field 'audio'"
                            )
                        )
                        continue
                    try:
                        raw_pcm = base64.b64decode(audio_b64, validate=True)
                    except Exception:
                        await ws.send_json(_error_event("invalid_audio_base64", "field 'audio' is not valid base64"))
                        continue
                    _append_pcm_bytes(raw_pcm)
                    continue

                if ev_type == "input_audio_buffer.clear":
                    state.audio_buffer.clear()
                    await ws.send_json(_event("input_audio_buffer.cleared"))
                    continue

                if ev_type == "input_audio_buffer.commit":
                    buffered_bytes = len(state.audio_buffer)
                    state.audio_buffer.clear()
                    item_id = f"item_{uuid.uuid4().hex[:16]}"
                    await ws.send_json(
                        _event(
                            "input_audio_buffer.committed",
                            item_id=item_id,
                            bytes_committed=buffered_bytes,
                            audio_bridge_attached=False,
                        )
                    )
                    if not runtime.ready:
                        await ws.send_json(
                            _error_event(
                                "base_model_missing",
                                "Cannot run Duplex-Qwen3-4B: base weights or dependencies are missing locally.",
                                err_type="model_unavailable",
                                extra={"missing": runtime.health_payload()["missing"]},
                            )
                        )
                    elif buffered_bytes > 0:
                        await ws.send_json(
                            _error_event(
                                "audio_bridge_not_attached",
                                "aradhye/duplex-qwen3-4b consumes text token IDs on an 80 ms clock (no audio codec/STT bundled). Attach an external streaming STT or send text via conversation.item.create / duplex.tokens.append.",
                                err_type="unsupported_modality",
                            )
                        )
                    continue

                if ev_type == "conversation.item.create":
                    item = msg.get("item")
                    if not isinstance(item, dict):
                        await ws.send_json(
                            _error_event("invalid_item", "conversation.item.create requires object field 'item'")
                        )
                        continue
                    item_id = item.get("id") or f"item_{uuid.uuid4().hex[:16]}"
                    stored = dict(item, id=item_id)
                    state.items.append(stored)
                    text_parts: List[str] = []
                    for part in item.get("content") or []:
                        if (
                            isinstance(part, dict)
                            and part.get("type") in ("input_text", "text")
                            and isinstance(part.get("text"), str)
                        ):
                            text_parts.append(part["text"])
                    if text_parts and runtime.ready and runtime.engine is not None:
                        joined = " ".join(p.strip() for p in text_parts if p.strip())
                        if joined:
                            toks = runtime.engine.encode_heard_text(joined)
                            state.heard_token_queue.extend(toks)
                    await ws.send_json(_event("conversation.item.created", item=stored))
                    continue

                if ev_type == "duplex.tokens.append":
                    if not runtime.ready or runtime.engine is None:
                        await ws.send_json(
                            _error_event(
                                "base_model_missing",
                                "Cannot tokenize/enqueue duplex tokens: model is not loaded locally.",
                                err_type="model_unavailable",
                                extra={"missing": runtime.health_payload()["missing"]},
                            )
                        )
                        continue
                    tokens = msg.get("token_ids")
                    text = msg.get("text")
                    added = 0
                    if isinstance(tokens, list):
                        for t in tokens:
                            if isinstance(t, int) and t >= 0:
                                state.heard_token_queue.append(t)
                                added += 1
                    elif isinstance(text, str) and text:
                        enc = runtime.engine.encode_heard_text(text)
                        state.heard_token_queue.extend(enc)
                        added += len(enc)
                    await ws.send_json(
                        _event(
                            "duplex.tokens.appended",
                            added=added,
                            queued=len(state.heard_token_queue),
                        )
                    )
                    continue

                if ev_type == "response.cancel":
                    if state.active_cancel is not None:
                        state.active_cancel.set()
                    await ws.send_json(
                        _event(
                            "response.done",
                            response={
                                "id": state.active_response_id or f"resp_{uuid.uuid4().hex[:16]}",
                                "object": "realtime.response",
                                "status": "cancelled",
                                "output": [],
                            },
                        )
                    )
                    state.active_response_id = None
                    continue

                if ev_type == "response.create":
                    if not runtime.ready or runtime.engine is None:
                        await ws.send_json(
                            _error_event(
                                "base_model_missing",
                                "Duplex-Qwen3-4B is not ready: required base weights or packages are missing locally. No fake output generated.",
                                err_type="model_unavailable",
                                extra={"missing": runtime.health_payload()["missing"]},
                            )
                        )
                        continue

                    resp_cfg = msg.get("response") if isinstance(msg.get("response"), dict) else {}
                    max_frames = int(resp_cfg.get("max_frames", 125))  # default 10s (125 * 80 ms)
                    max_frames = max(1, min(max_frames, DEFAULT_MAX_FRAMES))
                    emit_frames = bool(resp_cfg.get("emit_frames", False))
                    stop_silence_frames = int(resp_cfg.get("stop_silence_frames", 15))  # 1.2s after speaking

                    resp_id = f"resp_{uuid.uuid4().hex[:16]}"
                    item_id = f"item_{uuid.uuid4().hex[:16]}"
                    cancel_ev = threading.Event()
                    state.active_cancel = cancel_ev
                    state.active_response_id = resp_id

                    await ws.send_json(
                        _event(
                            "response.created",
                            response={
                                "id": resp_id,
                                "object": "realtime.response",
                                "status": "in_progress",
                                "output": [],
                            },
                        )
                    )
                    await ws.send_json(
                        _event(
                            "response.output_item.added",
                            response_id=resp_id,
                            output_index=0,
                            item={
                                "id": item_id,
                                "object": "realtime.item",
                                "type": "message",
                                "role": "assistant",
                                "status": "in_progress",
                                "content": [],
                            },
                        )
                    )

                    speaker = await loop.run_in_executor(runtime.executor, _ensure_speaker)
                    collected_text: List[str] = []
                    saw_word = False
                    silence_run = 0
                    cancelled = False

                    for _ in range(max_frames):
                        if cancel_ev.is_set():
                            cancelled = True
                            break
                        heard = state.heard_token_queue.pop(0) if state.heard_token_queue else None
                        frame_out = await loop.run_in_executor(runtime.executor, speaker.step, heard)
                        if emit_frames:
                            await ws.send_json(_event("duplex.frame", response_id=resp_id, **frame_out))
                        if frame_out["kind"] == "WORD":
                            saw_word = True
                            silence_run = 0
                            delta = frame_out["text"]
                            if delta:
                                collected_text.append(delta)
                                await ws.send_json(
                                    _event(
                                        "response.text.delta",
                                        response_id=resp_id,
                                        item_id=item_id,
                                        output_index=0,
                                        content_index=0,
                                        delta=delta,
                                    )
                                )
                                await ws.send_json(
                                    _event(
                                        "response.audio_transcript.delta",
                                        response_id=resp_id,
                                        item_id=item_id,
                                        output_index=0,
                                        content_index=0,
                                        delta=delta,
                                    )
                                )
                        else:
                            if saw_word:
                                silence_run += 1
                                if not state.heard_token_queue and silence_run >= stop_silence_frames:
                                    break

                    full_text = "".join(collected_text)
                    status = "cancelled" if cancelled else "completed"
                    await ws.send_json(
                        _event(
                            "response.text.done",
                            response_id=resp_id,
                            item_id=item_id,
                            output_index=0,
                            content_index=0,
                            text=full_text,
                        )
                    )
                    await ws.send_json(
                        _event(
                            "response.audio_transcript.done",
                            response_id=resp_id,
                            item_id=item_id,
                            output_index=0,
                            content_index=0,
                            transcript=full_text,
                        )
                    )
                    await ws.send_json(
                        _event(
                            "response.output_item.done",
                            response_id=resp_id,
                            output_index=0,
                            item={
                                "id": item_id,
                                "object": "realtime.item",
                                "type": "message",
                                "role": "assistant",
                                "status": status,
                                "content": [{"type": "text", "text": full_text}],
                            },
                        )
                    )
                    await ws.send_json(
                        _event(
                            "response.done",
                            response={
                                "id": resp_id,
                                "object": "realtime.response",
                                "status": status,
                                "output": [{"id": item_id, "type": "message", "role": "assistant", "text": full_text}],
                                "audio_bridge_attached": False,
                            },
                        )
                    )
                    state.active_cancel = None
                    state.active_response_id = None
                    continue

                await ws.send_json(_error_event("unsupported_event", f"Unsupported event type: {ev_type!r}"))
        except WebSocketDisconnect:
            pass
        finally:
            if state.active_cancel is not None:
                state.active_cancel.set()

    return app


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Offline local-only OpenAI-Realtime-compatible WebSocket server for aradhye/duplex-qwen3-4b."
    )
    parser.add_argument("--host", default=DEFAULT_HOST, help=f"Bind address (default: {DEFAULT_HOST})")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT, help=f"Port (default: {DEFAULT_PORT})")
    parser.add_argument("--adapter-dir", default=None, help="Override local aradhye/duplex-qwen3-4b snapshot dir")
    parser.add_argument("--base-model-dir", default=None, help="Override local Qwen3-4B-Instruct-2507 snapshot dir")
    parser.add_argument("--device", default="auto", choices=("auto", "mps", "cpu", "cuda"))
    parser.add_argument("--dtype", default="auto", choices=("auto", "bfloat16", "float16", "float32"))
    parser.add_argument("--check", action="store_true", help="Run offline feasibility check, print JSON, and exit")
    parser.add_argument("--strict", action="store_true", help="Exit non-zero if base model weights or deps are missing")
    args = parser.parse_args()

    # Enforce strict offline behavior in huggingface_hub / transformers
    os.environ.setdefault("HF_HUB_OFFLINE", "1")
    os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")

    inspection = inspect_local_environment(
        adapter_dir_override=args.adapter_dir,
        base_model_dir_override=args.base_model_dir,
        requested_device=args.device,
        requested_dtype=args.dtype,
    )
    runtime = DuplexRuntime(inspection, load_model=not args.check)
    payload = runtime.health_payload()

    if args.check:
        print(json.dumps(payload, indent=2))
        if args.strict and not payload["ready"]:
            return 2
        return 0

    if args.strict and not payload["ready"]:
        print(json.dumps(payload, indent=2), file=sys.stderr)
        return 2

    if args.host not in ("127.0.0.1", "localhost", "::1"):
        print(f"duplex-qwen3-server: refusing non-loopback host {args.host!r} (local-only server)", file=sys.stderr)
        return 1

    import uvicorn  # noqa: PLC0415

    status_note = "READY" if payload["ready"] else f"DEGRADED (missing={payload['missing']})"
    print(
        f"duplex-qwen3-server: {status_note} on http://{args.host}:{args.port} "
        f"(health=/health, ws=ws://{args.host}:{args.port}/duplex, device={payload['device']}, dtype={payload['dtype']})",
        flush=True,
    )
    app = build_app(runtime)
    uvicorn.run(app, host=args.host, port=args.port, log_level="warning")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
