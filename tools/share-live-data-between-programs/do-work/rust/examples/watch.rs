//! Looks at a live picture from another program and says how soon it knew about each change. For measuring.
//!
//!   watch SOCKET SECONDS [READERS]
//!
//! It waits at SOCKET for the program that shows the picture. No pixel is kept or printed.

use share_live_data::picture::{About, PIECE};
use share_live_data::{pass, Reader, Waited};
use std::os::fd::AsFd;
use std::os::unix::net::UnixListener;
use std::time::{Duration, Instant};

fn now() -> u64 {
    let mut t = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: it only fills in the time.
    unsafe { libc::clock_gettime(libc::CLOCK_UPTIME_RAW, &mut t) };
    t.tv_sec as u64 * 1_000_000_000 + t.tv_nsec as u64
}

fn cpu() -> f64 {
    // SAFETY: an all-zero answer is valid, and the call only fills it in.
    let u = unsafe {
        let mut u: libc::rusage = std::mem::zeroed();
        libc::getrusage(libc::RUSAGE_SELF, &mut u);
        u
    };
    let s = |t: libc::timeval| t.tv_sec as f64 + t.tv_usec as f64 / 1e6;
    s(u.ru_utime) + s(u.ru_stime)
}

fn at(v: &mut [f64], p: f64) -> f64 {
    v.sort_by(f64::total_cmp);
    if v.is_empty() { f64::NAN } else { v[((v.len() - 1) as f64 * p).round() as usize] }
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let seconds: f64 = a[2].parse().unwrap();
    let readers: usize = a.get(3).map_or(1, |n| n.parse().unwrap());
    let _ = std::fs::remove_file(&a[1]);
    let (socket, _) = UnixListener::bind(&a[1]).unwrap().accept().unwrap();
    let mut line = [0u8; 256];
    let (n, fd) = pass::receive(socket.as_fd(), &mut line).unwrap();
    println!("got: {}", String::from_utf8_lossy(&line[..n]).trim());
    let fd = fd.unwrap();
    let start = Instant::now();
    let before = cpu();
    let all: Vec<_> = std::thread::scope(|s| {
        let running: Vec<_> = (0..readers)
            .map(|_| {
                s.spawn(|| {
                    let r = Reader::open(fd.as_fd()).unwrap();
                    let (mut seen, mut knew, mut read_us, mut pieces, mut again) = (0u64, vec![], vec![], vec![], 0u32);
                    let mut into = vec![0u8; PIECE];
                    while start.elapsed().as_secs_f64() < seconds {
                        let Waited::New(_) = r.wait(seen, Duration::from_millis(200)) else {
                            if r.ended() { break }
                            continue;
                        };
                        let woke = now();
                        let t = Instant::now();
                        let mut tries = 0;
                        let Some((number, (about, count))) = r
                            .read(5, |look| {
                                tries += 1;
                                let about = About::of(look).unwrap();
                                let mut count = 0;
                                for cell in look.changed_since(seen).filter_map(|p| look.cell(p)) {
                                    // SAFETY: both hold a whole piece, and what was copied counts only if the look was whole.
                                    unsafe { std::ptr::copy_nonoverlapping(cell.cast::<u8>(), into.as_mut_ptr(), PIECE) };
                                    count += 1;
                                }
                                (about, count)
                            })
                            .whole()
                        else { continue };
                        if seen != 0 {
                            read_us.push(t.elapsed().as_secs_f64() * 1e6);
                            knew.push((woke.saturating_sub(about.shown_at)) as f64 / 1e6);
                            pieces.push(f64::from(count));
                        }
                        again += tries - 1;
                        seen = number;
                    }
                    (knew, read_us, pieces, again, r.newest())
                })
            })
            .collect();
        running.into_iter().map(|h| h.join().unwrap()).collect()
    });
    let took = start.elapsed().as_secs_f64();
    let used = cpu() - before;
    let (mut knew, mut read_us, mut pieces, mut again) = (vec![], vec![], vec![], 0);
    for (k, r, p, a, _) in &all {
        knew.extend(k);
        read_us.extend(r);
        pieces.extend(p);
        again += a;
    }
    println!("{readers} readers, each {:.0} looks a second; newest look {}", knew.len() as f64 / took / readers as f64, all[0].4);
    println!("from shown on the screen to known by a reader: p50 {:.2} ms, p90 {:.2}, p99 {:.2}, worst {:.2}", at(&mut knew, 0.5), at(&mut knew, 0.9), at(&mut knew, 0.99), at(&mut knew, 1.0));
    println!("reading only the changed pieces: p50 {:.0} us, p99 {:.0} us; changed pieces p50 {:.0}, p99 {:.0}; read again {again}", at(&mut read_us, 0.5), at(&mut read_us, 0.99), at(&mut pieces, 0.5), at(&mut pieces, 0.99));
    println!("processor used by all readers together: {:.2}% of one core", used / took * 100.0);
}
