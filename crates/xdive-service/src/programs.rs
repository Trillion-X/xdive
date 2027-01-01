//! What this computer tells about the program that holds a connection, and about the ones it runs inside.

use std::collections::HashMap;

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Program {
    pub pid: u32,
    /// What it was started as, and what its file is called. Claude Code is started as "claude" and its file is "2.1.332".
    pub names: [String; 2],
    /// The app it is in: "/Applications/T3 Code (Nightly).app".
    pub app: Option<String>,
    /// Only the words asked for. People keep passwords in there too, and none of that is kept.
    pub says: HashMap<String, String>,
}

/// A chat in a terminal in an app is under ten deep.
const DEEPEST: usize = 16;

/// The program itself, then the one that started it, and so on up. A program of somebody else has no names and says nothing.
pub fn family(pid: u32, words: &[&str]) -> Vec<Program> {
    let mut next = Some(pid);
    let one = || {
        let pid = next.filter(|pid| *pid > 1)?;
        next = system::parent(pid);
        next?;
        Some(read(pid, &system::started_with(pid).unwrap_or_default(), words))
    };
    std::iter::from_fn(one).take(DEEPEST).collect()
}

pub use system::{at_the_other_end, file, folder, parent, started_at};

/// Is this the person's own app? It started this service, or lies beside it in the same app. Nobody else speaks for the person,
/// whatever they call themselves. Where a computer doesn't say who calls, this can't be asked.
pub fn is_owner_app(caller: Option<u32>) -> bool {
    if !(cfg!(target_os = "macos") || cfg!(target_os = "linux")) {
        return false;
    }
    let beside = || Some(std::env::current_exe().ok()?.canonicalize().ok()?.parent()?.join("xdive"));
    caller.is_some_and(|pid| {
        pid == std::process::id() || pid == std::os::unix::process::parent_id() || system::file(pid).is_some_and(|file| Some(file) == beside())
    })
}

/// Does this program only run others? This computer keeps the list.
pub fn is_shell(program: &Program) -> bool {
    std::fs::read_to_string("/etc/shells").is_ok_and(|shells| shells.lines().any(|shell| shell.starts_with('/') && shell.rsplit('/').next() == Some(program.names[1].as_str())))
}

/// Takes apart what a program was started with: how many words, its file, those words, then its environment.
fn read(pid: u32, raw: &[u8], words: &[&str]) -> Program {
    let (count, rest) = raw.split_at(raw.len().min(4));
    let count = count.try_into().map_or(0, u32::from_ne_bytes) as usize;
    let mut parts = rest.split(|byte| *byte == 0).map(String::from_utf8_lossy);
    let file = parts.next().unwrap_or_default().into_owned();
    let mut parts = parts.skip_while(|part| part.is_empty());
    let started_as = parts.next().unwrap_or_default().into_owned();
    let environment = parts.skip(count.saturating_sub(1));
    let says = environment.filter_map(|part| {
        let (word, value) = part.split_once('=')?;
        (words.contains(&word) && !value.is_empty()).then(|| (word.to_string(), value.to_string()))
    });
    let last = |path: &str| path.rsplit('/').next().unwrap_or(path).to_string();
    let app = file.split_once(".app/").map(|(app, _)| format!("{app}.app"));
    Program { pid, names: [last(&started_as), last(&file)], app, says: says.collect() }
}

#[cfg(target_os = "macos")]
mod system {
    use std::os::fd::AsRawFd;
    use std::os::unix::net::UnixStream;
    use std::ptr::null_mut;

    /// The program that called.
    pub fn at_the_other_end(stream: &UnixStream) -> Option<u32> {
        let mut pid = 0i32;
        let mut size = 4;
        // Safe: it writes the four bytes there are.
        let got = unsafe { libc::getsockopt(stream.as_raw_fd(), libc::SOL_LOCAL, libc::LOCAL_PEERPID, (&mut pid as *mut i32).cast(), &mut size) };
        (got == 0).then(|| u32::try_from(pid).ok()).flatten()
    }

    fn info<const BYTES: usize>(pid: u32, which: i32) -> Option<[u8; BYTES]> {
        let mut into = [0u8; BYTES];
        // Safe: it writes at most as many bytes as there are.
        let got = unsafe { libc::proc_pidinfo(pid as i32, which, 0, into.as_mut_ptr().cast(), BYTES as i32) };
        (got == BYTES as i32).then_some(into)
    }

    /// From `struct proc_bsdshortinfo` in sys/proc_info.h. A Mac tells the short one of anybody's program, and the
    /// `login` between a terminal and its shell is not the person's own.
    pub fn parent(pid: u32) -> Option<u32> {
        let info = info::<64>(pid, 13)?;
        Some(u32::from_ne_bytes(info[4..8].try_into().ok()?))
    }

    /// When it started, in ms since 1970, from `struct proc_bsdinfo`.
    pub fn started_at(pid: u32) -> Option<i64> {
        let info = info::<136>(pid, 3)?;
        let number = |at: usize| Some(i64::from_ne_bytes(info[at..at + 8].try_into().ok()?));
        Some(number(120)? * 1_000 + number(128)? / 1_000)
    }

    /// From `struct proc_vnodepathinfo`: the path comes after what the Mac knows about the folder.
    pub fn folder(pid: u32) -> Option<String> {
        let info = info::<2352>(pid, 9)?;
        let path = info[152..1176].split(|byte| *byte == 0).next()?;
        String::from_utf8(path.to_vec()).ok().filter(|path| !path.is_empty())
    }

    /// The file it runs from. The Mac says it, not the program.
    pub fn file(pid: u32) -> Option<std::path::PathBuf> {
        let mut into = [0u8; 4096];
        // Safe: it writes at most as many bytes as there are, and says how many.
        let got = unsafe { libc::proc_pidpath(pid as i32, into.as_mut_ptr().cast(), into.len() as u32) };
        let path = into.get(..usize::try_from(got).ok()?).filter(|path| !path.is_empty())?;
        Some(std::path::PathBuf::from(String::from_utf8(path.to_vec()).ok()?))
    }

    pub fn started_with(pid: u32) -> Option<Vec<u8>> {
        let mut which = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid as i32];
        let mut size = 0usize;
        // Safe: with no place to write, it only says how much there is.
        if unsafe { libc::sysctl(which.as_mut_ptr(), 3, null_mut(), &mut size, null_mut(), 0) } != 0 {
            return None;
        }
        let mut into = vec![0u8; size];
        // Safe: it writes at most `size` bytes and says how many.
        if unsafe { libc::sysctl(which.as_mut_ptr(), 3, into.as_mut_ptr().cast(), &mut size, null_mut(), 0) } != 0 {
            return None;
        }
        into.truncate(size);
        Some(into)
    }
}

#[cfg(not(target_os = "macos"))]
mod system {
    #[cfg(target_os = "linux")]
    pub fn at_the_other_end(stream: &std::os::unix::net::UnixStream) -> Option<u32> {
        use std::os::fd::AsRawFd;
        let mut cred = libc::ucred { pid: 0, uid: 0, gid: 0 };
        let mut size = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
        let got = unsafe {
            libc::getsockopt(
                stream.as_raw_fd(),
                libc::SOL_SOCKET,
                libc::SO_PEERCRED,
                (&mut cred as *mut libc::ucred).cast(),
                &mut size,
            )
        };
        (got == 0 && cred.pid > 0).then(|| cred.pid as u32)
    }

    #[cfg(not(target_os = "linux"))]
    pub fn at_the_other_end(_: &std::os::unix::net::UnixStream) -> Option<u32> {
        None
    }

    pub fn parent(_: u32) -> Option<u32> {
        None
    }

    pub fn started_at(_: u32) -> Option<i64> {
        None
    }

    pub fn folder(_: u32) -> Option<String> {
        None
    }

    pub fn file(_: u32) -> Option<std::path::PathBuf> {
        None
    }

    pub fn started_with(_: u32) -> Option<Vec<u8>> {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_program_says_only_what_it_was_asked() {
        let mut raw = 3u32.to_ne_bytes().to_vec();
        raw.extend(b"/Applications/T3 Code (Nightly).app/Contents/Resources/claude/versions/2.1.332\0\0\0\0\0");
        raw.extend(b"claude\0--resume\0CHAT=not-this\0CHAT=thread-1\0PASSWORD=secret\0EMPTY=\0\0rest");
        let program = read(7, &raw, &["CHAT", "EMPTY"]);
        assert_eq!(program.names, ["claude", "2.1.332"]);
        assert_eq!(program.app.as_deref(), Some("/Applications/T3 Code (Nightly).app"));
        assert_eq!(program.says, HashMap::from([("CHAT".to_string(), "thread-1".to_string())]));
        for broken in [&b""[..], b"\x01", b"\xff\xff\xff\xff", b"\x02\0\0\0/bin/x"] {
            assert!(read(7, broken, &["CHAT"]).says.is_empty());
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_mac_tells_about_this_program_and_the_one_that_started_it() {
        let me = std::process::id();
        let family = family(me, &["PATH"]);
        assert_eq!((family[0].pid, family[1].pid), (me, std::os::unix::process::parent_id()));
        assert_eq!(std::env::current_exe().unwrap().file_name().unwrap(), family[0].names[1].as_str());
        assert_eq!(family[0].says.keys().collect::<Vec<_>>(), ["PATH"]);
        assert_eq!(folder(me).map(std::path::PathBuf::from), std::env::current_dir().unwrap().canonicalize().ok());
        assert_eq!(super::family(99_999_999, &[]), []);
        let age = crate::state::now_unix_ms() - started_at(me).unwrap();
        assert!((0..3_600_000).contains(&age), "{age}");
        assert_eq!(started_at(99_999_999), None);
        let (one, _other) = std::os::unix::net::UnixStream::pair().unwrap();
        assert_eq!(at_the_other_end(&one), Some(me));
    }
}
