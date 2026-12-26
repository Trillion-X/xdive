#!/usr/bin/env python3
"""Read the newest seeds about one subject, or check a state answer against them.

  read-seeds.py read SUBJECT [--limit N]      prints {"subject", "read_seed_ids", "rows"} newest first
  read-seeds.py brief WORDS                   prints {"subject", "read_seed_ids", "block"} for a woken AI's prompt
  read-seeds.py check ANSWER.json             re-reads the subject's rows now and prints {"passes", "reasons"}

The rows come from the owner's SQL reader (tool:run-sql-in-my-database, through the engine operation tools:run), so the
database password is held by the vault and never appears here. Which database holds the person's seeds, and the pin of the
engine that reads it, stand on their own computer: SETTINGS holds {"database": NAME, "pin": PIN}; --database and --pin come first.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "read-data"))

import seed_citations  # noqa: E402

SETTINGS = "~/.config/read-the-newest-seeds-about-a-subject/settings.json"


def own_settings() -> dict:
    try:
        with open(os.path.expanduser(SETTINGS), encoding="utf-8") as handle:
            return json.load(handle)
    except FileNotFoundError:
        return {}


def seeds_sql(term_count: int) -> str:
    """Seeds whose words or his_words hold any of the terms ($1..$n, each as %term%), newest first, LIMIT $n+1."""
    tests = " OR ".join(f"words ILIKE ${i} OR his_words ILIKE ${i}" for i in range(1, term_count + 1))
    return (f"SELECT id, words, his_words, at, came_from FROM public.seeds WHERE {tests} "
            f"ORDER BY at DESC LIMIT ${term_count + 1}")


def run_sql(database: str, sql: str, params: list, pin: str) -> list[dict]:
    """Run one read-only statement through the owner's SQL tool and return its rows as dicts."""
    request = {
        "tool": "tool:run-sql-in-my-database",
        "input": {"database": database, "sql": sql, "params": params},
    }
    proc = subprocess.run(
        ["trillion", "run-an-engine-operation", "tools:run", json.dumps(request), *(["--pin", pin] if pin else [])],
        capture_output=True,
        text=True,
        timeout=120,
    )
    text = proc.stdout
    start = text.find("{")
    if start < 0:
        raise RuntimeError(f"no JSON from tools:run: {text[:300]!r} {proc.stderr[:300]!r}")
    reply = json.loads(text[start:])
    if "result" not in reply:
        raise RuntimeError(f"tools:run refused: {text[start:start + 600]!r}")
    columns = reply["result"]["columns"]
    return [{column: row.get(column) for column in columns} for row in reply["result"]["rows"]]


def subject_rows_from_db(subject: str, limit: int, database: str, pin: str) -> list[dict]:
    terms = seed_citations.subject_terms(subject)
    if not terms:
        return []
    rows = run_sql(database, seeds_sql(len(terms)), [f"%{term}%" for term in terms] + [limit], pin)
    for row in rows:
        if isinstance(row.get("came_from"), str):
            row["came_from"] = json.loads(row["came_from"])
    return seed_citations.subject_rows(rows, subject)


def cmd_read(args: argparse.Namespace) -> int:
    rows = subject_rows_from_db(args.subject, args.limit, args.database, args.pin)
    out = {
        "subject": args.subject,
        "read_seed_ids": [row["id"] for row in rows],
        "rows": [{"id": row["id"], "at_cst": seed_citations.cst_text(row["at"]), "words": row["words"]} for row in rows],
    }
    print(json.dumps(out, ensure_ascii=False, indent=2))
    return 0


BRIEF_TEXT_LIMIT = 300


def brief_block(words: str, rows: list[dict]) -> str:
    """The text a woken AI is handed: its line's newest seeds with their ids, and what its answer must name."""
    lines = [f"Newest shared seeds about this line ({len(rows)} rows, newest first; the person's own words):"]
    for row in rows:
        text = " ".join((row["words"] or "").split())[:BRIEF_TEXT_LIMIT]
        lines.append(f"- {row['id']} | {seed_citations.cst_text(row['at'])} | {text}")
    if not rows:
        lines.append("- (no seed matches this line's words)")
    lines.append(
        "Before you state what was decided or what state something is in, read these rows. End your reply with one line "
        'exactly: SEEDS-READ: {"subject": "<the terms>", "read_seed_ids": [<the ids you read, newest first>], '
        '"statement": "<your answer in one sentence>"}.'
    )
    return "\n".join(lines)


def cmd_brief(args: argparse.Namespace) -> int:
    terms = seed_citations.terms_of(args.words)
    subject = "|".join(terms)
    rows = subject_rows_from_db(subject, args.limit, args.database, args.pin) if terms else []
    print(json.dumps({"subject": subject, "read_seed_ids": [row["id"] for row in rows], "block": brief_block(args.words, rows)}, ensure_ascii=False))
    return 0


def cmd_check(args: argparse.Namespace) -> int:
    with open(args.answer, encoding="utf-8") as handle:
        answer = json.load(handle)
    rows = subject_rows_from_db(answer.get("subject", ""), args.limit, args.database, args.pin)
    passes, reasons = seed_citations.check_state_answer(answer, rows)
    print(json.dumps({"passes": passes, "reasons": reasons, "newest_now": rows[0]["id"] if rows else None}, indent=2))
    return 0 if passes else 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    own = own_settings()
    parser.add_argument("--database", default=own.get("database"))
    parser.add_argument("--pin", default=own.get("pin"))
    sub = parser.add_subparsers(dest="command", required=True)
    read = sub.add_parser("read")
    read.add_argument("subject")
    read.add_argument("--limit", type=int, default=20)
    read.set_defaults(func=cmd_read)
    brief = sub.add_parser("brief")
    brief.add_argument("words", help="the line's words; read from the argument, so pass them via --stdin for long text")
    brief.add_argument("--limit", type=int, default=20)
    brief.set_defaults(func=cmd_brief)
    check = sub.add_parser("check")
    check.add_argument("answer")
    check.add_argument("--limit", type=int, default=200)
    check.set_defaults(func=cmd_check)
    args = parser.parse_args()
    if not args.database:
        parser.error(f"no database of seeds is named: {SETTINGS} names it, or --database")
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
