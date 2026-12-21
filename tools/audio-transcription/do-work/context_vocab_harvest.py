"""Clean-room GPU-Terminal Context Vocab Harvest Helper.

Extracts active technical identifiers (filenames, camelCase/PascalCase,
snake_case, kebab-case, CLI flags, repo/module names) from Accessibility text
OR focused-window Vision OCR fallback when macOS AXUIElement returns empty text
(e.g. GPU-rendered terminals such as Ghostty, Alacritty, Kitty, WezTerm).

Honors `tools/read-what-is-on-screen/read-data/rules.json` privacy gates
(`never_read_bundles`, `never_read_title_words`, `secret_patterns`) BEFORE
any identifier reaches the active STT hot-vocab list.
Zero GPL code; zero closed app enums.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
from collections import Counter
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Iterable

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "gpu-terminal-context-policy.json"
DEFAULT_SCREEN_RULES_CANDIDATES = (
    _TOOL_ROOT.parent / "read-what-is-on-screen" / "read-data" / "rules.json",
)

# Technical identifier patterns
_FILENAME_RE = re.compile(
    r"\b[A-Za-z0-9_.-]+?\.(?:py|rs|swift|ts|tsx|js|jsx|mjs|cjs|json|toml|yaml|yml|md|sh|sql|onnx|gguf|mlmodelc|go|c|cc|cpp|h|hpp|css|html|env|lock|txt|csv)\b"
)
_REPO_OR_NAMESPACE_RE = re.compile(
    r"\b[A-Za-z][A-Za-z0-9_-]{1,35}(?:/|::)[A-Za-z0-9_.-]{2,50}\b"
)
_CLI_FLAG_RE = re.compile(r"(?<!\w)(--[a-zA-Z][a-zA-Z0-9-]{1,40}|-[A-Za-z])(?![A-Za-z0-9_-])")
_CAMEL_OR_PASCAL_RE = re.compile(
    r"\b(?:[a-z]+[A-Z][A-Za-z0-9]*|[A-Z]{2,}[a-z][A-Za-z0-9]*|[A-Z][a-z]+[A-Z][A-Za-z0-9]*)\b"
)
_SNAKE_RE = re.compile(r"\b[A-Za-z][A-Za-z0-9]*(?:_[A-Za-z0-9]+)+\b")
_KEBAB_RE = re.compile(r"\b[a-zA-Z][a-zA-Z0-9]*(?:-[a-zA-Z0-9]+)+\b")
_ACRONYM_OR_MIXED_RE = re.compile(r"\b(?:[A-Z]{2,}[0-9]+[A-Za-z0-9]*|[A-Z]{3,10})\b")
_PURE_HEX_RE = re.compile(r"^[0-9a-fA-F]+$")

_SWIFT_VISION_OCR_SCRIPT = r"""
import Foundation
import Vision
import AppKit

guard CommandLine.arguments.count >= 2 else {
    fputs("missing image path\n", stderr)
    exit(2)
}
let path = CommandLine.arguments[1]
let level = CommandLine.arguments.count >= 3 ? CommandLine.arguments[2] : "accurate"
guard let image = NSImage(contentsOfFile: path),
      let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("unable to load image\n", stderr)
    exit(1)
}
let request = VNRecognizeTextRequest()
request.recognitionLevel = (level == "fast") ? .fast : .accurate
request.usesLanguageCorrection = false
let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
try handler.perform([request])
let observations = request.results ?? []
for obs in observations {
    if let candidate = obs.topCandidates(1).first {
        print(candidate.string)
    }
}
"""


@dataclass(frozen=True)
class ContextHarvestResult:
    source: str  # "accessibility" | "vision_ocr_fallback" | "skipped_privacy" | "empty"
    bundle_id: str
    app_name: str
    window_title: str
    terms: tuple[str, ...]
    scrubbed_chars: int
    reason: str | None = None


def load_context_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    return json.loads(target.read_text(encoding="utf-8"))


def load_screen_rules(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    if path is not None:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    for candidate in DEFAULT_SCREEN_RULES_CANDIDATES:
        if candidate.is_file():
            return json.loads(candidate.read_text(encoding="utf-8"))
    return {
        "never_read_bundles": [],
        "never_read_title_words": [],
        "secret_patterns": [],
    }


def _compile_secret_patterns(rules: dict[str, Any]) -> list[re.Pattern[str]]:
    compiled: list[re.Pattern[str]] = []
    for raw in rules.get("secret_patterns", []):
        compiled.append(re.compile(str(raw)))
    return compiled


def scrub_secrets(text: str, rules: dict[str, Any]) -> str:
    out = text
    for pattern in _compile_secret_patterns(rules):
        out = pattern.sub("[removed]", out)
    return out


def is_privacy_blocked(bundle_id: str, window_title: str, rules: dict[str, Any]) -> str | None:
    never_bundles = {str(b).casefold() for b in rules.get("never_read_bundles", [])}
    if bundle_id and bundle_id.casefold() in never_bundles:
        return f"never_read_bundle:{bundle_id}"
    title_cf = (window_title or "").casefold()
    for word in rules.get("never_read_title_words", []):
        if str(word).casefold() in title_cf:
            return f"never_read_title:{word}"
    return None


def is_gpu_rendered_terminal(bundle_id: str, app_name: str, policy: dict[str, Any]) -> bool:
    bundles = {str(b).casefold() for b in policy.get("gpu_rendered_terminal_bundles", [])}
    if bundle_id and bundle_id.casefold() in bundles:
        return True
    hints = [str(h).casefold() for h in policy.get("gpu_rendered_app_name_hints", [])]
    name_cf = (app_name or "").casefold()
    return any(h and h in name_cf for h in hints)


def extract_technical_identifiers(
    text: str,
    *,
    policy: dict[str, Any] | None = None,
    rules: dict[str, Any] | None = None,
    max_terms: int | None = None,
) -> list[str]:
    """Extract ranked technical identifiers suitable for STT hot-vocab biasing.

    Always scrubs secrets first when `rules` are provided (or auto-loaded).
    """
    cfg = policy or load_context_policy()
    screen_rules = rules if rules is not None else load_screen_rules()
    ext_cfg = cfg.get("identifier_extraction", {})
    limit = int(max_terms if max_terms is not None else ext_cfg.get("max_terms", 128))
    min_len = int(ext_cfg.get("min_token_length", 2))
    max_len = int(ext_cfg.get("max_token_length", 80))
    hex_cutoff = int(ext_cfg.get("exclude_pure_hex_min_length", 16))
    stopwords = {str(w).casefold() for w in ext_cfg.get("exclude_stopwords", [])}

    clean_text = scrub_secrets(text or "", screen_rules)
    # Normalize typographic dashes occasionally emitted by Vision OCR on CLI flags (e.g. "—-flag" -> "--flag")
    clean_text = clean_text.replace("\u2014", "-").replace("\u2013", "-")
    if not clean_text.strip():
        return []

    weighted_counts: Counter[str] = Counter()
    canonical_case: dict[str, str] = {}

    def _add(token: str, weight: int) -> None:
        tok = token.strip(".,;:()[]{}<>\"'`")
        if len(tok) < min_len or len(tok) > max_len:
            return
        if "[removed]" in tok:
            return
        cf = tok.casefold()
        if cf in stopwords:
            return
        if len(tok) >= hex_cutoff and _PURE_HEX_RE.match(tok):
            return
        if tok.isdigit():
            return
        weighted_counts[cf] += weight
        # Prefer richer casing (mixed case / symbol-preserving) over plain lowercase
        prev = canonical_case.get(cf)
        if prev is None or (prev.islower() and not tok.islower()):
            canonical_case[cf] = tok

    # Higher structural specificity receives higher weight
    for m in _FILENAME_RE.finditer(clean_text):
        _add(m.group(0), 5)
    for m in _REPO_OR_NAMESPACE_RE.finditer(clean_text):
        full = m.group(0)
        _add(full, 5)
        for part in re.split(r"(?:/|::)", full):
            if len(part) >= 3:
                _add(part, 3)
    for m in _SNAKE_RE.finditer(clean_text):
        _add(m.group(0), 4)
    for m in _CAMEL_OR_PASCAL_RE.finditer(clean_text):
        _add(m.group(0), 4)
    for m in _CLI_FLAG_RE.finditer(clean_text):
        flag = m.group(1)
        if len(flag) >= 3:  # skip single-char noise unless meaningful
            _add(flag, 3)
    for m in _KEBAB_RE.finditer(clean_text):
        tok = m.group(0)
        if not tok.startswith("-"):
            _add(tok, 3)
    for m in _ACRONYM_OR_MIXED_RE.finditer(clean_text):
        _add(m.group(0), 2)

    ranked = [
        canonical_case[cf]
        for cf, _ in sorted(weighted_counts.items(), key=lambda kv: (-kv[1], -len(canonical_case[kv[0]]), kv[0]))
    ]
    return ranked[:limit]


def find_focused_window_id_macos(pid: int | None = None, bundle_id: str | None = None) -> int | None:
    """Locate the frontmost on-screen window ID via Quartz (macOS only; returns None elsewhere)."""
    try:
        import Quartz  # type: ignore[import-not-found]
    except Exception:
        return None

    options = Quartz.kCGWindowListOptionOnScreenOnly | Quartz.kCGWindowListExcludeDesktopElements
    windows = Quartz.CGWindowListCopyWindowInfo(options, Quartz.kCGNullWindowID) or []
    for win in windows:
        layer = int(win.get("kCGWindowLayer", 0))
        if layer != 0:
            continue
        owner_pid = int(win.get("kCGWindowOwnerPID", -1))
        if pid is not None and owner_pid != pid:
            continue
        bounds = win.get("kCGWindowBounds") or {}
        if float(bounds.get("Width", 0)) < 40 or float(bounds.get("Height", 0)) < 40:
            continue
        wid = win.get("kCGWindowNumber")
        if wid is not None:
            return int(wid)
    return None


def capture_focused_window_ocr_macos(
    *,
    window_id: int | None = None,
    pid: int | None = None,
    recognition_level: str = "accurate",
    timeout_seconds: float = 4.0,
) -> str:
    """Capture ONLY the target window to an ephemeral temp file and run Apple Vision OCR.

    Never writes persistent screenshots; temp PNG is always deleted in `finally`.
    Returns empty string cleanly if Screen Recording permission or macOS tools are unavailable.
    """
    wid = window_id if window_id is not None else find_focused_window_id_macos(pid=pid)
    if wid is None:
        return ""

    fd, tmp_png = tempfile.mkstemp(prefix=".xdive-ctx-ocr-", suffix=".png")
    os.close(fd)
    try:
        cap = subprocess.run(
            ["/usr/sbin/screencapture", "-x", "-o", "-l", str(wid), tmp_png],
            capture_output=True,
            timeout=timeout_seconds,
            check=False,
        )
        if cap.returncode != 0 or not os.path.exists(tmp_png) or os.path.getsize(tmp_png) == 0:
            return ""

        ocr = subprocess.run(
            ["/usr/bin/swift", "-e", _SWIFT_VISION_OCR_SCRIPT, tmp_png, recognition_level],
            capture_output=True,
            text=True,
            timeout=timeout_seconds + 2.0,
            check=False,
        )
        if ocr.returncode != 0:
            return ""
        return ocr.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""
    finally:
        try:
            if os.path.exists(tmp_png):
                os.unlink(tmp_png)
        except OSError:
            pass


def harvest_context_vocab(
    *,
    bundle_id: str,
    app_name: str = "",
    window_title: str = "",
    ax_text: str = "",
    pid: int | None = None,
    window_id: int | None = None,
    force_ocr_on_empty_ax: bool = False,
    ocr_provider: Callable[[], str] | None = None,
    policy: dict[str, Any] | None = None,
    rules: dict[str, Any] | None = None,
) -> ContextHarvestResult:
    """Harvest active technical identifiers from AX text or focused-window OCR fallback.

    1. Refuses privacy-blocked bundles/titles (`read-what-is-on-screen` rules).
    2. Uses AX text directly when non-empty (`>= ax_min_chars_before_ocr_fallback`).
    3. When AX text is empty/sparse (e.g. Ghostty, Alacritty, Kitty, WezTerm), runs
       focused-window Vision OCR fallback (or injected `ocr_provider`).
    4. Scrubs secrets before extracting identifiers.
    """
    cfg = policy or load_context_policy()
    screen_rules = rules if rules is not None else load_screen_rules()

    blocked = is_privacy_blocked(bundle_id, window_title, screen_rules)
    if blocked is not None:
        return ContextHarvestResult(
            source="skipped_privacy",
            bundle_id=bundle_id,
            app_name=app_name,
            window_title="",
            terms=(),
            scrubbed_chars=0,
            reason=blocked,
        )

    min_ax = int(cfg.get("ax_min_chars_before_ocr_fallback", 24))
    ax_clean = (ax_text or "").strip()
    source = "accessibility"
    raw_text = ax_clean

    if len(ax_clean) < min_ax:
        ocr_cfg = cfg.get("ocr_fallback", {})
        should_ocr = bool(ocr_cfg.get("enabled", True)) and (
            force_ocr_on_empty_ax or is_gpu_rendered_terminal(bundle_id, app_name, cfg)
        )
        if should_ocr:
            if ocr_provider is not None:
                ocr_text = ocr_provider() or ""
            else:
                ocr_text = capture_focused_window_ocr_macos(
                    window_id=window_id,
                    pid=pid,
                    recognition_level=str(ocr_cfg.get("recognition_level", "accurate")),
                    timeout_seconds=float(ocr_cfg.get("timeout_seconds", 4.0)),
                )
            if ocr_text.strip():
                source = "vision_ocr_fallback"
                max_chars = int(ocr_cfg.get("max_output_chars", 20000))
                raw_text = f"{window_title}\n{ocr_text}"[:max_chars]
            else:
                raw_text = f"{window_title}\n{ax_clean}".strip()
                source = "empty" if not raw_text else "accessibility"
        else:
            raw_text = f"{window_title}\n{ax_clean}".strip()
            source = "empty" if not raw_text else "accessibility"
    else:
        raw_text = f"{window_title}\n{ax_clean}"

    scrubbed = scrub_secrets(raw_text, screen_rules)
    terms = tuple(extract_technical_identifiers(scrubbed, policy=cfg, rules=screen_rules))
    return ContextHarvestResult(
        source=source,
        bundle_id=bundle_id,
        app_name=app_name,
        window_title=scrub_secrets(window_title, screen_rules),
        terms=terms,
        scrubbed_chars=len(scrubbed),
        reason=None,
    )


def merge_active_hot_vocab(
    personal_terms: Iterable[str],
    context_terms: Iterable[str],
    *,
    limit: int = 256,
) -> list[str]:
    """Merge user's PersonalLexicon terms with freshly harvested context identifiers."""
    merged: list[str] = []
    seen: set[str] = set()
    for stream in (personal_terms, context_terms):
        for term in stream:
            clean = str(term).strip()
            if clean and clean.casefold() not in seen:
                seen.add(clean.casefold())
                merged.append(clean)
                if len(merged) >= limit:
                    return merged
    return merged
