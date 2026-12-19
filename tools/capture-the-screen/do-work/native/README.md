# Native Windows & Linux Screen Capture Bindings (`tool:capture-the-screen`)

Preserved real, non-stub OS screen-capture bindings moved from the retired `clients/freefall-windows` and `clients/freefall-linux` Rust crates under L101 so no cross-platform OS capability is lost.

## Windows (`windows/`)
- `capture.rs`: `Windows.Graphics.Capture` (`Direct3D11CaptureFramePool`, `GraphicsCaptureItem`, `GraphicsCaptureSession`), D3D11 staging texture readback, monitor & Private-mode per-window capture.
- `jpeg.rs`: WIC COM JPEG encoder (`IWICImagingFactory`).
- `frame.rs`: D3D11 BGRA readback packing, cropping, Private-mode window compositing, downscaling, and 24-bit BGR conversion.

## Linux (`linux/`)
- `x11_capture.rs`: X11 root capture, Composite per-window pixmaps, Damage tracking, RandR display enumeration (`x11rb =0.13.2`).
- `portal.rs` & `portal_dbus.rs`: Wayland `xdg-desktop-portal` ScreenCast over D-Bus (`zbus =5.13.2`).
- `pw.rs`: PipeWire video stream with SHM buffers and linear DMA-BUF modifier negotiation (`pipewire =0.9.2`).
- `pixels.rs` & `display.rs`: Pixel format conversion, compositing, JPEG encoding (`jpeg-encoder =0.6.1`), and X11/Wayland session detection.

See `PROVENANCE.json` for exact source paths and pinned crate versions.
