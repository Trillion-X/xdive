# xdive-hands-screen

Sees, clicks and types on the owner's computer, as one `Hand` behind xDive's door. The hands themselves are Cua's `cua-driver-sdk` 0.85.1, unchanged, in this very process: no program of theirs, no socket, no cursor of its own.

**It has only run on Linux with X11, in a sealed container.** On a Mac it is built, and only the tests that touch no screen have run. For Windows only the types were checked.

## How it works

- **What it can do is what the driver says it can do.** A new action there shows up here by itself, with the driver's own words and schema. What is not offered, what asks the owner first, what a password box looks like: all rows in `read-data/screen.json`.
- **An ask is spelled the way it is offered.** Each value has to be of the type, and one of the choices, that its schema shows. The driver itself takes more spellings, and the rules would hear nothing of those. The names of keys are in `read-data/keys.json`, read out of the driver's source for each system. Any other name of more than one letter is refused.
- **The rules see names.** `touches` holds the app, the window and the thing's own name and kind, such as `{"does": "click", "app": "Mousepad", "window": "...", "thing": {"name": "Help", "kind": "menu"}}`. For a spot in a picture it is the smallest thing there now, whatever the guest's look left out, or null when nothing there has a name. A part of a button also comes with that button's name, in `in`. What works with the mouse also says what else one can press there, in `with`, because nobody can say here which of them is on top. A drag says where it lets go, in `to`.
- **What was looked at is what is pressed.** The window is read again for the rules, and once more right before it is done. If the thing, the window or its size is not the same, nothing happens. A button such as the "Delete" in a row goes by the name next to it, also when it is the only one. When none of the names next to it is there any more, it is refused. So a button right next to a number that counts has to be looked at again. A page is another one when its title changes, without the numbers in it. For what the owner is asked about, `window` is that title too, because a title that counts would end every yes. On a Mac the page's address says it.
- **What a guest asks to see never decides what is known.** Every look reads the whole window, and `query` and `max_elements` only cut down what they get of it.
- **One at a time.** `Screen::line` shows who has the hands and who waits. Next is whoever's last turn was longest ago. When a text takes longer than a minute and somebody else waits, it ends between two pieces and says how many letters are there. Looking waits for nobody, except for a picture where a password box is known: then nobody presses anything while it is taken.
- **Typing goes in pieces of at most 16 letters**, with a look at the stop before each. When a named field shows the first piece, the rest is set in one go, and `put_text_back` puts the old text back. It is refused when the field was changed since, and there is nothing to put back for a text of 4,096 letters or more, because the driver can't read that again. The answer says so. On web pages all of it goes in pieces, because a page may not notice text that was set. There a field is named again after every fourth piece: the driver goes through the whole page to find it, and that waits until the page has taken in what was sent. With a password box on the page it is named with every piece. A Tab, a new line and every other such key is a piece by itself, and then the field is named again. So nobody fills in a form with one text and Tabs.
- **A stop drops the call that is under way.** The driver then sends no more letters, and lets go of keys and buttons. `Hand::stop` itself only wakes threads.
- **The owner gets their window and their mouse back** after anything in front, also after a stop. When they went to another window in the meantime they get that one, and the mouse stays where they moved it. A menu that it opened stays, so that something in it can be pressed. It is closed, and both come back, after the next thing in front, when that guest is stopped or their yes ends, or 10 seconds after their last ask.
- **An app is opened only when `list_apps` shows it**, without files, pages or arguments. The driver would run any command it is given as a name.

## The caller's part

- **Some things make the door ask the owner first**, whatever their rules say: keys that lock, log out or delete for good, ending an app by force (the owner reads which), a spot in a window that can't be read whole or under something that lies over it (only a row of a menu is known there), and buttons, menu rows and apps whose names look like paying, logging out, turning off or deleting for good. A yes for "do anything" passes over it.
- **A yes is for that one thing.** The reason has its name in it, and `touches["done_before"]` counts what that friend, and those they brought, have done on the screen, and what anybody has done in that same app. So the yes is worth nothing once they do anything else than look, or somebody else does something there. What a page or an app changes by itself, such as a price, or what the owner changes, does not end it.
- **The words are rows, by language:** English, German, Spanish, Portuguese, French, Italian, Dutch, Polish, Russian, Ukrainian, Turkish, Chinese, Japanese, Korean, Arabic and Hindi. Each has words for paying, for logging out, locking and turning off, and for deleting for good. Arabic and Hindi have the fewest. No native speaker has read them. Words that stand on any switch, such as "Ausschalten", only count with "…" behind them or with "computer".
- **`touches["not_all_seen"]`** means that nobody can say whether a password box gets these keys, because the app doesn't tell what is in its window.
- **Typing into a terminal is running commands.** So is opening one. The rules see the app's name, not more.
- **Long answers and pictures come as `Out::Bytes`**, named `json` and `picture`.
- **Show the line** from `Screen::line`.

## What it can't do

- **Press in the background everywhere.** By name mostly works while the owner does something else. Real keys and spots need the window in front (`delivery_mode: "foreground"`), and typing there ends when another window takes the keyboard at any moment, also when the driver has brought the friend's window back since. The driver writes down every window that got the keyboard, and that is read before each piece. That is tested on X11. By the driver's source it holds on Windows and on a Mac too, and not under Wayland, where a switch that is undone at once goes unnoticed. The piece that is just being sent, at most 16 letters, can still land in the friend's window.
- **Know a password box in an app that tells nothing**, or one whose letters were shown before anybody looked. One that was seen hidden stays a password box on that page until its window is gone. It is known by what it sits in and which one it is there, then by its name, then by its place. When it can't be found and there is one more field than before, nobody gets a picture or reads a field there until a password box is hidden again or another page is there: one with another title and mostly other names, or with nothing of the old one. In every picture a box that is known is painted over, because a page can show the letters for a moment between two looks. While its letters are shown nobody gets a picture of that app or of the whole screen, and a guest only presses things in that window by their number: no spots, drags, keys or other mouse buttons. The box itself is never theirs to press. In a window with a password box, typing needs a named field.
- **Read every window whole.** After 15 seconds or 5,000 things it takes what it has. Then things are still pressed by name, and there are pictures, unless a known password box wasn't found again. But a spot asks the owner first.
- **Keep what the owner copied to themselves.** `clipboard_read` is off, but ctrl+v in any field and a look at it shows it.
- **See what another app lays over the window.** Menus, notes and dialogs of the same app are known, on Linux. A film of another app that always stays on top is not.
- **Keep a menu open on a Mac or on Windows, most likely.** Only the Linux driver tells of open menus. Elsewhere the owner's window comes back at once after a press in front, and that probably closes the menu of the right button. Nobody has tried it yet.
- **Leave the mouse alone.** What works on a spot in front moves it, for as long as it takes.
- **Know every sign-in box.** The driver refuses those it knows on Mac and Linux. GNOME's own box and those drawn over a Wayland screen are not seen. On Windows the names are rows of ours, and untested.
- **Know what a button leads to.** One that pays can be called anything, or be a picture without a name, or be pressed with Enter while it has the focus. Only names that say it ask first.
- **Raw keys and spots on GNOME and KDE under Wayland.** The driver's option for that brings in a file under the LGPL, so it is off. Pressing by name stays.
- **Be faster than the app.** Every press reads the window twice, and a picture where a password box is known reads it three times.

## Building

It needs Rust 1.95, the door itself needs less. On a Mac every program with this in it needs the linker line from `build.rs`, or it doesn't start. On Linux it links with libX11, libXi and libxkbcommon. `Cargo.lock` comes from the driver's own, so its parts are the ones its makers tested.

| | Licences next to MIT, Apache-2.0, BSD, ISC and MPL-2.0 |
|---|---|
| All systems | Unicode-3.0 (`icu_*` and their helpers, `unicode-ident`), Zlib (`foldhash`), MIT-0 (`borrow-or-share`), SIL OFL 1.1 (the Inter font inside `cursor-overlay`) |
| Windows | BSL-1.0 (`clipboard-win`, `error-code`, `windows-win`) |

The driver's `THIRD_PARTY_NOTICES.md` has to go out with every program that has this in it.

At its start it looks for the screen and the accessibility service, and reads `~/.cua-driver/config.json`. In the test it sent nothing. By its source it only ever connects to a browser on this same computer, through actions that are not offered here. On a Mac it keeps the display awake for ten minutes after a call, unless `CUA_DRIVER_KEEP_DISPLAY_AWAKE=0`.

It makes a Mac program 24 MB bigger (release, stripped).

## Tests

`cargo test --lib` touches no screen. `tests/desktop/run.sh` runs the rest on a desktop of its own, in a container without a network. `tests/driver.py` reads the driver's source, and fails when a new version brings an action, an argument or a name of a key for any system that nobody has looked at. With `write` it writes the names of the keys anew. `tests/desktop/build.sh` runs it. **Never run those on somebody's own screen.**

Measured on X11 in Debian, on December 24, 2026, on a Mac that had far more work than it could do at once (a load above 100). A stop in the middle of typing 24,000 letters, three times in each app:

| | Letters after the stop | `Door::stop` took | The owner's window was back after | Letters a second |
|---|---|---|---|---|
| Mousepad (GTK) | 0, 0, 10 | 0.2 to 1.2 ms | under 0.1 s | 42 to 50 |
| Our own small terminal | 0, 0, 0 | 0.6 to 0.8 ms | 0.1 s | 45 to 51 |
| Chromium, a named field | 0, 0, 0 | 0.3 to 1.7 ms | 1.1 to 2.5 s | 6 to 8 |

The letters a second count from the ask to the stop, so the looks at the window before the first letter are in them. With less other work on the same Mac it was 120 to 145 in Mousepad and 9 to 21 in Chromium. The most that can still appear after a stop is what the app was already sent: 16 letters, or 64 on a web page. The owner's window changed twice each time, there and back, and the mouse never moved. No key or button stayed down, also not after a stop in the middle of a drag. 24,000 letters into a named field of Mousepad took 0.5 to 2 seconds.

When the owner went to their own window in the middle of the typing, while a small film stayed on top of everything, it gave up 5 of 5 times without another letter. While one guest pressed the button that shows a password again and again, three looks at a time got 21 pictures, none of them with the letters, and 27 times none. On a page that shows its password by itself for 0.4 of every 1.7 seconds it was 32 pictures without the letters, and 19 times none. Before the boxes were painted over, 2 of 6 had them.
