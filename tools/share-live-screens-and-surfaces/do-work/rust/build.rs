fn main() {
    #[cfg(target_os = "macos")]
    {
        println!("cargo:rustc-cdylib-link-arg=-Wl,-install_name,@rpath/libsurface_bridge_engine.dylib");
    }
}
