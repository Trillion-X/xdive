# share-live-data-between-programs

**One program writes. Any number read, live, from the same memory.** xDive shows the screen this way: the Mac app writes
it once, and every AI, friend, recorder and show reads that one copy.

The writer keeps a board of cells: the square pieces of a screen, where each cursor is, a list of who is here. It changes
some cells and publishes, and that is one *look*. A reader sees whole looks only, always the newest. It can ask which
cells changed since any earlier look, and reads those cells in place. It can also ask since when a cell has been moving, so
it can tell something new from a cursor that blinks or a film.

- **Nobody waits for anybody.** The writer doesn't know its readers. A slow or stopped reader costs it nothing.
- **Nothing is copied for a reader.** Twenty readers look at the same bytes.
- **Nothing grows.** All memory is fixed when the board is made, and taken only when first used.
- **Nothing is left behind.** The memory is no file and has no name anybody could open. When the writer ends, it is wiped.
- **A reader can only read.** The system refuses anything else on the handle a reader gets.
- **It doesn't know what is in the cells.**

## The one rule

A change always goes into memory that no look still in use points at. When the writer needs older memory again, it first
raises one number: "every look from here on is still whole". A reader reads first and checks that number afterwards. If
its look is older, it throws away what it read and looks again. So there is no lock, no queue and no waiting, and half of
a write can never count as an answer.

`test/memory-order/` runs these steps in every order a processor may do them, and shows that without the rule the fault
is found.

## What is here

| | |
|---|---|
| `do-work/rust/src/writer.rs`, `reader.rs` | The board: write and publish, look, wait, what changed since |
| `do-work/rust/src/moves.rs` | Since when a cell goes on changing, and how long it has been left alone |
| `do-work/rust/src/picture.rs` | A picture on the board: cut into 64 by 64 pieces, only pieces that really changed are written, covered areas are black before anybody can see them. Pixels are kept as a screen capture gives them and a video encoder takes them (NV12), at 12 MB for a 3456 by 2234 screen |
| `do-work/rust/src/small.rs` | The few areas that changed, any part at any size, and a small copy kept right by redoing only what changed |
| `do-work/rust/src/colour.rs` | From those pixels to red, green and blue, or to what a JPEG file has |
| `do-work/rust/src/pass.rs` | Giving another program the right to read, over a Unix socket |
| `do-work/rust/include/share_live_data.h` | The same for C and anything else that isn't Rust |
| `do-work/share-live-data-swift` | The same for Swift: `LiveBoard` takes a `CVPixelBuffer`. The app carries the library in its Frameworks and finds it by itself |

## Use it

```rust
// The program that writes
let mut board = Writer::new(Shape { cells: 256, cell_bytes: 64, spare: 256, looks: 32, note_bytes: 16 })?;
pass::send(socket, b"cursors\n", board.read_only())?;
let mut write = board.write();
write.replace(cursor_number).copy_from_slice(&where_it_is);
write.publish(b"", now);

// Any program that reads
let (_, handle) = pass::receive(socket, &mut line)?;
let board = Reader::open(handle.unwrap().as_fd())?;
while let Waited::New(_) = board.wait(seen, Duration::from_secs(1)) {
    let answer = board.read(10, |look| look.changed_since(seen).map(|cell| read(look.cell(cell))).collect());
    // `answer` is `Got::Whole(number, …)`, or says why not.
}
```

`read` may run its closure more than once, so do nothing in it that can't be done again.

## Check it

```
cd do-work/rust && cargo test --release     # whole looks, in other threads and other programs; pictures, byte for byte
cd test/memory-order && cargo test --release   # every order the memory rules allow
cd do-work/share-live-data-swift && swift test   # the Swift side, with the library built by the first line
```

`cargo run --release --example watch -- SOCKET SECONDS READERS` waits for a program that shows a picture and says how soon
the readers knew about each change.

Works on macOS 14, Linux and Android. Windows has no board yet.

What makes it fast: the bytes are found once and their address is kept, one number is checked afterwards instead of a
lock taken before, each word that changes is alone on its cache line, and the reader pays for finding out what is new,
never the writer.
