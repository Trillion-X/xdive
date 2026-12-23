"""Clean-room generic Personal Lexicon & Post-Dictation Edit-Diff Learner.

Zero GPL dependencies, zero hardcoded user names or domain jargon.
Works generically across any user's vocabulary (engineering, medicine, law,
finance, sports, research, names, brands, symbols).

Capabilities:
1. Word-level alignment diff between `(dictated_text, edited_text)` with
   rewrite-ratio and phonetic/orthographic plausibility guards so unrelated
   rewrites never pollute the user's lexicon.
2. Confidence & occurrence tracking persisted atomically at
   `~/.xdive/personal-lexicon.json` (matching `read-data/personal-lexicon-schema.json`).
3. Safe case-preserving, word-boundary lexical post-correction and ranked
   hot-vocab export for active STT biasing.
4. Fail-closed consent-gated anonymized `(audio_ref, verified_text)` manifest
   export for optional user-owned personal LoRA training.
"""

from __future__ import annotations

import difflib
import hashlib
import json
import os
import re
import tempfile
import unicodedata
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable

SCHEMA_VERSION = 1
FORMAT_ID = "trillion.personal-lexicon.v1"
DEFAULT_LEXICON_PATH = Path.home() / ".xdive" / "personal-lexicon.json"

_DIGIT_WORDS: dict[str, str] = {
    "zero": "0",
    "one": "1",
    "two": "2",
    "three": "3",
    "four": "4",
    "five": "5",
    "six": "6",
    "seven": "7",
    "eight": "8",
    "nine": "9",
}

_PUNCT_EDGE = ".,!?;:\"'()[]{}<>`~"
_TOKEN_RE = re.compile(r"\S+")

_PII_SCRUB_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"), "[email]"),
    (re.compile(r"\b(?:\+?\d{1,3}[-.\s]?)?(?:\(?\d{3}\)?[-.\s]?)\d{3}[-.\s]?\d{4}\b"), "[phone]"),
    (re.compile(r"\b(?:sk-(?:ant-|proj-)?|gh[pousr]_|github_pat_|AKIA|AIza)[A-Za-z0-9_-]{12,}\b"), "[secret]"),
    (re.compile(r"(?:/Users/|/home/|C:\\Users\\)[^/\s\\]+"), "[home]"),
)


class ConsentRequiredError(PermissionError):
    """Raised fail-closed when exporting or recording personal LoRA data without explicit consent."""


@dataclass(frozen=True)
class EditSubstitution:
    heard: str
    canonical: str
    similarity: float
    orthographic_similarity: float
    phonetic_similarity: float


@dataclass(frozen=True)
class CorrectionResult:
    original: str
    corrected: str
    applied: tuple[dict[str, str], ...]


def _utc_now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def _ascii_fold(text: str) -> str:
    decomposed = unicodedata.normalize("NFKD", text)
    return "".join(ch for ch in decomposed if not unicodedata.combining(ch))


def _strip_edge_punct(token: str) -> str:
    return token.strip(_PUNCT_EDGE)


def _tokenize_surface(text: str) -> list[str]:
    out: list[str] = []
    for match in _TOKEN_RE.finditer(text):
        core = _strip_edge_punct(match.group(0))
        if core:
            out.append(core)
    return out


def _normalize_for_alignment(token: str) -> str:
    folded = _ascii_fold(token).lower()
    return re.sub(r"[^a-z0-9]+", "", folded)


def _compact_norm(phrase: str) -> str:
    words = _ascii_fold(phrase).lower().split()
    mapped = [_DIGIT_WORDS.get(w, w) for w in words]
    joined = "".join(mapped)
    return re.sub(r"[^a-z0-9]+", "", joined)


def _phonetic_skeleton(phrase: str) -> str:
    s = _compact_norm(phrase)
    if not s:
        return ""
    # Clean-room phonetic normalization rules (zero third-party/GPL code)
    replacements = (
        ("ph", "f"),
        ("ck", "k"),
        ("qu", "kw"),
        ("kn", "n"),
        ("wr", "r"),
        ("wh", "w"),
        ("gh", "g"),
        ("sh", "s"),
        ("ch", "x"),
        ("th", "t"),
        ("ce", "se"),
        ("ci", "si"),
        ("cy", "sy"),
        ("c", "k"),
        ("q", "k"),
        ("z", "s"),
        ("v", "f"),
    )
    for src, dst in replacements:
        s = s.replace(src, dst)
    # Collapse consecutive identical characters
    dedup = [s[0]]
    for ch in s[1:]:
        if ch != dedup[-1]:
            dedup.append(ch)
    s = "".join(dedup)
    # Keep first char + all non-vowel characters
    vowels = set("aeiouy")
    return s[0] + "".join(ch for ch in s[1:] if ch not in vowels)


def _char_edit_distance(a: str, b: str) -> int:
    if a == b:
        return 0
    n, m = len(a), len(b)
    if n == 0:
        return m
    if m == 0:
        return n
    prev = list(range(m + 1))
    for i in range(1, n + 1):
        ca = a[i - 1]
        cur = [i] + [0] * m
        for j in range(1, m + 1):
            cost = 0 if ca == b[j - 1] else 1
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
        prev = cur
    return prev[m]


def _norm_sim(a: str, b: str) -> float:
    if not a and not b:
        return 1.0
    denom = max(len(a), len(b), 1)
    return max(0.0, 1.0 - (_char_edit_distance(a, b) / denom))


def compute_substitution_similarity(heard: str, canonical: str) -> tuple[float, float, float]:
    """Return `(combined_similarity, orthographic_similarity, phonetic_similarity)` in `[0.0, 1.0]`."""
    c_heard = _compact_norm(heard)
    c_canon = _compact_norm(canonical)
    if not c_heard or not c_canon:
        return (0.0, 0.0, 0.0)

    ortho = _norm_sim(c_heard, c_canon)
    p_heard = _phonetic_skeleton(heard)
    p_canon = _phonetic_skeleton(canonical)
    phon = _norm_sim(p_heard, p_canon)

    if c_heard == c_canon:
        return (1.0, 1.0, 1.0)

    # Guard against unrelated words sharing only a suffix (e.g. "tuesday" vs "wednesday"):
    # if initial phonetic consonants differ AND neither orthographic nor phonetic similarity is strong,
    # penalize combined score cleanly.
    same_onset = bool(p_heard and p_canon and p_heard[0] == p_canon[0])
    if same_onset:
        combined = max(ortho, 0.80 * phon + 0.20 * ortho)
    else:
        # Allow strong orthographic match (e.g. typo/transposition) or strong phonetic match,
        # otherwise dampen unrelated word swaps.
        if ortho >= 0.75 or phon >= 0.75:
            combined = max(ortho, 0.70 * phon + 0.30 * ortho)
        else:
            combined = min(ortho, phon) * 0.85

    return (round(min(1.0, max(0.0, combined)), 4), round(ortho, 4), round(phon, 4))


def infer_case_policy(heard: str, canonical: str) -> str:
    """Decide whether a canonical form carries intentional casing/diacritics/symbols."""
    has_internal_upper = any(ch.isupper() for ch in canonical[1:])
    has_non_ascii = any(ord(ch) > 127 for ch in canonical)
    has_symbol_or_digit = any(ch.isdigit() or ch in "_-/:." for ch in canonical)
    explicit_lowercase_brand = canonical.islower() and any(ch.isupper() or ch == "-" for ch in heard)
    if has_internal_upper or has_non_ascii or has_symbol_or_digit or explicit_lowercase_brand or canonical[0].isupper():
        return "preserve_canonical"
    return "match_surface"


def _apply_surface_case(surface: str, canonical: str, case_policy: str) -> str:
    if case_policy == "preserve_canonical":
        return canonical
    if surface.isupper() and len(surface) > 1:
        return canonical.upper()
    if surface[:1].isupper() and surface[1:].islower():
        return canonical[:1].upper() + canonical[1:]
    return canonical


def extract_edit_substitutions(
    dictated_text: str,
    edited_text: str,
    *,
    min_similarity: float = 0.45,
    max_rewrite_ratio: float = 0.55,
    max_phrase_tokens: int = 3,
) -> list[EditSubstitution]:
    """Extract plausible ASR correction pairs from a user's post-dictation edit.

    Uses word-level SequenceMatcher alignment over normalized tokens and rejects:
    - Unrelated whole-sentence rewrites (`changed_ratio > max_rewrite_ratio` when dictated has >= 4 words).
    - Large multi-word rephrasing spans (`> max_phrase_tokens`).
    - Semantically unrelated single-word swaps with low phonetic/orthographic plausibility.
    """
    src_tokens = _tokenize_surface(dictated_text)
    dst_tokens = _tokenize_surface(edited_text)
    if not src_tokens or not dst_tokens or src_tokens == dst_tokens:
        return []

    src_norm = [_normalize_for_alignment(t) for t in src_tokens]
    dst_norm = [_normalize_for_alignment(t) for t in dst_tokens]

    matcher = difflib.SequenceMatcher(a=src_norm, b=dst_norm, autojunk=False)
    opcodes = matcher.get_opcodes()

    # Rewrite-ratio guard for full sentences (>= 4 tokens):
    # - Always reject if zero anchor words survived in a >=4 word sentence, or >75% of tokens changed.
    # - Between max_rewrite_ratio (0.55) and 0.75, allow only if >=2 anchor words survived and no
    #   large insert/delete/replace span (> max_phrase_tokens) indicates a structural rewrite.
    if len(src_tokens) >= 4:
        matched_src = sum(i2 - i1 for tag, i1, i2, _, _ in opcodes if tag == "equal")
        changed_ratio = 1.0 - (matched_src / max(1, len(src_tokens)))
        if matched_src == 0 or changed_ratio > 0.75:
            return []
        if changed_ratio > max_rewrite_ratio:
            if matched_src < 2:
                return []
            for tag, i1, i2, j1, j2 in opcodes:
                if tag in ("insert", "delete") and max(i2 - i1, j2 - j1) > 1:
                    return []
                if tag == "replace" and (i2 - i1 > max_phrase_tokens or j2 - j1 > max_phrase_tokens):
                    return []

    substitutions: list[EditSubstitution] = []
    seen_pairs: set[tuple[str, str]] = set()

    for tag, i1, i2, j1, j2 in opcodes:
        if tag == "equal":
            # Also capture exact-norm casing/hyphen/diacritic fixes (e.g. "foo-bar" -> "foobar", "cafe" -> "café")
            for s_tok, d_tok in zip(src_tokens[i1:i2], dst_tokens[j1:j2]):
                if s_tok != d_tok:
                    sim, ortho, phon = compute_substitution_similarity(s_tok, d_tok)
                    # Ignore trivial sentence-initial capitalization edits on plain lowercase words
                    if (
                        s_tok.lower() == d_tok.lower()
                        and not any(ch.isupper() for ch in d_tok[1:])
                        and s_tok.islower()
                        and d_tok.istitle()
                    ):
                        continue
                    key = (s_tok.casefold(), d_tok)
                    if key not in seen_pairs:
                        seen_pairs.add(key)
                        substitutions.append(
                            EditSubstitution(
                                heard=s_tok,
                                canonical=d_tok,
                                similarity=sim,
                                orthographic_similarity=ortho,
                                phonetic_similarity=phon,
                            )
                        )
            continue

        if tag != "replace":
            continue

        src_span = src_tokens[i1:i2]
        dst_span = dst_tokens[j1:j2]
        if len(src_span) > max_phrase_tokens or len(dst_span) > max_phrase_tokens:
            continue

        heard_phrase = " ".join(src_span)
        canon_phrase = " ".join(dst_span)
        sim, ortho, phon = compute_substitution_similarity(heard_phrase, canon_phrase)
        if sim >= min_similarity:
            key = (heard_phrase.casefold(), canon_phrase)
            if key not in seen_pairs:
                seen_pairs.add(key)
                substitutions.append(
                    EditSubstitution(
                        heard=heard_phrase,
                        canonical=canon_phrase,
                        similarity=sim,
                        orthographic_similarity=ortho,
                        phonetic_similarity=phon,
                    )
                )
        elif len(src_span) == len(dst_span) and len(src_span) > 1:
            # Check pairwise token replacements inside an adjacent multi-word span
            for s_tok, d_tok in zip(src_span, dst_span):
                if s_tok == d_tok:
                    continue
                t_sim, t_ortho, t_phon = compute_substitution_similarity(s_tok, d_tok)
                if t_sim >= min_similarity:
                    key = (s_tok.casefold(), d_tok)
                    if key not in seen_pairs:
                        seen_pairs.add(key)
                        substitutions.append(
                            EditSubstitution(
                                heard=s_tok,
                                canonical=d_tok,
                                similarity=t_sim,
                                orthographic_similarity=t_ortho,
                                phonetic_similarity=t_phon,
                            )
                        )

    return substitutions


def _entry_id(heard: str, canonical: str) -> str:
    digest = hashlib.sha256(f"{heard.casefold()}\x1f{canonical}".encode("utf-8")).hexdigest()
    return f"lex-{digest[:16]}"


def _compute_confidence(occurrences: int, rejections: int, similarity: float, source: str) -> float:
    if source == "manual":
        return 1.0
    occ_factor = min(1.0, 0.55 + 0.18 * (occurrences - 1))
    base = 0.55 * similarity + 0.45 * occ_factor
    penalty = 0.22 * rejections
    return round(max(0.0, min(1.0, base - penalty)), 4)


def anonymize_text(text: str) -> str:
    out = text
    for pattern, repl in _PII_SCRUB_PATTERNS:
        out = pattern.sub(repl, out)
    return out


class PersonalLexicon:
    """User-owned auto-learning personal vocabulary store (`~/.xdive/personal-lexicon.json`)."""

    def __init__(self, path: str | os.PathLike[str] | None = None) -> None:
        self.path = Path(path).expanduser() if path is not None else DEFAULT_LEXICON_PATH
        self.settings: dict[str, Any] = {
            "auto_learn_enabled": True,
            "min_occurrences_to_activate": 2,
            "immediate_activate_similarity": 0.84,
            "min_edit_similarity": 0.45,
            "max_rewrite_ratio": 0.55,
            "max_phrase_tokens": 3,
            "lora_export_consent_granted": False,
            "consent_version": "v1-local-anonymized",
        }
        self._entries: dict[str, dict[str, Any]] = {}
        self._verified_samples: list[dict[str, Any]] = []
        self.updated_at: str = _utc_now_iso()
        if self.path.exists():
            self.load()

    @property
    def entries(self) -> list[dict[str, Any]]:
        return list(self._entries.values())

    @property
    def active_entries(self) -> list[dict[str, Any]]:
        return [e for e in self._entries.values() if e.get("active")]

    @property
    def verified_samples(self) -> list[dict[str, Any]]:
        return list(self._verified_samples)

    def to_dict(self) -> dict[str, Any]:
        return {
            "schema_version": SCHEMA_VERSION,
            "format_id": FORMAT_ID,
            "updated_at": self.updated_at,
            "settings": dict(self.settings),
            "entries": sorted(self._entries.values(), key=lambda e: (-e["confidence"], -e["occurrences"], e["id"])),
            "verified_samples": list(self._verified_samples),
        }

    def load(self) -> None:
        raw = json.loads(self.path.read_text(encoding="utf-8"))
        if raw.get("format_id") != FORMAT_ID:
            raise ValueError(f"Unsupported personal lexicon format: {raw.get('format_id')!r}")
        self.settings.update(raw.get("settings", {}))
        self.updated_at = str(raw.get("updated_at") or _utc_now_iso())
        self._entries = {str(e["id"]): dict(e) for e in raw.get("entries", [])}
        self._verified_samples = [dict(s) for s in raw.get("verified_samples", [])]

    def save(self) -> None:
        self.updated_at = _utc_now_iso()
        self.path.parent.mkdir(parents=True, exist_ok=True)
        payload = self.to_dict()
        fd, tmp = tempfile.mkstemp(dir=str(self.path.parent), prefix=".personal-lexicon.", suffix=".tmp")
        try:
            os.chmod(tmp, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(payload, fh, indent=2, ensure_ascii=False)
                fh.write("\n")
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, self.path)
        except Exception:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise

    def upsert_entry(
        self,
        heard: str,
        canonical: str,
        *,
        similarity: float | None = None,
        source: str = "edit_diff",
        domain_tag: str | None = None,
        persist: bool = True,
    ) -> dict[str, Any]:
        heard_clean = heard.strip()
        canon_clean = canonical.strip()
        if not heard_clean or not canon_clean:
            raise ValueError("heard and canonical must be non-empty")

        sim = similarity
        if sim is None:
            sim = 1.0 if source == "manual" else compute_substitution_similarity(heard_clean, canon_clean)[0]

        eid = _entry_id(heard_clean, canon_clean)
        now = _utc_now_iso()
        existing = self._entries.get(eid)
        if existing is not None:
            occurrences = int(existing["occurrences"]) + 1
            rejections = int(existing["rejections"])
            merged_sim = max(float(existing["similarity"]), float(sim))
            first_seen = str(existing["first_seen_at"])
            effective_source = "manual" if (existing["source"] == "manual" or source == "manual") else source
            tag = domain_tag if domain_tag is not None else existing.get("domain_tag")
        else:
            occurrences = 1
            rejections = 0
            merged_sim = float(sim)
            first_seen = now
            effective_source = source
            tag = domain_tag

        confidence = _compute_confidence(occurrences, rejections, merged_sim, effective_source)
        min_occ = int(self.settings["min_occurrences_to_activate"])
        imm_sim = float(self.settings["immediate_activate_similarity"])
        active = bool(
            effective_source == "manual" or occurrences >= min_occ or (merged_sim >= imm_sim and rejections == 0)
        )

        entry = {
            "id": eid,
            "heard": heard_clean,
            "canonical": canon_clean,
            "occurrences": occurrences,
            "rejections": rejections,
            "similarity": round(merged_sim, 4),
            "confidence": confidence,
            "case_policy": infer_case_policy(heard_clean, canon_clean),
            "source": effective_source,
            "domain_tag": tag,
            "active": active,
            "first_seen_at": first_seen,
            "last_seen_at": now,
        }
        self._entries[eid] = entry
        if persist:
            self.save()
        return entry

    def record_rejection(self, heard: str, canonical: str, *, persist: bool = True) -> dict[str, Any] | None:
        eid = _entry_id(heard.strip(), canonical.strip())
        entry = self._entries.get(eid)
        if entry is None:
            return None
        entry["rejections"] = int(entry["rejections"]) + 1
        entry["confidence"] = _compute_confidence(
            int(entry["occurrences"]),
            int(entry["rejections"]),
            float(entry["similarity"]),
            str(entry["source"]),
        )
        if entry["rejections"] >= entry["occurrences"] or entry["confidence"] < 0.55:
            entry["active"] = False
        entry["last_seen_at"] = _utc_now_iso()
        if persist:
            self.save()
        return entry

    def learn_from_edit(
        self,
        dictated_text: str,
        edited_text: str,
        *,
        domain_tag: str | None = None,
        persist: bool = True,
    ) -> list[dict[str, Any]]:
        """Learn substitution entries from a `(dictated_text, edited_text)` user fix."""
        if not self.settings.get("auto_learn_enabled", True):
            return []

        subs = extract_edit_substitutions(
            dictated_text,
            edited_text,
            min_similarity=float(self.settings["min_edit_similarity"]),
            max_rewrite_ratio=float(self.settings["max_rewrite_ratio"]),
            max_phrase_tokens=int(self.settings["max_phrase_tokens"]),
        )
        updated: list[dict[str, Any]] = []
        for sub in subs:
            updated.append(
                self.upsert_entry(
                    sub.heard,
                    sub.canonical,
                    similarity=sub.similarity,
                    source="edit_diff",
                    domain_tag=domain_tag,
                    persist=False,
                )
            )
        if updated and persist:
            self.save()
        return updated

    def apply_lexicon(
        self,
        text: str,
        *,
        min_confidence: float = 0.60,
        context_terms: Iterable[str] | None = None,
    ) -> CorrectionResult:
        """Apply active lexical corrections safely on word boundaries with case preservation.

        `context_terms` (e.g. harvested from active editor/terminal) may temporarily promote
        a known canonical term whose confidence is slightly below `min_confidence` (down to 0.50).
        """
        if not text:
            return CorrectionResult(original=text, corrected=text, applied=())

        context_fold = {t.casefold() for t in (context_terms or ()) if t}
        rules = [
            e
            for e in self._entries.values()
            if (e.get("active") and float(e["confidence"]) >= min_confidence)
            or (
                e["canonical"].casefold() in context_fold
                and float(e["confidence"]) >= max(0.50, min_confidence - 0.15)
                and int(e["rejections"]) == 0
            )
        ]
        if not rules:
            return CorrectionResult(original=text, corrected=text, applied=())

        # Longest phrase first so multi-word rules win over single-word sub-rules
        rules.sort(key=lambda e: (-len(e["heard"].split()), -len(e["heard"]), -float(e["confidence"])))

        out = text
        applied: list[dict[str, str]] = []
        for rule in rules:
            heard = str(rule["heard"])
            canonical = str(rule["canonical"])
            policy = str(rule["case_policy"])
            # Match whole words / hyphenated tokens without touching larger identifiers
            pattern = re.compile(
                r"(?<![A-Za-z0-9_])" + re.escape(heard) + r"(?![A-Za-z0-9_])",
                flags=re.IGNORECASE,
            )

            def _repl(match: re.Match[str], canonical=canonical, policy=policy, rule=rule) -> str:
                surface = match.group(0)
                replacement = _apply_surface_case(surface, canonical, policy)
                if replacement != surface:
                    applied.append({"from": surface, "to": replacement, "entry_id": str(rule["id"])})
                return replacement

            out = pattern.sub(_repl, out)

        return CorrectionResult(original=text, corrected=out, applied=tuple(applied))

    def export_hot_vocab(
        self,
        *,
        context_terms: Iterable[str] | None = None,
        limit: int = 256,
        min_confidence: float = 0.55,
    ) -> list[str]:
        """Return deduplicated ranked hot-vocab terms for active STT biasing."""
        ranked: list[str] = []
        seen: set[str] = set()

        for entry in sorted(
            self._entries.values(),
            key=lambda e: (not bool(e.get("active")), -float(e["confidence"]), -int(e["occurrences"])),
        ):
            if float(entry["confidence"]) < min_confidence and not entry.get("active"):
                continue
            term = str(entry["canonical"]).strip()
            if term and term.casefold() not in seen:
                seen.add(term.casefold())
                ranked.append(term)
                if len(ranked) >= limit:
                    return ranked

        for term in context_terms or ():
            clean = str(term).strip()
            if clean and clean.casefold() not in seen:
                seen.add(clean.casefold())
                ranked.append(clean)
                if len(ranked) >= limit:
                    return ranked

        return ranked

    def set_lora_export_consent(self, granted: bool, *, persist: bool = True) -> None:
        self.settings["lora_export_consent_granted"] = bool(granted)
        if persist:
            self.save()

    def record_verified_sample(
        self,
        audio_ref: str,
        dictated_text: str,
        verified_text: str,
        *,
        consent_granted: bool,
        duration_s: float | None = None,
        language: str | None = None,
        persist: bool = True,
    ) -> dict[str, Any]:
        """Record a consent-gated verified `(audio_ref, verified_text)` pair for optional personal LoRA."""
        if not consent_granted:
            raise ConsentRequiredError(
                "Explicit user consent (consent_granted=True) is required before recording audio training samples."
            )
        ref_hash = hashlib.sha256(audio_ref.encode("utf-8")).hexdigest()
        sample_id = f"smp-{hashlib.sha256(f'{ref_hash}:{verified_text}'.encode('utf-8')).hexdigest()[:16]}"
        sample = {
            "sample_id": sample_id,
            "audio_ref_sha256": ref_hash,
            "verified_text": anonymize_text(verified_text.strip()),
            "dictated_text": anonymize_text(dictated_text.strip()),
            "duration_s": round(float(duration_s), 3) if duration_s is not None else None,
            "language": language,
            "consent_granted": True,
            "recorded_at": _utc_now_iso(),
        }
        self._verified_samples.append(sample)
        if persist:
            self.save()
        return sample

    def export_lora_manifest(
        self,
        output_path: str | os.PathLike[str],
        *,
        consent_granted: bool = False,
        anonymization_salt: str = "",
    ) -> dict[str, Any]:
        """Export consent-gated anonymized `(audio_ref, verified_text)` manifest for user-owned LoRA training.

        Fail-closed unless BOTH `consent_granted=True` and lexicon setting `lora_export_consent_granted=True`.
        """
        if not consent_granted or not self.settings.get("lora_export_consent_granted", False):
            raise ConsentRequiredError(
                "Personal LoRA manifest export refused: both consent_granted=True and "
                "settings.lora_export_consent_granted=True are required."
            )

        out_path = Path(output_path).expanduser()
        out_path.parent.mkdir(parents=True, exist_ok=True)

        records: list[dict[str, Any]] = []
        for s in self._verified_samples:
            if not s.get("consent_granted"):
                continue
            salted_ref = hashlib.sha256(f"{anonymization_salt}:{s['audio_ref_sha256']}".encode("utf-8")).hexdigest()
            records.append(
                {
                    "sample_id": s["sample_id"],
                    "audio_ref_anonymized_sha256": salted_ref,
                    "verified_text": anonymize_text(str(s["verified_text"])),
                    "duration_s": s.get("duration_s"),
                    "language": s.get("language"),
                    "consent_version": self.settings.get("consent_version", "v1-local-anonymized"),
                    "anonymized": True,
                }
            )

        manifest = {
            "schema_version": SCHEMA_VERSION,
            "format_id": "trillion.personal-lora-manifest.v1",
            "exported_at": _utc_now_iso(),
            "consent_version": self.settings.get("consent_version", "v1-local-anonymized"),
            "anonymized": True,
            "record_count": len(records),
            "records": records,
        }

        fd, tmp = tempfile.mkstemp(dir=str(out_path.parent), prefix=".lora-manifest.", suffix=".tmp")
        try:
            os.chmod(tmp, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(manifest, fh, indent=2, ensure_ascii=False)
                fh.write("\n")
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, out_path)
        except Exception:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise

        return manifest
