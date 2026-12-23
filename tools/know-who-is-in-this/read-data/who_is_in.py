"""Who is in a recording or a picture, from the voice and face prints a person enrolled. Pure: numbers in, answers out.

A print is one record per person and kind (voice-print, face-print): the person's name, whether it is them (`me`),
the sample vectors measured from what they enrolled with, and the consent words that say who agreed to be known by
their voice or face and how. A print is never made without consent words. Prints and the session of unknown voices
stay on the device they were made on (their kinds are declared stays_on_this_device in the tool rows); this module
only reads and returns them.

Every threshold is an input with a stated starting value: `person_at_least` how alike a sample must be to count as a
person, `sure_by` how far ahead of the next person the best must be before it is named, `maybe_at_least` the lowest
score at which a person is listed as a possibility, `same_unknown_at_least` how alike two unknown voices must be to be
one voice, `same_in_piece_at_least` the same inside one recording, `shortest_seconds` the shortest stretch worth
measuring and `new_voice_shortest_seconds` how long an unknown voice must speak before it counts as a new voice.
"""

from __future__ import annotations

import ctypes
import json
import math
import re
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

KINDS = {"voice": {"record": "voice-print", "size": 256}, "face": {"record": "face-print", "size": 512}}

_HERE = Path(__file__).resolve().parent
_VOICE_RULES_FILE = _HERE / "voice-rules.json"
_DEFAULT_VOICE_RULES = {
    "room_policy": "owner_only",
    "open_when_empty": True,
    "shortest_seconds": 1.0,
    "person_at_least": 0.54,
    "sure_by": 0.05,
    "maybe_at_least": 0.45,
    "same_unknown_at_least": 0.58,
    "same_in_piece_at_least": 0.58,
    "new_voice_shortest_seconds": 2.5,
    "adapt_guard_floor": 0.50,
    "adapt_other_reject": 0.72,
    "adapt_duplicate_at_least": 0.94,
    "adapt_max_rolling": 12,
    "allowed_adapt_provenances": ["live_mic", "push_to_talk", "that_was_me"],
}


def load_voice_rules(path: Path | None = None) -> dict:
    """Load calibrated speaker-attribution rules from DATA (`read-data/voice-rules.json`)."""
    target = Path(path) if path is not None else _VOICE_RULES_FILE
    rules = dict(_DEFAULT_VOICE_RULES)
    if target.is_file():
        try:
            loaded = json.loads(target.read_text(encoding="utf-8"))
            if isinstance(loaded, dict):
                rules.update({k: v for k, v in loaded.items() if k != "about"})
        except (OSError, ValueError):
            pass
    return rules


VOICE_RULES = load_voice_rules()
FACE_RULES = {
    "person_at_least": 0.45,
    "sure_by": 0.05,
    "maybe_at_least": 0.30,
    "same_unknown_at_least": 0.45,
    "smallest_face_px": 28,
    "face_height_between": [0.85, 1.6],
    "nose_between": [0.40, 0.60],
    "turned_at_most": 0.5,
}
WORDS = {"unknown": "Someone ({voice})", "unsure": "Unsure ({names}?)", "or": "or"}

_RUST_DIR = _HERE.parent / "do-work" / "rust" / "target" / "release"
_LIB_EXT = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
_LIB_PREFIX = "" if sys.platform == "win32" else "lib"
_RUST_BIN = _RUST_DIR / ("speaker-attribution.exe" if sys.platform == "win32" else "speaker-attribution")
_RUST_LIB = None


def _load_rust_attr():
    """Load native Rust `speaker_attribution` cdylib once for sub-millisecond JSON FFI."""
    global _RUST_LIB
    if _RUST_LIB is not None:
        return _RUST_LIB if _RUST_LIB is not False else None
    lib_path = _RUST_DIR / f"{_LIB_PREFIX}speaker_attribution.{_LIB_EXT}"
    if not lib_path.is_file():
        _RUST_LIB = False
        return None
    try:
        lib = ctypes.CDLL(str(lib_path))
        for fn_name in (
            "speaker_attribution_attribute_json",
            "speaker_attribution_scrub_json",
            "speaker_attribution_adapt_guard_json",
        ):
            fn = getattr(lib, fn_name)
            fn.argtypes = [ctypes.c_char_p]
            fn.restype = ctypes.c_void_p
        lib.speaker_attribution_free_string.argtypes = [ctypes.c_void_p]
        lib.speaker_attribution_free_string.restype = None
        _RUST_LIB = lib
        return lib
    except (OSError, AttributeError):
        _RUST_LIB = False
        return None


def _rust_json_call(ffi_name: str, cli_cmd: str, payload: dict) -> dict | None:
    encoded = json.dumps(payload).encode("utf-8")
    lib = _load_rust_attr()
    if lib is not None:
        ptr = getattr(lib, ffi_name)(encoded)
        if not ptr:
            return None
        try:
            raw = ctypes.string_at(ptr).decode("utf-8")
        finally:
            lib.speaker_attribution_free_string(ptr)
        data = json.loads(raw)
        return None if isinstance(data, dict) and "error" in data else data
    if _RUST_BIN.is_file():
        ran = subprocess.run([str(_RUST_BIN), cli_cmd], input=encoded, capture_output=True, check=True)
        return json.loads(ran.stdout.decode("utf-8"))
    return None


class Refused(ValueError):
    """The input says something this tool will not do (no consent words, an unknown kind, a vector of the wrong size)."""


def unit(values, size=None):
    vector = [float(x) for x in values]
    if size is not None and len(vector) != size:
        raise Refused(f"A print holds {size} numbers; this one holds {len(vector)}.")
    if not all(math.isfinite(x) for x in vector):
        raise Refused("A print holds only finite numbers.")
    norm = math.sqrt(sum(x * x for x in vector))
    if norm == 0:
        raise Refused("A print cannot be all zeros.")
    return [x / norm for x in vector]


def alike(a, b):
    return sum(x * y for x, y in zip(a, b))


def slug(name):
    return re.sub(r"[^a-z0-9]+", "-", str(name).lower()).strip("-") or "person"


def consented(consent):
    """The consent words trimmed, or a refusal: nobody is enrolled without words saying who agreed and how."""
    words = str(consent or "").strip()
    if not words:
        raise Refused("Say who agreed to be known by their voice or face here, and how, before enrolling them.")
    return words


def kind_of(kind):
    if kind not in KINDS:
        raise Refused("Enrol a voice or a face.")
    return KINDS[kind]


def print_record(kind, name, vectors, consent, existing=None, me=False, now=None):
    """The print record for one person: `existing` (the same person's earlier record value, or None) gains the new
    sample vectors and consent words; the earlier samples and consent words are kept. Returns { id, type, value }."""
    spec = kind_of(kind)
    words = consented(consent)
    name = str(name or "").strip()
    if not name:
        raise Refused("Give the person's name.")
    if not vectors:
        raise Refused(f"Nothing to enrol: no {kind} was measured.")
    value = dict(existing or {})
    person = slug(name)
    stamp = (now or datetime.now(timezone.utc)).isoformat()
    value.update({"person": person, "name": name, "me": bool(value.get("me")) or bool(me)})
    value["samples"] = list(value.get("samples", [])) + [[round(x, 7) for x in unit(v, spec["size"])] for v in vectors]
    value["consent"] = list(value.get("consent", [])) + [{"kind": kind, "said": words, "at": stamp}]
    return {"id": f"{spec['record']}:{person}", "type": spec["record"], "value": value}


def best_of(vector, prints, rules):
    """Who a vector is: (who, score, unsure). Named only when the best person reaches `person_at_least` and nobody else
    is within `sure_by` of them; otherwise the people it could be (the best, and anyone within `sure_by`, when the best
    reaches `maybe_at_least`) come back as `unsure`, so a guess is never made silently."""
    ranked = sorted(
        ((max((alike(vector, s) for s in value.get("samples", [])), default=-1.0), value) for value in prints),
        key=lambda pair: pair[0],
        reverse=True,
    )
    if not ranked:
        return None, -1.0, []
    score, best = ranked[0]
    close = [value for other, value in ranked[1:] if score - other < rules.get("sure_by", 0)]
    if score >= rules["person_at_least"] and not close:
        return {"id": best["person"], "name": best["name"], "me": bool(best.get("me"))}, score, []
    maybe = [best] + close if score >= rules.get("maybe_at_least", rules["person_at_least"]) else []
    return None, score, [{"id": p["person"], "name": p["name"]} for p in maybe]


def attribute(vector, prints, rules=None) -> dict:
    """Native Rust speaker attribution returning structured receipt:
    `{decision, admitted, speaker_id, speaker_name, is_me, score, threshold, margin, recoverable, reason, room_policy, candidates}`."""
    merged = {**VOICE_RULES, **(rules or {})}
    clean_prints = [
        {
            "person": str(p.get("person") or slug(p.get("name") or "person")),
            "name": str(p.get("name") or p.get("person") or "Person"),
            "me": bool(p.get("me")),
            "samples": [list(s) for s in (p.get("samples") or [])],
            **({"enrolled_samples_count": int(p["enrolled_samples_count"])} if "enrolled_samples_count" in p else {}),
        }
        for p in (prints or [])
        if isinstance(p, dict)
    ]
    res = _rust_json_call(
        "speaker_attribution_attribute_json",
        "attribute",
        {
            "vector": None if vector is None else [float(x) for x in vector],
            "prints": clean_prints,
            "rules": merged,
        },
    )
    if res is not None:
        return res
    # Pure fallback only if native Rust binary/cdylib is not yet compiled on this host.
    if vector is None:
        return {
            "decision": "short",
            "admitted": False,
            "speaker_id": None,
            "speaker_name": None,
            "is_me": False,
            "score": None,
            "threshold": round(float(merged["person_at_least"]), 4),
            "margin": None,
            "recoverable": False,
            "reason": "too_short",
            "room_policy": str(merged.get("room_policy") or "owner_only"),
            "candidates": [],
        }
    who, score, unsure = best_of(vector, prints, merged)
    if who is not None:
        decision = (
            "me"
            if who["me"]
            else ("enrolled" if merged.get("room_policy") in ("enrolled_people", "anyone") else "other")
        )
        return {
            "decision": decision,
            "admitted": decision in ("me", "enrolled"),
            "speaker_id": who["id"],
            "speaker_name": who["name"],
            "is_me": bool(who["me"]),
            "score": round(float(score), 4),
            "threshold": round(float(merged["person_at_least"]), 4),
            "margin": None,
            "recoverable": False,
            "reason": "matched_owner" if who["me"] else "other_enrolled_person",
            "room_policy": str(merged.get("room_policy") or "owner_only"),
            "candidates": [{"id": who["id"], "name": who["name"], "score": round(float(score), 4)}],
        }
    decision = "unsure" if unsure else "other"
    return {
        "decision": decision,
        "admitted": False,
        "speaker_id": None,
        "speaker_name": None,
        "is_me": False,
        "score": round(float(score), 4),
        "threshold": round(float(merged["person_at_least"]), 4),
        "margin": None,
        "recoverable": True,
        "reason": "below_threshold_maybe" if unsure else "below_threshold",
        "room_policy": str(merged.get("room_policy") or "owner_only"),
        "candidates": [{"id": c["id"], "name": c["name"], "score": round(float(score), 4)} for c in unsure],
    }


def scrub_poisoned_adapted(samples, enrolled_samples_count: int, adapt_guard_floor: float | None = None) -> dict:
    """Scrub rolling adapted vectors below `adapt_guard_floor` via native Rust `speaker-attribution`."""
    floor = float(VOICE_RULES.get("adapt_guard_floor", 0.50) if adapt_guard_floor is None else adapt_guard_floor)
    res = _rust_json_call(
        "speaker_attribution_scrub_json",
        "scrub",
        {
            "samples": [list(s) for s in (samples or [])],
            "enrolled_samples_count": int(enrolled_samples_count),
            "adapt_guard_floor": floor,
        },
    )
    if res is not None:
        return res
    raise RuntimeError(f"native Rust speaker-attribution not built at {_RUST_DIR}")


def check_adapt_guard(
    candidate,
    enrolled_samples,
    all_owner_samples,
    other_samples,
    *,
    provenance: str = "push_to_talk",
    rules=None,
) -> dict:
    """Provenance-guarded adaptation gate via native Rust `speaker-attribution`."""
    merged = {**VOICE_RULES, **(rules or {})}
    res = _rust_json_call(
        "speaker_attribution_adapt_guard_json",
        "adapt-guard",
        {
            "candidate": [float(x) for x in candidate],
            "enrolled_samples": [list(s) for s in (enrolled_samples or [])],
            "all_owner_samples": [list(s) for s in (all_owner_samples or [])],
            "other_samples": [list(s) for s in (other_samples or [])],
            "provenance": str(provenance or ""),
            "rules": merged,
        },
    )
    if res is not None:
        return res
    raise RuntimeError(f"native Rust speaker-attribution not built at {_RUST_DIR}")


def judge_me(vector, prints, rules=None):
    """Whether one line's voice is admitted under the active room policy ("me", "enrolled", "open", "other", "unsure", "short")."""
    return attribute(vector, prints, rules=rules)["decision"]


def pooled(vectors, weights):
    total = [0.0] * len(vectors[0])
    for vector, weight in zip(vectors, weights):
        for at, x in enumerate(vector):
            total[at] += x * weight
    return unit(total)


def groups_of(vectors, at_least):
    """Stretches of one recording that sound like one voice, grouped before any is named, so a voice is judged on all
    it said in the recording rather than on one short stretch."""
    groups = []
    for index, vector in enumerate(vectors):
        best, best_score = None, -1.0
        for group in groups:
            value = alike(vector, group["mean"])
            if value > best_score:
                best, best_score = group, value
        if best is not None and best_score >= at_least:
            best["members"].append(index)
            best["mean"] = unit([sum(vectors[at][i] for at in best["members"]) for i in range(len(vector))])
        else:
            groups.append({"members": [index], "mean": vector})
    return groups


def join_voice(voice, vector, seconds):
    """Adds speech to a session voice: its numbers are a running mean weighted by seconds heard."""
    heard = voice.get("seconds", 1.0)
    voice["mean"] = pooled([voice["mean"], vector], [heard, seconds])
    voice["seconds"] = heard + seconds
    voice["count"] = voice.get("count", 1) + 1


def merge_alike(session, at_least):
    """Two session voices that have become as alike as one voice are one voice: the older keeps its id and lists the
    other in `also`, so turns already kept under either label can be named together later."""
    merged = True
    while merged:
        merged = False
        voices = session["unknown"]
        for first in range(len(voices)):
            for second in range(first + 1, len(voices)):
                if alike(voices[first]["mean"], voices[second]["mean"]) >= at_least:
                    keep, gone = voices[first], voices.pop(second)
                    join_voice(keep, gone["mean"], gone.get("seconds", 1.0))
                    keep["also"] = keep.get("also", []) + [gone["id"]] + gone.get("also", [])
                    merged = True
                    break
            if merged:
                break


def voice_of(session, voice_id):
    """The session voice an id names: itself, or the voice it was merged into (its `also`)."""
    return next((v for v in session["unknown"] if v["id"] == voice_id or voice_id in v.get("also", [])), None)


def name_spans(spans, vectors, prints, session=None, rules=None):
    """Names the voice of each span of one recording.

    spans    [{ start, end }] seconds, in order; vectors[i] is the voice vector measured for spans[i], or None when it
             could not be measured (too short, no speech).
    prints   the person's voice-print record values.
    session  { unknown: [{ id, mean, seconds, count, also? }], made } the unknown voices already heard in this listening,
             so voice-3 stays voice-3 from one recording to the next.
    Returns (answers, session): answers[i] = { start, end, who, score, voice, unsure } where `who` is { id, name, me } or
    None, and `voice` is the person's id or the session's unknown-voice label."""
    rules = {**VOICE_RULES, **(rules or {})}
    session = {"unknown": [dict(v) for v in (session or {}).get("unknown", [])], "made": (session or {}).get("made")}
    if session["made"] is None:
        session["made"] = len(session["unknown"])
    answers = [
        {"start": float(s["start"]), "end": float(s["end"]), "who": None, "score": None, "voice": None, "unsure": []}
        for s in spans
    ]
    measured = [
        at
        for at, vector in enumerate(vectors)
        if vector is not None and answers[at]["end"] - answers[at]["start"] >= rules["shortest_seconds"]
    ]

    def seconds_of(at):
        return answers[at]["end"] - answers[at]["start"]

    for group in groups_of([vectors[at] for at in measured], rules["same_in_piece_at_least"]):
        members = [measured[at] for at in group["members"]]
        seconds = sum(seconds_of(at) for at in members)
        vector = pooled([vectors[at] for at in members], [seconds_of(at) for at in members])
        who, score, unsure = best_of(vector, prints, rules)
        if who:
            for at in members:
                answers[at].update(who=who, score=round(score, 3), voice=who["id"], unsure=[])
            continue
        best, best_score = None, -1.0
        for voice in session["unknown"]:
            value = alike(vector, voice["mean"])
            if value > best_score:
                best, best_score = voice, value
        if best is not None and best_score >= rules["same_unknown_at_least"]:
            join_voice(best, vector, seconds)
        elif seconds >= rules["new_voice_shortest_seconds"]:
            session["made"] += 1
            best = {"id": f"voice-{session['made']}", "mean": vector, "count": 1, "seconds": seconds}
            session["unknown"].append(best)
        elif best is None or best_score < rules["maybe_at_least"]:
            continue
        for at in members:
            answers[at].update(score=round(score, 3), voice=best["id"], unsure=unsure)
    merge_alike(session, rules["same_unknown_at_least"])
    for answer in answers:
        if answer["voice"] and not answer["who"]:
            answer["voice"] = voice_of(session, answer["voice"])["id"]
    # A stretch too short to measure takes the voice of the nearest measured stretch before it, else after it.
    for index, answer in enumerate(answers):
        if answer["voice"] is None:
            order = list(range(index - 1, -1, -1)) + list(range(index + 1, len(answers)))
            near = next(
                (answers[at] for at in order if answers[at]["voice"] and answers[at]["score"] is not None), None
            )
            if near:
                answer.update(who=near["who"], voice=near["voice"], unsure=near["unsure"])
    return answers, session


def speaker_label(answer, words=None):
    """Who a stretch is from in words: the person's name; when it could be more than one person, all of them; else the
    unknown voice's label. `words` overrides the default phrases."""
    words = {**WORDS, **(words or {})}
    if answer.get("who"):
        return answer["who"]["name"]
    names = [p["name"] for p in answer.get("unsure") or []]
    if names:
        listed = names[0] if len(names) == 1 else f"{', '.join(names[:-1])} {words['or']} {names[-1]}"
        return words["unsure"].replace("{names}", listed)
    return words["unknown"].replace("{voice}", answer.get("voice") or "")


def speakers_of(segments, answers, join_within_seconds=2.0, words=None):
    """Transcript segments ([{ start, end, text }], seconds) with the answer for each span, as turns: consecutive
    segments of the same voice with at most `join_within_seconds` between them are one turn. A turn is as sure of its
    voice as its least sure segment. Returns [{ start, end, who, person, me, voice, score, unsure?, text }]; `person` is the
    enrolled person's id when one is named, else None, so a caller keeps who it was without reading the label."""
    turns = []
    for segment, answer in zip(segments, answers):
        entry = {
            "start": float(segment["start"]),
            "end": float(segment["end"]),
            "text": str(segment.get("text", "")).strip(),
            "voice": answer["voice"],
            "who": answer["who"],
            "score": answer["score"],
            "unsure": answer["unsure"],
        }
        last = turns[-1] if turns else None
        if last and last["voice"] == entry["voice"] and entry["start"] - last["end"] <= join_within_seconds:
            last["end"] = entry["end"]
            last["text"] = f"{last['text']} {entry['text']}".strip()
            last["score"] = (
                min(last["score"], entry["score"]) if last["score"] is not None and entry["score"] is not None else None
            )
        else:
            turns.append(entry)
    return [
        {
            "start": t["start"],
            "end": t["end"],
            "who": speaker_label(t, words),
            "person": t["who"]["id"] if t["who"] else None,
            "me": bool(t["who"] and t["who"]["me"]),
            "voice": t["voice"],
            "score": t["score"],
            **({"unsure": [p["name"] for p in t["unsure"]]} if t["unsure"] else {}),
            "text": t["text"],
        }
        for t in turns
    ]


def appearance_facts(result, made_by_run, at=None, models=None):
    """The facts.who_is_in_this of a recording's row, from who-in-recording.py's answer. One builder, so the backfill and the
    video step that reads each new recording write the same facts. `names` holds each enrolled person who was named (by voice
    or by a facing face) once, then "Someone" once when any voice or face was found that no enrolled person was named for (an unknown
    one, an unsure match, a face turned away): an unsure match or a turned-away face is never a name, and it is never the owner, so
    owner_present is false unless the owner was named. `owner_present` is true when an enrolled person marked me is among them. `scores` is each name's
    best score, `basis` says whether voice, face or both named them. No print's numbers are in it."""
    people, best, basis = {}, {}, {}
    for turn in result.get("turns") or []:
        if turn.get("person"):
            people.setdefault(turn["person"], {"name": turn["who"], "me": bool(turn.get("me"))})
            if turn.get("score") is not None:
                best[turn["person"]] = max(best.get(turn["person"], -1.0), turn["score"])
            basis.setdefault(turn["person"], set()).add("voice")
    for frame in result.get("face_keyframes") or []:
        for face in frame.get("faces") or []:
            if face.get("person"):
                people.setdefault(face["person"], {"name": face["who"], "me": bool(face.get("me"))})
                if face.get("score") is not None:
                    best[face["person"]] = max(best.get(face["person"], -1.0), face["score"])
                basis.setdefault(face["person"], set()).add("face")
    named = [
        {
            "name": row["name"],
            "person": person,
            "me": row["me"],
            "best_score": round(best[person], 3) if person in best else None,
            "basis": sorted(basis[person]),
        }
        for person, row in people.items()
    ]
    someone = any(not t.get("person") and t.get("voice") for t in result.get("turns") or []) or any(
        not f.get("person") for k in result.get("face_keyframes") or [] for f in k.get("faces") or []
    )
    facts = {
        "names": [p["name"] for p in named] + (["Someone"] if someone else []),
        "owner_present": any(p["me"] for p in named),
        "scores": {p["name"]: p["best_score"] for p in named},
        "basis": sorted({b for p in named for b in p["basis"]}),
        "people": result.get("people") or [],
        "face_keyframes": result.get("face_keyframes") or [],
        "turns": result.get("turns") or [],
        "coverage": result.get("coverage") or {},
        "made_by_run": made_by_run,
    }
    if models:
        facts["models"] = models
    if at:
        facts["at"] = at
    return facts


def facing(landmarks, rules=None):
    """True when the face looks at the camera, from its five landmarks (two eyes, nose, two mouth corners; ten numbers).
    A face turned down, up or away answers False: its print is not trustworthy, so it is named nobody. Measured on a phone
    clip of the owner: facing faces gave eye-to-mouth height 0.97-1.5 eye widths, nose 0.46-0.56 of the way down, nose
    off-centre under 0.5 eye widths; the other faces of the clip, at angles, fell outside all three."""
    rules = {**FACE_RULES, **(rules or {})}
    if landmarks is None or len(landmarks) < 10:
        return False
    (lx, ly), (rx, ry), (nx, ny), (ax, ay), (bx, by) = [
        (float(landmarks[i]), float(landmarks[i + 1])) for i in range(0, 10, 2)
    ]
    wx, wy = rx - lx, ry - ly
    width = (wx * wx + wy * wy) ** 0.5
    if width <= 0:
        return False
    ux, uy = wx / width, wy / width
    vx, vy = -uy, ux
    ex, ey = (lx + rx) / 2, (ly + ry) / 2
    height = ((ax + bx) / 2 - ex) * vx + ((ay + by) / 2 - ey) * vy
    if height <= 0:
        return False
    nose = ((nx - ex) * vx + (ny - ey) * vy) / height
    side = ((nx - lx) * ux + (ny - ly) * uy) / width - 0.5
    lo, hi = rules["face_height_between"]
    nlo, nhi = rules["nose_between"]
    return lo <= height / width <= hi and nlo <= nose <= nhi and abs(side) <= rules["turned_at_most"]


def name_faces(vectors, prints, rules=None):
    """For each face vector (or None), { who, score, unsure }: the same naming rule as voices over the face prints."""
    rules = {**FACE_RULES, **(rules or {})}
    out = []
    for vector in vectors:
        who, score, unsure = best_of(vector, prints, rules) if vector is not None else (None, None, [])
        out.append({"who": who, "score": round(score, 3) if score is not None else None, "unsure": unsure})
    return out


def heard_voice_as_sample(session, voice_id):
    """What enrolling an unknown voice heard in a listening takes: its numbers, and every label it was heard under."""
    voice = voice_of(session or {"unknown": []}, voice_id)
    if voice is None:
        raise Refused(f"No voice {voice_id} was heard in that listening.")
    return voice["mean"], [voice["id"], *voice.get("also", [])]
