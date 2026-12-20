"""V72-10a: Per-app allow list as DATA checked before any action, with Stop kill switch intact."""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from xdive.safety import KillSwitch
from xdive.safety import acting as acting_mod

TOOL_DIR = Path(__file__).resolve().parents[1] / "tools" / "check-an-action-before-an-ai-takes-it"
LOCK_DATA = TOOL_DIR / "read-data" / "acting-lock.json"


def test_v72_10a_acting_lock_json_declares_per_app_allow_list_and_refusal_words():
    data = json.loads(LOCK_DATA.read_text(encoding="utf-8"))
    assert "per_app_allow_list" in data
    assert isinstance(data["per_app_allow_list"]["default"], list)
    assert "{actor}" in data["app_not_allowed"] and "{app}" in data["app_not_allowed"]
    assert "{actor}" in data["app_allow_list_empty"] and "{app}" in data["app_allow_list_empty"]
    assert "stopped" in data


def test_v72_10a_allowed_app_runs_and_disallowed_app_is_refused_with_data_words(tmp_path):
    custom_data = tmp_path / "acting-lock.json"
    base = json.loads(LOCK_DATA.read_text(encoding="utf-8"))
    base["per_app_allow_list"] = {
        "default": ["Notes"],
        "ada": ["com.apple.Notes", "Safari"],
        "empty_bot": [],
    }
    custom_data.write_text(json.dumps(base), encoding="utf-8")

    # Allowed app runs (both bundle id and display name match case-insensitively)
    assert acting_mod.check_app_allowed("Notes", actor="ada", data_path=custom_data) is True
    assert acting_mod.check_app_allowed("com.apple.Safari", actor="ada", data_path=custom_data) is True

    # Disallowed app refused with exact words from read-data/acting-lock.json
    with pytest.raises(acting_mod.AppNotAllowed) as exc_info:
        acting_mod.check_app_allowed("Mail", actor="ada", data_path=custom_data)
    msg = str(exc_info.value)
    assert "ada" in msg and "Mail" in msg and "com.apple.Notes, Safari" in msg

    # Empty allow list refuses with app_allow_list_empty wording
    with pytest.raises(acting_mod.AppNotAllowed) as empty_exc:
        acting_mod.check_app_allowed("Notes", actor="empty_bot", data_path=custom_data)
    assert "empty_bot" in str(empty_exc.value) and "no apps in its per-app allow list" in str(empty_exc.value)


def test_v72_10a_acting_context_enforces_allow_list_and_stop_everything_kill_switch(tmp_path):
    lock_file = tmp_path / "acting.lock"
    allow = {"ada": ["Notes", "Safari"]}
    ks = KillSwitch()

    # Allowed app enters acting lock cleanly
    entered = False
    with acting_mod._lock.acting(lock_file, app="Notes", actor="ada", allow_list=allow, killswitch=ks):
        entered = True
    assert entered is True

    # Disallowed app is refused before taking lock
    with pytest.raises(acting_mod.AppNotAllowed):
        with acting_mod._lock.acting(lock_file, app="Terminal", actor="ada", allow_list=allow, killswitch=ks):
            pass

    # stop-everything-an-ai-is-doing kill switch halts even an allowed app!
    ks.trigger("v72-10a test stop")
    assert ks.stopped is True
    with pytest.raises(acting_mod.AgentActing, match="kill switch"):
        with acting_mod._lock.acting(lock_file, app="Notes", actor="ada", allow_list=allow, killswitch=ks):
            pass
