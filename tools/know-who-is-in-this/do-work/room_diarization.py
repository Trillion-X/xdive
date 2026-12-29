"""V26 Multi-person profiles and room diarization: enrol people with consent, label multi-speaker rooms,
preserve unnamed clusters as ``voice-N``, and support explicit cluster merge and ignore with full readback.

Delegates all vector math and clustering to ``read-data/who_is_in.py`` and reads all policy parameters from open
BUDAG DATA in ``read-data/room-diarization-policy.json`` and ``read-data/voice-rules.json``.
"""

from __future__ import annotations

import importlib.util
import json
import os
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "room-diarization-policy.json"
_WHO_PATH = _TOOL_ROOT / "read-data" / "who_is_in.py"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


def _load_who_module():
    spec = importlib.util.spec_from_file_location("xdive_who_is_in_v26", _WHO_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


who_is_in = _load_who_module()


def load_room_diarization_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class RoomDiarizationStore:
    """Persistent multi-person voice profile + unknown cluster store with merge & ignore audit readback."""

    def __init__(
        self,
        store_dir: str | os.PathLike[str] | None = None,
        *,
        policy: dict[str, Any] | None = None,
        voice_rules: dict[str, Any] | None = None,
    ) -> None:
        self.cfg = policy if policy is not None else load_room_diarization_policy()
        self.rules = {
            **who_is_in.load_voice_rules(),
            "room_policy": str(self.cfg.get("room_policy_multi_person", "enrolled_people")),
            **(voice_rules or {}),
        }
        self._dir = Path(store_dir) if store_dir is not None else None
        self._state_path = (self._dir / self.cfg["storage"]["state_filename"]) if self._dir else None
        self._audit_path = (self._dir / self.cfg["storage"]["audit_filename"]) if self._dir else None

        self.prints: dict[str, dict[str, Any]] = {}
        self.session: dict[str, Any] = {"unknown": [], "made": 0}
        self.ignored_clusters: dict[str, dict[str, Any]] = {}
        self.merged_clusters: dict[str, dict[str, Any]] = {}
        if self._state_path is not None and self._state_path.is_file():
            self._load()

    def _load(self) -> None:
        assert self._state_path is not None
        data = json.loads(self._state_path.read_text(encoding="utf-8"))
        self.prints = dict(data.get("prints", {}))
        self.session = dict(data.get("session", {"unknown": [], "made": 0}))
        self.ignored_clusters = dict(data.get("ignored_clusters", {}))
        self.merged_clusters = dict(data.get("merged_clusters", {}))

    def _save(self) -> None:
        if self._state_path is None:
            return
        self._state_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self._state_path.with_suffix(".json.tmp")
        tmp.write_text(
            json.dumps(
                {
                    "prints": self.prints,
                    "session": self.session,
                    "ignored_clusters": self.ignored_clusters,
                    "merged_clusters": self.merged_clusters,
                },
                ensure_ascii=False,
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )
        tmp.replace(self._state_path)

    def _append_audit(self, action: str, detail: dict[str, Any]) -> dict[str, Any]:
        row = {
            "at": datetime.now(timezone.utc).isoformat(),
            "action": action,
            **detail,
        }
        if self._audit_path is not None:
            self._audit_path.parent.mkdir(parents=True, exist_ok=True)
            with self._audit_path.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(row, ensure_ascii=False) + "\n")
        return row

    def audit_rows(self) -> list[dict[str, Any]]:
        if self._audit_path is None or not self._audit_path.is_file():
            return []
        return [json.loads(line) for line in self._audit_path.read_text(encoding="utf-8").splitlines() if line.strip()]

    def enrol_person(
        self,
        name: str,
        vectors: list[list[float]],
        *,
        consent: str,
        me: bool = False,
    ) -> dict[str, Any]:
        person_slug = who_is_in.slug(name)
        existing = self.prints.get(person_slug)
        rec = who_is_in.print_record("voice", name, vectors, consent, existing=existing, me=me)
        self.prints[person_slug] = rec["value"]
        self._save()
        self._append_audit(
            "enrol_person",
            {"person": person_slug, "name": name, "sample_count": len(rec["value"]["samples"]), "me": bool(me)},
        )
        return rec

    def enrolled_people(self) -> list[dict[str, Any]]:
        return [
            {
                "person": p["person"],
                "name": p["name"],
                "me": bool(p.get("me")),
                "samples": len(p.get("samples", [])),
            }
            for p in self.prints.values()
        ]

    def diarize_room(
        self,
        segments: list[dict[str, Any]],
        vectors: list[list[float] | None],
    ) -> dict[str, Any]:
        """Label every turn in a room recording across enrolled profiles and unknown ``voice-N`` clusters."""
        spans = [{"start": float(s["start"]), "end": float(s["end"])} for s in segments]
        prints_list = list(self.prints.values())
        answers, new_session = who_is_in.name_spans(
            spans,
            vectors,
            prints_list,
            session=self.session,
            rules=self.rules,
        )
        self.session = new_session
        turns = who_is_in.speakers_of(
            segments,
            answers,
            join_within_seconds=float(self.cfg.get("join_within_seconds", 2.0)),
        )
        # Annotate turns whose unknown cluster has been marked ignored
        for t in turns:
            v = t.get("voice")
            t["ignored"] = bool(v and v in self.ignored_clusters)
        self._save()
        return {
            "turns": turns,
            "unknown_clusters": [
                {
                    "id": u["id"],
                    "count": u.get("count", 1),
                    "seconds": round(float(u.get("seconds", 0.0)), 2),
                    "also": u.get("also", []),
                }
                for u in self.session["unknown"]
            ],
            "ignored_clusters": list(self.ignored_clusters.keys()),
        }

    def query_turns(self, turns, *, person=None, cluster=None, start=None, end=None):
        """Filter a room transcript by reviewed identity or cluster and overlapping time."""
        if person is not None and cluster is not None:
            raise ValueError("Choose a person or a cluster.")
        reviewed = {alias: row for row in self.merged_clusters.values() for alias in row["aliases"]}
        for turn in turns:
            voice = turn["voice"]
            if turn.get("ignored") or voice in self.ignored_clusters:
                continue
            if (start is not None and turn["end"] <= start) or (end is not None and turn["start"] >= end):
                continue
            if cluster is not None and voice != cluster:
                continue
            if voice in reviewed and not turn.get("person"):
                record = self.prints.get(reviewed[voice]["merged_into_person"])
                if record:
                    turn = dict(turn, person=record["person"], who=record["name"], me=bool(record.get("me")))
            if person is not None and turn.get("person") != person:
                continue
            yield turn

    def merge_cluster_into_person(
        self,
        voice_id: str,
        person_name: str,
        *,
        consent: str,
    ) -> dict[str, Any]:
        """Merge an unnamed ``voice-N`` cluster into an enrolled (or newly named) person with consent and readback."""
        mean_vec, aliases = who_is_in.heard_voice_as_sample(self.session, voice_id)
        rec = self.enrol_person(person_name, [mean_vec], consent=consent)
        person_slug = rec["value"]["person"]
        # Remove merged cluster from active unknown session
        self.session["unknown"] = [u for u in self.session["unknown"] if u["id"] not in set(aliases)]
        merge_row = {
            "voice_id": voice_id,
            "aliases": aliases,
            "merged_into_person": person_slug,
            "person_name": rec["value"]["name"],
            "merged_at": datetime.now(timezone.utc).isoformat(),
        }
        self.merged_clusters[voice_id] = merge_row
        self._save()
        self._append_audit("merge_into_person", merge_row)
        return merge_row

    def ignore_cluster(self, voice_id: str, *, reason: str = "background_or_tv") -> dict[str, Any]:
        """Mark an unnamed ``voice-N`` cluster ignored so future readbacks explicitly flag it as ignored."""
        voice = who_is_in.voice_of(self.session, voice_id)
        if voice is None:
            raise who_is_in.Refused(f"No voice {voice_id} was heard in this session.")
        canonical = voice["id"]
        ignore_row = {
            "voice_id": canonical,
            "reason": str(reason or "ignored"),
            "ignored_at": datetime.now(timezone.utc).isoformat(),
        }
        self.ignored_clusters[canonical] = ignore_row
        self._save()
        self._append_audit("ignore", ignore_row)
        return ignore_row
