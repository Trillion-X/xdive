#!/usr/bin/env python3
"""Make one actor row per recently active AI session on this computer.

Every name, folder and field path is read from sources.json beside this file.
The program reads the head and the tail of each session file, never the whole
file, and writes the rows as JSON to stdout or to --out. Standard library only.

Run: python3 -I produce_actor_rows.py [--out FILE] [--sources FILE]
"""
import argparse
import glob
import json
import os
import re
import socket
import subprocess
from datetime import datetime, timezone
from itertools import islice
from pathlib import Path

HERE = Path(__file__).resolve().parent


def get(obj, path):
    for key in path:
        if not isinstance(obj, dict):
            return None
        obj = obj.get(key)
    return obj


def matches(line, where):
    for dotted, want in where.items():
        if get(line, dotted.split(".")) != want:
            return False
    return True


def read_head(path, count):
    out = []
    with open(path, "rb") as handle:
        for raw in islice(handle, count):
            try:
                out.append(json.loads(raw))
            except ValueError:
                continue
    return out


def read_tail(path, nbytes):
    """Lines of the file's last nbytes, newest first."""
    size = os.path.getsize(path)
    with open(path, "rb") as handle:
        handle.seek(max(0, size - nbytes))
        chunk = handle.read().decode("utf-8", "replace").splitlines()
    if size > nbytes:
        chunk = chunk[1:]  # the first line may be cut in the middle
    lines = []
    for raw in reversed(chunk):
        try:
            lines.append(json.loads(raw))
        except ValueError:
            continue
    return lines


def as_words(value, skip_prefixes, max_chars):
    """The person's words in one message, or None when it is not theirs to show."""
    if isinstance(value, str):
        text = value
    elif isinstance(value, list):
        if any(isinstance(block, dict) and block.get("type") == "tool_result" for block in value):
            return None
        text = "\n".join(
            block.get("text", "")
            for block in value
            if isinstance(block, dict) and block.get("type") in ("text", "input_text", "output_text")
        )
    else:
        return None
    text = " ".join(text.split())
    if not text or text.startswith(tuple(skip_prefixes)):
        return None
    return text[:max_chars]


def resolve(spec, head, tail, cfg):
    """First value the field spec finds, scanning head oldest-first or tail newest-first."""
    if not spec:
        return None
    lines = head if spec["from"] == "head" else tail
    for line in lines:
        if not isinstance(line, dict) or not matches(line, spec.get("where", {})):
            continue
        value = get(line, spec["path"])
        if spec.get("text"):
            value = as_words(value, cfg["skip_prefixes"], cfg["last_words_max_chars"])
        if value not in (None, ""):
            return value
    return None


def session_fields(path, kind, cfg):
    head = read_head(path, cfg["head_lines"])
    fields = {}
    for name, spec in kind["fields"].items():
        if spec["from"] == "head":
            fields[name] = resolve(spec, head, [], cfg)
    for nbytes in cfg["tail_bytes"]:
        tail = read_tail(path, nbytes)
        for name, spec in kind["fields"].items():
            if spec["from"] == "tail" and fields.get(name) is None:
                fields[name] = resolve(spec, head, tail, cfg)
        if all(fields.get(name) is not None for name, spec in kind["fields"].items() if spec["from"] == "tail"):
            break
    return fields


def computer_name():
    """This computer's name as its own settings give it (ComputerName, slugged), else its host name."""
    try:
        named = subprocess.run(["scutil", "--get", "ComputerName"], capture_output=True, text=True, timeout=5)
        slug = re.sub(r"[^a-z0-9]+", "-", named.stdout.lower()).strip("-")
        if named.returncode == 0 and slug:
            return slug
    except (OSError, subprocess.SubprocessError):
        pass
    return socket.gethostname().split(".")[0]


def session_files(kind, cutoff):
    found = []
    for folder in kind["folders"]:
        for directory in glob.glob(os.path.expanduser(folder)):
            for path in glob.glob(os.path.join(directory, kind["file_glob"])):
                match = re.search(kind["file_regex"], os.path.basename(path))
                if not match:
                    continue
                mtime = os.path.getmtime(path)
                if mtime >= cutoff:
                    found.append((mtime, match.group(1), path))
    found.sort(reverse=True)
    return found


def make_row(kind, session_id, path, mtime, fields, cfg, computer):
    cwd = fields.get("cwd") or os.path.dirname(path)
    project = os.path.basename(cwd.rstrip("/")) or cwd
    label = kind["label"]
    name = fields.get("title") or f"{label} in {project}"
    aliases = []
    for alias in (project, session_id[:8], label):
        if alias and alias not in aliases and alias != name:
            aliases.append(alias)
    resume = [part.replace("{session}", session_id) for part in kind["resume"]]
    return {
        "id": f"actor:{kind['ai']}:{session_id}",
        "name": name,
        "aliases": aliases,
        "voice": cfg["voice"],
        "route": {"how": "resume", "argv": resume, "cwd": cwd},
        "computer": computer,
        "working_on": fields.get("said"),
        "last_words_from_person": fields.get("words"),
        "model": fields.get("model"),
        "provider": fields.get("provider") or kind.get("provider"),
        "session_id": session_id,
        "ai": kind["ai"],
        "last_active_at": datetime.fromtimestamp(mtime, timezone.utc).isoformat(timespec="seconds"),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sources", default=str(HERE / "sources.json"))
    parser.add_argument("--out")
    args = parser.parse_args()
    cfg = json.loads(Path(args.sources).read_text(encoding="utf-8"))
    computer = computer_name()
    cutoff = datetime.now(timezone.utc).timestamp() - cfg["active_days"] * 86400

    rows = []
    for kind in cfg["kinds"]:
        kind_rows = []
        for mtime, session_id, path in session_files(kind, cutoff)[: cfg["max_rows_per_kind"]]:
            fields = session_fields(path, kind, cfg)
            kind_rows.append(make_row(kind, session_id, path, mtime, fields, cfg, computer))
        rows.extend(kind_rows)
    rows.sort(key=lambda row: row["last_active_at"], reverse=True)

    text = json.dumps(rows, ensure_ascii=False, indent=1)
    if args.out:
        Path(args.out).write_text(text + "\n", encoding="utf-8")
    print(text)


if __name__ == "__main__":
    main()
