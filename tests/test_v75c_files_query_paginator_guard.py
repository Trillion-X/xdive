"""V75-C Files search/pagination/byte-store guard: regression + sub-1 ms benchmark (Swarm #130 Wave 12)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "show-any-file-as-itself" / "do-work" / "files_query_paginator_guard.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v75c_files_query_paginator", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


fqg = _load_mod()


def test_v75c_files_search_pagination_and_bytestore_preflight(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "backblaze",
        "b2",
        "tennis",
        "ethos",
        "namespace",
        "elestio",
        "hetzner",
        "openai",
        "anthropic",
        "claude",
        "codex",
        "gemini",
        "jibran",
        "brian",
        "apple",
        "freefall",
        "trillion",
        "macos",
        "iphone",
    ):
        assert banned not in src

    store_file = tmp_path / "files-index.json"
    guard = fqg.FilesQueryPaginatorGuard(store_file)

    # Index 650 entries under /2026-06-19 including raw camera .MOV/.MP4 files without the word "footage"
    entries = [
        {
            "name": f"/2026-06-19/IMG_{i:04d}.MOV" if i % 5 == 0 else f"/2026-06-19/frame_{i:04d}.jpg",
            "kind": "video" if i % 5 == 0 else "image",
            "tags": ["court-session"] if i % 5 == 0 else ["still"],
        }
        for i in range(650)
    ]
    idx_res = guard.index_entries(entries)
    assert idx_res["indexed_count"] == 650
    assert idx_res["media_count"] == 130

    # Defect 1 fixed: searching "footage" finds all 130 .MOV files (never false no_files)
    search_res = guard.search_files("footage", limit=200)
    assert search_res["total_matches"] == 130
    assert search_res["used_media_fallback"] is True
    assert len(search_res["items"]) == 130

    # Defect 2 fixed: cursor pagination traverses all 650 names cleanly past the legacy 200-name cap
    collected: list[str] = []
    cursor = None
    pages = 0
    while True:
        page = guard.list_files_page(prefix="/2026-06-19", page_size=200, cursor=cursor)
        collected.extend(item["name"] for item in page["items"])
        pages += 1
        if not page["has_more"]:
            assert page["next_cursor"] is None
            break
        cursor = page["next_cursor"]
    assert pages == 4
    assert len(collected) == 650
    assert len(set(collected)) == 650

    # Defect 3 fixed: HTTP 403 InvalidAccessKeyId fails closed with structured rotation diagnostic
    valid_meta = {
        "key_id": "key-abc",
        "key_fingerprint": "sha256:abcd",
        "bucket": "media-store",
        "endpoint": "https://storage.example.invalid",
    }
    with pytest.raises(fqg.FilesAccessGuardError) as exc_403:
        guard.preflight_byte_store_access(
            credential_meta=valid_meta,
            http_status=403,
            error_code="InvalidAccessKeyId",
        )
    assert exc_403.value.code == "byte_store_key_refused"

    # Missing credential fields fail closed
    with pytest.raises(fqg.FilesAccessGuardError) as exc_cred:
        guard.preflight_byte_store_access(credential_meta={"bucket": "media-store"})
    assert exc_cred.value.code == "incomplete_credential_preflight"

    # Valid preflight succeeds
    ok_pf = guard.preflight_byte_store_access(credential_meta=valid_meta, http_status=200)
    assert ok_pf["preflight_ok"] is True

    # Malformed cursor fails closed
    with pytest.raises(fqg.FilesAccessGuardError) as exc_cur:
        guard.list_files_page(prefix="/2026-06-19", cursor="bad-cursor")
    assert exc_cur.value.code == "invalid_pagination_cursor"

    reloaded = fqg.FilesQueryPaginatorGuard(store_file)
    assert reloaded.digest == guard.digest
    assert reloaded.search_files("footage")["total_matches"] == 130


def test_v75c_files_query_paginator_sub_1ms_benchmark() -> None:
    guard = fqg.FilesQueryPaginatorGuard()
    entries = [
        {
            "name": f"/2026-06-19/IMG_{i:04d}.MOV" if i % 5 == 0 else f"/2026-06-19/frame_{i:04d}.jpg",
            "kind": "video" if i % 5 == 0 else "image",
            "tags": ["session"],
        }
        for i in range(650)
    ]
    guard.index_entries(entries, persist=False)
    valid_meta = {
        "key_id": "key-abc",
        "key_fingerprint": "sha256:abcd",
        "bucket": "media-store",
        "endpoint": "https://storage.example.invalid",
    }

    for _ in range(100):
        guard.search_files("footage", limit=20)
        guard.list_files_page(prefix="/2026-06-19", page_size=200, cursor="off:200")
        guard.preflight_byte_store_access(credential_meta=valid_meta, http_status=200)

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        s = guard.search_files("footage", limit=20)
        p = guard.list_files_page(prefix="/2026-06-19", page_size=200, cursor="off:200")
        pf = guard.preflight_byte_store_access(credential_meta=valid_meta, http_status=200)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert s["total_matches"] == 130 and p["returned_count"] == 200 and pf["preflight_ok"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V75-C files_query_paginator_guard 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
