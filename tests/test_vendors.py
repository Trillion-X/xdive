"""No vendor name in code: every per-vendor fact comes from src/xdive/vendors.json (V9)."""

from xdive import vendors
from xdive.providers import VENDORS


def test_the_planner_table_is_the_old_registry():
    assert VENDORS == {
        "openai": "openai_responses",
        "openai-responses": "openai_responses",
        "openai-realtime": "openai_realtime",
        "realtime": "openai_realtime",
        "anthropic": "anthropic",
        "claude": "anthropic",
        "gemini": "gemini",
        "google": "gemini",
        "gemini-live": "gemini_live",
        "gemini-computer-use": "gemini_computer_use",
        "openrouter": "openrouter",
        "deepseek": "deepseek",
        "vercel": "vercel",
        "openai-compatible": "openai_compatible",
        "ollama": "openai_compatible",
        "lmstudio": "openai_compatible",
        "vllm": "openai_compatible",
        "chatgpt": "chatgpt",
        "codex": "chatgpt",
        "fake": "fake",
    }


def test_labels_warm_keyless_and_model_optional_come_from_the_rows():
    assert vendors.label("openai") == "OpenAI"
    assert vendors.label("groq") == "Groq"
    assert vendors.label("no-such-vendor") == "no-such-vendor"
    assert vendors.warm("codex") and vendors.warm("chatgpt") and not vendors.warm("openai")
    assert vendors.keyless("openai-compatible") and not vendors.keyless("openai")
    assert vendors.model_optional("fake") and vendors.model_optional("codex")
    assert not vendors.model_optional("openai")


def test_the_code_names_no_vendor_table():
    import xdive.audio.stt as stt
    import xdive.server.dispatch as dispatch
    import xdive.server.session as session

    assert not hasattr(session, "WARM_VENDORS")
    assert not hasattr(stt, "VENDOR_LABELS") and not hasattr(stt, "KEYLESS_VENDORS")
    assert not hasattr(dispatch, "VENDOR_NAMES")
