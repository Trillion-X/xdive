"""Cursor rows between computers: one small named thing per person per computer, replaced on each change.

Sender (on the computer that tracks the person's fingers): the person's own rows of this computer become one JSON
document. Its identity is `1f:` + BLAKE3 of its exact bytes (the content-identity owner's form). The bytes are written
to the outbox as `<identity>`, and the name `cursor-rows:<person>:<computer>` points at it through `<name>.ref`
holding the identity. A change writes the new bytes and points the name at them; the old bytes are then removed.

Receiver (any computer of the account): reads each named thing's `.ref` from a source, takes the bytes of the named
identity, refuses bytes that do not hash to that identity (take-by-identity), and keeps them as remote cursor rows:
id `<computer>|<row id>`, so two computers that name a person alike never collide.

The source is a directory here. Through the engine the same two calls travel as pinned engine calls; the engine
route is not decided yet, so this file is the transport contract both ends use, nothing more.
"""

from __future__ import annotations

import json
import os
import time
from pathlib import Path

import blake3

import rows

REF_SUFFIX = ".ref"
DOC_KIND = "cursor-rows-v1"


def identity_of(data: bytes) -> str:
    return "1f:" + blake3.blake3(data).hexdigest()


def named(person: str, computer: str) -> str:
    return f"cursor-rows:{person}:{computer}"


def snapshot(conn, person: str, computer: str) -> bytes:
    """The person's own rows of this computer, as one document (rows only, no secrets, no pictures)."""
    own = [r for r in rows.read(conn) if r["actor"] == person and r["computer"] == computer]
    doc = {
        "kind": DOC_KIND,
        "person": person,
        "computer": computer,
        "rows": [
            {k: r[k] for k in ("id", "actor", "actor_kind", "source", "computer", "mode", "x", "y", "colour",
                               "label", "pinched", "clicks", "held_by")}
            for r in own
        ],
    }
    return json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")


def send(conn, outbox: Path, person: str, computer: str) -> dict:
    """Write the person's current rows as the named thing's bytes and point the name at them."""
    outbox.mkdir(parents=True, exist_ok=True)
    data = snapshot(conn, person, computer)
    ident = identity_of(data)
    name = named(person, computer)
    ref = outbox / (name + REF_SUFFIX)
    previous = ref.read_text(encoding="utf-8").strip() if ref.exists() else None
    blob = outbox / ident
    if not blob.exists():
        tmp = outbox / (ident + ".tmp")
        tmp.write_bytes(data)
        os.replace(tmp, blob)
    tmp_ref = outbox / (name + REF_SUFFIX + ".tmp")
    tmp_ref.write_text(ident, encoding="utf-8")
    os.replace(tmp_ref, ref)  # the name now points at the new bytes
    if previous and previous != ident and (outbox / previous).exists():
        (outbox / previous).unlink()  # the replaced bytes are no longer named by anything
    return {"name": name, "identity": ident, "bytes": len(data), "rows": len(json.loads(data)["rows"]),
            "sent_at": round(time.time(), 3)}


def take(source: Path, name: str) -> tuple[str, bytes] | None:
    """The bytes the source names for `name`, or None when it names nothing. Bytes that do not hash to the
    identity the name gives are refused (raises ValueError) and never kept."""
    ref = source / (name + REF_SUFFIX)
    if not ref.exists():
        return None
    ident = ref.read_text(encoding="utf-8").strip()
    blob = source / ident
    if not blob.exists():
        return None
    data = blob.read_bytes()
    if identity_of(data) != ident:
        raise ValueError(f"{name}: the bytes at {ident} do not hash to that identity; refused")
    return ident, data


def receive(conn, source: Path, name: str) -> dict:
    """Take the named thing from `source` and keep its rows as remote rows of their computer."""
    taken = take(source, name)
    if taken is None:
        return {"name": name, "state": "not named by this source"}
    ident, data = taken
    doc = json.loads(data)
    if doc.get("kind") != DOC_KIND:
        raise ValueError(f"{name}: not a cursor-rows document; refused")
    remote = []
    for r in doc["rows"]:
        row = dict(r)
        row["id"] = f"{r['computer']}|{r['id']}"
        row["source"] = "remote"
        remote.append(row)
    rows.put_many(conn, remote)
    return {"name": name, "state": "kept", "identity": ident, "rows": len(remote), "computer": doc["computer"]}


def snapshot_computer(conn, computer: str, *, actor: str | None = None) -> bytes:
    """All cursor rows of `computer` (any actor kind: person, ai, script, raccoon, finger) as one JSON document."""
    own = [
        r for r in rows.read(conn)
        if r["computer"] == computer and (actor is None or r["actor"] == actor)
    ]
    doc = {
        "kind": DOC_KIND,
        "person": actor or "*",
        "computer": computer,
        "rows": [
            {k: r[k] for k in ("id", "actor", "actor_kind", "source", "computer", "mode", "x", "y", "colour",
                               "label", "pinched", "clicks", "held_by")}
            for r in own
        ],
    }
    return json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")


def send_computer(conn, outbox: Path, computer: str, *, actor: str | None = None) -> dict:
    """Write all cursor rows of `computer` (optionally scoped to one actor) by BLAKE3 identity."""
    outbox.mkdir(parents=True, exist_ok=True)
    data = snapshot_computer(conn, computer, actor=actor)
    ident = identity_of(data)
    name = named(actor or "all", computer)
    ref = outbox / (name + REF_SUFFIX)
    previous = ref.read_text(encoding="utf-8").strip() if ref.exists() else None
    blob = outbox / ident
    if not blob.exists():
        tmp = outbox / (ident + ".tmp")
        tmp.write_bytes(data)
        os.replace(tmp, blob)
    tmp_ref = outbox / (name + REF_SUFFIX + ".tmp")
    tmp_ref.write_text(ident, encoding="utf-8")
    os.replace(tmp_ref, ref)
    if previous and previous != ident and (outbox / previous).exists():
        (outbox / previous).unlink()
    return {
        "name": name,
        "identity": ident,
        "bytes": len(data),
        "rows": len(json.loads(data)["rows"]),
        "sent_at": round(time.time(), 3),
    }


def receive_all(conn, source: Path, *, exclude_computer: str | None = None) -> list[dict]:
    """Receive every named cursor-rows ref in `source` by BLAKE3 identity, refusing tampered payloads."""
    results: list[dict] = []
    if not source.exists():
        return results
    for ref in sorted(source.glob("*" + REF_SUFFIX)):
        name = ref.name[: -len(REF_SUFFIX)]
        if exclude_computer and name.endswith(f":{exclude_computer}"):
            continue
        results.append(receive(conn, source, name))
    return results
