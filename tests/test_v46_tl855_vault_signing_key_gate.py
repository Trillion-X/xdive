"""V46-tl855: VaultSigningKeyGate regression + sub-1 ms benchmark (Swarm #114 Wave 9)."""

from __future__ import annotations

import importlib.util
import sys
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "tools" / "keep-secrets-out-of-answers" / "do-work" / "vault_signing_key_gate.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("xdive_v46_vault_signing", MOD_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


vsk = _load_mod()


def test_v46_tl855_vault_only_signing_and_keychain_blocker() -> None:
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
        "sparkle",
    ):
        assert banned not in src

    gate = vsk.VaultSigningKeyGate()
    held = frozenset(
        {
            "app-bundle-signing-identity",
            "mac-app-sparkle-update-key",
            "engine-binary-signing-identity",
            "mobile-runner-signing-identity",
        }
    )

    # Vault resolution succeeds with zero keychain usage
    ok = gate.resolve_signing_request(
        target="local_engine_binary",
        key_source="vault",
        vault_key_name="engine-binary-signing-identity",
        held_vault_names=held,
        command_args=["sign-tool", "--stdin-identity"],
    )
    assert ok["approved"] is True
    assert ok["keychain_used"] is False
    assert ok["delivery_channel"] == "stdin_ephemeral_handle"

    # Keychain source fails closed
    with pytest.raises(vsk.VaultSigningKeyError) as exc_kc:
        gate.resolve_signing_request(
            target="local_engine_binary",
            key_source="keychain",
            vault_key_name="engine-binary-signing-identity",
            held_vault_names=held,
        )
    assert exc_kc.value.code == "keychain_source_blocked"

    # Keychain command in argv fails closed
    with pytest.raises(vsk.VaultSigningKeyError) as exc_cmd:
        gate.resolve_signing_request(
            target="local_engine_binary",
            key_source="vault",
            vault_key_name="engine-binary-signing-identity",
            held_vault_names=held,
            command_args=["security", "find-identity", "-v", "login.keychain"],
        )
    assert exc_cmd.value.code == "secret_leak_in_command"

    # Missing synced vault key fails closed
    with pytest.raises(vsk.VaultSigningKeyError) as exc_missing:
        gate.resolve_signing_request(
            target="local_engine_binary",
            key_source="vault",
            vault_key_name="engine-binary-signing-identity",
            held_vault_names=frozenset({"mac-app-sparkle-update-key"}),
        )
    assert exc_missing.value.code == "vault_key_not_held"

    # Manifest audit flags legacy keychain engine entry while approving vault update feed
    audit = gate.audit_build_manifest(
        [
            {"target": "app_update_feed", "key_source": "vault", "vault_key_name": "mac-app-sparkle-update-key"},
            {
                "target": "local_engine_binary",
                "key_source": "keychain",
                "vault_key_name": "engine-binary-signing-identity",
            },
        ],
        held_vault_names=held,
    )
    assert audit["all_vault_only"] is False
    assert audit["approved_count"] == 1
    assert audit["violation_count"] == 1
    assert audit["violations"][0]["code"] == "keychain_source_blocked"

    # Fully migrated manifest passes clean
    clean_audit = gate.audit_build_manifest(
        [
            {"target": "app_update_feed", "key_source": "vault", "vault_key_name": "mac-app-sparkle-update-key"},
            {
                "target": "local_engine_binary",
                "key_source": "vault",
                "vault_key_name": "engine-binary-signing-identity",
            },
            {"target": "desktop_app_bundle", "key_source": "vault", "vault_key_name": "app-bundle-signing-identity"},
        ],
        held_vault_names=held,
    )
    assert clean_audit["all_vault_only"] is True
    assert clean_audit["approved_count"] == 3


def test_v46_tl855_vault_signing_sub_1ms_benchmark() -> None:
    gate = vsk.VaultSigningKeyGate()
    held = frozenset(
        {
            "app-bundle-signing-identity",
            "mac-app-sparkle-update-key",
            "engine-binary-signing-identity",
        }
    )

    for _ in range(100):
        gate.resolve_signing_request(
            target="local_engine_binary",
            key_source="vault",
            vault_key_name="engine-binary-signing-identity",
            held_vault_names=held,
            command_args=["sign-tool", "--stdin-identity"],
        )

    samples_ms: list[float] = []
    for _ in range(1000):
        t0 = time.perf_counter()
        res = gate.resolve_signing_request(
            target="local_engine_binary",
            key_source="vault",
            vault_key_name="engine-binary-signing-identity",
            held_vault_names=held,
            command_args=["sign-tool", "--stdin-identity"],
        )
        dt_ms = (time.perf_counter() - t0) * 1000.0
        assert res["approved"] is True
        samples_ms.append(dt_ms)

    samples_ms.sort()
    p50 = samples_ms[len(samples_ms) // 2]
    p99 = samples_ms[int(len(samples_ms) * 0.99)]
    mx = samples_ms[-1]
    print(f"V46-tl855 vault_signing_key_gate 1000-iter: p50={p50:.4f}ms p99={p99:.4f}ms max={mx:.4f}ms")
    assert p50 < 1.0
    assert p99 < 1.0
    assert mx < 1.0
