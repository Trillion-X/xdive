//! A program and everything it started, on each system: how to start it so it can be ended as one, how to end it,
//! and what of it can still be seen.

use serde::Serialize;
use std::process::{Child, ChildStderr, ChildStdin, ChildStdout};

#[cfg(target_os = "linux")]
#[path = "family/linux.rs"]
mod look;
#[cfg(target_os = "macos")]
#[path = "family/mac.rs"]
mod look;
#[cfg(unix)]
#[path = "family/unix.rs"]
mod system;
#[cfg(windows)]
#[path = "family/windows.rs"]
mod system;

pub(crate) use system::{Family, Holder};
#[cfg(windows)]
pub(crate) use system::WinPty;

/// In the environment of everything a guest starts, and so of everything those start.
pub(crate) const MARK: &str = "XDIVE_STARTED_BY";

#[derive(Clone, Debug, PartialEq, Serialize)]
pub(crate) struct Program {
    pub pid: u32,
    pub name: String,
}

pub(crate) struct Pipes {
    pub input: Option<ChildStdin>,
    pub output: Option<ChildStdout>,
    pub errors: Option<ChildStderr>,
}

impl Pipes {
    fn of(child: &mut Child) -> Self {
        Self { input: child.stdin.take(), output: child.stdout.take(), errors: child.stderr.take() }
    }
}
