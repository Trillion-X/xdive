"""The made-from record for tools written in Python: the same one format made-from.mjs beside this file writes and documents.

A tool that makes a file calls `record_made_from(path, tool=..., recipe=..., inputs=[...])` at the moment it makes it, so no actor
ever declares what made a file afterwards (Brian, Dec 9 2026). `run` and `made_by` come from the environment the tool runs in
(WF_RUN, WF_ACTOR); `bytes` and `output` tie the record to the file's exact bytes.
"""

from __future__ import annotations

import json
import os
import re
import shutil
from pathlib import Path

SIDECAR = ".made-from.json"
# The one way a tool runs ffmpeg (the `ffmpeg` script beside this file, which starts ffmpeg.mjs): run it where `ffmpeg` would
# run; it records what each file it writes was made from. The node found now starts it, even for a child given a run path
# without node.
FFMPEG = str(Path(__file__).resolve().with_name("ffmpeg"))
if shutil.which("node"):
    os.environ.setdefault("MADE_FROM_NODE", shutil.which("node"))
IDENTITY = re.compile(r"1f:[0-9a-f]{64}")


def made_from_of(path) -> Path:
    return Path(f"{path}{SIDECAR}")


def identity_of_bytes(data: bytes) -> str:
    """The BLAKE3 identity of bytes, `1f:` and 64 hex digits (identity.mjs makeHashCodeHexFromBytes)."""
    from blake3 import blake3  # read only where a record is hashed here; a tool that only runs FFMPEG needs no blake3

    return "1f:" + blake3(data).hexdigest()


def identity_of_file_bytes(path, chunk_bytes: int = 8 * 1024 * 1024) -> str:
    """The BLAKE3 identity of a file's bytes, read in bounded chunks."""
    from blake3 import blake3

    hasher = blake3()
    with open(path, "rb") as handle:
        while chunk := handle.read(chunk_bytes):
            hasher.update(chunk)
    return "1f:" + hasher.hexdigest()


def making_now(environment=None) -> dict:
    """The run and actor the workflow engine runs this tool under."""
    environment = os.environ if environment is None else environment
    return {"run": environment.get("WF_RUN") or None, "made_by": environment.get("WF_ACTOR") or None}


def record_made_from(
    path, *, tool: str, recipe: str, inputs=(), output: str | None = None, environment=None, **extra
) -> dict:
    """Write the record beside `path`, a file just made; inputs are {identity, path?, owner?} or paths. Returns the record."""
    if not isinstance(tool, str) or not tool:
        raise ValueError(f"a made-from record names the tool that made {path}")
    if not isinstance(recipe, str) or not recipe:
        raise ValueError(f"a made-from record names the recipe {path} was made with")
    named = []
    for given in inputs:
        item = {"path": str(given)} if isinstance(given, (str, Path)) else dict(given)
        if not item.get("identity") and item.get("path"):
            item["identity"] = identity_of_file_bytes(item["path"])
        if not IDENTITY.fullmatch(item.get("identity") or ""):
            raise ValueError(f"each input of {path} needs its identity (1f:<64 hex>)")
        named.append(item)
    record = {
        "recipe": recipe,
        "inputs": named,
        "tool": tool,
        **making_now(environment),
        **extra,
        "bytes": Path(path).stat().st_size,
        "output": output or identity_of_file_bytes(path),
    }
    made_from_of(path).write_text(json.dumps(record, indent=1) + "\n", encoding="utf-8")
    return record


def forget_made_from(path) -> None:
    """Take away the record beside `path` before the file is made again."""
    made_from_of(path).unlink(missing_ok=True)


def read_made_from(path, identity: str | None = None) -> dict | None:
    """The valid record beside `path`, or None: it names its tool and recipe, every input's identity, and these bytes."""
    try:
        found = json.loads(made_from_of(path).read_text(encoding="utf-8"))
        size = Path(path).stat().st_size
    except (OSError, ValueError):
        return None
    if (
        not isinstance(found, dict)
        or not found.get("tool")
        or not found.get("recipe")
        or not isinstance(found.get("inputs"), list)
        or not all(
            isinstance(item, dict) and IDENTITY.fullmatch(item.get("identity") or "") for item in found["inputs"]
        )
        or found.get("bytes") != size
        or not IDENTITY.fullmatch(found.get("output") or "")
        or found["output"] != (identity or identity_of_file_bytes(path))
    ):
        return None
    return found
