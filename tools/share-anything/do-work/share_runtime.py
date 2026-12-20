"""Canonical runtime for `tools/share-anything`: grants, presets, N x N actor/group/scope rules, share links, and live screen/surface sharing.

Single source of truth for all sharing operations:
- `do-work/share-anything.mjs`, `read-data/share-label.mjs`, `read-data/share-anything.json`:
  actor-agnostic grant creation, BLAKE3 key digests, share links, expiry (`until` / `unused_days`),
  and instant revocation (`op: "stop"` / `op: "end"`).
- `read-data/surface-policies.json`: DATA-driven presets (`view`, `draw`, `control`, or custom rows),
  WebRTC ICE/STUN/TURN/SFU transport policies, and fail-closed ACLs.
- `do-work/signal_server.mjs`, `do-work/surface_room.mjs`, `do-work/surface_coords.py`,
  `do-work/capture_bridge.py`: live WebRTC P2P screen/surface rooms and pixel-locked overlay projection.
"""

from __future__ import annotations

import copy
import json
import os
import shutil
import subprocess
import sys
import urllib.parse
from pathlib import Path
from typing import Any

try:
    from . import capture_bridge, input_router, surface_coords, webrtc_peer
except ImportError:
    _HERE = str(Path(__file__).resolve().parent)
    if _HERE not in sys.path:
        sys.path.insert(0, _HERE)
    import capture_bridge  # type: ignore[no-redef]
    import input_router  # type: ignore[no-redef]
    import surface_coords  # type: ignore[no-redef]
    import webrtc_peer  # type: ignore[no-redef]

TOOL_ROOT = Path(__file__).resolve().parent.parent
SHARE_MJS_PATH = TOOL_ROOT / "do-work" / "share-anything.mjs"
SHARE_LABEL_PATH = TOOL_ROOT / "read-data" / "share-label.mjs"
SIGNAL_SERVER_PATH = TOOL_ROOT / "do-work" / "signal_server.mjs"
SURFACE_POLICIES_PATH = TOOL_ROOT / "read-data" / "surface-policies.json"

_NODE_SEARCH = ("/opt/homebrew/bin", "/usr/local/bin", os.path.expanduser("~/.nvm/versions/node/v25.3.0/bin"))

_SHARE_RUNNER = """
import { readFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { registerHooks } from 'node:module';
import { pathToFileURL } from 'node:url';

const { shareMod, labelMod, pyExe, op, input, thing } = JSON.parse(readFileSync(0, 'utf8'));

// Provide canonical `1f:<blake3>` identity via the pinned `blake3` package when
// `@noble/hashes` is not installed in a standalone checkout or bundled .app.
registerHooks({
  load(url, context, nextLoad) {
    if (url.endsWith('/content-identity/read-data/identity.mjs')) {
      const source = `
        import { execFileSync } from 'node:child_process';
        const PY = ${JSON.stringify(pyExe)};
        export function makeHashCodeHexFromBytes(bytes) {
          const buf = Buffer.from(bytes);
          return execFileSync(PY, ['-c', 'import sys, blake3; sys.stdout.write("1f:" + blake3.blake3(sys.stdin.buffer.read()).hexdigest())'], { input: buf, encoding: 'utf8' });
        }
      `;
      return { format: 'module', shortCircuit: true, source };
    }
    return nextLoad(url, context);
  },
});

const sa = await import(pathToFileURL(shareMod).href);
const sl = await import(pathToFileURL(labelMod).href);
try {
  if (op === 'label') {
    process.stdout.write(JSON.stringify({
      ok: true,
      label: sl.labelOf(thing),
      grant: sl.grantOf(thing),
      reach: sl.reachOf(thing),
    }));
  } else {
    const out = sa.shareAnything(input);
    process.stdout.write(JSON.stringify({ ok: true, result: out }));
  }
} catch (err) {
  process.stdout.write(JSON.stringify({ ok: false, error: String(err?.message ?? err) }));
}
"""


def find_node() -> str:
    path = os.pathsep.join([os.environ.get("PATH", ""), *_NODE_SEARCH])
    found = shutil.which("node", path=path)
    if not found:
        raise RuntimeError("node not found on PATH for canonical share-anything")
    return found


def load_surface_policies(policies_path: Path | None = None) -> dict[str, Any]:
    path = SURFACE_POLICIES_PATH if policies_path is None else Path(policies_path)
    return json.loads(path.read_text(encoding="utf-8"))


def preset_capabilities(preset: str, policies_path: Path | None = None) -> list[str]:
    """Resolve a DATA-defined ACL preset from `surface-policies.json` into capability flags."""
    key = str(preset or "").strip().lower()
    if not key:
        return ["view"]
    try:
        modes = load_surface_policies(policies_path).get("acl_modes") or {}
    except (OSError, json.JSONDecodeError):
        return [key]
    row = modes.get(key)
    if not isinstance(row, dict):
        return [key]
    caps: list[str] = []
    if row.get("can_view_stream", True):
        caps.append("view")
    if row.get("can_draw_own_layer"):
        caps.append("draw")
    if row.get("can_send_cursor"):
        caps.append("cursor")
    if row.get("can_control_host_input"):
        caps.append("control")
    return caps or [key]


def run_share_anything(
    op: str,
    *,
    input_data: dict[str, Any] | None = None,
    thing: dict[str, Any] | None = None,
    tool_root: Path | None = None,
) -> dict[str, Any]:
    root = TOOL_ROOT if tool_root is None else Path(tool_root)
    payload = {
        "shareMod": str((root / "do-work" / "share-anything.mjs").resolve()),
        "labelMod": str((root / "read-data" / "share-label.mjs").resolve()),
        "pyExe": sys.executable,
        "op": op,
        "input": input_data,
        "thing": thing,
    }
    proc = subprocess.run(
        [find_node(), "--input-type=module", "-e", _SHARE_RUNNER],
        input=json.dumps(payload),
        capture_output=True,
        text=True,
        timeout=10,
        check=True,
    )
    out = json.loads(proc.stdout)
    if not out.get("ok"):
        raise ValueError(out.get("error") or f"share-anything {op} refused")
    return out


def share_label_for_target(target_type: str, target_id: str, *, tool_root: Path | None = None) -> dict[str, Any]:
    """Compute canonical `{label, grant, reach}` via `read-data/share-label.mjs`."""
    clean_id = str(target_id).strip().replace("/", ":")
    thing = {"type": str(target_type).strip(), "id": clean_id}
    return run_share_anything("label", thing=thing, tool_root=tool_root)


class ShareAnythingStore:
    """Actor-agnostic grant store executing all share ops through canonical `share-anything.mjs`.

    Supports presets (from `read-data/surface-policies.json`) and custom N x N actor/group/scope
    capabilities. Every actor (human, AI, script, raccoon) is ONE kind of actor identified solely
    by `actor_id`. Raw share keys are returned once and never written to disk: only BLAKE3 digests
    returned in `writes` are persisted.
    """

    def __init__(self, store_path: str | Path | None = None, *, tool_root: Path | None = None) -> None:
        self.store_path = Path(store_path).expanduser() if store_path is not None else None
        self._tool_root = TOOL_ROOT if tool_root is None else Path(tool_root)
        self._records: dict[str, dict[str, Any]] = {}
        self._capabilities: dict[str, dict[str, list[str]]] = {}
        self._load()

    def _load(self) -> None:
        if self.store_path is None or not self.store_path.is_file():
            return
        try:
            raw = json.loads(self.store_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return
        if isinstance(raw, dict):
            self._records = dict(raw.get("records") or {})
            self._capabilities = dict(raw.get("capabilities") or {})

    def _save(self) -> None:
        if self.store_path is None:
            return
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.store_path.with_suffix(self.store_path.suffix + ".tmp")
        tmp.write_text(
            json.dumps({"records": self._records, "capabilities": self._capabilities}, indent=2) + "\n",
            encoding="utf-8",
        )
        os.replace(tmp, self.store_path)

    def _apply_writes(self, writes: list[dict[str, Any]]) -> None:
        for w in writes:
            addr = str(w["address"])
            val = w.get("value")
            if val is None:
                self._records.pop(addr, None)
                self._capabilities.pop(addr, None)
            else:
                self._records[addr] = copy.deepcopy(val)
        self._save()

    def grant(
        self,
        *,
        target_type: str,
        target_id: str,
        actor_ids: list[str] | None = None,
        group_ids: list[str] | None = None,
        preset: str | None = None,
        capabilities: list[str] | None = None,
        actor_capabilities: dict[str, list[str]] | None = None,
        title: str | None = None,
        until: str | None = None,
        link: bool = False,
        can: list[str] | None = None,
        tools: list[str] | None = None,
        now: str | None = None,
    ) -> dict[str, Any]:
        """Grant sharing access for any target scope via canonical `share-anything.mjs`."""
        clean_id = str(target_id).strip().replace("/", ":")
        thing = {"type": str(target_type).strip(), "id": clean_id}
        meta = share_label_for_target(thing["type"], thing["id"], tool_root=self._tool_root)
        grant_addr = meta["grant"]
        kept = self._records.get(grant_addr)

        principals: list[str] = []
        for raw_id in [*(actor_ids or []), *(group_ids or [])]:
            pid = str(raw_id).strip()
            if pid and pid not in principals:
                principals.append(pid)

        req: dict[str, Any] = {
            "op": "share",
            "grant": grant_addr,
            "thing": thing,
            "with": principals,
            "stored": {"kept": kept},
        }
        if title:
            req["title"] = title
        if until is not None:
            req["until"] = until
        if link:
            req["link"] = True
        if can is not None:
            req["can"] = list(can)
        if tools is not None:
            req["tools"] = list(tools)
        if now is not None:
            req["now"] = now

        res = run_share_anything("run", input_data=req, tool_root=self._tool_root)["result"]
        self._apply_writes(res.get("writes") or [])

        caps_map = self._capabilities.setdefault(grant_addr, {})
        if capabilities is not None:
            default_caps = [str(c) for c in capabilities]
        elif preset:
            default_caps = preset_capabilities(preset, self._tool_root / "read-data" / "surface-policies.json")
        else:
            default_caps = ["view"]
        for actor in principals:
            caps_map[actor] = [str(c) for c in (actor_capabilities or {}).get(actor, default_caps)]
        if link:
            caps_map["link"] = default_caps
        self._save()

        return {
            **res,
            "target": thing,
            "actor_capabilities": copy.deepcopy(caps_map),
        }

    def access(self, *, grant: str, can: list[str] | None = None, now: str | None = None) -> dict[str, Any]:
        """Inspect active grant access state via canonical `share-anything` `op: "access"`."""
        kept = self._records.get(grant)
        req: dict[str, Any] = {"op": "access", "grant": grant, "stored": {"kept": kept}}
        if can is not None:
            req["can"] = list(can)
        if now is not None:
            req["now"] = now
        res = run_share_anything("run", input_data=req, tool_root=self._tool_root)["result"]
        res["actor_capabilities"] = copy.deepcopy(self._capabilities.get(grant, {}))
        return res

    def revoke(
        self,
        *,
        grant: str,
        actor_id: str | None = None,
        op: str = "end",
        can: list[str] | None = None,
        until: str | None = None,
        unused_days: int | None = None,
        now: str | None = None,
    ) -> dict[str, Any]:
        """Revoke or end a share grant instantaneously via canonical `share-anything`."""
        kept = self._records.get(grant)
        is_run = can == ["run"] or (isinstance(kept, dict) and "grant" in kept and "tools" in (kept.get("grant") or {}))
        if op == "end" and is_run and (until is not None or unused_days is not None):
            req: dict[str, Any] = {
                "op": "end",
                "grant": grant,
                "can": ["run"],
                "stored": {"kept": kept},
            }
            if until is not None:
                req["until"] = until
            if unused_days is not None:
                req["unused_days"] = unused_days
            if now is not None:
                req["now"] = now
            res = run_share_anything("run", input_data=req, tool_root=self._tool_root)["result"]
            self._apply_writes(res.get("writes") or [])
            return res

        req = {"op": "stop", "grant": grant, "stored": {"kept": kept}}
        if is_run:
            req["can"] = ["run"]
        if actor_id is not None:
            req["principal"] = str(actor_id).strip()
        if now is not None:
            req["now"] = now
        res = run_share_anything("run", input_data=req, tool_root=self._tool_root)["result"]
        self._apply_writes(res.get("writes") or [])
        if actor_id is None:
            self._capabilities.pop(grant, None)
        elif grant in self._capabilities:
            self._capabilities[grant].pop(str(actor_id).strip(), None)
        self._save()
        return res

    def list_grants(self, *, now: str | None = None) -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        for grant_addr in sorted(self._records):
            kept = self._records[grant_addr]
            is_run = isinstance(kept, dict) and "grant" in kept and "tools" in (kept.get("grant") or {})
            out.append(self.access(grant=grant_addr, can=["run"] if is_run else None, now=now))
        return out


class SharedSurfaceSession:
    """Manages one active WebRTC P2P shared-surface room + canonical `share-anything` grants."""

    def __init__(self, *, grants_store_path: str | Path | None = None, tool_root: Path | None = None) -> None:
        self._tool_root = TOOL_ROOT if tool_root is None else Path(tool_root)
        self._proc: subprocess.Popen[str] | None = None
        self.signal_url: str | None = None
        self.room_id: str | None = None
        self.host_token: str | None = None
        self.host_url: str | None = None
        self.invites: dict[str, dict[str, Any]] = {}
        self.translator: Any | None = None
        self.grants = ShareAnythingStore(grants_store_path, tool_root=self._tool_root)
        self.input_router = input_router.InteractiveInputRouter(grant_store=self.grants)
        self.tiles = webrtc_peer.SurfaceTileRegistry()

    def grant_access(self, req: dict[str, Any]) -> dict[str, Any]:
        target_type = str(req.get("target_type") or req.get("scope") or "screen").strip()
        target_id = str(req.get("target_id") or req.get("surface_id") or self.room_id or "primary").strip()
        actors = req.get("actor_ids")
        if actors is None and req.get("actor_id"):
            actors = [str(req["actor_id"])]
        return self.grants.grant(
            target_type=target_type,
            target_id=target_id,
            actor_ids=list(actors or []),
            group_ids=list(req.get("group_ids") or []),
            preset=req.get("preset"),
            capabilities=req.get("capabilities"),
            actor_capabilities=req.get("actor_capabilities"),
            title=req.get("title"),
            until=req.get("until"),
            link=bool(req.get("link", False)),
            can=req.get("can"),
            tools=req.get("tools"),
            now=req.get("now"),
        )

    def revoke_access(self, req: dict[str, Any]) -> dict[str, Any]:
        grant_addr = req.get("grant")
        if not grant_addr:
            meta = share_label_for_target(
                str(req.get("target_type") or req.get("scope") or "screen"),
                str(req.get("target_id") or req.get("surface_id") or self.room_id or "primary"),
                tool_root=self._tool_root,
            )
            grant_addr = meta["grant"]
        return self.grants.revoke(
            grant=str(grant_addr),
            actor_id=req.get("actor_id"),
            op=str(req.get("op") or "end"),
            can=req.get("can"),
            until=req.get("until"),
            unused_days=req.get("unused_days"),
            now=req.get("now"),
        )

    def share(self, req: dict[str, Any]) -> dict[str, Any]:
        host_actor = str(req.get("host_actor") or "host").strip() or "host"
        peer_actor = str(req.get("peer_actor") or "peer").strip() or "peer"
        peer_acl = str(req.get("peer_acl") or "draw").strip() or "draw"
        remote_signal_url = req.get("signal_url")

        if remote_signal_url:
            base_url = str(remote_signal_url).rstrip("/")
            created = capture_bridge.http_json(
                f"{base_url}/rooms",
                method="POST",
                payload={
                    "host_actor": host_actor,
                    "host_computer_id": str(req.get("computer_id") or "host-mac"),
                    "invites": [{"actor_id": peer_actor, "acl_mode": peer_acl}],
                },
            )
            self.signal_url = base_url
            self.room_id = created["room_id"]
            self.host_token = created["host_token"]
            self.host_url = created["host_url"]
            self.invites = dict(created.get("invites") or {})
        else:
            self.stop()
            host = str(req.get("host") or "127.0.0.1")
            port = int(req.get("port", 0))
            signal_script = (self._tool_root / "do-work" / "signal_server.mjs").resolve()
            argv = [
                find_node(),
                str(signal_script),
                "--host",
                host,
                "--port",
                str(port),
                "--create-room",
                "--host-actor",
                host_actor,
                "--peer-actor",
                peer_actor,
                "--peer-acl",
                peer_acl,
            ]
            if req.get("public_url"):
                argv.extend(["--public-url", str(req["public_url"])])
            proc = subprocess.Popen(
                argv,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            self._proc = proc
            assert proc.stdout is not None
            lines: list[str] = []
            depth = 0
            for line in proc.stdout:
                lines.append(line)
                depth += line.count("{") - line.count("}")
                if depth == 0 and lines:
                    break
            if not lines:
                err = proc.stderr.read() if proc.stderr else ""
                self.stop()
                raise RuntimeError(f"signal_server.mjs failed to start: {err.strip()}")
            boot = json.loads("".join(lines))
            self.signal_url = str(boot["listening"]["url"]).rstrip("/")
            self.room_id = boot["room_id"]
            self.host_token = boot["host_token"]
            self.host_url = boot["host_url"]
            self.invites = {
                peer_actor: {
                    "token": boot["peer_token"],
                    "acl_mode": peer_acl,
                    "join_url": boot["peer_join_url"],
                }
            }

        assert self.room_id is not None
        self.translator = capture_bridge.OverlayEventTranslator(room_id=self.room_id)
        published: list[dict[str, Any]] = []
        for surf in req.get("surfaces") or []:
            published.append(self.publish_surface(surf))

        grant_res = self.grants.grant(
            target_type=str(req.get("target_type") or "surface-room"),
            target_id=self.room_id,
            actor_ids=[peer_actor],
            capabilities=list(req.get("capabilities") or [peer_acl]),
            title=str(req.get("title") or f"Shared surface {self.room_id}"),
            until=req.get("until"),
        )

        return {
            "ok": True,
            "room_id": self.room_id,
            "signal_url": self.signal_url,
            "host_url": self.host_url,
            "invites": self.invites,
            "surfaces": published,
            "grant": grant_res["grant"],
            "share": grant_res,
        }

    def publish_surface(self, spec: dict[str, Any]) -> dict[str, Any]:
        if not self.signal_url or not self.room_id or not self.host_token or self.translator is None:
            raise ValueError("no active shared surface room; call surface_share first")
        res = capture_bridge.http_json(
            f"{self.signal_url}/rooms/{urllib.parse.quote(self.room_id)}/surfaces",
            method="POST",
            token=self.host_token,
            payload=spec,
        )
        surface = res["surface"]
        self.translator.register_surface(surface)
        grant_addr = share_label_for_target("surface-room", self.room_id, tool_root=self._tool_root)["grant"]
        self.input_router.register_target(
            {
                **surface,
                "provider_id": spec.get("provider_id") or surface.get("kind") or "desktop_independent_window",
                "display_id": spec.get("display_id"),
                "window_id": spec.get("window_id"),
                "pid": spec.get("pid"),
                "room_id": self.room_id,
                "grant_address": grant_addr,
            }
        )
        self.tiles.upsert(
            webrtc_peer.SurfaceTile.from_remote_surface(
                surface,
                room_id=self.room_id,
                signal_url=self.signal_url,
                token=self.host_token,
            )
        )
        return surface

    def join_link(self, req: dict[str, Any]) -> dict[str, Any]:
        if not self.signal_url or not self.room_id or not self.host_token:
            raise ValueError("no active shared surface room; call surface_share first")
        actor_id = str(req.get("actor_id") or req.get("peer_actor") or "").strip()
        if not actor_id:
            raise ValueError("surface_join requires actor_id")
        acl_mode = str(req.get("acl_mode") or "draw")
        payload: dict[str, Any] = {
            "actor_id": actor_id,
            "acl_mode": acl_mode,
        }
        if req.get("allowed_surfaces") is not None:
            payload["allowed_surfaces"] = list(req["allowed_surfaces"])
        if req.get("ttl_seconds") is not None:
            payload["ttl_seconds"] = int(req["ttl_seconds"])
        res = capture_bridge.http_json(
            f"{self.signal_url}/rooms/{urllib.parse.quote(self.room_id)}/invite",
            method="POST",
            token=self.host_token,
            payload=payload,
        )
        self.invites[actor_id] = {
            "token": res["token"],
            "acl_mode": res["claims"]["acl_mode"],
            "join_url": res["join_url"],
        }
        grant_res = self.grants.grant(
            target_type=str(req.get("target_type") or "surface-room"),
            target_id=self.room_id,
            actor_ids=[actor_id],
            capabilities=list(req.get("capabilities") or [acl_mode]),
            until=req.get("until"),
        )
        return {
            "ok": True,
            "room_id": self.room_id,
            "actor_id": actor_id,
            "acl_mode": res["claims"]["acl_mode"],
            "token": res["token"],
            "join_url": res["join_url"],
            "grant": grant_res["grant"],
        }

    def list_state(self) -> dict[str, Any]:
        if not self.room_id or self.translator is None:
            return {"active": False, "room_id": None, "surfaces": [], "invites": {}, "grants": self.grants.list_grants()}
        return {
            "active": True,
            "room_id": self.room_id,
            "signal_url": self.signal_url,
            "host_url": self.host_url,
            "invites": {
                k: {"acl_mode": v.get("acl_mode"), "join_url": v.get("join_url")} for k, v in self.invites.items()
            },
            "surfaces": [
                {
                    "surface_id": s.surface_id,
                    "title": s.title,
                    "kind": s.kind,
                    "acl_mode": s.acl_mode,
                    "owner_actor": s.owner_actor,
                }
                for s in self.translator.surfaces.values()
            ],
            "grants": self.grants.list_grants(),
        }

    def translate_overlay(self, req: dict[str, Any]) -> dict[str, Any]:
        if self.translator is None:
            raise ValueError("no active shared surface room; call surface_share first")
        return self.translator.translate(
            req,
            peer_acl_mode=str(req.get("acl_mode") or "draw"),
            is_owner=bool(req.get("is_owner", False)),
            control_approval=req.get("control_approval"),
        )

    def approve_control(
        self,
        actor_id: str,
        *,
        approved_by: str = "host",
        surface_id: str | None = None,
        ttl_seconds: int = 900,
    ) -> dict[str, Any]:
        rec = self.input_router.approvals.approve(
            actor_id,
            approved_by=approved_by,
            surface_id=surface_id,
            ttl_seconds=ttl_seconds,
        )
        if self.signal_url and self.room_id and self.host_token:
            capture_bridge.http_json(
                f"{self.signal_url}/rooms/{urllib.parse.quote(self.room_id)}/acl",
                method="POST",
                token=self.host_token,
                payload={
                    "actor_id": actor_id,
                    "acl_mode": "control",
                    "approve_control": True,
                    "approval_ttl_seconds": ttl_seconds,
                },
            )
        return rec

    def revoke_control(self, actor_id: str, *, surface_id: str | None = None) -> dict[str, Any]:
        removed = self.input_router.approvals.revoke(actor_id, surface_id=surface_id)
        if self.signal_url and self.room_id and self.host_token:
            capture_bridge.http_json(
                f"{self.signal_url}/rooms/{urllib.parse.quote(self.room_id)}/acl",
                method="POST",
                token=self.host_token,
                payload={"actor_id": actor_id, "approve_control": False},
            )
        return {"ok": True, "actor_id": actor_id, "revoked": removed}

    def route_input(self, req: dict[str, Any], *, dispatch: bool = False) -> dict[str, Any]:
        return self.input_router.route(
            req,
            peer_acl_mode=str(req.get("acl_mode") or "control"),
            is_owner=bool(req.get("is_owner", False)),
            control_approval=req.get("control_approval"),
            dispatch=dispatch,
        )

    def stop(self) -> dict[str, Any]:
        proc = self._proc
        self._proc = None
        if proc is not None:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3.0)
                except subprocess.TimeoutExpired:
                    proc.kill()
            if proc.stdout:
                proc.stdout.close()
            if proc.stderr:
                proc.stderr.close()
        was_active = self.room_id is not None
        if self.room_id is not None:
            try:
                meta = share_label_for_target("surface-room", self.room_id, tool_root=self._tool_root)
                if meta["grant"] in self.grants._records:
                    self.grants.revoke(grant=meta["grant"], op="end")
            except Exception:
                pass
        self.signal_url = None
        self.room_id = None
        self.host_token = None
        self.host_url = None
        self.invites = {}
        self.translator = None
        return {"ok": True, "stopped": was_active}


__all__ = [
    "ShareAnythingStore",
    "SharedSurfaceSession",
    "capture_bridge",
    "find_node",
    "input_router",
    "load_surface_policies",
    "preset_capabilities",
    "run_share_anything",
    "share_label_for_target",
    "surface_coords",
    "webrtc_peer",
]
