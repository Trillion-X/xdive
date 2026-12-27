use super::{Pipes, Program, MARK};
use serde_json::{json, Value};
use std::ffi::{c_void, OsStr};
use std::fs::File;
use std::io::{self, Read, Write};
use std::mem::size_of;
use std::os::windows::ffi::OsStrExt;
use std::os::windows::io::{AsRawHandle, BorrowedHandle, FromRawHandle, OwnedHandle, RawHandle};
use std::os::windows::process::CommandExt;
use std::path::Path;
use std::process::{Child, Command};
use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::time::{Duration, Instant};
use windows_sys::Win32::Foundation::{CloseHandle, GetLastError, ERROR_MORE_DATA, HANDLE, INVALID_HANDLE_VALUE};
use windows_sys::Win32::Storage::FileSystem::SearchPathW;
use windows_sys::Win32::System::Console::{ClosePseudoConsole, CreatePseudoConsole, ResizePseudoConsole, COORD, HPCON};
use windows_sys::Win32::System::Diagnostics::ToolHelp::{
    CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, Thread32First, Thread32Next, PROCESSENTRY32W, TH32CS_SNAPPROCESS,
    TH32CS_SNAPTHREAD, THREADENTRY32,
};
use windows_sys::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JobObjectBasicProcessIdList, JobObjectExtendedLimitInformation, QueryInformationJobObject,
    SetInformationJobObject, TerminateJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};
use windows_sys::Win32::System::Pipes::CreatePipe;
use windows_sys::Win32::System::Threading::{
    CreateProcessW, DeleteProcThreadAttributeList, GetExitCodeProcess, InitializeProcThreadAttributeList, OpenThread, ResumeThread,
    TerminateProcess, UpdateProcThreadAttribute, WaitForSingleObject, CREATE_NO_WINDOW, CREATE_SUSPENDED, CREATE_UNICODE_ENVIRONMENT,
    EXTENDED_STARTUPINFO_PRESENT, INFINITE, LPPROC_THREAD_ATTRIBUTE_LIST, PROCESS_INFORMATION, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
    STARTF_USESTDHANDLES, STARTUPINFOEXW, STARTUPINFOW, THREAD_SUSPEND_RESUME,
};

/// How long a stop waits for the job to be empty before it reports what is left.
const PATIENCE: Duration = Duration::from_millis(500);

pub(crate) struct Holder;

/// The program itself, which has to be waited for.
enum Kid {
    Plain(Child),
    /// Direct ConPTY process handle (created suspended and put in the job before its first instruction).
    Terminal,
}

/// Everything in one job object. Leaving it is not allowed, and Windows ends it all if this service dies.
pub(crate) struct Family {
    job: OwnedHandle,
    program: OwnedHandle,
    finished: AtomicBool,
    _kid: Kid,
}

/// Native Windows ConPTY handle, owned by `Live` until the terminal ends.
pub(crate) struct WinPty {
    hpcon: HPCON,
}

/// Clamps requested terminal dimensions into the positive `i16` range Win32 `COORD` accepts.
fn coord(rows: u16, columns: u16) -> COORD {
    COORD {
        X: columns.clamp(1, i16::MAX as u16) as i16,
        Y: rows.clamp(1, i16::MAX as u16) as i16,
    }
}

impl WinPty {
    pub fn resize(&self, rows: u16, columns: u16) -> io::Result<()> {
        let coord = coord(rows, columns);
        // Safe: `hpcon` is live for the lifetime of `self`.
        let hr = unsafe { ResizePseudoConsole(self.hpcon, coord) };
        if hr < 0 { Err(io::Error::from_raw_os_error(hr)) } else { Ok(()) }
    }
}

impl Drop for WinPty {
    fn drop(&mut self) {
        // Safe: `hpcon` was created by `CreatePseudoConsole` and is closed once here.
        unsafe { ClosePseudoConsole(self.hpcon) };
    }
}

/// A live ConPTY opened with its child already in the job object before instruction 0.
pub(crate) struct WinTerminal {
    pub family: Family,
    pub screen: WinPty,
    pub reader: Box<dyn Read + Send>,
    pub writer: Box<dyn Write + Send>,
}

fn check(worked: i32) -> io::Result<()> {
    if worked == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn wide(s: &OsStr) -> io::Result<Vec<u16>> {
    let mut out = Vec::new();
    for unit in s.encode_wide() {
        if unit == 0 {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "text contains an embedded NUL character"));
        }
        out.push(unit);
    }
    out.push(0);
    Ok(out)
}

/// Windows command-line quoting (CommandLineToArgvW rules).
fn push_arg(out: &mut String, arg: &str) {
    let needs_quotes = arg.is_empty() || arg.chars().any(|c| matches!(c, ' ' | '\t' | '\n' | '\x0b' | '"'));
    if !needs_quotes {
        out.push_str(arg);
        return;
    }
    out.push('"');
    let mut slashes = 0usize;
    for c in arg.chars() {
        match c {
            '\\' => slashes += 1,
            '"' => {
                for _ in 0..slashes * 2 + 1 {
                    out.push('\\');
                }
                out.push('"');
                slashes = 0;
            }
            _ => {
                for _ in 0..slashes {
                    out.push('\\');
                }
                slashes = 0;
                out.push(c);
            }
        }
    }
    for _ in 0..slashes * 2 {
        out.push('\\');
    }
    out.push('"');
}

/// Resolves a bare program name against the guest's `PATH` only, or a relative path against the child's
/// requested working directory so `CreateProcessW` never resolves against the parent's current directory.
fn resolve_program(program: &OsStr, cwd: Option<&Path>, path_env: Option<&OsStr>) -> io::Result<Vec<u16>> {
    let p = Path::new(program);
    if p.is_absolute() {
        return wide(program);
    }
    if p.components().count() > 1 {
        let resolved = match cwd {
            Some(dir) => dir.join(p),
            None => p.to_path_buf(),
        };
        return wide(resolved.as_os_str());
    }
    let Some(path_env) = path_env else {
        return Err(io::Error::new(io::ErrorKind::NotFound, "program not found in PATH"));
    };
    let search = wide(path_env)?;
    let name = wide(program)?;
    let ext = wide(OsStr::new(".exe"))?;
    let mut buf = vec![0u16; 32_768];
    // Safe: all pointers are NUL-terminated UTF-16 and `buf` has its stated length.
    let len = unsafe { SearchPathW(search.as_ptr(), name.as_ptr(), ext.as_ptr(), buf.len() as u32, buf.as_mut_ptr(), std::ptr::null_mut()) };
    if len == 0 || len as usize >= buf.len() {
        return Err(io::Error::last_os_error());
    }
    buf.truncate(len as usize);
    buf.push(0);
    Ok(buf)
}

/// Builds a UTF-16 double-NUL-terminated environment block sorted case-insensitively as Windows expects.
fn env_block(command: &Command, mark: &str) -> io::Result<Vec<u16>> {
    let mut pairs: Vec<(String, String)> = command
        .get_envs()
        .filter_map(|(k, v)| Some((k.to_string_lossy().into_owned(), v?.to_string_lossy().into_owned())))
        .collect();
    pairs.push((MARK.into(), mark.into()));
    pairs.sort_by(|a, b| a.0.to_uppercase().cmp(&b.0.to_uppercase()));
    let mut block = Vec::new();
    for (k, v) in pairs {
        if k.contains('\0') || k.contains('=') || v.contains('\0') {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "environment entry contains NUL or invalid key"));
        }
        block.extend(k.encode_utf16());
        block.push(b'=' as u16);
        block.extend(v.encode_utf16());
        block.push(0);
    }
    if block.is_empty() {
        block.push(0);
    }
    block.push(0);
    Ok(block)
}

fn pipe() -> io::Result<(OwnedHandle, OwnedHandle)> {
    let (mut r, mut w): (HANDLE, HANDLE) = (std::ptr::null_mut(), std::ptr::null_mut());
    // Safe: out pointers are valid and handles are wrapped in OwnedHandle immediately.
    unsafe {
        check(CreatePipe(&mut r, &mut w, std::ptr::null(), 0))?;
        Ok((OwnedHandle::from_raw_handle(r as RawHandle), OwnedHandle::from_raw_handle(w as RawHandle)))
    }
}

struct AttrList(Vec<u8>);

impl AttrList {
    fn with_conpty(hpcon: HPCON) -> io::Result<Self> {
        let mut size = 0usize;
        // Safe: first call queries required byte size.
        unsafe { InitializeProcThreadAttributeList(std::ptr::null_mut(), 1, 0, &mut size) };
        if size == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut buf = vec![0u8; size];
        let ptr = buf.as_mut_ptr() as LPPROC_THREAD_ATTRIBUTE_LIST;
        unsafe {
            check(InitializeProcThreadAttributeList(ptr, 1, 0, &mut size))?;
            // Win32 docs: pass HPCON value directly as `lpValue`, NOT a pointer to HPCON.
            let ok = UpdateProcThreadAttribute(
                ptr,
                0,
                PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE as usize,
                hpcon as *const c_void,
                size_of::<HPCON>(),
                std::ptr::null_mut(),
                std::ptr::null(),
            );
            if ok == 0 {
                let err = io::Error::last_os_error();
                DeleteProcThreadAttributeList(ptr);
                return Err(err);
            }
        }
        Ok(Self(buf))
    }

    fn as_ptr(&mut self) -> LPPROC_THREAD_ATTRIBUTE_LIST {
        self.0.as_mut_ptr() as LPPROC_THREAD_ATTRIBUTE_LIST
    }
}

impl Drop for AttrList {
    fn drop(&mut self) {
        // Safe: initialized in `with_conpty` and deleted once here.
        unsafe { DeleteProcThreadAttributeList(self.0.as_mut_ptr() as LPPROC_THREAD_ATTRIBUTE_LIST) };
    }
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

    /// Starts the program inside a native ConPTY with `CREATE_SUSPENDED`, assigns it to the Job Object
    /// BEFORE its first instruction runs, and only then resumes its main thread (closes the C13 gap).
    pub fn terminal_win(&self, command: Command, mark: &str, rows: u16, columns: u16) -> io::Result<WinTerminal> {
        let (in_read, in_write) = pipe()?;
        let (out_read, out_write) = pipe()?;
        let coord = coord(rows, columns);
        let mut hpcon: HPCON = 0;
        // Safe: pipe handles are valid; hpcon is wrapped in WinPty immediately.
        let hr = unsafe { CreatePseudoConsole(coord, in_read.as_raw_handle() as HANDLE, out_write.as_raw_handle() as HANDLE, 0, &mut hpcon) };
        if hr < 0 {
            return Err(io::Error::from_raw_os_error(hr));
        }
        let screen = WinPty { hpcon };
        // ConPTY duplicated these ends; closing ours ensures EOF propagates when the console closes.
        drop(in_read);
        drop(out_write);

        let path_env = command.get_envs().find(|(k, _)| k.eq_ignore_ascii_case("PATH")).and_then(|(_, v)| v);
        let app_w = resolve_program(command.get_program(), command.get_current_dir(), path_env)?;
        let mut cmdline = String::new();
        push_arg(&mut cmdline, &command.get_program().to_string_lossy());
        for arg in command.get_args() {
            cmdline.push(' ');
            push_arg(&mut cmdline, &arg.to_string_lossy());
        }
        let mut cmd_w = wide(OsStr::new(&cmdline))?;
        let env_w = env_block(&command, mark)?;
        let cwd_w = command.get_current_dir().map(|d| wide(d.as_os_str())).transpose()?;

        let mut attrs = AttrList::with_conpty(screen.hpcon)?;
        // ConPTY pattern (same as portable-pty): set STARTF_USESTDHANDLES with INVALID_HANDLE_VALUE and
        // bInheritHandles = FALSE so the child attaches its stdio to the pseudo-console rather than
        // inheriting redirected parent pipes (e.g. when running as a background service or test harness).
        let mut si = STARTUPINFOEXW {
            StartupInfo: STARTUPINFOW {
                cb: size_of::<STARTUPINFOEXW>() as u32,
                dwFlags: STARTF_USESTDHANDLES,
                hStdInput: INVALID_HANDLE_VALUE,
                hStdOutput: INVALID_HANDLE_VALUE,
                hStdError: INVALID_HANDLE_VALUE,
                ..unsafe { std::mem::zeroed() }
            },
            lpAttributeList: attrs.as_ptr(),
        };
        let mut pi: PROCESS_INFORMATION = unsafe { std::mem::zeroed() };
        let flags = CREATE_SUSPENDED | EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT;
        // Safe: all buffers are NUL-terminated and live across the call.
        unsafe {
            check(CreateProcessW(
                app_w.as_ptr(),
                cmd_w.as_mut_ptr(),
                std::ptr::null(),
                std::ptr::null(),
                0,
                flags,
                env_w.as_ptr().cast(),
                cwd_w.as_ref().map_or(std::ptr::null(), Vec::as_ptr),
                &mut si.StartupInfo,
                &mut pi,
            ))?;
        }
        let proc_handle = unsafe { OwnedHandle::from_raw_handle(pi.hProcess as RawHandle) };
        let thread_handle = unsafe { OwnedHandle::from_raw_handle(pi.hThread as RawHandle) };

        let family = match Family::hold_owned(proc_handle, Kid::Terminal) {
            Ok(f) => f,
            Err(e) => {
                // Process handle was already terminated in hold_owned if needed.
                drop(thread_handle);
                return Err(e);
            }
        };
        // Safe: thread_handle is valid and belongs to the newly created suspended process.
        let was = unsafe { ResumeThread(thread_handle.as_raw_handle() as HANDLE) };
        drop(thread_handle);
        if was == u32::MAX {
            return Err(io::Error::last_os_error());
        }
        Ok(WinTerminal {
            family,
            screen,
            reader: Box::new(File::from(out_read)),
            writer: Box::new(File::from(in_write)),
        })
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
    /// Creates a job object and assigns `program` to it.
    fn make_job(program: RawHandle) -> io::Result<OwnedHandle> {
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
            Ok(job)
        }
    }

    /// If anything fails here the program is ended, never left running outside a job.
    fn hold(program: RawHandle, mut kid: Kid) -> io::Result<Self> {
        let held = (|| {
            let job = Self::make_job(program)?;
            // Safe: `program` is live while `kid` owns it.
            let owned = unsafe { BorrowedHandle::borrow_raw(program).try_clone_to_owned()? };
            Ok((job, owned))
        })();
        match held {
            Ok((job, program)) => Ok(Self { job, program, finished: AtomicBool::new(false), _kid: kid }),
            Err(why) => {
                if let Kid::Plain(child) = &mut kid {
                    let _ = child.kill();
                }
                Err(why)
            }
        }
    }

    fn hold_owned(program: OwnedHandle, kid: Kid) -> io::Result<Self> {
        match Self::make_job(program.as_raw_handle()) {
            Ok(job) => Ok(Self { job, program, finished: AtomicBool::new(false), _kid: kid }),
            Err(why) => {
                // Safe: `program` is a valid process handle owned here.
                unsafe { TerminateProcess(program.as_raw_handle() as HANDLE, 1) };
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
