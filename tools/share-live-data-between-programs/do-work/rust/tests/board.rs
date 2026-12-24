//! What a reader may count on, checked while the writer runs as fast as it can, in this program and in others.

use share_live_data::{pass, Got, Look, Reader, Shape, Waited, Writer};
use std::io::{Read, Write as _};
use std::os::fd::{AsFd, FromRawFd, IntoRawFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

const SMALL: Shape = Shape { cells: 8, cell_bytes: 64, spare: 8, looks: 4, note_bytes: 16 };

/// Every 8 bytes of a cell say which cell it is and which write made it, so one byte out of place shows.
fn fill(to: &mut [u8], cell: u32, number: u64) {
    for (i, w) in to.chunks_exact_mut(8).enumerate() {
        w.copy_from_slice(&(number << 24 | u64::from(cell) << 12 | (i as u64 & 0xFFF)).to_le_bytes());
    }
}

fn holds(look: &Look<'_>, cell: u32) -> Option<u64> {
    let bytes = look.cell(cell)?;
    let mut number = None;
    for i in 0..bytes.len() / 8 {
        // SAFETY: inside the cell and read as one word, as any reader does. The answer counts only for a whole look.
        let w = u64::from_le(unsafe { bytes.cast::<u64>().add(i).read_volatile() });
        let n = w >> 24;
        if w & 0xFFF != i as u64 & 0xFFF || w >> 12 & 0xFFF != u64::from(cell) || *number.get_or_insert(n) != n {
            return Some(u64::MAX);
        }
    }
    number
}

fn reader(w: &Writer) -> Reader {
    Reader::open(w.read_only()).unwrap()
}

#[test]
fn a_reader_sees_whole_looks_and_can_ask_what_changed() {
    let mut w = Writer::new(SMALL).unwrap();
    let r = reader(&w);
    assert_eq!(r.newest(), 0);
    assert_eq!(r.read(1, |_| ()), Got::Nothing);

    let mut write = w.write();
    for c in 0..8 {
        fill(write.replace(c), c, 1);
    }
    assert_eq!(write.publish(b"first", 100), 1);
    let mut write = w.write();
    fill(write.replace(3), 3, 2);
    fill(write.replace(5), 5, 2);
    assert_eq!(write.publish(b"second", 200), 2);

    let (number, (changed, all, long_ago, note)) = r
        .read(1, |look| {
            let mut note = [0u8; 16];
            let n = look.note(&mut note);
            (look.changed_since(1).collect::<Vec<_>>(), look.changed_since(0).count(), look.changed_since(2).count(), note[..n].to_vec())
        })
        .whole()
        .unwrap();
    assert_eq!((number, changed, all, long_ago), (2, vec![3, 5], 8, 0));
    assert_eq!(note, b"second");
    assert_eq!(r.true_at(), 200);
    let look = r.look().unwrap();
    assert_eq!((0..8).map(|c| holds(&look, c).unwrap()).collect::<Vec<_>>(), [1, 1, 1, 2, 1, 2, 1, 1]);
    assert!(look.is_whole());
}

#[test]
fn a_reader_can_tell_what_just_changed_from_what_moves_all_the_time() {
    let mut w = Writer::new(SMALL).unwrap();
    let r = reader(&w);
    let ms = |n: u64| n * 1_000_000;
    let mut change = |cell: u32, at: u64| {
        let mut write = w.write();
        fill(write.replace(cell), cell, at);
        write.publish(b"", ms(at))
    };
    let moves = |cell: u32, now: u64| {
        let m = r.look().unwrap().moves(cell);
        (m.lasted().as_millis(), m.left_alone(ms(now)).as_millis())
    };
    change(1, 10_000);
    assert_eq!(moves(1, 10_000), (0, 0));
    // A cursor blinks twice a second, and a button changes once meanwhile.
    for n in 0..20 {
        change(2, 10_000 + 530 * n);
    }
    change(1, 18_000);
    assert_eq!((moves(2, 20_100), moves(1, 20_100)), ((10_070, 30), (0, 2_100)), "the button was at rest before");
    // The cursor goes away for good, and much later something else is there.
    assert_eq!(moves(2, 23_000), (10_070, 2_930));
    change(2, 24_000);
    assert_eq!(moves(2, 24_000), (0, 0));
    assert_eq!(moves(2, 23_999).1, 0, "a clock that is a little behind");
    // The milliseconds go round after 49 days.
    let days = u64::from(u32::MAX) - 400;
    change(3, days);
    change(3, days + 1_000);
    assert_eq!(moves(3, days + 3_000), (1_000, 2_000));
}

#[test]
fn a_board_that_takes_anothers_place_goes_on_counting() {
    let mut w = Writer::after(SMALL, 700).unwrap();
    let r = reader(&w);
    assert_eq!((w.newest(), r.newest()), (700, 0), "nothing to read yet");
    assert!(r.look().is_none());
    for n in 701..=720 {
        let mut write = w.write();
        if n == 701 {
            (0..8).for_each(|c| fill(write.replace(c), c, n));
        }
        fill(write.replace(2), 2, n);
        assert_eq!(write.publish(b"", n), n);
        let look = r.look().unwrap();
        // Whoever last looked at the board before this one gets every cell, whatever number they had reached.
        assert_eq!((look.changed_since(650).count(), look.changed_since(700).count(), look.is_whole()), (8, 8, true));
        assert_eq!((w.changed_at(2), w.changed_at(3)), (n, 701));
    }
    assert!(Writer::after(SMALL, u64::MAX).is_err());
}

#[test]
fn a_write_that_is_not_published_never_happened() {
    let mut w = Writer::new(SMALL).unwrap();
    let r = reader(&w);
    let mut write = w.write();
    fill(write.replace(0), 0, 1);
    write.publish(b"", 1);
    for _ in 0..100 {
        let mut write = w.write();
        for c in 0..8 {
            fill(write.replace(c), c, 9);
        }
        drop(write);
    }
    assert_eq!(r.newest(), 1);
    let look = r.look().unwrap();
    assert_eq!((holds(&look, 0), look.cell(1).is_none()), (Some(1), true));
    // And the copies it took are free again: every cell can still be written.
    let mut write = w.write();
    for c in 0..8 {
        fill(write.replace(c), c, 2);
    }
    assert_eq!(write.publish(b"", 2), 2);
    assert_eq!((0..8).map(|c| holds(&r.look().unwrap(), c).unwrap()).collect::<Vec<_>>(), [2; 8]);
}

#[test]
fn a_reader_that_is_too_slow_finds_out() {
    let mut w = Writer::new(SMALL).unwrap();
    w.keep_looks_for(Duration::ZERO);
    let r = reader(&w);
    let mut write = w.write();
    fill(write.replace(0), 0, 1);
    write.publish(b"", 1);
    let old = r.look().unwrap();
    assert!(old.is_whole());
    for n in 2..20 {
        let mut write = w.write();
        for c in 0..8 {
            fill(write.replace(c), c, n);
        }
        write.publish(b"", n);
    }
    assert!(!old.is_whole(), "the memory was used again, so the old look must say so");
    assert!(r.look().unwrap().is_whole());
}

#[test]
fn memory_is_taken_only_when_needed_and_never_passes_its_limit() {
    let shape = Shape { cells: 2000, cell_bytes: 16384, spare: 2000, looks: 16, note_bytes: 128 };
    let mut w = Writer::new(shape).unwrap();
    let start = w.memory_used();
    assert!(start < 1 << 20, "nothing written yet, {start} bytes");
    // One small thing changing for a long time doesn't take more and more memory.
    w.keep_looks_for(Duration::from_millis(1));
    for n in 1..=5000 {
        let mut write = w.write();
        fill(write.replace(7), 7, n);
        write.publish(b"", n);
    }
    let after = w.memory_used();
    w.keep_looks_for(Duration::from_secs(3600));
    for n in 0..10 {
        let mut write = w.write();
        for c in 0..2000 {
            write.replace(c)[0] = n;
        }
        write.publish(b"", 9);
    }
    let most = shape.most_memory().unwrap();
    println!("nothing written {start}, one cell written 5000 times {after}, everything written 10 times {}, limit {most}", w.memory_used());
    assert!(after < most / 2);
    assert!(w.memory_used() <= most);
}

#[test]
fn waiting_ends_when_something_changes_or_when_it_is_over() {
    let mut w = Writer::new(SMALL).unwrap();
    let r = reader(&w);
    let t = Instant::now();
    assert_eq!(r.wait(0, Duration::from_millis(30)), Waited::Quiet);
    assert!(t.elapsed() >= Duration::from_millis(30) && t.elapsed() < Duration::from_secs(5), "{:?}", t.elapsed());
    std::thread::scope(|s| {
        s.spawn(|| {
            assert_eq!(r.wait(0, Duration::from_secs(20)), Waited::New(1));
            assert_eq!(r.wait(1, Duration::from_secs(20)), Waited::Ended);
        });
        std::thread::sleep(Duration::from_millis(50));
        let mut write = w.write();
        fill(write.replace(0), 0, 1);
        write.publish(b"", 1);
        std::thread::sleep(Duration::from_millis(50));
        w.end();
    });
}

#[test]
fn when_it_ends_nothing_can_be_seen_any_more() {
    let mut w = Writer::new(SMALL).unwrap();
    let r = reader(&w);
    let mut write = w.write();
    fill(write.replace(0), 0, 1);
    write.publish(b"a secret note", 1);
    let look = r.look().unwrap();
    let cell = look.cell(0).unwrap();
    // SAFETY: the reader still holds the memory.
    let first = || unsafe { cell.cast::<u8>().read_volatile() };
    let before: Vec<u8> = (0..64).map(|i| unsafe { cell.cast::<u8>().add(i).read_volatile() }).collect();
    assert!(before.iter().any(|&b| b != 0));
    w.end();
    assert_eq!(first(), 0);
    assert!((0..64).all(|i| unsafe { cell.cast::<u8>().add(i).read_volatile() } == 0));
    let mut note = [1u8; 16];
    look.note(&mut note);
    assert!(!look.is_whole());
    assert!(r.ended());
    assert_eq!(r.read(3, |_| ()), Got::Ended);
}

#[test]
fn a_shape_that_cannot_work_is_refused() {
    for shape in [
        Shape { cells: 0, ..SMALL },
        Shape { cell_bytes: 0, ..SMALL },
        Shape { looks: 1, ..SMALL },
        Shape { spare: 7, ..SMALL },
        Shape { cells: 1 << 23, spare: 1 << 23, ..SMALL },
        Shape { cells: u32::MAX, spare: u32::MAX, ..SMALL },
    ] {
        assert!(Writer::new(shape).is_err(), "{shape:?}");
    }
    let file = std::fs::File::open(std::env::current_exe().unwrap()).unwrap();
    assert!(Reader::open(file.as_fd()).is_err(), "a file that isn't live data");
}

/// Reads as fast as it can until the end, and answers with how many looks were whole and how many had to be read again.
fn check_everything(r: &Reader, stop: impl Fn() -> bool) -> (u64, u64, u64) {
    let (mut whole, mut again, mut seen, mut pieces) = (0u64, 0u64, 0u64, 0u64);
    while !stop() {
        let Some(look) = r.look() else { continue };
        let cells = r.shape().cells;
        let together: Vec<Option<u64>> = (0..cells / 4).map(|c| holds(&look, c)).collect();
        let changed: Vec<(u32, u64, Option<u64>)> = look.changed_since(seen).map(|c| (c, look.changed_at(c), holds(&look, c))).collect();
        if !look.is_whole() {
            again += 1;
            continue;
        }
        whole += 1;
        pieces += changed.len() as u64;
        // A quarter of the cells always change together, so in a whole look they always agree.
        assert!(together.iter().all(|t| t.is_some() && *t == together[0]), "a look mixed two writes: {together:?}");
        for (c, at, has) in changed {
            assert_eq!(has, Some(at), "cell {c} says it changed in look {at}");
            assert!(at > seen && at <= look.number());
        }
        assert!(look.number() >= seen, "a reader went back in time");
        seen = look.number();
    }
    assert!(pieces > 0);
    (whole, again, pieces)
}

fn write_fast(w: &mut Writer, until: Instant) -> u64 {
    let cells = w.shape().cells;
    let mut random = 0x1234_5678_9ABC_DEFFu64;
    let mut number = w.newest();
    while Instant::now() < until {
        for _ in 0..64 {
            number += 1;
            let mut write = w.write();
            for c in 0..cells / 4 {
                fill(write.replace(c), c, number);
            }
            random ^= random << 13;
            random ^= random >> 7;
            random ^= random << 17;
            let extra = cells / 4 + (random % u64::from(cells - cells / 4)) as u32;
            fill(write.replace(extra), extra, number);
            assert_eq!(write.publish(&number.to_le_bytes(), number), number);
        }
    }
    number
}

#[test]
fn readers_on_other_threads_never_see_a_half_written_look() {
    for (shape, keep) in [
        (Shape { cells: 16, cell_bytes: 256, spare: 16, looks: 2, note_bytes: 16 }, 0),
        (Shape { cells: 16, cell_bytes: 4096, spare: 64, looks: 8, note_bytes: 16 }, 1),
    ] {
        let mut w = Writer::new(shape).unwrap();
        w.keep_looks_for(Duration::from_millis(keep));
        let readers: Vec<Reader> = (0..4).map(|_| reader(&w)).collect();
        let over = AtomicBool::new(false);
        let total = AtomicU64::new(0);
        std::thread::scope(|s| {
            for r in &readers {
                s.spawn(|| {
                    let (whole, again, _) = check_everything(r, || over.load(Ordering::Relaxed));
                    total.fetch_add(whole, Ordering::Relaxed);
                    println!("  whole looks {whole}, read again {again}");
                });
            }
            let written = write_fast(&mut w, Instant::now() + Duration::from_millis(1500));
            over.store(true, Ordering::Relaxed);
            println!("written {written} looks with {shape:?}");
        });
        assert!(total.load(Ordering::Relaxed) > 0, "nobody managed to read one whole look");
    }
}

/// Not a test of its own: the other program in the test below. It gets the memory over its standard input.
#[test]
fn other_program() {
    if std::env::var_os("LIVE_DATA_OTHER_PROGRAM").is_none() {
        return;
    }
    // SAFETY: standard input is the socket the parent made for this, and nothing else here uses it.
    let mut socket = UnixStream::from(unsafe { OwnedFd::from_raw_fd(0) });
    let mut line = [0u8; 64];
    let (n, fd) = pass::receive(socket.as_fd(), &mut line).unwrap();
    assert_eq!(&line[..n], b"here is the board\n");
    let fd = fd.expect("the handle came with the line");
    // The one thing a reader must never manage.
    // SAFETY: only asks the system for something it has to refuse.
    let may_write = unsafe {
        let at = libc::mmap(std::ptr::null_mut(), 4096, libc::PROT_READ | libc::PROT_WRITE, libc::MAP_SHARED, std::os::fd::AsRawFd::as_raw_fd(&fd), 0);
        let raised = {
            let ro = libc::mmap(std::ptr::null_mut(), 4096, libc::PROT_READ, libc::MAP_SHARED, std::os::fd::AsRawFd::as_raw_fd(&fd), 0);
            libc::mprotect(ro, 4096, libc::PROT_READ | libc::PROT_WRITE) == 0
        };
        at != libc::MAP_FAILED || raised
    };
    assert!(!may_write, "a reader was allowed to write");
    let r = Reader::open(fd.as_fd()).unwrap();
    drop(fd);
    assert!(matches!(r.wait(0, Duration::from_secs(20)), Waited::New(_)));
    let (whole, again, pieces) = check_everything(&r, || r.ended());
    writeln!(socket, "{whole} {again} {pieces}").unwrap();
    std::process::exit(0);
}

#[test]
fn readers_in_other_programs_never_see_a_half_written_look() {
    let mut w = Writer::new(Shape { cells: 16, cell_bytes: 1024, spare: 32, looks: 4, note_bytes: 16 }).unwrap();
    w.keep_looks_for(Duration::ZERO);
    let mut others = Vec::new();
    for _ in 0..3 {
        let (mine, theirs) = UnixStream::pair().unwrap();
        // SAFETY: the raw handle moves into the child's standard input.
        let stdin = unsafe { Stdio::from_raw_fd(OwnedFd::from(theirs).into_raw_fd()) };
        let child = Command::new(std::env::current_exe().unwrap())
            .args(["other_program", "--exact", "--nocapture", "--test-threads=1"])
            .env("LIVE_DATA_OTHER_PROGRAM", "1")
            .stdin(stdin)
            .stdout(Stdio::null())
            .spawn()
            .unwrap();
        pass::send(mine.as_fd(), b"here is the board\n", w.read_only()).unwrap();
        others.push((child, mine));
    }
    let written = write_fast(&mut w, Instant::now() + Duration::from_millis(2500));
    w.end();
    for (mut child, mut socket) in others {
        let mut said = String::new();
        socket.read_to_string(&mut said).unwrap();
        assert!(child.wait().unwrap().success(), "another program saw something wrong");
        let n: Vec<u64> = said.split_whitespace().map(|x| x.parse().unwrap()).collect();
        println!("another program: whole looks {}, read again {}, pieces checked {}; {written} looks written", n[0], n[1], n[2]);
        assert!(n[0] > 0);
    }
}
