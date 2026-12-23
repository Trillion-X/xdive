"""Batch 1 Screen Layer Realization Ledger verification suite.

Covers all 7 Batch 1 rows:
- ledger-item-049: Item-to-item attached links (`link_items` / `unlink_items` + `/api/links`)
- ledger-item-057: Per-item comment threads (`add_comment` / `list_comments` + `/api/items/{id}/comments`)
- ledger-item-058: Item-scoped "Why did you put this here?" (`reason`/`step_id` + `room_ask.answer(..., item=...)` + `/api/items/{id}/why`)
- ledger-item-062: Time-window lens filtering (`created_after`/`created_before` in `space_layer.filter_layers` + Rust parity)
- ledger-item-065: Age fade policy metadata (`ttl_mode="age"`, `fade_policy`) + `ink-fade.ts` parity
- ledger-item-066: Job-scoped TTL expiry (`job_id`, `ttl_mode="job"`, `expire_job` + `POST /api/jobs/{job_id}/finish`)
- ledger-improve-002: Fail-closed `assertRecipeOnlyOps` guard in `recipe-versions.mjs` & `/api/screens/patch`
"""

from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path

from starlette.testclient import TestClient

from xdive._budag import load_tool_file, tool_dir
from xdive.server import space_layers
from xdive.server.screen_layer_bridge import ScreenLayerBridge

_board_mod = load_tool_file("keep-a-space-board", "do-work/board_store.py", module_name="test_b1_board_store")
_room_ask = load_tool_file(
    "serve-a-page-on-this-computer-with-a-token", "do-work/room_ask.py", module_name="test_b1_room_ask"
)
SpaceBoardStore = _board_mod.SpaceBoardStore


def test_ledger_item_049_057_058_065_066_board_store_lifecycle_and_replay(tmp_path: Path) -> None:
    store = SpaceBoardStore(tmp_path / "board")
    a = store.put(
        kind="note",
        x=100,
        y=120,
        title="Plan A",
        data={"text": "First card"},
        made_by="ai:neon",
        reason="Pinned the rollout plan beside the PR diff",
        step_id="step-42",
        job_id="job-alpha",
        ttl_mode="job",
    )
    b = store.put(
        kind="note",
        x=520,
        y=140,
        title="Target B",
        data={"text": "Second card"},
        made_by="person:brian",
        ttl_mode="age",
        fade_policy={"hold_ms": 5000, "fade_ms": 2000, "tick_ms": 200},
    )
    assert a["reason"] == "Pinned the rollout plan beside the PR diff"
    assert a["step_id"] == "step-42"
    assert a["job_id"] == "job-alpha"
    assert a["ttl_mode"] == "job"
    assert b["ttl_mode"] == "age"
    assert b["fade_policy"] == {"hold_ms": 5000, "fade_ms": 2000, "tick_ms": 200}

    # 049: Attached link between items
    link = store.link_items(a["id"], b["id"], label="blocks", made_by="ai:neon")
    assert link["from_id"] == a["id"] and link["to_id"] == b["id"] and link["label"] == "blocks"
    assert len(store.list_links()) == 1
    assert len(store.list_links(item_id=a["id"])) == 1

    # 057: Per-item comment threads
    c1 = store.add_comment(b["id"], "Ship this after CI turns green", made_by="person:brian")
    store.add_comment(b["id"], "Confirmed, monitoring CI", made_by="ai:neon", parent_comment_id=c1["id"])
    comments = store.list_comments(b["id"])
    assert [c["text"] for c in comments] == ["Ship this after CI turns green", "Confirmed, monitoring CI"]
    assert comments[1]["parent_comment_id"] == c1["id"]

    # Replay from append-only board-events.jsonl preserves links, comments, reason, fade_policy, job TTL
    replayed = SpaceBoardStore(tmp_path / "board")
    assert len(replayed.list_links()) == 1
    assert len(replayed.list_comments(b["id"])) == 2
    assert replayed.get(a["id"])["reason"] == "Pinned the rollout plan beside the PR diff"
    assert replayed.get(b["id"])["fade_policy"]["hold_ms"] == 5000

    # 066: Expire job removes ONLY ttl_mode=="job" items for that job_id (and prunes attached links)
    removed = replayed.expire_job("job-alpha", made_by="actor:system")
    assert removed == [a["id"]]
    assert replayed.get(a["id"]) is None
    assert replayed.get(b["id"]) is not None
    assert replayed.list_links() == []

    # Replaying after expire_job keeps item removed
    replayed2 = SpaceBoardStore(tmp_path / "board")
    assert replayed2.get(a["id"]) is None
    assert replayed2.get(b["id"]) is not None


def test_ledger_item_058_room_ask_item_scoped_and_fallback() -> None:
    rows = [
        {
            "step_id": "step-10",
            "at": "2026-12-20T12:00:00+00:00",
            "step": "place_diff_card",
            "outcome": "ok",
            "reason": "Highlighted the failing migration line",
            "point": [300, 220],
        },
        {
            "step_id": "step-99",
            "at": "2026-12-20T12:05:00+00:00",
            "step": "scroll_down",
            "outcome": "ok",
            "reason": "Moved to the bottom of the file",
            "point": [100, 100],
        },
    ]

    # Direct item reason + matching step_id wins over newest unrelated step
    ans = _room_ask.answer(
        "why did you put this here?",
        rows,
        item={"id": "item:1", "title": "Migration Note", "step_id": "step-10", "x": 310, "y": 230},
    )
    assert "Highlighted the failing migration line" in ans["text"]
    assert ans["item_id"] == "item:1"
    assert ans["step_id"] == "step-10"
    assert ans["point"] == (300, 220)

    # Item's own reason answers even with empty step log
    direct = _room_ask.answer(
        "why?",
        [],
        item={"id": "item:2", "title": "Chart", "reason": "Compared Q4 signups", "x": 40, "y": 80},
    )
    assert "Compared Q4 signups" in direct["text"]
    assert direct["reason"] == "Compared Q4 signups"
    assert direct["point"] == (40, 80)

    # Backward-compatible no-item call still reads rows[-1]
    legacy = _room_ask.answer("why?", rows)
    assert "Moved to the bottom of the file" in legacy["text"]


def test_ledger_item_062_filter_layers_time_window() -> None:
    mod = space_layers.space_layer_module()
    items = [
        {
            "item_id": "old",
            "space_id": "s1",
            "layer_id": "l1",
            "actor_id": "ai:a",
            "made_by": "ai:a",
            "kind": "note",
            "created_at": 1000.0,
        },
        {
            "item_id": "mid",
            "space_id": "s1",
            "layer_id": "l1",
            "actor_id": "ai:a",
            "made_by": "ai:a",
            "kind": "note",
            "updated_at": 2000.0,
        },
        {
            "item_id": "new",
            "space_id": "s1",
            "layer_id": "l2",
            "actor_id": "ai:b",
            "made_by": "ai:b",
            "kind": "card",
            "created_at": 3000.0,
        },
    ]
    kept = mod.filter_layers(items, created_after=1500.0, created_before=2500.0, now=4000.0)
    assert [it["item_id"] for it in kept] == ["mid"]

    # Also verified via space_layers.space_layer_filter glue
    res = space_layers.space_layer_filter(None, {"items": items, "created_after": 1500.0, "now": 4000.0})
    assert [it["item_id"] for it in res["items"]] == ["mid", "new"]
    assert res["count"] == 2


def test_ledger_improve_002_recipe_only_immutability_guard() -> None:
    node = shutil.which("node")
    assert node is not None
    mod_path = (tool_dir("build-a-screen-from-patches") / "read-data" / "recipe-versions.mjs").resolve()
    script = f"""
    import {{ pathToFileURL }} from 'node:url';
    const m = await import(pathToFileURL({json.dumps(str(mod_path))}).href);
    const tree = m.createVersionTree({{ title: 'Overview', count: 1, nodes: [] }}, {{ actor: 'actor:test' }});
    // Legitimate recipe-only patch succeeds
    const ok = m.applyChildPatch(tree, tree.headId, 'actor:test', [
      {{ op: 'replace', path: '/title', value: 'Updated Overview' }},
      {{ op: 'replace', path: '/count', value: 2 }}
    ]);
    if (ok.version.recipe.title !== 'Updated Overview') throw new Error('expected valid patch to succeed');

    const forbiddenCases = [
      [{{ op: 'add', path: '/screenLook', value: {{ theme: 'hack' }} }}],
      [{{ op: 'add', path: '/screen_look/tokens', value: {{ bg: 'red' }} }}],
      [{{ op: 'add', path: '/stylesheet', value: 'body {{ color: red }}' }}],
      [{{ op: 'add', path: '/css', value: '.x {{}}' }}],
      [{{ op: 'add', path: '/checks', value: [] }}],
      [{{ op: 'add', path: '/grade_rules', value: [] }}],
      [{{ op: 'add', path: '/tokens', value: {{}} }}],
      [{{ op: 'replace', path: '/title', value: 'var(--sl-surface-bg)' }}],
      [{{ op: 'replace', path: '/title', value: '<style>body{{display:none}}</style>' }}],
      [{{ op: 'replace', path: '/title', value: '#ff00aa' }}],
    ];
    let blocked = 0;
    for (const ops of forbiddenCases) {{
      let threw = false;
      try {{
        m.applyChildPatch(ok.tree, ok.tree.headId, 'actor:rogue', ops);
      }} catch (e) {{
        threw = true;
      }}
      if (!threw) throw new Error('expected forbidden patch to throw: ' + JSON.stringify(ops));
      blocked += 1;
    }}
    console.log(JSON.stringify({{ ok: true, blocked }}));
    """
    proc = subprocess.run([node, "--input-type=module", "-e", script], capture_output=True, text=True, check=True)
    data = json.loads(proc.stdout.strip())
    assert data["ok"] is True
    assert data["blocked"] == 10


def test_bridge_rest_routes_for_links_comments_why_jobs_and_guard(tmp_path: Path) -> None:
    steps = [
        {
            "step_id": "step-77",
            "at": "2026-12-20T12:10:00+00:00",
            "step": "place_kpi_card",
            "outcome": "ok",
            "reason": "Surfaced checkout latency spike for review",
            "point": [240, 180],
        }
    ]
    bridge = ScreenLayerBridge(
        data_dir=tmp_path,
        port=0,
        write_url_file=False,
        step_rows_provider=lambda: steps,
    )
    with TestClient(bridge.app) as client:
        r1 = client.post(
            "/api/items",
            json={
                "action": "put",
                "item": {
                    "id": "item:kpi",
                    "kind": "screen",
                    "title": "Latency KPI",
                    "made_by": "ai:neon",
                    "x": 100,
                    "y": 100,
                    "step_id": "step-77",
                    "job_id": "job-55",
                    "ttl_mode": "job",
                    "data": {"recipe": {"title": "Latency KPI", "value": 42}},
                },
            },
        )
        assert r1.status_code == 200, r1.text

        r2 = client.post(
            "/api/items",
            json={
                "action": "put",
                "item": {
                    "id": "item:keep",
                    "kind": "note",
                    "title": "Persistent Note",
                    "made_by": "person:brian",
                    "x": 500,
                    "y": 120,
                    "data": {"text": "Stays after job ends"},
                },
            },
        )
        assert r2.status_code == 200, r2.text

        # Links REST
        rl = client.post("/api/links", json={"from_id": "item:kpi", "to_id": "item:keep", "label": "caused"})
        assert rl.status_code == 200, rl.text
        link_id = rl.json()["link"]["id"]
        assert len(client.get("/api/links").json()["links"]) == 1

        # Comments REST
        rc = client.post("/api/items/item:kpi/comments", json={"text": "Looks accurate", "made_by": "person:brian"})
        assert rc.status_code == 200, rc.text
        rc_list = client.get("/api/items/item:kpi/comments")
        assert rc_list.status_code == 200
        assert rc_list.json()["comments"][0]["text"] == "Looks accurate"

        # Why REST
        rw = client.get("/api/items/item:kpi/why")
        assert rw.status_code == 200, rw.text
        assert "Surfaced checkout latency spike for review" in rw.json()["text"]

        # Screen Look / checks immutability guard via /api/screens/patch
        r_bad = client.post(
            "/api/screens/patch",
            json={
                "item_id": "item:kpi",
                "actor": "ai:rogue",
                "ops": [{"op": "add", "path": "/screenLook", "value": {"css": "body{}"}}],
            },
        )
        assert r_bad.status_code == 400

        # Valid patch succeeds
        r_good = client.post(
            "/api/screens/patch",
            json={
                "item_id": "item:kpi",
                "actor": "ai:neon",
                "ops": [{"op": "replace", "path": "/value", "value": 99}],
            },
        )
        assert r_good.status_code == 200, r_good.text

        # Delete link works
        r_del_link = client.delete(f"/api/links/{link_id}")
        assert r_del_link.status_code == 200
        assert client.get("/api/links").json()["links"] == []

        # Finish job expires ONLY job-55 items
        r_fin = client.post("/api/jobs/job-55/finish", json={"made_by": "actor:system"})
        assert r_fin.status_code == 200, r_fin.text
        assert r_fin.json()["removed_ids"] == ["item:kpi"]
        remaining = [it["id"] for it in client.get("/api/items").json()["items"]]
        assert remaining == ["item:keep"]
