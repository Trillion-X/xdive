"""What the user says with push to talk reaches the agent they talk to.

Each MCP client calls `xdive_listen` under the name it goes by. A final
transcript goes to the client the user names, else to the most recently
active client; with no listener it goes to the planner as before.
"""

import asyncio
import json
from types import SimpleNamespace

import pytest
from test_server import client, until
from test_task_ids_across_sessions import _Writer, app_session, control, hub
from ws_test_server import socket_dir

from xdive.server import NOT_RUNNING, Hub
from xdive.server.hearing import Hearing, name_pattern


async def _no_stop():
    """The fake speaker's stop(): nothing is playing, so there is nothing to stop."""
    return None


async def _no_own_voice(text):
    """The fake speaker's own_voice(): nothing it says is ever heard back, so every utterance is the person's."""
    return False


def fake_speaker(said=None):
    """A stand-in for audio/speak.py Speaker with every attribute the brain reads: busy, own_voice, say, stop.
    `said` collects each line spoken, in order."""
    spoken = said if said is not None else []
    return SimpleNamespace(
        say=lambda text, voice=None, clock=None, reply=None: spoken.append(text),
        own_voice=_no_own_voice,
        busy=False,
        speaking=False,
        stop=_no_stop,
        touch=lambda device="mac": None,
    )


async def held_open(hub, **req):
    """A control request whose caller keeps its end open while it waits,
    as the MCP bridge does (control() hangs up right after sending)."""
    reader = asyncio.StreamReader()
    reader.feed_data(json.dumps(req).encode() + b"\n")
    w = _Writer()
    await hub.control(reader, w)
    return json.loads(w.out)


class Clock:
    def __init__(self):
        self.t = 100.0

    def __call__(self):
        return self.t


def listening(h, clock, client, name=None):
    """`client` called listen once (and stopped waiting)."""
    x = h.touch(client, name=name)
    x.listens = True
    clock.t += 1
    return x


def test_nobody_listening_goes_to_the_planner():
    assert Hearing().deliver("open the calendar") is None


def test_the_named_agent_hears_it_else_the_most_recent():
    clock = Clock()
    h = Hearing(clock=clock)
    listening(h, clock, "a", "freefall-voices")
    listening(h, clock, "b", "Codex")
    assert h.deliver("freefall voices, run the build")["to"] == "freefall-voices"
    assert h.deliver("FreefallVoices again")["addressed"] == "freefall-voices"
    assert h.deliver("codex run the tests")["to"] == "Codex"
    assert h.deliver("Codex and freefall-voices both")["to"] == "Codex"  # the first name said
    # "codexes" is not the name Codex.
    unnamed = h.deliver("open the codexes folder")
    assert unnamed["to"] == "Codex" and unnamed["addressed"] is None
    # Unnamed: the conversation (the agent the last line went to) keeps it, whoever called last.
    h.touch("a")
    assert h.deliver("what time is it")["to"] == "Codex"
    clock.t += 181  # the conversation is over: the agent that called last takes it
    h.touch("a")
    assert h.deliver("what time is it now")["to"] == "freefall-voices"
    assert [u["text"] for u in h.listeners["b"].heard] == [
        "codex run the tests",
        "Codex and freefall-voices both",
        "open the codexes folder",
        "what time is it",
    ]


def test_a_client_that_never_listened_or_went_quiet_hears_nothing():
    clock = Clock()
    h = Hearing(clock=clock, ttl_s=60)
    h.touch("observer")  # called observe, never listen
    assert h.deliver("hello") is None
    listening(h, clock, "chat")
    clock.t += 61
    assert h.deliver("hello") is None
    h.sweep()
    assert "chat" not in h.listeners


@pytest.mark.parametrize(
    "name, said, hit",
    [
        ("claude-2", "Claude 2 look at this", True),
        ("claude-2", "claude 22", False),
        ("Ada", "adapt this", False),
        ("Ada", "ok, Ada.", True),
        ("Zoë", "zoë do it", True),
    ],
)
def test_names_match_whole_words_only(name, said, hit):
    assert bool(name_pattern(name).search(said)) is hit


def test_an_utterance_waits_for_the_next_listen_and_times_out_empty():
    async def run():
        h = Hearing()
        assert await h.next("c", "Claude", 0.05) is None
        h.deliver("said while busy")
        assert (await h.next("c", "Claude", 1))["text"] == "said while busy"
        later = asyncio.create_task(h.next("c", "Claude", 2))
        await asyncio.sleep(0.01)
        h.deliver("said while waiting")
        assert (await later)["text"] == "said while waiting"
        with pytest.raises(ValueError):
            await h.next("c", None, 601)
        with pytest.raises(ValueError):
            await h.next("c", "x" * 65, 1)

    asyncio.run(run())


def test_a_line_queued_overnight_is_never_handed_out_as_new_speech():
    """Replay of Dec 17 2026: lines said at 10:00-10:09 PM to a chat that was not waiting sat in its queue and were
    handed out at 12:15 PM the next day as if just said. A line older than fresh_s is dropped; a fresh one still waits."""
    from datetime import datetime, timedelta

    async def run():
        wall = [datetime.fromisoformat("2026-12-16T22:00:09-06:00")]
        h = Hearing(now=lambda: wall[0], fresh_s=180)
        assert await h.next("c", "Claude", 0.05) is None  # the chat listened once, then stopped waiting
        assert h.deliver("Yes, Gibran, I hear you. What's 10 plus 10?")["to"] == "Claude"
        h.deliver("What thingy?")
        assert len(h.listeners["c#claude"].heard) == 2  # queued while it was not waiting
        wall[0] += timedelta(hours=14, minutes=15)
        assert await h.next("c", "Claude", 0.05) is None  # the night's lines are not new speech
        h.deliver("is this one fresh")
        wall[0] += timedelta(seconds=179)
        assert (await h.next("c", "Claude", 1))["text"] == "is this one fresh"  # within fresh_s it still waits
        h.deliver("too late")
        wall[0] += timedelta(seconds=181)
        assert await h.next("c", "Claude", 0.05) is None

    asyncio.run(run())


def test_a_caller_that_hangs_up_stops_waiting_and_loses_nothing():
    async def run():
        h = Hearing()
        gone = asyncio.get_running_loop().create_future()
        waiting = asyncio.create_task(h.next("c", None, 5, gone))
        await asyncio.sleep(0.01)
        gone.set_result(b"")
        assert await waiting is None
        heard = h.deliver("after the hang up")
        assert heard["to"] == "c"
        taken = await h.next("c", None, 1)
        h.give_back("c", taken)
        assert (await h.next("c", None, 1))["text"] == "after the hang up"

    asyncio.run(run())


def test_a_listen_whose_caller_hung_up_returns_nothing_and_keeps_the_utterance():
    async def run():
        h = hub()
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app"):
                assert await control(h, op="listen", client="mcp_1", timeout_s=5) == {"value": None}
                assert h.hearing.deliver("still here")["to"] == "mcp_1"
                assert (await held_open(h, op="listen", client="mcp_1", timeout_s=5))["value"]["text"] == "still here"

    asyncio.run(run())


def test_listen_needs_the_app():
    async def run():
        h = Hub(None)
        result = await control(h, op="listen", client="mcp_1", timeout_s=0.05)
        assert result == {"error": NOT_RUNNING}

    asyncio.run(run())


def test_addressed_only_answers_only_a_named_agent():
    clock = Clock()
    h = Hearing(clock=clock)
    listening(h, clock, "a", "Claude")
    assert h.deliver("what is for dinner", named_only=True) is None
    assert h.deliver("Claude, what is for dinner", named_only=True)["to"] == "Claude"
    assert h.deliver("what is for dinner")["to"] == "Claude"  # the other talk modes: the last caller


@pytest.mark.parametrize("addressed_only", [False, True])
def test_the_wake_word_mode_drops_unnamed_speech_and_says_where_speech_went(monkeypatch, addressed_only):
    said = iter(["is the oven on", "Claude, open the build log"])

    async def transcribe(pcm, rate):
        return next(said)

    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        h = hub()
        h.hearing.touch("chat", name="Claude").listens = True
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                s.addressed_only = addressed_only
                started = []

                async def start(*a, **k):
                    started.append(a)

                s.start = start
                for _ in range(2):
                    await s.listen(b"\x00\x20" * 4800)
                    if _ == 0:
                        assert len(h.hearing.listeners["chat"].heard) == (0 if addressed_only else 1)
                label = await until(ws, "computer.label.updated", detail="Sent to Claude")
                assert label["label"] == s.status
                heard = [u["text"] for u in h.hearing.listeners["chat"].heard]
                assert heard == (
                    ["Claude, open the build log"]
                    if addressed_only
                    else ["is the oven on", "Claude, open the build log"]
                )
                assert not started

    asyncio.run(run())


@pytest.mark.parametrize("bad", ["yes", 1, None])
def test_addressed_only_must_be_true_or_false(bad):
    async def run():
        async with client() as (_, s):
            with pytest.raises(ValueError, match="addressed_only"):
                await s.create({"modes": ["dry-run"], "addressed_only": bad})

    asyncio.run(run())


def test_the_app_hears_each_change_to_the_agents_present():
    clock = Clock()
    h = Hearing(clock=clock, ttl_s=60)
    told = []
    h.on_change = told.append
    h.touch("a", "claude-code")  # appears, unnamed: shown as its kind
    h.touch("a", "claude-code")  # nothing changed: nothing told
    h.give_name("a", "Ada")  # the user named it in the app
    with pytest.raises(ValueError, match="unknown agent"):
        h.give_name("nobody", "x")
    assert told == [
        [dict(id="a", name=None, kind="claude-code", listening=False, seat=None)],
        [dict(id="a", name="Ada", kind="claude-code", listening=False, seat=None)],
    ]
    clock.t += 61
    h.sweep()  # gone quiet
    assert told[-1] == []


def test_a_name_the_user_gave_wins_and_reaches_the_agent():
    async def run():
        clock = Clock()
        h = Hearing(clock=clock)
        told = []
        h.on_change = told.append
        h.touch("a", "codex")
        assert await h.next("a", "codex-chat", 0.01) is None  # listens once under its own name
        h.give_name("a#codex-chat", "Ada")  # the user names it in the app (agents.updated id)
        waiting = asyncio.create_task(h.next("a", "codex-chat", 2))
        await asyncio.sleep(0.01)
        assert told[-1][-1] == dict(id="a#codex-chat", name="Ada", kind="codex", listening=True, seat=None)
        assert h.whoami("a") == dict(id="a#codex-chat", name="Ada", given="Ada", kind="codex")
        assert h.deliver("Ada, open the notes")["addressed"] == "Ada"
        assert (await waiting)["to"] == "Ada"
        assert told[-1][0]["listening"] is False
        assert h.deliver("codex chat, hello")["addressed"] is None  # its own name no longer reaches it

    asyncio.run(run())


def test_the_app_session_gets_the_actor_rows_on_connect_and_when_they_change():
    async def run():
        h = hub()
        ada = dict(id="ai:a", name="Ada", voice="af_heart", working_on="the forehand edit", speaking=True)
        h.set_actors([ada])
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                assert (await until(ws, "actors.updated"))["actors"] == [ada]  # sent when the app connects
                h.set_actors([ada, dict(ada, id="ai:b", name="Theo", speaking=False)])
                shown = await until(ws, "actors.updated")
                assert [a["name"] for a in shown["actors"]] == ["Ada", "Theo"]

    asyncio.run(run())


def test_the_app_session_gets_the_agents_and_names_one(monkeypatch):
    async def run():
        h = hub()
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                assert (await until(ws, "agents.updated"))["agents"] == []  # sent when the app connects
                await control(h, op="tasks", client="mcp_1", kind="claude-code")
                shown = await until(ws, "agents.updated")
                assert len(shown["agents"]) == 1
                assert {k: v for k, v in shown["agents"][0].items() if k != "seat"} == dict(
                    id="mcp_1", name=None, kind="claude-code", listening=False
                )
                await ws.send(json.dumps({"type": "agent.name", "data": {"id": "mcp_1", "name": "Ada"}}))
                shown = await until(ws, "agents.updated")
                assert shown["agents"][0]["name"] == "Ada"
                me = await control(h, op="whoami", client="mcp_1")
                assert me["value"] == dict(id="mcp_1", name="Ada", given="Ada", kind="claude-code")

    asyncio.run(run())


def test_unnamed_speech_goes_to_the_agent_waiting_not_one_that_stopped():
    async def run():
        clock = Clock()
        h = Hearing(clock=clock)
        waiting = asyncio.create_task(h.next("main", None, 2))
        await asyncio.sleep(0.01)
        clock.t += 1
        assert await h.next("other", "checker", 0.01) is None  # called last, but no longer waiting
        assert h.deliver("press it again")["to"] == "main"
        assert (await waiting)["text"] == "press it again"
        assert h.deliver("checker, are you there")["to"] == "checker"  # a name still reaches it

    asyncio.run(run())


def test_one_name_never_answers_for_two_agents_and_the_conversation_keeps_its_lines():
    """Jibran, Dec 16 2026 9:04 PM CST: the lead listened as "Claude" while a helper started from the same chat (one
    MCP connection) listened as "Claude" too and took his line. Each name is now one agent."""

    async def run():
        clock = Clock()
        h = Hearing(clock=clock)
        lead = asyncio.create_task(h.next("chat", "Claude", 2))
        await asyncio.sleep(0.01)
        with pytest.raises(ValueError, match="already answers to Claude"):
            await h.next("other-chat", "claude", 0.01)  # another connection, same name: refused
        helper = asyncio.create_task(h.next("chat", "freefall-speak", 2))  # same connection, its own name
        await asyncio.sleep(0.01)
        assert h.deliver("Claude, can you hear me")["to"] == "Claude"
        assert (await lead)["text"] == "Claude, can you hear me"
        clock.t += 1
        assert h.deliver("did you hear what I said")["to"] == "Claude"  # unnamed: still his conversation
        assert h.deliver("freefall speak, say hi")["to"] == "freefall-speak"
        assert (await helper)["text"] == "freefall speak, say hi"
        assert h.deliver("and you")["to"] == "freefall-speak"  # the named one is now the conversation
        with pytest.raises(ValueError, match="already answers to Claude"):
            h.give_name("chat#freefall-speak", "Claude")

    asyncio.run(run())


@pytest.mark.parametrize("answers", [False, True])
def test_speech_for_an_agent_not_listening_wakes_its_chat_and_nothing_is_spoken_for_it(monkeypatch, tmp_path, answers):
    """Jibran, Dec 16 2026 8:58 PM CST: "i say stuff outliud and no one is repsonding to me". A line for an agent that
    is not inside xdive_listen goes into its chat as a new turn (the chat's own command, here a stand-in for
    `t3 thread send <thread> -`), and nothing is spoken for it: no holding line (R147)."""
    import sys

    from xdive.server import wake

    got = tmp_path / "turn.txt"
    route = [
        sys.executable,
        "-c",
        "import sys,pathlib; pathlib.Path(sys.argv[1]).write_text(sys.argv[2] + '|' + sys.stdin.read())",
    ]
    rules = dict(wake.RULES)
    rules["routes"] = [
        {"id": "stand-in", "needs": ["T3CODE_THREAD_ID"], "run": [*route, str(got), "{T3CODE_THREAD_ID}"]}
    ]
    monkeypatch.setattr(wake, "RULES", rules)

    async def transcribe(pcm, rate):
        return "are you there"

    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        h = hub()
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                said = []
                s.speaker = fake_speaker(said)
                await control(
                    h,
                    op="tasks",
                    client="mcp_1",
                    kind="claude-code",
                    where={"T3CODE_THREAD_ID": "import:claudeAgent:abc"},
                )
                assert await control(h, op="listen", client="mcp_1", name="Clive", timeout_s=0.01) == {"value": None}
                await s.listen(b"\x00\x20" * 4800)  # nobody is inside xdive_listen now
                for _ in range(200):
                    if got.exists():
                        break
                    await asyncio.sleep(0.01)
                thread, words = got.read_text().split("|", 1)
                assert thread == "import:claudeAgent:abc"
                assert '"are you there"' in words and "Do not call xdive_listen" in words
                assert not h.hearing.listeners["mcp_1#clive"].heard  # in its chat, not queued as well
                if answers:
                    await control(h, op="tasks", client="mcp_1")  # the woken chat calls back in time
                await asyncio.sleep(0.5)
                assert said == []

    asyncio.run(run())


def test_a_chat_id_that_is_not_a_plain_id_is_never_used():
    from xdive.server import wake

    assert wake.clean_where({"T3CODE_THREAD_ID": "abc; rm -rf ~", "CLAUDE_CODE_SESSION_ID": "ca36-1"}) == {
        "CLAUDE_CODE_SESSION_ID": "ca36-1"
    }
    assert wake.where_of({"T3CODE_THREAD_ID": "import:claudeAgent:x", "OTHER": "y"}) == {
        "T3CODE_THREAD_ID": "import:claudeAgent:x"
    }


def test_fast_first_words_play_beside_the_agent_the_line_is_for_and_every_line_is_kept_as_a_row(monkeypatch, tmp_path):
    """V80-16G single-voice routing: when the fast route row handles a conversational line directly (`answer now`),
    it speaks immediately as xdive and does NOT double-wake the slow chat to repeat an answer seconds later; when the
    router says `real work`, the fast tier stays silent and wakes the agent. Every spoken line is kept as a row."""
    from xdive.server import answer

    routes = tmp_path / "model-routes.json"
    routes.write_text(
        json.dumps(
            {
                "answer-a-persons-message": {
                    "answerer": {"model": "answerer-y", "url": "http://127.0.0.1:1/a", "system": "You are {name}."},
                    "router": {
                        "url": "http://127.0.0.1:1/r",
                        "question": "Is it an answer?",
                        "options": ["answer now", "real work"],
                        "answers_now_when": "answer now",
                    },
                }
            }
        )
    )

    async def sentences(row, text, name):
        assert row["answerer"]["model"] == "answerer-y" and name == "xdive"
        yield "Yes, I hear you."
        yield "It is ten past three."

    spoken_lines = iter(["Clive, can you hear me", "Clive, run the full build"])

    async def transcribe(pcm, rate):
        return next(spoken_lines)

    async def route(row, text):
        return "answer now" if "hear me" in text else "real work"

    monkeypatch.setattr(answer, "sentences", sentences)
    monkeypatch.setattr(answer, "route", route)
    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        h = hub()
        h.cfg.answer_routes = str(routes)
        woke = []
        h.hearing.on_unanswered = lambda listener, heard: woke.append(heard["text"]) or True
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                s.conversation.folder = tmp_path / "conversation"
                said = []
                s.speaker = fake_speaker(said)
                started = []

                async def start(*a, **k):
                    started.append(a)

                s.start = start
                await control(h, op="tasks", client="mcp_1")
                assert await control(h, op="listen", client="mcp_1", name="Clive", timeout_s=0.01) == {"value": None}
                # Turn 1: fast tier handles directly -> single voice, no slow double-wake!
                await s.listen(b"\x00\x20" * 4800)
                assert woke == []
                await until(ws, "computer.label.updated", detail="Answered")
                assert said == ["Yes, I hear you.", "It is ten past three."]
                assert not started
                # Turn 2: real work -> fast tier stays silent and wakes Clive!
                await s.listen(b"\x00\x20" * 4800)
                assert woke == ["Clive, run the full build"]
                await until(ws, "computer.label.updated", detail="Sent to Clive")
                assert said == ["Yes, I hear you.", "It is ten past three."]
                await control(h, op="act", client="mcp_1", lines=['say "Here is the real answer."'])
                rows = [
                    json.loads(x)
                    for f in (tmp_path / "conversation").glob("*.jsonl")
                    for x in f.read_text().splitlines()
                ]
                assert [(r["speaker"], r["name"], r["text"]) for r in rows] == [
                    ("person", "Clive", "Clive, can you hear me"),
                    ("ai", "xdive", "Yes, I hear you."),
                    ("ai", "xdive", "It is ten past three."),
                    ("person", "Clive", "Clive, run the full build"),
                    ("ai", "Clive", "Here is the real answer."),
                ]
                assert len({r["session"] for r in rows}) == 1 and all(r["at"][-6] in "+-" for r in rows)

    asyncio.run(run())


def test_an_open_chat_that_never_listened_is_woken_however_long_it_was_quiet():
    """Brian, Dec 17 2026 12:27 PM CST: "i just talked aloud then u had kept talking". His chat's MCP server was
    running but had not called the brain for 600 s, so his words went to the planner. A chat counts while its MCP
    server holds `present`; one that can be woken takes speech though it never listened."""
    clock = Clock()
    h = Hearing(clock=clock, ttl_s=60)
    h.can_wake = lambda x: bool(x.where)
    chat = h.touch("chat", "claude-code", where={"T3CODE_THREAD_ID": "t1"})
    chat.present = 1
    h.touch("observer")  # called once, no chat to wake, holds nothing
    clock.t += 3600
    assert h.deliver("are you there")["to"] == "claude-code"
    # Listening under a name makes it that one agent, never two.
    listening(h, clock, "chat#claude", "Claude").where = chat.where
    assert [x.client for x in h.alive()] == ["chat#claude"]
    clock.t += 3600
    assert h.deliver("still there")["to"] == "Claude"
    # Its chat closed (the MCP server let go): after the TTL it is gone and the planner takes speech again.
    chat.present = 0
    clock.t += 61
    h.sweep()
    assert h.deliver("anyone") is None and "observer" not in h.listeners


def test_a_held_present_connection_wakes_the_chat_after_the_ttl(monkeypatch, tmp_path):
    import sys

    from xdive.server import wake

    got = tmp_path / "turn.txt"
    rules = dict(wake.RULES)
    rules["routes"] = [
        {
            "id": "stand-in",
            "needs": ["T3CODE_THREAD_ID"],
            "run": [
                sys.executable,
                "-c",
                "import sys,pathlib; pathlib.Path(sys.argv[1]).write_text(sys.argv[2] + '|' + sys.stdin.read())",
                str(got),
                "{T3CODE_THREAD_ID}",
            ],
        }
    ]
    monkeypatch.setattr(wake, "RULES", rules)

    async def transcribe(pcm, rate):
        return "are you there"

    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        h = hub()
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                s.speaker = fake_speaker()
                reader = asyncio.StreamReader()
                req = dict(
                    op="present",
                    client="mcp_9",
                    kind="claude-code",
                    where={"T3CODE_THREAD_ID": "import:claudeAgent:xyz"},
                    name="Clive",
                    ago_s=5000,  # it last called long before this brain started
                )
                reader.feed_data(json.dumps(req).encode() + b"\n")
                w = _Writer()
                held = asyncio.create_task(h.control(reader, w))
                for _ in range(100):
                    if w.out:
                        break
                    await asyncio.sleep(0.01)
                assert json.loads(w.out) == {"value": "present"}
                assert [a["name"] for a in h.hearing.agents() if a["id"].startswith("mcp_9")] == [None, "Clive"]
                await s.listen(b"\x00\x20" * 4800)
                for _ in range(200):
                    if got.exists():
                        break
                    await asyncio.sleep(0.01)
                thread, words = got.read_text().split("|", 1)
                assert thread == "import:claudeAgent:xyz" and "Do not call xdive_listen" in words
                reader.feed_eof()  # the MCP server exited
                await held
                assert h.hearing.listeners["mcp_9"].present == 0

    asyncio.run(run())


def test_a_chat_that_comes_back_after_a_restart_is_present_again_at_once():
    """After a brain restart the chat's first `touch` (its MCP call or its present) makes it present with no wait."""
    h = hub()
    assert h.hearing.listeners.get("mcp_9") is None
    h.hearing.touch("mcp_9", "claude-code", where={"T3CODE_THREAD_ID": "import:claudeAgent:x"})
    assert h.hearing.present(h.hearing.listeners["mcp_9"]) is True


@pytest.mark.parametrize("said, instant", [("scroll down", True), ("Clive, scroll down", False)])
def test_a_fixed_command_runs_with_no_model_and_wakes_no_agent_unless_it_names_one(monkeypatch, said, instant):
    """Voice plan V5.2: an unnamed "scroll down" with a listening agent runs as a fixed command with no model and wakes
    no agent. "Clive, scroll down" names the agent, so the agent hears it and no command runs."""

    async def transcribe(pcm, rate):
        return said

    monkeypatch.setattr("xdive.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
    monkeypatch.setattr("xdive.server.session.heard_speech", lambda *_: True)

    async def run():
        h = hub()
        h.cfg.answer_routes = ""  # no answer row: the words are judged for a command before any answer
        delivered, commands = [], []
        h.hearing.deliver = lambda text, named_only=False, wake=True: delivered.append(text) or {"to": "Clive"}
        with socket_dir() as tmp:
            async with app_session(h, tmp, "app") as (ws, s):
                s.speaker = fake_speaker([])
                s.start_instant = lambda text, intent, *a, **k: commands.append(text)
                await control(h, op="tasks", client="mcp_1")
                assert await control(h, op="listen", client="mcp_1", name="Clive", timeout_s=0.01) == {"value": None}
                await s.listen(b"\x00\x20" * 4800)
                assert commands == (["scroll down"] if instant else [])
                assert delivered == ([] if instant else [said])

    asyncio.run(run())
