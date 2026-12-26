"""Small GTK windows without bindings. gtk.py menu | dialog <log>"""
import ctypes as c, sys
G = c.CDLL("libgtk-3.so.0"); O = c.CDLL("libgobject-2.0.so.0")
P = c.c_void_p
def f(lib, name, gives, *takes):
    g = getattr(lib, name); g.restype, g.argtypes = gives, takes; return g
init = f(G, "gtk_init", None, P, P); new = f(G, "gtk_window_new", P, c.c_int); title = f(G, "gtk_window_set_title", None, P, c.c_char_p)
size = f(G, "gtk_window_set_default_size", None, P, c.c_int, c.c_int); add = f(G, "gtk_container_add", None, P, P); box = f(G, "gtk_box_new", P, c.c_int, c.c_int)
bar = f(G, "gtk_menu_bar_new", P); menu = f(G, "gtk_menu_new", P); item = f(G, "gtk_menu_item_new_with_label", P, c.c_char_p)
sub = f(G, "gtk_menu_item_set_submenu", None, P, P); put = f(G, "gtk_menu_shell_append", None, P, P); show = f(G, "gtk_widget_show_all", None, P)
entry = f(G, "gtk_entry_new", P); see = f(G, "gtk_entry_set_visibility", None, P, c.c_int); text = f(G, "gtk_entry_get_text", c.c_char_p, P)
trans = f(G, "gtk_window_set_transient_for", None, P, P); modal = f(G, "gtk_window_set_modal", None, P, c.c_int); loop = f(G, "gtk_main", None)
CB = c.CFUNCTYPE(None, P, P); on = f(O, "g_signal_connect_data", c.c_ulong, P, c.c_char_p, CB, P, P, c.c_int); keep = []
def when(w, what, do):
    cb = CB(lambda *_: do()); keep.append(cb); on(w, what, cb, None, None, 0)
init(None, None); w = new(0); size(w, 500, 300); b = box(1, 4); add(w, b)
if sys.argv[1] == "menu":
    title(w, b"Session app"); m = bar(); top = item(b"Session"); s = menu(); sub(top, s); put(m, top); add(b, m)
    for name in [b"Hello", b"Cancel", b"Log Out"]:
        i = item(name); put(s, i); when(i, b"activate", lambda name=name: title(w, b"Session app did " + name))
    add(b, entry())
    show(w)
else:
    title(w, b"Main window"); e = entry(); add(b, e); show(w)
    d = new(0); title(d, b"Unlock"); size(d, 260, 90); p = entry(); see(p, 0); add(d, p); trans(d, w); modal(d, 1); show(d)
    log = open(sys.argv[2], "w", buffering=1); log.write("start\n"); when(p, b"changed", lambda: log.write(f"password box now has {len(text(p))} letters\n")); when(e, b"changed", lambda: log.write(f"field now has {len(text(e))} letters\n"))
loop()
