"""Seats: each AI seat keeps a person-style spoken call-name, voice, and optional provider.

A seat is one chat or session an AI resumes, named by the caller's key. A seat keeps its
name, voice, and provider metadata when its session resumes.

Naming has ZERO hardcoded finite name list and ZERO ceiling:
1. Existing seat keys always return their saved seat (preserving custom renames and provider).
2. Optional user-owned DATA favorites (`names`, which may be empty `[]`) are used first if free.
3. Otherwise, if the caller supplies a clean `hint` (e.g. workspace/task/role phrase), a short
   human-pronounceable spoken word is extracted (rejecting hex IDs, UUIDs, digits, and generic
   session boilerplate like "agent session 15bit 15").
4. Otherwise, an unlimited, deterministic, collision-free pronounceable spoken call-name is
   synthesized from an open phonetic syllable grammar (2 syllables across >200,000 crisp names,
   automatically expanding to 3+ syllables if ever needed).

Voice assignment balances across live seats by least-used count (preferring matching sex when
available) and never fails when live seats exceed the number of available voices.
"""

from __future__ import annotations

import ctypes
import hashlib
import json
import os
import re
import subprocess
import sys
from collections import Counter
from pathlib import Path
from typing import Any, Callable, Iterable

_TOOL_ROOT = Path(__file__).resolve().parents[1]
_NAMING_STYLES_PATH = _TOOL_ROOT / "read-data" / "naming-styles.json"
_NAMING_STYLES_CACHE: tuple[float, dict[str, Any]] | None = None
_VOICE_TIERS_PATH = _TOOL_ROOT / "read-data" / "voice-tiers.json"
_VOICE_TIERS_CACHE: tuple[float, dict[str, Any]] | None = None


class PaidVoiceNotPickedError(PermissionError):
    """Raised when a paid voice is requested without explicit user selection (V25)."""


def load_voice_tiers(path: Path | None = None) -> dict[str, Any]:
    """Load open BUDAG DATA from ``read-data/voice-tiers.json`` (mtime-cached)."""
    global _VOICE_TIERS_CACHE
    target = path or _VOICE_TIERS_PATH
    if not target.is_file():
        return {
            "free_prefixes": ["record:voice:kokoro-", "local:", "macos:"],
            "paid_prefixes": ["record:voice:elevenlabs-", "elevenlabs:", "paid:"],
            "paid_providers": ["elevenlabs", "openai", "cartesia"],
            "default_local_fallback": "record:voice:kokoro-af_alloy",
            "refusal_message": "Paid voice '{voice}' is only allowed when explicitly picked by the person; falling back to local voice '{fallback}'.",
        }
    mtime = target.stat().st_mtime
    if path is None and _VOICE_TIERS_CACHE is not None and _VOICE_TIERS_CACHE[0] == mtime:
        return _VOICE_TIERS_CACHE[1]
    data = json.loads(target.read_text(encoding="utf-8"))
    if path is None:
        _VOICE_TIERS_CACHE = (mtime, data)
    return data


def is_paid_voice(
    voice_id: str | None,
    voice_meta: dict[str, Any] | None = None,
    tiers: dict[str, Any] | None = None,
) -> bool:
    """True when ``voice_id`` (or its metadata) belongs to a paid TTS tier per ``voice-tiers.json``."""
    if isinstance(voice_meta, dict):
        if voice_meta.get("paid") is True:
            return True
        if str(voice_meta.get("tier") or "").strip().lower() == "paid":
            return True
        prov = str(voice_meta.get("provider") or "").strip().lower()
        if prov:
            cfg = tiers if tiers is not None else load_voice_tiers()
            if prov in {str(p).strip().lower() for p in cfg.get("paid_providers", ())}:
                return True
    vid = str(voice_id or "").strip().lower()
    if not vid:
        return False
    cfg = tiers if tiers is not None else load_voice_tiers()
    for prefix in cfg.get("paid_prefixes", ()):
        p = str(prefix).strip().lower()
        if p and vid.startswith(p):
            return True
    return False


def voice_tier(
    voice_id: str | None,
    voice_meta: dict[str, Any] | None = None,
    tiers: dict[str, Any] | None = None,
) -> str:
    """Return ``'paid'`` or ``'free'`` for ``voice_id``."""
    return "paid" if is_paid_voice(voice_id, voice_meta=voice_meta, tiers=tiers) else "free"


def enforce_paid_voice_policy(
    voice_id: str | None,
    *,
    picked_by_user: bool = False,
    voice_meta: dict[str, Any] | None = None,
    fallback_voice: str | None = None,
    strict: bool = False,
    tiers: dict[str, Any] | None = None,
) -> tuple[str, bool, str | None]:
    """Enforce V25: a paid voice may speak ONLY when explicitly picked by the person.

    Returns ``(effective_voice_id, allowed, refusal_reason_or_none)``.
    If ``strict=True`` and an unpicked paid voice is requested, raises ``PaidVoiceNotPickedError``.
    """
    cfg = tiers if tiers is not None else load_voice_tiers()
    vid = str(voice_id or "").strip()
    if not vid or not is_paid_voice(vid, voice_meta=voice_meta, tiers=cfg):
        return vid, True, None
    if picked_by_user:
        return vid, True, None
    fb = str(fallback_voice or cfg.get("default_local_fallback") or "record:voice:kokoro-af_alloy")
    tmpl = str(
        cfg.get("refusal_message")
        or "Paid voice '{voice}' is only allowed when explicitly picked by the person; falling back to local voice '{fallback}'."
    )
    reason = tmpl.format(voice=vid, fallback=fb)
    if strict:
        raise PaidVoiceNotPickedError(reason)
    return fb, False, reason

_RUST_SEATS_DIR = Path(__file__).resolve().parent / "rust" / "target" / "release"
_RUST_LIB_EXT = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
_RUST_LIB_PREFIX = "" if sys.platform == "win32" else "lib"
_RUST_SEATS_BIN = _RUST_SEATS_DIR / ("seat-assigner.exe" if sys.platform == "win32" else "seat-assigner")
_RUST_SEATS_LIB: Any = None


def _load_rust_seats():
    global _RUST_SEATS_LIB
    if _RUST_SEATS_LIB is not None:
        return _RUST_SEATS_LIB if _RUST_SEATS_LIB is not False else None
    lib_path = _RUST_SEATS_DIR / f"{_RUST_LIB_PREFIX}seat_assigner.{_RUST_LIB_EXT}"
    if not lib_path.is_file():
        _RUST_SEATS_LIB = False
        return None
    try:
        lib = ctypes.CDLL(str(lib_path))
        for fn in (
            "seat_assigner_assign_json",
            "seat_assigner_reconcile_json",
            "seat_assigner_generate_name_json",
            "seat_assigner_avatar_seed_json",
            "seat_assigner_resolve_key_json",
            "seat_assigner_pick_voice_json",
        ):
            sym = getattr(lib, fn)
            sym.argtypes = [ctypes.c_char_p]
            sym.restype = ctypes.c_void_p
        lib.seat_assigner_free_string.argtypes = [ctypes.c_void_p]
        lib.seat_assigner_free_string.restype = None
        _RUST_SEATS_LIB = lib
        return lib
    except (OSError, AttributeError):
        _RUST_SEATS_LIB = False
        return None


def _rust_seats_call(fn_name: str, payload: dict[str, Any]) -> dict[str, Any] | None:
    lib = _load_rust_seats()
    if lib is not None:
        encoded = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        ptr = getattr(lib, fn_name)(encoded)
        if not ptr:
            return None
        try:
            raw = ctypes.string_at(ptr).decode("utf-8")
        finally:
            lib.seat_assigner_free_string(ptr)
        parsed = json.loads(raw)
        if isinstance(parsed, dict) and "error" not in parsed:
            return parsed
        return None
    if fn_name == "seat_assigner_assign_json" and _RUST_SEATS_BIN.is_file():
        try:
            encoded = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            ran = subprocess.run([str(_RUST_SEATS_BIN), "assign"], input=encoded, capture_output=True, check=True)
            parsed = json.loads(ran.stdout.decode("utf-8"))
            if isinstance(parsed, dict) and "error" not in parsed:
                return parsed
        except Exception:
            return None
    return None

# Open phonetic syllable grammar (pure phonetic building blocks, zero hardcoded name list).
_ONSETS: tuple[str, ...] = (
    "b", "d", "f", "g", "h", "j", "k", "l", "m", "n",
    "p", "r", "s", "t", "v", "w", "z",
    "ch", "sh", "th", "br", "cr", "dr", "fl", "gr", "kr", "pl", "pr", "tr",
)
_VOWELS: tuple[str, ...] = ("a", "e", "i", "o", "u")
_MEDIALS: tuple[str, ...] = (
    "b", "d", "f", "g", "k", "l", "m", "n", "p", "r", "s", "t", "v", "z",
    "dr", "gr", "ld", "lm", "ln", "lt", "nd", "ns", "nt",
    "rd", "rk", "rl", "rm", "rn", "rt", "st", "tr",
)
_CODAS: tuple[str, ...] = ("", "n", "l", "r", "s", "m", "k", "t", "d", "th", "sh")

# Awkward phonetic clusters and profane/unpleasant substrings to skip during generation.
_AWKWARD_SUBSTRINGS: tuple[str, ...] = (
    "uu", "ii", "wu", "yi", "ji", "qa", "qe", "qi", "qo", "qu",
    "fuk", "fuc", "shit", "shat", "pis", "dik", "dic", "kok", "coc",
    "kum", "cum", "ass", "tit", "fag", "nig", "kik", "spic", "chink",
    "slut", "whor", "cunt", "bitch", "damn", "hell", "porn", "rape",
    "nazi", "kill", "dead", "suck", "crap", "turd", "fart", "butt",
    "anus", "penis", "vag", "sex", "sod", "piss", "cock", "dick",
    "bast", "scum", "slut", "dumb", "jerk", "puke", "snot",
)

# Generic technical/session stopwords never extracted from a caller hint as a spoken call-name.
_HINT_STOPWORDS: frozenset[str] = frozenset({
    "agent", "session", "chat", "thread", "task", "worker", "default", "untitled",
    "new", "main", "tmp", "temp", "test", "bit", "hex", "id", "uuid", "seat",
    "claude", "codex", "gemini", "openai", "anthropic", "unknown", "none",
    "null", "bot", "assistant", "ai", "llm", "model", "run", "job", "proc", "pid",
    "client", "server", "user", "local", "workspace", "project", "window", "tab",
    "pane", "terminal", "shell", "cli", "app", "tool", "code", "dev", "src", "repo",
    "branch", "git", "dir", "path", "file", "home", "root", "system", "process",
    "instance", "slot", "voice", "audio", "mic", "speaker", "room", "space", "board",
    "screen", "cursor", "panel", "view", "mode", "state", "data", "json", "config",
    "log", "logs", "debug", "error", "info", "warn", "true", "false",
    "the", "and", "for", "with", "from", "this", "that", "into", "onto", "over",
    "under", "about", "your", "our", "their",
})

_ALPHA_RE = re.compile(r"^[A-Za-z]+$")
_PURE_HEX_ALPHA_RE = re.compile(r"^[a-fA-F]{6,}$")
_VOWEL_RE = re.compile(r"[aeiouyAEIOUY]")
_HEAVY_CONSONANTS_RE = re.compile(r"[^aeiouyAEIOUY]{4,}")
_TRIPLE_CHAR_RE = re.compile(r"(.)\1\1", re.IGNORECASE)
_UUID_RE = re.compile(
    r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
)
_SESSION_UUID_PREFIX_RE = re.compile(
    r"^session:([0-9a-fA-F]{8})-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
)
_CLIENT_SUFFIX_HEX8_RE = re.compile(r"^(?:client:)?[A-Za-z][A-Za-z0-9._-]*-([0-9a-fA-F]{8})$")


def avatar_seed_for(key: str) -> str:
    """Deterministic 16-hex avatar seed derived from a seat's canonical key."""
    res = _rust_seats_call("seat_assigner_avatar_seed_json", {"key": str(key or "")})
    if res is not None and isinstance(res.get("avatar_seed"), str):
        return res["avatar_seed"]
    clean = str(key or "").strip() or "xdive"
    return hashlib.blake2b(f"seat-avatar:{clean}".encode("utf-8"), digest_size=8).hexdigest()


def _extract_session_tag(key: str) -> str | None:
    """Extract the 8-hex session tag shared by `session:<uuid>` and `client:<name>-<uuid8>` keys.

    Only matches full RFC-4122 UUIDs under `session:` (never synthetic non-hyphenated keys like
    `session:deadbeef0000`) and hyphen-delimited 8-hex client suffixes like `client:t3-neon-5bab9ceb`.
    """
    base = str(key or "").strip().split("#", 1)[0]
    if not base:
        return None
    m = _SESSION_UUID_PREFIX_RE.match(base)
    if m:
        return m.group(1).lower()
    m = _CLIENT_SUFFIX_HEX8_RE.match(base)
    if m:
        return m.group(1).lower()
    if base.startswith("chat:"):
        try:
            payload = json.loads(base[5:])
        except Exception:
            return None
        if isinstance(payload, dict):
            for val in payload.values():
                if isinstance(val, str) and _UUID_RE.match(val.strip()):
                    return val.strip()[:8].lower()
    return None


def _extract_fragment_name(key: str) -> str:
    """Extract an explicit spoken name from a `client#name` listener key, or empty string."""
    raw = str(key or "").strip()
    if "#" not in raw:
        return ""
    frag = raw.split("#", 1)[1].strip()
    if not frag or frag.isdigit() or _PURE_HEX_ALPHA_RE.match(frag) or _UUID_RE.match(frag):
        return ""
    return frag.capitalize() if frag.islower() else frag


class _SeatMap(dict):
    """Dict subclass storing canonical seats while resolving `#fragment`, bare client IDs,
    and 8-hex session-tag aliases (`client:t3-neon-5bab9ceb` <-> `session:5bab9ceb-...`)
    transparently so every caller (including Hearing.voice_for and seats.set) hits ONE seat.
    """

    def resolve_key(self, key: object) -> str | None:
        if not isinstance(key, str):
            return None
        if super().__contains__(key):
            return key
        base = key.split("#", 1)[0]
        if base != key and super().__contains__(base):
            return base
        if base.startswith("client:"):
            bare = base[7:]
            if super().__contains__(bare):
                return bare
        elif base and not base.startswith(("session:", "chat:")):
            prefixed = "client:" + base
            if super().__contains__(prefixed):
                return prefixed
        tag = _extract_session_tag(base)
        if tag is not None:
            session_match: str | None = None
            first_match: str | None = None
            for existing_key in self.keys():
                if _extract_session_tag(existing_key) == tag:
                    if first_match is None:
                        first_match = existing_key
                    if existing_key.startswith("session:"):
                        session_match = existing_key
                        break
            if session_match is not None:
                return session_match
            if first_match is not None:
                return first_match
        return None

    def __contains__(self, key: object) -> bool:
        return self.resolve_key(key) is not None

    def __getitem__(self, key: str):
        resolved = self.resolve_key(key)
        if resolved is None:
            raise KeyError(key)
        return super().__getitem__(resolved)

    def get(self, key: str, default=None):
        resolved = self.resolve_key(key)
        if resolved is None:
            return default
        return super().__getitem__(resolved)


def _is_clean_spoken_name(word: str) -> bool:
    """True when `word` is a clean, pronounceable, non-hex, non-awkward spoken call-name."""
    if not word or not _ALPHA_RE.match(word):
        return False
    low = word.lower()
    if len(low) < 3 or len(low) > 14:
        return False
    if _PURE_HEX_ALPHA_RE.match(low):
        return False
    if not _VOWEL_RE.search(low):
        return False
    if _HEAVY_CONSONANTS_RE.search(low):
        return False
    if _TRIPLE_CHAR_RE.search(low):
        return False
    for bad in _AWKWARD_SUBSTRINGS:
        if bad in low:
            return False
    return True


def extract_hint_name(hint: str, taken_folded: set[str] | frozenset[str] = frozenset()) -> str | None:
    """Extract a short, clean, human-pronounceable spoken word from `hint`, or None."""
    raw = str(hint or "").strip()
    if not raw or _UUID_RE.match(raw):
        return None
    for token in re.split(r"[^A-Za-z0-9]+", raw):
        if not token:
            continue
        # Reject tokens containing any digits (hex IDs like 15bef015, 15bit, v2, etc.).
        if not _ALPHA_RE.match(token):
            continue
        low = token.lower()
        if len(low) < 3 or len(low) > 12:
            continue
        if low in _HINT_STOPWORDS:
            continue
        if not _is_clean_spoken_name(low):
            continue
        candidate = low.capitalize()
        if candidate.casefold() not in taken_folded:
            return candidate
    return None


def _synthesize_phonetic_candidate(key: str, probe: int) -> str:
    """Synthesize a crisp, deterministic spoken call-name from open phonetic syllables.

    Uses 2 syllables for the first 256 probes (>200,000 combinations), then smoothly adds
    additional syllables so the generator has no finite ceiling.
    """
    digest = hashlib.blake2b(f"{key}\0{probe}".encode("utf-8"), digest_size=24).digest()
    extra_syllables = 0 if probe < 256 else (1 if probe < 1024 else 2)

    o1 = _ONSETS[digest[0] % len(_ONSETS)]
    v1 = _VOWELS[digest[1] % len(_VOWELS)]
    m1 = _MEDIALS[digest[2] % len(_MEDIALS)]
    v2 = _VOWELS[digest[3] % len(_VOWELS)]

    parts = [o1, v1, m1, v2]
    # Avoid identical first two syllables (e.g. "koko", "dodo", "nono").
    if (o1 + v1) == (m1 + v2):
        v2 = _VOWELS[(digest[3] + 1) % len(_VOWELS)]
        parts[3] = v2

    offset = 4
    for _ in range(extra_syllables):
        m_extra = _MEDIALS[digest[offset] % len(_MEDIALS)]
        v_extra = _VOWELS[digest[offset + 1] % len(_VOWELS)]
        parts.extend([m_extra, v_extra])
        offset += 2

    coda = _CODAS[digest[offset] % len(_CODAS)]
    # Avoid awkward coda duplicating final consonant of a cluster or ending on identical letters.
    if coda and parts[-1].endswith(coda):
        coda = ""
    parts.append(coda)

    return "".join(parts).capitalize()


def load_naming_styles(path: Path | None = None) -> dict[str, Any]:
    """Load open DATA naming styles from `read-data/naming-styles.json` (cached by mtime)."""
    global _NAMING_STYLES_CACHE
    target = Path(path) if path is not None else _NAMING_STYLES_PATH
    try:
        mtime = target.stat().st_mtime
    except OSError:
        return {}
    if path is None and _NAMING_STYLES_CACHE is not None and _NAMING_STYLES_CACHE[0] == mtime:
        return _NAMING_STYLES_CACHE[1]
    try:
        parsed = json.loads(target.read_text(encoding="utf-8"))
        data = parsed if isinstance(parsed, dict) else {}
    except (OSError, ValueError):
        data = {}
    if path is None:
        _NAMING_STYLES_CACHE = (mtime, data)
    return data


def _extract_role_topic_py(
    raw_text: str,
    taken_folded: set[str] | frozenset[str],
    rules: dict[str, Any],
    max_words: int = 2,
    max_chars: int = 22,
) -> str | None:
    raw = str(raw_text or "").strip()
    if not raw or _UUID_RE.match(raw):
        return None
    short_words = {str(w).lower() for w in (rules.get("short_topic_words") or ())}
    acronyms = {str(w).lower() for w in (rules.get("acronyms") or ())}
    stopwords = {str(w).lower() for w in (rules.get("role_stopwords") or ())} or set(_HINT_STOPWORDS)
    tokens: list[str] = []
    for part in re.split(r"[^A-Za-z0-9]+", raw):
        if not part:
            continue
        if not _ALPHA_RE.match(part):
            continue
        subparts = re.findall(r"[A-Z]+(?=[A-Z][a-z]|$)|[A-Z]?[a-z]+|[A-Z]+", part) or [part]
        for tok in subparts:
            low = tok.lower()
            if not low or len(low) > 14 or low in stopwords or _PURE_HEX_ALPHA_RE.match(low):
                continue
            if len(low) < 3 and low not in short_words and low not in acronyms:
                continue
            if any(bad in low for bad in _AWKWARD_SUBSTRINGS):
                continue
            if low not in short_words and low not in acronyms:
                if not _VOWEL_RE.search(low) or _TRIPLE_CHAR_RE.search(low):
                    continue
            formatted = low.upper() if low in acronyms else low.capitalize()
            if tokens and tokens[-1].casefold() == formatted.casefold():
                continue
            tokens.append(formatted)
            if len(tokens) >= 4:
                break
        if len(tokens) >= 4:
            break
    if not tokens:
        return None
    cands: list[str] = []
    if max_words >= 2 and len(tokens) >= 2:
        pair = f"{tokens[0]} {tokens[1]}"
        if len(pair) <= max_chars:
            cands.append(pair)
    for tok in tokens:
        if len(tok) <= max_chars:
            cands.append(tok)
    if max_words >= 2 and len(tokens) >= 3:
        alt = f"{tokens[0]} {tokens[2]}"
        if len(alt) <= max_chars:
            cands.append(alt)
    for cand in cands:
        if cand.casefold() not in taken_folded:
            return cand
    return None


def _pick_human_name_py(
    key: str,
    human_names: list[Any],
    taken_folded: set[str] | frozenset[str],
) -> tuple[str, str | None] | None:
    if not human_names:
        return None
    n = len(human_names)
    clean_key = str(key or "").strip()
    start = (
        int.from_bytes(hashlib.blake2b(f"human-name:{clean_key}".encode("utf-8"), digest_size=4).digest(), "big") % n
        if clean_key
        else 0
    )
    for i in range(n):
        entry = human_names[(start + i) % n]
        if isinstance(entry, dict):
            nm = str(entry.get("name") or "").strip()
            sex = entry.get("sex")
        else:
            nm = str(entry or "").strip()
            sex = None
        if nm and nm.casefold() not in taken_folded:
            return nm, sex
    return None


def generate_call_name(
    key: str,
    taken_folded: set[str] | frozenset[str] = frozenset(),
    *,
    hint: str = "",
    role: str = "",
    working_on: str = "",
    workspace_name: str = "",
    naming_style: str | None = None,
    custom_aliases: dict[str, str] | None = None,
    naming_config: dict[str, Any] | None = None,
) -> str:
    """Generate a unique, readable role-first / human / call-sign name with no finite ceiling."""
    eff_cfg = naming_config if isinstance(naming_config, dict) else load_naming_styles()
    payload: dict[str, Any] = {
        "key": str(key or ""),
        "taken_folded": list(taken_folded),
        "hint": str(hint or ""),
        "role": str(role or ""),
        "working_on": str(working_on or ""),
        "workspace_name": str(workspace_name or ""),
        "naming_style": naming_style,
        "custom_aliases": dict(custom_aliases or {}),
    }
    if eff_cfg:
        payload["naming_config"] = eff_cfg
    res = _rust_seats_call("seat_assigner_generate_name_json", payload)
    if res is not None and isinstance(res.get("name"), str) and res["name"]:
        return res["name"]

    style_name = (naming_style or eff_cfg.get("default_style") or "role_first").strip().lower()
    styles = eff_cfg.get("styles") if isinstance(eff_cfg.get("styles"), dict) else {}
    rule = styles.get(style_name) or styles.get("role_first") or {}
    order = rule.get("order") or ["custom_aliases", "role_topic", "hint_topic", "human_names", "phonetic_fallback"]
    max_words = int(rule.get("max_words") or 2)
    max_chars = int(rule.get("max_chars") or 22)
    topic_rules = eff_cfg.get("role_topic_rules") if isinstance(eff_cfg.get("role_topic_rules"), dict) else {}
    merged_aliases = {**(eff_cfg.get("custom_aliases") or {}), **(custom_aliases or {})}
    base_key = str(key or "").strip().split("#", 1)[0]

    for step in order:
        st = str(step).strip().lower()
        if st in ("custom_aliases", "custom_alias"):
            for needle in (key, base_key, role, workspace_name, working_on, hint):
                n = str(needle or "").strip()
                if not n:
                    continue
                for ak, av in merged_aliases.items():
                    if str(ak).strip().casefold() == n.casefold():
                        alias = str(av or "").strip()
                        if alias and alias.casefold() not in taken_folded:
                            return alias
        elif st == "role_topic":
            for src in (role, working_on, workspace_name):
                topic = _extract_role_topic_py(src, taken_folded, topic_rules, max_words=max_words, max_chars=max_chars)
                if topic:
                    return topic
        elif st == "hint_topic":
            topic = _extract_role_topic_py(hint, taken_folded, topic_rules, max_words=max_words, max_chars=max_chars)
            if topic:
                return topic
        elif st in ("hint_single", "hint"):
            from_hint = extract_hint_name(hint, taken_folded)
            if from_hint is not None:
                return from_hint
        elif st == "human_names":
            picked = _pick_human_name_py(key, list(eff_cfg.get("human_names") or []), taken_folded)
            if picked is not None:
                return picked[0]
        elif st in ("phonetic_fallback", "call_signs"):
            probe = 0
            while True:
                candidate = _synthesize_phonetic_candidate(key, probe)
                if _is_clean_spoken_name(candidate) and candidate.casefold() not in taken_folded:
                    return candidate
                probe += 1

    probe = 0
    while True:
        candidate = _synthesize_phonetic_candidate(key, probe)
        if _is_clean_spoken_name(candidate) and candidate.casefold() not in taken_folded:
            return candidate
        probe += 1


class Seats:
    def __init__(
        self,
        store: Path,
        names: list[dict] | None = None,
        voices: list[dict] | None = None,
        *,
        voice_loader: Callable[[], list[dict]] | None = None,
        naming_style: str | None = None,
        custom_aliases: dict[str, str] | None = None,
        naming_config: dict[str, Any] | None = None,
    ):
        self.store = Path(store)
        self.names: list[dict] = list(names or [])
        self._voices: list[dict] = list(voices or [])
        self._voice_loader: Callable[[], list[dict]] | None = voice_loader
        self.naming_style: str | None = naming_style
        self.custom_aliases: dict[str, str] = dict(custom_aliases or {})
        self._naming_config: dict[str, Any] | None = dict(naming_config) if isinstance(naming_config, dict) else None
        raw_loaded: dict[str, dict] = {}
        if self.store.exists():
            try:
                parsed = json.loads(self.store.read_text(encoding="utf-8"))
                if isinstance(parsed, dict):
                    raw_loaded = {
                        str(k): dict(v)
                        for k, v in parsed.items()
                        if isinstance(k, str) and isinstance(v, dict)
                    }
            except Exception:
                raw_loaded = {}
        self.seats: _SeatMap = _SeatMap()
        reconciled = self._load_and_reconcile(raw_loaded)
        if reconciled and self.store.exists():
            try:
                self.save()
            except OSError:
                pass

    def _load_and_reconcile(self, raw: dict[str, dict]) -> bool:
        """Populate `self.seats`, backfilling deterministic `avatar_seed` and unifying any legacy
        split entries (e.g. `session:5bab9ceb-...` + `client:t3-neon-5bab9ceb`) onto ONE seat."""
        res = _rust_seats_call("seat_assigner_reconcile_json", {"seats": raw})
        if res is not None and isinstance(res.get("seats"), dict):
            for k, entry in res["seats"].items():
                if isinstance(k, str) and isinstance(entry, dict):
                    dict.__setitem__(self.seats, k, entry)
            return bool(res.get("changed", False))
        changed = False
        by_tag: dict[str, list[str]] = {}
        for k in raw:
            tag = _extract_session_tag(k)
            if tag is not None:
                by_tag.setdefault(tag, []).append(k)

        skip_keys: set[str] = set()
        for tag, keys in by_tag.items():
            if len(keys) <= 1:
                continue
            # Prefer canonical `session:<uuid>` entry; preserve any explicit/custom name or voice.
            canonical = next((k for k in keys if k.startswith("session:")), keys[0])
            merged = dict(raw[canonical])
            for other in keys:
                if other == canonical:
                    continue
                other_row = raw[other]
                if other_row.get("name_source") in ("explicit", "renamed") and merged.get("name_source") not in (
                    "explicit",
                    "renamed",
                ):
                    merged["name"] = other_row.get("name", merged.get("name", ""))
                    merged["name_source"] = other_row["name_source"]
                if not merged.get("voice") and other_row.get("voice"):
                    merged["voice"] = other_row["voice"]
                if not merged.get("provider") and other_row.get("provider"):
                    merged["provider"] = other_row["provider"]
                if not merged.get("avatar_seed") and other_row.get("avatar_seed"):
                    merged["avatar_seed"] = other_row["avatar_seed"]
                skip_keys.add(other)
            raw[canonical] = merged
            changed = True

        for k, row in raw.items():
            if k in skip_keys:
                continue
            entry = dict(row)
            if not str(entry.get("avatar_seed") or "").strip():
                entry["avatar_seed"] = avatar_seed_for(k)
                changed = True
            dict.__setitem__(self.seats, k, entry)
        return changed

    @property
    def voices(self) -> list[dict]:
        if not self._voices and self._voice_loader is not None:
            try:
                loaded = list(self._voice_loader() or [])
            except Exception:
                loaded = []
            if loaded:
                self._voices = loaded
        return self._voices

    @voices.setter
    def voices(self, value: list[dict] | None) -> None:
        self._voices = list(value or [])

    def canonical_key(self, key: str) -> str:
        """Return the canonical storage key for `key` (existing alias if present, else normalized base)."""
        resolved = self.seats.resolve_key(key)
        if resolved is not None:
            return resolved
        return str(key or "").strip().split("#", 1)[0]

    def resolve(self, key: str) -> dict | None:
        """Read-only seat lookup resolving aliases without creating a new seat."""
        return self.seats.get(key)

    def save(self) -> None:
        self.store.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.store.with_suffix(".tmp")
        tmp.write_text(json.dumps(dict(self.seats), indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        os.replace(tmp, self.store)

    def _free_voices(self) -> list[dict]:
        """Return only free/local voices eligible for automatic assignment (V25)."""
        return [v for v in self.voices if not is_paid_voice(str(v.get("id", "")), v)]

    def _pick_voice(self, live: Iterable[str], preferred_sex: str | None = None, *, key: str = "") -> str:
        """Pick a FREE local voice balanced by least-used count across live seats (preferring matching sex),
        with a deterministic per-key tie-breaker so the same client never drifts across restarts.

        V25: Auto-assignment NEVER selects a paid voice; a paid voice is used only when explicitly picked.
        Never raises even when live seats vastly outnumber available voices.
        """
        voices = self._free_voices()
        if not voices:
            return ""
        res = _rust_seats_call(
            "seat_assigner_pick_voice_json",
            {
                "seats": dict(self.seats),
                "voices": [{"id": str(v["id"]), "sex": v.get("sex")} for v in voices],
                "live": [str(k) for k in live],
                "preferred_sex": preferred_sex,
                "key": str(key or ""),
            },
        )
        if res is not None and isinstance(res.get("voice"), str) and not is_paid_voice(res["voice"]):
            return res["voice"]
        live_keys = {
            resolved
            for k in live
            if (resolved := self.seats.resolve_key(k)) is not None
        }
        live_counts = Counter(
            dict.__getitem__(self.seats, k)["voice"]
            for k in live_keys
            if dict.__getitem__(self.seats, k).get("voice")
        )
        total_counts = Counter(
            seat["voice"] for seat in self.seats.values() if seat.get("voice")
        )
        start_offset = (
            int.from_bytes(hashlib.blake2b(key.encode("utf-8"), digest_size=4).digest(), "big") % len(voices)
            if key
            else 0
        )
        best_idx = 0
        best_rank: tuple[int, int, int, int] | None = None
        for idx, voice in enumerate(voices):
            vid = str(voice["id"])
            sex_mismatch = 0 if (preferred_sex and voice.get("sex") == preferred_sex) else 1
            rank = (live_counts[vid], sex_mismatch, total_counts[vid], (idx - start_offset) % len(voices))
            if best_rank is None or rank < best_rank:
                best_rank = rank
                best_idx = idx
        return str(voices[best_idx]["id"])

    def assign(
        self,
        key: str,
        live: Iterable[str] = (),
        *,
        provider: str = "",
        hint: str = "",
        role: str = "",
        working_on: str = "",
        workspace_name: str = "",
        naming_style: str | None = None,
        custom_aliases: dict[str, str] | None = None,
        name: str = "",
        explicit_name: str = "",
        avatar_seed: str = "",
    ) -> dict:
        eff_style = naming_style if naming_style is not None else self.naming_style
        eff_aliases = {**self.custom_aliases, **(custom_aliases or {})}
        eff_cfg = self._naming_config if self._naming_config is not None else load_naming_styles()
        assign_payload: dict[str, Any] = {
            "key": str(key or ""),
            "seats": dict(self.seats),
            "names": [
                {"name": str(n.get("name", "")), "sex": n.get("sex")}
                for n in self.names
                if isinstance(n, dict)
            ],
            "voices": [{"id": str(v["id"]), "sex": v.get("sex")} for v in self._free_voices()],
            "live": [str(k) for k in live],
            "provider": str(provider or ""),
            "hint": str(hint or ""),
            "role": str(role or ""),
            "working_on": str(working_on or ""),
            "workspace_name": str(workspace_name or ""),
            "naming_style": eff_style,
            "custom_aliases": eff_aliases,
            "name": str(name or ""),
            "explicit_name": str(explicit_name or ""),
            "avatar_seed": str(avatar_seed or ""),
            "store_path": str(self.store),
        }
        if eff_cfg:
            assign_payload["naming_config"] = eff_cfg
        rust_res = _rust_seats_call("seat_assigner_assign_json", assign_payload)
        if rust_res is not None and isinstance(rust_res.get("seat"), dict):
            canon = str(rust_res["canonical_key"])
            seat = dict(rust_res["seat"])
            dict.__setitem__(self.seats, canon, seat)
            return dict.__getitem__(self.seats, canon)

        clean_provider = str(provider or "").strip()
        clean_explicit = str(explicit_name or name or "").strip()
        if not clean_explicit:
            clean_explicit = _extract_fragment_name(key)

        resolved_key = self.seats.resolve_key(key)
        if resolved_key is not None:
            existing = dict.__getitem__(self.seats, resolved_key)
            dirty = False
            if clean_provider and not existing.get("provider"):
                existing["provider"] = clean_provider
                dirty = True
            if not str(existing.get("avatar_seed") or "").strip():
                existing["avatar_seed"] = str(avatar_seed or "").strip() or avatar_seed_for(resolved_key)
                dirty = True
            if not str(existing.get("voice") or "").strip():
                picked = self._pick_voice(live, key=resolved_key)
                if picked:
                    existing["voice"] = picked
                    dirty = True
            # Never overwrite an explicit or user-renamed name; if an auto-assigned seat receives an
            # explicit name (e.g. "Neon"), honor that explicit name without changing voice/avatar_seed.
            if (
                clean_explicit
                and existing.get("name_source") not in ("explicit", "renamed")
                and str(existing.get("name") or "").strip() != clean_explicit
            ):
                existing["name"] = clean_explicit
                existing["name_source"] = "explicit"
                dirty = True
            if dirty:
                self.save()
            return existing

        store_key = str(key or "").strip().split("#", 1)[0]
        taken_folded = {
            str(seat["name"]).casefold()
            for seat in self.seats.values()
            if seat.get("name")
        }

        chosen_name: str | None = None
        preferred_sex: str | None = None
        name_source: str | None = None

        # 0. Explicit caller-supplied name (e.g. "Neon") ALWAYS wins over favorites/generated names.
        if clean_explicit:
            chosen_name = clean_explicit
            name_source = "explicit"

        # 1. Custom aliases or role_first topic or favorites -> styled fallback.
        if chosen_name is None and eff_aliases:
            for needle in (key, store_key, role, workspace_name, working_on, hint):
                n = str(needle or "").strip()
                if not n:
                    continue
                for ak, av in eff_aliases.items():
                    if str(ak).strip().casefold() == n.casefold():
                        alias = str(av or "").strip()
                        if alias and alias.casefold() not in taken_folded:
                            chosen_name = alias
                            name_source = "custom_alias"
                            break
                if chosen_name is not None:
                    break

        if chosen_name is None and (eff_style or "role_first").strip().lower() == "role_first":
            topic_rules = eff_cfg.get("role_topic_rules") if isinstance(eff_cfg.get("role_topic_rules"), dict) else {}
            for src in (role, working_on, workspace_name):
                topic = _extract_role_topic_py(src, taken_folded, topic_rules)
                if topic:
                    chosen_name = topic
                    name_source = "role"
                    break

        if chosen_name is None:
            for entry in self.names:
                raw_name = str(entry.get("name", "")).strip()
                if raw_name and raw_name.casefold() not in taken_folded:
                    chosen_name = raw_name
                    preferred_sex = entry.get("sex")
                    name_source = "favorite"
                    break

        # 2. Unlimited dynamic call-name (role/topic -> human names -> open phonetic fallback).
        if chosen_name is None:
            chosen_name = generate_call_name(
                store_key,
                taken_folded,
                hint=hint,
                role=role,
                working_on=working_on,
                workspace_name=workspace_name,
                naming_style=eff_style,
                custom_aliases=eff_aliases,
                naming_config=eff_cfg,
            )
            name_source = "generated"

        voice = self._pick_voice(live, preferred_sex=preferred_sex, key=store_key)
        seed = str(avatar_seed or "").strip() or avatar_seed_for(store_key)
        seat: dict = {"name": chosen_name, "voice": voice, "avatar_seed": seed}
        if name_source in ("explicit", "custom_alias"):
            seat["name_source"] = name_source
        if clean_provider:
            seat["provider"] = clean_provider
        dict.__setitem__(self.seats, store_key, seat)
        self.save()
        return dict.__getitem__(self.seats, store_key)

    def rename(self, key: str, new_name: str) -> dict:
        """Persist a user custom rename for an existing seat."""
        resolved = self.seats.resolve_key(key)
        if resolved is None:
            raise KeyError(f"unknown seat key: {key!r}")
        clean = str(new_name or "").strip()
        if not clean:
            raise ValueError("seat name must not be empty")
        entry = dict.__getitem__(self.seats, resolved)
        entry["name"] = clean
        entry["name_source"] = "renamed"
        self.save()
        return entry

    def pick_voice(
        self,
        key: str,
        voice_id: str,
        *,
        picked_by_user: bool = True,
        voice_meta: dict[str, Any] | None = None,
    ) -> dict:
        """Per-AI voice picker (V25). Persists the seat's voice and enforces paid-voice-only-when-picked."""
        resolved = self.seats.resolve_key(key)
        if resolved is None:
            raise KeyError(f"unknown seat key: {key!r}")
        clean = str(voice_id or "").strip()
        if not clean:
            raise ValueError("voice_id must not be empty")
        enforce_paid_voice_policy(
            clean,
            picked_by_user=bool(picked_by_user),
            voice_meta=voice_meta,
            strict=True,
        )
        entry = dict.__getitem__(self.seats, resolved)
        entry["voice"] = clean
        entry["voice_picked_by_user"] = bool(picked_by_user)
        entry["voice_tier"] = voice_tier(clean, voice_meta=voice_meta)
        self.save()
        return entry

    def remove(self, key: str) -> dict | None:
        """Remove a seat by key and save atomically, returning the removed seat or None."""
        resolved = self.seats.resolve_key(key)
        if resolved is None:
            return None
        removed = dict.pop(self.seats, resolved, None)
        if removed is not None:
            self.save()
        return removed
