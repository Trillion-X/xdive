//! CoreAudio output device transport and hardware latency per route (V8 / V8.1).
//!
//! Direct macOS CoreAudio/CoreFoundation FFI (zero Python/ctypes overhead) plus pure
//! deterministic latency estimator (`compute_route_latency_ms`) and open transport-kind map.

use serde::{Deserialize, Serialize};
use std::collections::HashMap;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct OutputRouteInfo {
    pub device_id: u32,
    pub device_name: String,
    pub transport: String,
    pub route_kind: String,
    pub sample_rate_hz: f64,
    pub device_latency_frames: u32,
    pub safety_offset_frames: u32,
    pub buffer_frames: u32,
    pub stream_latency_frames: u32,
    pub total_frames: u32,
    pub output_latency_ms: f64,
    pub is_default: bool,
}

/// Open mapping from 4-char CoreAudio transport FourCC to normalized route_kind string.
pub fn default_transport_kinds() -> HashMap<&'static str, &'static str> {
    HashMap::from([
        ("bltn", "builtin"),
        ("blue", "bluetooth"),
        ("blea", "bluetooth_le"),
        ("usb ", "usb"),
        ("virt", "virtual"),
        ("hdmi", "hdmi"),
        ("dprt", "displayport"),
        ("airp", "airplay"),
        ("grup", "aggregate"),
        ("agg ", "aggregate"),
        ("fire", "firewire"),
        ("thun", "thunderbolt"),
        ("pci ", "pci"),
    ])
}

pub fn fourcc_from_str(s: &str) -> u32 {
    let b = s.as_bytes();
    if b.len() < 4 {
        return 0;
    }
    u32::from_be_bytes([b[0], b[1], b[2], b[3]])
}

pub fn fourcc_to_string(code: u32) -> String {
    let bytes = code.to_be_bytes();
    String::from_utf8_lossy(&bytes).into_owned()
}

pub fn transport_to_route_kind(transport: &str) -> String {
    let low = transport.to_lowercase();
    let table = default_transport_kinds();
    if let Some(&kind) = table.get(low.as_str()) {
        return kind.to_string();
    }
    let trimmed = transport.trim();
    if trimmed.is_empty() {
        "unknown".to_string()
    } else {
        trimmed.to_string()
    }
}

/// Pure deterministic CoreAudio route latency estimator (ms rounded to 2 decimal places).
pub fn compute_route_latency_ms(
    device_latency_frames: u32,
    safety_offset_frames: u32,
    buffer_frames: u32,
    stream_latency_frames: u32,
    sample_rate_hz: f64,
) -> (u32, f64) {
    let total_frames = device_latency_frames
        .saturating_add(safety_offset_frames)
        .saturating_add(buffer_frames)
        .saturating_add(stream_latency_frames);
    if !sample_rate_hz.is_finite() || sample_rate_hz <= 0.0 {
        return (total_frames, 0.0);
    }
    let ms = ((total_frames as f64 / sample_rate_hz) * 1000.0 * 100.0).round() / 100.0;
    (total_frames, ms)
}

#[cfg(target_os = "macos")]
mod macos_ca {
    use super::*;
    use std::ffi::{c_char, c_void, CStr};

    #[repr(C)]
    struct AudioObjectPropertyAddress {
        selector: u32,
        scope: u32,
        element: u32,
    }

    #[link(name = "CoreAudio", kind = "framework")]
    extern "C" {
        fn AudioObjectGetPropertyDataSize(
            in_object_id: u32,
            in_address: *const AudioObjectPropertyAddress,
            in_qualifier_data_size: u32,
            in_qualifier_data: *const c_void,
            out_data_size: *mut u32,
        ) -> i32;

        fn AudioObjectGetPropertyData(
            in_object_id: u32,
            in_address: *const AudioObjectPropertyAddress,
            in_qualifier_data_size: u32,
            in_qualifier_data: *const c_void,
            io_data_size: *mut u32,
            out_data: *mut c_void,
        ) -> i32;
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFStringGetCString(
            the_string: *const c_void,
            buffer: *mut c_char,
            buffer_size: isize,
            encoding: u32,
        ) -> bool;
        fn CFRelease(cf: *const c_void);
    }

    const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;

    fn read_u32(obj_id: u32, selector: &str, scope: &str) -> Option<u32> {
        let mut val: u32 = 0;
        let mut size: u32 = 4;
        let addr = AudioObjectPropertyAddress {
            selector: fourcc_from_str(selector),
            scope: fourcc_from_str(scope),
            element: 0,
        };
        let status = unsafe {
            AudioObjectGetPropertyData(
                obj_id,
                &addr,
                0,
                std::ptr::null(),
                &mut size,
                (&mut val as *mut u32).cast::<c_void>(),
            )
        };
        if status == 0 {
            Some(val)
        } else {
            None
        }
    }

    fn read_f64(obj_id: u32, selector: &str, scope: &str) -> Option<f64> {
        let mut val: f64 = 0.0;
        let mut size: u32 = 8;
        let addr = AudioObjectPropertyAddress {
            selector: fourcc_from_str(selector),
            scope: fourcc_from_str(scope),
            element: 0,
        };
        let status = unsafe {
            AudioObjectGetPropertyData(
                obj_id,
                &addr,
                0,
                std::ptr::null(),
                &mut size,
                (&mut val as *mut f64).cast::<c_void>(),
            )
        };
        if status == 0 {
            Some(val)
        } else {
            None
        }
    }

    fn read_cfstring(obj_id: u32, selector: &str, scope: &str) -> Option<String> {
        let mut ptr: *const c_void = std::ptr::null();
        let mut size: u32 = std::mem::size_of::<*const c_void>() as u32;
        let addr = AudioObjectPropertyAddress {
            selector: fourcc_from_str(selector),
            scope: fourcc_from_str(scope),
            element: 0,
        };
        let status = unsafe {
            AudioObjectGetPropertyData(
                obj_id,
                &addr,
                0,
                std::ptr::null(),
                &mut size,
                (&mut ptr as *mut *const c_void).cast::<c_void>(),
            )
        };
        if status != 0 || ptr.is_null() {
            return None;
        }
        let mut buf = [0i8; 512];
        let ok = unsafe {
            CFStringGetCString(
                ptr,
                buf.as_mut_ptr(),
                buf.len() as isize,
                K_CF_STRING_ENCODING_UTF8,
            )
        };
        unsafe { CFRelease(ptr) };
        if ok {
            let s = unsafe { CStr::from_ptr(buf.as_ptr()) }
                .to_string_lossy()
                .into_owned();
            Some(s)
        } else {
            None
        }
    }

    fn read_u32_array(obj_id: u32, selector: &str, scope: &str) -> Vec<u32> {
        let mut size: u32 = 0;
        let addr = AudioObjectPropertyAddress {
            selector: fourcc_from_str(selector),
            scope: fourcc_from_str(scope),
            element: 0,
        };
        let status =
            unsafe { AudioObjectGetPropertyDataSize(obj_id, &addr, 0, std::ptr::null(), &mut size) };
        if status != 0 || size < 4 {
            return Vec::new();
        }
        let count = (size as usize) / 4;
        let mut arr = vec![0u32; count];
        let status2 = unsafe {
            AudioObjectGetPropertyData(
                obj_id,
                &addr,
                0,
                std::ptr::null(),
                &mut size,
                arr.as_mut_ptr().cast::<c_void>(),
            )
        };
        if status2 != 0 {
            return Vec::new();
        }
        arr
    }

    fn device_route_info(dev_id: u32, default_id: Option<u32>) -> Option<OutputRouteInfo> {
        let out_streams = read_u32_array(dev_id, "stm#", "outp");
        if out_streams.is_empty() {
            return None;
        }
        let sr = read_f64(dev_id, "nsrt", "glob").unwrap_or(0.0);
        if sr <= 0.0 {
            return None;
        }
        let transport = read_u32(dev_id, "tran", "glob")
            .map(fourcc_to_string)
            .unwrap_or_else(|| "unkn".to_string());
        let route_kind = transport_to_route_kind(&transport);
        let name = read_cfstring(dev_id, "lnam", "glob")
            .unwrap_or_else(|| format!("device-{dev_id}"));
        let dev_lat = read_u32(dev_id, "ltnc", "outp").unwrap_or(0);
        let safety = read_u32(dev_id, "saft", "outp").unwrap_or(0);
        let buf_frames = read_u32(dev_id, "fsiz", "outp").unwrap_or(0);
        let stream_lat = read_u32(out_streams[0], "ltnc", "glob").unwrap_or(0);
        let (total_frames, latency_ms) =
            compute_route_latency_ms(dev_lat, safety, buf_frames, stream_lat, sr);

        Some(OutputRouteInfo {
            device_id: dev_id,
            device_name: name,
            transport,
            route_kind,
            sample_rate_hz: (sr * 10.0).round() / 10.0,
            device_latency_frames: dev_lat,
            safety_offset_frames: safety,
            buffer_frames: buf_frames,
            stream_latency_frames: stream_lat,
            total_frames,
            output_latency_ms: latency_ms,
            is_default: Some(dev_id) == default_id,
        })
    }

    pub fn output_route_info(device_id: Option<u32>) -> Option<OutputRouteInfo> {
        let default_id = read_u32(1, "dOut", "glob");
        let target = device_id.or(default_id)?;
        if target == 0 {
            return None;
        }
        device_route_info(target, default_id)
    }

    pub fn all_output_routes() -> Vec<OutputRouteInfo> {
        let default_id = read_u32(1, "dOut", "glob");
        let mut routes = Vec::new();
        for dev_id in read_u32_array(1, "dev#", "glob") {
            if let Some(info) = device_route_info(dev_id, default_id) {
                routes.push(info);
            }
        }
        routes
    }

    pub fn output_transport() -> Option<String> {
        let dev_id = read_u32(1, "dOut", "glob")?;
        let code = read_u32(dev_id, "tran", "glob")?;
        Some(fourcc_to_string(code))
    }
}

#[cfg(not(target_os = "macos"))]
mod macos_ca {
    use super::*;
    pub fn output_route_info(_device_id: Option<u32>) -> Option<OutputRouteInfo> {
        None
    }
    pub fn all_output_routes() -> Vec<OutputRouteInfo> {
        Vec::new()
    }
    pub fn output_transport() -> Option<String> {
        None
    }
}

pub fn output_route_info(device_id: Option<u32>) -> Option<OutputRouteInfo> {
    macos_ca::output_route_info(device_id)
}

pub fn all_output_routes() -> Vec<OutputRouteInfo> {
    macos_ca::all_output_routes()
}

pub fn output_transport() -> Option<String> {
    macos_ca::output_transport()
}
