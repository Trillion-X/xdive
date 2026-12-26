"""Breaks each rule of a game with friends once, and says which test sees it. A rule no test sees is a rule without a test.
red.py <play-moments> <copies side by side>"""
import pathlib, re, shutil, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
from queue import Queue

GAMES, SHELF = "src/friends/games.rs", "src/shelf/friend.rs"
RULES = [  # what is broken, where, the line, the line after, the test that has to see it
    ("the starter pressed just now", SHELF, "if pressed && !busy.wait {", "if false {", "whoever_starts_it_pressed_just_now"),
    ("a password holds back the starter too", SHELF, "if pressed && !busy.wait {", "if pressed {", "whoever_starts_it_pressed_just_now"),
    ("an AI pressed nothing", GAMES, 'let pressed = ask["by"].is_null();', "let pressed = true;", "whoever_starts_it_pressed_just_now"),
    ("a share only players watch holds nothing back", GAMES, "if self.here.iter().filter(|(_, person)| person.watches).all(|(id, _)| plays(id)) {", "if false {", "a_share_only_the_players_watch_holds_no_game_back"),
    ("a share somebody else watches counts", GAMES, "if self.here.iter().filter(|(_, person)| person.watches).all(|(id, _)| plays(id)) {", "if true {", "a_share_only_the_players_watch_holds_no_game_back"),
    ("another room sees nothing of it", GAMES, "if self.here.iter().filter(|(_, person)| person.watches).all(", "if self.here.iter().all(", "a_share_only_the_players_watch_holds_no_game_back"),
    ("only the share of the own room", GAMES, "busy.retain(|word| own.is_none_or(|own| !own.contains(word)));", "busy.clear();", "a_share_only_the_players_watch_holds_no_game_back"),
    ("two of one name", GAMES, "&& named(&person.name) == 1", "&& named(&person.name) > 0", "a_share_only_the_players_watch_holds_no_game_back"),
    ("somebody called like the person", GAMES, "person.name != me && ", "", "a_share_only_the_players_watch_holds_no_game_back"),
    ("somebody begins to watch before the yes", GAMES, 'if choice == "once" && self.may_join(data, shelf, state, from, &invite.people, &invite.me) != Asks::Now {', 'if choice == "once" && false {', "somebody_who_begins_to_watch_holds_it_back_until_they_leave"),
    ("somebody begins to watch before it begins", GAMES, "if self.may_join(data, shelf, state, from, &people, &me) != Asks::Now {", "if false {", "somebody_who_begins_to_watch_holds_it_back_until_they_leave"),
    ("not over a password at the beginning", GAMES, "if !is_free {", "if false {", "no_game_starts_over_a_call"),
    ("only the starter ends it", GAMES, 'let is_host = game.host.as_deref() == Some(from);', "let is_host = true;", "a_go_without_a_yes_starts_nothing"),
    ("only those who were asked", GAMES, "|| people.iter().any(|name| !game.people.contains(name)) {", "{", "a_go_without_a_yes_starts_nothing"),
    ("a game begins once", GAMES, '"go" if is_host && !game.begun =>', '"go" if is_host =>', "a_go_without_a_yes_starts_nothing"),
    ("who may only watch can't ask", GAMES, "if !self.may_send || !id", "if !id", "nobody_who_may_only_watch_plays_or_asks"),
    ("a yes of somebody who was not asked", GAMES, "if !game.asked.contains(from) {\n                    return true;\n                }", "", "a_yes_counts_once_and_only_from_who_was_asked"),
    ("an id is letters, numbers and dashes", GAMES, "!id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')", "id.is_empty()", "an_invitation_that_is_broken_asks_nothing"),
    ("each name once", GAMES, "|| !are_apart ", "", "an_invitation_that_is_broken_asks_nothing"),
    ("only a game for more than one", GAMES, 'got.row["who"] != "together" || ', "", "an_invitation_that_is_broken_asks_nothing"),
    ("two invite each other at once", GAMES, "Some(mine) if mine.id.as_str() < id => return,", "Some(_) if false => return,", "two_who_ask_each_other_at_once_get_one_game"),
    ("a second invitation during a game", GAMES, 'None if self.game.is_some() => return out.push(reply(from, id, "in-a-game")),', "", "one_game_at_a_time"),
    ("a second game of one's own", GAMES, "if self.game.is_some() {\n            return Err", "if false {\n            return Err", "one_game_at_a_time"),
    ("an older app", GAMES, '("playing" | "waiting", false) =>', '("playing", true) =>', "an_older_app_is_said_to_not_know_games"),
    ("what was filled in stays", GAMES, "        without_what_was_filled_in(data, &mut row);\n", "", "what_the_starter_filled_in_stays_with_them"),
    ("ten seconds for the rest", GAMES, "&& now - enough < number", "&& now - enough <= number", "a_room_begins_when_enough_are_there_and_waits_ten_seconds_for_the_rest"),
    ("nobody is waited for without end", GAMES, "now - invite.at.unwrap_or(invite.since) >= long || never", "never", "nobody_is_waited_for_without_end"),
    ("who leaves is out", GAMES, "if was_in && game.begun {", "if false {", "who_leaves_is_out"),
    ("Escape ends it for the others", GAMES, "Some(host) if stopped => out.push(bye(host, &game.id)),", "", "stopping_ends_it_for_the_others"),
    ("a game at its end is cut short nowhere", GAMES, "filter(|_| stopped || !game.begun)", "filter(|_| true)", "stopping_ends_it_for_the_others"),
]
DRAWS = "show/far.mjs"
RULES += [(what, DRAWS, line, after, test) for what, line, after, test in [
    ("my paddle is where my pointer is", "if (isNew && pointer) atMyHand", "if (false) atMyHand", "half a second into the rally"),
    ("what I press gives way at once", "soon.push({ c: 'move', piece: thing.piece, move, ms: null });", "", "what I press gives way"),
    ("a friend hits what they saw", "within(isNumber(time) ? time : now, now - value('look-back-ms'), now)", "now", "a friend hits what they saw"),
    ("nothing begins without the friend", "still = waiting !== null || !!leaving?.ends;", "still = !!leaving?.ends;", "both begin together"),
    ("a break: the starter's game waits", "waiting = fewest && here", "waiting = held && fewest && here", "a break of five seconds"),
    ("a break: the friend's picture waits", "const gone = silent > value('silent-ms') || (leaving", "const gone = (leaving", "what I press while the line is gone"),
    ("silence ends it for the starter", "if (now - others.get(name).heard > value('gone-ms')) leave(name);", "", "twenty seconds of silence"),
    ("silence ends it for the friend", "if (silent > value('gone-ms') && !leaving) leaving = { at, name: from };", "", "twenty seconds of silence"),
    ("the goodbye without a line", "row?.goodbye?.length ? core.call", "false ? core.call", "the goodbye of a row"),
    ("Escape of a friend", "if (said.k === 'bye') return leave(from);", "", "Escape"),
    ("Escape is over at once", "return finish([], 'stopped');", "return { ok: true, out: [] };", "Escape"),
    ("a lost message is asked for", "else if (at - gap > 500) again();", "", "a sure message that got lost"),
    ("a message twice is done once", "taken === null || said.n <= taken) return;", "taken === null) return;", "a sure message that comes twice"),
    ("only commands of the list", "if (value !== undefined) kept[field] = value;", "kept[field] = command[field];", "only commands of the list"),
    ("words are cleaned", "(typeof value === 'string' ? clean(value) : undefined)", "value", "words are cleaned"),
    ("a cursor moves when the row said so", "return cursors && command.thing", "return command.thing", "only commands of the list"),
    ("never too many things", "if (table.things.size >= rows.limits.things.value || thing) return [];", "if (thing) return [];", "never more things"),
    ("only from the starter", "who !== from || said?.id !== id) return;", "said?.id !== id) return;", "never more things"),
    ("a game with another id, at the friend's", "who !== from || said?.id !== id) return;", "who !== from) return;", "never more things"),
    ("a game with another id, at the starter's", "if (said?.id !== id || !seats.includes(from)) return;", "if (!seats.includes(from)) return;", "a hand of another game"),
    ("somebody who is not in it", "if (said?.id !== id || !seats.includes(from)) return;", "if (said?.id !== id) return;", "a friend gives a place"),
    ("no noise", "&& isNoise(kept, t))", "&& false)", "no noise"),
    ("a hand stays on the screen", "one.at = [within(said.x, 0, 1), within(said.y, 0, 1)];", "one.at = [said.x, said.y];", "a hand of another game"),
    ("letters stay with who types them", "KEYS.includes(key) || (isTyped(row) && LETTER.test(key))", "KEYS.includes(key) || LETTER.test(key)", "a friend gives a place"),
]]

whole, side = pathlib.Path(sys.argv[1]), int(sys.argv[2])
def tests(at, file):
    if file == DRAWS:
        done = subprocess.run(["node", "--test", "--test-reporter=tap", "test/far.test.mjs"], cwd=at, capture_output=True, text=True)
        return done.returncode, set(re.findall(r"^\s*not ok \d+ - (.+)", done.stdout, re.M)), done.stdout + done.stderr
    at = at / "do-work/rust"
    done = subprocess.run(["cargo", "test", "--locked", "--lib", "friends::tests"], cwd=at, capture_output=True, text=True)
    return done.returncode, set(re.findall(r"^test (\S+) \.\.\. FAILED", done.stdout, re.M)), done.stdout + done.stderr
for file in [GAMES, DRAWS]:
    code, red, said = tests(whole, file)
    print("unbroken: exit", code, *red, flush=True)
    if code: sys.exit(said[-3000:])
places = Queue()
for n in range(side):
    # Beside the crate, so that what it reads from the folders above is still there.
    at = whole.with_name(f"{whole.name}-{n}")
    shutil.copytree(whole, at, symlinks=True, copy_function=shutil.copy2)
    places.put(at)
def broken(rule):
    what, file, line, after, test = rule
    at = places.get()
    try:
        path = at / file if file == DRAWS else at / "do-work/rust" / file
        text = path.read_text()
        if text.count(line) != 1: return f"NOT THERE  {what}: {text.count(line)} times"
        path.write_text(text.replace(line, after))
        code, red, said = tests(at, file)
        path.write_text(text)
        names = sorted(name.rsplit("::", 1)[-1] for name in red)
        if not red and code: return f"NOT BUILT  {what}: " + " ".join(re.findall(r"^error.*", said, re.M)[:3])
        return f"{'red' if any(name.startswith(test) for name in names) else 'NOT SEEN'}  {what}: {', '.join(names) or 'nothing'}"
    finally: places.put(at)
bad = 0
with ThreadPoolExecutor(side) as pool:
    for line in pool.map(broken, RULES):
        print(line, flush=True); bad += not line.startswith("red")
print(len(RULES) - bad, "of", len(RULES), "rules are seen by their test"); sys.exit(bad > 0)
