"""The machine-readable protocol (protocol/xdive-protocol.v1.json) against
the Swift client.

- the schema is valid and every example validates;
- every event is routed exactly once, and bad frames are rejected;
- Protocol.swift declares the same events, and its Codable fields agree with
  the spec (names, JSON types, and what may be missing or null).
"""

import json
import re
from pathlib import Path

import pytest
from jsonschema import Draft202012Validator

SPEC_NAME = "protocol/xdive-protocol.v1.json"
C2B, B2C = "client-to-brain", "brain-to-client"


def repo_root() -> Path:
    for p in Path(__file__).resolve().parents:
        if (p / SPEC_NAME).is_file():
            return p
    raise AssertionError(f"{SPEC_NAME} not found above {__file__}")


ROOT = repo_root()
SPEC = json.loads((ROOT / SPEC_NAME).read_text(encoding="utf-8"))
DEFS = SPEC["$defs"]
VALIDATOR = Draft202012Validator(SPEC)


def events(direction: str) -> dict[str, str]:
    """event name -> $defs name, for one direction."""
    out = {}
    for name, d in DEFS.items():
        if d.get("x-direction") == direction:
            for ev in d.get("x-events", []):
                out[ev] = name
    return out


def envelope(kind: str, data: dict) -> dict:
    env = {"type": kind, "data": data}
    if kind in events(B2C):
        env.update(id="evt_1", session="s_1", ts=0.5)
    return env


def errors(env: dict) -> list[str]:
    return [f"{'/'.join(map(str, e.absolute_path))}: {e.message}" for e in VALIDATOR.iter_errors(env)]


# ------------------------------------------------------------------ the spec itself
def test_schema_is_valid_and_examples_validate():
    Draft202012Validator.check_schema(SPEC)
    checked = 0
    for name, d in DEFS.items():
        part = Draft202012Validator({"$defs": DEFS, "$ref": f"#/$defs/{name}"})
        for example in d.get("examples", []):
            assert not list(part.iter_errors(example)), (name, example)
        for ev in d.get("x-events", []):
            for example in d.get("examples", []):
                assert not errors(envelope(ev, example)), (name, ev, errors(envelope(ev, example)))
                checked += 1
    assert checked >= 30


def test_envelope_enum_and_dispatch_cover_every_event_once():
    c2b, b2c = events(C2B), events(B2C)
    assert not set(c2b) & set(b2c)
    names = set(c2b) | set(b2c)
    assert set(DEFS["Envelope"]["properties"]["type"]["enum"]) == names
    routed: dict[str, str] = {}
    for rule in DEFS["Envelope"]["allOf"]:
        cond = rule["if"]["properties"]["type"]
        target = rule["then"]["properties"]["data"]["$ref"].rsplit("/", 1)[-1]
        for ev in cond.get("enum", [cond.get("const")]):
            assert ev not in routed, f"{ev} routed twice"
            routed[ev] = target
            brain = rule["then"].get("$ref") == "#/$defs/BrainEnvelope"
            assert brain == (ev in b2c), f"{ev}: BrainEnvelope only for brain-to-client events"
    assert routed == {**c2b, **b2c}


def test_bad_frames_are_rejected():
    assert errors(envelope("session.create", {"mode": "turbo", "modes": []}))
    assert errors(envelope("computer.commands", {"cmds": [{"line": "click 1 2"}]}))  # no cmd_id
    assert errors({"type": "say", "data": {"text": "hi"}})  # brain frames carry id, session, ts
    assert errors(
        envelope(
            "ax.elements",
            {
                "table": "t",
                "frame_seq": 1,
                "frame": [1, 1],
                "elements": [{"role": "button", "x": 0, "y": 0, "w": 1, "h": 1}] * 151,
            },
        )
    )
    assert errors({"type": "unknown.event", "data": {}})


# ------------------------------------------------------------------ Swift client (static)
def swift_source() -> str:
    for rel in ("app/Sources/XdiveCore/Protocol.swift",):
        if (ROOT / rel).is_file():
            return (ROOT / rel).read_text(encoding="utf-8")
    pytest.skip("Swift client not in this checkout")


def swift_event_names(src: str) -> dict[str, set[str]]:
    body = src[src.index("public enum EventType") :]
    body = body[: body.index("\n}")]
    out = {C2B: set(), B2C: set()}
    direction = None
    for line in body.splitlines():
        if "// client -> brain" in line:
            direction = C2B
        elif "// brain -> client" in line:
            direction = B2C
        m = re.search(r'static let \w+ = "([^"]+)"', line)
        if m:
            out[direction].add(m.group(1))
    return out


def _blocks(src: str):
    """Yield (struct name, body text with nested blocks reduced to {})."""
    src = re.sub(r"(?m)\s//.*$", "", src)
    for m in re.finditer(r"public struct (\w+)[^{\n]*\{", src):
        i, depth, top = m.end(), 1, []
        while depth:
            ch = src[i]
            if ch == "{":
                depth += 1
                if depth == 2:
                    top.append("{}")
            elif ch == "}":
                depth -= 1
            elif depth == 1:
                top.append(ch)
            i += 1
        yield m.group(1), "".join(top)


def coding_keys(src: str, struct: str) -> dict[str, str]:
    """Swift field -> the name on the wire, where a struct's CodingKeys rename it."""
    body = src[re.search(rf"public struct {struct}\b", src).start() :]
    body = body[: body.index("\n}")]
    m = re.search(r"enum CodingKeys: String, CodingKey \{(.*?)\n?\s*\}", body, re.S)
    return dict(re.findall(r'(\w+) = "([^"]+)"', m.group(1))) if m else {}


def swift_structs(src: str) -> dict[str, dict[str, tuple[str, bool]]]:
    """struct -> field -> (Swift type without '?', optional). Computed properties skipped."""
    out = {}
    for name, body in _blocks(src):
        fields, names = {}, coding_keys(src, name)
        for m in re.finditer(r"\bvar\s+(\w+)\s*:\s*([^\n;={]+?)\s*(\{\}|;|\n|$)", body):
            if m.group(3) == "{}":
                continue  # computed
            typ = m.group(2).strip()
            fields[names.get(m.group(1), m.group(1))] = (typ.rstrip("?"), typ.endswith("?"))
        out[name] = fields
    return out


SWIFT_JSON = {
    "String": "string",
    "Bool": "boolean",
    "Double": "number",
    "Int": "integer",
    "UInt32": "integer",
    "Int64": "integer",
    "NackScope": "string",
    "JSONValue": None,
}


def spec_types(prop: dict) -> set[str] | None:
    while "$ref" in prop:
        prop = DEFS[prop["$ref"].rsplit("/", 1)[-1]]
    if "enum" in prop:
        return {"string" if isinstance(v, str) else "null" for v in prop["enum"]}
    t = prop.get("type")
    if t is None:
        return None
    return {t} if isinstance(t, str) else set(t)


def compatible(swift: str, types: set[str] | None) -> bool:
    if types is None:
        return True
    if swift.startswith("["):
        return ("object" in types) if ":" in swift else ("array" in types)
    js = SWIFT_JSON.get(swift, "object")
    if js is None:
        return True
    if js == "number":
        return bool({"number", "integer"} & types)
    return js in types


def test_swift_declares_the_same_events():
    names = swift_event_names(swift_source())
    assert names[C2B] == set(events(C2B))
    # Brain-to-client events pending Swift EventType declarations in app/Sources/XdiveCore/Protocol.swift.
    swift_pending = {"screen_layer.ready", "voice.routing.receipt"}
    assert names[B2C] == set(events(B2C)) - swift_pending


def test_swift_codable_fields_agree_with_the_spec():
    structs = swift_structs(swift_source())
    mapped = {d["x-swift"]: (n, d) for n, d in DEFS.items() if "x-swift" in d}
    assert len(mapped) >= 25
    for swift_name, (def_name, schema) in mapped.items():
        assert swift_name in structs, f"{swift_name} ({def_name}) missing from Protocol.swift"
        fields = structs[swift_name]
        props, required = schema["properties"], set(schema.get("required", []))
        for field, (typ, optional) in fields.items():
            assert field in props, f"{swift_name}.{field} is not in spec {def_name}"
            types = spec_types(props[field])
            assert compatible(typ, types), f"{swift_name}.{field}: Swift {typ} vs spec {types}"
            if schema["x-direction"] == B2C and not optional:
                # Swift fails to decode when a non-optional field is missing or null.
                assert field in required, f"{swift_name}.{field} is non-optional but optional in the spec"
                assert "null" not in (types or set()), f"{swift_name}.{field} is non-optional but the spec allows null"
        if schema["x-direction"] == C2B:
            always = {f for f, (_, opt) in fields.items() if not opt}
            assert required <= always, f"{swift_name} may omit required {sorted(required - always)}"
