"""Open 3-state (`auto | ask | off`) tool policy evaluator and monotonic spend ledger.

Pure universal DATA-driven gate bridging to native Rust `evaluate_tool_policy_json`
(`<10 us` per check), with optional append-only JSONL monotonic spend tracking.
Zero hardcoded tool names, zero closed enums, zero product coupling.
"""

from __future__ import annotations

import datetime as _dt
import json
import math
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from . import gate as _gate

DEFAULT_TOOL_POLICIES_PATH = Path(__file__).resolve().parents[2] / "read-data" / "tool-policies.json"
_FLOAT_EPS = 1e-9


def _utc_window_keys(ts: float | None = None) -> tuple[str, str, str]:
    dt = _dt.datetime.fromtimestamp(time.time() if ts is None else float(ts), tz=_dt.timezone.utc)
    iso_year, iso_week, _ = dt.isocalendar()
    return (
        dt.strftime("%Y-%m-%d"),
        f"{iso_year:04d}-W{iso_week:02d}",
        dt.strftime("%Y-%m"),
    )


def _validate_non_negative_cost(cost_usd: float) -> float:
    if isinstance(cost_usd, bool):
        raise ValueError("cost_usd must be a finite non-negative number, not bool")
    val = float(cost_usd)
    if not math.isfinite(val) or val < 0.0:
        raise ValueError(f"cost_usd must be finite and >= 0, got {cost_usd!r}")
    return val


@dataclass
class PaymentApprovalGrant:
    """Explicit owner-issued payment approval record (V72-2d)."""

    approval_kind: str
    granted_by: str
    granted_by_role: str = "owner"
    grant_id: str = ""
    max_amount_usd: float | None = None
    allowed_tool_pattern: str = "*"
    allowed_merchant: str | None = None
    issued_at: float | None = None
    expires_at: float | None = None
    owner_actor_id: str | None = None


@dataclass
class PaymentApprovalResult:
    allowed: bool
    approval_kind: str
    is_purchase_action: bool
    reason: str
    refusal_code: str | None = None
    grant_id: str | None = None
    elapsed_us: int = 0

    def to_dict(self) -> dict[str, Any]:
        return {
            "allowed": self.allowed,
            "approval_kind": self.approval_kind,
            "is_purchase_action": self.is_purchase_action,
            "reason": self.reason,
            "refusal_code": self.refusal_code,
            "grant_id": self.grant_id,
            "elapsed_us": int(self.elapsed_us),
        }


@dataclass
class ToolPolicyDecision:
    decision: str  # "auto" | "ask" | "off"
    matched_rule_id: str | None = None
    budget_remaining: dict[str, float | None] = field(
        default_factory=lambda: {"daily": None, "weekly": None, "monthly": None}
    )
    reason: str = ""
    elapsed_us: int = 0
    approval_kind: str | None = None

    def to_dict(self) -> dict[str, Any]:
        out = {
            "decision": self.decision,
            "matched_rule_id": self.matched_rule_id,
            "budget_remaining": dict(self.budget_remaining),
            "reason": self.reason,
            "elapsed_us": int(self.elapsed_us),
        }
        if self.approval_kind is not None:
            out["approval_kind"] = self.approval_kind
        return out


class SpendLedger:
    """Monotonic spend ledger tracking per-actor and global spend across time and custom windows.

    Totals in any `(scope, window, bucket)` are strictly non-decreasing. When backed by a
    JSONL file (`path`), new records are appended atomically and cached in memory by file
    `(mtime_ns, size)` so reads stay O(1) without rescanning disk.
    """

    def __init__(self, path: Path | str | None = None):
        self.path: Path | None = Path(path) if path is not None else None
        self._actor_totals: dict[tuple[str, str, str], float] = {}
        self._global_totals: dict[tuple[str, str], float] = {}
        self._loaded_stat: tuple[int, int] | None = None
        if self.path is not None and self.path.is_file():
            self._reload_from_disk()

    def _sync_from_disk(self) -> None:
        if self.path is None or not self.path.is_file():
            return
        st = self.path.stat()
        sig = (st.st_mtime_ns, st.st_size)
        if sig != self._loaded_stat:
            self._reload_from_disk()

    def _reload_from_disk(self) -> None:
        if self.path is None or not self.path.is_file():
            return
        st = self.path.stat()
        self._actor_totals.clear()
        self._global_totals.clear()
        with self.path.open("r", encoding="utf-8") as fh:
            for line in fh:
                raw = line.strip()
                if not raw:
                    continue
                try:
                    row = json.loads(raw)
                except json.JSONDecodeError:
                    continue
                if not isinstance(row, dict):
                    continue
                cost = row.get("cost_usd", 0.0)
                if isinstance(cost, bool):
                    continue
                try:
                    cost_f = float(cost)
                except (TypeError, ValueError):
                    continue
                if not math.isfinite(cost_f) or cost_f < 0.0:
                    continue
                actor = str(row.get("actor") or "")
                ts = row.get("ts")
                buckets = row.get("buckets")
                if isinstance(buckets, dict):
                    self._apply_buckets(actor, cost_f, buckets)
                else:
                    d_key, w_key, m_key = _utc_window_keys(ts if isinstance(ts, (int, float)) else None)
                    self._apply_buckets(actor, cost_f, {"daily": d_key, "weekly": w_key, "monthly": m_key})
        self._loaded_stat = (st.st_mtime_ns, st.st_size)

    def _apply_buckets(self, actor: str, cost_usd: float, buckets: dict[str, Any]) -> None:
        for win_name, bucket_key in buckets.items():
            w = str(win_name)
            b = str(bucket_key)
            akey = (actor, w, b)
            gkey = (w, b)
            self._actor_totals[akey] = self._actor_totals.get(akey, 0.0) + cost_usd
            self._global_totals[gkey] = self._global_totals.get(gkey, 0.0) + cost_usd

    def record(
        self,
        actor: str,
        tool: str,
        verb: str,
        cost_usd: float,
        *,
        ts: float | None = None,
        custom_windows: dict[str, str] | None = None,
        decision: str | None = None,
        matched_rule_id: str | None = None,
    ) -> dict[str, Any]:
        """Record a monotonic non-negative spend entry and return updated actor spend snapshot."""
        self._sync_from_disk()
        val = _validate_non_negative_cost(cost_usd)
        now = time.time() if ts is None else float(ts)
        d_key, w_key, m_key = _utc_window_keys(now)
        buckets: dict[str, str] = {"daily": d_key, "weekly": w_key, "monthly": m_key}
        if custom_windows:
            for k, v in custom_windows.items():
                buckets[str(k)] = str(v)

        entry = {
            "ts": now,
            "actor": str(actor),
            "tool": str(tool),
            "verb": str(verb),
            "cost_usd": val,
            "buckets": buckets,
        }
        if decision is not None:
            entry["decision"] = str(decision)
        if matched_rule_id is not None:
            entry["matched_rule_id"] = str(matched_rule_id)

        if self.path is not None:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            with self.path.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(entry, ensure_ascii=False, separators=(",", ":")) + "\n")
                fh.flush()
            st = self.path.stat()
            self._loaded_stat = (st.st_mtime_ns, st.st_size)

        self._apply_buckets(str(actor), val, buckets)
        return self.actor_spent(str(actor), ts=now, custom_windows=custom_windows)

    def actor_spent(
        self,
        actor: str,
        *,
        ts: float | None = None,
        custom_windows: dict[str, str] | None = None,
    ) -> dict[str, Any]:
        self._sync_from_disk()
        d_key, w_key, m_key = _utc_window_keys(ts)
        actor_s = str(actor)
        windows: dict[str, float] = {}
        if custom_windows:
            for k, b in custom_windows.items():
                windows[str(k)] = self._actor_totals.get((actor_s, str(k), str(b)), 0.0)
        return {
            "daily": self._actor_totals.get((actor_s, "daily", d_key), 0.0),
            "weekly": self._actor_totals.get((actor_s, "weekly", w_key), 0.0),
            "monthly": self._actor_totals.get((actor_s, "monthly", m_key), 0.0),
            "windows": windows,
        }

    def global_spent(
        self,
        *,
        ts: float | None = None,
        custom_windows: dict[str, str] | None = None,
    ) -> dict[str, Any]:
        self._sync_from_disk()
        d_key, w_key, m_key = _utc_window_keys(ts)
        windows: dict[str, float] = {}
        if custom_windows:
            for k, b in custom_windows.items():
                windows[str(k)] = self._global_totals.get((str(k), str(b)), 0.0)
        return {
            "daily": self._global_totals.get(("daily", d_key), 0.0),
            "weekly": self._global_totals.get(("weekly", w_key), 0.0),
            "monthly": self._global_totals.get(("monthly", m_key), 0.0),
            "windows": windows,
        }


# ------------------------------------------------------------------ Pure-Python Parity Fallback


def _glob_match_py(pattern: str, text: str) -> bool:
    if pattern == "*":
        return True
    pat = pattern.lower()
    txt = text.lower()
    pi = ti = 0
    star_pi = -1
    star_ti = 0
    while ti < len(txt):
        if pi < len(pat) and (pat[pi] == "?" or pat[pi] == txt[ti]):
            pi += 1
            ti += 1
        elif pi < len(pat) and pat[pi] == "*":
            star_pi = pi
            pi += 1
            star_ti = ti
        elif star_pi != -1:
            pi = star_pi + 1
            star_ti += 1
            ti = star_ti
        else:
            return False
    while pi < len(pat) and pat[pi] == "*":
        pi += 1
    return pi == len(pat)


def _specificity_py(pat: str) -> int:
    if pat == "*":
        return 0
    has_wc = False
    lit = 0
    for ch in pat:
        if ch in ("*", "?"):
            has_wc = True
        else:
            lit += 1
    return (10_000 + lit) if not has_wc else (lit * 10)


_MODE_RANK = {"auto": 0, "allow_auto": 0, "ask": 1, "ask_confirm": 1, "off": 2, "deny_off": 2}
_RANK_NAME = {0: "auto", 1: "ask", 2: "off"}


def _parse_mode_py(raw: str, fallback: int = 1) -> tuple[int, bool]:
    key = str(raw or "").strip().lower()
    if key in _MODE_RANK:
        return _MODE_RANK[key], True
    return fallback, False


def _round_usd_py(val: float) -> float:
    if not math.isfinite(val) or val <= 0.0:
        return 0.0
    r = round(val, 9)
    return 0.0 if r == 0.0 else r


def _evaluate_tool_policy_py(payload: dict[str, Any], default_policy_table: dict[str, Any]) -> dict[str, Any]:
    t0 = time.perf_counter()
    pol = payload.get("policy") or default_policy_table
    cost_usd = float(payload.get("cost_usd", 0.0))
    if not math.isfinite(cost_usd) or cost_usd < 0.0:
        return {
            "decision": "off",
            "matched_rule_id": None,
            "budget_remaining": {"daily": None, "weekly": None, "monthly": None},
            "reason": "invalid cost_usd (must be finite and >= 0)",
            "elapsed_us": int((time.perf_counter() - t0) * 1_000_000),
        }

    actor = str(payload.get("actor") or "")
    tool = str(payload.get("tool") or "")
    verb = str(payload.get("verb") or "")
    avail = payload.get("availability_state")
    spent = payload.get("spent") or {}
    global_spent = payload.get("global_spent")

    def _valid_snap(snap: dict[str, Any]) -> bool:
        for k in ("daily", "weekly", "monthly"):
            v = float(snap.get(k, 0.0))
            if not math.isfinite(v) or v < 0.0:
                return False
        for v in (snap.get("windows") or {}).values():
            vf = float(v)
            if not math.isfinite(vf) or vf < 0.0:
                return False
        return True

    if not _valid_snap(spent) or (global_spent is not None and not _valid_snap(global_spent)):
        return {
            "decision": "off",
            "matched_rule_id": None,
            "budget_remaining": {"daily": None, "weekly": None, "monthly": None},
            "reason": "invalid spend snapshot (values must be finite and >= 0)",
            "elapsed_us": int((time.perf_counter() - t0) * 1_000_000),
        }

    reasons: list[str] = []
    best_idx = -1
    best_key: tuple[int, int, int] | None = None
    rules = pol.get("rules") or []
    for idx, rule in enumerate(rules):
        ap = str(rule.get("actor_pattern", "*"))
        tp = str(rule.get("tool_pattern", "*"))
        vp = str(rule.get("verb_pattern", "*"))
        if _glob_match_py(ap, actor) and _glob_match_py(tp, tool) and _glob_match_py(vp, verb):
            spec = _specificity_py(ap) + _specificity_py(tp) + _specificity_py(vp)
            rank, _ = _parse_mode_py(rule.get("mode", "ask"), 1)
            key = (int(rule.get("priority", 0)), spec, rank)
            if best_key is None or key > best_key:
                best_key = key
                best_idx = idx

    matched_rule: dict[str, Any] | None = None
    matched_rule_id: str | None = None
    if best_idx >= 0:
        matched_rule = rules[best_idx]
        rid = str(matched_rule.get("id") or "").strip() or f"rule[{best_idx}]"
        matched_rule_id = rid
        decision, valid = _parse_mode_py(matched_rule.get("mode", "ask"), 1)
        if valid:
            reasons.append(f"matched rule '{rid}' ({_RANK_NAME[decision]})")
        else:
            reasons.append(f"rule '{rid}' has unrecognized mode '{matched_rule.get('mode')}'; defaulted to ask")
    else:
        decision, valid = _parse_mode_py(pol.get("default_policy", "ask"), 1)
        if valid:
            reasons.append(f"default policy ({_RANK_NAME[decision]})")
        else:
            reasons.append("unrecognized default_policy defaulted to ask")

    dnd_states = pol.get("dnd_states") or ["dnd", "lock"]
    if matched_rule is not None and bool(matched_rule.get("require_not_dnd", False)) and avail:
        state = str(avail).strip()
        if state and any(_glob_match_py(str(p), state) for p in dnd_states):
            on_dnd = matched_rule.get("on_dnd") or pol.get("on_dnd") or "off"
            dnd_rank, _ = _parse_mode_py(str(on_dnd), 2)
            decision = max(decision, dnd_rank)
            reasons.append(
                f"availability state '{state}' gates rule '{matched_rule_id}' (require_not_dnd -> {_RANK_NAME[dnd_rank]})"
            )

    if matched_rule is not None and matched_rule.get("max_cost_usd_per_call") is not None:
        cap = float(matched_rule["max_cost_usd_per_call"])
        if not math.isfinite(cap) or cap < 0.0:
            decision = 2
            reasons.append("invalid max_cost_usd_per_call in matched rule")
        elif cost_usd > cap + _FLOAT_EPS:
            esc, _ = _parse_mode_py(str(matched_rule.get("on_cost_exceed") or "ask"), 1)
            decision = max(decision, esc)
            reasons.append(
                f"call cost ${cost_usd:.4f} exceeds per-call limit ${cap:.4f} (-> {_RANK_NAME[esc]})"
            )

    matching_budgets = [
        b
        for b in (pol.get("budgets") or [])
        if _glob_match_py(str(b.get("actor_pattern", "*")), actor)
        and _glob_match_py(str(b.get("tool_pattern", "*")), tool)
    ]

    def _select_snap(b: dict[str, Any]) -> dict[str, Any]:
        scope = str(b.get("scope") or "").strip().lower()
        is_global = scope == "global" or (scope != "actor" and str(b.get("actor_pattern", "*")) == "*")
        if is_global and global_spent is not None:
            return global_spent
        return spent

    def _spent_for(snap: dict[str, Any], win: str) -> float:
        if win in ("daily", "weekly", "monthly"):
            return float(snap.get(win, 0.0))
        return float((snap.get("windows") or {}).get(win, 0.0))

    for b in matching_budgets:
        snap = _select_snap(b)
        bid = str(b.get("id") or "").strip() or str(b.get("actor_pattern", "*"))
        on_exc, _ = _parse_mode_py(str(b.get("on_exceed", "ask")), 1)
        checks: list[tuple[str, float]] = []
        for win_name, field_name in (("daily", "daily_usd"), ("weekly", "weekly_usd"), ("monthly", "monthly_usd")):
            if b.get(field_name) is not None:
                checks.append((win_name, float(b[field_name])))
        for wname, wlim in (b.get("window_limits") or {}).items():
            checks.append((str(wname), float(wlim)))
        for wname, lim in checks:
            if not math.isfinite(lim) or lim < 0.0:
                decision = 2
                reasons.append(f"budget '{bid}' has invalid {wname} limit")
                continue
            cur = _spent_for(snap, wname)
            if cur + cost_usd > lim + _FLOAT_EPS:
                decision = max(decision, on_exc)
                reasons.append(
                    f"{wname} budget '{bid}' exceeded: spent ${cur:.4f} + cost ${cost_usd:.4f} > limit ${lim:.4f} (-> {_RANK_NAME[on_exc]})"
                )

    applied = cost_usd if decision == 0 else 0.0
    rem: dict[str, float | None] = {"daily": None, "weekly": None, "monthly": None}
    for b in matching_budgets:
        snap = _select_snap(b)
        for win_name, field_name in (("daily", "daily_usd"), ("weekly", "weekly_usd"), ("monthly", "monthly_usd")):
            if b.get(field_name) is not None:
                lim = float(b[field_name])
                if math.isfinite(lim) and lim >= 0.0:
                    r = _round_usd_py(lim - (_spent_for(snap, win_name) + applied))
                    rem[win_name] = r if rem[win_name] is None else min(rem[win_name], r)
        for wname, wlim in (b.get("window_limits") or {}).items():
            lim = float(wlim)
            if math.isfinite(lim) and lim >= 0.0:
                r = _round_usd_py(lim - (_spent_for(snap, str(wname)) + applied))
                prev = rem.get(str(wname))
                rem[str(wname)] = r if prev is None else min(prev, r)

    return {
        "decision": _RANK_NAME[decision],
        "matched_rule_id": matched_rule_id,
        "budget_remaining": rem,
        "reason": "; ".join(reasons),
        "elapsed_us": int((time.perf_counter() - t0) * 1_000_000),
    }


def is_purchase_action(tool: str, verb: str, policy: dict[str, Any] | None = None) -> bool:
    """Return True if (tool, verb) matches the open DATA payment_approval purchase patterns."""
    pol = policy if policy is not None else json.loads(DEFAULT_TOOL_POLICIES_PATH.read_text(encoding="utf-8"))
    cfg = pol.get("payment_approval") or {}
    tool_s = str(tool or "")
    verb_s = str(verb or "")
    for pat in cfg.get("purchase_tool_patterns") or ():
        if _glob_match_py(str(pat), tool_s):
            return True
    for pat in cfg.get("purchase_verb_patterns") or ():
        if _glob_match_py(str(pat), verb_s):
            return True
    return False


def check_payment_approval(
    actor: str,
    tool: str,
    verb: str,
    *,
    amount_usd: float = 0.0,
    merchant: str | None = None,
    approval: PaymentApprovalGrant | dict[str, Any] | None = None,
    owner_actor_id: str | None = None,
    now: float | None = None,
    policy: dict[str, Any] | None = None,
) -> PaymentApprovalResult:
    """Enforce V72-2d: agent purchases require explicit owner grant with approval_kind='payment'."""
    t0 = time.perf_counter()
    pol = policy if policy is not None else json.loads(DEFAULT_TOOL_POLICIES_PATH.read_text(encoding="utf-8"))
    cfg = pol.get("payment_approval") or {}
    required_kind = str(cfg.get("approval_kind") or "payment")
    refusals = cfg.get("refusal_reasons") or {}

    if not is_purchase_action(tool, verb, pol):
        return PaymentApprovalResult(
            allowed=True,
            approval_kind=required_kind,
            is_purchase_action=False,
            reason="not a purchase action",
            elapsed_us=int((time.perf_counter() - t0) * 1_000_000),
        )

    def _refuse(code: str, fallback: str, grant_id: str | None = None) -> PaymentApprovalResult:
        return PaymentApprovalResult(
            allowed=False,
            approval_kind=required_kind,
            is_purchase_action=True,
            reason=str(refusals.get(code) or fallback),
            refusal_code=code,
            grant_id=grant_id,
            elapsed_us=int((time.perf_counter() - t0) * 1_000_000),
        )

    if isinstance(amount_usd, bool) or not math.isfinite(float(amount_usd)) or float(amount_usd) < 0.0:
        return _refuse("amount_exceeded", "Purchase refused: invalid purchase amount.")
    amt = float(amount_usd)

    if approval is None:
        return _refuse(
            "missing_grant",
            f"Purchase refused: requires approval_kind='{required_kind}' granted by owner.",
        )

    if isinstance(approval, PaymentApprovalGrant):
        g_kind = approval.approval_kind
        g_by = approval.granted_by
        g_role = approval.granted_by_role
        g_id = approval.grant_id or None
        g_cap = approval.max_amount_usd
        g_tool_pat = approval.allowed_tool_pattern
        g_merchant = approval.allowed_merchant
        g_exp = approval.expires_at
        g_owner_id = approval.owner_actor_id
    elif isinstance(approval, dict):
        g_kind = str(approval.get("approval_kind") or "")
        g_by = str(approval.get("granted_by") or "")
        g_role = str(approval.get("granted_by_role") or "")
        g_id = str(approval.get("grant_id") or "") or None
        g_cap = approval.get("max_amount_usd")
        g_tool_pat = str(approval.get("allowed_tool_pattern") or "*")
        g_merchant = approval.get("allowed_merchant")
        g_exp = approval.get("expires_at")
        g_owner_id = approval.get("owner_actor_id")
    else:
        return _refuse("missing_grant", "Purchase refused: malformed approval grant.")

    if str(g_kind).strip().lower() != required_kind.lower():
        return _refuse("wrong_approval_kind", f"Purchase refused: approval_kind must be '{required_kind}'.", g_id)

    allowed_roles = {str(r).strip().lower() for r in (cfg.get("required_grantor_roles") or ["owner"])}
    eff_owner = owner_actor_id or g_owner_id
    if not str(g_by).strip() or str(g_role).strip().lower() not in allowed_roles:
        return _refuse("unauthorized_grantor", "Purchase refused: only owner may grant payment approval.", g_id)
    if eff_owner and str(g_by).strip() != str(eff_owner).strip():
        return _refuse("unauthorized_grantor", "Purchase refused: grantor does not match owner identity.", g_id)

    if bool(cfg.get("forbid_self_grant", True)):
        if str(actor).strip() and str(g_by).strip() == str(actor).strip():
            # An AI/agent actor cannot self-approve a payment grant; only a distinct owner may approve an agent.
            if not eff_owner or str(actor).strip() != str(eff_owner).strip():
                return _refuse("self_grant", "Purchase refused: actor cannot self-grant payment approval.", g_id)

    ts_now = time.time() if now is None else float(now)
    if g_exp is not None:
        exp_val = float(g_exp)
        if not math.isfinite(exp_val) or ts_now > exp_val:
            return _refuse("expired_grant", "Purchase refused: payment approval grant expired.", g_id)

    if g_cap is not None:
        cap_val = float(g_cap)
        if not math.isfinite(cap_val) or cap_val < 0.0 or amt > cap_val + _FLOAT_EPS:
            return _refuse("amount_exceeded", "Purchase refused: amount exceeds approved payment cap.", g_id)

    if not _glob_match_py(str(g_tool_pat or "*"), str(tool or "")):
        return _refuse("target_mismatch", "Purchase refused: tool not covered by payment grant.", g_id)

    if g_merchant is not None and merchant is not None:
        if str(g_merchant).strip().lower() != str(merchant).strip().lower():
            return _refuse("target_mismatch", "Purchase refused: merchant not covered by payment grant.", g_id)

    return PaymentApprovalResult(
        allowed=True,
        approval_kind=required_kind,
        is_purchase_action=True,
        reason=f"payment approved by owner '{g_by}' (approval_kind='{required_kind}')",
        grant_id=g_id,
        elapsed_us=int((time.perf_counter() - t0) * 1_000_000),
    )


# ------------------------------------------------------------------ Public Gate Wrapper


class ToolPolicyGate:
    """High-speed 3-state (`auto | ask | off`) tool policy + spend + DND gate."""

    def __init__(
        self,
        *,
        policy_path: Path | str | None = None,
        policy: dict[str, Any] | None = None,
        ledger: SpendLedger | None = None,
        ledger_path: Path | str | None = None,
    ):
        self._policy_path: Path | None = (
            Path(policy_path) if policy_path is not None else (None if policy is not None else DEFAULT_TOOL_POLICIES_PATH)
        )
        self._inline_policy: dict[str, Any] | None = policy
        self._cached_policy: dict[str, Any] | None = None
        self._cached_stat: tuple[int, int] | None = None
        self.ledger: SpendLedger | None = ledger if ledger is not None else (SpendLedger(ledger_path) if ledger_path else None)

    def load_policy(self) -> dict[str, Any] | None:
        if self._inline_policy is not None:
            return self._inline_policy
        if self._policy_path is None or not self._policy_path.is_file():
            return None
        st = self._policy_path.stat()
        sig = (st.st_mtime_ns, st.st_size)
        if self._cached_policy is None or sig != self._cached_stat:
            self._cached_policy = json.loads(self._policy_path.read_text(encoding="utf-8"))
            self._cached_stat = sig
        return self._cached_policy

    def check_payment_approval(
        self,
        actor: str,
        tool: str,
        verb: str,
        *,
        amount_usd: float = 0.0,
        merchant: str | None = None,
        approval: PaymentApprovalGrant | dict[str, Any] | None = None,
        owner_actor_id: str | None = None,
        now: float | None = None,
        policy: dict[str, Any] | None = None,
    ) -> PaymentApprovalResult:
        eff_policy = policy if policy is not None else self.load_policy()
        return check_payment_approval(
            actor,
            tool,
            verb,
            amount_usd=amount_usd,
            merchant=merchant,
            approval=approval,
            owner_actor_id=owner_actor_id,
            now=now,
            policy=eff_policy,
        )

    def evaluate(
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
        payment_approval: PaymentApprovalGrant | dict[str, Any] | None = None,
        enforce_payment_approval: bool = False,
        owner_actor_id: str | None = None,
        merchant: str | None = None,
    ) -> ToolPolicyDecision:
        eff_spent = spent
        eff_global = global_spent
        if self.ledger is not None:
            if eff_spent is None:
                eff_spent = self.ledger.actor_spent(actor, ts=ts, custom_windows=custom_windows)
            if eff_global is None:
                eff_global = self.ledger.global_spent(ts=ts, custom_windows=custom_windows)

        eff_policy = policy if policy is not None else self.load_policy()
        # Omit default shipped policy from JSON payload when using unmodified default path
        # so Rust uses its zero-copy OnceLock default_tool_policy()!
        use_embedded_default = (
            policy is None
            and self._inline_policy is None
            and self._policy_path == DEFAULT_TOOL_POLICIES_PATH
        )

        if isinstance(cost_usd, bool) or not math.isfinite(float(cost_usd)) or float(cost_usd) < 0.0:
            return ToolPolicyDecision(
                decision="off",
                matched_rule_id=None,
                budget_remaining={"daily": None, "weekly": None, "monthly": None},
                reason="invalid cost_usd (must be finite and >= 0)",
                elapsed_us=0,
            )

        payload: dict[str, Any] = {
            "actor": str(actor),
            "tool": str(tool),
            "verb": str(verb),
            "cost_usd": float(cost_usd),
            "availability_state": availability_state,
            "spent": eff_spent or {"daily": 0.0, "weekly": 0.0, "monthly": 0.0},
        }
        if eff_global is not None:
            payload["global_spent"] = eff_global
        if not use_embedded_default and eff_policy is not None:
            payload["policy"] = eff_policy

        raw = _gate._rust_call_json("evaluate_tool_policy_json", payload)
        if raw is None:
            fallback_pol = eff_policy or json.loads(DEFAULT_TOOL_POLICIES_PATH.read_text(encoding="utf-8"))
            raw = _evaluate_tool_policy_py(payload, fallback_pol)

        dec = ToolPolicyDecision(
            decision=str(raw.get("decision", "ask")),
            matched_rule_id=raw.get("matched_rule_id"),
            budget_remaining=dict(raw.get("budget_remaining") or {"daily": None, "weekly": None, "monthly": None}),
            reason=str(raw.get("reason") or ""),
            elapsed_us=int(raw.get("elapsed_us", 0)),
        )

        if enforce_payment_approval or payment_approval is not None:
            pay_res = check_payment_approval(
                actor,
                tool,
                verb,
                amount_usd=float(cost_usd),
                merchant=merchant,
                approval=payment_approval,
                owner_actor_id=owner_actor_id,
                now=ts,
                policy=eff_policy,
            )
            if pay_res.is_purchase_action:
                dec.approval_kind = pay_res.approval_kind
                if not pay_res.allowed:
                    dec.decision = "off"
                    dec.reason = f"{pay_res.reason}" + (f" ({dec.reason})" if dec.reason else "")
                elif dec.decision == "ask" and payment_approval is not None:
                    dec.decision = "auto"
                    dec.reason = f"{pay_res.reason}; {dec.reason}" if dec.reason else pay_res.reason

        if record_on_auto and dec.decision == "auto" and self.ledger is not None and cost_usd >= 0.0:
            self.ledger.record(
                actor,
                tool,
                verb,
                cost_usd,
                ts=ts,
                custom_windows=custom_windows,
                decision=dec.decision,
                matched_rule_id=dec.matched_rule_id,
            )
        return dec


_DEFAULT_GATE = ToolPolicyGate()


def evaluate_tool_policy(
    actor: str,
    tool: str,
    verb: str,
    *,
    cost_usd: float = 0.0,
    availability_state: str | None = None,
    spent: dict[str, Any] | None = None,
    global_spent: dict[str, Any] | None = None,
    policy: dict[str, Any] | None = None,
) -> ToolPolicyDecision:
    """Evaluate an open 3-state (`auto | ask | off`) tool policy + spend + DND check."""
    return _DEFAULT_GATE.evaluate(
        actor,
        tool,
        verb,
        cost_usd=cost_usd,
        availability_state=availability_state,
        spent=spent,
        global_spent=global_spent,
        policy=policy,
    )
