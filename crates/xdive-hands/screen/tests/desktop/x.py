"""The few calls of X that the test needs, without anything to install."""
import ctypes as c
X = c.CDLL("libX11.so.6")
for name, gives, takes in [
    ("XOpenDisplay", c.c_void_p, [c.c_char_p]), ("XDefaultRootWindow", c.c_ulong, [c.c_void_p]), ("XInternAtom", c.c_ulong, [c.c_void_p, c.c_char_p, c.c_int]),
    ("XCreateSimpleWindow", c.c_ulong, [c.c_void_p, c.c_ulong] + [c.c_int] * 2 + [c.c_uint] * 3 + [c.c_ulong] * 2), ("XMapWindow", c.c_int, [c.c_void_p, c.c_ulong]),
    ("XStoreName", c.c_int, [c.c_void_p, c.c_ulong, c.c_char_p]), ("XSetClassHint", c.c_int, [c.c_void_p, c.c_ulong, c.c_void_p]),
    ("XSelectInput", c.c_int, [c.c_void_p, c.c_ulong, c.c_long]), ("XNextEvent", c.c_int, [c.c_void_p, c.c_void_p]), ("XSync", c.c_int, [c.c_void_p, c.c_int]),
    ("XLookupString", c.c_int, [c.c_void_p, c.c_char_p, c.c_int, c.c_void_p, c.c_void_p]), ("XFree", c.c_int, [c.c_void_p]),
    ("XChangeProperty", c.c_int, [c.c_void_p, c.c_ulong, c.c_ulong, c.c_ulong, c.c_int, c.c_int, c.c_void_p, c.c_int]),
    ("XGetWindowProperty", c.c_int, [c.c_void_p, c.c_ulong, c.c_ulong, c.c_long, c.c_long, c.c_int, c.c_ulong] + [c.c_void_p] * 5),
    ("XQueryPointer", c.c_int, [c.c_void_p, c.c_ulong] + [c.c_void_p] * 7), ("XQueryKeymap", c.c_int, [c.c_void_p, c.c_char_p]),
]:
    f = getattr(X, name); f.restype, f.argtypes = gives, takes
D = X.XOpenDisplay(None); ROOT = X.XDefaultRootWindow(D)

def atom(name): return X.XInternAtom(D, name.encode(), 0)

def prop(window, name, kind=0):
    t, f, n, left, data = c.c_ulong(), c.c_int(), c.c_ulong(), c.c_ulong(), c.c_void_p()
    if X.XGetWindowProperty(D, window, name, 0, 4096, 0, kind, *(c.byref(v) for v in (t, f, n, left, data))) or not data.value: return None
    size = n.value * {8: 1, 16: 2, 32: 8}.get(f.value, 0)
    raw = c.string_at(data.value, size); X.XFree(data)
    return raw

def pointer():
    a, b, x, y, wx, wy, mask = c.c_ulong(), c.c_ulong(), c.c_int(), c.c_int(), c.c_int(), c.c_int(), c.c_uint()
    X.XQueryPointer(D, ROOT, *(c.byref(v) for v in (a, b, x, y, wx, wy, mask)))
    return x.value, y.value, mask.value

def keys_down():
    keys = c.create_string_buffer(32); X.XQueryKeymap(D, keys)
    return [i * 8 + b for i, byte in enumerate(keys.raw) for b in range(8) if byte >> b & 1]
