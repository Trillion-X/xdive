"""Writes the time and what it sees whenever that changes. It asks the apps and X, never the driver.
watch.py desk <log>: the window in front and the pointer. watch.py letters <app> <log>: how many letters an app holds.
watch.py title <words in a title> <log>: a number a page writes in its title. watch.py held: keys and buttons that are down."""
import re, struct, sys, time
kind, log = sys.argv[1], sys.argv[-1]
if kind == "letters":
    import gi; gi.require_version("Atspi", "2.0"); from gi.repository import Atspi
    def find(a, d=0):
        if a is None or d > 14: return None
        if a.get_role() == Atspi.Role.TEXT: return a
        return next((r for i in range(a.get_child_count()) if (r := find(a.get_child_at_index(i), d + 1))), None)
    desk = Atspi.get_desktop(0)
    app = next(a for i in range(desk.get_child_count()) if (a := desk.get_child_at_index(i)) and sys.argv[2] in (a.get_name() or "").lower())
    field = find(app); see = lambda: Atspi.Text.get_character_count(field)
else:
    from x import X, D, ROOT, atom, prop, pointer, keys_down
    if kind == "held":
        print("keys", keys_down(), "buttons", pointer()[2] & 0x1F00); sys.exit()
    active, name, lists = atom("_NET_ACTIVE_WINDOW"), atom("_NET_WM_NAME"), atom("_NET_CLIENT_LIST")
    def windows(): raw = prop(ROOT, lists) or b""; return struct.unpack(f"{len(raw)//8}Q", raw)
    def see():
        if kind == "desk":
            x, y, _ = pointer(); front = prop(ROOT, active); return f"{struct.unpack('Q', front)[0] if front else 0} {x},{y}"
        title = (prop(mine, name) or b"").decode(); found = re.search(r"\d+", title); return int(found[0]) if found else 0
    if kind == "title": mine = next(w for w in windows() if sys.argv[2] in (prop(w, name) or b"").decode())
last, out = None, open(log, "w", buffering=1)
while True:
    now = see()
    if now != last: out.write(f"{time.time()} {now}\n"); last = now
    time.sleep(0.001)
