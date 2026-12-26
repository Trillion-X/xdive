"""A terminal of our own, because the sealed image has none: a window with the class of xterm and a real pty behind it.
What reaches the program inside is counted there, with the time. terminal.py <log> [title]"""
import ctypes as c, os, pty, sys, threading, time, tty
from x import X, D, ROOT, atom
child, master = pty.fork()
if not child:
    tty.setraw(0); log = open(sys.argv[1], "w", buffering=1); total = 0
    log.write(f"{time.time()} 0\n")
    while got := os.read(0, 65536):
        total += len(got); log.write(f"{time.time()} {total}\n")
    sys.exit()
def drain():
    while True: os.read(master, 65536)
threading.Thread(target=drain, daemon=True).start()
w = X.XCreateSimpleWindow(D, ROOT, 700, 420, 500, 300, 1, 0, 0xFFFFFF)
X.XStoreName(D, w, (sys.argv[2:] or ["A terminal"])[0].encode())
hint = (c.c_char_p * 2)(b"xterm", b"XTerm"); X.XSetClassHint(D, w, hint)
pid = c.c_ulong(os.getpid()); X.XChangeProperty(D, w, atom("_NET_WM_PID"), 6, 32, 0, c.byref(pid), 1)
X.XSelectInput(D, w, 1); X.XMapWindow(D, w)
event, letters = c.create_string_buffer(192), c.create_string_buffer(32)
while True:
    X.XNextEvent(D, event)
    if c.cast(event, c.POINTER(c.c_int))[0] == 2:
        n = X.XLookupString(event, letters, 32, None, None)
        if n: os.write(master, letters.raw[:n])
