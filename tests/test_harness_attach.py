"""Tests for V80-23: 1-click harness auto-attach, 1-line call invite, on_call state, installed_harnesses & open-in."""

from __future__ import annotations

import asyncio
import json
import stat
import tomllib
from pathlib import Path

import pytest

from xdive import cli
from xdive.live import LiveActorRegistry, ProcessInfo
from xdive.server import Hub
from xdive.server.harness_attach import (
    MCP_ARGS,
    attach_all_harnesses,
    invite_chat_line,
    invite_chat_payload,
    list_installed_harnesses,
    open_actor_in_harness,
    resolve_mcp_command,
)


class _MemWriter:
    def __init__(self) -> None:
        self.buf = bytearray()
        self.closed = False

    def write(self, data: bytes) -> None:
        self.buf.extend(data)

    async def drain(self) -> None:
        return None

    def close(self) -> None:
        self.closed = True


async def _send_control(hub: Hub, payload: dict) -> dict:
    reader = asyncio.StreamReader()
    reader.feed_data((json.dumps(payload) + "\n").encode("utf-8"))
    reader.feed_eof()
    writer = _MemWriter()
    await hub.control(reader, writer)
    return json.loads(writer.buf.decode("utf-8").strip().splitlines()[-1])


async def _start_present(hub: Hub, payload: dict) -> tuple[asyncio.StreamReader, asyncio.Task, _MemWriter]:
    reader = asyncio.StreamReader()
    reader.feed_data((json.dumps(payload) + "\n").encode("utf-8"))
    writer = _MemWriter()
    task = asyncio.create_task(hub.control(reader, writer))
    for _ in range(100):
        if b"\n" in writer.buf:
            break
        await asyncio.sleep(0.005)
    assert b'"present"' in writer.buf
    return reader, task, writer


def _make_executable(path: Path, content: str = "#!/bin/sh\nexit 0\n") -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(0o755)
    return path


# ------------------------------------------------------------------ 1. MCP Command Resolution


def test_resolve_mcp_command_prefers_bundled_app_python(tmp_path: Path):
    bundled = _make_executable(tmp_path / "xdive.app/Contents/Resources/brain/python/bin/python3")
    cmd, args = resolve_mcp_command(bundled_python=bundled, executable="/usr/bin/python3")
    assert cmd == str(bundled)
    assert args == list(MCP_ARGS)

    missing = tmp_path / "missing/python3"
    cmd2, args2 = resolve_mcp_command(bundled_python=missing, executable="/custom/venv/bin/python")
    assert cmd2 == "/custom/venv/bin/python"
    assert args2 == list(MCP_ARGS)


# ------------------------------------------------------------------ 2. Atomic Merge Across All Harnesses


def test_attach_all_harnesses_merges_atomically_and_is_idempotent(tmp_path: Path):
    fake_py = _make_executable(tmp_path / "bin/python3")
    home = tmp_path / "home"
    home.mkdir()

    # 1. Antigravity (~/.gemini/config/mcp_config.json)
    agy_path = home / ".gemini/config/mcp_config.json"
    agy_path.parent.mkdir(parents=True)
    agy_path.write_text(
        json.dumps({"mcpServers": {"shadcn": {"command": "npx", "args": ["-y", "shadcn@latest", "mcp"]}}}, indent=2),
        encoding="utf-8",
    )

    # 2. Claude Code (~/.claude.json) with unrelated settings + existing servers + 0600 perms
    claude_path = home / ".claude.json"
    claude_path.write_text(
        json.dumps(
            {
                "numStartups": 42,
                "theme": "dark",
                "mcpServers": {"trillion": {"type": "stdio", "command": "node", "args": ["trillion.js"]}},
            },
            indent=2,
        ),
        encoding="utf-8",
    )
    claude_path.chmod(0o600)

    # 3. Codex (~/.codex/config.toml) with comments + existing servers
    codex_path = home / ".codex/config.toml"
    codex_path.parent.mkdir(parents=True)
    codex_path.write_text(
        '# Codex configuration\nmodel = "gpt-5.4"\n\n[mcp_servers.mobbin]\nurl = "https://api.mobbin.com/mcp"\n',
        encoding="utf-8",
    )

    # 4. Cursor (~/.cursor/mcp.json)
    cursor_path = home / ".cursor/mcp.json"
    cursor_path.parent.mkdir(parents=True)
    cursor_path.write_text(
        json.dumps({"mcpServers": {"supabase": {"url": "https://mcp.supabase.com/mcp"}}}, indent=2),
        encoding="utf-8",
    )

    # 5. OpenCode (~/.config/opencode/opencode.json)
    opencode_path = home / ".config/opencode/opencode.json"
    opencode_path.parent.mkdir(parents=True)
    opencode_path.write_text(
        json.dumps({"$schema": "https://opencode.ai/config.json", "instructions": ["AGENTS.md"]}, indent=2),
        encoding="utf-8",
    )

    # 6. Hermes (~/.hermes/config.yaml)
    hermes_path = home / ".hermes/config.yaml"
    hermes_path.parent.mkdir(parents=True)
    hermes_path.write_text(
        "# Hermes config\nmodel: claude\nmcp_servers:\n  other:\n    command: echo\n    args: [hi]\n",
        encoding="utf-8",
    )

    # 7. Pi (~/.pi/agent dir exists)
    (home / ".pi/agent").mkdir(parents=True)

    # Dry run first: nothing written!
    dry = attach_all_harnesses(home=home, bundled_python=fake_py, dry_run=True)
    assert dry["ok"] is True
    assert dry["dry_run"] is True
    assert set(dry["attached"]) == {"antigravity", "claude-code", "codex", "cursor", "opencode", "hermes", "pi"}
    assert "xdive" not in json.loads(agy_path.read_text())["mcpServers"]
    assert not (home / ".pi/agent/mcp.json").exists()

    # Real run: attaches all 7
    first = attach_all_harnesses(home=home, bundled_python=fake_py)
    assert first["ok"] is True
    assert set(first["attached"]) == {"antigravity", "claude-code", "codex", "cursor", "opencode", "hermes", "pi"}
    assert first["already_attached"] == []
    assert first["skipped"] == []

    # Verify Antigravity preserved existing server
    agy_data = json.loads(agy_path.read_text(encoding="utf-8"))
    assert "shadcn" in agy_data["mcpServers"]
    assert agy_data["mcpServers"]["xdive"] == {"command": str(fake_py), "args": list(MCP_ARGS)}

    # Verify Claude Code preserved top-level settings, existing servers, and 0600 permissions
    claude_data = json.loads(claude_path.read_text(encoding="utf-8"))
    assert claude_data["numStartups"] == 42
    assert claude_data["theme"] == "dark"
    assert "trillion" in claude_data["mcpServers"]
    assert claude_data["mcpServers"]["xdive"] == {
        "type": "stdio",
        "command": str(fake_py),
        "args": list(MCP_ARGS),
    }
    assert stat.S_IMODE(claude_path.stat().st_mode) == 0o600

    # Verify Codex preserved comment, top-level key, and mobbin table; valid TOML
    codex_raw = codex_path.read_text(encoding="utf-8")
    assert "# Codex configuration" in codex_raw
    codex_parsed = tomllib.loads(codex_raw)
    assert codex_parsed["model"] == "gpt-5.4"
    assert codex_parsed["mcp_servers"]["mobbin"]["url"] == "https://api.mobbin.com/mcp"
    assert codex_parsed["mcp_servers"]["xdive"] == {"command": str(fake_py), "args": list(MCP_ARGS)}

    # Verify Cursor preserved supabase
    cursor_data = json.loads(cursor_path.read_text(encoding="utf-8"))
    assert "supabase" in cursor_data["mcpServers"]
    assert cursor_data["mcpServers"]["xdive"] == {"command": str(fake_py), "args": list(MCP_ARGS)}

    # Verify OpenCode preserved $schema + instructions and used local mcp format
    opencode_data = json.loads(opencode_path.read_text(encoding="utf-8"))
    assert opencode_data["$schema"] == "https://opencode.ai/config.json"
    assert opencode_data["instructions"] == ["AGENTS.md"]
    assert opencode_data["mcp"]["xdive"] == {
        "type": "local",
        "command": [str(fake_py), *MCP_ARGS],
        "enabled": True,
    }

    # Verify Hermes preserved comments and `other` server
    hermes_raw = hermes_path.read_text(encoding="utf-8")
    assert "# Hermes config" in hermes_raw
    assert "other:" in hermes_raw
    assert "xdive:" in hermes_raw
    assert str(fake_py) in hermes_raw

    # Verify Pi created mcp.json cleanly
    pi_data = json.loads((home / ".pi/agent/mcp.json").read_text(encoding="utf-8"))
    assert pi_data["mcpServers"]["xdive"] == {"command": str(fake_py), "args": list(MCP_ARGS)}

    # Second run: 100% idempotent -> all 7 already_attached!
    second = attach_all_harnesses(home=home, bundled_python=fake_py)
    assert second["ok"] is True
    assert second["attached"] == []
    assert set(second["already_attached"]) == {
        "antigravity",
        "claude-code",
        "codex",
        "cursor",
        "opencode",
        "hermes",
        "pi",
    }
    assert second["skipped"] == []


def test_attach_all_updates_stale_codex_and_skips_missing_or_corrupt(tmp_path: Path):
    fake_py = _make_executable(tmp_path / "bin/python3")
    home = tmp_path / "home"
    home.mkdir()

    # Codex has a stale disabled xdive block + another table after it
    codex_path = home / ".codex/config.toml"
    codex_path.parent.mkdir(parents=True)
    codex_path.write_text(
        '[mcp_servers.xdive]\ncommand = "/old/python"\nargs = ["-m", "old"]\nenabled = false\nstartup_timeout_sec = 30\n\n'
        '[mcp_servers.keep_me]\nurl = "https://example.com/mcp"\n',
        encoding="utf-8",
    )

    # Corrupt Cursor JSON must NEVER be clobbered
    cursor_path = home / ".cursor/mcp.json"
    cursor_path.parent.mkdir(parents=True)
    cursor_path.write_text("{not valid json", encoding="utf-8")

    res = attach_all_harnesses(home=home, bundled_python=fake_py)
    assert res["attached"] == ["codex"]
    assert "cursor" in res["skipped"]
    assert "invalid json" in res["details"]["cursor"]["reason"]
    assert cursor_path.read_text(encoding="utf-8") == "{not valid json"
    # Missing harnesses cleanly skipped
    for absent in ("antigravity", "claude-code", "opencode", "hermes", "pi"):
        assert absent in res["skipped"]

    parsed = tomllib.loads(codex_path.read_text(encoding="utf-8"))
    assert parsed["mcp_servers"]["xdive"]["command"] == str(fake_py)
    assert parsed["mcp_servers"]["xdive"]["args"] == list(MCP_ARGS)
    assert parsed["mcp_servers"]["xdive"]["enabled"] is True
    assert parsed["mcp_servers"]["xdive"]["startup_timeout_sec"] == 30
    assert parsed["mcp_servers"]["keep_me"]["url"] == "https://example.com/mcp"


# ------------------------------------------------------------------ 3. 1-Line Invite & CLI


def test_invite_chat_line_exact_copy():
    line = invite_chat_line()
    assert line == (
        "Join my live xdive desktop call: use your xdive MCP tools "
        '(or ~/.xdive/control-8765.sock) with op "present" '
        "so we can see, talk, and work together live."
    )
    payload = invite_chat_payload(port=8766)
    assert payload["ok"] is True
    assert payload["port"] == 8766
    assert payload["socket_path"] == "~/.xdive/control-8766.sock"
    assert "control-8766.sock" in payload["line"]


def test_cli_attach_all_json_output(tmp_path: Path, capsys):
    home = tmp_path / "home"
    (home / ".gemini/config").mkdir(parents=True)
    (home / ".gemini/config/mcp_config.json").write_text('{"mcpServers": {}}\n', encoding="utf-8")

    rc = cli.main(["attach-all", "--home", str(home), "--json"])
    assert rc == 0
    out = json.loads(capsys.readouterr().out)
    assert out["ok"] is True
    assert out["attached"] == ["antigravity"]

    rc2 = cli.main(["attach-all", "--home", str(home), "--json"])
    assert rc2 == 0
    out2 = json.loads(capsys.readouterr().out)
    assert out2["attached"] == []
    assert out2["already_attached"] == ["antigravity"]


# ------------------------------------------------------------------ 4. Installed Harnesses & Open-In


def test_installed_harnesses_reads_catalog_filters_uninstalled_and_pins_host(tmp_path: Path):
    apps_dir = tmp_path / "Applications"
    apps_dir.mkdir()
    (apps_dir / "T3 Code (Nightly).app").mkdir()
    (apps_dir / "Cursor.app").mkdir()
    (apps_dir / "Claude.app").mkdir()
    (apps_dir / "Terminal.app").mkdir()

    bin_dir = tmp_path / "bin"
    _make_executable(bin_dir / "claude")
    _make_executable(bin_dir / "codex")

    actor = {
        "id": "present:mcp_1",
        "name": "Cursor",
        "provider": "cursor",
        "harness_id": "cursor",
        "cwd": str(tmp_path),
    }
    out = list_installed_harnesses(
        apps_dirs=[apps_dir],
        path_env=str(bin_dir),
        home=tmp_path,
        actor=actor,
    )
    assert out["ok"] is True
    ids = [h["id"] for h in out["harnesses"]]
    # Only installed harnesses appear — Windsurf, Goose, Aider, Zed are NOT installed here!
    assert "t3-code" in ids
    assert "cursor" in ids
    assert "claude-code" in ids
    assert "codex" in ids
    assert "windsurf" not in ids
    assert "goose" not in ids
    assert "aider" not in ids

    # Live host harness (`cursor`) is pinned FIRST with is_host=True
    assert out["harnesses"][0]["id"] == "cursor"
    assert out["harnesses"][0]["is_host"] is True
    t3 = next(h for h in out["harnesses"] if h["id"] == "t3-code")
    assert t3["app_path"].endswith("T3 Code (Nightly).app")
    assert t3["launch_kind"] == "app"

    # Open in desktop IDE app (Cursor) passes workspace cwd
    launched: list[list[str]] = []
    res_app = open_actor_in_harness(
        actor,
        "cursor",
        installed=out["harnesses"],
        apps_dirs=[apps_dir],
        launcher=launched.append,
    )
    assert res_app["ok"] is True
    assert res_app["launch_kind"] == "app"
    assert launched[-1] == ["open", "-a", str(apps_dir / "Cursor.app"), str(tmp_path)]

    # Open in CLI harness (codex) builds safe terminal resume command with session_id + cwd
    cli_actor = {
        "id": "proc:codex:sess-42",
        "name": "Codex",
        "provider": "codex",
        "session_id": "sess-42",
        "cwd": str(tmp_path),
    }
    res_cli = open_actor_in_harness(
        cli_actor,
        "codex",
        installed=out["harnesses"],
        apps_dirs=[apps_dir],
        launcher=launched.append,
    )
    assert res_cli["ok"] is True
    assert res_cli["launch_kind"] == "terminal"
    assert "resume sess-42" in (res_cli["shell_command"] or "")
    assert f"cd {str(tmp_path)}" in (res_cli["shell_command"] or "") or str(tmp_path) in (
        res_cli["shell_command"] or ""
    )
    assert launched[-1][0] == "open"

    # Uninstalled harness is refused cleanly
    with pytest.raises(ValueError, match="not installed"):
        open_actor_in_harness(actor, "windsurf", installed=out["harnesses"], apps_dirs=[apps_dir], dry_run=True)


# ------------------------------------------------------------------ 5. Hub Ops: on_call, actor_leave, invite, attach, open_in


def test_hub_group_call_ops_and_on_call_ranking(tmp_path: Path):
    async def run() -> None:
        apps_dir = tmp_path / "Applications"
        apps_dir.mkdir()
        (apps_dir / "Antigravity.app").mkdir()
        (apps_dir / "Terminal.app").mkdir()

        home = tmp_path / "home"
        (home / ".cursor").mkdir(parents=True)
        (home / ".cursor/mcp.json").write_text('{"mcpServers": {}}\n', encoding="utf-8")

        processes = [
            ProcessInfo(pid=9001, ppid=1, stat="S+", command="claude --cwd /workspace/app", cwd="/workspace/app"),
            ProcessInfo(pid=9002, ppid=1, stat="S", command="codex --cd /workspace/app", cwd="/workspace/app"),
        ]
        registry = LiveActorRegistry(
            antigravity_roots=[tmp_path / "empty_agy"],
            t3_roots=[tmp_path / "empty_t3"],
            process_scanner=lambda: list(processes),
            inbox_dir=tmp_path / "inbox",
            signing_key=b"test-signing-key-v80-23-00000001",
            probe_v80_7=False,
        )
        hub = Hub(cfg=None, live_actor_registry=registry)

        # Connect one live agent over `present`
        reader, task, writer = await _start_present(
            hub,
            {
                "op": "present",
                "client": "mcp_neon_live",
                "kind": "antigravity",
                "name": "Neon",
                "provider": "antigravity",
                "working_on": "On live call",
            },
        )
        try:
            # 1. actors_live reports explicit on_call=True for Neon (ranked FIRST!) vs False for disk processes
            live_res = await _send_control(hub, {"op": "actors_live"})
            val = live_res["value"]
            assert val["ok"] is True
            assert val["on_call_count"] == 1
            actors = val["actors"]
            assert actors[0]["name"] == "Neon"
            assert actors[0]["on_call"] is True
            disk_actors = [a for a in actors if a["name"] != "Neon"]
            assert len(disk_actors) == 2
            assert all(a["on_call"] is False for a in disk_actors)

            # Published `hub.actors` (ActorSeen wire shape) also carries explicit `on_call`
            assert hub.actors[0]["name"] == "Neon"
            assert hub.actors[0]["on_call"] is True
            assert all(a["on_call"] is False for a in hub.actors[1:])

            # 2. invite_chat_line op
            inv_res = await _send_control(hub, {"op": "invite_chat_line", "port": 8765})
            assert inv_res["value"]["ok"] is True
            assert 'op "present"' in inv_res["value"]["line"]

            # 3. attach_all_harnesses op
            att_res = await _send_control(hub, {"op": "attach_all_harnesses", "home": str(home)})
            assert att_res["value"]["ok"] is True
            assert att_res["value"]["attached"] == ["cursor"]

            # 4. installed_harnesses op pins actor's host and includes installed Terminal
            inst_res = await _send_control(
                hub,
                {
                    "op": "installed_harnesses",
                    "actor_id": actors[0]["id"],
                    "apps_dirs": [str(apps_dir)],
                    "path_env": "",
                    "home": str(home),
                },
            )
            assert inst_res["value"]["ok"] is True
            assert [h["id"] for h in inst_res["value"]["harnesses"]] == ["antigravity", "terminal"]
            assert inst_res["value"]["harnesses"][0]["is_host"] is True

            # 5. actor_open_in op (dry_run)
            open_res = await _send_control(
                hub,
                {
                    "op": "actor_open_in",
                    "actor_id": actors[0]["id"],
                    "harness_id": "antigravity",
                    "apps_dirs": [str(apps_dir)],
                    "path_env": "",
                    "home": str(home),
                    "dry_run": True,
                },
            )
            assert open_res["value"]["ok"] is True
            assert open_res["value"]["argv"] == ["open", "-a", str(apps_dir / "Antigravity.app")]

            # 6. actor_leave removes Neon from the live call
            leave_res = await _send_control(hub, {"op": "actor_leave", "actor_id": actors[0]["id"]})
            assert leave_res["value"]["ok"] is True
            assert leave_res["value"]["left"] is True
            assert writer.closed is True

            after_res = await _send_control(hub, {"op": "actors_live"})
            assert after_res["value"]["on_call_count"] == 0
            assert all(a["name"] != "Neon" for a in after_res["value"]["actors"])
        finally:
            reader.feed_eof()
            await task

    asyncio.run(run())


def test_anonymous_mcp_hex_transport_filtered_from_actors_live(tmp_path: Path):
    """V80-16O regression: unnamed internal `mcp_<hex>` transport sockets must NEVER pollute `actors_live`."""

    async def run() -> None:
        registry = LiveActorRegistry(
            antigravity_roots=[tmp_path / "empty_agy"],
            t3_roots=[tmp_path / "empty_t3"],
            process_scanner=lambda: [],
            inbox_dir=tmp_path / "inbox",
            signing_key=b"test-signing-key-v80-16o-0000001",
            probe_v80_7=False,
        )
        hub = Hub(cfg=None, live_actor_registry=registry)

        anon_reader, anon_task, _ = await _start_present(
            hub,
            {
                "op": "present",
                "client": "mcp_43ba8601816a4c1186476f12c8fbb85f",
            },
        )
        neon_reader, neon_task, _ = await _start_present(
            hub,
            {
                "op": "present",
                "client": "mcp_99aa88bb77cc66dd55ee44ff33221100",
                "name": "Neon",
                "provider": "antigravity",
                "working_on": "Coordinating fixes",
            },
        )
        try:
            res = await _send_control(hub, {"op": "actors_live"})
            val = res["value"]
            assert val["ok"] is True
            names = [a["name"] for a in val["actors"]]
            assert "Neon" in names
            assert "mcp_43ba8601816a4c1186476f12c8fbb85f" not in names
            assert all(not n.startswith("mcp_43ba8601") for n in names)
            assert all(not a["name"].startswith("mcp_43ba8601") for a in hub.actors)
        finally:
            anon_reader.feed_eof()
            neon_reader.feed_eof()
            await anon_task
            await neon_task

    asyncio.run(run())


def test_installed_harnesses_includes_terminal_apps_and_actor_open_in_launches_them(tmp_path: Path):
    """V80-16O regression: installed Terminal / Ghostty / iTerm / Warp appear in `installed_harnesses`
    and `actor_open_in` launches them at the actor's cwd or CLI resume command."""
    apps_dir = tmp_path / "Applications"
    apps_dir.mkdir()
    (apps_dir / "Terminal.app").mkdir()
    (apps_dir / "Ghostty.app").mkdir()
    (apps_dir / "iTerm.app").mkdir()
    (apps_dir / "Warp.app").mkdir()

    work_dir = tmp_path / "project"
    work_dir.mkdir()
    bin_dir = tmp_path / "bin"
    _make_executable(bin_dir / "claude")

    out = list_installed_harnesses(
        apps_dirs=[apps_dir],
        path_env=str(bin_dir),
        home=tmp_path,
    )
    assert out["ok"] is True
    by_id = {h["id"]: h for h in out["harnesses"]}
    for term_id, expected_name in [
        ("terminal", "Terminal"),
        ("ghostty", "Ghostty"),
        ("iterm", "iTerm"),
        ("warp", "Warp"),
    ]:
        assert term_id in by_id
        assert by_id[term_id]["name"] == expected_name
        assert by_id[term_id]["category"] == "terminal"
        assert by_id[term_id]["launch_kind"] == "terminal"
    assert "wezterm" not in by_id
    assert "kitty" not in by_id

    # Actor with cwd + CLI host opens in Terminal via osascript with resume command + cwd
    actor = {
        "id": "proc:claude:sess-99",
        "name": "Claude Code",
        "provider": "claude",
        "harness_id": "claude-code",
        "session_id": "sess-99",
        "cwd": str(work_dir),
    }
    launched: list[list[str]] = []
    res_term = open_actor_in_harness(
        actor,
        "terminal",
        installed=out["harnesses"],
        apps_dirs=[apps_dir],
        launcher=launched.append,
    )
    assert res_term["ok"] is True
    assert res_term["harness_id"] == "terminal"
    assert res_term["launch_kind"] == "terminal"
    assert "--resume sess-99" in (res_term["shell_command"] or "")
    assert str(work_dir) in (res_term["shell_command"] or "")
    assert launched[-1][0] == "open"
    assert "Terminal" in launched[-1][2] and launched[-1][3].endswith(".command")

    # Plain actor without CLI host opens Ghostty at cwd
    plain_actor = {"id": "present:mcp_neon", "name": "Neon", "provider": "antigravity", "cwd": str(work_dir)}
    res_ghostty = open_actor_in_harness(
        plain_actor,
        "ghostty",
        installed=out["harnesses"],
        apps_dirs=[apps_dir],
        launcher=launched.append,
    )
    assert res_ghostty["ok"] is True
    assert res_ghostty["harness_id"] == "ghostty"
    assert f"cd {work_dir}" in (res_ghostty["shell_command"] or "") or str(work_dir) in (
        res_ghostty["shell_command"] or ""
    )
    assert launched[-1][:3] == ["open", "-a", str(apps_dir / "Ghostty.app")]

    # Warp opens directly at cwd
    res_warp = open_actor_in_harness(
        plain_actor,
        "warp",
        installed=out["harnesses"],
        apps_dirs=[apps_dir],
        launcher=launched.append,
    )
    assert res_warp["ok"] is True
    assert launched[-1] == ["open", "-a", str(apps_dir / "Warp.app"), str(work_dir)]


def test_attach_all_harnesses_is_100_percent_data_driven(tmp_path: Path):
    """Adding a harness row in ONE canonical DATA JSON file immediately enables attach_all_harnesses."""
    fake_py = _make_executable(tmp_path / "bin/python3")
    home = tmp_path / "home"
    (home / ".custom-ai").mkdir(parents=True)
    (home / ".t3/userdata").mkdir(parents=True)

    custom_catalog = tmp_path / "agent-harnesses.json"
    custom_catalog.write_text(
        json.dumps(
            {
                "harnesses": [
                    {
                        "id": "brand-new-harness",
                        "aliases": ["cli:brandnew"],
                        "name": "Brand New Harness",
                        "category": "cli",
                        "mcp_config": {
                            "config_path": ".custom-ai/mcp.json",
                            "detect_dirs": [".custom-ai"],
                            "format": "json",
                            "servers_key": "mcpServers",
                            "entry_style": "standard",
                            "auto_attach": True,
                        },
                    },
                    {
                        "id": "t3-code",
                        "name": "T3 Code",
                        "category": "ide",
                        "mcp_config": {
                            "config_path": ".t3/userdata/settings.json",
                            "detect_dirs": [".t3"],
                            "format": "json",
                            "servers_key": "mcpServers",
                            "entry_style": "t3_transport",
                            "auto_attach": False,
                        },
                    },
                ]
            }
        ),
        encoding="utf-8",
    )

    res = attach_all_harnesses(home=home, bundled_python=fake_py, catalog_path=custom_catalog)
    assert res["attached"] == ["brand-new-harness"]
    written = json.loads((home / ".custom-ai/mcp.json").read_text(encoding="utf-8"))
    assert written["mcpServers"]["xdive"] == {"command": str(fake_py), "args": list(MCP_ARGS)}

    # Explicit opt-in for t3-code writes canonical t3_transport shape matching Swift HarnessMCPInstaller.
    res_t3 = attach_all_harnesses(
        home=home, bundled_python=fake_py, harnesses=["t3-code"], catalog_path=custom_catalog
    )
    assert res_t3["attached"] == ["t3-code"]
    t3_data = json.loads((home / ".t3/userdata/settings.json").read_text(encoding="utf-8"))
    assert t3_data["mcpServers"]["xdive"]["transport"]["command"] == str(fake_py)
    assert t3_data["mcpServers"]["xdive"]["transport"]["args"] == list(MCP_ARGS)
