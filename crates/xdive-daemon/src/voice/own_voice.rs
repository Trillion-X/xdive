//! The voice that ships in xdive.app (`Contents/MacOS/xdive-voice`, tools/voice-local-server/do-work/xdive-voice).
//! It speaks on the voice server's own address, and only when no other voice server answers there: a Mac that runs
//! its own keeps it. `speech-model install` downloads the voice, and the service runs the program while it is installed.

use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

use serde_json::{json, Map};
use crate::state::DaemonState;
use super::model_files::models_dir;
use crate::endpoint_cfg::is_there;
use serde_json::Value;

/// Where the voice is that says a line when the picked one can't: this one.
fn address() -> String {
    let all: Value = serde_json::from_str(super::EMBEDDED_FALLBACK_TTS_ENGINES_JSON).unwrap_or_default();
    let ours = all["engines"].as_array().into_iter().flatten().find(|row| row["id"] == all["default_selection_policy"]["fallback_engine_id"]);
    ours.and_then(|row| row["default_base_url"].as_str()).unwrap_or_default().to_string()
}

fn port(address: &str) -> Option<&str> {
    let port = address.trim().strip_prefix("http://127.0.0.1:")?.split('/').next()?;
    port.parse::<u16>().is_ok().then_some(port)
}

/// Where the voice lives in the models folder.
pub const FOLDER: &str = "kokoro-voice";

fn program() -> Option<PathBuf> {
    let given = std::env::var_os("XDIVE_VOICE_PROGRAM").map(PathBuf::from);
    given.or_else(|| Some(std::env::current_exe().ok()?.with_file_name("xdive-voice"))).filter(|p| p.is_file())
}

/// Written when the whole voice is here, so a stopped download never looks installed.
fn mark(models: &Path) -> PathBuf {
    models.join(FOLDER).join("ready")
}

/// macOS 15 brought what the voice needs.
fn mac_can_run_it() -> bool {
    let version = Command::new("/usr/bin/sw_vers").arg("-productVersion").output();
    let version = version.map(|o| String::from_utf8_lossy(&o.stdout).to_string()).unwrap_or_default();
    version.split('.').next().and_then(|major| major.trim().parse::<u32>().ok()).is_some_and(|major| major >= 15)
}

/// Whether there is nothing to download: a voice is here, or this copy or Mac cannot run ours.
pub fn have() -> bool {
    mark(&models_dir()).is_file() || is_there(&address()) || program().is_none() || !mac_can_run_it()
}

fn command(program: &Path, action: &str, models: &Path) -> Command {
    let mut c = Command::new(program);
    c.arg(action).arg("--models").arg(models.join(FOLDER)).env_clear();
    for name in ["HOME", "TMPDIR", "XDIVE_VOICE_PLAYBACK"] {
        if let Some(value) = std::env::var_os(name) {
            c.env(name, value);
        }
    }
    // It ends when this pipe closes, so it never outlives the process that started it.
    c.stdin(Stdio::piped());
    c
}

/// Downloads the voice and gets it ready. `progress` hears 0 to 1.
pub fn install(progress: impl FnMut(f64)) -> Result<(), String> {
    install_with(&program().ok_or("This copy of xdive has no voice in it.")?, &models_dir(), progress)
}

fn install_with(program: &Path, models: &Path, mut progress: impl FnMut(f64)) -> Result<(), String> {
    let failed = |why: &str| format!("The voice could not be downloaded. Check your connection and try again. ({why})");
    let mut child = command(program, "install", models)
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| failed(&e.to_string()))?;
    for line in child.stdout.take().into_iter().flat_map(|out| BufReader::new(out).lines()).map_while(Result::ok) {
        if let Some(p) = line.strip_prefix("progress ").and_then(|p| p.parse().ok()) {
            progress(p);
        }
    }
    let ended = child.wait().map_err(|e| failed(&e.to_string()))?;
    if !ended.success() {
        return Err(failed(&ended.to_string()));
    }
    std::fs::write(mark(models), "").map_err(|e| failed(&e.to_string()))
}

/// Runs the voice for as long as it is installed and nothing else speaks on its address.
pub fn keep_running() {
    let address = address();
    let (Some(program), Some(port)) = (program(), port(&address).map(str::to_string)) else { return };
    let _ = std::thread::Builder::new().name("xdive-own-voice".into()).spawn(move || {
        let mut child = None;
        loop {
            look_after(&mut child, &program, &port, &models_dir(), || is_there(&address));
            std::thread::sleep(Duration::from_secs(3));
        }
    });
}

fn look_after(child: &mut Option<Child>, program: &Path, port: &str, models: &Path, answered: impl Fn() -> bool) {
    let installed = mark(models).is_file();
    if let Some(running) = child {
        let ended = !matches!(running.try_wait(), Ok(None));
        if !ended && installed {
            return;
        }
        let _ = running.kill();
        let _ = running.wait();
        *child = None;
    }
    if installed && !answered() {
        match command(program, "serve", models).args(["--port", port]).stdout(Stdio::null()).spawn() {
            Ok(started) => *child = Some(started),
            Err(e) => eprintln!("[voice] could not start xdive-voice: {e}"),
        }
    }
}

/// Its first sentence after a longer rest takes a voice seconds.
const VOICE_RESTS_AFTER: Duration = Duration::from_secs(60);

impl DaemonState {
    /// Somebody could talk to an AI from now on. The quick half of the one they chose wakes up, and its voice says something that nobody hears.
    pub fn wakes_its_voice(self: &Arc<Self>) {
        let mut chosen = self.targeted_actor_ids_snapshot();
        if chosen.len() != 1 || !crate::hub_ops::is_somebody(&chosen) {
            return;
        }
        let who = chosen.remove(0);
        self.turned_to(&who);
        if !self.voice_runtime().speaks_replies() {
            return;
        }
        let mut woken = self.voice_woken.lock().unwrap_or_else(|held| held.into_inner());
        if woken.as_ref().is_some_and(|(whose, at)| *whose == who && at.elapsed() < VOICE_RESTS_AFTER) {
            return;
        }
        *woken = Some((who.clone(), Instant::now()));
        let state = Arc::clone(self);
        let _ = std::thread::Builder::new().name("xdive-voice-wakes".into()).spawn(move || {
            let says = Map::from_iter([("text".to_string(), json!("Hm.")), ("synthesize_only".to_string(), json!(true))]);
            let _ = crate::socket::dispatch_op(&state, "say", &says, Some(&who), None);
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    /// A folder with a stand-in program that does what `script` says.
    fn stand_in(name: &str, script: &str) -> (PathBuf, PathBuf) {
        let dir = std::env::temp_dir().join(format!("xdive-own-voice-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join(FOLDER)).unwrap();
        let program = dir.join("xdive-voice");
        std::fs::write(&program, format!("#!/bin/sh\n{script}\n")).unwrap();
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
        (dir, program)
    }

    #[test]
    fn it_counts_as_installed_only_when_the_download_finished() {
        let (dir, program) = stand_in("install", "echo progress 0.25; echo progress 1.00; [ ! -e \"$0.broken\" ]");
        std::fs::write(dir.join("xdive-voice.broken"), "").unwrap();
        let why = install_with(&program, &dir, |_| {}).unwrap_err();
        assert!(why.starts_with("The voice could not be downloaded."), "{why}");
        assert!(!mark(&dir).exists());

        std::fs::remove_file(dir.join("xdive-voice.broken")).unwrap();
        let mut seen = Vec::new();
        install_with(&program, &dir, |p| seen.push(p)).unwrap();
        assert_eq!(seen, [0.25, 1.0]);
        assert!(mark(&dir).is_file());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn it_only_speaks_on_this_mac() {
        assert_eq!(port(&address()), Some("8179"));
        assert_eq!(port("http://127.0.0.1:18180/v1"), Some("18180"));
        assert_eq!(port("https://speech.example.com:443/v1"), None);
    }

    #[test]
    fn it_runs_while_it_is_installed_and_nothing_else_answers() {
        let (dir, program) = stand_in("run", "exec sleep 60");
        let mut child = None;
        look_after(&mut child, &program, "1", &dir, || false);
        assert!(child.is_none(), "not installed");

        std::fs::write(mark(&dir), "").unwrap();
        look_after(&mut child, &program, "1", &dir, || true);
        assert!(child.is_none(), "this Mac has its own voice server");

        look_after(&mut child, &program, "1", &dir, || false);
        let first = child.as_ref().expect("it runs").id();
        look_after(&mut child, &program, "1", &dir, || true);
        assert_eq!(child.as_ref().map(Child::id), Some(first), "its own answer does not stop it");

        let _ = child.as_mut().unwrap().kill();
        std::thread::sleep(Duration::from_millis(200));
        look_after(&mut child, &program, "1", &dir, || false);
        assert_ne!(child.as_ref().expect("it runs again").id(), first);

        std::fs::remove_file(mark(&dir)).unwrap();
        look_after(&mut child, &program, "1", &dir, || false);
        assert!(child.is_none(), "removing the voice stops it");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
