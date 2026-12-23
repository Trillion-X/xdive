"""Pure rules for reading the newest seeds about one subject, citing the ids read, and letting decisions stand.

Seed rows are trillion_x_pursuits_for_who_runs_it.public.seeds rows: id, words, his_words, at, came_from (json).
Nothing here reads a database or a file. The caller hands in the rows it read.

Rules (standing_rule:every-ai-reads-the-shared-rows-before-it-states-or-acts, V27):
  1. A subject's rows are the rows whose words or his_words contain the subject, newest first by `at`.
  2. A state answer is a JSON object {"subject": str, "read_seed_ids": [id, ...], "statement": str}. It passes only when
     read_seed_ids are all rows of that subject, in newest-first order, and begin with the newest such row.
  3. A newer seed undoes an older decision only when its came_from.replaces list names the decision's id. A newer
     seed that contradicts a decision without naming it changes nothing: the older decision stands.
"""

from __future__ import annotations

import datetime
import re
from zoneinfo import ZoneInfo

CST = ZoneInfo("America/Chicago")


def parse_at(value: str) -> datetime.datetime:
    """Seed `at` values as timezone-aware datetimes (ISO text from Postgres or a fixture)."""
    text = value.replace("Z", "+00:00")
    parsed = datetime.datetime.fromisoformat(text)
    if parsed.tzinfo is None:
        raise ValueError(f"seed time has no zone: {value!r}")
    return parsed


STOP_WORDS = frozenset(
    "about after again against also back because been before being below between both could does doing down during each "
    "from have having here into just like made make more most much must never only other over same should some such than "
    "that their them then there these they this those through today under until very want wants what when where which while "
    "will with would your yours know going think still really thing things it's don't that's".split()
)


def terms_of(words: str, limit: int = 8) -> list[str]:
    """The content terms of a line: words of four letters or more, not stop words, first occurrence first."""
    seen: list[str] = []
    for word in re.findall(r"[A-Za-z][A-Za-z0-9_'-]{3,}", words or ""):
        term = word.casefold()
        if term not in STOP_WORDS and term not in seen:
            seen.append(term)
        if len(seen) == limit:
            break
    return seen


def subject_terms(subject: str) -> list[str]:
    """A subject is one phrase, or several phrases separated by | (a seed matches when any of them is in its words)."""
    return [part.strip().casefold() for part in subject.split("|") if part.strip()]


def subject_rows(rows: list[dict], subject: str) -> list[dict]:
    """The rows whose words or his_words contain any term of the subject (case-insensitive), newest first."""
    needles = subject_terms(subject)
    hits = [
        row
        for row in rows
        if any(
            needle in (row.get("words") or "").casefold() or needle in (row.get("his_words") or "").casefold()
            for needle in needles
        )
    ]
    return sorted(hits, key=lambda row: parse_at(row["at"]), reverse=True)


def cst_text(value: str) -> str:
    """A seed time written in the person's zone (America/Chicago), for display."""
    return parse_at(value).astimezone(CST).strftime("%I:%M %p CST %b %d %Y")


def check_state_answer(answer: dict, subject_rows_now: list[dict]) -> tuple[bool, list[str]]:
    """Check one state answer against the subject's rows read again at answer time. Returns (passes, reasons)."""
    reasons: list[str] = []
    subject = answer.get("subject")
    cited = answer.get("read_seed_ids")
    if not subject:
        reasons.append("answer names no subject")
    if not isinstance(cited, list) or not cited:
        reasons.append("answer names no seed ids it read")
        return (False, reasons)
    if len(set(cited)) != len(cited):
        reasons.append("answer repeats a seed id")
    ordered = subject_rows(subject_rows_now, subject or "")
    known = [row["id"] for row in ordered]
    unknown = [seed_id for seed_id in cited if seed_id not in known]
    if unknown:
        reasons.append(f"ids are not rows of this subject: {unknown}")
    if known and cited and cited[0] != known[0]:
        reasons.append(f"first id is not the newest row of the subject: newest is {known[0]!r}")
    cited_known = [seed_id for seed_id in cited if seed_id in known]
    if cited_known != sorted(cited_known, key=known.index):
        reasons.append("cited ids are not in newest-first order")
    return (not reasons, reasons)


def standing_decisions(decisions: list[dict], newer_seeds: list[dict]) -> list[dict]:
    """Each decision with whether it stands. A decision is undone only by a newer seed whose came_from.replaces names it.

    Returns one entry per decision: {"id", "words", "stands", "undone_by"}. When several newer seeds name the same
    decision, the newest of them is the one that decides, and every one is listed in undone_by.
    """
    result = []
    for decision in decisions:
        named_by = [
            seed
            for seed in newer_seeds
            if decision["id"] in ((seed.get("came_from") or {}).get("replaces") or [])
            and parse_at(seed["at"]) > parse_at(decision["at"])
        ]
        named_by.sort(key=lambda seed: parse_at(seed["at"]), reverse=True)
        result.append(
            {
                "id": decision["id"],
                "words": decision["words"],
                "stands": not named_by,
                "undone_by": [seed["id"] for seed in named_by],
                "current_words": named_by[0]["words"] if named_by else decision["words"],
            }
        )
    return result
