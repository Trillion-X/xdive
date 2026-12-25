# xdive-real-hand

Asks the owner for a yes in the system's own box, with our words in it. It answers `Approved`, `Refused(why)`, or `NoWay(why)`: this computer can't ask, so ask on the owner's phone. This is H12 for Windows and Linux. The Mac has `BiometricGate` in `app/.../Safety.swift`.

```rust
use xdive_real_hand::{ask, control, Answer, Ask};

// First show the same words in your own window, and wait for a press.
let words = control("Sam"); // "Sam and their AIs can do what you can do on this computer"
match ask(&Ask { words: &words, window, somebody_was_in: door_says_somebody_was_in }) {
    Answer::Approved => {}    // tell the door
    Answer::Refused(why) => {} // the owner said no, or nobody answered
    Answer::NoWay(why) => {}  // ask on their phone; `why` is for the owner
}
```

What the caller has to do:

- **Show the same words in its own window and wait for a press, before calling.** The computer's login settings decide what counts as the owner. A camera or a security key can say yes by itself, and GNOME then never opens its box at all.
- **Show the whole name there** when `control` had to cut it, or when somebody else's looks the same. The box says a name; the door gives the yes to a key.
- **Say that xDive is asking.** Any program can open a box of its own. Ours always says `/bin/true … as user <the owner>`, never "as the super user".
- **Never call it from the thread of its own window.** That window would stand still.

## What it can't do

A program that already ran as the owner before the first yes can be the box, show other words, and pass on the password. It can also change xDive itself. It already has what a friend would get, so no box stops it. `somebody_was_in` covers friends, not such a program.

## Linux

`pkexec --disable-internal-agent --user <the owner> /bin/true <our words>`. The desktop shows its own password box. `/bin/true`, as the owner, gives no program anything.

There is no box, and the answer is `NoWay`, when:

| When | Because |
|---|---|
| Somebody else ever had control | What they left can read the keys or change the desktop, which draws the box. That holds on Wayland too, and after a restart. |
| `pkexec` is older than 123 (Ubuntu 22.04, Debian 12) | It shows only the program's name. |
| The computer is in Georgian | polkit's Georgian text has a typing mistake where our words belong. |
| Anybody besides the owner is in `sudo`, `wheel` or `admin`, or the owner isn't | Any administrator's password counts, and one without a password counts for nothing typed. |
| The owner has no password, or the computer doesn't say | Anybody could press the button. |
| A rule says yes without a password | It's no question then. A rule that looks at who runs what is only seen afterwards, by a yes that came too fast. |
| A rule remembers a yes | polkit keeps it for xDive's process, so whatever xDive starts could run as root for five minutes. |

One question at a time. A second one is refused, because a second box right after the first looks like a wrong password.

**Tried by a script** on Ubuntu 24.04 (polkit 124) and 26.04 (polkit 127), with polkit's own text box: every row above except the old `pkexec`, plus a right and a wrong password and two friends at once.

**Tried by hand** on December 24, 2026, before those checks were added. `tests/desktop/` only starts the desktops. Three pictures are in `tests/desktop/proof/`.

| Desktop | What happened |
|---|---|
| GNOME 46, X11 | Our words in the box. The owner's password: `Approved`. Closed: `Refused`. |
| KDE, X11 | Our words in the box. The owner's password: `Approved`. |
| GNOME, Wayland | Our words in the box. Nobody typed the password there. |
| i3 on X11, sway on Wayland | `NoWay`: they have no box. |
| KDE on Wayland | Not tried. |

| What a program of the owner's account tried | What happened |
|---|---|
| Take the place of the desktop's box for the whole login | polkit refused: there is one already. |
| Tell polkit "yes" itself, both ways | polkit refused: only root may. |
| Give polkit words of its own | polkit refused: only root may. |
| Read the keys on X11 while the password is typed | It read the whole password. |
| The same on Wayland | It saw nothing. That's one program, not proof. |
| End the waiting `pkexec` | No yes. It can stop a question, not answer it. |

**Open, for C12:** in `gnome-x11-box.png` the made-up password stands in GNOME's search field, behind an empty box. So the keys don't always go to the box. Find out why.

`xdg-desktop-portal`'s Access question is no replacement. It asks for no password, and any program that can press can answer it.

## Windows

`UserConsentVerifier` for our window. **Types checked only; nobody has run it.** C13 has to find out, on a real Windows 11:

1. Our words show in Windows Hello's own box, in front.
2. Without Windows Hello, and over Remote Desktop: `NoWay`.
3. Can an ordinary program answer the box, by keys, by a click on OK, or through UI Automation? Try it with a face as well, since a face plus a pressed OK would be enough. Then the same from a program running as administrator.
4. What happens on a computer without the January 2026 update.

Microsoft's KB 5080542 (updates from January 13, 2026) says its authentication dialogs take keyboard input and filled-in passwords only from the real keyboard, from accessibility programs with UIAccess, and from programs running as administrator. It doesn't name Windows Hello, and says nothing about a click. Its text names CVE-2026-20824, while its links go to CVE-2026-20804, which is the one about Windows Hello. A public tool, `breeze-wh`, presses OK by itself.

Microsoft lists Windows 11 (build 22000) as the lowest for this call. There is no other way in the code for Windows 10, so there it's the phone.
