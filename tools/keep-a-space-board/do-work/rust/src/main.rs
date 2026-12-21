//! CLI runner for `space-board-engine`:
//!   space-board-engine catalogue  (JSON stdin -> JSON stdout)
//!   space-board-engine model3d    (JSON stdin -> JSON stdout)
//!   space-board-engine layer-io   (JSON stdin -> JSON stdout)
//!   space-board-engine store      (JSON stdin -> JSON stdout)

use space_board_engine::{
    space_board_catalogue_json, space_board_free_string, space_board_layer_io_json,
    space_board_model3d_json, space_board_store_op_json,
};
use std::env;
use std::ffi::{CStr, CString};
use std::io::{self, Read};
use std::process::ExitCode;

fn call_c_fn(
    f: unsafe extern "C" fn(*const std::os::raw::c_char) -> *mut std::os::raw::c_char,
) -> ExitCode {
    let mut raw = String::new();
    if let Err(e) = io::stdin().read_to_string(&mut raw) {
        eprintln!("space-board-engine: stdin read failed: {e}");
        return ExitCode::from(2);
    }
    let c_in = match CString::new(raw) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("space-board-engine: invalid input: {e}");
            return ExitCode::from(2);
        }
    };
    unsafe {
        let ptr = f(c_in.as_ptr());
        let out = CStr::from_ptr(ptr).to_str().unwrap_or("").to_string();
        space_board_free_string(ptr);
        println!("{out}");
    }
    ExitCode::SUCCESS
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(|s| s.as_str()) {
        Some("catalogue") => call_c_fn(space_board_catalogue_json),
        Some("model3d") => call_c_fn(space_board_model3d_json),
        Some("layer-io") => call_c_fn(space_board_layer_io_json),
        Some("store") => call_c_fn(space_board_store_op_json),
        _ => {
            eprintln!("usage: space-board-engine <catalogue|model3d|layer-io|store>");
            ExitCode::from(2)
        }
    }
}
