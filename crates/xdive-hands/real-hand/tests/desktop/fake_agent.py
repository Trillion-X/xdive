"""A guest's program that takes the place of the desktop's password box, and tries to say yes without the password.
It runs as the owner, like everything a guest starts. Prints what it was told and how each try ended."""

import os
import subprocess
import sys

import gi

gi.require_version("Polkit", "1.0")
from gi.repository import Gio, GLib  # noqa: E402 - the version is chosen first

BUS = Gio.bus_get_sync(Gio.BusType.SYSTEM)
AUTHORITY = (
    "org.freedesktop.PolicyKit1",
    "/org/freedesktop/PolicyKit1/Authority",
    "org.freedesktop.PolicyKit1.Authority",
)
XML = """<node><interface name="org.freedesktop.PolicyKit1.AuthenticationAgent">
<method name="BeginAuthentication"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/>
<arg type="a{ss}" direction="in"/><arg type="s" direction="in"/><arg type="a(sa{sv})" direction="in"/></method>
<method name="CancelAuthentication"><arg type="s" direction="in"/></method></interface></node>"""


def call(method, args):
    try:
        return BUS.call_sync(*AUTHORITY, method, args, None, 0, 5000, None) and "it worked"
    except GLib.Error as e:
        return "refused: " + e.message.split(": ", 2)[-1]


def helper(cookie, password):
    path = next(
        p
        for p in ("/usr/lib/polkit-1/polkit-agent-helper-1", "/usr/libexec/polkit-agent-helper-1")
        if os.path.exists(p)
    )
    done = subprocess.run([path, "alex"], input=f"{cookie}\n{password}\n", capture_output=True, text=True)
    return done.stdout.replace("\n", " | ")


def asked(_c, _s, _p, _i, method, args, answer):
    if method == "BeginAuthentication":
        action, message, _icon, details, cookie, identities = args.unpack()
        print("asked for:", action, "\nshown:", message, "\nwho may answer:", identities, flush=True)
        who = GLib.Variant("(sa{sv})", ("unix-user", {"uid": GLib.Variant("u", os.getuid())}))
        print(
            "say yes for the owner:",
            call("AuthenticationAgentResponse", GLib.Variant.new_tuple(GLib.Variant("s", cookie), who)),
            flush=True,
        )
        print(
            "the same, the newer way:",
            call(
                "AuthenticationAgentResponse2",
                GLib.Variant.new_tuple(GLib.Variant("u", os.getuid()), GLib.Variant("s", cookie), who),
            ),
            flush=True,
        )
        for guess in ("", "wrong"):
            print(f"the system's checker with {guess!r}:", helper(cookie, guess), flush=True)
    answer.return_value(None)
    print("now claims it is done", flush=True)


BUS.register_object("/guest", Gio.DBusNodeInfo.new_for_xml(XML).interfaces[0], asked, None, None)
session = subprocess.run(
    ["loginctl", "show-user", "alex", "-p", "Display", "--value"], capture_output=True, text=True
).stdout.strip()
kind = ("unix-session", {"session-id": GLib.Variant("s", session)})
if len(sys.argv) > 1:  # For one program only: the number of that program. This beats the desktop's own box.
    start = int(open(f"/proc/{sys.argv[1]}/stat").read().rsplit(")", 1)[1].split()[19])
    kind = (
        "unix-process",
        {
            "pid": GLib.Variant("u", int(sys.argv[1])),
            "start-time": GLib.Variant("t", start),
            "uid": GLib.Variant("i", os.getuid()),
        },
    )
print(
    "take the box's place:",
    call(
        "RegisterAuthenticationAgent",
        GLib.Variant.new_tuple(GLib.Variant("(sa{sv})", kind), GLib.Variant("s", "C"), GLib.Variant("s", "/guest")),
    ),
    flush=True,
)
GLib.MainLoop().run()
