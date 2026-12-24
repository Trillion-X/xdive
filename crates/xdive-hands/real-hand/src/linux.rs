//! polkit, through `pkexec`: the one action every desktop has that shows words of ours and needs
//! nothing installed. It runs `/bin/true`, as the owner and not as root, so the yes gives no program anything.

use crate::{Answer, Ask, PATIENCE};
use std::env;
use std::io::{self, pipe, Read};
use std::process::{Command, Stdio};
use std::sync::mpsc::channel;
use std::thread;
use std::time::{Duration, Instant};
use Answer::{Approved, NoWay, Refused};

const PKEXEC: &str = "/usr/bin/pkexec";
/// Groups whose members are administrators, by distribution.
const ADMINS: [&str; 3] = ["sudo", "wheel", "admin"];
/// Nobody reads the box and types a password faster. The time our own checks took is added, for a slow computer.
const TOO_FAST: Duration = Duration::from_secs(1);

pub fn ask(ask: &Ask) -> Answer {
    let since = Instant::now();
    owner().and_then(|name| show(&name, ask.words, TOO_FAST + since.elapsed())).unwrap_or_else(|why| NoWay(why.into()))
}

/// The owner's account, or whatever would let the box say yes without them, or say something else than our words.
fn owner() -> Result<String, &'static str> {
    let version = said(PKEXEC, &["--version"]).unwrap_or_default();
    let version = version.rsplit(' ').next().and_then(|number| number.split('.').next()?.parse().ok()).unwrap_or(0);
    // Older ones show only the program's name. They count 0.105 to 0.120, then 121.
    if version < 123 {
        return Err("This computer has no password box that can show what you say yes to.");
    }
    // polkit's Georgian text has a typing mistake where our words belong ("cmdlne_short" in its po/ka.po, still there in
    // 128). This can go once every version we take has it right.
    let georgian = |one: &str| one.split(['_', '.', '@']).next() == Some("ka");
    let language = |name| env::var(name).is_ok_and(|all| all.split(':').any(georgian));
    if ["LANGUAGE", "LC_ALL", "LC_MESSAGES", "LANG"].into_iter().any(language) {
        return Err("In Georgian, this computer's password box doesn't show what you say yes to.");
    }
    let name = said("/usr/bin/id", &["-un"]).ok_or("This computer doesn't say who you are.")?;
    // Any administrator's password counts, not only the owner's. With no administrator, it is root's.
    let groups = run("/usr/bin/getent", &[&["group"], &ADMINS[..]].concat()).map(|(_, text)| text).unwrap_or_default();
    let members = groups.lines().filter_map(|group| group.rsplit(':').next()).flat_map(|all| all.split(','));
    let admins: Vec<_> = members.filter(|one| !one.is_empty()).collect();
    if admins.is_empty() || admins.iter().any(|admin| *admin != name) {
        return Err("This computer may ask for somebody else's password.");
    }
    // The program that checks passwords for everything else. It answers only about whoever runs it. 7: no password is wrong.
    match run("/usr/sbin/unix_chkpwd", &[&name, "nullok"]) {
        Some((Some(7), _)) => {}
        Some((Some(0), _)) => return Err("Your account has no password, so anybody could say yes."),
        _ => return Err("This computer doesn't say whether your account has a password."),
    }
    asks_every_time().map(|()| name)
}

/// A rule here can say yes without a password, or keep the yes for a while. Then whatever xDive starts could run as root.
fn asks_every_time() -> Result<(), &'static str> {
    let me = std::process::id().to_string();
    match run("/usr/bin/pkcheck", &["--action-id", "org.freedesktop.policykit.exec", "--process", &me]) {
        Some((Some(2), text)) if !text.contains("retains_authorization_after_challenge") => Ok(()),
        Some((Some(0 | 2), _)) => Err("This computer is set to say yes without a password, or to remember a yes."),
        _ => Err("This computer doesn't let you approve things with a password."),
    }
}

fn show(name: &str, words: &str, too_fast: Duration) -> Result<Answer, &'static str> {
    let asked = Instant::now();
    // Without its own agent, or it would ask in a terminal.
    let (code, text) = match wait(PKEXEC, &["--disable-internal-agent", "--user", name, "/bin/true", words], PATIENCE) {
        Ok(Some(end)) => end,
        Ok(None) => return Ok(Refused("Nobody answered.".into())),
        Err(e) => return Ok(NoWay(format!("The password box did not open: {e}"))),
    };
    Ok(match code {
        // `asks_every_time` can't see a rule that looks at who runs what. These two can.
        Some(0) if asked.elapsed() < too_fast => return Err("This computer said yes before anybody could answer."),
        Some(0) => asks_every_time().map(|()| Approved)?,
        Some(126) => Refused("The box was closed, or couldn't open. Try again.".into()),
        None => Refused("Something ended the box.".into()),
        _ if text.contains("No authentication agent found") => return Err("This desktop has no password box."),
        _ if text.contains("Not authorized") => Refused("The password was wrong, or another box was open.".into()),
        _ => NoWay(format!("The computer didn't let this through: {}", text.trim())),
    })
}

/// How a program ended and what it said, or None when it took longer than `most`. Its environment is empty, so nothing in
/// ours can lead it elsewhere.
fn wait(program: &str, args: &[&str], most: Duration) -> io::Result<Option<(Option<i32>, String)>> {
    let (mut says, to) = pipe()?;
    let mut child = Command::new(program).args(args).env_clear().stdin(Stdio::null()).stdout(to.try_clone()?).stderr(to).spawn()?;
    let (done, over) = channel();
    thread::spawn(move || {
        let mut text = Vec::new();
        let _ = says.read_to_end(&mut text);
        let _ = done.send(String::from_utf8_lossy(&text).into_owned());
    });
    let text = over.recv_timeout(most).ok();
    if text.is_none() {
        let _ = child.kill();
    }
    let code = child.wait()?.code();
    Ok(text.map(|text| (code, text)))
}

fn run(program: &str, args: &[&str]) -> Option<(Option<i32>, String)> {
    wait(program, args, Duration::from_secs(10)).ok()?
}

fn said(program: &str, args: &[&str]) -> Option<String> {
    run(program, args).filter(|(code, _)| *code == Some(0)).map(|(_, text)| text.trim().to_string())
}
