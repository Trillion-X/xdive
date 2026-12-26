"""A small window that always stays above the others, such as a film."""
import ctypes as c, os
from x import X, D, ROOT, atom
w = X.XCreateSimpleWindow(D, ROOT, 1000, 20, 200, 120, 1, 0, 0x00AA00)
X.XStoreName(D, w, b"A film"); hint = (c.c_char_p * 2)(b"film", b"Film"); X.XSetClassHint(D, w, hint)
pid = c.c_ulong(os.getpid()); X.XChangeProperty(D, w, atom("_NET_WM_PID"), 6, 32, 0, c.byref(pid), 1)
above = c.c_ulong(atom("_NET_WM_STATE_ABOVE")); X.XChangeProperty(D, w, atom("_NET_WM_STATE"), 4, 32, 0, c.byref(above), 1)
X.XMapWindow(D, w); X.XSync(D, 0); event = c.create_string_buffer(192)
while True: X.XNextEvent(D, event)
