"""The person's words are answered at once, by the model their route row names.

`answer_routes` (config) is a file of model route rows of the shape tool:route-model-calls
keeps (src/model-routes.json); its `answer-a-persons-message` row says which model routes a line (`router`: answer
now, or real work for a big agent) and which model writes the first spoken sentence (`answerer`, an OpenAI-shaped
chat server on this Mac). This module names no model: changing the row changes the model.

The router and the answerer are asked at the same moment; the answer is spoken sentence by sentence once the router
says it is an answer now, so the first sentence is heard while the rest is still being written. Every call receives
real live state (cursor coordinates, frontmost app/window, live screen capture state, active live actors/tasks, and
recent conversation turns), never outputs blind "I can't see your screen" denials or generic therapist slop, and
hands pixel-inspection/action requests cleanly to a vision-capable route or the screen brain / active agent. Every
stage is timed in ms from the moment the words were known, and logged (never the words).
"""

from __future__ import annotations

import asyncio
import base64
import inspect
import json
import re
import time
from pathlib import Path

import httpx

from . import turn_router

ROW = "answer-a-persons-message"
SENTENCE_END = re.compile(r"(?<=[.!?…])\s")


def _intent_cfg() -> dict:
    cfg = turn_router.load_routing_config()
    raw = cfg.get("intent_patterns")
    return raw if isinstance(raw, dict) else {}


def _intent_re(key: str) -> re.Pattern[str]:
    return turn_router.compiled_union_pattern(_intent_cfg().get(key) or [], flags=re.IGNORECASE)

_GROUNDED_RULES = (
    "Hard rules:\n"
    "- Answer directly and concisely in 1 short spoken sentence (2 max), plain words, no markdown or lists.\n"
    "- You are {name} running live on this Mac with real-time cursor tracking and screen capture. "
    "NEVER claim you cannot see the screen or cursor, and NEVER say you only hear audio.\n"
    "- NEVER use generic chatbot or therapist filler (never say 'I am here to help you with your questions', "
    "'What would you like to know?', 'I hear you, man', or 'It sounds like things are really tough').\n"
    "- NEVER recite raw cursor coordinates, pixel numbers, row/column numbers, or screen dimensions out loud "
    "unless the user explicitly asks for exact coordinates. Speak naturally like a human teammate.\n"
    "- Use the live state below silently as context when relevant; do not volunteer unasked cursor or app status."
)


def needs_pixel_vision(text: str) -> bool:
    """True when `text` asks to inspect actual screen pixels or perform a visual/UI action (DATA: `turn-routing.json`)."""
    cleaned = " ".join((text or "").strip().split())
    if not cleaned:
        return False
    if is_cursor_query(cleaned):
        return False
    return bool(_intent_re("pixel_vision").search(cleaned))


def is_cursor_query(text: str) -> bool:
    """True when `text` asks whether we see or where the user's cursor/pointer is (DATA: `turn-routing.json`)."""
    cleaned = " ".join((text or "").strip().split())
    if not cleaned:
        return False
    return bool(_intent_re("cursor_query").search(cleaned)) and not bool(_intent_re("cursor_pixel_action").search(cleaned))


def is_voice_checkin(text: str) -> bool:
    """True for quick conversational voice/mic check-ins (DATA: `turn-routing.json`)."""
    cleaned = " ".join((text or "").strip().split())
    max_words = int(_intent_cfg().get("voice_checkin_max_words") or 10)
    if not cleaned or len(cleaned.split()) > max_words:
        return False
    if needs_pixel_vision(cleaned) or is_cursor_query(cleaned):
        return False
    return bool(_intent_re("voice_checkin").search(cleaned))


def is_unasked_cursor_coords(reply_text: str, user_text: str = "") -> bool:
    """True when `reply_text` recites raw cursor coordinates and `user_text` did not explicitly ask for them."""
    if not reply_text:
        return False
    if _intent_re("explicit_coords_query").search(user_text or ""):
        return False
    return bool(_intent_re("cursor_coords_reply").search(reply_text))


def is_blind_or_slop(text: str, user_text: str | None = None) -> bool:
    """True when a model output is a blind screen/cursor denial, generic therapist/chatbot slop,
    or unasked raw cursor coordinates (DATA: `turn-routing.json` + sub-1ms lexical slop gate)."""
    cleaned = (text or "").strip()
    if _intent_re("blind_or_slop").search(cleaned):
        return True
    if user_text is not None and is_unasked_cursor_coords(cleaned, user_text):
        return True
    if len(cleaned) >= 60:
        try:
            from .sub1ms_classifiers import score_slop
            scored = score_slop(cleaned, threshold=0.82)
            if scored is not None and scored[0]:
                return True
        except Exception:
            pass
    return False


def _has_cursor_context(context: dict | None) -> bool:
    if not isinstance(context, dict):
        return False
    cursor = context.get("cursor")
    return isinstance(cursor, dict) and "x" in cursor and "y" in cursor


def _cursor_fallback(context: dict | None) -> str | None:
    if not _has_cursor_context(context):
        return None
    app = context.get("frontmost_app")
    if isinstance(app, str) and app.strip():
        return f"Yes, I see your cursor in {app.strip()}."
    return "Yes, I see your cursor."


def _checkin_fallback(text: str) -> str:
    if re.search(r"\bhear\b|\bhearing\b|\bmic\b|\bsound\b|\btesting\b", text or "", re.IGNORECASE):
        return "Yes, I hear you."
    return "Yes, I'm here."


def build_system_prompt(
    base_system: str, name: str, context: dict | None = None, *, include_cursor_coords: bool = False
) -> str:
    """Combine the route row's system prompt with grounded zero-slop rules and real-time Mac session state."""
    try:
        head = (base_system or "You are {name}.").format(name=name)
    except (KeyError, ValueError, IndexError):
        head = str(base_system or f"You are {name}.")
    parts = [head.strip(), _GROUNDED_RULES.format(name=name)]
    if isinstance(context, dict) and context:
        state_lines = []
        cursor = context.get("cursor")
        if include_cursor_coords and isinstance(cursor, dict) and "x" in cursor and "y" in cursor:
            state_lines.append(f"- Cursor position: ({round(cursor['x'])}, {round(cursor['y'])})")
        elif isinstance(cursor, dict) and "x" in cursor and "y" in cursor:
            state_lines.append("- Cursor tracking: active (do not read coordinates out loud)")
        front_app = context.get("frontmost_app")
        win_title = context.get("window_title")
        if front_app and win_title:
            state_lines.append(f"- Frontmost app: {front_app} (window: {win_title})")
        elif front_app:
            state_lines.append(f"- Frontmost app: {front_app}")
        elif win_title:
            state_lines.append(f"- Active window: {win_title}")
        if context.get("has_screen_frame"):
            size = context.get("screen_size")
            dim = f" ({size[0]}x{size[1]})" if isinstance(size, (list, tuple)) and len(size) == 2 else ""
            state_lines.append(f"- Live screen capture: active{dim}")
        actors = context.get("active_actors")
        if isinstance(actors, list) and actors:
            state_lines.append("- Active live actors: " + ", ".join(str(a) for a in actors[:8]))
        tasks = context.get("active_tasks")
        if isinstance(tasks, list) and tasks:
            state_lines.append("- Active tasks: " + "; ".join(str(t) for t in tasks[:4]))
        if state_lines:
            parts.append("Live session state on this Mac:\n" + "\n".join(state_lines))
    return "\n\n".join(p for p in parts if p)


def build_messages(
    row: dict,
    text: str,
    name: str,
    context: dict | None = None,
    *,
    use_vision: bool = False,
) -> list[dict]:
    """Build OpenAI-shaped chat messages including live state and up to 8 recent conversation turns."""
    a = row["vision_answerer"] if (use_vision and isinstance(row.get("vision_answerer"), dict)) else row["answerer"]
    wants_coords = bool(_intent_re("explicit_coords_query").search(text or ""))
    system_content = build_system_prompt(
        a.get("system", "You are {name}."), name, context, include_cursor_coords=wants_coords
    )
    messages: list[dict] = [{"role": "system", "content": system_content}]
    recent = (context or {}).get("recent_conversation") if isinstance(context, dict) else None
    if isinstance(recent, list) and recent:
        trimmed = list(recent)
        # Avoid duplicating the current spoken turn if it was just appended as the final row.
        if (
            trimmed
            and trimmed[-1].get("speaker") == "person"
            and (trimmed[-1].get("text") or "").strip() == (text or "").strip()
        ):
            trimmed = trimmed[:-1]
        # Strip poisoned assistant cursor-coordinate / slop turns before slicing so stale history
        # can never lock the local LLM into repeating "(1119, 26)" on future turns.
        clean_turns: list[dict] = []
        for turn in trimmed:
            t_text = str(turn.get("text") or "").strip()
            if not t_text:
                continue
            role = "user" if turn.get("speaker") == "person" else "assistant"
            if role == "assistant" and (is_blind_or_slop(t_text) or is_unasked_cursor_coords(t_text, "")):
                continue
            clean_turns.append({"role": role, "content": t_text[:400]})
        messages.extend(clean_turns[-8:])
    frame_jpeg = (context or {}).get("frame_jpeg") if isinstance(context, dict) else None
    if use_vision and isinstance(frame_jpeg, (bytes, bytearray)) and frame_jpeg:
        b64 = base64.b64encode(bytes(frame_jpeg)).decode("ascii")
        messages.append(
            {
                "role": "user",
                "content": [
                    {"type": "text", "text": text},
                    {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{b64}"}},
                ],
            }
        )
    else:
        messages.append({"role": "user", "content": text})
    return messages


def read_row(path: str) -> dict | None:
    """The answer row of the routes file at `path`, or None when none is set or it holds none."""
    if not path:
        return None
    try:
        row = json.loads(Path(path).expanduser().read_text(encoding="utf-8")).get(ROW)
    except (OSError, ValueError, AttributeError):
        return None
    if not isinstance(row, dict) or not isinstance(row.get("answerer"), dict):
        return None
    return row


async def route(row: dict, text: str) -> str | None:
    """The router's choice for `text` (an option of the row), or None when it has no router or does not answer."""
    r = row.get("router")
    if not isinstance(r, dict):
        return None
    if r.get("kind") == "onnx_potion32m_turn":
        from .sub1ms_classifiers import classify_turn, escalate_turn_splash

        res = classify_turn(
            text,
            onnx_path=r.get("model_path"),
            meta_path=r.get("meta_path"),
        )
        if res is not None:
            label = res["label"]
            conf = float(res["confidence"])
            band = r.get("abstain_band") or [0.35, 0.65]
            lo, hi = float(band[0]), float(band[1])
            if lo <= conf <= hi and isinstance(r.get("escalation"), dict) and r["escalation"].get("url"):
                esc = r["escalation"]
                escalated = await escalate_turn_splash(
                    text,
                    url=esc["url"],
                    model=esc.get("model", "mlx-community/Qwen4-35B-A3B-4bit"),
                    timeout_s=float(esc.get("wait_ms", 450)) / 1000.0,
                    extra_body=esc.get("extra_body"),
                )
                if escalated:
                    return escalated
            if label in ("interrupt_stop", "livestream_audience", "camera_monologue"):
                return "stay_quiet"
            if is_voice_checkin(text) or is_cursor_query(text):
                return "answer now"
            return "real work"
        if not r.get("url"):
            return None
    if not r.get("url"):
        return None
    body = {
        "state": {"the_person_said": text},
        "questions": {"route": {"question": r["question"], "options": r["options"]}},
    }
    try:
        async with httpx.AsyncClient(timeout=r.get("wait_ms", 1500) / 1000) as client:
            got = await client.post(r["url"], json=body)
        return got.json()["answers"]["route"]["choice"]
    except (httpx.HTTPError, ValueError, KeyError, TypeError):
        return None


async def sentences(row: dict, text: str, name: str, context: dict | None = None):
    """The answerer's reply, yielded one sentence at a time as it streams."""
    use_vision = (
        needs_pixel_vision(text)
        and isinstance(row.get("vision_answerer"), dict)
        and isinstance((context or {}).get("frame_jpeg"), (bytes, bytearray))
        and bool((context or {}).get("frame_jpeg"))
    )
    a = row["vision_answerer"] if use_vision else row["answerer"]
    body = {
        "model": a["model"],
        "stream": True,
        "max_tokens": a.get("max_tokens", 60),
        "messages": build_messages(row, text, name, context, use_vision=use_vision),
        **a.get("extra_body", {}),
    }
    held = ""
    async with httpx.AsyncClient(timeout=a.get("wait_ms", 3000) / 1000) as client:
        async with client.stream("POST", a["url"], json=body) as r:
            r.raise_for_status()
            async for line in r.aiter_lines():
                if not line.startswith("data:") or line.strip() == "data: [DONE]":
                    continue
                try:
                    held += json.loads(line[5:])["choices"][0]["delta"].get("content") or ""
                except (ValueError, KeyError, IndexError, TypeError):
                    continue
                *done, held = SENTENCE_END.split(held)
                for s in done:
                    if s.strip():
                        yield s.strip()
    if held.strip():
        yield held.strip()


def _open_sentences(row: dict, text: str, name: str, context: dict | None):
    """Call `sentences(...)` while remaining compatible with 3-arg monkeypatched fakes in tests."""
    if context is None:
        return sentences(row, text, name)
    try:
        sig = inspect.signature(sentences)
        params = list(sig.parameters.values())
        accepts_context = len(params) >= 4 or any(
            p.kind in (inspect.Parameter.VAR_POSITIONAL, inspect.Parameter.VAR_KEYWORD) for p in params
        )
    except (TypeError, ValueError):
        accepts_context = True
    return sentences(row, text, name, context) if accepts_context else sentences(row, text, name)


async def answer(
    row: dict,
    text: str,
    name: str,
    speak,
    log,
    timing=None,
    context: dict | None = None,
) -> str | None:
    """Route and answer `text`. The router and the answerer are asked at the same moment; the answerer's first
    sentence is written while the router decides. Pixel-vision requests without a vision-capable route immediately
    defer to the screen brain / active agent instead of letting a blind text model claim it cannot see the screen.
    Quick voice check-ins and cursor-status checks never die in dead silence when the router times out. Blind
    screen denials and generic therapist slop are always suppressed before speaking. Returns the router's choice."""
    t0 = time.perf_counter()
    ms = lambda: round((time.perf_counter() - t0) * 1000)  # noqa: E731

    has_vision_route = (
        isinstance(row.get("vision_answerer"), dict)
        and isinstance((context or {}).get("frame_jpeg"), (bytes, bytearray))
        and bool((context or {}).get("frame_jpeg"))
    )
    if needs_pixel_vision(text) and not has_vision_route:
        log(f"answer: routed 'vision_work' (needs screen pixels) at {ms()} ms")
        if timing is not None:
            timing(first_sentence_ready_ms=None, routed_ms=ms(), routed="vision_work")
        return "vision_work"

    answers_now = (row.get("router") or {}).get("answers_now_when")
    routed = asyncio.create_task(route(row, text))
    stream = _open_sentences(row, text, name, context)
    choice = None
    first_ms = None
    routed_ms = None
    spoke_any = False
    suppressed_any = False
    checkin = is_voice_checkin(text)
    cursor_q = is_cursor_query(text)
    try:
        first = await anext(stream, None)
        if first is not None:
            first_ms = ms()
        choice = await routed
        routed_ms = ms()
        log(f"answer: routed {choice!r} at {routed_ms} ms")
        should_speak = (
            (answers_now is not None and choice == answers_now)
            or (choice is None and (checkin or (cursor_q and _has_cursor_context(context))))
            or (has_vision_route and needs_pixel_vision(text) and choice in (answers_now, None))
        )
        if should_speak:
            if first is not None:
                if is_blind_or_slop(first, text):
                    suppressed_any = True
                    log(f"answer: suppressed blind/slop/unasked-coords sentence at {ms()} ms")
                else:
                    log(f"answer: first sentence ready at {first_ms} ms")
                    speak(first)
                    spoke_any = True
            async for sentence in stream:
                if not sentence:
                    continue
                if is_blind_or_slop(sentence, text):
                    suppressed_any = True
                    log(f"answer: suppressed blind/slop/unasked-coords sentence at {ms()} ms")
                    continue
                if not spoke_any:
                    log(f"answer: first sentence ready at {ms()} ms")
                speak(sentence)
                spoke_any = True
            if not spoke_any:
                if suppressed_any and cursor_q and (fb := _cursor_fallback(context)):
                    log(f"answer: used live cursor fallback at {ms()} ms")
                    speak(fb)
                    spoke_any = True
                elif checkin:
                    log(f"answer: used voice check-in fallback at {ms()} ms")
                    speak(_checkin_fallback(text))
                    spoke_any = True
    except (httpx.HTTPError, KeyError, TypeError) as exc:
        log(f"answer: the answerer did not answer ({type(exc).__name__}) at {ms()} ms")
        if choice is None:
            try:
                choice = await routed
                routed_ms = ms()
            except Exception:
                choice = None
        if not spoke_any and choice in (answers_now, None):
            if cursor_q and (fb := _cursor_fallback(context)):
                speak(fb)
                spoke_any = True
            elif checkin:
                speak(_checkin_fallback(text))
                spoke_any = True
    finally:
        routed.cancel()  # a no-op once the router has answered
        await stream.aclose()
    if timing is not None:
        timing(first_sentence_ready_ms=first_ms, routed_ms=routed_ms, routed=choice)
    return choice
