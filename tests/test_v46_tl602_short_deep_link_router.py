"""V46-tl602: ShortDeepLinkRouter regression + sub-1 ms benchmark (Swarm #107 Wave 7)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "share-anything" / "do-work" / "short_deep_link_router.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_short_deep_link_router", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


sdl = _load_mod()


def test_v46_tl602_short_thing_urls_block_subdomains_and_ref_bloat() -> None:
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
        "youtube",
        "iphone",
    ):
        assert banned not in src

    router = sdl.ShortDeepLinkRouter()
    canonical_host = router.policy["canonical_host"]

    # 1. Mint and resolve clean /thing/<id> and typed deep links
    short_thing = router.mint_short_url(resource_id="clip-8f2a91c0", anchor="t=42s")
    assert short_thing == f"https://{canonical_host}/thing/clip-8f2a91c0#t=42s"
    resolved = router.resolve_short_url(short_thing)
    assert resolved["valid"] is True
    assert resolved["resource_kind"] == "thing"
    assert resolved["resource_id"] == "clip-8f2a91c0"
    assert resolved["anchor"] == "t=42s"

    review_link = router.mint_short_url(
        resource_id="rev-409",
        resource_kind="review",
        params={"tab": "timeline"},
    )
    assert review_link == f"https://{canonical_host}/thing/review/rev-409?tab=timeline"
    assert router.resolve_short_url(review_link)["resource_kind"] == "review"

    # 2. Extra subdomain fails closed
    with pytest.raises(sdl.InvalidAddressError) as exc_sub:
        router.resolve_short_url(f"https://review.{canonical_host}/thing/rev-409")
    assert exc_sub.value.code == "disallowed_host_or_subdomain"

    # 3. Long ref= query blob fails closed on both mint and resolve
    with pytest.raises(sdl.InvalidAddressError) as exc_ref:
        router.resolve_short_url(
            f"https://{canonical_host}/thing/rev-409?ref=very-long-encoded-session-reference-12345"
        )
    assert exc_ref.value.code == "forbidden_query_param"

    with pytest.raises(sdl.InvalidAddressError) as exc_mint_ref:
        router.mint_short_url(resource_id="rev-409", params={"ref": "abc123"})
    assert exc_mint_ref.value.code == "forbidden_query_param"

    # 4. Normalize legacy subdomain + ref= link into clean short deep link
    norm = router.normalize_legacy_url(
        f"https://preview.{canonical_host}/review/rev-409?ref=longblob999&utm_source=mail&tab=comments#frame-12"
    )
    assert norm["rewrote_host"] is True
    assert set(norm["stripped_query_keys"]) == {"ref", "utm_source"}
    assert norm["normalized_url"] == f"https://{canonical_host}/thing/review/rev-409?tab=comments#frame-12"
    assert norm["resolved"]["valid"] is True


def test_v46_tl602_sub_1ms_benchmark() -> None:
    router = sdl.ShortDeepLinkRouter()
    for _ in range(20):
        u = router.mint_short_url(resource_id="clip-8f2a91c0", resource_kind="review", anchor="t=18s")
        router.resolve_short_url(u)

    times_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        u = router.mint_short_url(resource_id="clip-8f2a91c0", resource_kind="review", anchor="t=18s")
        r = router.resolve_short_url(u)
        times_ms.append((time.perf_counter() - t0) * 1000.0)
        assert r["valid"] is True

    times_ms.sort()
    p50 = times_ms[len(times_ms) // 2]
    p99 = times_ms[int(len(times_ms) * 0.99)]
    print(
        f"\n[V46-tl602 benchmark] 1000 iters (mint+resolve): p50={p50:.4f}ms p99={p99:.4f}ms max={times_ms[-1]:.4f}ms"
    )
    assert p50 < 1.0
    assert p99 < 1.0
