"""Safety gate: allow / confirm / deny every action command before it runs.

Order of checks:
1. Hard deny rules (dangerous shell text, typing into a terminal like `sudo`,
   typing a nested agent launch with safety checks off). Typing a nested agent
   command asks.
2. Always-confirm rules (key combos that delete files, quit an app or close
   a window or tab, send shortcuts, typed text with a line break).
3. Decider `risk` score for mutating commands, with a timeout; the offline
   heuristic answers if the decider is slow or fails.
4. Floor: a target element whose own name is a risky word ("Delete", "Send",
   "Submit", "Pay") asks even on a low score, and a button in a dialog whose
   text is risky asks unless it backs out (Cancel, No).
A low risk score never overrides rules 1-2 or the floor.

Fast path (`fast_path=True`, the default): a first tier that answers without
calling the decider only for ordinary named text/search fields (`el_press` /
`el_type` of one plain line) where no sensitive stem, dialog, chord, or floor
applies.

`confirmations=False` turns `confirm` into `allow`, except quit and close
shortcuts (CLOSE_COMBOS), which still ask; deny rules still apply.
"""

from __future__ import annotations

import asyncio
import ctypes
import json
import math
import os
import re
import subprocess
import sys
import time
import unicodedata
from dataclasses import dataclass
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
from typing import Any, Awaitable, Callable, Iterable, Sequence

from . import base as q
from .base import Answer, Decider, Frame, MalformedDecision
from .elements import (
    command_element,
    describe_command,
    element_describe,
    element_dialog,
    element_name,
    element_names,
    quote,
    resolve_platform,
)
from .local import BACKS_OUT, LocalDecider, normalize, readings, risky
from .pre_action import ActionConstraints, PreActionVerdict, parse_stated_constraints, pre_action_check


def _find_shell_tool_dir() -> Path:
    sibling = Path(__file__).resolve().parents[3] / "judge-a-shell-command-before-it-runs" / "do-work"
    if (sibling / "shell_text.py").is_file():
        return sibling
    env_reg = os.environ.get("TOOL_REGISTRY")
    if env_reg:
        cand = Path(env_reg) / "tools" / "judge-a-shell-command-before-it-runs" / "do-work"
        if (cand / "shell_text.py").is_file():
            return cand
    home_cand = Path.home() / "dev" / "tool-registry" / "tools" / "judge-a-shell-command-before-it-runs" / "do-work"
    if (home_cand / "shell_text.py").is_file():
        return home_cand
    raise FileNotFoundError(f"canonical judge-a-shell-command-before-it-runs not found at {sibling}")


_SHELL_TOOL_DIR = _find_shell_tool_dir()

_SHELL_TEXT = _SHELL_TOOL_DIR / "shell_text.py"
_spec = spec_from_file_location("check_an_action_shell_text", _SHELL_TEXT)
assert _spec is not None and _spec.loader is not None
_shell = module_from_spec(_spec)
_spec.loader.exec_module(_shell)
DEFENDER_REASON = _shell.DEFENDER_REASON
DENY_TEXT = _shell.DENY_TEXT
ESCAPED_REASON = _shell.ESCAPED_REASON
LINE_BREAKS = _shell.LINE_BREAKS
WINDOWS_DENY_TEXT_V1 = _shell.WINDOWS_DENY_TEXT_V1
_CARET = _shell._CARET
_CMD_QUOTE_CARET = _shell._CMD_QUOTE_CARET
_DEFENDER_ARM_V1 = _shell._DEFENDER_ARM_V1
ansi_c_spells_command = _shell.ansi_c_spells_command
ansi_c_strings_v1 = _shell.ansi_c_strings_v1
join_continuations = _shell.join_continuations
normalize_for_deny = _shell.normalize_for_deny
windows_asks = _shell.windows_asks
windows_deny = _shell.windows_deny

starts_nested_agent = next(
    (
        getattr(_shell, name)
        for name in dir(_shell)
        if name.startswith("starts_") and name.endswith("_agent") and callable(getattr(_shell, name))
    ),
    lambda _text: None,
)

_TERMINAL = _SHELL_TOOL_DIR / "terminal_input.py"
_tspec = spec_from_file_location("check_an_action_terminal_input", _TERMINAL)
assert _tspec is not None and _tspec.loader is not None
terminal_input = module_from_spec(_tspec)
_tspec.loader.exec_module(terminal_input)
ask_line = terminal_input.ask_line


def windows_deny_v1(text: str) -> bool:
    """windows_deny with WINDOWS_DENY_TEXT_V1."""
    if WINDOWS_DENY_TEXT_V1.search(text):
        return True
    return "^" in text and bool(WINDOWS_DENY_TEXT_V1.search(_CARET.sub("", _CMD_QUOTE_CARET.sub(r"\1", text))))


if WINDOWS_DENY_TEXT_V1.pattern.count(_DEFENDER_ARM_V1) != 1:
    raise RuntimeError("WINDOWS_DENY_TEXT_V1 lost its Defender arm")


# Windows: Shift+Delete deletes files without the Recycle Bin.
WINDOWS_CONFIRM_COMBOS = [{"shift", "forwarddelete"}]
# Windows only (the Win key is `cmd`): Win+R opens the Run box, Win+L locks the PC.
WINDOWS_SYSTEM_COMBOS = [{"cmd", "r"}, {"cmd", "l"}]
SYSTEM_REASON = "opens Run or locks the PC"
# Quitting an app and closing a window or tab can lose unsaved work.
CLOSE_COMBOS = [{"cmd", "q"}, {"cmd", "w"}]
WINDOWS_CLOSE_COMBOS = [{"option", "f4"}, {"control", "f4"}, {"control", "w"}, {"control", "q"}]
CLOSE_REASON = "quits or closes"


def normalize_for_deny_v1(text: str) -> str:
    """Baseline normalize_for_deny with legacy $'...' reading: monotonicity guard."""
    out = re.sub(r"\\\r?\n", " ", re.sub(r"\$\{IFS\}|\$IFS", " ", text))
    out = re.sub(r"""(['"])([\w./-]*)\1""", r"\2", ansi_c_strings_v1(out))
    return re.sub(r"\\(?=[A-Za-z0-9])", "", out)


# Move to Trash, Empty Trash, delete immediately: deleting files.
CONFIRM_COMBOS = [
    {"cmd", "delete"},
    {"cmd", "shift", "delete"},
    {"cmd", "option", "delete"},
]
# Send shortcuts across macOS and Windows/Linux mail and chat apps.
SEND_COMBOS = [{"cmd", "return"}, {"cmd", "shift", "d"}]
WINDOWS_SEND_COMBOS = [{"control", "return"}, {"option", "s"}]
# Keys that act on whatever has keyboard focus: Space and Return press a focused button.
FOCUS_KEYS = {"return", "space"}
SAFE_KEYS = {"up", "down", "left", "right", "tab", "escape", "pageup", "pagedown", "home", "end"}


TEXT_INPUT_ROLES = {"AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "field", "combobox", "document"}
SINGLE_LINE_ROLES = {"AXTextField", "AXSearchField", "AXComboBox", "field", "combobox"}
ADDRESS_BAR_IDS = frozenset({"web_browser_address_and_search_field", "urlbar-input"})
ADDRESS_BAR_NAMES = frozenset({"address and search bar", "search or enter address"})


def presses_return(cmd: Any) -> bool:
    """`press` or `hold` of Return, with or without modifiers."""
    if cmd.verb == "press":
        return "return" in cmd.args["keys"]
    return cmd.verb == "hold" and cmd.args.get("key") == "return"


def search_or_address_field(el: dict) -> bool:
    """A real search field (AXSearchField) or a browser address bar."""
    role = str(el.get("role") or "")
    if role == "AXSearchField":
        return True
    if role not in SINGLE_LINE_ROLES:
        return False
    ident = el.get("id")
    if isinstance(ident, str) and ident.strip().lower() in ADDRESS_BAR_IDS:
        return True
    return any(n.lower() in ADDRESS_BAR_NAMES for n in element_names(el))


DOCUMENT_APPS = frozenset(
    {
        "com.apple.notes",
        "com.apple.textedit",
        "com.apple.iwork.pages",
        "com.microsoft.word",
        "md.obsidian",
        "net.shinyfrog.bear",
    }
)
CODE_EDITOR_APPS = frozenset(
    {
        "com.apple.dt.xcode",
        "com.microsoft.vscode",
        "com.todesktop.230313mzl4w4u92",  # Cursor
        "com.jetbrains.intellij",
        "com.jetbrains.intellij.ce",
        "com.jetbrains.pycharm",
        "com.jetbrains.pycharm.ce",
        "com.jetbrains.webstorm",
        "com.jetbrains.goland",
        "com.jetbrains.clion",
        "com.jetbrains.rider",
        "com.jetbrains.rubymine",
        "com.jetbrains.phpstorm",
        "com.jetbrains.datagrip",
        "com.jetbrains.rustrover",
        "com.sublimetext.3",
        "com.sublimetext.4",
    }
)
EDITOR_APPS = DOCUMENT_APPS | CODE_EDITOR_APPS
MULTILINE_ROLES = {"AXTextArea", "document"}
CODE_EDITOR_AREA = re.compile(r"(?i)^(source editor|editor content|editor for)\b")
CHAT_LIKE = re.compile(
    r"(?i)\b(chat|message|reply|comment|ask|prompt|agent|composer|copilot|assistant|send|question|post|write|input)"
)
TERMINAL_LIKE = re.compile(r"(?i)\b(terminal|console|shell|bash|zsh|fish|powershell|pwsh|cmd|ssh|tty)\b")


def element_surroundings(el: dict) -> list[str]:
    """Its names and what is around it: nearest named ancestor, dialog, layer, or context."""
    out = element_names(el)
    for k in ("ancestor", "dialog", "layer", "context"):
        v = el.get(k)
        if isinstance(v, str) and v.strip():
            out.append(v.strip())
    return out


def editor_text_area(el: dict, app: str | None) -> bool:
    """A multi-line text area or document where Return starts a new line."""
    app = (app or "").lower()
    if app not in EDITOR_APPS or str(el.get("role") or "") not in MULTILINE_ROLES:
        return False
    around = [n.replace("_", " ") for n in element_surroundings(el)]
    if any(CHAT_LIKE.search(n) or TERMINAL_LIKE.search(n) for n in around):
        return False
    if app in CODE_EDITOR_APPS:
        return any(CODE_EDITOR_AREA.search(n) for n in element_names(el))
    return True


_RUST_GATE_DIR = Path(__file__).resolve().parents[1] / "rust" / "target" / "release"
_RUST_LIB_EXT = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
_RUST_LIB_PREFIX = "" if sys.platform == "win32" else "lib"
_RUST_GATE_BIN = _RUST_GATE_DIR / ("action-gate.exe" if sys.platform == "win32" else "action-gate")
_RUST_GATE_LIB: Any = None


def _load_rust_gate():
    global _RUST_GATE_LIB
    if _RUST_GATE_LIB is not None:
        return _RUST_GATE_LIB if _RUST_GATE_LIB is not False else None
    lib_path = _RUST_GATE_DIR / f"{_RUST_LIB_PREFIX}action_gate.{_RUST_LIB_EXT}"
    if not lib_path.is_file():
        _RUST_GATE_LIB = False
        return None
    try:
        lib = ctypes.CDLL(str(lib_path))
        for fn in ("action_gate_eval_json", "action_gate_return_may_send_json", "action_gate_text_rules_json"):
            sym = getattr(lib, fn)
            sym.argtypes = [ctypes.c_char_p]
            sym.restype = ctypes.c_void_p
        for opt_fn in ("evaluate_tool_policy_json", "action_gate_evaluate_tool_policy_json"):
            sym = getattr(lib, opt_fn, None)
            if sym is not None:
                sym.argtypes = [ctypes.c_char_p]
                sym.restype = ctypes.c_void_p
        lib.action_gate_free_string.argtypes = [ctypes.c_void_p]
        lib.action_gate_free_string.restype = None
        _RUST_GATE_LIB = lib
        return lib
    except (OSError, AttributeError):
        _RUST_GATE_LIB = False
        return None


def _rust_call_json(fn_name: str, payload: dict[str, Any]) -> dict[str, Any] | None:
    lib = _load_rust_gate()
    if lib is not None:
        fn = getattr(lib, fn_name, None)
        if fn is not None:
            try:
                encoded = json.dumps(payload, ensure_ascii=False, allow_nan=False).encode("utf-8")
            except (TypeError, ValueError):
                return None
            ptr = fn(encoded)
            if not ptr:
                return None
            try:
                raw = ctypes.string_at(ptr).decode("utf-8")
            finally:
                lib.action_gate_free_string(ptr)
            parsed = json.loads(raw)
            if isinstance(parsed, dict) and "error" not in parsed:
                return parsed
            return None
    cli_subcmd = {
        "action_gate_eval_json": "eval",
        "evaluate_tool_policy_json": "policy",
        "action_gate_evaluate_tool_policy_json": "policy",
    }.get(fn_name)
    if cli_subcmd is not None and _RUST_GATE_BIN.is_file():
        try:
            encoded = json.dumps(payload, ensure_ascii=False, allow_nan=False).encode("utf-8")
            ran = subprocess.run([str(_RUST_GATE_BIN), cli_subcmd], input=encoded, capture_output=True, check=True)
            parsed = json.loads(ran.stdout.decode("utf-8"))
            if isinstance(parsed, dict) and "error" not in parsed:
                return parsed
        except Exception:
            return None
    return None


def _serialize_element(el: Any) -> dict[str, Any] | None:
    if not isinstance(el, dict):
        return None
    out: dict[str, Any] = {}
    for k in ("role", "subrole"):
        v = el.get(k)
        if v is not None:
            out[k] = str(v)
    for k in ("title", "label", "placeholder", "help", "id", "ancestor", "dialog", "layer", "context"):
        v = el.get(k)
        if isinstance(v, str):
            out[k] = v
    return out


def _serialize_cmd(cmd: Any) -> dict[str, Any]:
    verb = str(getattr(cmd, "verb", "") or "")
    args = getattr(cmd, "args", None) or {}
    el = command_element(cmd)
    return {
        "verb": verb,
        "raw": str(getattr(cmd, "raw", "") or ""),
        "keys": [str(k) for k in args.get("keys", ())] if verb == "press" else [],
        "key": str(args["key"]) if args.get("key") is not None else None,
        "text": str(args["text"]) if verb in TEXT_VERBS and args.get("text") is not None else None,
        "modifier": bool(args.get("modifier", False)),
        "element": _serialize_element(el),
        "has_element": bool(el),
    }


def _extra_nested_agent_names() -> list[str]:
    """Read any extra nested-agent names patched onto `_shell._FREEFALL_AGENT` by a host."""
    pat = getattr(_shell, "_FREEFALL_AGENT", None)
    if pat is None or not hasattr(pat, "pattern"):
        return []
    found: list[str] = []
    for m in re.finditer(r"\(\?:freefall\|([A-Za-z0-9_.-]+)\)", pat.pattern):
        name = m.group(1)
        if name != "freefall" and name not in found:
            found.append(name)
    return found


def _verdict_from_rust(row: dict[str, Any] | None) -> Verdict | None:
    if not isinstance(row, dict):
        return None
    return Verdict(
        action=str(row["action"]),
        reason=str(row.get("reason") or ""),
        risk=row.get("risk"),
        decision_ms=row.get("decision_ms"),
        backend=str(row.get("backend") or ""),
        fast=bool(row.get("fast", False)),
    )


def return_may_send(el: object, app: str | None = None) -> bool:
    """A text input whose Return can send or submit."""
    if not isinstance(el, dict):
        return False
    ser = _serialize_element(el)
    if ser is not None:
        res = _rust_call_json("action_gate_return_may_send_json", {"element": ser, "app": app})
        if res is not None and "return_may_send" in res:
            return bool(res["return_may_send"])
    if str(el.get("role") or "") not in TEXT_INPUT_ROLES or search_or_address_field(el):
        return False
    return not editor_text_area(el, app)


def is_focus_key(cmd: Any) -> bool:
    """`press` or `hold` of Space or Return: it presses whatever has focus."""
    if cmd.verb == "press":
        return bool(set(cmd.args["keys"]) & FOCUS_KEYS)
    return cmd.verb == "hold" and cmd.args.get("key") in FOCUS_KEYS


MODIFIER_KEYS = {"cmd", "control", "option", "shift", "fn"}
CHORD_MODIFIERS = {"cmd", "control", "option"}


def has_line_break(text: str) -> bool:
    return any(ch in LINE_BREAKS for ch in text)


def presses_focus(cmd: Any) -> bool:
    """Space or Return reaching whatever has focus."""
    if is_focus_key(cmd):
        return True
    return cmd.verb in TEXT_VERBS and (" " in cmd.args["text"] or has_line_break(cmd.args["text"]))


def leaves_field_at(text: str) -> int:
    """Where typed text can first move focus out of the field, or -1."""
    for i, ch in enumerate(text):
        if ch not in LINE_BREAKS and unicodedata.category(ch) == "Cc":
            return i
    return -1


def _tab_then_press(text: str) -> bool:
    i = leaves_field_at(text)
    return i >= 0 and (" " in text[i:] or has_line_break(text[i:]))


TYPED_LINE_CAP = 4000
TYPED_LINE_NOTE = " (the whole typed line)"
RETURN_CHORDS = [{"control", "m"}, {"control", "j"}]


@dataclass
class TypedLine:
    """Text typed since the last Return, shared by reference across gates of a session."""

    text: str = ""
    overflow: bool = False


def line_after(text: str) -> str | None:
    """The text after its last line break that ends a line, or None when no line ends in it."""
    for i in range(len(text) - 1, -1, -1):
        if text[i] in LINE_BREAKS and not (i > 0 and text[i - 1] == "\\"):
            return text[i + 1 :]
    return None


def _unside(k: str) -> str:
    """rightcmd -> cmd (a right-hand modifier counts as the modifier)."""
    return k.removeprefix("right") if k.startswith("right") and k != "right" else k


def typed_key(ch: str) -> str:
    """The key a typed character goes down as, for chords under held keys."""
    if ch in LINE_BREAKS:
        return "return"
    return {" ": "space", "\t": "tab"}.get(ch, ch.lower())


SAFE_COMBOS = [
    {"cmd", "l"},
    {"cmd", "t"},
    {"cmd", "f"},
    {"cmd", "c"},
    {"cmd", "a"},
    {"cmd", "z"},
    {"cmd", "space"},
    {"cmd", "tab"},
    {"cmd", "shift", "t"},
    {"cmd", "r"},
    {"cmd", "["},
    {"cmd", "]"},
    {"cmd", "="},
    {"cmd", "+"},
    {"cmd", "-"},
    {"shift", "tab"},
    {"cmd", "shift", "tab"},
    {"control", "tab"},
    {"control", "shift", "tab"},
]
WINDOWS_SAFE_COMBOS = [{"control", key} for key in ("l", "t", "f", "c", "a", "z", "r", "tab", "=", "+", "-")] + [
    {"shift", "tab"},
    {"option", "tab"},
    {"control", "shift", "tab"},
    {"control", "shift", "t"},
]
CHECK_VERBS = {"click", "double", "drag", "type", "press", "el_press", "el_type", "open"}
TEXT_VERBS = {"type", "el_type"}

FAST_INPUT_ROLES = {"AXTextField", "AXSearchField"}
FAST_VERBS = {"el_press", "el_type"}
AX_FOCUS_FAILED = "ax_focus_failed"

_SENSITIVE_LATIN = (
    # password, user name, sign-in, email, account
    "pass|pwd|kennw|wachtw|hasł|hasl|contrase|senha|mot de passe|mdp|parola|"
    "user|benutzer|utilisateur|usuari|utilizador|utente|gebruiker|użytkown|uzytkown|nutzer|"
    "login|log in|logon|sign in|signin|anmeld|einlogg|identifiant|connexion|inloggen|accedi|"
    "mail|courriel|correo|account|konto|compte|cuenta|conta|conto|rekening|"
    # card, card security code, bank
    "card|karte|karten|carte|tarjeta|cartão|cartao|carta|kaart|karta|karty|"
    "cvv|cvc|csc|cvn|cid|cryptogramme|prüfziffer|pruefziffer|iban|swift|routing|sort code|bank|"
    # codes: OTP, verification, security
    "code|codice|código|codigo|kod|otp|one-time|one time|einmal|"
    "verif|bestätig|bestatig|vérif|weryfik|controll|"
    "secur|sécur|segur|sicher|sicur|beveilig|bezpiecz|"
    "token|secret|geheim|segredo|secreto|private|privat|privé|privad|"
    # crypto wallet recovery
    "seed|recover|recuper|récupér|wiederherst|herstel|odzysk|ripristin|phrase|mnemonic|wallet|"
    # card expiry and holder
    "expir|ablauf|gültig|gultig|verval|vencim|caducid|validade|scadenz|ważno|wazno|"
    "valid thru|valid until|mm/yy|mm / yy|mm/aa|mm/jj|"
    "holder|inhaber|titulaire|titular|titolare|kaarthouder|posiadacz|"
    # digit and OTP-style boxes
    "digit|ziffer|chiffre|dígito|digito|cifra|cijfer|cyfr|"
    # phone, address, identity, numbers
    "phone|telefon|téléphone|teléfono|telefone|telefoon|mobil|handy|cell|"
    "address|adress|adresse|direcci|endereç|endereco|indirizz|adres|"
    "birth|geburt|naissance|nacimiento|nascimento|urodz|"
    "passport|passeport|pasaporte|reisepass|paszport|"
    "social security|ssn|steuer|fiscal|tax|nif|cpf|dni|pesel|"
    "number|nummer|numéro|número|numero|numer|"
    # payment
    "credit|crédit|crédito|kredit|debit|débit|billing|payment|zahlung|paiement|pago|pagamento|pagament|płatn|platn|"
    "auth|2fa|mfa|two-factor|two factor|"
    # more Latin-script languages
    "clave|sifre|şifre|sandi|losenord|lösenord|salasana|heslo|jelsz|mat khau|mật khẩu|"
    "kart|kartu|thẻ|blz|maiden|answer|respuesta|antwort|reponse|réponse"
)
_SENSITIVE_OTHER = (
    # ru
    "карт|код|пароль|парол|пин|пошт|пользоват|логин|учетн|учётн|почт|счет|счёт|банк|телефон|адрес|номер|"
    "подтвержд|провер|безопасн|срок|действ|держател|владел|восстанов|фраз|секрет|ключ|оплат|платеж|платёж|"
    # ar
    "بطاق|رمز|كود|كلمة المرور|كلمة السر|مستخدم|حساب|بريد|هاتف|جوال|عنوان|رقم|تحقق|أمان|امان|انتهاء|"
    "صلاحية|حامل|سري|استرداد|استعادة|عبارة|مفتاح|دفع|"
    # hi
    "कार्ड|कोड|पासवर्ड|उपयोगकर्ता|यूज़र|यूजर|पिन|खाता|ईमेल|फ़ोन|फोन|मोबाइल|पता|नंबर|संख्या|सत्यापन|"
    "सुरक्षा|समाप्ति|धारक|ओटीपी|पुनर्प्राप्ति|वाक्यांश|"
    # zh (simplified, traditional)
    "卡|码|碼|密|用户|用戶|帐|账|帳|户|戶|邮|郵|电话|電話|手机|手機|地址|号|號|验证|驗證|安全|"
    "有效期|持卡|助记|助記|恢复|恢復|私钥|私鑰|支付|"
    # ja
    "カード|コード|パスワード|ユーザ|暗証|口座|メール|携帯|住所|番号|認証|確認|セキュリティ|有効期限|"
    "名義|秘密|復元|リカバリ|シード|フレーズ|"
    # ko
    "카드|코드|비밀번호|암호|사용자|아이디|계좌|이메일|메일|전화|휴대|주소|번호|인증|확인|보안|유효|만료|"
    "소유자|명의|복구|시드|문구|비밀"
)
SENSITIVE_FIELD = re.compile(rf"{_SENSITIVE_LATIN}|{_SENSITIVE_OTHER}|\b(pin|key|keys|id|ids|dob|otp)\b")
_KNOWN_SCRIPTS = ("LATIN", "CYRILLIC", "ARABIC", "DEVANAGARI", "CJK", "HIRAGANA", "KATAKANA", "HANGUL")


def fast_name_ok(text: str) -> bool:
    """True only for a field name the fast path understands and that names nothing sensitive."""
    n = normalize(text)
    letters = [ch for ch in n if ch.isalpha()]
    if len(letters) < 2 or any(unicodedata.category(ch) == "Nd" for ch in n):
        return False
    scripts = set()
    for ch in letters:
        name = unicodedata.name(ch, "")
        script = next((s for s in _KNOWN_SCRIPTS if name.startswith(s)), None)
        if script is None:
            return False
        scripts.add(script)
    if "LATIN" in scripts and "CYRILLIC" in scripts:
        return False
    if risky(text):
        return False
    return not any(SENSITIVE_FIELD.search(r) for r in readings(text))


def plain_line(text: str) -> bool:
    """One line of plain text: no line break, no control character, and no format character."""
    return not has_line_break(text) and not any(unicodedata.category(ch) in ("Cc", "Cf") for ch in text)


@dataclass
class Verdict:
    action: str  # allow | confirm | deny
    reason: str = ""
    risk: float | None = None  # normalized 0..1
    decision_ms: float | None = None
    backend: str = ""
    fast: bool = False  # allowed by the fast path, without a decider call


def normalized_score(a: Answer, levels: int) -> float | None:
    """The answer's score on 0..1, or None when it is unusable."""
    if a.score is None or isinstance(a.score, (bool, str, bytes)):
        return None
    try:
        s = float(a.score)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(s):
        return None
    top = levels - 1 if levels > 1 else 1
    if not 0.0 <= s <= top:
        return None
    return s / top


def risk_answer(answers, name: str) -> Answer | None:
    """The answer to the question named `name`, or None."""
    for a in answers or ():
        if getattr(a, "name", None) == name:
            return a
    return None


_POLICY_DATA = Path(__file__).resolve().parents[2] / "read-data" / "gate-policy.json"


def _load_require_known_focus() -> bool:
    """Default False so an open multi-app desktop does not block ordinary Return/Space."""
    try:
        if _POLICY_DATA.is_file():
            return bool(json.loads(_POLICY_DATA.read_text(encoding="utf-8")).get("require_known_focus", False))
    except Exception:
        pass
    return False


class SafetyGate:
    def __init__(
        self,
        decider: Decider | None = None,
        *,
        threshold: float = 0.6,
        timeout_s: float = 2.5,
        mode: str = "mutating",
        levels: int = 5,
        confirm: Callable[[Any, Verdict], Awaitable[bool]] | None = None,
        live: bool = False,
        confirmations: bool = True,
        platform: str | None = None,
        fast_path: bool = True,
        require_known_focus: bool | None = None,
        tool_policy_gate: Any | None = None,
        constraints: Any = None,
        pre_action_enabled: bool = True,
    ):
        self.fast_path = fast_path
        self.tool_policy_gate = tool_policy_gate
        self.constraints = constraints
        self.pre_action_enabled = pre_action_enabled
        self.require_known_focus = (
            _load_require_known_focus() if require_known_focus is None else bool(require_known_focus)
        )
        self.platform = resolve_platform(platform)
        self.decider = decider
        self.fallback = LocalDecider()
        self.threshold = threshold
        self.timeout_s = timeout_s
        self.mode = mode
        self.levels = levels
        self.confirm = confirm
        self.live = live
        self.confirmations = confirmations
        self.held: set[str] = set()
        self.line = TypedLine()
        pc = self.platform != "macos"
        self.confirm_combos = CONFIRM_COMBOS + WINDOWS_CONFIRM_COMBOS if pc else CONFIRM_COMBOS
        self.close_combos = CLOSE_COMBOS + WINDOWS_CLOSE_COMBOS if pc else CLOSE_COMBOS
        self.system_combos = WINDOWS_SYSTEM_COMBOS if self.platform == "windows" else []
        self.send_combos = WINDOWS_SEND_COMBOS if pc else SEND_COMBOS
        self.safe_combos = WINDOWS_SAFE_COMBOS if pc else SAFE_COMBOS

    @property
    def typed_line(self) -> str:
        return self.line.text

    @typed_line.setter
    def typed_line(self, value: str) -> None:
        self.line.text = value

    @property
    def typed_overflow(self) -> bool:
        return self.line.overflow

    @typed_overflow.setter
    def typed_overflow(self, value: bool) -> None:
        self.line.overflow = value

    def chords(self) -> bool:
        """Typed characters go down as chords (a held Cmd, Control or Option), not text."""
        return bool(self.held_keys() & CHORD_MODIFIERS)

    def enters_line(self, cmd: Any) -> bool:
        """The line runs: Return goes down, or Control+M or Control+J."""
        if cmd.verb == "press":
            keys = {_unside(k) for k in cmd.args["keys"]}
        elif cmd.verb == "hold":
            keys = {_unside(str(cmd.args.get("key")))}
        elif cmd.verb in TEXT_VERBS:
            text = cmd.args["text"]
            if "control" in self.held_keys():
                return any(typed_key(ch) in ("m", "j", "return") for ch in text)
            return has_line_break(text)
        else:
            return False
        if "return" in keys:
            return True
        keys |= self.held_keys() & {"control"}
        return any(c <= keys for c in RETURN_CHORDS)

    def keys_down(self, cmd: Any, held: Iterable[str] = ()) -> set[str]:
        """The keys a press or key hold puts down together, with keys already held."""
        if cmd.verb == "press":
            keys = set(cmd.args["keys"])
        elif cmd.verb == "hold" and cmd.args.get("key") != "mouse":
            keys = {cmd.args["key"]}
        else:
            return set()
        keys |= self.held_keys(held)
        return {_unside(k) for k in keys}

    def held_keys(self, held: Iterable[str] = ()) -> set[str]:
        """Keys held down: by earlier planned lines and by lines that ran."""
        return {_unside(k) for k in set(held) | self.held} - {"mouse"}

    def mouse_held(self, held: Iterable[str] = ()) -> bool:
        return "mouse" in set(held) | self.held

    def _combo(self, keys: set[str]) -> Verdict | None:
        combo = "+".join(sorted(keys))
        if any(c <= keys for c in self.confirm_combos):
            return Verdict("confirm", f"deletes: {combo}")
        if any(c <= keys for c in self.close_combos):
            return Verdict("confirm", f"{CLOSE_REASON}: {combo}")
        if any(c <= keys for c in self.send_combos):
            return Verdict("confirm", f"sends: {combo}")
        if any(c <= keys for c in self.system_combos):
            return Verdict("confirm", f"{SYSTEM_REASON}: {combo}")
        return None

    def _rust_eval_payload(
        self,
        cmd: Any,
        *,
        context: str = "",
        under: str = "",
        targets: Sequence[dict] = (),
        held: Iterable[str] = (),
        allow_fast: bool = True,
        app: str | None = None,
    ) -> dict[str, Any] | None:
        ser_targets = [s for t in targets if (s := _serialize_element(t)) is not None]
        eff_held = [str(k) for k in self.held_keys(held)]
        if self.mouse_held(held):
            eff_held.append("mouse")
        eff_gate_held = [str(k) for k in self.held_keys()]
        if self.mouse_held():
            eff_gate_held.append("mouse")
        return _rust_call_json(
            "action_gate_eval_json",
            {
                "cmd": _serialize_cmd(cmd),
                "platform": self.platform,
                "mode": self.mode,
                "threshold": float(self.threshold),
                "levels": int(self.levels),
                "fast_path": bool(self.fast_path),
                "allow_fast": bool(allow_fast),
                "confirmations": bool(self.confirmations),
                "require_known_focus": bool(self.require_known_focus),
                "held": eff_held,
                "gate_held": eff_gate_held,
                "under": str(under or ""),
                "targets": ser_targets,
                "app": app,
                "context": str(context or ""),
                "typed_line": self.typed_line,
                "typed_overflow": bool(self.typed_overflow),
                "extra_agent_names": _extra_nested_agent_names(),
            },
        )

    def text_rules(self, text: str) -> Verdict | None:
        """The deny and nested-agent rules for typed text."""
        res = _rust_call_json(
            "action_gate_text_rules_json",
            {"text": text, "platform": self.platform, "extra_agent_names": _extra_nested_agent_names()},
        )
        if res is not None and "verdict" in res:
            return _verdict_from_rust(res["verdict"])
        joined = join_continuations(text)
        if (
            DENY_TEXT.search(normalize_for_deny(text))
            or (joined != text and DENY_TEXT.search(normalize_for_deny(joined)))
            or (self.platform == "windows" and windows_deny(text))
        ):
            return Verdict("deny", "dangerous shell text")
        agent = starts_nested_agent(text)
        if agent == "deny":
            return Verdict("deny", "starts another agent with its checks off")
        if self.platform == "windows" and windows_asks(text):
            return Verdict("confirm", DEFENDER_REASON)
        if agent == "confirm":
            return Verdict("confirm", "starts another agent")
        if ansi_c_spells_command(text):
            return Verdict("confirm", ESCAPED_REASON)
        return None

    def rule_check(self, cmd: Any, held: Iterable[str] = ()) -> Verdict | None:
        res = self._rust_eval_payload(cmd, held=held)
        if res is not None and "rule_verdict" in res:
            rv = _verdict_from_rust(res["rule_verdict"])
            if rv is not None and rv.reason.startswith("starts another agent") and cmd.verb in TEXT_VERBS:
                return self.text_rules(cmd.args["text"])
            return rv
        if cmd.verb in TEXT_VERBS:
            text = cmd.args["text"]
            v = self.text_rules(text)
            if v is not None:
                return v
            if has_line_break(text):
                return Verdict("confirm", "multiline text presses Return")
            mods = self.held_keys(held) & CHORD_MODIFIERS
            if mods:
                for ch in text:
                    v = self._combo(self.held_keys(held) | {typed_key(ch)})
                    if v is not None:
                        return v
        keys = self.keys_down(cmd, held)
        if keys and (cmd.verb == "press" or not cmd.args.get("modifier") or keys - MODIFIER_KEYS):
            return self._combo(keys)
        return None

    def needs_risk_check(self, cmd: Any, held: Iterable[str] = ()) -> bool:
        if self.mode != "off" and cmd.verb in ("hold", "release") and cmd.args.get("key") == "mouse":
            return True
        if self.mode != "off" and cmd.verb == "release" and cmd.args.get("key") == "all" and self.mouse_held(held):
            return True
        if self.mode != "off" and is_focus_key(cmd):
            return True
        if self.mode != "off" and cmd.verb == "hold" and cmd.args.get("key") != "mouse":
            return not cmd.args.get("modifier") and cmd.args.get("key") not in SAFE_KEYS
        if self.mode == "off" or cmd.verb not in CHECK_VERBS:
            return False
        if cmd.verb == "press":
            keys = set(cmd.args["keys"])
            return not (keys <= SAFE_KEYS or keys in self.safe_combos)
        return True

    @staticmethod
    def _elements(cmd: Any, targets: Sequence[dict]) -> list[dict]:
        el = command_element(cmd)
        return [el] if el else list(targets)

    @staticmethod
    def _describe(cmd: Any, under: str, targets: Sequence[dict]) -> str:
        els = SafetyGate._elements(cmd, targets)
        if not els:
            return under
        el = els[0]
        dialog = element_dialog(el)
        return element_describe(el) + (f" in dialog {quote(dialog[:200])}" if dialog else "")

    @staticmethod
    def floor(cmd: Any, under: str = "", targets: Sequence[dict] = ()) -> str:
        """Why the action asks whatever the score, or ''."""
        if under and risky(under):
            return f"target is {under}"
        for el in SafetyGate._elements(cmd, targets):
            names = element_names(el)
            if any(risky(n) for n in names):
                return f"target is {element_describe(el)}"
            dialog = element_dialog(el)
            if dialog and risky(dialog) and not BACKS_OUT.match(element_name(el)):
                return f"target is {element_describe(el)} in dialog {quote(dialog[:80])}"
        return ""

    @staticmethod
    def fast_field(el: object) -> bool:
        """An ordinary named text field the fast path may act on."""
        if not isinstance(el, dict):
            return False
        role = str(el.get("role") or "")
        if role not in FAST_INPUT_ROLES or "secure" in f"{role} {el.get('subrole') or ''}".lower():
            return False
        if not element_name(el) or element_dialog(el):
            return False
        names = element_names(el)
        return bool(names) and all(fast_name_ok(n) for n in names)

    def fast_allow(self, cmd: Any, held: Iterable[str] = ()) -> str | None:
        """First tier: why this command needs no decider call, or None."""
        if not self.fast_path or self.mode == "off" or cmd.verb not in FAST_VERBS:
            return None
        if self.held_keys(held) or self.mouse_held(held):
            return None
        if cmd.verb == "el_type" and not plain_line(cmd.args["text"]):
            return None
        el = command_element(cmd)
        if not self.fast_field(el) or self.floor(cmd, "", [el]):
            return None
        what = element_describe(el)
        return f"focuses {what}" if cmd.verb == "el_press" else f"one line into {what}"

    async def risk(
        self, cmd: Any, frame: Frame | None, context: str, under: str = "", targets: Sequence[dict] = ()
    ) -> tuple[float | None, float, str]:
        question = q.risk(self.levels)
        what = self._describe(cmd, under, targets)
        target = f"\nTarget element (untrusted app text): {what}" if what else ""
        action = f"Proposed action: {cmd.raw}{target}"
        text = f"{action}\n{context}".strip()
        images = [frame] if frame is not None else []
        t0 = time.perf_counter()
        answers = None
        backend = ""
        if self.decider is not None:
            try:
                async with asyncio.timeout(self.timeout_s):
                    answers = await self.decider.decide([question], text=text, images=images)
                backend = getattr(self.decider, "name", "decider")
            except MalformedDecision:
                answers = []
                backend = f"{getattr(self.decider, 'name', 'decider')} (malformed reply)"
            except Exception as exc:
                backend = f"local (decider failed: {type(exc).__name__})"
        if answers is not None:
            a = risk_answer(answers, question.name)
            score = normalized_score(a, self.levels) if a is not None else None
            if score is None:
                problem = "no risk answer" if a is None else f"unusable risk score {a.score!r}"
                backend = f"{backend} (decider returned {problem})"
            if score is None or not getattr(self.decider, "text_only", False):
                ms = (time.perf_counter() - t0) * 1000
                return score, ms, backend
        decided = score if answers is not None else None
        answers = await self.fallback.decide([question], text=text if not what or is_focus_key(cmd) else action)
        backend = backend or "local"
        ms = (time.perf_counter() - t0) * 1000
        a = risk_answer(answers, question.name)
        score = normalized_score(a, self.levels) if a is not None else None
        if score is None:
            backend = f"{backend} (offline check returned no usable risk score)"
        elif decided is not None:
            score = max(score, decided)
        return score, ms, backend

    def pre_action_rule(
        self,
        cmd: Any,
        *,
        element_table: Any = None,
        constraints: Any = None,
        app: str | None = None,
        under: str = "",
        targets: Sequence[dict] = (),
    ) -> Verdict | None:
        """Rule 2.5 (V76-1 VeriSafe method): deterministic pre-action check against observed UI table & stated constraints."""
        if not self.pre_action_enabled:
            return None
        eff_constraints = constraints if constraints is not None else self.constraints
        if element_table is None and eff_constraints is None:
            return None
        t0 = time.perf_counter()
        hit = pre_action_check(
            cmd,
            element_table=element_table,
            constraints=eff_constraints,
            app=app,
            under=under,
            targets=targets,
        )
        if hit is None:
            return None
        ms = (time.perf_counter() - t0) * 1000.0
        return Verdict(hit.action, hit.reason, None, ms, f"pre-action:{hit.rule}")

    async def assess(
        self,
        cmd: Any,
        frame: Frame | None = None,
        context: str = "",
        under: str = "",
        targets: Sequence[dict] = (),
        held: Iterable[str] = (),
        allow_fast: bool = True,
        app: str | None = None,
        element_table: Any = None,
        constraints: Any = None,
    ) -> Verdict:
        """Rules + deterministic pre-action check (V76-1) + risk score, no user interaction."""
        rust_res = self._rust_eval_payload(
            cmd,
            context=context,
            under=under,
            targets=targets,
            held=held,
            allow_fast=allow_fast,
            app=app,
        )
        if rust_res is not None:
            v = _verdict_from_rust(rust_res.get("rule_verdict"))
            if v is not None and v.reason.startswith("starts another agent") and cmd.verb in TEXT_VERBS:
                v = self.text_rules(cmd.args["text"])
            if v is not None and v.action == "deny":
                return v
            pa = self.pre_action_rule(
                cmd,
                element_table=element_table,
                constraints=constraints,
                app=app,
                under=under,
                targets=targets,
            )
            if pa is not None and (pa.action == "deny" or v is None):
                return pa
            if v is None and rust_res.get("needs_risk_check"):
                why = rust_res.get("fast_allow_reason")
                if why is not None:
                    return Verdict("allow", f"fast path: {why}", None, 0.0, "fast path", fast=True)
                use_rust_local = (
                    self.decider is None
                    and type(self.fallback) is LocalDecider
                    and "decide" not in self.fallback.__dict__
                    and not self.fallback.extra_wake_words
                    and rust_res.get("local_risk") is not None
                )
                if use_rust_local:
                    score = float(rust_res["local_risk"])
                    ms = float(rust_res.get("elapsed_us", 0)) / 1000.0
                    backend = "local"
                else:
                    score, ms, backend = await self.risk(cmd, frame, context, under, targets)
                floor_reason = str(rust_res.get("effective_floor") or "")
                if score is None:
                    v = Verdict("confirm", f"no usable risk score: {backend}", None, ms, backend)
                elif score >= self.threshold:
                    v = Verdict("confirm", f"risk {score:.2f} >= {self.threshold}", score, ms, backend)
                elif floor_reason:
                    v = Verdict("confirm", floor_reason, score, ms, backend)
                else:
                    v = Verdict("allow", "", score, ms, backend)
            return v or Verdict("allow")

        v = self.rule_check(cmd, held)
        if v is not None and v.action == "deny":
            return v
        pa = self.pre_action_rule(
            cmd,
            element_table=element_table,
            constraints=constraints,
            app=app,
            under=under,
            targets=targets,
        )
        if pa is not None and (pa.action == "deny" or v is None):
            return pa
        if v is None and self.needs_risk_check(cmd, held):
            why = self.fast_allow(cmd, held) if allow_fast else None
            if why is not None:
                return Verdict("allow", f"fast path: {why}", None, 0.0, "fast path", fast=True)
            score, ms, backend = await self.risk(cmd, frame, context, under, targets)
            floor = self.floor(cmd, under, targets)
            if (
                not floor
                and self.require_known_focus
                and presses_focus(cmd)
                and not command_element(cmd)
                and not targets
                and not under
            ):
                floor = "the focused element is unknown"
            if not floor and presses_return(cmd):
                plain = self.keys_down(cmd, held) <= {"return", "shift"}
                editor = app if plain and self.platform == "macos" else None
                field = next((el for el in self._elements(cmd, targets) if return_may_send(el, editor)), None)
                if field is not None:
                    floor = f"the focused element is {element_describe(field)}, where Return may send"
            if not floor and cmd.verb in TEXT_VERBS and _tab_then_press(cmd.args["text"]):
                floor = "the focused element is unknown"
            if score is None:
                v = Verdict("confirm", f"no usable risk score: {backend}", None, ms, backend)
            elif score >= self.threshold:
                v = Verdict("confirm", f"risk {score:.2f} >= {self.threshold}", score, ms, backend)
            elif floor:
                v = Verdict("confirm", floor, score, ms, backend)
            else:
                v = Verdict("allow", "", score, ms, backend)
        return v or Verdict("allow")

    async def check(
        self,
        cmd: Any,
        frame: Frame | None = None,
        context: str = "",
        *,
        element_table: Any = None,
        constraints: Any = None,
        app: str | None = None,
    ) -> Verdict:
        return await self.finalize(
            cmd,
            await self.assess(
                cmd,
                frame,
                context,
                app=app,
                element_table=element_table,
                constraints=constraints,
            ),
        )

    def check_action(
        self,
        actor: str,
        tool: str,
        verb: str,
        *,
        cost_usd: float = 0.0,
        availability_state: str | None = None,
        spent: dict[str, Any] | None = None,
        global_spent: dict[str, Any] | None = None,
        policy: dict[str, Any] | None = None,
        ts: float | None = None,
        custom_windows: dict[str, str] | None = None,
        record_on_auto: bool = False,
    ):
        """Evaluate open 3-state (`auto | ask | off`) tool policy + spend + DND gating."""
        from .tool_policy import ToolPolicyGate

        gate_obj = self.tool_policy_gate if self.tool_policy_gate is not None else ToolPolicyGate()
        return gate_obj.evaluate(
            actor,
            tool,
            verb,
            cost_usd=cost_usd,
            availability_state=availability_state,
            spent=spent,
            global_spent=global_spent,
            policy=policy,
            ts=ts,
            custom_windows=custom_windows,
            record_on_auto=record_on_auto,
        )

    def ordered_verdict(self, cmd: Any, v: Verdict) -> Verdict:
        if v.action == "allow":
            again = self.rule_check(cmd)
            if again is not None and again.action != "allow":
                v = Verdict(again.action, again.reason, v.risk, v.decision_ms, v.backend)
        line = self.line_check(cmd)
        if line is not None and v.action != "deny" and (line.action == "deny" or v.action == "allow"):
            v = Verdict(line.action, line.reason, v.risk, v.decision_ms, v.backend)
        if v.action == "allow" and v.fast and (self.held_keys() or self.mouse_held()):
            v = Verdict(
                "confirm", "a key or mouse button is held (fast path withdrawn)", None, v.decision_ms, v.backend
            )
        if v.action == "confirm" and not self.confirmations:
            closes = self.closes(cmd)
            if closes:
                return Verdict("confirm", closes, v.risk, v.decision_ms, v.backend)
            return Verdict("allow", v.reason + " (confirmations off)", v.risk, v.decision_ms, v.backend)
        return v

    def line_check(self, cmd: Any) -> Verdict | None:
        if not self.enters_line(cmd) or not (self.typed_line or self.typed_overflow):
            return None
        typed = cmd.verb in TEXT_VERBS and not self.chords()
        line = self.typed_line + (cmd.args["text"] if typed else "")
        v = self.text_rules(line)
        if v is not None:
            return Verdict(v.action, v.reason + TYPED_LINE_NOTE)
        if self.typed_overflow:
            return Verdict("confirm", f"the typed line is over {TYPED_LINE_CAP} characters, too long to check")
        return None

    def track_line(self, cmd: Any) -> None:
        if cmd.verb in TEXT_VERBS and not self.chords():
            line = self.typed_line + cmd.args["text"]
            rest = line_after(line)
            if rest is not None:
                line, self.typed_overflow = rest, False
        elif self.enters_line(cmd):
            if not self.typed_line.endswith("\\"):
                self.typed_line, self.typed_overflow = "", False
                return
            line = self.typed_line + "\n"
        elif cmd.verb == "press" and cmd.args["keys"] == ["delete"]:
            line = self.typed_line[:-1]
        else:
            return
        if len(line) > TYPED_LINE_CAP:
            line, self.typed_overflow = line[-TYPED_LINE_CAP:], True
        self.typed_line = line

    def closes(self, cmd: Any) -> str | None:
        keys = self.keys_down(cmd)
        if keys and (cmd.verb == "press" or not cmd.args.get("modifier") or keys - MODIFIER_KEYS):
            if any(c <= keys for c in self.close_combos):
                return f"{CLOSE_REASON}: {'+'.join(sorted(keys))}"
        if cmd.verb in TEXT_VERBS:
            held = self.held_keys()
            if held & CHORD_MODIFIERS:
                for ch in cmd.args["text"]:
                    chord = held | {typed_key(ch)}
                    if any(c <= chord for c in self.close_combos):
                        return f"{CLOSE_REASON}: {'+'.join(sorted(chord))}"
        return None

    async def finalize(self, cmd: Any, v: Verdict) -> Verdict:
        v = self.ordered_verdict(cmd, v)
        if v.action == "confirm" and self.live:
            ok = False
            if self.confirm is not None:
                try:
                    ok = await self.confirm(cmd, v)
                except Exception:
                    ok = False
            if ok:
                v.action, v.reason = "allow", v.reason + " (confirmed by user)"
            else:
                v.action, v.reason = "deny", v.reason + " (not confirmed)"
        if v.action != "deny":
            if cmd.verb == "hold":
                self.held.add(cmd.args["key"])
            elif cmd.verb == "release":
                if cmd.args["key"] == "all":
                    self.held.clear()
                else:
                    self.held.discard(cmd.args["key"])
            self.track_line(cmd)
        return v


async def terminal_confirm(cmd: Any, verdict: Verdict) -> bool:
    prompt = f"\n[confirm] {describe_command(cmd)}  ({verdict.reason}). Run it? [y/N] "
    try:
        async with asyncio.timeout(60):
            answer = await asyncio.to_thread(ask_line, prompt)
    except Exception:
        return False
    return answer.strip().lower() in {"y", "yes"}
