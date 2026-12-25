//! Handing a read-only view to another program, over a Unix socket the two already share. The view travels beside one
//! line of text, so whoever gets it knows what it is.

use std::io;
use std::os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd};

const ROOM: usize = 64;

#[repr(C, align(8))]
struct Beside([u8; ROOM]);

/// Sends `line` and, with its first byte, the handle `fd`.
pub fn send(socket: BorrowedFd<'_>, line: &[u8], fd: BorrowedFd<'_>) -> io::Result<()> {
    if line.is_empty() {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "a handle can only travel with at least one byte"));
    }
    let raw = fd.as_raw_fd();
    let mut sent = 0;
    while sent < line.len() {
        let mut beside = Beside([0; ROOM]);
        let mut part = libc::iovec { iov_base: line[sent..].as_ptr() as *mut _, iov_len: line.len() - sent };
        // SAFETY: every pointer in the message is to memory that lives until the call returns.
        let n = unsafe {
            let mut m: libc::msghdr = std::mem::zeroed();
            m.msg_iov = &mut part;
            m.msg_iovlen = 1;
            if sent == 0 {
                m.msg_control = beside.0.as_mut_ptr().cast();
                m.msg_controllen = libc::CMSG_SPACE(4) as _;
                let c = libc::CMSG_FIRSTHDR(&m);
                (*c).cmsg_level = libc::SOL_SOCKET;
                (*c).cmsg_type = libc::SCM_RIGHTS;
                (*c).cmsg_len = libc::CMSG_LEN(4) as _;
                libc::CMSG_DATA(c).cast::<i32>().write_unaligned(raw);
            }
            libc::sendmsg(socket.as_raw_fd(), &m, 0)
        };
        if n < 0 {
            let e = io::Error::last_os_error();
            if e.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(e);
        }
        sent += n as usize;
    }
    Ok(())
}

/// Reads bytes and takes the handle that came with them, if one did. Answers with how many bytes came: 0 at the end.
pub fn receive(socket: BorrowedFd<'_>, into: &mut [u8]) -> io::Result<(usize, Option<OwnedFd>)> {
    loop {
        let mut beside = Beside([0; ROOM]);
        let mut part = libc::iovec { iov_base: into.as_mut_ptr().cast(), iov_len: into.len() };
        // SAFETY: every pointer in the message is to memory that lives until the call returns. Each handle that arrives
        // is owned exactly once, and all but the first are closed.
        unsafe {
            let mut m: libc::msghdr = std::mem::zeroed();
            m.msg_iov = &mut part;
            m.msg_iovlen = 1;
            m.msg_control = beside.0.as_mut_ptr().cast();
            m.msg_controllen = ROOM as _;
            let n = libc::recvmsg(socket.as_raw_fd(), &mut m, 0);
            if n < 0 {
                let e = io::Error::last_os_error();
                if e.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(e);
            }
            let mut first = None;
            let mut c = libc::CMSG_FIRSTHDR(&m);
            while !c.is_null() {
                if (*c).cmsg_level == libc::SOL_SOCKET && (*c).cmsg_type == libc::SCM_RIGHTS {
                    let count = ((*c).cmsg_len as usize).saturating_sub(libc::CMSG_LEN(0) as usize) / 4;
                    for i in 0..count {
                        let fd = OwnedFd::from_raw_fd(libc::CMSG_DATA(c).cast::<i32>().add(i).read_unaligned());
                        libc::fcntl(fd.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC);
                        first.get_or_insert(fd);
                    }
                }
                c = libc::CMSG_NXTHDR(&m, c);
            }
            return Ok((n as usize, first));
        }
    }
}
