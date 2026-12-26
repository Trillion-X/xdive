"""Fails when the driver brings an action, an argument or a name of a key that no row knows, on any system:
driver.py <its folder "crates">. With "write" behind it, it writes read-data/keys.json anew. It reads the source, because a
Linux build can't say what the driver does on a Mac or on Windows."""
import fnmatch, json, pathlib, re, sys
here = pathlib.Path(__file__).parent
rows, known = json.loads((here / "../read-data/screen.json").read_text()), json.loads((here / "looked-at.json").read_text())
off = lambda name, rows: any(fnmatch.fnmatchcase(name, row) for row in rows)
new, count = set(), {}
source = lambda file: re.sub(r"\n#\[cfg\(test\)\]\nmod \w+ \{\n.*?\n\}(?=\n)", "", file.read_text(), flags=re.S)
for system in ["linux", "macos", "windows"]:
    for file in pathlib.Path(sys.argv[1], f"platform-{system}/src").rglob("*.rs"):
        text = source(file)
        for tool in re.finditer(r'name: "([a-z_]+)"\s*\.(?:into|to_string|to_owned)\(\)', text):
            schema = re.search(r'"properties"\s*:\s*\{', text[tool.end():])
            action = tool[1]
            if off(action, [row["action"] for row in rows["not_offered"]]): continue
            count[system] = count.get(system, 0) + 1
            if action not in known: new.add(f"{system}: {action}")
            if not schema or re.search(r'name: "[a-z_]+"\s*\.(?:into|to_string|to_owned)\(\)', text[tool.end():tool.end() + schema.start()]): continue
            at, depth, names = tool.end() + schema.end(), 1, []
            while depth:
                if text[at] == '"':
                    end = re.compile(r'"(?:[^"\\]|\\.)*"', re.S).match(text, at).end()
                    if depth == 1 and re.match(r"\s*:", text[end:]): names.append(text[at + 1:end - 1])
                    at = end; continue
                depth += {"{": 1, "[": 1, "}": -1, "]": -1}.get(text[at], 0); at += 1
            new |= {f"{system}: {action} {name}" for name in names if not off(name, rows["no_argument"]) and name not in known.get(action, [])}
print("actions that are offered, by system:", count)

def keys(system):
    """The names the driver takes for a key there, those of one key together. Its tables are functions with arms like "esc" | "escape" => ..."""
    groups = []
    for folder in [f"platform-{system}", "cua-driver-core"]:
        for file in sorted(pathlib.Path(sys.argv[1], folder, "src").rglob("*.rs")):
            text = source(file)
            for table in re.finditer(r"\nfn ((?:canonical|named)_key_\w+|x_key_name|key_(?:name_)?to_\w+|modifier_(?:key\w+|vk|flags|keysym|sets))\(.*?\n}\n", re.sub(r"\n *pub(?:\([^)]*\))? fn ", "\nfn ", text), re.S):
                for arm in re.finditer(r'((?:"(?:[^"\\]|\\.)*"\s*\|\s*)*"(?:[^"\\]|\\.)*")\s*=>\s*(\{\s*if cfg!\(target_os = "macos"\) \{\s*"(\w+)"\s*\} else \{\s*"(\w+)"|"(\w+)")?', table[0]):
                    names = re.findall(r'"((?:[^"\\]|\\.)*)"', arm[1])
                    # What a name is turned into is the same key too, where that is again a name of the driver's.
                    if table[1] in ["canonical_key_name", "x_key_name"]: names.append((arm[3] if system == "macos" else arm[4]) or arm[5] or "")
                    names = {re.sub(r"[ _-]|\\(?=.)", "", name.lower()) for name in names}
                    names = {name for name in names if len(name) > 1}
                    same = [group for group in groups if group & names]
                    groups = [group for group in groups if group not in same] + [names.union(*same)] * bool(names)
    return sorted(" ".join(sorted(group, key=lambda name: (len(name), name))) for group in groups)

found, file = {system: keys(system) for system in ["linux", "macos", "windows"]}, here / "../read-data/keys.json"
if "write" in sys.argv: file.write_text(json.dumps(found, indent=1) + "\n")
if json.loads(file.read_text()) != found or min(map(len, found.values())) < 30: sys.exit(f"the driver's keys are others than in read-data/keys.json: {found}")
if new or min(count.get(system, 0) for system in ["linux", "macos", "windows"]) < 15: sys.exit("nobody has looked at: " + ", ".join(sorted(new)))
