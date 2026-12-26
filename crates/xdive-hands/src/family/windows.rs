use super::{Pipes, Program, MARK};
use portable_pty::{CommandBuilder, PtyPair};
use serde_json::{json, Value};
use std::io;
use std::mem::size_of;
use std::os::windows::io::{AsRawHandle, BorrowedHandle, FromRawHandle, OwnedHandle, RawHandle};
use std::os::windows::process::CommandExt;
use std::process::{Child, Command};
use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::time::{Duration, Instant};
use windows_sys::Win32::Foundation::{CloseHandle, GetLastError, ERROR_MORE_DATA, INVALID_HANDLE_VALUE};
use windows_sys::Win32::System::Diagnostics::ToolHelp::{
    CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, Thread32First, Thread32Next, PROCESSENTRY32W, TH32CS_SNAPPROCESS,
    TH32CS_SNAPTHREAD, THREADENTRY32,
};
use windows_sys::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JobObjectBasicProcessIdList, JobObjectExtendedLimitInformation, QueryInformationJobObject,
    SetInformationJobObject, TerminateJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};
use windows_sys::Win32::System::Threading::{
    GetExitCodeProcess, OpenThread, ResumeThread, WaitForSingleObject, CREATE_NO_WINDOW, CREATE_SUSPENDED, INFINITE, THREAD_SUSPEND_RESUME,
};

/// How long a stop waits for the job to be empty before it reports what is left.
const PATIENCE: Duration = Duration::from_millis(500);

pub(crate) struct Holder;

/// The program itself, which has to be waited for.
enum Kid {
    Plain(Child),
    Terminal(Box<dyn portable_pty::Child + Send + Sync>),
}

/// Everything in one job object. Leaving it is not allowed, and Windows ends it all if this service dies.
pub(crate) struct Family {
    job: OwnedHandle,
    program: OwnedHandle,
    finished: AtomicBool,
    _kid: Kid,
}

fn check(worked: i32) -> io::Result<()> {
    if worked == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

impl Holder {
    pub fn new(_: &str) -> Self {
        Self
    }

    pub fn how(&self) -> &'static str {
        "job object"
    }

    pub fn plain(&self, mut command: Command, mark: &str) -> io::Result<(Family, Pipes)> {
        // It is put in the job before its first instruction runs.
        let mut child = command.env(MARK, mark).creation_flags(CREATE_SUSPENDED | CREATE_NO_WINDOW).spawn()?;
        let pipes = Pipes::of(&mut child);
        let (id, program) = (child.id(), child.as_raw_handle());
        let family = Family::hold(program, Kid::Plain(child))?;
        resume(id)?;
        Ok((family, pipes))
    }

    /// `portable-pty` can't start a program held, so it is put in the job right after its start.
    pub fn terminal(&self, command: Command, mark: &str, screen: &PtyPair) -> io::Result<Family> {
        let mut same = CommandBuilder::new(command.get_program());
        same.args(command.get_args());
        same.env_clear();
        command.get_envs().filter_map(|(name, value)| Some((name, value?))).for_each(|(name, value)| same.env(name, value));
        command.get_current_dir().into_iter().for_each(|folder| same.cwd(folder));
        same.env(MARK, mark);
        let child = screen.slave.spawn_command(same).map_err(io::Error::other)?;
        let program = child.as_raw_handle().ok_or_else(|| io::Error::other("it has no handle"))?;
        Family::hold(program, Kid::Terminal(child))
    }
}

fn resume(id: u32) -> io::Result<()> {
    // Safe: the handles are checked and closed here, and the entry says its own size.
    unsafe {
        let all = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
        if all == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        let all = OwnedHandle::from_raw_handle(all as RawHandle);
        let mut entry = THREADENTRY32 { dwSize: size_of::<THREADENTRY32>() as u32, ..std::mem::zeroed() };
        let mut more = Thread32First(all.as_raw_handle() as _, &mut entry);
        while more != 0 {
            if entry.th32OwnerProcessID == id {
                let thread = OpenThread(THREAD_SUSPEND_RESUME, 0, entry.th32ThreadID);
                if thread.is_null() {
                    return Err(io::Error::last_os_error());
                }
                let was = ResumeThread(thread);
                CloseHandle(thread);
                return if was == u32::MAX { Err(io::Error::last_os_error()) } else { Ok(()) };
            }
            more = Thread32Next(all.as_raw_handle() as _, &mut entry);
        }
    }
    Err(io::Error::other("it has no thread to start"))
}

impl Family {
    /// If anything fails here the program is ended, never left running outside a job.
    fn hold(program: RawHandle, mut kid: Kid) -> io::Result<Self> {
        let held = (|| {
            // Safe: the handles are ours, and the limits are a plain struct that says its own size.
            unsafe {
                let job = CreateJobObjectW(std::ptr::null(), std::ptr::null());
                if job.is_null() {
                    return Err(io::Error::last_os_error());
                }
                let job = OwnedHandle::from_raw_handle(job as RawHandle);
                let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std::mem::zeroed();
                limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
                let size = size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32;
                check(SetInformationJobObject(job.as_raw_handle() as _, JobObjectExtendedLimitInformation, (&raw const limits).cast(), size))?;
                check(AssignProcessToJobObject(job.as_raw_handle() as _, program as _))?;
                Ok((job, BorrowedHandle::borrow_raw(program).try_clone_to_owned()?))
            }
        })();
        match held {
            Ok((job, program)) => Ok(Self { job, program, finished: AtomicBool::new(false), _kid: kid }),
            Err(why) => {
                let _ = match &mut kid {
                    Kid::Plain(child) => child.kill(),
                    Kid::Terminal(child) => child.kill(),
                };
                Err(why)
            }
        }
    }

    pub fn wait(&self) -> Value {
        let mut code = 0u32;
        // Safe: the handle is ours for as long as `self` lives.
        let known = unsafe {
            WaitForSingleObject(self.program.as_raw_handle() as _, INFINITE);
            GetExitCodeProcess(self.program.as_raw_handle() as _, &mut code)
        };
        self.finished.store(true, SeqCst);
        if known == 0 { json!({"exit": null}) } else { json!({"exit": code}) }
    }

    pub fn settle(&self) -> bool {
        self.finished.load(SeqCst)
    }

    pub fn end(families: &[&Self]) -> Vec<Vec<Program>> {
        // Safe: the job is ours.
        families.iter().for_each(|family| unsafe {
            TerminateJobObject(family.job.as_raw_handle() as _, 1);
        });
        let since = Instant::now();
        loop {
            let seen = Self::seen(families);
            if seen.iter().all(Vec::is_empty) || since.elapsed() > PATIENCE {
                return seen;
            }
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    pub fn seen(families: &[&Self]) -> Vec<Vec<Program>> {
        let inside: Vec<Option<Vec<usize>>> = families.iter().map(|family| family.inside()).collect();
        let names = if inside.iter().flatten().all(Vec::is_empty) { Vec::new() } else { names() };
        let program = |id: usize| {
            let name = names.iter().find(|(pid, _)| *pid as usize == id).map(|(_, name)| name.clone());
            Program { pid: id as u32, name: name.unwrap_or_default() }
        };
        // What can't be listed is never taken for nobody.
        let unknown = || vec![Program { pid: 0, name: "something Windows could not list".into() }];
        inside.into_iter().map(|ids| ids.map_or_else(unknown, |ids| ids.into_iter().map(program).collect())).collect()
    }

    /// None: Windows did not say.
    fn inside(&self) -> Option<Vec<usize>> {
        // Two counts of four bytes, then the numbers, each as wide as a pointer.
        let head = 8 / size_of::<usize>();
        let mut list = vec![0usize; 1024];
        loop {
            let size = std::mem::size_of_val(list.as_slice()) as u32;
            // Safe: it writes at most `size` bytes.
            let worked = unsafe {
                QueryInformationJobObject(self.job.as_raw_handle() as _, JobObjectBasicProcessIdList, list.as_mut_ptr().cast(), size, std::ptr::null_mut())
            };
            // Safe: the list starts with those two counts.
            let [all, listed] = unsafe { *list.as_ptr().cast::<[u32; 2]>() };
            if worked != 0 && listed >= all {
                return Some(list[head..head + listed as usize].to_vec());
            }
            // Only grow on ERROR_MORE_DATA (or when worked != 0 with listed < all); any other error fails fast.
            if worked == 0 && unsafe { GetLastError() } != ERROR_MORE_DATA {
                return None;
            }
            if list.len() > 1 << 20 {
                return None;
            }
            list.resize(list.len() * 2, 0);
        }
    }
}

fn names() -> Vec<(u32, String)> {
    let mut names = Vec::new();
    // Safe: the handle is checked and closed here, and the entry says its own size.
    unsafe {
        let all = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if all == INVALID_HANDLE_VALUE {
            return names;
        }
        let all = OwnedHandle::from_raw_handle(all as RawHandle);
        let mut entry = PROCESSENTRY32W { dwSize: size_of::<PROCESSENTRY32W>() as u32, ..std::mem::zeroed() };
        let mut more = Process32FirstW(all.as_raw_handle() as _, &mut entry);
        while more != 0 {
            let end = entry.szExeFile.iter().position(|c| *c == 0).unwrap_or(entry.szExeFile.len());
            names.push((entry.th32ProcessID, String::from_utf16_lossy(&entry.szExeFile[..end])));
            more = Process32NextW(all.as_raw_handle() as _, &mut entry);
        }
    }
    names
}
