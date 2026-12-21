fn main() {
    #[cfg(target_os = "macos")]
    {
        println!("cargo:rustc-cdylib-link-arg=-Wl,-install_name,@rpath/libdevice_vision_engine.dylib");
    }
}
