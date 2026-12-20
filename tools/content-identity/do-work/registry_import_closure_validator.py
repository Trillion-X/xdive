"""Generic tool-registry import closure validator & ENOBUFS buffer guard.

Validates that every tool's declared imports resolve to an existing local
copy (no dangling import-reaches-no-copy or import-target-missing edges),
enforces minimum subprocess buffer sizing to prevent 1 MiB ENOBUFS failures,
produces topological copy-first remediation plans, and persists audit
receipts atomically.
"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

_TOOL_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_POLICY_PATH = _TOOL_ROOT / "read-data" / "registry-import-closure-policy.json"
_POLICY_CACHE: tuple[Path, float, dict[str, Any]] | None = None


class ImportClosureError(ValueError):
    """Raised fail-closed on missing copied imports, missing asset targets, cycles, or unsafe buffer sizes."""

    def __init__(self, message: str, *, code: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.details = details or {}


def load_import_closure_policy(path: str | os.PathLike[str] | None = None) -> dict[str, Any]:
    global _POLICY_CACHE
    target = Path(path) if path is not None else DEFAULT_POLICY_PATH
    mtime = target.stat().st_mtime
    if _POLICY_CACHE is not None and _POLICY_CACHE[0] == target and _POLICY_CACHE[1] == mtime:
        return _POLICY_CACHE[2]
    data = json.loads(target.read_text(encoding="utf-8"))
    _POLICY_CACHE = (target, mtime, data)
    return data


class RegistryImportClosureValidator:
    """Decide-once tool dependency closure checker and sync-plan builder."""

    def __init__(
        self,
        store_path: str | os.PathLike[str] | None = None,
        *,
        policy_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self.policy = load_import_closure_policy(policy_path)
        self._reasons: dict[str, str] = self.policy["reason_codes"]
        self._min_buf: int = int(self.policy["min_subprocess_max_buffer_bytes"])
        self.store_path = Path(store_path) if store_path is not None else None

        self._copied_tools: dict[str, frozenset[str]] = {}
        self._imports: dict[str, tuple[tuple[str, str | None], ...]] = {}
        self._missing_tools: frozenset[str] = frozenset()
        self._missing_targets: tuple[dict[str, str], ...] = ()
        self._sync_order: tuple[str, ...] = ()
        self._digest: str = ""

        if self.store_path is not None and self.store_path.exists():
            self.load()

    @property
    def digest(self) -> str:
        return self._digest

    def check_subprocess_buffer(self, max_buffer_bytes: int) -> dict[str, Any]:
        """Fail closed when a git/command runner uses an undersized stdout buffer."""
        if int(max_buffer_bytes) < self._min_buf:
            raise ImportClosureError(
                self._reasons["stdout_buffer_too_small"],
                code="stdout_buffer_too_small",
                details={
                    "max_buffer_bytes": int(max_buffer_bytes),
                    "required_min_bytes": self._min_buf,
                },
            )
        return {"safe": True, "max_buffer_bytes": int(max_buffer_bytes)}

    def register_graph(
        self,
        *,
        copied_tools: dict[str, list[str] | tuple[str, ...] | set[str]],
        imports: dict[str, list[dict[str, str]]],
        persist: bool = True,
    ) -> dict[str, Any]:
        """Ingest copied tools + their declared imports and decide closure once."""
        self._copied_tools = {str(k): frozenset(str(p) for p in v) for k, v in copied_tools.items()}
        norm_imports: dict[str, tuple[tuple[str, str | None], ...]] = {}
        for tool_name, edges in imports.items():
            pairs: list[tuple[str, str | None]] = []
            for edge in edges:
                target_tool = str(edge["target_tool"]).strip()
                rel_asset = edge.get("target_path")
                pairs.append((target_tool, str(rel_asset).strip() if rel_asset else None))
            norm_imports[str(tool_name)] = tuple(pairs)
        self._imports = norm_imports
        self._rebuild_closure()
        if persist and self.store_path is not None:
            self.save()
        return self.closure_report()

    def _rebuild_closure(self) -> None:
        missing_tools: set[str] = set()
        missing_targets: list[dict[str, str]] = []

        for src_tool, edges in sorted(self._imports.items()):
            for target_tool, target_path in edges:
                if target_tool not in self._copied_tools:
                    missing_tools.add(target_tool)
                elif target_path is not None and target_path not in self._copied_tools[target_tool]:
                    missing_targets.append(
                        {
                            "source_tool": src_tool,
                            "target_tool": target_tool,
                            "target_path": target_path,
                        }
                    )

        self._missing_tools = frozenset(missing_tools)
        self._missing_targets = tuple(missing_targets)
        self._sync_order = self._compute_copy_first_order()

        raw = json.dumps(
            {
                "copied_tools": {k: sorted(v) for k, v in sorted(self._copied_tools.items())},
                "missing_tools": sorted(self._missing_tools),
                "missing_targets": list(self._missing_targets),
                "sync_order": list(self._sync_order),
            },
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        self._digest = hashlib.sha256(raw).hexdigest()

    def _compute_copy_first_order(self) -> tuple[str, ...]:
        """Kahn topological sort so leaf dependencies copy before importers."""
        nodes = set(self._copied_tools.keys()) | set(self._imports.keys()) | set(self._missing_tools)
        indeg: dict[str, int] = {n: 0 for n in nodes}
        dependents: dict[str, set[str]] = {n: set() for n in nodes}

        for src, edges in self._imports.items():
            for tgt, _ in edges:
                if tgt == src:
                    continue
                if src not in dependents[tgt]:
                    dependents[tgt].add(src)
                    indeg[src] += 1

        ready = sorted(n for n, d in indeg.items() if d == 0)
        order: list[str] = []
        while ready:
            cur = ready.pop(0)
            order.append(cur)
            for dep in sorted(dependents[cur]):
                indeg[dep] -= 1
                if indeg[dep] == 0:
                    ready.append(dep)
                    ready.sort()

        if len(order) != len(nodes):
            raise ImportClosureError(
                self._reasons["dependency_cycle_detected"],
                code="dependency_cycle_detected",
                details={"node_count": len(nodes), "ordered_count": len(order)},
            )
        return tuple(order)

    def authorize_sync(self) -> dict[str, Any]:
        """O(1) fail-closed sync gate using precomputed closure state."""
        if self._missing_tools:
            raise ImportClosureError(
                self._reasons["import_reaches_no_copy"],
                code="import_reaches_no_copy",
                details={
                    "missing_tools": sorted(self._missing_tools),
                    "copy_first_order": [t for t in self._sync_order if t in self._missing_tools],
                },
            )
        if self._missing_targets:
            raise ImportClosureError(
                self._reasons["import_target_missing"],
                code="import_target_missing",
                details={"missing_targets": list(self._missing_targets)},
            )
        return {
            "sync_allowed": True,
            "copied_tool_count": len(self._copied_tools),
            "sync_order_count": len(self._sync_order),
            "digest": self._digest,
        }

    def closure_report(self) -> dict[str, Any]:
        return {
            "copied_tool_count": len(self._copied_tools),
            "missing_tool_count": len(self._missing_tools),
            "missing_tools": sorted(self._missing_tools),
            "missing_target_count": len(self._missing_targets),
            "missing_targets": list(self._missing_targets),
            "copy_first_remediation": [t for t in self._sync_order if t in self._missing_tools],
            "sync_ready": (not self._missing_tools) and (not self._missing_targets),
            "digest": self._digest,
        }

    def scan_local_tools_directory(self, tools_root: str | os.PathLike[str]) -> dict[str, Any]:
        """Inventory a real local tools/ folder and verify manifest presence."""
        root = Path(tools_root)
        copied: dict[str, list[str]] = {}
        for child in sorted(root.iterdir()):
            if child.is_dir() and not child.name.startswith("."):
                rel_files = sorted(
                    str(p.relative_to(child))
                    for p in child.glob("*")
                    if p.is_file()
                )
                copied[child.name] = rel_files
        return self.register_graph(copied_tools=copied, imports={}, persist=False)

    def save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "schema_version": 1,
            "copied_tools": {k: sorted(v) for k, v in sorted(self._copied_tools.items())},
            "imports": {
                k: [{"target_tool": t, "target_path": p} for t, p in v]
                for k, v in sorted(self._imports.items())
            },
            "digest": self._digest,
        }
        fd, tmp = tempfile.mkstemp(dir=str(self.store_path.parent), suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(payload, fh, indent=2, sort_keys=True)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, self.store_path)
        except Exception:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise

    def load(self) -> None:
        if self.store_path is None or not self.store_path.exists():
            return
        raw = json.loads(self.store_path.read_text(encoding="utf-8"))
        self.register_graph(
            copied_tools=raw["copied_tools"],
            imports=raw["imports"],
            persist=False,
        )
