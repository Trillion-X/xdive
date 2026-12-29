"""What this computer shows and what it works on, for the person's own wall of computers in xdive.

xdive sends this text over ssh and keeps the line open. Nothing is installed here and nothing is written to the disk.
One line in: {"edge": the picture's longest side in pixels, 0 for none}. One line out as JSON, then as many bytes of JPEG as "picture" says.
The first argument is the computer's entry: "jobs", a command that prints the named jobs here as JSON, and "answers", {name: port}.
The person's own computer also gets "ais" with each question, the processes that hold the AIs' connections to xdive. It answers with "reached",
{the address ssh goes to: those of them that have a line to it now}.
"""

import ctypes
import json
import math
import os
import re
import signal
import socket
import subprocess
import sys
import time

MAC = sys.platform == "darwin"
ENTRY = json.loads(sys.argv[1]) if len(sys.argv) > 1 else {}
AT_WORK = 0.25  # of one processor, since the last look
NOBODY_ASKS = 60  # seconds without a question, then it ends by itself: a lost line doesn't always say so
LOOKS_APART = 1.0  # seconds between two looks at the programs, however fast the pictures are asked for
THE_SYSTEMS_OWN = ("/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/usr/lib/systemd/", "sshd", "[", "(")
RUNS_OTHERS = re.compile(r"^(python[\d.]*|node|bun|deno|ruby|perl|(ba|z|da|fi)?sh|env|nice|sudo|timeout)$", re.I)


def name_of(words):
    """What a person would call it: the script for a program that only runs others. Never the rest of its words: keys can stand there."""
    words = words.split(" ")
    first = words[0].rsplit("/", 1)[-1].lstrip("-")
    if RUNS_OTHERS.match(first):
        rest = iter(words[1:])
        for word in rest:
            if word in ("-c", "-e", "-p", "--eval"):
                break
            if word in ("-r", "--require", "--import", "--loader", "--experimental-loader", "-n"):
                next(rest, "")
            elif not word.startswith("-") and "=" not in word and ("/" in word or "." in word.strip("0123456789.")):
                inner = word.rstrip("/").rsplit("/", 1)[-1]
                return first if RUNS_OTHERS.match(inner) else inner
    return first


def job_name(what):
    """A job without a name comes as its command: then only the script and its folder, or what stands before the first option."""
    first = what.split(" ", 1)[0]
    if "/" not in first and not RUNS_OTHERS.match(first):
        return re.split(r" --?[A-Za-z]", what, maxsplit=1)[0]
    for word in what.split(" "):
        if word.startswith("-"):
            break  # what follows an option can be anything
        if "=" not in word and not RUNS_OTHERS.match(word.rsplit("/", 1)[-1]):
            return "/".join(word.strip("/").split("/")[-2:])
    return first.rsplit("/", 1)[-1]


def seconds(text):
    """ps writes [[days-]hours:]minutes:seconds[.hundredths]."""
    days, _, rest = text.rpartition("-")
    total = 0.0
    for part in rest.split(":"):
        total = total * 60 + float(part)
    return total + 86400 * int(days or 0)


def programs():
    """{number: (parent, seconds it has run, seconds it has computed, its words)}"""
    said = subprocess.run(
        ["ps", "-Awwo", "pid=,ppid=,etime=,time=,args="], capture_output=True, text=True, errors="replace"
    ).stdout
    found = {}
    for line in said.splitlines():
        parts = line.split(None, 4)
        if len(parts) == 5:
            found[int(parts[0])] = (int(parts[1]), seconds(parts[2]), seconds(parts[3]), parts[4])
    if not MAC:  # its ps only counts whole seconds
        tick = os.sysconf("SC_CLK_TCK")
        for pid, (parent, age, _, words) in list(found.items()):
            try:
                with open(f"/proc/{pid}/stat") as file:
                    numbers = file.read().rpartition(")")[2].split()
                found[pid] = (parent, age, (int(numbers[11]) + int(numbers[12])) / tick, words)
            except (OSError, IndexError):
                found.pop(pid)
    return found


def processor():
    """(computing, all), counted since it started."""
    if MAC:
        lib = ctypes.CDLL(None)
        ticks, count = (ctypes.c_uint32 * 4)(), ctypes.c_uint32(4)
        lib.host_statistics(lib.mach_host_self(), 3, ticks, ctypes.byref(count))
        return sum(ticks) - ticks[2], sum(ticks)
    with open("/proc/stat") as file:
        row = list(map(int, file.readline().split()[1:9]))
    return sum(row) - row[3] - row[4], sum(row)


def jobs():
    """The jobs somebody gave a name: [{"what", "seconds", "log", "chat"}]. The entry says how to ask for them."""
    if not ENTRY.get("jobs"):
        return []
    try:
        said = subprocess.run(
            ["sh", "-c", ENTRY["jobs"]], capture_output=True, text=True, timeout=8, stdin=subprocess.DEVNULL
        ).stdout
        named = [(one["what"], one) for one in json.loads(said) if isinstance(one.get("what"), str)]
        # Those somebody gave a name come first.
        return [
            {**one, "what": job_name(what)}
            for what, one in sorted(named, key=lambda each: job_name(each[0]) != each[0])
        ]
    except (subprocess.TimeoutExpired, ValueError, TypeError, AttributeError):
        return []


def last_lines(path, most=14):
    try:
        with open(path, "rb") as file:
            file.seek(0, 2)
            file.seek(max(0, file.tell() - 6000))
            text = file.read().decode(errors="replace")
    except (OSError, TypeError):
        return []
    text = re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*\x07?", "", text)
    lines = [
        re.sub(r"[^\S ]|[^ -~\u00a0-\uffff]", "", line.rsplit("\r", 1)[-1]).rstrip()[:160]
        for line in text.replace("\r\n", "\n").split("\n")
    ]
    return [line for line in lines if line][-most:]


def answers(port):
    try:
        socket.create_connection(("127.0.0.1", port), 0.3).close()
        return True
    except OSError:
        return False


class Screen:
    """The Mac's main screen, straight from memory into a JPEG."""

    def __init__(self):
        c, kit = ctypes, "/System/Library/Frameworks/%s.framework/%s"
        self.G, self.I, self.F = (c.CDLL(kit % (name, name)) for name in ("CoreGraphics", "ImageIO", "CoreFoundation"))
        P, L, S = c.c_void_p, c.c_long, c.c_size_t
        for lib, name, back, takes in [
            (self.G, "CGMainDisplayID", c.c_uint32, []),
            (self.G, "CGDisplayCreateImage", P, [c.c_uint32]),
            (self.G, "CGImageRelease", None, [P]),
            (self.G, "CGImageGetWidth", S, [P]),
            (self.G, "CGImageGetHeight", S, [P]),
            (self.G, "CGDisplayIsAsleep", c.c_uint32, [c.c_uint32]),
            (self.F, "CFDataCreateMutable", P, [P, L]),
            (self.F, "CFDataGetLength", L, [P]),
            (self.F, "CFDataGetBytePtr", P, [P]),
            (self.F, "CFRelease", None, [P]),
            (self.F, "CFStringCreateWithCString", P, [P, c.c_char_p, c.c_uint32]),
            (self.F, "CFNumberCreate", P, [P, L, P]),
            (self.F, "CFDictionaryCreate", P, [P, P, P, L, P, P]),
            (self.I, "CGImageDestinationCreateWithData", P, [P, P, S, P]),
            (self.I, "CGImageDestinationAddImage", None, [P, P, P]),
            (self.I, "CGImageDestinationFinalize", c.c_bool, [P]),
        ]:
            call = getattr(lib, name)
            call.restype, call.argtypes = back, takes
        self.jpeg = self.F.CFStringCreateWithCString(None, b"public.jpeg", 0x08000100)
        self.keys = [
            P.in_dll(self.I, name)
            for name in ("kCGImageDestinationImageMaxPixelSize", "kCGImageDestinationLossyCompressionQuality")
        ]

    def look(self, edge):
        c, F = ctypes, self.F
        main = self.G.CGMainDisplayID()
        image = None if self.G.CGDisplayIsAsleep(main) else self.G.CGDisplayCreateImage(main)
        if not image:
            return b""
        size, quality = c.c_int(edge), c.c_double(0.6)
        numbers = [F.CFNumberCreate(None, 9, c.byref(size)), F.CFNumberCreate(None, 13, c.byref(quality))]
        wishes = F.CFDictionaryCreate(
            None,
            (c.c_void_p * 2)(*[key.value for key in self.keys]),
            (c.c_void_p * 2)(*numbers),
            2,
            c.addressof(c.c_byte.in_dll(F, "kCFTypeDictionaryKeyCallBacks")),
            c.addressof(c.c_byte.in_dll(F, "kCFTypeDictionaryValueCallBacks")),
        )
        data = F.CFDataCreateMutable(None, 0)
        to = self.I.CGImageDestinationCreateWithData(data, self.jpeg, 1, None)
        self.I.CGImageDestinationAddImage(to, image, wishes)
        done = self.I.CGImageDestinationFinalize(to)
        picture = c.string_at(F.CFDataGetBytePtr(data), F.CFDataGetLength(data)) if done else b""
        for one in (to, data, wishes, *numbers):
            F.CFRelease(one)
        self.G.CGImageRelease(image)
        return picture


def at_work(before, now, apart):
    """What computes here now, as a person would call it: [{"name", "share" in percent of one processor, "seconds"}]"""
    own, found = {os.getpid(), os.getppid()}, {}
    for pid, (parent, age, computed, words) in now.items():
        share = (computed - before.get(pid, (0, 0, 0, ""))[2]) / apart
        if share >= AT_WORK and pid not in own and parent not in own and not words.startswith(THE_SYSTEMS_OWN):
            one = found.setdefault(name_of(words), [0.0, 0.0])
            found[name_of(words)] = [one[0] + share, max(one[1], age)]
    return [
        {"name": name, "share": round(100 * share), "seconds": round(age)}
        for name, (share, age) in sorted(found.items(), key=lambda one: -one[1][0])[:8]
    ]


def address_in(words):
    """Where ssh goes: its first word that is neither an option nor what an option takes, and the port when it isn't the usual one."""
    words, port = iter(words), "22"
    for word in words:
        if not word.startswith("-"):
            host = word.removeprefix("ssh://").rsplit("@", 1)[-1].split("/")[0]
            return (host if ":" in host else host + ":" + port).removesuffix(":22")
        takes = next((at for at, letter in enumerate(word) if at and letter in "BbcDEeFIiJkLlmOoPpQRSWw"), None)
        if takes:
            taken = word[takes + 1 :] or next(words, "")
            port = taken if word[takes] == "p" else port


def reached(now, ais):
    """{address: the AIs with a line to it}. Up from the line, the first program that is an AI's says whose it is. When several AIs share that
    program, nobody can say. Git's own lines carry files to a server, and nobody works there."""
    theirs, found = {}, {}
    for ai in ais:
        if ai in now:
            # An AI's connection is held by xdive's own small program, which the AI's program started, or by that program itself.
            theirs.setdefault(now[ai][0] if name_of(now[ai][3]).startswith("xdive") else ai, []).append(ai)
    for parent, _, _, words in now.values():
        program, *rest = words.split(" ")
        program = program.rsplit("/", 1)[-1]
        computer = address_in(rest) if program == "ssh" else None
        seen = set()
        while computer and parent > 1 and parent in now and parent not in theirs and parent not in seen:
            if name_of(now[parent][3]) == "git":
                computer = None
            seen.add(parent)
            parent = now[parent][0]
        if computer and len(theirs.get(parent, [])) == 1:
            found.setdefault(computer, set()).update(theirs[parent])
    return {computer: sorted(ais) for computer, ais in found.items()}


class _CGPoint(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]


class _CGSize(ctypes.Structure):
    _fields_ = [("width", ctypes.c_double), ("height", ctypes.c_double)]


class _CGRect(ctypes.Structure):
    _fields_ = [("origin", _CGPoint), ("size", _CGSize)]


class RemoteHands:
    """Posts explicit owner-initiated pointer and keyboard input on this Mac when Accessibility is granted."""

    KEYCODES = {
        "a": 0,
        "s": 1,
        "d": 2,
        "f": 3,
        "h": 4,
        "g": 5,
        "z": 6,
        "x": 7,
        "c": 8,
        "v": 9,
        "b": 11,
        "q": 12,
        "w": 13,
        "e": 14,
        "r": 15,
        "y": 16,
        "t": 17,
        "1": 18,
        "2": 19,
        "3": 20,
        "4": 21,
        "6": 22,
        "5": 23,
        "=": 24,
        "9": 25,
        "7": 26,
        "-": 27,
        "8": 28,
        "0": 29,
        "]": 30,
        "o": 31,
        "u": 32,
        "[": 33,
        "i": 34,
        "p": 35,
        "return": 36,
        "l": 37,
        "j": 38,
        "'": 39,
        "k": 40,
        ";": 41,
        "\\": 42,
        ",": 43,
        "/": 44,
        "n": 45,
        "m": 46,
        ".": 47,
        "tab": 48,
        "space": 49,
        "`": 50,
        "delete": 51,
        "escape": 53,
        "f1": 122,
        "f2": 120,
        "f3": 99,
        "f4": 118,
        "f5": 96,
        "f6": 97,
        "f7": 98,
        "f8": 100,
        "f9": 101,
        "f10": 109,
        "f11": 103,
        "f12": 111,
        "forwarddelete": 117,
        "home": 115,
        "end": 119,
        "pageup": 116,
        "pagedown": 121,
        "left": 123,
        "right": 124,
        "down": 125,
        "up": 126,
    }
    MOD_FLAGS = {"shift": 0x00020000, "control": 0x00040000, "option": 0x00080000, "cmd": 0x00100000}

    CGPoint = _CGPoint
    CGSize = _CGSize
    CGRect = _CGRect

    def __init__(self):
        c, kit = ctypes, "/System/Library/Frameworks/%s.framework/%s"
        self.G = c.CDLL(kit % ("CoreGraphics", "CoreGraphics"))
        self.F = c.CDLL(kit % ("CoreFoundation", "CoreFoundation"))
        self.A = c.CDLL(kit % ("ApplicationServices", "ApplicationServices"))
        P = c.c_void_p
        self.A.AXIsProcessTrusted.restype, self.A.AXIsProcessTrusted.argtypes = c.c_bool, []
        self.G.CGMainDisplayID.restype, self.G.CGMainDisplayID.argtypes = c.c_uint32, []
        self.G.CGDisplayBounds.restype, self.G.CGDisplayBounds.argtypes = self.CGRect, [c.c_uint32]
        self.G.CGEventCreateMouseEvent.restype = P
        self.G.CGEventCreateMouseEvent.argtypes = [P, c.c_uint32, self.CGPoint, c.c_uint32]
        self.G.CGEventCreateScrollWheelEvent.restype = P
        self.G.CGEventCreateScrollWheelEvent.argtypes = [P, c.c_uint32, c.c_uint32, c.c_int32, c.c_int32]
        self.G.CGEventCreateKeyboardEvent.restype = P
        self.G.CGEventCreateKeyboardEvent.argtypes = [P, c.c_uint16, c.c_bool]
        self.G.CGEventKeyboardSetUnicodeString.restype = None
        self.G.CGEventKeyboardSetUnicodeString.argtypes = [P, c.c_size_t, c.c_void_p]
        self.G.CGEventSetFlags.restype, self.G.CGEventSetFlags.argtypes = None, [P, c.c_uint64]
        self.G.CGEventSetIntegerValueField.restype, self.G.CGEventSetIntegerValueField.argtypes = (
            None,
            [P, c.c_uint32, c.c_int64],
        )
        self.G.CGEventPost.restype, self.G.CGEventPost.argtypes = None, [c.c_uint32, P]
        self.F.CFRelease.restype, self.F.CFRelease.argtypes = None, [P]

    def _point(self, u, v):
        b = self.G.CGDisplayBounds(self.G.CGMainDisplayID())
        nu = min(1.0, max(0.0, float(u)))
        nv = min(1.0, max(0.0, float(v)))
        return self.CGPoint(b.origin.x + nu * max(1.0, b.size.width), b.origin.y + nv * max(1.0, b.size.height))

    def _flags(self, modifiers):
        mask = 0
        for mod in modifiers or ():
            mask |= self.MOD_FLAGS.get(str(mod).lower(), 0)
        return mask

    def _post(self, event, flags=0):
        if not event:
            return
        if flags:
            self.G.CGEventSetFlags(event, flags)
        self.G.CGEventPost(0, event)  # kCGHIDEventTap = 0
        self.F.CFRelease(event)

    def perform(self, payload):
        if not self.A.AXIsProcessTrusted():
            return False, "Allow Accessibility on this computer to control it"
        kind = str(payload.get("kind", ""))
        flags = self._flags(payload.get("modifiers"))
        button_name = str(payload.get("button", "left")).lower()
        btn = 1 if button_name == "right" else 0
        clicks = max(1, int(payload.get("clicks", 1) or 1))

        if kind in ("mouse_down", "mouse_up", "mouse_move", "mouse_drag", "click", "double_click", "right_click"):
            if payload.get("u") is None or payload.get("v") is None:
                return False, "Missing coordinates"
            pt = self._point(payload["u"], payload["v"])
            if kind == "right_click":
                btn = 1
            down_type = 3 if btn == 1 else 1  # kCGEventRightMouseDown / LeftMouseDown
            up_type = 4 if btn == 1 else 2  # kCGEventRightMouseUp / LeftMouseUp
            drag_type = 7 if btn == 1 else 6  # kCGEventRightMouseDragged / LeftMouseDragged
            if kind in ("click", "double_click", "right_click"):
                count = 2 if kind == "double_click" else 1
                for step in range(1, count + 1):
                    for ev_type in (down_type, up_type):
                        ev = self.G.CGEventCreateMouseEvent(None, ev_type, pt, btn)
                        if ev:
                            self.G.CGEventSetIntegerValueField(ev, 1, step)  # kCGMouseEventClickState = 1
                            self._post(ev, flags)
                return True, None
            ev_type = {"mouse_down": down_type, "mouse_up": up_type, "mouse_drag": drag_type, "mouse_move": 5}[kind]
            ev = self.G.CGEventCreateMouseEvent(None, ev_type, pt, btn)
            if ev and kind in ("mouse_down", "mouse_up"):
                self.G.CGEventSetIntegerValueField(ev, 1, clicks)
            self._post(ev, flags)
            return True, None

        if kind == "drag":
            if None in (payload.get("u"), payload.get("v"), payload.get("u2"), payload.get("v2")):
                return False, "Missing drag coordinates"
            p1 = self._point(payload["u"], payload["v"])
            p2 = self._point(payload["u2"], payload["v2"])
            self._post(self.G.CGEventCreateMouseEvent(None, 1, p1, 0), flags)
            self._post(self.G.CGEventCreateMouseEvent(None, 6, p2, 0), flags)
            self._post(self.G.CGEventCreateMouseEvent(None, 2, p2, 0), flags)
            return True, None

        if kind == "scroll":
            if payload.get("u") is not None and payload.get("v") is not None:
                pt = self._point(payload["u"], payload["v"])
                self._post(self.G.CGEventCreateMouseEvent(None, 5, pt, 0), 0)
            dx = int(payload.get("dx", 0) or 0)
            dy = int(payload.get("dy", 0) or 0)
            ev = self.G.CGEventCreateScrollWheelEvent(None, 1, 2, dy, dx)  # kCGScrollEventUnitLine = 1
            self._post(ev, flags)
            return True, None

        if kind in ("key_down", "key_up", "key_tap"):
            key = str(payload.get("key") or "").strip().lower()
            code = self.KEYCODES.get(key)
            if code is None:
                return False, f"Unknown key: {key}"
            if kind in ("key_down", "key_tap"):
                self._post(self.G.CGEventCreateKeyboardEvent(None, code, True), flags)
            if kind in ("key_up", "key_tap"):
                self._post(self.G.CGEventCreateKeyboardEvent(None, code, False), flags)
            return True, None

        if kind == "text":
            text = str(payload.get("text") or "")
            if not text:
                return False, "Empty text"
            utf16 = text.encode("utf-16-le")
            buf = ctypes.create_string_buffer(utf16)
            length = len(utf16) // 2
            for is_down in (True, False):
                ev = self.G.CGEventCreateKeyboardEvent(None, 0, is_down)
                if ev:
                    self.G.CGEventKeyboardSetUnicodeString(ev, length, ctypes.byref(buf))
                    self._post(ev, flags)
            return True, None

        return False, f"Unsupported input kind: {kind}"


def main():
    signal.alarm(NOBODY_ASKS)
    screen, hands, told, named, asked = None, None, {}, [], -math.inf
    before, at, load = programs(), time.monotonic(), processor()
    time.sleep(0.5)
    for line in sys.stdin:
        signal.alarm(NOBODY_ASKS)
        asks = json.loads(line)
        input_payload = asks.get("input")
        input_ok, input_error = None, None
        if isinstance(input_payload, dict):
            if MAC:
                hands = hands or RemoteHands()
                input_ok, input_error = hands.perform(input_payload)
            else:
                input_ok, input_error = (
                    False,
                    "Remote control requires macOS Accessibility or xdive-hands on this computer",
                )
        edge = int(asks.get("edge", 0))
        fast = bool(asks.get("fast")) and bool(told)
        apart = time.monotonic() - at
        if not fast and (not told or apart >= LOOKS_APART):
            now, count = programs(), processor()
            if time.monotonic() - asked > 5:
                named, asked = jobs(), time.monotonic()
            told = {
                "busy": round(100 * (count[0] - load[0]) / max(1, count[1] - load[1])),
                "jobs": [
                    {
                        "what": one["what"],
                        "seconds": one.get("seconds"),
                        "lines": last_lines(one.get("log")),
                        "chat": one.get("chat"),
                    }
                    for one in named
                ],
                "programs": at_work(before, now, max(0.2, apart)),
                "ready": [name for name, port in ENTRY.get("answers", {}).items() if answers(port)],
                "reached": reached(now, asks.get("ais", [])),
            }
            before, at, load = now, time.monotonic(), count
        picture = b""
        if edge and MAC:
            screen = screen or Screen()
            picture = screen.look(edge)
        reply = {**told, "picture": len(picture)}
        if input_ok is not None:
            reply["input_ok"] = input_ok
        if input_error:
            reply["input_error"] = input_error
        sys.stdout.buffer.write(json.dumps(reply, ensure_ascii=False).encode() + b"\n" + picture)
        sys.stdout.buffer.flush()


main()
