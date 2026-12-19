"""Deterministic availability schedule evaluator for open actor profiles.

Pure DATA-driven evaluation:
- Supports infinite recurrence/context windows (daily, weekdays, weekends,
  custom days, date ranges, ISO datetime windows, overnight wrap-around,
  IANA timezones, and arbitrary context predicates like `in_meeting` or
  `location == "cafe"`).
- Resolves overlapping windows by explicit DATA priority (`lock > dnd > knock > open`
  by default, or any caller-supplied priority table / per-rule integer priority).
- Zero closed enums, zero product references, zero I/O in hot path.
"""

from __future__ import annotations

from datetime import date, datetime, time, timedelta, timezone
from typing import Any, Mapping, Sequence
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

DEFAULT_AVAILABILITY_PRIORITY: dict[str, int] = {
    "lock": 400,
    "dnd": 300,
    "knock": 200,
    "open": 100,
}

DEFAULT_AVAILABILITY_POLICIES: dict[str, dict[str, Any]] = {
    "lock": {
        "allow_chimes": False,
        "allow_screen_drops": False,
        "default_drop_channel": "inbox",
    },
    "dnd": {
        "allow_chimes": False,
        "allow_screen_drops": False,
        "default_drop_channel": "inbox",
    },
    "knock": {
        "allow_chimes": True,
        "allow_screen_drops": False,
        "default_drop_channel": "knock_prompt",
    },
    "open": {
        "allow_chimes": True,
        "allow_screen_drops": True,
        "default_drop_channel": "screen_layer",
    },
}

_DAY_TO_INDEX: dict[str, int] = {
    "mon": 0,
    "monday": 0,
    "0": 0,
    "tue": 1,
    "tues": 1,
    "tuesday": 1,
    "1": 1,
    "wed": 2,
    "weds": 2,
    "wednesday": 2,
    "2": 2,
    "thu": 3,
    "thur": 3,
    "thurs": 3,
    "thursday": 3,
    "3": 3,
    "fri": 4,
    "friday": 4,
    "4": 4,
    "sat": 5,
    "saturday": 5,
    "5": 5,
    "sun": 6,
    "sunday": 6,
    "6": 6,
}

_TZ_CACHE: dict[str, ZoneInfo] = {}


def _get_zoneinfo(name: str) -> ZoneInfo:
    cached = _TZ_CACHE.get(name)
    if cached is not None:
        return cached
    try:
        tz = ZoneInfo(name)
    except ZoneInfoNotFoundError as exc:
        raise ValueError(f"unknown timezone: {name!r}") from exc
    _TZ_CACHE[name] = tz
    return tz


def _parse_datetime(value: datetime | str | None) -> datetime:
    if value is None:
        return datetime.now(timezone.utc)
    if isinstance(value, datetime):
        return value if value.tzinfo is not None else value.replace(tzinfo=timezone.utc)
    if isinstance(value, str):
        raw = value.strip()
        if raw.endswith("Z"):
            raw = raw[:-1] + "+00:00"
        parsed = datetime.fromisoformat(raw)
        return parsed if parsed.tzinfo is not None else parsed.replace(tzinfo=timezone.utc)
    raise TypeError(f"now_dt must be datetime, ISO string, or None; got {type(value).__name__}")


def _parse_time_of_day(value: str | time) -> time:
    if isinstance(value, time):
        return value
    raw = str(value).strip()
    parts = raw.split(":")
    if len(parts) not in (2, 3):
        raise ValueError(f"invalid HH:MM[:SS] time string: {value!r}")
    hour = int(parts[0])
    minute = int(parts[1])
    second = int(parts[2]) if len(parts) == 3 else 0
    if hour == 24 and minute == 0 and second == 0:
        return time(23, 59, 59, 999999)
    return time(hour, minute, second)


def _parse_date(value: str | date | datetime) -> date:
    if isinstance(value, datetime):
        return value.date()
    if isinstance(value, date):
        return value
    return date.fromisoformat(str(value).strip()[:10])


def _normalize_days(days: Any) -> set[int]:
    result: set[int] = set()
    if not isinstance(days, (list, tuple, set)):
        return result
    for item in days:
        if isinstance(item, int) and 0 <= item <= 6:
            result.add(item)
        else:
            key = str(item).strip().lower()
            if key in _DAY_TO_INDEX:
                result.add(_DAY_TO_INDEX[key])
            else:
                raise ValueError(f"invalid weekday specifier: {item!r}")
    return result


def _day_matches_recurrence(check_date: date, rule: Mapping[str, Any]) -> bool:
    recurrence = rule.get("recurrence")
    custom_days = rule.get("days")
    weekday = check_date.weekday()

    if custom_days is not None:
        allowed = _normalize_days(custom_days)
        if not allowed or weekday not in allowed:
            return False

    if recurrence is None or recurrence == "" or recurrence == "always" or recurrence == "daily":
        return True
    if isinstance(recurrence, str):
        rec = recurrence.strip().lower()
        if rec in ("always", "daily", "custom", "once", "date_range"):
            return True
        if rec == "weekdays":
            return weekday < 5
        if rec == "weekends":
            return weekday >= 5
        if rec in _DAY_TO_INDEX:
            return weekday == _DAY_TO_INDEX[rec]
        # Open recurrence string (e.g. custom calendar tag): allow if context matches or no day filter failed
        return True
    if isinstance(recurrence, (list, tuple, set)):
        allowed = _normalize_days(recurrence)
        return weekday in allowed
    return True


def _lookup_context_value(context: Mapping[str, Any], key: str) -> tuple[bool, Any]:
    if key in context:
        return True, context[key]
    if "." in key:
        cur: Any = context
        for part in key.split("."):
            if isinstance(cur, Mapping) and part in cur:
                cur = cur[part]
            else:
                return False, None
        return True, cur
    return False, None


def _predicate_matches(actual_exists: bool, actual: Any, expected: Any) -> bool:
    if isinstance(expected, Mapping):
        for op, target in expected.items():
            if op == "exists":
                if actual_exists != bool(target):
                    return False
            elif not actual_exists:
                return False
            elif op == "eq":
                if actual != target:
                    return False
            elif op == "ne":
                if actual == target:
                    return False
            elif op == "in":
                if not isinstance(target, (list, tuple, set)) or actual not in target:
                    return False
            elif op == "not_in":
                if isinstance(target, (list, tuple, set)) and actual in target:
                    return False
            elif op == "gt":
                if not isinstance(actual, (int, float)) or actual <= target:
                    return False
            elif op == "gte":
                if not isinstance(actual, (int, float)) or actual < target:
                    return False
            elif op == "lt":
                if not isinstance(actual, (int, float)) or actual >= target:
                    return False
            elif op == "lte":
                if not isinstance(actual, (int, float)) or actual > target:
                    return False
            elif op == "contains":
                if isinstance(actual, str):
                    if str(target) not in actual:
                        return False
                elif isinstance(actual, (list, tuple, set)):
                    if target not in actual:
                        return False
                else:
                    return False
            else:
                return False
        return True
    return actual_exists and actual == expected


def _context_matches(rule: Mapping[str, Any], context: Mapping[str, Any]) -> bool:
    when = rule.get("when")
    if when is None:
        return True
    if not isinstance(when, Mapping):
        return False
    for key, expected in when.items():
        exists, actual = _lookup_context_value(context, str(key))
        if not _predicate_matches(exists, actual, expected):
            return False
    return True


def _localize_for_rule(now_dt: datetime, rule: Mapping[str, Any], context: Mapping[str, Any]) -> datetime:
    tz_name = rule.get("timezone") or context.get("timezone")
    if isinstance(tz_name, str) and tz_name.strip():
        return now_dt.astimezone(_get_zoneinfo(tz_name.strip()))
    return now_dt


def _date_bounds_match(check_date: date, rule: Mapping[str, Any]) -> bool:
    start_date = rule.get("start_date")
    end_date = rule.get("end_date")
    if start_date is not None and check_date < _parse_date(start_date):
        return False
    if end_date is not None and check_date > _parse_date(end_date):
        return False
    return True


def _datetime_bounds_match(now_dt: datetime, rule: Mapping[str, Any]) -> bool:
    start_at = rule.get("start_at")
    end_at = rule.get("end_at")
    if start_at is not None:
        if now_dt < _parse_datetime(start_at):
            return False
    if end_at is not None:
        if now_dt >= _parse_datetime(end_at):
            return False
    return True


def _rule_matches(rule: Mapping[str, Any], now_dt: datetime, context: Mapping[str, Any]) -> bool:
    if rule.get("enabled", True) is False:
        return False
    if not _context_matches(rule, context):
        return False
    if not _datetime_bounds_match(now_dt, rule):
        return False

    local_dt = _localize_for_rule(now_dt, rule, context)
    start_raw = rule.get("start")
    end_raw = rule.get("end")

    if start_raw is not None and end_raw is not None:
        start_t = _parse_time_of_day(start_raw)
        end_t = _parse_time_of_day(end_raw)
        cur_t = local_dt.timetz().replace(tzinfo=None)

        if start_t <= end_t:
            # Same-day window [start, end)
            if not (start_t <= cur_t < end_t):
                return False
            anchor_date = local_dt.date()
            return _date_bounds_match(anchor_date, rule) and _day_matches_recurrence(anchor_date, rule)
        else:
            # Overnight wrap-around window (e.g. 22:00 -> 08:00)
            if cur_t >= start_t:
                anchor_date = local_dt.date()
                return _date_bounds_match(anchor_date, rule) and _day_matches_recurrence(anchor_date, rule)
            if cur_t < end_t:
                prev_date = local_dt.date() - timedelta(days=1)
                return _date_bounds_match(prev_date, rule) and _day_matches_recurrence(prev_date, rule)
            return False

    # No time-of-day window: check date bounds & day-of-week recurrence directly
    today = local_dt.date()
    return _date_bounds_match(today, rule) and _day_matches_recurrence(today, rule)


def _extract_rule_overlays(rule: Mapping[str, Any]) -> list[str]:
    out: list[str] = []
    auto_ov = rule.get("auto_overlay")
    if isinstance(auto_ov, str) and auto_ov.strip():
        out.append(auto_ov.strip())
    overlays = rule.get("overlays")
    if isinstance(overlays, Sequence) and not isinstance(overlays, (str, bytes)):
        for item in overlays:
            if isinstance(item, str) and item.strip():
                out.append(item.strip())
    return out


def evaluate_availability(
    schedules: Sequence[Mapping[str, Any]] | None,
    now_dt: datetime | str | None = None,
    context: Mapping[str, Any] | None = None,
    *,
    default_state: str = "open",
    priority_order: Mapping[str, int] | None = None,
    state_policies: Mapping[str, Mapping[str, Any]] | None = None,
) -> dict[str, Any]:
    """Evaluate open availability schedules deterministically at `now_dt` + `context`.

    Returns:
        {
            "state": str,
            "priority": int,
            "active_rules": list[dict],
            "active_overlays": list[str],
            "allow_chimes": bool,
            "allow_screen_drops": bool,
            "default_drop_channel": str,
            "evaluated_at": str,
        }
    """
    dt = _parse_datetime(now_dt)
    ctx = dict(context) if context else {}
    priorities = dict(DEFAULT_AVAILABILITY_PRIORITY)
    if priority_order:
        priorities.update({str(k): int(v) for k, v in priority_order.items()})

    policies: dict[str, dict[str, Any]] = {k: dict(v) for k, v in DEFAULT_AVAILABILITY_POLICIES.items()}
    if state_policies:
        for k, v in state_policies.items():
            policies[str(k)] = dict(v)

    matched: list[tuple[int, int, int, dict[str, Any]]] = []
    for idx, raw_rule in enumerate(schedules or ()):
        if not isinstance(raw_rule, Mapping):
            continue
        if not _rule_matches(raw_rule, dt, ctx):
            continue
        state = str(raw_rule.get("state") or "dnd").strip() or "dnd"
        state_rank = priorities.get(state, 150)
        explicit_priority = raw_rule.get("priority")
        effective_priority = int(explicit_priority) if isinstance(explicit_priority, (int, float)) else state_rank
        overlays = _extract_rule_overlays(raw_rule)
        rule_summary: dict[str, Any] = {
            "id": str(raw_rule.get("id") or f"rule-{idx}"),
            "label": str(raw_rule.get("label") or raw_rule.get("id") or f"rule-{idx}"),
            "state": state,
            "priority": effective_priority,
            "overlays": overlays,
        }
        if "allow_chimes" in raw_rule:
            rule_summary["allow_chimes"] = bool(raw_rule["allow_chimes"])
        if "allow_screen_drops" in raw_rule:
            rule_summary["allow_screen_drops"] = bool(raw_rule["allow_screen_drops"])
        if "drop_channel" in raw_rule and raw_rule["drop_channel"]:
            rule_summary["drop_channel"] = str(raw_rule["drop_channel"])
        matched.append((effective_priority, state_rank, -idx, rule_summary))

    if not matched:
        base_policy = policies.get(default_state, DEFAULT_AVAILABILITY_POLICIES["open"])
        return {
            "state": default_state,
            "priority": priorities.get(default_state, 100),
            "active_rules": [],
            "active_overlays": [],
            "allow_chimes": bool(base_policy.get("allow_chimes", True)),
            "allow_screen_drops": bool(base_policy.get("allow_screen_drops", True)),
            "default_drop_channel": str(base_policy.get("default_drop_channel", "screen_layer")),
            "evaluated_at": dt.isoformat(),
        }

    # Highest priority first for active_rules; winning rule is matched_desc[0].
    matched_desc = sorted(matched, key=lambda item: (item[0], item[1], item[2]), reverse=True)
    active_rules = [item[3] for item in matched_desc]
    winner = active_rules[0]
    winning_state = winner["state"]
    winning_policy = policies.get(winning_state, {"allow_chimes": False, "allow_screen_drops": False, "default_drop_channel": "inbox"})

    allow_chimes = bool(winner.get("allow_chimes", winning_policy.get("allow_chimes", False)))
    allow_screen_drops = bool(winner.get("allow_screen_drops", winning_policy.get("allow_screen_drops", False)))
    default_drop_channel = str(winner.get("drop_channel") or winning_policy.get("default_drop_channel", "inbox"))

    # Overlays ordered lowest-priority -> highest-priority so higher-priority overlays override lower ones cleanly.
    ordered_overlays: list[str] = []
    for item in reversed(matched_desc):
        for ov in item[3]["overlays"]:
            if ov in ordered_overlays:
                ordered_overlays.remove(ov)
            ordered_overlays.append(ov)

    return {
        "state": winning_state,
        "priority": winner["priority"],
        "active_rules": active_rules,
        "active_overlays": ordered_overlays,
        "allow_chimes": allow_chimes,
        "allow_screen_drops": allow_screen_drops,
        "default_drop_channel": default_drop_channel,
        "evaluated_at": dt.isoformat(),
    }
