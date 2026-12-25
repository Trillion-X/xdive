//! The same board for programs that aren't written in Rust. `include/share_live_data.h` says what each call does.
//! Nothing here can stop the program that calls it: a wrong argument gives an empty answer.

use crate::picture::{Area, Cutter, Picture, Pixels, PIECE};
use crate::{pass, Shape, Writer};
use std::os::fd::BorrowedFd;

/// A board that shows pictures of one size.
pub struct LiveBoard {
    writer: Writer,
    cutter: Cutter,
}

#[repr(C)]
pub struct LivePicture {
    pub light: *const u8,
    pub light_bytes: usize,
    pub light_row: usize,
    pub colour: *const u8,
    pub colour_bytes: usize,
    pub colour_row: usize,
    pub changed: *const Area,
    pub changed_count: usize,
    pub cover: *const Area,
    pub cover_count: usize,
    pub note: *const u8,
    pub note_bytes: usize,
    pub true_at: u64,
    pub look_everywhere: bool,
    pub note_is_news: bool,
}

#[repr(C)]
#[derive(Default)]
pub struct LiveShown {
    pub number: u64,
    pub looked_at: u32,
    pub changed: u32,
}

/// # Safety
/// `at` points at `count` values, or `count` is 0.
unsafe fn list<'a, T>(at: *const T, count: usize) -> &'a [T] {
    if at.is_null() || count == 0 { &[] } else { std::slice::from_raw_parts(at, count) }
}

#[no_mangle]
pub extern "C" fn live_board_new(width: u32, height: u32, looks: u32, note_bytes: u32, after: u64) -> *mut LiveBoard {
    if width == 0 || height == 0 || width > 1 << 15 || height > 1 << 15 {
        return std::ptr::null_mut();
    }
    let cutter = Cutter::new(width, height);
    let cells = cutter.cut().pieces();
    match Writer::after(Shape { cells, cell_bytes: PIECE as u32, spare: cells, looks, note_bytes }, after) {
        Ok(writer) => Box::into_raw(Box::new(LiveBoard { writer, cutter })),
        Err(_) => std::ptr::null_mut(),
    }
}

/// # Safety
/// `board` came from [`live_board_new`] and is used by one thread at a time; the pointers in `picture` hold what their
/// counts say until this returns.
#[no_mangle]
pub unsafe extern "C" fn live_board_show(board: *mut LiveBoard, picture: *const LivePicture) -> LiveShown {
    let (Some(board), Some(p)) = (board.as_mut(), picture.as_ref()) else { return LiveShown::default() };
    let cut = board.cutter.cut();
    let (light, colour) = ((list(p.light, p.light_bytes), p.light_row), (list(p.colour, p.colour_bytes), p.colour_row));
    let Some(pixels) = Pixels::new(light, colour, cut.width, cut.height) else { return LiveShown::default() };
    let note = list(p.note, p.note_bytes);
    if note.len() > board.writer.shape().note_bytes as usize {
        return LiveShown::default();
    }
    if p.look_everywhere {
        board.cutter.look_everywhere();
    }
    let shown = board.cutter.show(
        &mut board.writer,
        &Picture { pixels, changed: list(p.changed, p.changed_count), cover: list(p.cover, p.cover_count), note, true_at: p.true_at, note_is_news: p.note_is_news },
    );
    LiveShown { number: shown.number, looked_at: shown.looked_at, changed: shown.changed }
}

/// # Safety
/// As for [`live_board_show`].
#[no_mangle]
pub unsafe extern "C" fn live_board_still_true(board: *mut LiveBoard, when: u64) {
    if let Some(board) = board.as_mut() {
        board.writer.still_true(when);
    }
}

/// # Safety
/// As for [`live_board_show`].
#[no_mangle]
pub unsafe extern "C" fn live_board_changed_after(board: *const LiveBoard, area: Area, number: u64) -> bool {
    board.as_ref().is_some_and(|b| b.cutter.changed_after(&b.writer, area, number))
}

/// # Safety
/// As for [`live_board_show`]; `socket` is an open Unix socket and `line` holds `line_bytes` bytes.
#[no_mangle]
pub unsafe extern "C" fn live_board_hand_over(board: *const LiveBoard, socket: i32, line: *const u8, line_bytes: usize) -> i32 {
    let Some(board) = board.as_ref() else { return libc::EINVAL };
    if socket < 0 {
        return libc::EBADF;
    }
    match pass::send(BorrowedFd::borrow_raw(socket), list(line, line_bytes), board.writer.read_only()) {
        Ok(()) => 0,
        Err(e) => e.raw_os_error().unwrap_or(libc::EIO),
    }
}

/// # Safety
/// As for [`live_board_show`].
#[no_mangle]
pub unsafe extern "C" fn live_board_memory(board: *const LiveBoard) -> usize {
    board.as_ref().map_or(0, |b| b.writer.memory_used())
}

/// # Safety
/// `board` came from [`live_board_new`] and is never used again.
#[no_mangle]
pub unsafe extern "C" fn live_board_end(board: *mut LiveBoard) {
    if !board.is_null() {
        drop(Box::from_raw(board));
    }
}
