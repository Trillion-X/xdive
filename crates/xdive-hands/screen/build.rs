/// The driver uses Apple's Swift library, and a Mac program only finds that when it is told where. Cargo hands this to
/// the tests here and to nobody else, so every program with this in it needs the same line.
fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        println!("cargo:rustc-link-arg=-Wl,-rpath,/usr/lib/swift");
    }
}
