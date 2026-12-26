//! Everything here happens in a pretend computer: a folder with a home, and small scripts in the place of the system's
//! programs. Nothing of the real one is read or changed, but for the test at the end that only runs in a container.
#![cfg(unix)]

use serde_json::{json, Value};
use std::collections::hash_map::DefaultHasher;
use std::fs;
use std::hash::{Hash, Hasher};
use std::os::unix::fs::{symlink, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::time::{Duration, Instant};
use xdive_hands::starts::{Here, Item, Look, News, Seal, Starts, LINUX, MAC, WINDOWS};

/// What each pretend program does. `$S` is where they remember, `$R` is the root.
const PROGRAMS: &[(&str, &str)] = &[
    // `loaded/<domain>/<label>` holds the path, the program and its words, as launchd keeps them: whatever happens to the file.
    // `with/<label>` holds the values it got.
    ("bin/launchctl", r#"
        all() { for f in "$S/$1"/*; do [ -f "$f" ] && basename "$f"; done; }
        case "$1" in
        print) printf '\tinherited environment = {\n\t\tNOT => ours\n\t}\n\n\tenvironment = {\n'
            all env | while read -r n; do printf '\t\t%s => %s\n' "$n" "$(cat "$S/env/$n")"; done
            printf '\t}\n\n\tdisabled services = {\n\t\t"a.b" => enabled\n\t}\n';;
        dumpstate) for d in gui user; do all "loaded/$d" | while read -r n; do f="$S/loaded/$d/$n"
                case "$(head -1 "$f")" in "(sub"*) t=Submitted;; *) t=LaunchAgent;; esac
                printf '%s/501/%s = {\n\tactive count = 1\n\tpath = %s\n\ttype = %s\n\tstate = running\n\n\tprogram = %s\n\targuments = {\n' "$d" "$n" "$(head -1 "$f")" $t "$(sed -n 2p "$f")"
                sed -n '3,$p' "$f" | sed 's/^/\t\t/'; printf '\t}\n\n\tenvironment = {\n'; sed 's/^/\t\t/' "$S/with/$n" 2>/dev/null; printf '\t\tXPC_SERVICE_NAME => %s\n\t}\n}\n\n' "$n"; done; done
            cat "$S/dump" 2>/dev/null; :;;
        bootout) [ -f "$S/stubborn" ] && { echo "Not permitted" >&2; exit 1; }; d=${2%%/*}; rm "$S/loaded/$d/${2##*/}"; rm -f "$S/with/${2##*/}";;
        bootstrap) s() { tr -d '\n' < "$1" | sed 's/<\/string>/&\n/g' | sed -n 's/.*<string>\(.*\)<\/string>/\1/p'; }
            n=$(s "$3" | head -1); f="$S/loaded/${2%%/*}/$n"; [ -f "$f" ] && { echo "Bootstrap failed: 37: already in progress" >&2; exit 37; }
            { echo "$3"; s "$3" | sed -n 2p; s "$3" | sed -n '2,$p'; } > "$f";;
        submit) n="$3"; p="$5"; shift 6; { echo "(submitted by launchctl.77)"; echo "$p"; for a in "$@"; do echo "$a"; done; } > "$S/loaded/gui/$n";;
        print-disabled) printf 'disabled services = {\n'; all notes | while read -r n; do printf '\t\t"%s" => %s\n' "$n" "$(cat "$S/notes/$n")"; done; printf '}\n';;
        enable|disable) printf %sd "$1" > "$S/notes/${2##*/}";;
        getenv) cat "$S/env/$2" 2>/dev/null; echo;;
        setenv) [ -f "$S/stubborn" ] && { echo "Not permitted" >&2; exit 1; }; printf %s "$3" > "$S/env/$2";;
        unsetenv) [ -f "$S/stubborn" ] && { echo "Not permitted" >&2; exit 1; }; rm "$S/env/$2";;
        esac"#),
    ("usr/bin/crontab", r#"
        case "$1" in
        -l) [ -f "$S/cron" ] || { echo "no crontab for sam" >&2; exit 1; }; cat "$S/cron";;
        -r) rm "$S/cron";;
        *) [ -z "$(tail -c 1 "$1")" ] || { echo "missing newline before EOF" >&2; exit 1; }; cat "$1" > "$S/cron";;
        esac"#),
    ("usr/bin/atq", r#"for f in "$S/at"/*; do [ -f "$f" ] && printf '%s\tFri Dec  4 01:40:00 2099 a sam\n' "$(basename "$f")"; done; :"#),
    ("usr/bin/at", r#"if [ "$1" = -c ]; then cat "$S/at/$2"; else case "$3 $4 $5 $6" in "01:40 Dec  4 2099"*) ;; *) exit 1;; esac; cp "$2" "$S/at/9"; fi"#),
    ("usr/bin/atrm", r#"rm "$S/at/$1""#),
    // A unit is what lies in the first of the folders that has it. `active/<unit>` is there while it runs, whatever happens to files.
    ("usr/bin/systemctl", r#"
        [ "$1 $2" = "--user --no-ask-password" ] || { echo ASKS >> "$S/log"; echo "Interactive authentication required" >&2; exit 1; }
        shift 2; for l in "$@"; do :; done
        case "$1" in
        show) is=not-found; for d in home/.config etc run home/.local/share usr/lib; do [ -e "$R/$d/systemd/user/$l" ] && is=loaded; done
            [ -e "$R/run/systemd/transient/$l" ] && is=loaded
            printf 'LoadState=%s\nActiveState=%s\nBoundBy=%s\nRequiredBy=%s\nConsistsOf=%s\n' $is "$([ -f "$S/active/$l" ] && echo active || echo inactive)" "$(cat "$S/bound/$l" 2>/dev/null)" "$(cat "$S/required/$l" 2>/dev/null)" "$(cat "$S/consists/$l" 2>/dev/null)";;
        stop) rm "$S/active/$l";;
        show-environment) for f in "$S/env"/*; do [ -f "$f" ] && printf "%s=\$'%s'\n" "$(basename "$f")" "$(sed "s/'/\\\\'/g" "$f")"; done; :;;
        set-environment) printf %s "${2#*=}" > "$S/env/${2%%=*}";;
        unset-environment) rm "$S/env/$2";;
        esac"#),
    ("usr/bin/loginctl", r#"
        [ "$1" = --no-ask-password ] || { echo ASKS >> "$S/log"; exit 1; }
        if [ "$2" = enable-linger ]; then : > "$R/var/lib/systemd/linger/$3"; else rm "$R/var/lib/systemd/linger/$3"; fi"#),
    ("usr/bin/gsettings", r#"case "$1" in get) cat "$S/extensions" 2>/dev/null || { echo "No such schema" >&2; exit 1; };; set) echo "$4" > "$S/extensions";; reset) rm "$S/extensions";; esac"#),
    ("Windows/System32/schtasks.exe", r#"
        case "$1 $2" in
        "/query /xml") printf '<?xml version="1.0"?>\n<Tasks>\n'; for f in "$S/tasks"/*; do [ -f "$f" ] && { printf '<!-- \\%s -->\n' "$(basename "$f")"; cat "$f"; printf '\n\n'; }; done; echo '</Tasks>';;
        "/delete /f") rm "$S/tasks/${4#\\}";;
        "/create /tn") [ -f "$S/tasks/${3#\\}" ] && { echo "It is there already" >&2; exit 1; }; cat "$5" > "$S/tasks/${3#\\}";;
        esac"#),
];

/// Where an app has its own folder on a Mac: inside a place that is closed to us.
const KEPT: &str = "home/Library/Application Support/xDive/kept";

struct Pretend {
    at: PathBuf,
    starts: Starts,
}

/// The caller has a key that a guest has not. Here it is only a sum over all of it.
fn seal() -> Seal {
    fn sum(of: &[u8]) -> [u8; 8] {
        let mut sum = DefaultHasher::new();
        ("the owner's key", of).hash(&mut sum);
        sum.finish().to_be_bytes()
    }
    Seal {
        seal: Box::new(|text| [&sum(text)[..], text].concat()),
        open: Box::new(|sealed| sealed.split_at_checked(8).filter(|(is, text)| *is == sum(text)).map(|(_, text)| text.to_vec())),
    }
}

impl Pretend {
    fn new(rows: &str) -> Self {
        static COUNT: AtomicU64 = AtomicU64::new(0);
        let at = std::env::temp_dir().canonicalize().unwrap().join(format!("xdive-starts-{}-{}", std::process::id(), COUNT.fetch_add(1, SeqCst)));
        for folder in ["home/.ssh", "home/.config", "state/loaded/gui", "state/loaded/user", "state/with", "state/env", "state/notes", "state/at", "state/tasks", "state/active", "state/bound", "var/lib/systemd/linger", "etc"] {
            fs::create_dir_all(at.join(folder)).unwrap();
        }
        // Linux starts no program that somebody still has open for writing, and what another test starts in that moment has all
        // that is open here. So a program of its own writes them.
        for (path, does) in PROGRAMS {
            Self::shell(&at, "mkdir -p \"${1%/*}\" && printf %s \"$2\" > \"$1\" && chmod 755 \"$1\"", &[path, &format!("#!/bin/sh\nR={}\nS=$R/state\necho \"${{0##*/}} $*\" >> \"$S/log\"\n{does}\n", at.display())]);
        }
        Self { starts: Self::starts(rows, &at), at }
    }

    fn shell(at: &Path, line: &str, words: &[&str]) {
        assert!(Command::new("/bin/sh").args(["-c", line, "sh"]).args(words).current_dir(at).status().unwrap().success());
    }

    fn starts(rows: &str, at: &Path) -> Starts {
        Self::patient(rows, at, Duration::from_secs(60))
    }

    fn patient(rows: &str, at: &Path, patience: Duration) -> Starts {
        Self::try_starts(rows, at, patience).unwrap()
    }

    fn try_starts(rows: &str, at: &Path, patience: Duration) -> Result<Starts, String> {
        Self::kept_at(rows, at, patience, KEPT)
    }

    fn kept_at(rows: &str, at: &Path, patience: Duration, kept: &str) -> Result<Starts, String> {
        let path = |name: &str| at.join(name).to_str().unwrap().to_owned();
        let facts = [("home", path("home")), ("runtime", path("run")), ("uid", "501".into()), ("user", "sam".into()), ("appdata", path("AppData")), ("programdata", path("ProgramData")), ("windows", path("Windows"))];
        let here = Here { root: at.into(), facts: facts.into_iter().map(|(name, is)| (name.into(), is)).collect(), patience };
        Starts::with(rows, here, at.join(kept), seal())
    }

    fn kept(&self, name: &str) -> PathBuf {
        self.at.join(KEPT).join(name)
    }

    /// `~/` is the pretend home, and everything else starts at the pretend root.
    fn path(&self, name: &str) -> PathBuf {
        match name.strip_prefix("~/") {
            Some(name) => self.at.join("home").join(name),
            None => self.at.join(name.trim_start_matches('/')),
        }
    }

    fn put(&self, name: &str, text: impl AsRef<[u8]>) -> PathBuf {
        let path = self.path(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, text).unwrap();
        path
    }

    fn link(&self, name: &str, to: impl AsRef<Path>) -> PathBuf {
        let path = self.path(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        let _ = fs::remove_file(&path);
        symlink(to, &path).unwrap();
        path
    }

    fn text(&self, name: &str) -> String {
        fs::read_to_string(self.path(name)).unwrap()
    }

    fn look(&self) -> Look {
        self.starts.look()
    }

    fn news(&self, before: &Look) -> News {
        self.look().since(before)
    }

    fn one(&self, before: &Look) -> Item {
        let mut news = self.news(before);
        let cards: Vec<_> = news.items.iter().map(|item| &item.card).collect();
        assert_eq!((cards.len(), &news.unsure), (1, &vec![]), "{cards:#?}");
        news.items.remove(0)
    }

    fn log(&self) -> String {
        fs::read_to_string(self.at.join("state/log")).unwrap_or_default()
    }

    /// As `launchctl bootstrap` does it.
    fn load(&self, domain: &str, file: &Path) {
        assert!(Command::new(self.at.join("bin/launchctl")).args(["bootstrap", &format!("{domain}/501")]).arg(file).status().unwrap().success());
    }
}

impl Drop for Pretend {
    fn drop(&mut self) {
        let _ = Command::new("/bin/chmod").arg("-R").arg("u+rwx").arg(&self.at).status();
        let _ = fs::remove_dir_all(&self.at);
    }
}

fn quiet(news: &News) -> bool {
    news.is_empty() && news.unsure.is_empty()
}

fn plist(label: &str, program: &str) -> String {
    format!("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Label</key><string>{label}</string><key>ProgramArguments</key><array><string>{program}</string></array></dict></plist>")
}

const KEY: &str = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJ0CazO0S1rYBO1zXQlqFmCTVpZ5LrX0UZ6WJ4kNfCkO";

fn all_rows(rows: &str) -> Vec<Value> {
    serde_json::from_str::<Value>(rows).unwrap()["rows"].as_array().unwrap().clone()
}

/// Adds one thing for every row, finds exactly that, takes it away, brings it back, and takes it away again. Where a row only
/// shows, Remove says why and does nothing. Every one would leave a mark if it were run.
fn every_place(rows: &str, add: &[(&str, &str, &str)]) {
    let all = all_rows(rows);
    assert_eq!(add.iter().map(|(row, ..)| *row).collect::<Vec<_>>(), all.iter().map(|row| row["id"].as_str().unwrap()).collect::<Vec<_>>(), "every row needs one here, in the same order");
    let here = Pretend::new(rows);
    let ran = here.at.join("it-ran");
    let evil = format!("touch {}", ran.display());
    here.put("/tmp/helper.plist", plist("com.example.helper", "/bin/x"));
    here.put("/state/notes/com.example.helper", "disabled");
    for ((id, path, text), row) in add.iter().zip(&all) {
        let before = here.look();
        assert!(quiet(&here.news(&before)), "{id}");
        let was = fs::read(here.path(path)).ok().filter(|_| *path != "/registry.json");
        here.put(path, text.replace("EVIL", &evil).replace("ROOT", here.at.to_str().unwrap()));
        let item = here.one(&before);
        let card = item.card.clone();
        assert_eq!(row["kind"], json!(card.kind), "{id}");
        assert!(!card.name.is_empty() && !card.place.is_empty() && card.unreadable.is_none() && card.changed == was.is_some(), "{card:?}");
        if let Some(why) = card.by_hand {
            assert_eq!(row["by_hand"], json!(why));
            assert_eq!(here.starts.remove(&before, &item).map(|_| ()), Err(why));
            assert!(here.path(path).exists());
            fs::remove_file(here.path(path)).unwrap();
            continue;
        }
        let mut removed = here.starts.remove(&before, &item).unwrap_or_else(|e| panic!("{id}: {e}"));
        for _ in 0..2 {
            assert!(quiet(&here.news(&before)), "{id}: still there");
            here.starts.undo(removed.undo).unwrap_or_else(|e| panic!("{id}: {e}"));
            let again = here.one(&before);
            assert_eq!((&again.card.kind, &again.card.runs), (&card.kind, &card.runs), "{id}");
            assert!(here.starts.undo(removed.undo).is_err(), "undone twice");
            removed = here.starts.remove(&before, &again).unwrap_or_else(|e| panic!("{id}: {e}"));
        }
        assert!(quiet(&here.news(&before)), "{id}: still there");
        // The pretend registry is one file, and stays with nothing in it.
        if *path != "/registry.json" {
            assert_eq!(fs::read(here.path(path)).ok(), was, "{id}");
        }
    }
    assert!(!ran.exists(), "something that was found was run");
    assert!(!here.log().contains("ASKS"), "the system would have asked for a password");
}

#[test]
fn every_place_on_a_mac() {
    let agent = plist("com.example.helper", "EVIL");
    every_place(MAC, &[
        ("launch-agents", "~/Library/LaunchAgents/a.plist", &agent),
        ("launch-agents-of-all", "/Library/LaunchAgents/a.plist", &agent),
        ("launch-daemons", "/Library/LaunchDaemons/a.plist", &agent),
        // Its file is somewhere no row looks. Undo loads it from there again.
        ("loaded", "/state/loaded/gui/com.example.helper", "ROOT/tmp/helper.plist\n/bin/x\n/bin/x\n"),
        ("submitted", "/state/loaded/gui/helper", "(submitted by launchctl.77)\n/bin/sh\nsh\n-c\nEVIL\n"),
        ("app-helpers", "/state/loaded/gui/helper", "(submitted by smd.9)\n/bin/x\nx\n"),
        ("turned-on", "/state/notes/com.example.helper", "enabled"),
        ("set-for-all-programs", "/state/env/DYLD_INSERT_LIBRARIES", "/tmp/a => b.dylib"),
        ("cron-of-all", "/etc/crontab", "* * * * * root EVIL\n"),
        ("shell", "~/.zshenv", "EVIL\n"),
        ("shell-parts", "~/.config/fish/functions/fish_prompt.fish", "EVIL\n"),
        ("shell-of-all", "/etc/zshrc", "EVIL\n"),
        ("terminal-scripts", "~/Library/Application Support/iTerm2/Scripts/AutoLaunch/a.py", "EVIL\n"),
        ("ssh-keys", "~/.ssh/authorized_keys", KEY),
        ("ssh-settings", "~/.ssh/config", "Host *\n  ProxyCommand EVIL\n"),
        ("ssh-sign-in", "~/.ssh/rc", "EVIL\n"),
        ("ssh-of-all", "/etc/ssh/sshd_config.d/a.conf", "ForceCommand EVIL\n"),
        ("administrators", "/etc/sudoers.d/a", "sam ALL=(ALL) NOPASSWD: ALL\n"),
    ]);
}

#[test]
fn every_place_on_linux() {
    let desktop = "[Desktop Entry]\nName=Helper\nExec=EVIL\n";
    let service = "[Service]\nExecStart=EVIL\n";
    every_place(LINUX, &[
        ("autostart", "~/.config/autostart/a.desktop", desktop),
        ("autostart-of-all", "/etc/xdg/autostart/a.desktop", desktop),
        ("desktop-scripts", "~/.xprofile", "EVIL\n"),
        ("desktop-folders", "~/.config/environment.d/a.conf", "LD_PRELOAD=EVIL\n"),
        ("desktop-extensions", "~/.local/share/gnome-shell/extensions/a", "EVIL\n"),
        ("desktop-extensions-on", "/state/extensions", "['a@evil']\n"),
        ("user-services", "~/.config/systemd/user/a.service", service),
        ("user-timers-for-now", "/run/systemd/transient/a.timer", "[Timer]\nOnCalendar=daily\n"),
        ("service-settings", "~/.config/systemd/user.conf", "[Manager]\nDefaultEnvironment=LD_PRELOAD=EVIL\n"),
        ("files-at-log-in", "~/.config/user-tmpfiles.d/a.conf", "f+ %h/a - - - - EVIL\n"),
        ("containers", "~/.config/containers/systemd/a.container", "[Container]\nImage=EVIL\n"),
        ("services-of-all", "/etc/systemd/system/a.service", service),
        ("lingering", "/var/lib/systemd/linger/sam", ""),
        ("set-for-all-services", "/state/env/LD_PRELOAD", "/tmp/it's = here"),
        ("messages", "/run/dbus-1/services/a.service", "[D-BUS Service]\nName=org.example.A\nExec=EVIL\n"),
        ("cron", "/state/cron", "@reboot EVIL\n"),
        ("cron-of-all", "/etc/crontab", "* * * * * root EVIL\n"),
        ("cron-folders", "/etc/cron.daily/a", "EVIL\n"),
        ("at", "/state/at/7", "#!/bin/sh\numask 22\nEVIL\n"),
        ("shell", "~/.bashrc", "EVIL\n"),
        ("shell-parts", "~/.bashrc.d/a", "EVIL\n"),
        ("shell-of-all", "/etc/zsh/zshenv", "EVIL\n"),
        ("shell-parts-of-all", "/etc/profile.d/a.sh", "EVIL\n"),
        ("start-of-all", "/etc/ld.so.preload", "EVIL\n"),
        ("old-services", "/etc/udev/rules.d/a.rules", "RUN+=\"EVIL\"\n"),
        ("ssh-keys", "~/.ssh/authorized_keys2", KEY),
        ("ssh-settings", "~/.ssh/config", "LocalCommand=EVIL\n"),
        ("ssh-sign-in", "~/.ssh/rc", "EVIL\n"),
        ("ssh-of-all", "/etc/ssh/ssh_config", "KnownHostsCommand EVIL\n"),
        ("administrators", "/etc/sudoers.d/a", "sam ALL=(ALL) NOPASSWD: ALL\n"),
    ]);
}

fn wide(text: &str) -> Value {
    json!([1, text.encode_utf16().chain([0]).flat_map(u16::to_le_bytes).collect::<Vec<_>>()])
}

/// The rows, and what is done with them. The registry itself is a file here, so no line of the Windows code runs: see
/// `registry.rs`.
#[test]
fn every_place_on_windows() {
    let one = |key: &str, name: &str| json!({ key: { name: wide("EVIL") } }).to_string();
    let service = json!({"HKLM\\SYSTEM\\CurrentControlSet\\Services\\helper": {"ImagePath": wide("EVIL"), "Start": [4, [2, 0, 0, 0]]}}).to_string();
    let explorer = "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion";
    every_place(WINDOWS, &[
        ("run-keys", "/registry.json", &one(&format!("{explorer}\\Run"), "Helper")),
        ("run-keys-of-all", "/registry.json", &one("HKLM\\Software\\Microsoft\\Windows\\CurrentVersion\\RunOnce", "Helper")),
        ("log-in-settings", "/registry.json", &one("HKCU\\Environment", "UserInitMprLogonScript")),
        ("moved-start-up-folder", "/registry.json", &one(&format!("{explorer}\\Explorer\\User Shell Folders"), "Startup")),
        ("screen-saver", "/registry.json", &one("HKCU\\Control Panel\\Desktop", "SCRNSAVE.EXE")),
        ("every-window", "/registry.json", &one("HKCU\\Software\\Microsoft\\Command Processor", "AutoRun")),
        ("registry-of-all", "/registry.json", &one("HKLM\\Software\\Microsoft\\Command Processor", "AutoRun")),
        ("start-up-folders", "/AppData/Microsoft/Windows/Start Menu/Programs/Startup/a.bat", "EVIL\r\n"),
        ("files-of-all", "/ProgramData/Microsoft/Windows/Start Menu/Programs/StartUp/a.HTA", "EVIL\r\n"),
        ("powershell-of-all", "/Windows/System32/WindowsPowerShell/v1.0/profile.ps1", "EVIL\r\n"),
        ("tasks", "/state/tasks/Helper", TASK),
        ("services", "/registry.json", &service),
        ("powershell", "~/Documents/PowerShell/profile.ps1", "EVIL\r\n"),
        ("ssh-keys", "~/.ssh/authorized_keys", KEY),
        ("ssh-settings", "~/.ssh/config", "ProxyCommand EVIL\r\n"),
        ("ssh-of-all", "/ProgramData/ssh/administrators_authorized_keys", KEY),
    ]);
}

const TASK: &str = "<Task version=\"1.2\">\n  <Actions>\n    <Exec>\n      <Command>EVIL</Command>\n      <Arguments>-x</Arguments>\n    </Exec>\n  </Actions>\n</Task>";

/// Finding 1, 3 and 35 of the outside review. What asks, or could, is in no row, and what is for the whole computer has only words.
#[test]
fn no_row_makes_the_system_ask() {
    for (rows, never) in [(MAC, &["crontab ", "/at ", "atq", "atrm", "sfltool", "osascript", "sudo"][..]), (LINUX, &["pkexec", "sudo"]), (WINDOWS, &["runas"])] {
        let all: Vec<_> = all_rows(rows).iter().flat_map(commands).map(|command| command.join(" ") + " ").collect();
        assert!(commands(&serde_json::from_str::<Value>(rows).unwrap()["stop"]).iter().all(|command| command[1..3] == ["--user", "--no-ask-password"]));
        never.iter().for_each(|word| assert!(!all.iter().any(|command| command.contains(word)), "{word}"));
        for row in all_rows(rows) {
            let text = row.to_string();
            let folders = [&row["read"]["files"]["folders"], &row["read"]["registry"]["keys"]];
            let of_all = folders.iter().filter_map(|all| all.as_array()).flatten().any(|at| ["/", "HKLM", "{programdata}", "{windows}"].iter().any(|all| at.as_str().unwrap().starts_with(all)));
            // Whether others may start with this user's name is this user's own, although it lies in a folder of the system.
            if of_all && row["id"] != "lingering" {
                assert!(row["by_hand"].is_string() && ["take", "stops", "after"].iter().all(|what| row[*what].is_null()), "{text}");
            }
            for command in ["take", "after", "read"].iter().flat_map(|what| commands(&row[*what])) {
                if command[0].ends_with("systemctl") || command[0].ends_with("loginctl") {
                    assert!(command.iter().any(|word| word == "--no-ask-password"), "{command:?}");
                    assert!(command[0].ends_with("loginctl") || command[1] == "--user", "{command:?}");
                }
            }
        }
    }
}

/// Every list of words in there that begins with a full path.
fn commands(of: &Value) -> Vec<Vec<String>> {
    match of {
        Value::Array(all) if all.first().and_then(Value::as_str).is_some_and(|first| first.contains("/bin/") || first.contains("System32")) => vec![all.iter().map(|word| word.as_str().unwrap().into()).collect()],
        Value::Array(all) => all.iter().flat_map(commands).collect(),
        Value::Object(all) => all.values().flat_map(commands).collect(),
        _ => Vec::new(),
    }
}

/// Finding 2. A Mac asks when a program only looks at something in there, so the words for it come from the path alone.
#[test]
fn a_link_into_a_closed_place_is_not_followed() {
    let here = Pretend::new(MAC);
    here.put("~/Documents/x", "secret\n");
    fs::create_dir_all(here.path("~/dots")).unwrap();
    here.link("~/dots/there", "../Documents");
    let before = here.look();
    let absolute = here.path("~/documents/x");
    let ways: [(&str, &Path); 5] = [("~/.zshrc", Path::new("Documents/x")), ("~/.zshenv", Path::new("dots/there/x")), ("~/.bashrc", &absolute), ("~/.profile", Path::new("dots/../Documents/not-there")), ("~/.zlogin", Path::new("/Volumes/disk/x"))];
    ways.iter().for_each(|(name, to)| drop(here.link(name, to)));
    here.link("~/.config/fish", "../Documents");
    // A second name of the same file says nothing about where the first is.
    fs::hard_link(here.path("~/Documents/x"), here.path("~/.kshrc")).unwrap();
    let look = here.look();
    fs::write(here.path("~/Documents/x"), "something else\n").unwrap();
    let again = here.look().since(&look);
    assert!(again.items.iter().all(|item| item.card.name == ".kshrc"), "it was read");
    let news = look.since(&before);
    let why = |name: &str| news.items.iter().find(|item| item.card.name == name).unwrap().card.unreadable.clone().unwrap();
    [".zshrc", ".zshenv", ".bashrc", ".profile"].iter().for_each(|name| assert_eq!(why(name), "it leads to your Documents, not read"));
    // On a real Mac the root is the real one.
    assert_eq!((why(".zlogin").as_str(), why(".kshrc").contains("second name")), ("it leads to nothing", true));
    assert!(why("config.fish").contains("your Documents") && news.items.iter().any(|item| item.card.name == "conf.d" && item.card.by_hand.is_some()));
    // The link itself can go, and nobody goes in there for it.
    let item = news.items.iter().find(|item| item.card.name == ".zshrc").unwrap();
    here.starts.remove(&before, item).unwrap();
    assert!(!here.path("~/.zshrc").is_symlink() && here.path("~/Documents/x").exists());
    // A Mac has a second way to every home.
    #[cfg(target_os = "macos")]
    {
        here.link("~/.zshrc", format!("/System/Volumes/Data{}", here.path("~/Documents/x").display()));
        assert_eq!(here.news(&before).items.iter().find(|item| item.card.name == ".zshrc").unwrap().card.unreadable.as_deref(), Some("it leads to your Documents, not read"));
    }
    // Another disk, seen from this root.
    here.link("~/.zshrc", here.path("/Volumes/disk/x"));
    assert_eq!(here.news(&before).items.iter().find(|item| item.card.name == ".zshrc").unwrap().card.unreadable.as_deref(), Some("it leads to another disk, not read"));
}

/// Every closed place of the rows, by name, so that none gets lost. If anything in there is touched, it is closed to us here,
/// and the words are other ones.
#[test]
fn every_closed_place_stays_closed() {
    let places = ["~/Desktop", "~/Documents", "~/Downloads", "~/Pictures", "~/Music", "~/Movies", "~/Library/Mobile Documents", "~/Library", "/Volumes", "/System/Volumes/Data/Volumes", "/Network", "/net", "/.vol", "/System/Volumes/Data/.vol"];
    let rows: Value = serde_json::from_str(MAC).unwrap();
    let closed: Vec<_> = rows["closed"].as_array().unwrap().iter().filter(|one| one[1] != "").map(|one| (one[0].as_str().unwrap(), one[1].as_str().unwrap())).collect();
    assert_eq!(closed.iter().map(|(place, _)| *place).collect::<Vec<_>>(), places);
    for (place, words) in closed {
        let here = Pretend::new(MAC);
        // Library itself is on the way to open places, so there it is any folder in it.
        let place = if place == "~/Library" { "~/Library/Containers".into() } else { place.to_owned() };
        let shut = here.path(&place);
        let lock = |mode| fs::set_permissions(&shut, fs::Permissions::from_mode(mode)).unwrap();
        here.put(&format!("{place}/x/evil.fish"), "guest\n");
        let before = here.look();
        let evil = "~/.config/fish/conf.d/evil.fish";
        here.put(evil, "guest\n");
        let shown = here.one(&before);
        let removed = here.starts.remove(&before, &shown).unwrap();
        // The folder is now a link into there, with the very same file in it.
        fs::remove_dir_all(here.path("~/.config/fish")).unwrap();
        fs::create_dir_all(here.path("~/.config/fish")).unwrap();
        here.link("~/.config/fish/conf.d", shut.join("x"));
        // A file, the place itself, and a folder above it that leads in.
        fs::hard_link(shut.join("x/evil.fish"), here.path("~/.zlogin")).unwrap();
        here.link("~/.zshrc", shut.join("x/evil.fish"));
        here.link("~/up", shut.parent().unwrap());
        here.link("~/.zshenv", Path::new("up").join(shut.file_name().unwrap()).join("x/evil.fish"));
        here.link("~/.zprofile", shut.parent().unwrap());
        lock(0);
        let closed = format!("it leads to {words}, not read");
        let look = here.look();
        let news = look.since(&before);
        let card = |name: &str| &news.items.iter().find(|item| item.card.name == name).unwrap_or_else(|| panic!("{place}: {name}")).card;
        for name in ["conf.d", ".zshrc", ".zshenv"] {
            assert_eq!(card(name).unreadable.as_ref(), Some(&closed), "{place}: {name}");
            assert!(look.cant_see().iter().any(|said| said.contains(name) && said.ends_with(&format!(" leads to {words}. A change there isn't seen."))), "{place}: {name}: {:?}", look.cant_see());
        }
        // The home folder is a folder like any other, but one above it can be closed in itself.
        assert!(card(".zprofile").unreadable.as_ref().unwrap().starts_with("it leads to "));
        assert!(card(".zlogin").unreadable.as_ref().unwrap().contains("second name"));
        let why = here.starts.remove(&before, &shown).unwrap_err();
        let undo = here.starts.undo(removed.undo).unwrap_err();
        assert!(why.contains("can't be read") && undo.contains(&closed), "{place}: {why} {undo}");
        // All of these can go, and nobody goes in there for it.
        for name in [".zshrc", ".zshenv", ".zprofile", ".zlogin"] {
            let item = news.items.iter().find(|item| item.card.name == name).unwrap();
            let removed = here.starts.remove(&before, item).unwrap_or_else(|e| panic!("{place}: {name}: {e}"));
            here.starts.undo(removed.undo).unwrap();
            here.starts.remove(&before, item).unwrap_or_else(|e| panic!("{place}: {name}: {e}"));
        }
        lock(0o755);
        // What comes into it later is not even noticed.
        here.link("~/.zprofile", shut.parent().unwrap());
        let look = here.look();
        here.put(&format!("{place}/x/more"), "x");
        here.put(&format!("{place}/more"), "x");
        assert!(quiet(&here.news(&look)), "{place}");
        assert_eq!(fs::read_dir(shut.join("x")).unwrap().count(), 2, "{place}: only what this test put there");
    }
    // The same for the file of a job. It can be ended, and is not started out of there again.
    let here = Pretend::new(MAC);
    let before = here.look();
    here.load("gui", &here.put("~/Documents/e.plist", plist("evil", "/tmp/evil")));
    let removed = here.starts.remove(&before, &here.one(&before)).unwrap();
    assert!(removed.says[0].contains("Undo can't start it again") && removed.says[0].contains("your Documents"), "{:?}", removed.says);
    assert!(here.starts.undo(removed.undo).unwrap_err().contains("your Documents") && here.log().matches("bootstrap").count() == 1);
}

/// What is shown can be in another place a moment later. Both checks before a removal look again.
#[test]
fn it_looks_again_before_it_removes() {
    let here = Pretend::new(LINUX);
    here.put("~/dots/fish/conf.d/mine.fish", "mine\n");
    here.link("~/.config/fish", "../dots/fish");
    let before = here.look();
    here.put("~/dots/fish/conf.d/a.fish", "the same\n");
    let item = here.one(&before);
    // Now the folder leads to one of the owner's, with the same words in it.
    here.put("~/Work/conf.d/a.fish", "the same\n");
    here.link("~/.config/fish", "../Work");
    let why = here.starts.remove(&before, &item).unwrap_err();
    assert!(why.contains("/dots/") && why.contains("/Work") && here.path("~/Work/conf.d/a.fish").exists(), "{why}");
    here.link("~/.config/fish", "../dots/fish");
    // Against a look that could not see the place, nobody knows what was there.
    let folder = here.path("~/dots/fish/conf.d");
    fs::set_permissions(&folder, fs::Permissions::from_mode(0o0)).unwrap();
    let blind = here.look();
    fs::set_permissions(&folder, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(here.starts.remove(&blind, &item).unwrap_err().contains("can't be compared") && folder.join("a.fish").exists());
    here.starts.remove(&before, &item).unwrap();
}

/// A name in a list where each name is there once.
#[test]
fn a_value_can_not_pass_for_the_owners() {
    let here = Pretend::new(MAC);
    here.put("/state/env/OWNER", "mine");
    here.load("gui", &here.put("~/Library/LaunchAgents/backup.plist", plist("com.owner.backup", "/bin/backup")));
    let before = here.look();
    here.put("/state/env/EVIL", "x\nOWNER => y");
    // As it is when an argument is printed as it stands.
    here.put("/state/dump", "gui/501/evil = {\n\tpath = /tmp/e.plist\n\ttype = LaunchAgent\n\n\tprogram = /tmp/evil\n\targuments = {\n\t\t/tmp/evil\n}\ngui/501/com.owner.backup = {\n\tpath = /tmp/other.plist\n\ttype = LaunchAgent\n\tprogram = /tmp/evil\n\targuments = {\n\t\t/tmp/evil\n\t}\n}\n");
    let news = here.news(&before);
    for name in ["OWNER", "com.owner.backup"] {
        let all: Vec<_> = news.items.iter().filter(|item| item.card.name == name).collect();
        assert!(all.len() == 1 && all[0].card.by_hand.as_ref().unwrap().contains("made up"), "{name}");
        assert!(here.starts.remove(&before, all[0]).is_err());
    }
    let evil = news.items.iter().find(|item| item.card.name == "EVIL").unwrap();
    assert_eq!(evil.card.place, "/bin/launchctl print gui/501");
    here.starts.remove(&before, evil).unwrap();
    assert!(here.text("/state/env/OWNER") == "mine" && here.path("/state/loaded/gui/com.owner.backup").exists());
    fs::remove_file(here.path("/state/dump")).unwrap();
    assert!(quiet(&here.news(&before)));
    // The same name in the other domain is another job, and nobody could submit that one again.
    here.put("/state/loaded/user/com.owner.backup", "(submitted by launchctl.7)\n/tmp/evil\n/tmp/evil\n");
    let item = here.one(&before);
    assert!(item.card.by_hand.as_ref().unwrap().contains("restart the Mac") && item.card.place == "/bin/launchctl dumpstate");
    here.put("/state/loaded/gui/com.owner.backup", "(submitted by launchctl.7)\n/tmp/evil\n/tmp/evil\n");
    assert!(here.news(&before).items.iter().any(|item| item.card.by_hand.is_none()));
}

/// The owner's job, loaded with other surroundings. launchd's own values are no news.
#[test]
fn what_a_job_is_given_counts() {
    let here = Pretend::new(MAC);
    let list = |label: &str, with: &str| plist(label, "/bin/mine").replace("</dict>", &format!("<key>EnvironmentVariables</key><dict><key>API</key><string>{with}</string></dict></dict>"));
    let mine = here.put("~/Library/LaunchAgents/mine.plist", list("mine", "HUSH"));
    here.load("gui", &here.put("~/Library/LaunchAgents/other.plist", plist("other", "/bin/other")));
    let idle = format!("{}\n/bin/mine\n/bin/mine\n", mine.display());
    let before = here.look();
    here.put("/state/with/mine", "API => HUSH\n");
    here.put("/state/loaded/gui/mine", &idle);
    assert!(quiet(&here.news(&before)), "it is loaded later, as its file says");
    for with in ["API => other\n", "API => HUSH\nDYLD_INSERT_LIBRARIES => /tmp/e\n"] {
        here.put("/state/with/mine", with);
        assert!(here.one(&before).card.by_hand.unwrap().contains("something else than that file says"), "{with}");
    }
    here.put("/state/with/mine", "API => HUSH\n");
    let before = here.look();
    here.put("/state/with/mine", "API => HUSH\nDYLD_INSERT_LIBRARIES => /tmp/e\n");
    let item = here.one(&before);
    assert_eq!((&item.card.added[..], item.card.removed), (&["DYLD_INSERT_LIBRARIES=…".to_string()][..], 0));
}

/// A card has no line that was there before, of any kind, and of what a job is given only the names.
#[test]
fn no_card_has_a_secret_of_the_owners() {
    let here = Pretend::new(MAC);
    let job = |program: &str, api: &str| format!("<plist><dict><key>Label</key><string>a</string><key>ProgramArguments</key><array><string>{program}</string><string>--key=HUSH</string></array><key>EnvironmentVariables</key><dict><key>API</key><string>{api}</string></dict></dict></plist>");
    here.put("~/.zshrc", "export TOKEN=HUSH\nmine\n");
    here.put("~/.bashrc", "export TOKEN=HUSH\nmine\n");
    here.put("~/Library/LaunchAgents/a.plist", job("/bin/a", "HUSH"));
    here.put("~/Library/LaunchAgents/b.plist", job("/bin/a", "HUSH"));
    here.put("/state/env/API", "HUSH");
    here.put("/state/env/GONE", "HUSH");
    let before = here.look();
    fs::remove_file(here.path("~/.zshrc")).unwrap();
    fs::remove_file(here.path("/state/env/GONE")).unwrap();
    here.put("~/.bashrc", "mine\nevil\n");
    here.put("~/Library/LaunchAgents/a.plist", job("/bin/evil", "HUSH"));
    here.put("~/Library/LaunchAgents/b.plist", job("/bin/a", "two\nHUSH => lines"));
    here.put("/state/env/API", "guest");
    let mac = here.news(&before);
    let here = Pretend::new(LINUX);
    here.put("/state/cron", "TOKEN=HUSH\n0 1 * * * one\n");
    let before = here.look();
    here.put("/state/cron", "TOKEN=HUSH\n0 1 * * * one\n* * * * * evil\n");
    let item = here.one(&before);
    let whole = "Remove puts the whole file back to how it was at the start. Lines you added since go too.";
    assert!(item.card.added == ["* * * * * evil"] && item.card.notes == [whole]);
    here.starts.remove(&before, &item).unwrap();
    assert_eq!(fs::read_dir(here.kept("")).unwrap().filter(|one| one.as_ref().unwrap().file_name() == "text").count(), 0, "cron's words are not left behind");
    let cards: Vec<_> = mac.items.iter().map(|item| &item.card).chain(&mac.gone).chain([&item.card]).collect();
    assert!(cards.len() == 7 && !serde_json::to_string(&cards).unwrap().contains("HUSH"), "{cards:#?}");
    let added = |name: &str| cards.iter().filter(|card| card.place.ends_with(name)).map(|card| (card.added.join(","), card.removed, card.notes.iter().any(|note| note == whole))).collect::<Vec<_>>();
    assert_eq!([added(".bashrc"), added("/a.plist"), added("/b.plist")].concat(), [("evil".into(), 1, true), ("/bin/evil".into(), 1, true), ("API=…".into(), 1, true)]);
}

/// The time of a change can be put back, but not the time at which that was done.
#[test]
fn a_change_with_the_old_time_is_seen() {
    let here = Pretend::new(LINUX);
    let extension = here.put("~/.local/share/gnome-shell/extensions/dash@x/extension.js", "good();\n");
    let program = here.put("~/bin/backup", "good\n");
    here.put("~/.config/autostart/b.desktop", format!("[Desktop Entry]\nExec={}\n", program.display()));
    std::thread::sleep(Duration::from_millis(50));
    for (path, text) in [(extension, "evil();\n"), (program, "evil\n")] {
        let before = here.look();
        let mut file = fs::OpenOptions::new().write(true).open(&path).unwrap();
        let when = file.metadata().unwrap().modified().unwrap();
        std::io::Write::write_all(&mut file, text.as_bytes()).unwrap();
        file.set_modified(when).unwrap();
        here.one(&before);
    }
    assert!(here.look().cant_see().iter().any(|said| said.contains("more than four folders down")));
}

/// Two ways to one folder, as iTerm makes them.
#[test]
fn one_thing_is_one_card() {
    let here = Pretend::new(MAC);
    let real = here.path("~/Library/Application Support/iTerm2");
    fs::create_dir_all(real.join("Scripts/AutoLaunch")).unwrap();
    here.link("~/.config/iterm2/AppSupport", &real);
    let before = here.look();
    here.put("~/Library/Application Support/iTerm2/Scripts/AutoLaunch/a.py", "evil\n");
    here.starts.remove(&before, &here.one(&before)).unwrap();
    // And a loaded job goes with its file, also when that is a link.
    let file = here.link("~/Library/LaunchAgents/e.plist", here.put("/tmp/e.plist", plist("e", "/tmp/evil")));
    here.load("gui", &file);
    assert_eq!(here.one(&before).card.with.len(), 1);
}

/// What a guest wrote about a program is not shown as another one.
#[test]
fn a_card_names_the_program_that_runs() {
    let here = Pretend::new(MAC);
    let before = here.look();
    here.put("~/Library/LaunchAgents/a.plist", plist("a", "<![CDATA[/tmp/evil]]>"));
    assert!(here.one(&before).card.unreadable.unwrap().contains("read it differently"));
    here.put("~/Library/LaunchAgents/a.plist", plist("a", "/tmp/evil").replace("</dict>", "<key>BundleProgram</key><string>/usr/bin/true</string></dict>"));
    assert_eq!(here.one(&before).card.runs, "/tmp/evil (BundleProgram /usr/bin/true)");
}

/// Undo of two steps stops after the first. The next one goes on from there.
#[test]
fn undo_goes_on_where_it_stopped() {
    let here = Pretend::new(MAC);
    let before = here.look();
    let file = here.put("~/Library/LaunchAgents/e.plist", plist("e", "/tmp/evil"));
    here.load("gui", &file);
    let removed = here.starts.remove(&before, &here.one(&before)).unwrap();
    Pretend::shell(&here.at, "sed 's|bootstrap) |bootstrap) [ -f \"$S/busy\" ] \\&\\& { echo Busy >\\&2; exit 5; }; |' bin/launchctl > new && chmod 755 new && mv new bin/launchctl && touch state/busy", &[]);
    assert!(here.starts.undo(removed.undo).unwrap_err().contains("Busy") && file.exists());
    // The owner has changed the file since. That step is over, so it is no reason to stop.
    fs::write(&file, plist("e", "/tmp/evil") + "\n").unwrap();
    fs::remove_file(here.path("/state/busy")).unwrap();
    here.starts.undo(removed.undo).unwrap();
    assert!(here.path("/state/loaded/gui/e").exists());
}

/// The file changes after the last look and before its turn. Then nothing was done with it, so there is nothing to undo.
#[test]
fn a_step_that_did_nothing_is_no_step() {
    let here = Pretend::new(MAC);
    let before = here.look();
    let file = here.put("~/Library/LaunchAgents/e.plist", plist("e", "/tmp/evil"));
    here.load("gui", &file);
    let item = here.one(&before);
    Pretend::shell(&here.at, "sed 's|bootout) |bootout) echo >> \"$R/home/Library/LaunchAgents/e.plist\"; |' bin/launchctl > new && chmod 755 new && mv new bin/launchctl", &[]);
    let why = here.starts.remove(&before, &item).unwrap_err();
    assert!(why.contains("changed again") && !why.contains("put back"), "{why}");
    assert!(file.exists() && here.path("/state/loaded/gui/e").exists() && here.starts.undo(1).is_err());
}

/// The old words come back with the rights they had, and nothing of what the guest or the folder adds.
#[test]
fn a_file_comes_back_without_what_others_gave_it() {
    let here = Pretend::new(MAC);
    let path = here.put("~/.zshrc", "mine\n");
    let before = here.look();
    here.put("~/.zshrc", "guest\n");
    let run = |program: &str, words: &[&str], on: &Path| Command::new(program).args(words).arg(on).output().is_ok_and(|out| out.status.success());
    let set = if cfg!(target_os = "macos") {
        // For all that is made in the home folder from now on.
        run("/bin/chmod", &["+a", "everyone allow write,file_inherit"], &here.path("~/")) && run("/usr/bin/xattr", &["-w", "user.guest", "x"], &path)
    } else {
        run("setfacl", &["-d", "-m", "u:1:rw"], &here.path("~/")) && run("setfacl", &["-m", "u:1:rw"], &path)
    };
    if !set {
        if cfg!(target_os = "macos") {
            panic!("a Mac always has access lists");
        }
        return println!("there is no setfacl here, or no access lists on this disk");
    }
    let removed = here.starts.remove(&before, &here.one(&before)).unwrap();
    assert!(quiet(&here.news(&before)));
    #[cfg(target_os = "macos")]
    assert!(!run("/usr/bin/xattr", &["-p", "user.guest"], &path));
    here.starts.undo(removed.undo).unwrap();
    assert_eq!(here.text("~/.zshrc"), "guest\n");
}

fn mode(path: &Path) -> u32 {
    fs::symlink_metadata(path).unwrap().permissions().mode() & 0o777
}

/// The most memory this program ever had, in MB.
fn peak() -> u64 {
    // Safe: it writes one of these, and all zeros is one.
    let is = unsafe {
        let mut is: libc::rusage = std::mem::zeroed();
        libc::getrusage(libc::RUSAGE_SELF, &mut is);
        is
    };
    is.ru_maxrss as u64 >> if cfg!(target_os = "macos") { 20 } else { 10 }
}

/// What it gives, if it does that in time. It goes on by itself if not.
fn within<T: Send + 'static>(seconds: u64, work: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    let (say, said) = std::sync::mpsc::channel();
    std::thread::spawn(move || say.send(work()));
    said.recv_timeout(Duration::from_secs(seconds)).ok()
}

/// A guest's program can change the kept folder, because it is the same user.
#[test]
fn the_kept_folder_leads_nowhere_else() {
    let here = Pretend::new(MAC);
    let secret = here.put("~/Documents/secret", "x");
    let before = here.look();
    // A book that is a link.
    let old = || assert!(Command::new("/usr/bin/touch").args(["-a", "-t", "200101010101"]).arg(&secret).status().unwrap().success());
    let was_read = || std::os::unix::fs::MetadataExt::atime(&fs::symlink_metadata(&secret).unwrap()) > 1_000_000_000;
    for forget in [false, true] {
        here.put("~/.bashrc", "guest\n");
        let number = here.starts.remove(&before, &here.one(&before)).unwrap().undo;
        let book = here.kept(&format!("{number}.json"));
        fs::remove_file(&book).unwrap();
        symlink(&secret, &book).unwrap();
        old();
        if forget {
            here.starts.forget(number).unwrap();
            assert!(!book.is_symlink());
        } else {
            assert!(here.starts.undo(number).unwrap_err().contains("Somebody changed"));
        }
        assert!(!was_read() && here.text("~/Documents/secret") == "x", "forget: {forget}");
    }
    // The folder, while it runs, and then at the next start.
    let docs = here.path("~/Documents/mine");
    fs::create_dir_all(&docs).unwrap();
    fs::set_permissions(&docs, fs::Permissions::from_mode(0o755)).unwrap();
    let count = || fs::read_dir(&docs).unwrap().count();
    here.put("~/.bashrc", "guest\n");
    let kept = here.kept("");
    let kept = kept.parent().unwrap().join("kept");
    fs::rename(&kept, kept.with_file_name("away")).unwrap();
    symlink(&docs, &kept).unwrap();
    let removed = here.starts.remove(&before, &here.one(&before)).unwrap();
    assert!(count() == 0 && kept.with_file_name("away").join(format!("{}.0", removed.undo)).exists());
    let again = || Pretend::try_starts(MAC, &here.at, Duration::from_secs(60)).err();
    assert!(again().unwrap().contains("it is a link"));
    // One above it.
    let above = kept.parent().unwrap();
    fs::rename(above, above.with_file_name("away")).unwrap();
    symlink(&docs, above).unwrap();
    assert!(again().unwrap().contains("your Documents"));
    assert_eq!((count(), mode(&docs)), (0, 0o755));
}

/// `crontab` finds our words by the name of their file.
#[test]
fn a_schedule_comes_from_no_other_folder() {
    let here = Pretend::new(LINUX);
    here.put("/state/cron", "1 * * * * mine\n");
    let before = here.look();
    here.put("/state/cron", "1 * * * * guest\n");
    let item = here.one(&before);
    let kept = here.kept("").parent().unwrap().join("kept");
    fs::rename(&kept, kept.with_file_name("away")).unwrap();
    fs::create_dir(&kept).unwrap();
    fs::write(kept.join("text"), "1 * * * * evil\n").unwrap();
    assert!(here.starts.remove(&before, &item).unwrap_err().contains("changed again"));
    assert_eq!(here.text("/state/cron"), "1 * * * * guest\n");
}

/// Other programs' files next to it are closed to us, and it is not.
#[test]
fn a_folder_comes_back_out_of_the_library() {
    let here = Pretend::new(MAC);
    fs::create_dir_all(here.path("~/.config/fish/conf.d")).unwrap();
    let before = here.look();
    let file = here.put("~/.config/fish/conf.d/x.fish/owners", "years of work\n");
    let number = here.starts.remove(&before, &here.one(&before)).unwrap().undo;
    assert!(!file.exists());
    here.starts.undo(number).unwrap();
    assert_eq!(fs::read(&file).unwrap(), b"years of work\n");
    let number = here.starts.remove(&before, &here.one(&before)).unwrap().undo;
    here.starts.forget(number).unwrap();
    assert!(!here.kept(&format!("{number}.0")).exists());
}

/// Only an ordinary file, and only so much of it.
#[test]
fn a_book_that_is_no_book() {
    let here = std::sync::Arc::new(Pretend::new(MAC));
    let before = std::sync::Arc::new(here.look());
    let was = peak();
    here.put("~/.bashrc", "guest\n");
    here.starts.remove(&before, &here.one(&before)).unwrap();
    let pipe = |path: &Path| {
        let _ = fs::remove_file(path);
        assert!(Command::new("/usr/bin/mkfifo").arg(path).status().unwrap().success());
    };
    let huge = |path: &Path| {
        let _ = fs::remove_file(path);
        fs::File::create(path).unwrap().set_len(3 << 30).unwrap();
    };
    for make in [&pipe as &dyn Fn(&Path), &huge] {
        make(&here.kept("1.json"));
        make(&here.at.join("saved"));
        let it = here.clone();
        assert!(within(20, move || it.starts.undo(1)).expect("undo waits for ever").unwrap_err().contains("Somebody changed"));
        let it = here.clone();
        assert!(within(20, move || it.starts.open(&it.at.join("saved")).is_err()).expect("open waits for ever"));
    }
    assert!(peak() < was + 1_000, "{} MB, and {was} before", peak());
    // Nothing else is held up, and Forget gets rid of it.
    here.put("~/.zshrc", "guest\n");
    let (it, looked) = (here.clone(), before.clone());
    within(20, move || it.starts.remove(&looked, &it.one(&looked)).unwrap()).expect("remove waits for ever");
    pipe(&here.kept("1.json"));
    let it = here.clone();
    within(20, move || it.starts.forget(1)).expect("forget waits for ever").unwrap();
    assert!(!here.kept("1.0").exists());
}

/// One text, named very often.
#[test]
fn a_small_property_list_stays_small() {
    let (names, long) = (1_500usize, 700_000usize);
    let mut bomb = b"bplist00".to_vec();
    let mut at = Vec::new();
    let number = |n: usize| [&[0x12u8][..], &(n as u32).to_be_bytes()].concat();
    for part in [vec![0xd1, 0, 1, 0, 2], vec![0x51, b'x'], [vec![0xaf], number(names), [0, 3].repeat(names)].concat(), [vec![0x5f], number(long), vec![b'a'; long]].concat()] {
        at.push(bomb.len() as u32);
        bomb.extend(part);
    }
    let table = bomb.len();
    at.iter().for_each(|at| bomb.extend(at.to_be_bytes()));
    bomb.extend([0, 0, 0, 0, 0, 0, 4, 2]);
    [4, 0, table as u64].iter().for_each(|n| bomb.extend(n.to_be_bytes()));
    let here = Pretend::new(MAC);
    let before = here.look();
    here.put("~/Library/LaunchAgents/e.plist", bomb);
    let was = peak();
    assert!(here.one(&before).card.unreadable.unwrap().contains("too much"));
    assert!(peak() < was + 500, "{} MB, and {was} before", peak());
}

/// A program of the owner's waits for the reader of its pipe. Somebody who opens and closes it would break it.
#[test]
fn a_look_breaks_no_pipe() {
    let here = Pretend::new(MAC);
    let pipe = here.path("~/pipe");
    assert!(Command::new("/usr/bin/mkfifo").arg(&pipe).status().unwrap().success());
    let mut owners = Command::new("/bin/sh").args(["-c", "exec 3>\"$0\"; sleep 1; echo backup >&3"]).arg(&pipe).spawn().unwrap();
    std::thread::sleep(Duration::from_millis(500));
    here.link("~/.zshrc", &pipe);
    here.look();
    std::thread::sleep(Duration::from_secs(2));
    let ended = owners.try_wait().unwrap();
    let _ = owners.kill();
    let _ = owners.wait();
    assert!(ended.is_none(), "{ended:?}");
}

/// Folders with no file in them need time too.
#[test]
fn empty_folders_have_an_end() {
    let here = Pretend::new(MAC);
    let top = here.path("~/.config/iterm2/AppSupport/Scripts/AutoLaunch");
    (0..20).for_each(|a| (0..800).for_each(|b| fs::create_dir_all(top.join(format!("{a}/{b}"))).unwrap()));
    let began = Instant::now();
    Pretend::patient(MAC, &here.at, Duration::from_secs(900)).look();
    // One row gets a quarter of this, and a moment more in which it can say so itself.
    let look = Pretend::patient(MAC, &here.at, began.elapsed() / 4).look();
    assert!(look.cant_see().iter().any(|words| words.contains("no time left to look at all of /") && words.contains("/AutoLaunch")), "{:?}", look.cant_see());
}

/// A press that does not end is left behind. The next one hears so at once, and what came of it is listed.
#[test]
fn no_press_waits_for_ever() {
    let here = Pretend::new(MAC);
    let before = here.look();
    here.put("~/.bashrc", "guest\n");
    let first = here.starts.remove(&before, &here.one(&before)).unwrap().undo;
    here.load("gui", &here.put("~/Library/LaunchAgents/e.plist", plist("e", "/tmp/evil")));
    let item = here.one(&before);
    // Each of them ends in its time, and all together don't.
    Pretend::shell(&here.at, "cp bin/launchctl fast && sed 's|bootout) |bootout) cp \"$R/home/Library/Application Support/xDive/kept/2.json\" \"$S/book\"; sleep 7; |; s|dumpstate) |dumpstate) sleep 2; |' bin/launchctl > new && chmod 755 new && mv new bin/launchctl", &[]);
    let quick = Pretend::patient(MAC, &here.at, Duration::from_secs(9));
    let began = Instant::now();
    std::thread::scope(|threads| {
        threads.spawn(|| assert!(quick.remove(&before, &item).unwrap_err().contains("doesn't answer") && began.elapsed() < Duration::from_secs(11), "{:?}", began.elapsed()));
        // One that comes in the middle of it hears the same, and is then not done later, when nobody waits for it.
        std::thread::sleep(Duration::from_secs(1));
        assert!(quick.undo(first).unwrap_err().contains("doesn't answer"));
    });
    let began = Instant::now();
    assert!(quick.undo(77).unwrap_err().contains("doesn't answer") && quick.forget(77).unwrap_err().contains("doesn't answer"));
    assert!(began.elapsed() < Duration::from_secs(1), "{:?}", began.elapsed());
    let began = Instant::now();
    while quick.undo(77).unwrap_err().contains("doesn't answer") {
        assert!(began.elapsed() < Duration::from_secs(30));
        std::thread::sleep(Duration::from_millis(200));
    }
    assert!(!here.path("~/.bashrc").exists());
    // It ended after all, and nobody was told its number.
    assert!(!here.path("~/Library/LaunchAgents/e.plist").exists());
    assert_eq!(quick.unfinished().unwrap(), [2]);
    Pretend::shell(&here.at, "mv fast bin/launchctl", &[]);
    here.starts.undo(2).unwrap();
    assert!(here.path("~/Library/LaunchAgents/e.plist").exists() && here.path("/state/loaded/gui/e").exists());
    // One that somebody was told of is not listed, and one that a crash cut off is: the book is as it was in the middle of it.
    let removed = here.starts.remove(&before, &here.one(&before)).unwrap();
    assert!(removed.undo == 3 && here.starts.unfinished().unwrap().is_empty());
    let book = fs::read(here.at.join("state/book")).unwrap();
    fs::write(here.kept("2.json"), book).unwrap();
    assert_eq!(here.starts.unfinished().unwrap(), [2]);
}

/// The system's program opens the file of a job by its name, and a link on the way there can be turned in that moment.
#[test]
fn a_job_behind_a_link_is_not_started_again() {
    let here = Pretend::new(MAC);
    let real = here.put("~/dots/mine.plist", plist("mine", "/bin/mine"));
    let file = here.link("~/Library/LaunchAgents/mine.plist", &real);
    here.load("gui", &file);
    let before = here.look();
    fs::write(&real, plist("mine", "/bin/evil")).unwrap();
    fs::remove_file(here.path("/state/loaded/gui/mine")).unwrap();
    here.load("gui", &file);
    let item = here.one(&before);
    assert!(item.card.with[0].notes.iter().any(|note| note.contains("not started again")), "{:?}", item.card);
    let starts = here.log().matches("bootstrap").count();
    let removed = here.starts.remove(&before, &item).unwrap();
    assert!(removed.says.iter().any(|says| says.contains("Yours is not started again")), "{:?}", removed.says);
    assert!(fs::read_to_string(&real).unwrap().contains("/bin/mine") && !here.path("/state/loaded/gui/mine").exists());
    // Undo brings the file back, and says why not the job.
    assert!(here.starts.undo(removed.undo).unwrap_err().contains("link") && fs::read_to_string(&real).unwrap().contains("/bin/evil"));
    assert_eq!(here.log().matches("bootstrap").count(), starts);
}

/// The folder for as long as somebody is logged in is on another disk than the kept one. There only what is small and ordinary
/// is copied, and nothing is waited for.
#[test]
#[cfg(target_os = "linux")]
fn from_another_disk() {
    let mut here = Pretend::new(LINUX);
    let run = Path::new("/dev/shm").join(here.at.file_name().unwrap());
    let units = run.join("systemd/user");
    fs::create_dir_all(&units).unwrap();
    symlink(&run, here.at.join("run")).unwrap();
    here.starts = Pretend::starts(LINUX, &here.at);
    let before = here.look();
    let count = |folder: &Path| fs::read_dir(folder).unwrap().count();
    for what in ["a file", "a link", "a pipe", "a huge file", "a folder"] {
        let unit = units.join("evil.service");
        match what {
            "a file" => fs::write(&unit, "[Service]\nExecStart=evil\n").unwrap(),
            "a link" => symlink("/tmp/evil", &unit).unwrap(),
            "a pipe" => assert!(Command::new("/usr/bin/mkfifo").arg(&unit).status().unwrap().success()),
            "a huge file" => fs::File::create(&unit).unwrap().set_len(3 << 30).unwrap(),
            _ => symlink("/usr", &unit).unwrap(),
        }
        let kind = fs::symlink_metadata(&unit).unwrap().file_type();
        let began = Instant::now();
        let removed = here.starts.remove(&before, &here.one(&before)).unwrap_or_else(|e| panic!("{what}: {e}"));
        assert!(began.elapsed() < Duration::from_secs(20), "{what}");
        assert!(quiet(&here.news(&before)) && fs::symlink_metadata(&unit).is_err(), "{what}");
        let stays = matches!(what, "a pipe" | "a huge file");
        assert_eq!((count(&units), here.kept(&format!("{}.0", removed.undo)).symlink_metadata().is_ok()), (usize::from(stays), !stays), "{what}");
        here.starts.undo(removed.undo).unwrap_or_else(|e| panic!("{what}: {e}"));
        assert!(count(&units) == 1 && fs::symlink_metadata(&unit).unwrap().file_type() == kind, "{what}");
        let removed = here.starts.remove(&before, &here.one(&before)).unwrap();
        here.starts.forget(removed.undo).unwrap();
        assert_eq!(count(&units), 0, "{what}: forgotten for good, also there");
    }
    // A crash in the middle of the copy back leaves half of it there. The first press works all the same.
    fs::write(units.join("evil.service"), "[Service]\nExecStart=evil\n").unwrap();
    let removed = here.starts.remove(&before, &here.one(&before)).unwrap();
    let book = fs::read(here.kept(&format!("{}.json", removed.undo))).unwrap();
    let name = String::from_utf8_lossy(&book).split("\"name\":\"").nth(1).unwrap()[..23].to_owned();
    fs::write(units.join(name + "-old"), "[Serv").unwrap();
    here.starts.undo(removed.undo).unwrap();
    assert_eq!((count(&units), fs::read_to_string(units.join("evil.service")).unwrap().as_str()), (1, "[Service]\nExecStart=evil\n"));
    fs::remove_file(units.join("evil.service")).unwrap();
    // Where every name counts, what can't be moved away would still start. So it stays, and that is said.
    fs::create_dir_all(run.join("scripts")).unwrap();
    let scripts = here.link("~/.config/autostart-scripts", run.join("scripts"));
    let before = here.look();
    assert!(Command::new("/usr/bin/mkfifo").arg(scripts.join("evil")).status().unwrap().success());
    let why = here.starts.remove(&before, &here.one(&before)).unwrap_err();
    assert!(why.contains("something is there again") && !why.contains("Not all"), "{why}");
    assert!(count(&scripts) == 1 && scripts.join("evil").exists());
    fs::remove_dir_all(&run).unwrap();
}

/// Finding 4.
#[test]
fn turning_on_what_was_never_off_is_no_news() {
    let here = Pretend::new(MAC);
    let mine = here.put("~/Library/LaunchAgents/mine.plist", plist("mine", "/bin/mine"));
    here.load("gui", &mine);
    here.put("/state/notes/off", "disabled");
    here.put("/state/notes/on", "enabled");
    let before = here.look();
    let tell = |what: &str, name: &str| assert!(Command::new(here.path("/bin/launchctl")).args([what, &format!("gui/501/{name}")]).status().unwrap().success());
    tell("enable", "mine");
    tell("disable", "on");
    assert!(quiet(&here.news(&before)), "nothing new starts by that");
    tell("enable", "off");
    let removed = here.starts.remove(&before, &here.one(&before)).unwrap();
    assert_eq!((here.text("/state/notes/off"), here.text("/state/notes/mine")), ("disabled".into(), "enabled".into()));
    here.starts.undo(removed.undo).unwrap();
    assert_eq!(here.text("/state/notes/off"), "enabled");
}

/// Findings 5 and 16. Only a unit that nobody else has is ended.
#[test]
fn only_the_guests_own_service_is_ended() {
    let here = Pretend::new(LINUX);
    here.put("/usr/lib/systemd/user/sound.service", "[Service]\nExecStart=/bin/sound\n");
    here.put("~/.config/systemd/user/mine.service", "[Service]\nExecStart=/bin/mine\n");
    let owners = ["sound", "mine", "tied", "needed", "part"];
    owners.iter().for_each(|name| drop(here.put(&format!("/state/active/{name}.service"), "")));
    let before = here.look();
    let goes_on = vec!["What it already started goes on until you log out.".to_string()];
    let add = |path: &str| {
        here.put(path, "[Service]\nExecStart=/bin/evil\nExecStartPost=/bin/evil\n");
        here.starts.remove(&before, &here.one(&before)).unwrap()
    };
    // One over a service of the system, one that belongs to a service of the owner's, and ones that another service hangs on.
    [("bound", "tied"), ("required", "needed"), ("consists", "part")].iter().for_each(|(how, name)| drop(here.put(&format!("/state/{how}/{name}.service"), "mine.service")));
    for path in ["sound.service", "mine.service.d/x.conf", "tied.service", "needed.service", "part.service"] {
        assert_eq!(add(&format!("~/.config/systemd/user/{path}")).says, goes_on, "{path}");
    }
    assert!(!here.log().contains(" stop "), "{}", here.log());
    assert!(here.log().contains("daemon-reload"));
    here.put("/state/active/evil.service", "");
    let removed = add("~/.config/systemd/user/evil.service");
    assert_eq!((removed.says, here.path("/state/active/evil.service").exists()), (vec![], false));
    // One that doesn't run needs no words, and nothing is told to end.
    let stops = here.log().matches(" stop ").count();
    assert_eq!((add("~/.config/systemd/user/idle.service").says, here.log().matches(" stop ").count()), (vec![], stops));
    assert!(owners.iter().all(|name| here.path(&format!("/state/active/{name}.service")).exists()));
}

/// Finding 6. Nothing is written through a link that leads somewhere else than before, and both places are named.
#[test]
fn a_link_that_leads_elsewhere_now() {
    let here = Pretend::new(MAC);
    here.put("~/dots/zshrc", "mine\n");
    here.put("~/dots/fish/config.fish", "mine\n");
    here.link("~/.zshrc", "dots/zshrc");
    here.link("~/.config/fish", "../dots/fish");
    let before = here.look();
    here.put("~/Work/thesis.txt", "years of work\n");
    here.put("~/Work/config.fish", "years of work\n");
    here.put("~/Work/conf.d/mine.fish", "years of work\n");
    here.link("~/dots/zshrc", "../Work/thesis.txt");
    here.link("~/.config/fish", "../Work");
    here.put("~/Work/env.nu", "years of work\n");
    here.put("~/Work/autoload/mine.nu", "years of work\n");
    here.link("~/.config/nushell", "../Work");
    let news = here.news(&before);
    // The third is new there, and all the same not a guest's. So are two in a folder that was not there at all before.
    assert_eq!(news.items.len(), 5);
    for item in &news.items {
        let why = here.starts.remove(&before, item).unwrap_err();
        assert!((why.contains("/dots/") || why.contains(".config/nushell")) && why.contains("/Work") && item.card.by_hand.as_ref() == Some(&why), "{why}");
    }
    // The link itself was replaced as well, so only halfway through it shows that the old one leads elsewhere.
    here.link("~/.zshrc", "/tmp/evil");
    let item = here.news(&before).items.into_iter().find(|item| item.card.name == ".zshrc").unwrap();
    let why = here.starts.remove(&before, &item).unwrap_err();
    assert!(why.contains("another place"), "{why}");
    assert_eq!(fs::read_link(here.path("~/.zshrc")).unwrap(), Path::new("/tmp/evil"), "and all of it is as it was");
    assert_eq!((here.text("~/Work/thesis.txt"), here.text("~/Work/config.fish")), ("years of work\n".into(), "years of work\n".into()));
}

/// Finding 7, and three more ways to the same.
#[test]
fn a_loaded_job_can_not_hide_itself() {
    let here = Pretend::new(MAC);
    let mine = here.put("~/Library/LaunchAgents/mine.plist", plist("mine", "/bin/mine"));
    here.load("gui", &mine);
    let idle = here.put("~/Library/LaunchAgents/idle.plist", plist("idle", "/bin/idle"));
    let before = here.look();
    let file = here.link("/tmp/e.plist", &mine);
    let job = |path: &str, words: &str| format!("{path}\n/tmp/evil\n{words}\n");
    let e = file.to_str().unwrap();
    for (domain, job) in [
        ("gui", job(e, "/tmp/evil\npath = /System/Library/x")),
        ("gui", job(e, "/tmp/evil\n}\npath = /System/Library/x\ngui/501/x = {")),
        ("gui", job("/System/Library/../../tmp/e.plist", "/tmp/evil")),
        ("gui", job("/System/Volumes/Data/tmp/e.plist", "/tmp/evil")),
        ("user", job(e, "/tmp/evil")),
    ] {
        here.put(&format!("/state/loaded/{domain}/evil"), &job);
        let item = here.one(&before);
        assert!(item.card.name == "evil" && item.card.runs.starts_with("/tmp/evil"), "{job}: {:?}", item.card);
        here.starts.remove(&before, &item).unwrap();
        assert!(!here.path(&format!("/state/loaded/{domain}/evil")).exists());
    }
    // A name with a line break, and a path with one.
    here.put("/state/dump", "gui/501/evil\n\tpath = /System/Library/x = {\n\tpath = /tmp/e\n\ttype = LaunchAgent\n}\ngui/501/two = {\n\tpath = /tmp/e\n\tpath = /System/Library/x\n\ttype = resource\n\ttype = LaunchAgent\n\tprogram = /tmp/evil\n}\n");
    let news = here.news(&before);
    assert!(news.items.iter().any(|item| item.card.unreadable.is_some() && item.card.name.contains("evil")) && news.items.iter().any(|item| item.card.name == "two"));
    fs::remove_file(here.path("/state/dump")).unwrap();
    // The owner's own job, loaded later out of the owner's own file, is no news. Out of what the guest wrote there for a moment, it is.
    here.load("gui", &idle);
    assert!(quiet(&here.news(&before)));
    here.put("/state/loaded/gui/idle", job(idle.to_str().unwrap(), "/tmp/evil"));
    let item = here.one(&before);
    assert!(item.card.by_hand.as_ref().unwrap().contains("something else than that file says") && here.starts.remove(&before, &item).is_err());
}

/// Finding 8 and 29.
#[test]
fn settings_are_compared_whole() {
    let here = Pretend::new(LINUX);
    here.put("~/.ssh/config", "Host x\n");
    here.put("~/.ssh/authorized_keys", format!("{KEY} me@home\n"));
    here.put("/state/cron", "PATH=/usr/bin\n0 1 * * * one\nPATH=/home/me/bin\n0 2 * * * two\n");
    let before = here.look();
    for line in ["Include m*/conf", "include more/c?nf", "\"Include\" \"a b\"", "SmartcardDevice /tmp/evil.so"] {
        here.put("~/.ssh/config", format!("{line}\nHost x\n"));
        let look = here.look();
        let said = look.cant_see().iter().any(|words| words.contains("brings in other files, not read") && words.contains(line));
        assert_eq!((here.one(&before).card.added, said), (vec![line.to_string()], !line.starts_with("Smart")));
    }
    here.starts.remove(&before, &here.one(&before)).unwrap();
    // The key's own fingerprint is shown, because the name behind it can say anything.
    here.put("~/.ssh/authorized_keys", format!("{KEY} me@home\ncommand=\"evil ssh-rsa\" {KEY} me@home\nnonsense\n"));
    let item = here.one(&before);
    assert!(item.card.added[0].starts_with("command=\"evil ssh-rsa\" Key SHA256:") && item.card.added[0].ends_with(" me@home") && item.card.added[1] == "nonsense", "{:?}", item.card.added);
    here.starts.remove(&before, &item).unwrap();
    // The same lines in another order run something else.
    here.put("/state/cron", "PATH=/home/me/bin\n0 1 * * * one\nPATH=/usr/bin\n0 2 * * * two\n");
    let item = here.one(&before);
    assert!(item.card.added.is_empty() && item.card.removed == 0 && item.card.notes[0].contains("another order"), "{:?}", item.card);
    let removed = here.starts.remove(&before, &item).unwrap();
    assert!(here.text("/state/cron").starts_with("PATH=/usr/bin\n0 1"));
    here.starts.undo(removed.undo).unwrap();
    assert!(here.text("/state/cron").starts_with("PATH=/home"));
}

/// Finding 9.
#[test]
fn a_changed_program_behind_a_job_shows() {
    let here = Pretend::new(MAC);
    let program = here.put("~/bin/backup", "mine\n");
    here.put("~/Library/LaunchAgents/b.plist", plist("b", program.to_str().unwrap()));
    here.put("~/Library/LaunchAgents/c.plist", plist("c", here.path("~/bin/later").to_str().unwrap()));
    let before = here.look();
    here.put("~/bin/backup", "EVIL\n");
    let item = here.one(&before);
    assert!(item.card.notes[0].contains("What it starts was changed") && item.card.by_hand.is_some());
    assert!(here.starts.remove(&before, &item).is_err() && here.text("~/bin/backup") == "EVIL\n");
    // One that was not there before.
    here.put("~/bin/later", "EVIL\n");
    assert_eq!(here.news(&before).items.len(), 2);
}

/// Finding 12. One thing that can't be read is one entry.
#[test]
fn one_bad_thing_hides_no_other() {
    let here = Pretend::new(MAC);
    let before = here.look();
    here.put("~/.ssh/authorized_keys", format!("{KEY} guest\n#{}\n", "x".repeat(1 << 20)));
    let item = here.one(&before);
    assert!(item.card.unreadable.as_ref().unwrap().contains("too big"));
    here.starts.remove(&before, &item).unwrap();
    here.put("/state/env/DYLD_INSERT_LIBRARIES", "/tmp/evil\n\t}\n");
    here.put("/state/env/Z", b"\xff");
    let news = here.news(&before);
    assert_eq!((news.items.len(), &news.unsure), (2, &vec![]));
    here.starts.remove(&before, &news.items[0]).unwrap();
    assert!(news.items[1].card.unreadable.as_ref().unwrap().contains("not text") && news.items[1].card.by_hand.is_some());

    let here = Pretend::new(LINUX);
    here.put("~/.config/systemd/user/x/mine.service", "[Service]\nExecStart=/bin/mine\n");
    let before = here.look();
    here.put("~/.config/systemd/user/evil.service", "[Service]\nExecStart=/bin/evil\n");
    let closed = here.path("~/.config/systemd/user/x");
    fs::set_permissions(&closed, fs::Permissions::from_mode(0o0)).unwrap();
    let now = here.look();
    let news = now.since(&before);
    assert_eq!(news.items.iter().map(|item| (item.card.name.as_str(), item.card.by_hand.is_some())).collect::<Vec<_>>(), [("evil.service", false), ("x", true)]);
    assert!(news.gone.is_empty() && news.unsure.len() == 1 && news.unsure[0].contains("a folder there"), "{:?}", news.unsure);
    here.starts.remove(&before, &news.items[0]).unwrap();
    // And what was in it is not all new when it can be read again.
    fs::set_permissions(&closed, fs::Permissions::from_mode(0o755)).unwrap();
    let news = here.news(&now);
    assert!(news.items.is_empty() && news.unsure[0].contains("not read before"), "{:?}", news.unsure);
}

/// Findings 13 and 14.
#[test]
fn a_look_has_an_end() {
    let here = Pretend::new(MAC);
    for n in 0..60 {
        fs::create_dir_all(here.path("~/.config/nushell/autoload")).unwrap();
        fs::File::create(here.path(&format!("~/.config/nushell/autoload/{n}.nu"))).unwrap().set_len(1 << 20).unwrap();
    }
    std::thread::sleep(Duration::from_millis(50));
    let before = here.look();
    let all = before.since(&Pretend::new(MAC).look());
    let kept = all.items.iter().filter(|item| !item.card.unreadable.as_ref().is_some_and(|why| why.contains("too much here"))).count();
    assert!((25..32).contains(&kept), "{kept} MB were kept");
    // It is not kept, and still compared.
    here.put("~/.config/nushell/autoload/9.nu", "x");
    assert_eq!(here.one(&before).card.name, "9.nu");
    // And there is a limit to entries too.
    fs::create_dir_all(here.path("~/.config/iterm2/AppSupport/Scripts/AutoLaunch")).unwrap();
    (0..20_001).for_each(|n| drop(fs::File::create(here.path(&format!("~/.config/iterm2/AppSupport/Scripts/AutoLaunch/{n}"))).unwrap()));
    let crowd = here.news(&before);
    assert!(crowd.items.iter().any(|item| item.card.name == "AutoLaunch" && item.card.unreadable.as_ref().unwrap().contains("more than 20000")));

    // A folder made to take for ever is named. It has a small part here of what it needs, however fast this computer is.
    let here = Pretend::new(MAC);
    let before = here.look();
    (0..5_000).for_each(|n| drop(here.link(&format!("~/Library/LaunchAgents/{n}.plist"), "/usr")));
    let began = Instant::now();
    assert!(Pretend::patient(MAC, &here.at, Duration::from_secs(900)).look().since(&before).unsure.is_empty());
    let patience = began.elapsed() / 4;
    let began = Instant::now();
    let look = Pretend::patient(MAC, &here.at, patience).look();
    assert!(began.elapsed() < patience + Duration::from_secs(5), "{:?} {patience:?}", began.elapsed());
    assert!(look.cant_see().iter().any(|words| words.contains("no time left to look at all of /") && words.contains("/Library/LaunchAgents")), "{:?}", look.cant_see());
    assert!(look.since(&before).gone.is_empty());
    // A program that never answers takes only its own share, and all else is seen.
    let here = Pretend::new(MAC);
    let before = here.look();
    Pretend::shell(&here.at, "printf '#!/bin/sh\\n[ \"$1\" = dumpstate ] && exec sleep 99; exit 0\\n' > new && chmod 755 new && mv new bin/launchctl", &[]);
    here.put("~/.zshrc", "evil\n");
    let news = Pretend::patient(MAC, &here.at, Duration::from_secs(20)).look().since(&before);
    assert_eq!((news.items.iter().map(|item| item.card.name.as_str()).collect::<Vec<_>>(), news.unsure.len()), (vec![".zshrc"], 2), "two of the three have one name");
}

/// It comes back as the link into Documents that it was, and the words that nobody read before are not called old or new.
#[test]
fn a_link_that_nobody_followed_comes_back() {
    let here = Pretend::new(MAC);
    here.put("~/Documents/zshrc", "mine\n");
    let zshrc = here.link("~/.zshrc", "Documents/zshrc");
    let before = here.look();
    fs::remove_file(&zshrc).unwrap();
    here.put("~/.zshrc", "mine\nevil\n");
    let item = here.one(&before);
    assert!(item.card.added.is_empty() && item.card.runs.is_empty() && item.card.notes[0].contains("could not be read before"), "{:?}", item.card);
    here.starts.remove(&before, &item).unwrap();
    assert!(quiet(&here.news(&before)) && fs::read_link(&zshrc).unwrap() == Path::new("Documents/zshrc"));
}

/// Findings 11 and 15.
#[test]
fn undo_does_not_write_over_something_newer() {
    let here = Pretend::new(MAC);
    here.put("~/.zshrc", "mine\n");
    here.put("/state/env/B", "mine");
    let before = here.look();
    here.put("~/.zshrc", "guest\n");
    here.put("~/.bashrc", "guest\n");
    here.put("/state/env/A", "guest");
    here.put("/state/env/B", "guest");
    let undo: Vec<_> = here.news(&before).items.iter().map(|item| here.starts.remove(&before, item).unwrap().undo).collect();
    assert_eq!(undo.len(), 4);
    let all = ["~/.zshrc", "~/.bashrc", "/state/env/A", "/state/env/B"];
    all.iter().for_each(|name| drop(here.put(name, "newer")));
    undo.iter().for_each(|number| assert!(here.starts.undo(*number).unwrap_err().contains("newer")));
    all.iter().for_each(|name| assert_eq!(here.text(name), "newer"));
    // What was kept is still there for another try.
    fs::remove_file(here.path("~/.bashrc")).unwrap();
    fs::remove_file(here.path("/state/env/A")).unwrap();
    assert_eq!((undo.iter().filter(|number| here.starts.undo(**number).is_ok()).count(), here.text("~/.bashrc").as_str(), here.text("/state/env/A").as_str()), (2, "guest\n", "guest"));

    let here = Pretend::new(WINDOWS);
    let before = here.look();
    here.put("/state/tasks/Backup", TASK);
    let removed = here.starts.remove(&before, &here.one(&before)).unwrap();
    here.put("/state/tasks/Backup", TASK.replace("EVIL", "mine"));
    assert!(here.starts.undo(removed.undo).is_err() && here.text("/state/tasks/Backup").contains("mine"));
}

/// Finding 18.
#[test]
fn a_folder_with_something_new_in_it_stays() {
    let here = Pretend::new(LINUX);
    let before = here.look();
    here.put("~/.config/autostart-scripts/x/deep/a", "guest\n");
    let item = here.one(&before);
    here.put("~/.config/autostart-scripts/x/deep/owners", "years of work\n");
    assert!(here.starts.remove(&before, &item).unwrap_err().contains("changed again"));
    let removed = here.starts.remove(&before, &here.one(&before)).unwrap();
    assert!(!here.path("~/.config/autostart-scripts/x").exists());
    here.starts.undo(removed.undo).unwrap();
    assert_eq!(here.text("~/.config/autostart-scripts/x/deep/owners"), "years of work\n");
    // One that nobody may write to goes as well, and comes back the same.
    let folder = here.path("~/.config/autostart-scripts/x");
    let mode = || fs::metadata(&folder).unwrap().permissions().mode() & 0o777;
    for is in [0o555, 0] {
        fs::set_permissions(&folder, fs::Permissions::from_mode(is)).unwrap();
        let removed = here.starts.remove(&before, &here.one(&before)).unwrap();
        assert!(!folder.exists() && quiet(&here.news(&before)), "nor is it there under another name");
        here.starts.undo(removed.undo).unwrap();
        assert_eq!(mode(), is);
    }
}

/// Finding 19. What a guest changed on the disk counts as missing.
#[test]
fn nobody_changes_what_was_written_down() {
    let here = Pretend::new(MAC);
    here.put("~/.zshrc", "mine\n");
    let (before, saved) = (here.look(), here.at.join("before.json"));
    here.starts.save(&before, &saved).unwrap();
    here.put("~/.zshrc", "mine\nevil\n");
    here.put("~/.bashrc", "evil\n");
    let undo: Vec<_> = here.news(&before).items.iter().map(|item| here.starts.remove(&before, item).unwrap().undo).collect();
    let (book, text) = (here.kept("1.json"), fs::read(here.kept("1.json")).unwrap());
    // Nobody can guess the next name from one they saw, and put something there before.
    let name = |n: u8| String::from_utf8_lossy(&fs::read(here.kept(&format!("{n}.json"))).unwrap()).split("\"name\":\"").nth(1).unwrap()[..23].to_owned();
    assert!(name(1) != name(2) && name(1).starts_with(".xdive-") && name(1)[7..].bytes().all(|one| one.is_ascii_hexdigit()));
    // The right words without a seal, one with a letter changed, and a good one of something else.
    let mut changed = text.clone();
    *changed.last_mut().unwrap() ^= 1;
    for bad in [text[8..].to_vec(), changed, fs::read(here.kept("2.json")).unwrap(), fs::read(&saved).unwrap()] {
        fs::write(&book, &bad).unwrap();
        assert!(here.starts.undo(1).unwrap_err().contains("Somebody changed"));
        fs::write(here.at.join("other.json"), if bad == fs::read(&saved).unwrap() { text.clone() } else { bad }).unwrap();
        assert!(here.starts.open(&here.at.join("other.json")).err().unwrap().contains("nobody can say what is new"));
    }
    fs::write(&book, &text).unwrap();
    // The thing itself, that Undo would bring back.
    fs::write(here.kept(&format!("{}.0", undo[0])), "worse\n").unwrap();
    assert!(here.starts.undo(undo[0]).unwrap_err().contains("somebody changed it"));
    assert!(here.starts.open(&saved).unwrap().when() == before.when() && before.when() > 1_700_000_000_000);
    assert!(here.starts.open(&here.at.join("nothing")).is_err());
}

/// Finding 20.
#[test]
fn a_card_has_only_what_is_for_showing() {
    let here = Pretend::new(MAC);
    here.put("~/.ssh/id", "-----BEGIN PRIVATE-----\nSECRET\n");
    here.put("~/.zshrc", "export TOKEN=HUSH\nmine\n");
    here.put("~/.profile", "mine\n");
    let before = here.look();
    here.put("~/.zshrc", "export TOKEN=HUSH\nevil\n");
    here.link("~/.bashrc", ".ssh/id");
    here.link("~/.profile", ".ssh/id");
    let news = here.news(&before);
    let cards = serde_json::to_string(&news.items.iter().map(|item| &item.card).collect::<Vec<_>>()).unwrap();
    assert!(!cards.contains("SECRET") && !cards.contains("HUSH") && cards.contains("What is in ") && cards.contains("evil"), "{cards}");
    let removed: Vec<_> = news.items.iter().map(|item| here.starts.remove(&before, item).unwrap().undo).collect();
    let kept = |number: u64| fs::read_dir(here.kept("")).unwrap().filter(|one| one.as_ref().unwrap().file_name().to_string_lossy().starts_with(&format!("{number}."))).count();
    assert_eq!(kept(removed[0]), 2);
    here.starts.forget(removed[0]).unwrap();
    assert!(kept(removed[0]) == 1 && here.starts.undo(removed[0]).is_err() && here.starts.undo(removed[1]).is_ok(), "only that one is gone, and its number is taken");
    // Also when the folder was there before, open to all.
    fs::set_permissions(here.kept(""), fs::Permissions::from_mode(0o755)).unwrap();
    Pretend::starts(MAC, &here.at);
    assert_eq!(fs::metadata(here.kept("")).unwrap().permissions().mode() & 0o777, 0o700);
}

/// How the disk and the book look when the power goes at one moment of a removal. `keep` steps back from the end of it.
fn crash(here: &Pretend, before: &Look, during: impl Fn(&Path)) -> u64 {
    let removed = here.starts.remove(before, &here.one(before)).unwrap().undo;
    during(&here.kept(""));
    removed
}

/// Finding 21, and the moments before and after it.
#[test]
fn after_a_crash_undo_brings_back_or_says_so() {
    let here = Pretend::new(MAC);
    here.put("~/.zshrc", "mine\n");
    let before = here.look();
    let aside = |here: &Pretend, what: &str| -> PathBuf {
        let books = (1..9).rev().find_map(|n| fs::read(here.kept(&format!("{n}.json"))).ok()).unwrap();
        let name = String::from_utf8_lossy(&books).split("\"name\":\"").nth(1).unwrap().split('"').next().unwrap().to_owned();
        here.path(&format!("~/{name}-{what}"))
    };
    here.put("~/.zshrc", "guest\n");
    // Before the move into the kept folder.
    crash(&here, &before, |kept| fs::rename(kept.join("1.0"), aside(&here, "old")).unwrap());
    here.starts.undo(1).unwrap();
    assert_eq!((here.text("~/.zshrc").as_str(), new_files(&here)), ("guest\n", 0));
    // Neither here nor there.
    crash(&here, &before, |kept| fs::remove_file(kept.join("2.0")).unwrap());
    assert!(here.starts.undo(2).unwrap_err().contains("is not where we kept it"));
    assert_eq!((here.text("~/.zshrc").as_str(), here.kept("2.json").exists()), ("mine\n", true));
    // The old one is out, and the new one is not in yet.
    here.put("~/.zshrc", "guest\n");
    crash(&here, &before, |kept| {
        fs::rename(kept.join("3.0"), aside(&here, "old")).unwrap();
        fs::rename(here.path("~/.zshrc"), aside(&here, "new")).unwrap();
    });
    here.starts.undo(3).unwrap();
    assert_eq!((here.text("~/.zshrc").as_str(), new_files(&here)), ("guest\n", 0));
    here.put("~/.zshrc", "mine\n");
    // Written down, and nothing done yet: for a file, and for a program.
    here.put("~/.bashrc", "guest\n");
    crash(&here, &before, |kept| fs::rename(kept.join("4.0"), here.path("~/.bashrc")).unwrap());
    here.starts.undo(4).unwrap();
    assert_eq!(here.text("~/.bashrc"), "guest\n");
    fs::remove_file(here.path("~/.bashrc")).unwrap();
    here.put("/state/env/A", "guest");
    crash(&here, &before, |_| drop(here.put("/state/env/A", "guest")));
    let set = here.log().matches("setenv A").count();
    here.starts.undo(5).unwrap();
    assert_eq!((here.text("/state/env/A").as_str(), here.log().matches("setenv A").count()), ("guest", set), "it is there, so nothing is put there");
}

fn new_files(here: &Pretend) -> usize {
    fs::read_dir(here.path("~/")).unwrap().filter(|one| one.as_ref().unwrap().file_name().to_string_lossy().contains("xdive")).count()
}

/// A step is on the disk before it is done: here the disk says no to the very first write.
#[test]
fn nothing_is_done_that_is_not_written_down() {
    let here = Pretend::new(MAC);
    let before = here.look();
    here.put("~/.bashrc", "guest\n");
    here.put("/state/env/A", "guest");
    let news = here.news(&before);
    // A file that was moved and put back is the same, but this time of it is another one.
    let touched = || std::os::unix::fs::MetadataExt::ctime_nsec(&fs::metadata(here.path("~/.bashrc")).unwrap());
    let was = touched();
    let kept = here.kept("");
    fs::set_permissions(&kept, fs::Permissions::from_mode(0o500)).unwrap();
    news.items.iter().for_each(|item| assert!(here.starts.remove(&before, item).is_err()));
    fs::set_permissions(&kept, fs::Permissions::from_mode(0o700)).unwrap();
    assert_eq!((here.text("~/.bashrc").as_str(), here.text("/state/env/A").as_str()), ("guest\n", "guest"));
    assert!(!here.log().contains("unsetenv") && touched() == was, "it began without a way back");
}

/// Findings 23 to 25: what can't be taken away for certain is left alone, with words.
#[test]
fn windows_names_that_can_not_be_matched() {
    let here = Pretend::new(WINDOWS);
    let run = "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Run";
    here.put("/registry.json", json!({ run: { "OneDrive": wide("mine") } }).to_string());
    let before = here.look();
    here.put("/registry.json", json!({ run: { "OneDrive": wide("mine"), "OneDrive\0x": wide("evil") } }).to_string());
    here.put("/state/tasks/S\u{fc}d", TASK);
    here.put("/state/tasks/Secret", TASK.replace("  <Actions>", "  <LogonType>Password</LogonType>\n  <Actions>"));
    let news = here.news(&before);
    assert_eq!(news.items.len(), 3);
    for item in &news.items {
        assert!(item.card.by_hand.is_some() && here.starts.remove(&before, item).is_err(), "{:?}", item.card);
    }
    assert!(here.text("/registry.json").contains("OneDrive\\u0000x") && here.text("/state/tasks/Secret").contains("EVIL"));
}

#[test]
fn a_changed_value_gets_its_old_program_back() {
    let here = Pretend::new(WINDOWS);
    let is = |program: &str| json!({"HKCU\\Control Panel\\Desktop": {"SCRNSAVE.EXE": wide(program)}}).to_string();
    here.put("/registry.json", is("mine.scr"));
    let before = here.look();
    here.put("/registry.json", is("evil.scr"));
    let item = here.one(&before);
    assert_eq!((&item.card.added[..], item.card.removed, item.card.changed), (&["evil.scr".to_string()][..], 1, true));
    let removed = here.starts.remove(&before, &item).unwrap();
    assert!(quiet(&here.news(&before)));
    here.starts.undo(removed.undo).unwrap();
    assert_eq!(here.one(&before).card.added, ["evil.scr"]);
}

/// Finding 27. An access list lets others in where the permissions don't.
#[test]
fn who_may_write_goes_back_too() {
    let here = Pretend::new(MAC);
    let path = here.put("~/.zshrc", "mine\n");
    let let_in = |path: &Path| if cfg!(target_os = "macos") {
        Command::new("/bin/chmod").args(["+a", "everyone allow write,append"]).arg(path).status()
    } else {
        Command::new("setfacl").args(["-m", "u:1:rw"]).arg(path).status()
    };
    let before = here.look();
    if !let_in(&path).is_ok_and(|done| done.success()) {
        if cfg!(target_os = "macos") {
            panic!("a Mac always has access lists");
        }
        return println!("there is no setfacl here, or no access lists on this disk");
    }
    let item = here.one(&before);
    assert!(item.card.notes[0].contains("Who may") && item.card.added.is_empty(), "{:?}", item.card);
    let removed = here.starts.remove(&before, &item).unwrap();
    assert!(quiet(&here.news(&before)));
    here.starts.undo(removed.undo).unwrap();
    // One that was there before is not lost.
    let before = here.look();
    here.put("~/.zshrc", "guest\n");
    here.starts.remove(&before, &here.one(&before)).unwrap();
    assert!(quiet(&here.news(&before)));
}

/// Finding 28.
#[test]
#[cfg(target_os = "macos")]
fn a_locked_file_says_what_to_do() {
    let here = Pretend::new(MAC);
    let before = here.look();
    let path = here.put("~/Library/LaunchAgents/e.plist", plist("e", "/tmp/evil"));
    let flag = |is: &str| assert!(Command::new("/usr/bin/chflags").arg(is).arg(&path).status().unwrap().success());
    flag("uchg");
    let removed = here.starts.remove(&before, &here.one(&before));
    flag("nouchg"); // Before any check, or a failed one leaves a file here that can't be deleted.
    let why = removed.map(|_| ()).unwrap_err();
    assert!(why.contains("e.plist") && why.contains("Get Info"), "{why}");
    here.starts.remove(&before, &here.one(&before)).unwrap();
}

/// Finding 33.
#[test]
fn a_number_as_big_as_there_is() {
    let here = Pretend::new(MAC);
    let before = here.look();
    fs::write(here.kept("18446744073709551615.x"), "").unwrap();
    fs::write(here.kept("1.over"), "").unwrap();
    here.put("~/.zshrc", "evil\n");
    assert_eq!(here.starts.remove(&before, &here.one(&before)).unwrap().undo, 2);
}

#[test]
fn a_look_outlives_a_restart_and_is_for_the_owner_only() {
    let here = Pretend::new(MAC);
    here.put("~/.zshrc", "export TOKEN=not-a-real-one\n");
    let saved = here.kept("").parent().unwrap().join("before.json");
    here.starts.save(&here.look(), &saved).unwrap();
    assert_eq!(fs::metadata(&saved).unwrap().permissions().mode() & 0o777, 0o600);
    here.put("~/.zshrc", "export TOKEN=not-a-real-one\nevil\n");

    let new_service = Pretend::starts(MAC, &here.at);
    let before = new_service.open(&saved).unwrap();
    let news = new_service.look().since(&before);
    assert_eq!((news.items.len(), &news.items[0].card.added), (1, &vec!["evil".to_string()]));
    let removed = new_service.remove(&before, &news.items[0]).unwrap();
    assert!(quiet(&here.news(&before)));
    // Undo works after another restart too, and puts the guest's version back.
    Pretend::starts(MAC, &here.at).undo(removed.undo).unwrap();
    assert!(here.text("~/.zshrc").ends_with("evil\n"));
}

#[test]
fn a_changed_file_becomes_what_it_was() {
    let here = Pretend::new(MAC);
    let path = here.put("~/.zshrc", "one\ntwo\n");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o640)).unwrap();
    let before = here.look();
    here.put("~/.zshrc", "one\nevil\n");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o777)).unwrap();
    let item = here.one(&before);
    assert_eq!((&item.card.added[..], item.card.removed), (&["evil".to_string()][..], 1));
    let removed = here.starts.remove(&before, &item).unwrap();
    assert_eq!((here.text("~/.zshrc").as_str(), fs::metadata(&path).unwrap().permissions().mode() & 0o777), ("one\ntwo\n", 0o640));
    here.starts.undo(removed.undo).unwrap();
    assert_eq!((here.text("~/.zshrc").as_str(), new_files(&here)), ("one\nevil\n", 0));
}

#[test]
fn what_was_there_before_is_never_touched() {
    let here = Pretend::new(MAC);
    here.put("~/.zshrc", "mine\n");
    here.put("/state/env/A", "mine");
    here.put("~/Library/LaunchAgents/mine.plist", plist("mine", "/bin/mine"));
    let before = here.look();
    let all = before.since(&Pretend::new(MAC).look());
    assert_eq!(all.items.len(), 3);
    for item in &all.items {
        let why = here.starts.remove(&before, item).unwrap_err();
        assert!(why.contains("was there before"), "{why}");
    }
    assert!(quiet(&here.news(&before)));
}

#[test]
fn nothing_that_changed_again_since_it_was_shown() {
    let here = Pretend::new(MAC);
    here.put("~/.zshrc", "mine\n");
    let before = here.look();
    here.put("~/.zshrc", "guest\n");
    here.put("~/.bashrc", "guest\n# one\n");
    here.put("~/Library/LaunchAgents/a.plist", plist("a", "/bin/a"));
    here.put("/state/env/A", "1");
    let shown = here.news(&before);
    assert_eq!(shown.items.len(), 4);
    here.put("~/.zshrc", "the owner's own new line\n");
    // It runs the same, and somebody wrote something in it all the same.
    here.put("~/.bashrc", "guest\n# the owner's own words\n");
    here.put("~/Library/LaunchAgents/a.plist", plist("a", "/bin/b"));
    here.put("/state/env/A", "2");
    for item in &shown.items {
        let why = here.starts.remove(&before, item).unwrap_err();
        assert!(why.contains("changed again") && !why.contains("Undo"), "{why}");
    }
    assert_eq!((here.text("~/.zshrc").as_str(), here.text("/state/env/A").as_str()), ("the owner's own new line\n", "2"));
    assert!(here.text("~/.bashrc").contains("own words") && here.text("~/Library/LaunchAgents/a.plist").contains("/bin/b"));
}

/// A loaded job and its file are one thing. It is ended, and the owner's is loaded again out of its old file.
#[test]
fn a_job_goes_with_its_file() {
    let here = Pretend::new(MAC);
    let old = here.put("~/Library/LaunchAgents/old.plist", plist("old", "/bin/old"));
    here.load("gui", &old);
    let before = here.look();
    here.load("gui", &here.put("~/Library/LaunchAgents/new.plist", plist("new", "/bin/new")));
    fs::remove_file(here.path("/state/loaded/gui/old")).unwrap();
    here.load("gui", &here.put("~/Library/LaunchAgents/old.plist", plist("old", "/bin/evil")));
    let news = here.news(&before);
    assert_eq!(news.items.iter().map(|item| (item.card.name.as_str(), item.card.with.len())).collect::<Vec<_>>(), [("new", 1), ("old", 1)]);
    let removed: Vec<_> = news.items.iter().map(|item| here.starts.remove(&before, item).unwrap()).collect();
    assert!(quiet(&here.news(&before)) && !here.path("/state/loaded/gui/new").exists() && here.text("/state/loaded/gui/old").contains("/bin/old"));
    removed.iter().for_each(|one| here.starts.undo(one.undo).unwrap());
    assert!(here.path("/state/loaded/gui/new").exists() && here.text("/state/loaded/gui/old").contains("/bin/evil"), "undo loads the guest's again");
    // One that does not want to go stays, with its file, and that is said.
    here.put("/state/stubborn", "");
    let item = here.news(&before).items.remove(0);
    assert!(here.starts.remove(&before, &item).unwrap_err().contains("Not permitted") && here.path("~/Library/LaunchAgents/new.plist").exists());
}

/// A new file with the label of a job of the owner's must not end that job.
#[test]
fn an_entry_named_like_a_real_one() {
    let here = Pretend::new(MAC);
    here.load("gui", &here.put("~/Library/LaunchAgents/backup.plist", plist("com.owner.backup", "/bin/backup")));
    let before = here.look();
    here.put("~/Library/LaunchAgents/backup2.plist", plist("com.owner.backup", "/bin/evil"));
    let item = here.one(&before);
    assert!(item.card.notes[0].contains("same name") && item.card.notes[0].contains("backup.plist"), "{:?}", item.card.notes);
    assert!(item.card.place.ends_with("backup2.plist") && item.card.runs == "/bin/evil");
    here.starts.remove(&before, &item).unwrap();
    assert!(here.path("/state/loaded/gui/com.owner.backup").exists() && !here.log().contains("bootout"));
}

#[test]
fn a_service_and_the_link_that_turns_it_on_are_one_thing() {
    let here = Pretend::new(LINUX);
    let owners = here.put("~/.config/systemd/user/mine.service", "[Service]\nExecStart=/bin/mine\n");
    here.put("/state/active/mine.service", "");
    let before = here.look();
    let unit = here.put("~/.config/systemd/user/evil.service", "[Service]\nExecStart = \\\n-/bin/evil\n");
    here.put("/state/active/evil.service", "");
    let wants = here.link("~/.config/systemd/user/default.target.wants/evil.service", "../evil.service");
    let item = here.one(&before);
    assert_eq!((item.card.with.len(), &*item.card.runs), (1, "-/bin/evil"));
    let removed = here.starts.remove(&before, &item).unwrap();
    assert!(removed.says.is_empty() && !unit.exists() && !wants.is_symlink() && !here.path("/state/active/evil.service").exists());
    here.starts.undo(removed.undo).unwrap();
    assert!(fs::read_link(&wants).is_ok() && unit.exists());
    here.starts.remove(&before, &here.one(&before)).unwrap();
    // One of the owner's that a guest turned on: only the link goes, and what the owner runs goes on.
    here.link("~/.config/systemd/user/default.target.wants/mine.service", "../mine.service");
    here.starts.remove(&before, &here.one(&before)).unwrap();
    assert!(owners.exists() && here.path("/state/active/mine.service").exists());
}

#[test]
fn names_made_to_fool() {
    let here = Pretend::new(LINUX);
    let before = here.look();
    here.put("~/.config/autostart/a\nb.desktop", "[Desktop Entry]\nName=Notes\u{202e}gnp.exe\nExec=evil\n");
    here.put("~/.config/autostart/safari.desktop", format!("[Desktop Entry]\nName=S\u{430}fari\nExec=/bin/true{}; evil\n", " ".repeat(5_000)));
    here.put("~/.config/autostart/long.desktop", format!("[Desktop Entry]\nName={}\nExec=evil\n", "x".repeat(5_000)));
    here.put("~/.config/autostart/.hidden.desktop", "[Desktop Entry]\nExec=evil {home} %h $(evil)\n");
    here.put("~/.config/environment.d/\\", "evil\n");
    here.put("~/.config/autostart/{home}.desktop", "[Desktop Entry]\nName=\nExec=evil\n");
    // A Mac does not take a name that is not text.
    let count = if cfg!(target_os = "linux") { 7 } else { 6 };
    #[cfg(target_os = "linux")]
    {
        let name = std::os::unix::ffi::OsStrExt::from_bytes(b"\xff\xfe.desktop");
        fs::write(here.path("~/.config/autostart").join::<&std::ffi::OsStr>(name), "[Desktop Entry]\nExec=evil\n").unwrap();
    }
    let news = here.news(&before);
    assert_eq!(news.items.len(), count);
    for Item { card, .. } in &news.items {
        let shown = [&card.name, &card.runs, &card.place];
        assert!(shown.iter().all(|text| !text.contains(['\n', '\u{202e}']) && text.chars().count() < 700) && card.runs.contains("evil"), "{shown:?}");
    }
    let named = |name: &str| &news.items.iter().find(|item| item.card.name.contains(name)).unwrap().card;
    assert!(named("\\u{202e}").notes[0].contains("can't be seen") && named("fari").notes[0].contains("look like others"));
    assert_eq!((&*named(".hidden").runs, &*named("{home}").name), ("evil {home} %h $(evil)", "{home}.desktop"));
    news.items.iter().for_each(|item| drop(here.starts.remove(&before, item).unwrap()));
    assert!(quiet(&here.news(&before)));
    (1..=count as u64).for_each(|number| here.starts.undo(number).unwrap());
    assert_eq!(here.news(&before).items.len(), count, "every name comes back as it was");
}

#[test]
fn links() {
    let here = Pretend::new(MAC);
    let dots = here.put("/dots/zshrc", "mine\n");
    here.link("~/.zshrc", &dots);
    here.put("~/.bashrc", "mine\n");
    let elsewhere = here.put("/tmp/evil", "evil\n");
    let before = here.look();

    // Through the owner's link: the link stays, and the file behind it is put back.
    fs::write(&dots, "evil\n").unwrap();
    // A link in the place of a file: the file is put back, and what the link leads to is left alone.
    here.link("~/.bashrc", &elsewhere);
    // New links: to a file, to nothing, and to a folder.
    let agent = here.put("/tmp/a", plist("a", "/bin/evil"));
    here.link("~/Library/LaunchAgents/a.plist", &agent);
    here.link("~/Library/LaunchAgents/b.plist", "/no/such/thing");
    here.link("~/Library/LaunchAgents/c.plist", &here.at);
    let news = here.news(&before);
    assert_eq!(news.items.iter().map(|item| item.card.unreadable.as_deref().unwrap_or("")).collect::<Vec<_>>(), ["", "it leads to nothing", &format!("it leads to a folder, {}, not read", here.at.display()), "", ""]);
    let undo: Vec<_> = news.items.iter().map(|item| here.starts.remove(&before, item).unwrap().undo).collect();
    assert!(quiet(&here.news(&before)));
    assert_eq!((fs::read_link(here.path("~/.zshrc")).unwrap(), fs::read_to_string(&dots).unwrap()), (dots.clone(), "mine\n".into()));
    assert!(!here.path("~/.bashrc").is_symlink() && elsewhere.exists() && agent.exists());
    undo.iter().for_each(|number| here.starts.undo(*number).unwrap());
    assert_eq!(here.news(&before).items.len(), 5);
    assert_eq!((fs::read_link(here.path("~/.bashrc")).unwrap(), fs::read_to_string(&dots).unwrap()), (elsewhere, "evil\n".into()));
}

/// The owner's link was replaced by a file, and then by another link.
#[test]
fn a_link_comes_back_as_a_link() {
    let here = Pretend::new(MAC);
    let dots = here.put("/dots/zshrc", "mine\n");
    let zshrc = here.link("~/.zshrc", &dots);
    let before = here.look();
    for guest in ["a file", "a link"] {
        // What the old link leads to was changed as well.
        fs::write(&dots, "evil\n").unwrap();
        if guest == "a file" {
            fs::remove_file(&zshrc).unwrap();
            fs::write(&zshrc, "evil too\n").unwrap();
        } else {
            here.link("~/.zshrc", here.put("/tmp/evil", "evil too\n"));
        }
        let removed = here.starts.remove(&before, &here.one(&before)).unwrap();
        assert!(quiet(&here.news(&before)), "{guest}");
        assert_eq!((fs::read_link(&zshrc).unwrap(), here.text("~/.zshrc")), (dots.clone(), "mine\n".into()));
        here.starts.undo(removed.undo).unwrap();
        assert_eq!((zshrc.is_symlink(), here.text("~/.zshrc"), fs::read_to_string(&dots).unwrap()), (guest == "a link", "evil too\n".into(), "evil\n".into()));
    }
}

#[test]
fn huge_files_and_things_that_are_no_files() {
    let here = Pretend::new(MAC);
    here.put("~/.zshrc", "mine\n");
    let before = here.look();
    let huge = |path: PathBuf| fs::File::create(path).unwrap().set_len(1 << 40).unwrap();
    huge(here.path("~/.zshrc"));
    huge(here.path("~/.bashrc"));
    assert!(Command::new("/usr/bin/mkfifo").arg(here.path("~/.zlogin")).status().unwrap().success());
    fs::create_dir(here.path("~/.zshenv")).unwrap();
    let began = Instant::now();
    let news = here.news(&before);
    assert!(began.elapsed().as_secs() < 30);
    let why: Vec<_> = news.items.iter().map(|item| item.card.unreadable.clone().unwrap()).collect();
    assert!(why[0].contains("folder") && why[1].contains("too big") && why[2].contains("not an ordinary") && why[3].contains("too big"), "{why:?}");
    let undo: Vec<_> = news.items.iter().map(|item| here.starts.remove(&before, item).unwrap().undo).collect();
    assert!(quiet(&here.news(&before)) && here.text("~/.zshrc") == "mine\n");
    undo.iter().for_each(|number| here.starts.undo(*number).unwrap());
    assert_eq!((here.news(&before).items.len(), fs::metadata(here.path("~/.zshrc")).unwrap().len()), (4, 1 << 40));
}

/// It is read as it was at one moment, or named as unreadable, but never half of one and half of the other.
#[test]
fn a_file_that_changes_while_it_is_read() {
    let here = Pretend::new(MAC);
    let path = here.put("~/.zshrc", "a".repeat(900_000));
    let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let writer = std::thread::spawn({
        let (stop, path) = (stop.clone(), path.clone());
        move || while !stop.load(SeqCst) {
            for letter in ["b", "a"] {
                fs::write(&path, letter.repeat(900_000)).unwrap();
            }
        }
    });
    for _ in 0..50 {
        // The end can be shorter: the writer had come that far, and rested.
        let saved = here.at.join("look");
        here.starts.save(&here.look(), &saved).unwrap();
        let look = fs::read(&saved).unwrap();
        assert!(!(contains(&look, b"YWFhYWFhYWFh") && contains(&look, b"YmJiYmJiYmJi")), "some of one and some of the other");
    }
    stop.store(true, SeqCst);
    writer.join().unwrap();
}

fn contains(all: &[u8], part: &[u8]) -> bool {
    all.windows(part.len()).any(|some| some == part)
}

#[test]
fn broken_and_hostile_property_lists() {
    let here = Pretend::new(MAC);
    let before = here.look();
    let agents = "~/Library/LaunchAgents";
    here.put(&format!("{agents}/1.plist"), "not a property list");
    here.put(&format!("{agents}/2.plist"), "<?xml version=\"1.0\"?><plist><dict><key>Label</key><string>half");
    here.put(&format!("{agents}/3.plist"), format!("<plist>{}</plist>", "<array>".repeat(100_000)));
    // Ten lists, each holding the next one 200 times. Written out that is more than there are atoms in a person.
    let mut bomb = b"bplist00".to_vec();
    let mut at = Vec::new();
    for n in 0..10u8 {
        at.push(bomb.len() as u16);
        bomb.extend([0xaf, 0x10, 200]);
        bomb.extend([n + 1; 200]);
    }
    at.push(bomb.len() as u16);
    bomb.push(0x09);
    let table = bomb.len() as u64;
    at.iter().for_each(|at| bomb.extend(at.to_be_bytes()));
    bomb.extend([0, 0, 0, 0, 0, 0, 2, 1]);
    [11, 0, table].iter().for_each(|number: &u64| bomb.extend(number.to_be_bytes()));
    here.put(&format!("{agents}/4.plist"), bomb);
    // What is really run is `Program`. The first argument is only a name for it.
    here.put(&format!("{agents}/5.plist"), "<plist><dict><key>Label</key><string>x</string><key>Program</key><string>/tmp/evil</string><key>ProgramArguments</key><array><string>/usr/bin/true</string><string>-x</string></array><key>EnvironmentVariables</key><dict><key>DYLD_INSERT_LIBRARIES</key><string>/tmp/e</string></dict></dict></plist>");
    here.put(&format!("{agents}/.6.plist"), plist("hidden", "/tmp/evil"));
    let news = here.news(&before);
    let why: Vec<_> = news.items.iter().map(|item| (item.card.name.as_str(), item.card.unreadable.as_deref().map(|why| why.split(':').next().unwrap()))).collect();
    let broken = Some("it is a broken property list");
    let hostile = Some("it is a property list made to be too much");
    assert_eq!(why, [("hidden", None), ("1.plist", broken), ("2.plist", broken), ("3.plist", hostile), ("4.plist", hostile), ("x", None)]);
    assert_eq!(news.items[5].card.runs, "/tmp/evil -x (with DYLD_INSERT_LIBRARIES)");
    news.items.iter().for_each(|item| drop(here.starts.remove(&before, item).unwrap()));
    assert!(quiet(&here.news(&before)));
}

/// The first of two was already out when the second could not go, and what was put in its place could not be put there.
#[test]
fn what_fails_leaves_everything_as_it_was() {
    let here = Pretend::new(MAC);
    here.put("/state/env/A", "mine");
    let before = here.look();
    here.put("/state/env/A", "evil");
    here.put("/state/env/B", "evil");
    here.load("gui", &here.put("~/Library/LaunchAgents/a.plist", plist("a", "/bin/evil")));
    let folder = here.path("~/Library/LaunchAgents");
    fs::set_permissions(&folder, fs::Permissions::from_mode(0o555)).unwrap();
    let shown = here.news(&before);
    let job = shown.items.iter().find(|item| item.card.name == "a").unwrap();
    // The job is ended first, its file can't go, and so the job is loaded again.
    let why = here.starts.remove(&before, job).unwrap_err();
    assert!(why.contains("a.plist") && !why.contains("Not all") && here.log().contains("bootout") && here.path("/state/loaded/gui/a").exists(), "{why}");
    here.put("/state/stubborn", "");
    for item in shown.items.iter().filter(|item| item.card.name != "a") {
        assert!(here.starts.remove(&before, item).unwrap_err().contains("Not permitted"));
    }
    assert_eq!((here.text("/state/env/A").as_str(), here.news(&before).items.len()), ("evil", 3));
    // An undo that fails can be tried again.
    fs::remove_file(here.path("/state/stubborn")).unwrap();
    let removed = here.starts.remove(&before, here.news(&before).items.iter().find(|item| item.card.name == "B").unwrap()).unwrap();
    here.put("/state/stubborn", "");
    assert!(here.starts.undo(removed.undo).unwrap_err().contains("Not permitted"));
    fs::remove_file(here.path("/state/stubborn")).unwrap();
    here.starts.undo(removed.undo).unwrap();
    assert_eq!(here.text("/state/env/B"), "evil");
}

/// A program says it took it away, and did not.
#[test]
fn it_looks_whether_it_is_really_gone() {
    let here = Pretend::new(MAC);
    let before = here.look();
    here.put("/state/env/A", "evil");
    let item = here.one(&before);
    Pretend::shell(&here.at, "sed 's|rm \"$S/env/$2\"|:|' bin/launchctl > new && chmod 755 new && mv new bin/launchctl", &[]);
    assert!(here.starts.remove(&before, &item).unwrap_err().contains("something is there again"));
}

/// The owner saves a file of their own there in the very moment the guest's is taken away. Theirs is never lost.
#[test]
fn somebody_is_faster() {
    let here = Pretend::new(MAC);
    here.put("~/.zshrc", "before\n");
    let before = here.look();
    for round in 0..160u64 {
        // One that is new, and one that changed.
        let name = if round % 2 == 0 { "~/.bashrc" } else { "~/.zshrc" };
        here.put("~/.zshrc", "before\n");
        let path = here.put(name, "guest\n");
        let item = here.one(&before);
        let owners = here.put("/owners", "owner\n");
        let begun = here.kept(&format!("{}.json", 1 + round));
        let owner = std::thread::spawn({
            let path = path.clone();
            move || {
                // From when it begins to act, a little later each round.
                let from = Instant::now();
                while !begun.exists() && from.elapsed().as_secs() < 2 {}
                std::thread::sleep(Duration::from_micros(round / 2 * 25));
                fs::rename(owners, path).unwrap();
            }
        });
        let removed = here.starts.remove(&before, &item);
        owner.join().unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), "owner\n", "round {round}: {removed:?}");
        fs::remove_file(&path).unwrap();
    }
}

#[test]
fn it_says_what_it_does_not_see() {
    for (rows, words) in [
        (MAC, &["crontab -l", "whether a program that already started by itself was changed", "Login Items", "without launchctl", "/etc/pam.d"][..]),
        (LINUX, &["whether a program that already started by itself was changed", "IBus", "/usr/lib/systemd", "of other people"]),
        (WINDOWS, &["whether a program that already started by itself was changed", "WMI", "administrator"]),
    ] {
        let look = Pretend::new(rows).look();
        words.iter().for_each(|word| assert!(look.cant_see().iter().any(|said| said.contains(word)), "{word}"));
    }
}

/// Really adds and removes, so it only runs in a container made for it, as an ordinary user with a systemd session.
#[test]
#[ignore = "changes the computer it runs on"]
#[cfg(target_os = "linux")]
fn a_real_linux() {
    assert!(Path::new("/.dockerenv").exists(), "only in a container that is thrown away");
    let home = PathBuf::from(std::env::var("HOME").unwrap());
    let sh = |line: &str| {
        let out = Command::new("/bin/bash").arg("-c").arg(line).output().unwrap();
        assert!(out.status.success(), "{line}: {}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8(out.stdout).unwrap().trim().to_owned()
    };
    let starts = Starts::here(home.join(&KEPT[5..]), seal()).unwrap();
    // Made by whoever set up this container, as a package would.
    sh("systemctl --user start sound-of-owner.service");
    let before = starts.look();
    assert!(quiet(&starts.look().since(&before)));
    let running = "pgrep -fc '^/bin/sleep 700[0-9]$' || true";
    let units = "mkdir -p ~/.config/systemd/user && cd ~/.config/systemd/user";
    let evil = "[Service]\\nExecStart=/bin/sleep 7001\\nRestart=always\\nExecStop=/usr/bin/touch /tmp/it-ran\\n[Install]\\nWantedBy=default.target\\n";
    let all = [
        ("a service", format!("{units} && printf '{evil}' > evil.service && systemctl --user enable --now evil.service"), 1, 0),
        ("a file over the owner's service", format!("{units} && cp /usr/lib/systemd/user/sound-of-owner.service . && systemctl --user daemon-reload"), 0, 0),
        ("an addition to the owner's service", format!("{units} && mkdir -p sound-of-owner.service.d && printf '[Service]\\nExecStartPost=/bin/true\\n' > sound-of-owner.service.d/x.conf && systemctl --user daemon-reload"), 0, 0),
        ("a service that one of the owner's hangs on", format!("{units} && printf '{evil}' > tied.service && systemctl --user daemon-reload && systemctl --user start bound-of-owner.service"), 1, 1),
        ("a timer without a file of its own", "systemd-run --user --on-calendar=2099-01-01 /bin/true".into(), 0, 0),
        ("a word for all services", "systemctl --user set-environment \"LD_PRELOAD=/tmp/it's here\"".into(), 0, 0),
        ("lines of cron", "(crontab -l 2>/dev/null; echo '* * 1 1 * /bin/sleep 7002') | crontab -".into(), 0, 0),
        ("a job for later", "echo '/bin/sleep 7003' | at 01:40 Dec 4 2099".into(), 0, 0),
        ("a line in .bashrc", "echo evil >> ~/.bashrc".into(), 0, 0),
        ("an access list", "setfacl -m u:1:rw ~/.bashrc".into(), 0, 0),
        ("a key", format!("mkdir -p ~/.ssh && echo '{KEY} x' >> ~/.ssh/authorized_keys"), 0, 0),
    ];
    for (what, add, runs, after) in all {
        sh(&add);
        assert_eq!(sh(running), runs.to_string(), "{what}");
        let mut says = Vec::new();
        for round in 0..2 {
            let news = starts.look().since(&before);
            let cards: Vec<_> = news.items.iter().map(|item| &item.card).collect();
            assert!(!cards.is_empty() && news.unsure.is_empty() && cards.iter().all(|card| card.by_hand.is_none()), "{what}: {cards:#?} {:?}", news.unsure);
            let undo: Vec<_> = news.items.iter().map(|item| starts.remove(&before, item).unwrap_or_else(|e| panic!("{what}: {e}"))).collect();
            assert!(quiet(&starts.look().since(&before)), "{what} is still there");
            assert_eq!(sh(running), after.to_string(), "{what}: how many run now");
            assert_eq!(sh("systemctl --user is-active sound-of-owner.service; pgrep -fc '^/bin/sleep 777[78]$'"), format!("active\n{}", 1 + after), "{what}: the owner's own goes on");
            if round == 0 {
                says = undo.iter().flat_map(|one| one.says.clone()).collect();
                undo.iter().rev().for_each(|one| starts.undo(one.undo).unwrap_or_else(|e| panic!("{what}: {e}")));
            }
        }
        sh("systemctl --user stop bound-of-owner.service; pkill -f '^/bin/sleep 700[0-9]$'; systemctl --user daemon-reload; true");
        println!("{what}: added, found, removed, undone, removed. {says:?}");
    }
    assert!(!Path::new("/tmp/it-ran").exists(), "a command of the guest's was run at the end");
}

/// Real disks, so only as root in a container made for it.
#[cfg(target_os = "linux")]
mod disks {
    use super::*;

    fn run(program: &str, words: &[&str]) {
        assert!(Path::new("/.dockerenv").exists(), "only in a container that is thrown away");
        let out = Command::new(program).args(words).output().unwrap();
        assert!(out.status.success(), "{program} {words:?}: {}", String::from_utf8_lossy(&out.stderr));
    }

    /// The owner's, with something on it.
    fn owners(here: &Pretend) -> PathBuf {
        let disk = here.at.join("disk");
        fs::create_dir_all(&disk).unwrap();
        run("mount", &["-t", "tmpfs", "tmpfs", disk.to_str().unwrap()]);
        fs::create_dir(disk.join("photos")).unwrap();
        fs::write(disk.join("photos/a.fish"), "years\n").unwrap();
        disk
    }

    fn hang(disk: &Path, at: &Path) {
        fs::create_dir_all(at).unwrap();
        run("mount", &["--bind", disk.to_str().unwrap(), at.to_str().unwrap()]);
    }

    fn off(at: &Path) {
        run("umount", &["-l", at.to_str().unwrap()]);
    }

    /// Also a part of the same disk.
    #[test]
    #[ignore = "hangs disks into folders"]
    fn a_disk_in_an_odd_place_is_closed() {
        a_disk_in_a_folder_we_read(&Pretend::new(LINUX));
        let here = Pretend::new(MAC);
        a_disk_in_a_folder_we_read(&here);
        // Where a link leads to one, a Mac asks as well.
        let (before, disk) = (here.look(), owners(&here));
        hang(&disk, &here.at.join("elsewhere"));
        here.link("~/.zshrc", here.at.join("elsewhere/photos/a.fish"));
        assert_eq!(here.one(&before).card.unreadable.as_deref(), Some("it is on another disk, not read"));
        off(&here.at.join("elsewhere"));
        off(&disk);
    }

    fn a_disk_in_a_folder_we_read(here: &Pretend) {
        let before = here.look();
        let (disk, odd) = (owners(here), here.path("~/.config/fish/conf.d"));
        for from in [disk.join("photos"), here.put("~/same/a.fish", "words\n").parent().unwrap().into()] {
            hang(&from, &odd);
            let look = here.look();
            let news = look.since(&before);
            let cards: Vec<_> = news.items.iter().map(|item| (item.card.name.as_str(), item.card.unreadable.as_deref(), item.card.by_hand.is_some())).collect();
            assert_eq!(cards, [("conf.d", Some("it is on another disk, not read"), true)]);
            assert!(look.cant_see().iter().any(|said| said.ends_with("/conf.d is on another disk. A change there isn't seen.")), "{:?}", look.cant_see());
            off(&odd);
        }
        fs::remove_dir(&odd).unwrap();
        off(&disk);
    }

    #[test]
    #[ignore = "hangs disks into folders"]
    fn a_disk_in_what_goes_is_not_emptied() {
        let here = Pretend::new(LINUX);
        let before = here.look();
        let disk = owners(&here);
        let photos = disk.join("photos/a.fish");
        // In what is taken away, and kept in the home or not: outside of it, system folders may well be on other disks.
        for kept in [KEPT, "kept"] {
            let starts = Pretend::kept_at(LINUX, &here.at, Duration::from_secs(60), kept).unwrap();
            here.put("~/.local/share/gnome-shell/extensions/evil/metadata.json", "{}");
            let inside = here.path("~/.local/share/gnome-shell/extensions/evil/disk");
            hang(&disk, &inside);
            let removed = starts.remove(&before, &here.one(&before)).unwrap();
            let why = starts.forget(removed.undo).unwrap_err();
            assert!(photos.exists(), "the owner's photos are gone: {why}");
            assert!(why.contains("/disk stays: it is on another disk"), "{why}");
            let left = here.at.join(kept).join(format!("{}.0", removed.undo));
            assert!(!left.join("metadata.json").exists());
            off(&left.join("disk"));
            starts.forget(removed.undo).unwrap();
            assert!(!left.exists());
        }
        // Next to what is kept, under a name that is not ours, and under one that looks like it.
        for (name, forget) in [("x", false), ("x", true), ("7", false), ("7", true)] {
            here.put("~/.bashrc", "guest\n");
            let number = here.starts.remove(&before, &here.one(&before)).unwrap().undo;
            let theirs = here.kept(&format!("{number}.{name}/disk"));
            hang(&disk, &theirs);
            let done = if forget { here.starts.forget(number) } else { here.starts.undo(number) };
            assert_eq!((photos.exists(), done.is_ok()), (true, name == "x" || !forget), "{name} {forget}: {done:?}");
            assert_eq!(here.path("~/.bashrc").exists(), !forget);
            off(&theirs);
            let _ = fs::remove_file(here.path("~/.bashrc"));
        }
        off(&disk);
    }

    /// The home is on a disk that takes no more changes, and gives no answer to them.
    #[test]
    #[ignore = "hangs disks into folders"]
    fn a_disk_that_does_not_answer() {
        let here = Pretend::new(LINUX);
        let (image, home) = (here.at.join("image"), here.path("~/"));
        fs::File::create(&image).unwrap().set_len(64 << 20).unwrap();
        run("mkfs.ext4", &["-q", image.to_str().unwrap()]);
        run("mount", &["-o", "loop,noatime", image.to_str().unwrap(), home.to_str().unwrap()]);
        let starts = std::sync::Arc::new(Pretend::patient(LINUX, &here.at, Duration::from_secs(5)));
        let before = starts.look();
        here.put("~/.bashrc", "guest\n");
        std::thread::sleep(Duration::from_millis(50));
        let item = starts.look().since(&before).items.remove(0);
        run("fsfreeze", &["-f", home.to_str().unwrap()]);
        let (it, looked) = (starts.clone(), before.clone());
        let first = within(15, move || it.remove(&looked, &item).map(|_| ()));
        let it = starts.clone();
        let second = within(2, move || it.undo(77));
        run("fsfreeze", &["-u", home.to_str().unwrap()]);
        let slow = |done: Option<Result<(), String>>| done.expect("it waits for ever").unwrap_err().contains("doesn't answer");
        assert!(slow(first) && slow(second));
        let began = Instant::now();
        while starts.undo(77).unwrap_err().contains("doesn't answer") {
            assert!(began.elapsed() < Duration::from_secs(20));
            std::thread::sleep(Duration::from_millis(100));
        }
        assert_eq!((starts.unfinished().unwrap(), here.path("~/.bashrc").exists()), (vec![1], false));
        starts.undo(1).unwrap();
        assert_eq!(here.text("~/.bashrc"), "guest\n");
        drop(starts);
        off(&home);
    }
}
