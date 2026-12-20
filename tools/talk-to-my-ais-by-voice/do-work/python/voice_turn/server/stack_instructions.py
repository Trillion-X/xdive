"""DATA-driven stack instructions and skills progressive-disclosure loader.

Zero hardcoded repository paths. Sources are configured via DATA JSON, typed Config
(`instruction_files`, `skill_roots`), environment variables (`XDIVE_INSTRUCTION_FILES`,
`XDIVE_SKILL_ROOTS`, `XDIVE_STACK_INSTRUCTIONS_CONFIG`), or opt-in workspace discovery
(`<workspace>/AGENTS.md` and `<workspace>/.agents/skills`).

Progressive disclosure:
  - `index()` / `prompt_summary()` builds a compact index (`name` + 1-line `description` + `path`)
    so coordinator prompts stay tiny instead of dumping every instruction and skill file upfront.
  - `read_instructions(path)` and `read_skill(name)` load full text on demand using an mtime+size
    cache, restricted strictly to configured/discovered roots.
"""

from __future__ import annotations

import json
import os
import re
from pathlib import Path
from typing import Any, Sequence

_FRONTMATTER_RE = re.compile(r"\A---\s*\r?\n(.*?)\r?\n---\s*(?:\r?\n|\Z)", re.DOTALL)
_DEFAULT_MAX_FILE_BYTES = 512 * 1024  # 512 KiB safety ceiling per file


def _parse_path_list(raw: Any) -> list[str]:
    """Parse a list of paths from a Python list, JSON list string, or comma/pathsep-separated string."""
    if raw is None:
        return []
    if isinstance(raw, (list, tuple, set)):
        return [str(item).strip() for item in raw if str(item or "").strip()]
    if isinstance(raw, str):
        text = raw.strip()
        if not text:
            return []
        if text.startswith("["):
            try:
                parsed = json.loads(text)
                if isinstance(parsed, list):
                    return [str(item).strip() for item in parsed if str(item or "").strip()]
            except ValueError:
                pass
        # Support comma-separated (config._coerce convention) and os.pathsep (PATH-style)
        sep = "," if "," in text else os.pathsep
        return [part.strip() for part in text.split(sep) if part.strip()]
    return []


def _parse_frontmatter(text: str) -> tuple[dict[str, str], str]:
    """Parse simple YAML frontmatter (`name`, `description`, etc.) without external deps."""
    m = _FRONTMATTER_RE.match(text)
    if not m:
        return {}, text
    meta: dict[str, str] = {}
    body = text[m.end() :]
    lines = m.group(1).splitlines()
    i = 0
    while i < len(lines):
        raw_line = lines[i]
        stripped = raw_line.strip()
        i += 1
        if not stripped or stripped.startswith("#") or ":" not in raw_line:
            continue
        key, _, rest = raw_line.partition(":")
        k = key.strip().lower()
        val = rest.strip()
        if val in (">", "|", ">-", "|-"):
            folded: list[str] = []
            while i < len(lines) and (lines[i].startswith(" ") or lines[i].startswith("\t") or not lines[i].strip()):
                part = lines[i].strip()
                if part:
                    folded.append(part)
                i += 1
            val = " ".join(folded)
        else:
            if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
                val = val[1:-1]
            # Handle indented continuation lines for folded scalar values
            while i < len(lines) and (lines[i].startswith("  ") or lines[i].startswith("\t")):
                cont = lines[i].strip()
                if not cont or ":" in cont.split(" ", 1)[0]:
                    break
                val = (val + " " + cont).strip()
                i += 1
        if k:
            meta[k] = val
    return meta, body


def _first_description_line(text: str, *, limit: int = 160) -> str:
    """Extract a concise 1-line summary from markdown body text."""
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("<!--") or line.startswith("---"):
            continue
        line = re.sub(r"^#+\s*", "", line).strip()
        if not line:
            continue
        collapsed = " ".join(line.split())
        if len(collapsed) > limit:
            return collapsed[: limit - 1].rstrip() + "…"
        return collapsed
    return ""


class _MtimeTextCache:
    """Simple mtime + byte-size validated UTF-8 file cache."""

    def __init__(self, max_bytes: int = _DEFAULT_MAX_FILE_BYTES) -> None:
        self.max_bytes = max(1024, int(max_bytes))
        self._entries: dict[str, tuple[int, int, str]] = {}
        self.hits = 0
        self.misses = 0

    def read(self, path: Path) -> tuple[str, bool]:
        """Return `(content, was_cached)`. Automatically refreshes when mtime_ns or size changes."""
        resolved = path.resolve()
        key = str(resolved)
        st = resolved.stat()
        if st.st_size > self.max_bytes:
            raise ValueError(f"file exceeds max size ({st.st_size} > {self.max_bytes} bytes): {resolved.name}")
        cached = self._entries.get(key)
        if cached is not None and cached[0] == st.st_mtime_ns and cached[1] == st.st_size:
            self.hits += 1
            return cached[2], True
        self.misses += 1
        text = resolved.read_text(encoding="utf-8", errors="replace")
        self._entries[key] = (st.st_mtime_ns, st.st_size, text)
        return text, False

    def clear(self) -> None:
        self._entries.clear()


class StackInstructionsLoader:
    """Progressive-disclosure loader for DATA-configured instruction files and skill roots."""

    def __init__(
        self,
        *,
        cfg: Any = None,
        instruction_files: Sequence[str | Path] | None = None,
        skill_roots: Sequence[str | Path] | None = None,
        workspace_root: str | Path | None = None,
        discover_workspace: bool = False,
        data_config_path: str | Path | None = None,
        data_dir: str | Path | None = None,
        max_file_bytes: int = _DEFAULT_MAX_FILE_BYTES,
    ) -> None:
        self.cfg = cfg
        self.workspace_root = Path(workspace_root).expanduser() if workspace_root is not None else None
        self.discover_workspace = bool(discover_workspace)
        self.data_config_path = Path(data_config_path).expanduser() if data_config_path is not None else None
        self.data_dir = (
            Path(data_dir).expanduser()
            if data_dir is not None
            else (Path(getattr(cfg, "data_dir", "")).expanduser() if cfg is not None and getattr(cfg, "data_dir", "") else None)
        )
        self._explicit_instructions = (
            [str(p) for p in instruction_files] if instruction_files is not None else None
        )
        self._explicit_skill_roots = (
            [str(p) for p in skill_roots] if skill_roots is not None else None
        )
        self._cache = _MtimeTextCache(max_bytes=max_file_bytes)

    def _load_data_file(self) -> dict[str, Any]:
        env_cfg = os.environ.get("XDIVE_STACK_INSTRUCTIONS_CONFIG", "").strip()
        candidates: list[Path] = []
        if self.data_config_path is not None:
            candidates.append(self.data_config_path)
        elif env_cfg:
            candidates.append(Path(env_cfg).expanduser())
        elif self.data_dir is not None:
            candidates.append(self.data_dir / "stack-instructions.json")

        for path in candidates:
            if not path.is_file():
                continue
            try:
                raw, _ = self._cache.read(path)
                parsed = json.loads(raw)
                if isinstance(parsed, dict):
                    return parsed
            except (OSError, ValueError):
                continue
        return {}

    def _resolved_sources(self) -> tuple[list[Path], list[Path]]:
        """Resolve configured + opt-in discovered instruction files and skill roots (deduped)."""
        data = self._load_data_file()
        inst_raw: list[str] = []
        roots_raw: list[str] = []

        if self._explicit_instructions is not None:
            inst_raw.extend(self._explicit_instructions)
        else:
            if self.cfg is not None:
                inst_raw.extend(_parse_path_list(getattr(self.cfg, "instruction_files", None)))
            inst_raw.extend(_parse_path_list(os.environ.get("XDIVE_INSTRUCTION_FILES")))
            inst_raw.extend(_parse_path_list(data.get("instruction_files")))

        if self._explicit_skill_roots is not None:
            roots_raw.extend(self._explicit_skill_roots)
        else:
            if self.cfg is not None:
                roots_raw.extend(_parse_path_list(getattr(self.cfg, "skill_roots", None)))
            roots_raw.extend(_parse_path_list(os.environ.get("XDIVE_SKILL_ROOTS")))
            roots_raw.extend(_parse_path_list(data.get("skill_roots")))

        do_discover = self.discover_workspace or bool(data.get("discover_workspace", False))
        env_discover = os.environ.get("XDIVE_DISCOVER_WORKSPACE_INSTRUCTIONS", "").strip().lower()
        if env_discover in ("1", "true", "yes", "on"):
            do_discover = True

        if do_discover:
            ws = self.workspace_root or Path.cwd()
            agents_md = ws / "AGENTS.md"
            if agents_md.is_file():
                inst_raw.append(str(agents_md))
            agents_skills = ws / ".agents" / "skills"
            if agents_skills.is_dir():
                roots_raw.append(str(agents_skills))

        inst_paths: list[Path] = []
        seen_inst: set[str] = set()
        for raw in inst_raw:
            p = Path(raw).expanduser()
            if not p.is_absolute() and self.workspace_root is not None:
                p = self.workspace_root / p
            try:
                resolved = p.resolve()
            except OSError:
                continue
            if resolved.is_file() and str(resolved) not in seen_inst:
                seen_inst.add(str(resolved))
                inst_paths.append(resolved)

        root_paths: list[Path] = []
        seen_roots: set[str] = set()
        for raw in roots_raw:
            p = Path(raw).expanduser()
            if not p.is_absolute() and self.workspace_root is not None:
                p = self.workspace_root / p
            try:
                resolved = p.resolve()
            except OSError:
                continue
            if resolved.is_dir() and str(resolved) not in seen_roots:
                seen_roots.add(str(resolved))
                root_paths.append(resolved)

        return inst_paths, root_paths

    def _discover_skills(self, roots: Sequence[Path]) -> list[dict[str, Any]]:
        skills: list[dict[str, Any]] = []
        seen_names: set[str] = set()
        for root in roots:
            try:
                entries = sorted(root.iterdir(), key=lambda p: p.name.casefold())
            except OSError:
                continue
            for entry in entries:
                if entry.name.startswith("."):
                    continue
                skill_md: Path | None = None
                fallback_name = entry.stem
                if entry.is_dir():
                    cand = entry / "SKILL.md"
                    if cand.is_file():
                        skill_md = cand
                        fallback_name = entry.name
                elif entry.is_file() and entry.suffix.lower() == ".md":
                    skill_md = entry
                    fallback_name = entry.stem
                if skill_md is None:
                    continue
                try:
                    raw, _ = self._cache.read(skill_md)
                except (OSError, ValueError):
                    continue
                meta, body = _parse_frontmatter(raw)
                name = str(meta.get("name") or fallback_name).strip() or fallback_name
                if name.casefold() in seen_names:
                    continue
                seen_names.add(name.casefold())
                desc = _first_description_line(meta.get("description") or body, limit=160)
                skills.append(
                    {
                        "name": name,
                        "description": desc,
                        "path": str(skill_md.resolve()),
                    }
                )
        return skills

    def index(self) -> dict[str, Any]:
        """Build a compact progressive-disclosure index (`name` + 1-line `description` + `path`)."""
        inst_paths, root_paths = self._resolved_sources()
        inst_entries: list[dict[str, Any]] = []
        for p in inst_paths:
            try:
                raw, _ = self._cache.read(p)
                st = p.stat()
            except (OSError, ValueError):
                continue
            _, body = _parse_frontmatter(raw)
            inst_entries.append(
                {
                    "name": p.name,
                    "description": _first_description_line(body, limit=160),
                    "path": str(p),
                    "bytes": st.st_size,
                }
            )
        skills = self._discover_skills(root_paths)
        return {
            "instruction_files": inst_entries,
            "skills": skills,
        }

    def prompt_summary(self, *, max_skills: int = 80, max_chars: int = 4000) -> str:
        """Render compact coordinator-context summary (metadata only; full text loaded on demand)."""
        idx = self.index()
        inst = idx["instruction_files"]
        skills = idx["skills"]
        if not inst and not skills:
            return ""
        lines: list[str] = []
        if inst:
            lines.append("Available stack instruction files (call read_instructions(path) to load full text):")
            for item in inst:
                desc = f" — {item['description']}" if item.get("description") else ""
                lines.append(f"- {item['name']} ({item['path']}){desc}")
        if skills:
            shown = skills[: max(1, int(max_skills))]
            lines.append("Available skills (call read_skill(name) to load full SKILL.md on demand):")
            for item in shown:
                desc = f" — {item['description']}" if item.get("description") else ""
                lines.append(f"- {item['name']}: {item['path']}{desc}")
            if len(skills) > len(shown):
                lines.append(f"- ... ({len(skills) - len(shown)} more skills available via read_skill)")
        out = "\n".join(lines)
        if len(out) > max_chars:
            out = out[: max_chars - 1].rstrip() + "…"
        return out

    def read_instructions(self, path: str = "") -> dict[str, Any]:
        """Load full instruction file text on demand (mtime-cached, restricted to configured files)."""
        inst_paths, _ = self._resolved_sources()
        if not inst_paths:
            return {"ok": False, "error": "no instruction_files configured", "available": []}

        wanted = str(path or "").strip()
        target: Path | None = None
        if not wanted:
            if len(inst_paths) == 1:
                target = inst_paths[0]
            else:
                return {
                    "ok": False,
                    "error": "multiple instruction files configured; pass path",
                    "available": [str(p) for p in inst_paths],
                }
        else:
            wanted_exp = str(Path(wanted).expanduser())
            try:
                wanted_res = str(Path(wanted).expanduser().resolve())
            except OSError:
                wanted_res = ""
            for p in inst_paths:
                ps = str(p)
                if ps == wanted_res or ps == wanted_exp or p.name.casefold() == wanted.casefold() or ps.endswith("/" + wanted.lstrip("/")):
                    target = p
                    break
            if target is None:
                return {
                    "ok": False,
                    "error": f"instruction file not configured or not allowed: {wanted}",
                    "available": [str(p) for p in inst_paths],
                }

        try:
            content, cached = self._cache.read(target)
        except (OSError, ValueError) as exc:
            return {"ok": False, "error": f"{type(exc).__name__}: {exc}", "path": str(target)}

        return {
            "ok": True,
            "name": target.name,
            "path": str(target),
            "bytes": len(content.encode("utf-8")),
            "cached": cached,
            "content": content,
        }

    def read_skill(self, name: str) -> dict[str, Any]:
        """Load full SKILL.md text for a skill by name on demand (mtime-cached)."""
        wanted = str(name or "").strip()
        if not wanted:
            return {"ok": False, "error": "skill name is required"}
        _, root_paths = self._resolved_sources()
        skills = self._discover_skills(root_paths)
        low = wanted.casefold()
        match = next(
            (
                item
                for item in skills
                if item["name"].casefold() == low
                or Path(item["path"]).parent.name.casefold() == low
                or item["path"] == wanted
            ),
            None,
        )
        if match is None:
            return {
                "ok": False,
                "error": f"skill not found: {wanted}",
                "available": [item["name"] for item in skills[:50]],
            }
        target = Path(match["path"])
        try:
            content, cached = self._cache.read(target)
        except (OSError, ValueError) as exc:
            return {"ok": False, "error": f"{type(exc).__name__}: {exc}", "path": str(target)}

        return {
            "ok": True,
            "name": match["name"],
            "description": match["description"],
            "path": match["path"],
            "bytes": len(content.encode("utf-8")),
            "cached": cached,
            "content": content,
        }

    @property
    def cache_stats(self) -> dict[str, int]:
        return {"hits": self._cache.hits, "misses": self._cache.misses}
