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


def main():
    signal.alarm(NOBODY_ASKS)
    screen, told, named, asked = None, {}, [], -math.inf
    before, at, load = programs(), time.monotonic(), processor()
    time.sleep(0.5)
    for line in sys.stdin:
        signal.alarm(NOBODY_ASKS)
        asks = json.loads(line)
        edge = int(asks.get("edge", 0))
        apart = time.monotonic() - at
        if not told or apart >= LOOKS_APART:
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
        sys.stdout.buffer.write(
            json.dumps({**told, "picture": len(picture)}, ensure_ascii=False).encode() + b"\n" + picture
        )
        sys.stdout.buffer.flush()


main()
