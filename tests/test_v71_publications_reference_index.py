"""V71: PublicationsReferenceIndex regression + sub-1 ms benchmark (Swarm #118 Wave 10)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "show-any-file-as-itself" / "do-work" / "publications_reference_index.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v71_publications_index", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


pri = _load_mod()


def test_v71_publications_design_reference_and_pdf_archive_index(tmp_path: Path) -> None:
    src = MOD_PATH.read_text(encoding="utf-8").casefold()
    for banned in (
        "claude",
        "codex",
        "openai",
        "anthropic",
        "jibran",
        "brian",
        "apple",
        "freefall",
        "trillion",
        "iphone",
        "macos",
        "discovery",
    ):
        assert banned not in src

    store_file = tmp_path / "pub-index.json"
    idx = pri.PublicationsReferenceIndex(store_file)

    # Seed lead starts unconfirmed_og_only and is excluded from confirmed_only queries
    unconfirmed = idx.search(query="discovery", confirmed_only=False)
    assert unconfirmed["total"] == 1
    assert unconfirmed["items"][0]["source_status"] == "unconfirmed_og_only"
    assert idx.search(query="discovery", confirmed_only=True)["total"] == 0

    # Trying to promote without primary verification evidence fails closed
    with pytest.raises(pri.PublicationsIndexError) as exc_promo:
        idx.confirm_source("lead-discovery-browser", licence_status="unverified", verification_ref="")
    assert exc_promo.value.code == "unconfirmed_source_cannot_promote"

    # Ingest all three corpora: publication, design_reference, pdf_archive
    idx.bulk_add(
        [
            {
                "entry_id": "pub-001",
                "title": "Swiss Grid Typography Handbook",
                "corpus_kind": "publication",
                "source_url": "https://archive.example/swiss-grid",
                "source_status": "confirmed",
                "licence_status": "CC-BY-4.0",
                "verification_ref": "receipt-001",
                "tags": ["typography", "grid"],
            },
            {
                "entry_id": "ref-001",
                "title": "Editorial Motion Timing Atlas",
                "corpus_kind": "design_reference",
                "source_url": "https://archive.example/motion-atlas",
                "source_status": "confirmed",
                "licence_status": "MIT",
                "verification_ref": "receipt-002",
                "tags": ["motion", "editorial"],
            },
            {
                "entry_id": "pdf-001",
                "title": "Industrial Print Specimen Archive 1974",
                "corpus_kind": "pdf_archive",
                "source_url": "blob://archives/print-1974.pdf",
                "source_status": "confirmed",
                "licence_status": "Public-Domain",
                "verification_ref": "receipt-003",
                "tags": ["print", "typography", "specimen"],
            },
        ]
    )

    # Unified search across publications & PDF archives
    typo = idx.search(query="typography", confirmed_only=True)
    assert typo["total"] == 2
    assert {x["corpus_kind"] for x in typo["items"]} == {"publication", "pdf_archive"}

    # Confirming lead with primary proof promotes cleanly and persists atomically
    idx.confirm_source(
        "lead-discovery-browser",
        licence_status="inspiration_only",
        verification_ref="terms-read-2026-12-20",
    )
    reloaded = pri.PublicationsReferenceIndex(store_file)
    assert reloaded.digest == idx.digest
    assert reloaded.search(query="discovery", confirmed_only=True)["total"] == 1


def test_v71_publications_reference_index_sub_1ms_benchmark() -> None:
    idx = pri.PublicationsReferenceIndex()
    kinds = ("publication", "design_reference", "pdf_archive")
    batch = [
        {
            "entry_id": f"doc-{i:04d}",
            "title": f"Archive Volume {i} Typography Motion Layout Specimen",
            "corpus_kind": kinds[i % 3],
            "source_url": f"blob://archives/doc-{i:04d}.pdf",
            "source_status": "confirmed",
            "licence_status": "CC-BY-4.0",
            "verification_ref": f"ver-{i:04d}",
            "tags": ["typography", f"group-{i % 20}"],
        }
        for i in range(900)
    ]
    idx.bulk_add(batch, persist=False)

    for _ in range(100):
        idx.search(query="typography specimen", tag="group-5", corpus_kind="pdf_archive", confirmed_only=True)

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        res = idx.search(query="typography specimen", tag="group-5", corpus_kind="pdf_archive", confirmed_only=True)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert res["total"] > 0
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V71 publications_reference_index 1000-iter (900 rows): p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
