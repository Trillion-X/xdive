//! Zero-dependency RFC 6455 WebSocket server + HMAC-SHA256 owner proof for `xdive-service`.
//!
//! Supported paths:
//! - `WS /v1/session`       — Native xdive app/brain session handshake (`session.create` ->
//!                            `session.created` with mutual HMAC-SHA256 `owner_proof`), live
//!                            control frames (`ping`, `clock.sync`, `status`, `policy.check`,
//!                            `turn.route`, `actors.list`, `placed.list`).
//! - `WS /ws`               — Screen-layer-host state & decision stream (`state` snapshot,
//!                            `item:put`, `item:remove`, `ping`). Add `?surface_id=<id>`
//!                            to receive speech routed to that surface.
//! - `/v1/xdive-probe` checks that state is readable before returning the usual 1008 close.
//!   When the service stalls it returns 1013 instead.

use crate::state::ServiceState;
use crate::voice::session_ws::realtime::base64_encode;
use serde_json::{json, Map, Value};
use std::io::{self, Read, Write};
use std::net::TcpStream;
use std::sync::Arc;
use std::time::{Duration, Instant};

const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const MAX_FRAME_BYTES: usize = 4 * 1024 * 1024;
const WS_READ_TIMEOUT: Duration = Duration::from_secs(30);
const WS_BROADCAST_POLL: Duration = Duration::from_millis(50);
const WS_HEARTBEAT_INTERVAL: Duration = Duration::from_secs(15);

// ------------------------------------------------------------------ Pure-Rust SHA-1 & Base64

fn sha1_bytes(input: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x6745_2301;
    let mut h1: u32 = 0xEFCD_AB89;
    let mut h2: u32 = 0x98BA_DCFE;
    let mut h3: u32 = 0x1032_5476;
    let mut h4: u32 = 0xC3D2_E1F0;

    let bit_len = (input.len() as u64).wrapping_mul(8);
    let mut msg = Vec::with_capacity(((input.len() + 9 + 63) / 64) * 64);
    msg.extend_from_slice(input);
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[4 * i],
                chunk[4 * i + 1],
                chunk[4 * i + 2],
                chunk[4 * i + 3],
            ]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }

        let (mut a, mut b, mut c, mut d, mut e) = (h0, h1, h2, h3, h4);
        for (i, &word) in w.iter().enumerate() {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A82_7999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1u32),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC),
                _ => (b ^ c ^ d, 0xCA62_C1D6),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(word);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }
        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }

    let mut out = [0u8; 20];
    for (i, word) in [h0, h1, h2, h3, h4].iter().enumerate() {
        out[4 * i..4 * i + 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

pub fn ws_accept_key(client_key: &str) -> String {
    let mut buf = Vec::with_capacity(client_key.len() + WS_GUID.len());
    buf.extend_from_slice(client_key.trim().as_bytes());
    buf.extend_from_slice(WS_GUID.as_bytes());
    base64_encode(&sha1_bytes(&buf))
}

// ------------------------------------------------------------------ Pure-Rust HMAC-SHA256

fn sha256_raw(input: &[u8]) -> [u8; 32] {
    let hex = crate::state::sha256_hex(input);
    let bytes = hex.as_bytes();
    let mut out = [0u8; 32];
    for i in 0..32 {
        let hi = hex_nibble(bytes[2 * i]);
        let lo = hex_nibble(bytes[2 * i + 1]);
        out[i] = (hi << 4) | lo;
    }
    out
}

fn hex_nibble(b: u8) -> u8 {
    match b {
        b'0'..=b'9' => b - b'0',
        b'a'..=b'f' => b - b'a' + 10,
        b'A'..=b'F' => b - b'A' + 10,
        _ => 0,
    }
}

pub fn hmac_sha256_hex(key: &[u8], data: &[u8]) -> String {
    let mut key_block = [0u8; 64];
    if key.len() > 64 {
        let hashed = sha256_raw(key);
        key_block[..32].copy_from_slice(&hashed);
    } else {
        key_block[..key.len()].copy_from_slice(key);
    }

    let mut ipad = Vec::with_capacity(64 + data.len());
    for &b in &key_block {
        ipad.push(b ^ 0x36);
    }
    ipad.extend_from_slice(data);
    let inner = sha256_raw(&ipad);

    let mut opad = Vec::with_capacity(64 + 32);
    for &b in &key_block {
        opad.push(b ^ 0x5c);
    }
    opad.extend_from_slice(&inner);
    crate::state::sha256_hex(&opad)
}

pub fn owner_proof(token: &str, role: &str, nonce: &str) -> String {
    let mut msg = Vec::with_capacity(role.len() + nonce.len());
    msg.extend_from_slice(role.as_bytes());
    msg.extend_from_slice(nonce.as_bytes());
    hmac_sha256_hex(token.as_bytes(), &msg)
}

// ------------------------------------------------------------------ RFC 6455 Framing

#[derive(Debug)]
#[allow(dead_code)]
pub(crate) enum WsFrameEx {
    Text(String),
    Binary(Vec<u8>),
    Ping(Vec<u8>),
    Pong(Vec<u8>),
    Close(u16, String),
}

fn read_exact_mid_frame(stream: &mut TcpStream, buf: &mut [u8]) -> io::Result<()> {
    stream.read_exact(buf).map_err(|e| {
        if matches!(
            e.kind(),
            io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
        ) {
            io::Error::new(
                io::ErrorKind::InvalidData,
                "websocket mid-frame read timeout",
            )
        } else {
            e
        }
    })
}

pub(crate) fn read_ws_frame_ex(stream: &mut TcpStream) -> io::Result<Option<WsFrameEx>> {
    read_ws_frame_ex_with_mid_timeout(stream, WS_READ_TIMEOUT)
}

/// Read one RFC 6455 frame safely even when the caller uses a short idle `SO_RCVTIMEO` (e.g. 250ms):
/// - ONLY byte 0 is read under the caller's idle timeout, so `WouldBlock`/`TimedOut` can ONLY be
///   returned at a clean 0-byte frame boundary.
/// - Once byte 0 has been consumed, the socket timeout is raised to `mid_frame_timeout` (always
///   restored before return) and any mid-frame timeout is converted into fatal `InvalidData` so
///   callers never resume mid-frame and corrupt framing.
pub(crate) fn read_ws_frame_ex_with_mid_timeout(
    stream: &mut TcpStream,
    mid_frame_timeout: Duration,
) -> io::Result<Option<WsFrameEx>> {
    let mut hdr = [0u8; 2];
    loop {
        match stream.read(&mut hdr[..1]) {
            Ok(0) => return Ok(None),
            Ok(1) => break,
            Ok(_) => unreachable!(),
            Err(ref e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }

    let prev_timeout = stream.read_timeout().ok().flatten();
    let _ = stream.set_read_timeout(Some(mid_frame_timeout));
    let res = read_ws_frame_after_first_byte(stream, hdr[0]);
    let _ = stream.set_read_timeout(prev_timeout);
    res
}

fn read_ws_frame_after_first_byte(
    stream: &mut TcpStream,
    byte0: u8,
) -> io::Result<Option<WsFrameEx>> {
    let mut hdr = [byte0, 0u8];
    match read_exact_mid_frame(stream, &mut hdr[1..2]) {
        Ok(()) => {}
        Err(ref e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }

    let opcode = hdr[0] & 0x0F;
    let masked = (hdr[1] & 0x80) != 0;
    let mut payload_len = (hdr[1] & 0x7F) as usize;
    if payload_len == 126 {
        let mut ext = [0u8; 2];
        read_exact_mid_frame(stream, &mut ext)?;
        payload_len = u16::from_be_bytes(ext) as usize;
    } else if payload_len == 127 {
        let mut ext = [0u8; 8];
        read_exact_mid_frame(stream, &mut ext)?;
        let len64 = u64::from_be_bytes(ext);
        if len64 > MAX_FRAME_BYTES as u64 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "websocket frame exceeds max size",
            ));
        }
        payload_len = len64 as usize;
    }

    if payload_len > MAX_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "websocket frame exceeds max size",
        ));
    }

    let mask_key = if masked {
        let mut m = [0u8; 4];
        read_exact_mid_frame(stream, &mut m)?;
        Some(m)
    } else {
        None
    };

    let mut payload = vec![0u8; payload_len];
    if payload_len > 0 {
        read_exact_mid_frame(stream, &mut payload)?;
    }
    if let Some(m) = mask_key {
        for (i, b) in payload.iter_mut().enumerate() {
            *b ^= m[i & 3];
        }
    }

    match opcode {
        0x1 => Ok(Some(WsFrameEx::Text(
            String::from_utf8_lossy(&payload).into_owned(),
        ))),
        0x2 => Ok(Some(WsFrameEx::Binary(payload))),
        0x8 => {
            let (code, reason) = if payload.len() >= 2 {
                let code = u16::from_be_bytes([payload[0], payload[1]]);
                let reason = String::from_utf8_lossy(&payload[2..]).into_owned();
                (code, reason)
            } else {
                (1000, String::new())
            };
            Ok(Some(WsFrameEx::Close(code, reason)))
        }
        0x9 => Ok(Some(WsFrameEx::Ping(payload))),
        0xA => Ok(Some(WsFrameEx::Pong(payload))),
        _ => Ok(Some(WsFrameEx::Pong(Vec::new()))),
    }
}

pub(crate) fn write_ws_frame(stream: &mut TcpStream, opcode: u8, payload: &[u8]) -> io::Result<()> {
    let mut header = Vec::with_capacity(10);
    header.push(0x80 | (opcode & 0x0F));
    if payload.len() < 126 {
        header.push(payload.len() as u8);
    } else if payload.len() <= u16::MAX as usize {
        header.push(126);
        header.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    } else {
        header.push(127);
        header.extend_from_slice(&(payload.len() as u64).to_be_bytes());
    }
    stream.write_all(&header)?;
    if !payload.is_empty() {
        stream.write_all(payload)?;
    }
    stream.flush()
}

fn send_ws_json(stream: &mut TcpStream, val: &Value) -> io::Result<()> {
    let bytes = serde_json::to_vec(val)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    write_ws_frame(stream, 0x1, &bytes)
}

pub(crate) fn send_ws_close(stream: &mut TcpStream, code: u16, reason: &str) -> io::Result<()> {
    let mut payload = Vec::with_capacity(2 + reason.len());
    payload.extend_from_slice(&code.to_be_bytes());
    payload.extend_from_slice(reason.as_bytes());
    write_ws_frame(stream, 0x8, &payload)
}

// ------------------------------------------------------------------ Connection Entrypoint

pub fn handle_websocket(
    mut stream: TcpStream,
    state: Arc<ServiceState>,
    path: &str,
    sec_ws_key: &str,
    surface_id: Option<&str>,
) {
    let accept = ws_accept_key(sec_ws_key);
    let resp = format!(
        "HTTP/1.1 101 Switching Protocols\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Accept: {accept}\r\n\r\n"
    );
    if stream.write_all(resp.as_bytes()).is_err() || stream.flush().is_err() {
        return;
    }

    let _ = stream.set_read_timeout(Some(WS_READ_TIMEOUT));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));

    match path {
        "/v1/session" => crate::voice::session_ws::run_native_session_ws(stream, state),
        "/ws" => run_screen_layer_ws(stream, state, surface_id),
        "/v1/xdive-probe" if state.listener_count_within(Duration::from_millis(750)).is_none() => {
            let _ = send_ws_close(&mut stream, 1013, "state unavailable");
        }
        _ => {
            // Exact BrainProcess.probe() contract: Close 1008 with "expected /v1/session"
            let _ = send_ws_close(&mut stream, 1008, "expected /v1/session");
        }
    }
}

struct WsSubscriptionGuard {
    state: Arc<ServiceState>,
    id: u64,
}

impl Drop for WsSubscriptionGuard {
    fn drop(&mut self) {
        self.state.unsubscribe_ws(self.id);
    }
}

fn run_screen_layer_ws(mut stream: TcpStream, state: Arc<ServiceState>, surface_id: Option<&str>) {
    let (sub_id, rx) = state.subscribe_ws_for_surface(surface_id);
    let _sub_guard = WsSubscriptionGuard {
        state: Arc::clone(&state),
        id: sub_id,
    };
    // Emit initial snapshot immediately upon connect
    let snap = state.http_state_snapshot();
    if send_ws_json(&mut stream, &json!({ "type": "state", "state": snap })).is_err() {
        return;
    }

    let _ = stream.set_read_timeout(Some(WS_BROADCAST_POLL));
    let mut last_ping = Instant::now();

    loop {
        while let Ok(frame_json) = rx.try_recv() {
            if write_ws_frame(&mut stream, 0x1, frame_json.as_bytes()).is_err() {
                return;
            }
        }

        match read_ws_frame_ex(&mut stream) {
            Ok(Some(WsFrameEx::Ping(data))) => {
                if write_ws_frame(&mut stream, 0xA, &data).is_err() {
                    break;
                }
            }
            Ok(Some(WsFrameEx::Pong(_))) | Ok(Some(WsFrameEx::Binary(_))) => continue,
            Ok(Some(WsFrameEx::Close(code, _))) => {
                let _ = send_ws_close(&mut stream, code, "");
                break;
            }
            Ok(Some(WsFrameEx::Text(txt))) => {
                let Ok(val) = serde_json::from_str::<Value>(&txt) else {
                    continue;
                };
                let msg_type = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
                match msg_type {
                    "ping" => {
                        let _ = send_ws_json(&mut stream, &json!({ "type": "pong" }));
                    }
                    "desk:event" => {
                        if let Some(obj) = val.as_object() {
                            let event_map = obj
                                .get("event")
                                .and_then(|v| v.as_object())
                                .unwrap_or(obj);
                            let _ = state.append_or_update_desk_event(event_map);
                        }
                    }
                    "desk:send" => {
                        if let Some(obj) = val.as_object() {
                            let send_map = obj
                                .get("payload")
                                .and_then(|v| v.as_object())
                                .unwrap_or(obj);
                            match state.send_desk_message(send_map) {
                                Ok(res) => {
                                    let _ = send_ws_json(
                                        &mut stream,
                                        &json!({ "type": "desk:sent", "ok": true, "value": res }),
                                    );
                                }
                                Err(err) => {
                                    let _ = send_ws_json(
                                        &mut stream,
                                        &json!({ "type": "desk:sent", "ok": false, "error": err.message() }),
                                    );
                                }
                            }
                        }
                    }
                    "item:put" => {
                        if let Some(obj) = val.as_object() {
                            let _ = state.put_placed_item(obj, "screen-layer");
                            let _ = send_ws_json(
                                &mut stream,
                                &json!({ "type": "state", "state": state.http_state_snapshot() }),
                            );
                        }
                    }
                    "item:clear" => {
                        let _ = state.clear_placed_items(&Map::new());
                        let _ = send_ws_json(
                            &mut stream,
                            &json!({ "type": "state", "state": state.http_state_snapshot() }),
                        );
                    }
                    _ => {
                        let _ = send_ws_json(
                            &mut stream,
                            &json!({ "type": "state", "state": state.http_state_snapshot() }),
                        );
                    }
                }
            }
            Ok(None) => break,
            Err(ref e)
                if e.kind() == io::ErrorKind::WouldBlock
                    || e.kind() == io::ErrorKind::TimedOut =>
            {
                if last_ping.elapsed() >= WS_HEARTBEAT_INTERVAL {
                    if write_ws_frame(&mut stream, 0x9, b"hb").is_err() {
                        break;
                    }
                    last_ping = Instant::now();
                }
            }
            Err(_) => break,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::thread;

    #[test]
    fn read_ws_frame_ex_handles_idle_timeout_split_frame_and_fatal_mid_frame_stall() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind ws test listener");
        let addr = listener.local_addr().unwrap();

        let server = thread::spawn(move || {
            let (mut srv, _) = listener.accept().unwrap();
            let idle = Duration::from_millis(80);
            srv.set_read_timeout(Some(idle)).unwrap();

            // 1. Clean 0-byte idle boundary returns WouldBlock/TimedOut and preserves timeout.
            let idle_err = read_ws_frame_ex_with_mid_timeout(&mut srv, Duration::from_secs(2))
                .expect_err("idle wait must time out at 0-byte boundary");
            assert!(
                matches!(
                    idle_err.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                ),
                "unexpected idle error kind: {idle_err:?}"
            );
            assert_eq!(srv.read_timeout().unwrap(), Some(idle));

            // 2. Split frame: byte 0 arrives immediately, rest arrives 150ms later (>80ms idle timeout).
            //    Must parse intact WITHOUT desynchronizing, and restore 80ms timeout on return!
            let frame = read_ws_frame_ex_with_mid_timeout(&mut srv, Duration::from_secs(2))
                .expect("split frame must succeed under mid-frame timeout")
                .expect("expected Some(Text)");
            match frame {
                WsFrameEx::Text(t) => assert_eq!(t, "split-ok"),
                other => panic!("expected Text(\"split-ok\"), got {other:?}"),
            }
            assert_eq!(srv.read_timeout().unwrap(), Some(idle));

            // 3. Stalled mid-frame: byte 0 arrives, remaining header/payload stalls past mid_frame_timeout.
            //    Must return fatal InvalidData (NEVER WouldBlock/TimedOut!) so caller drops connection.
            let stall_err = read_ws_frame_ex_with_mid_timeout(&mut srv, Duration::from_millis(80))
                .expect_err("stalled mid-frame must error");
            assert_eq!(
                stall_err.kind(),
                io::ErrorKind::InvalidData,
                "mid-frame stall must be fatal InvalidData, not resumable timeout: {stall_err:?}"
            );
            assert_eq!(srv.read_timeout().unwrap(), Some(idle));
        });

        let mut client = TcpStream::connect(addr).unwrap();
        let _ = client.set_nodelay(true);
        // Let step 1 time out cleanly at 0-byte boundary.
        thread::sleep(Duration::from_millis(120));

        // Step 2: send a masked client Text frame for "split-ok" split right after byte 0!
        let payload = b"split-ok";
        let mask = [0x12u8, 0x34, 0x56, 0x78];
        let mut wire = vec![0x81u8, 0x80 | (payload.len() as u8)];
        wire.extend_from_slice(&mask);
        for (i, b) in payload.iter().enumerate() {
            wire.push(b ^ mask[i & 3]);
        }
        client.write_all(&wire[..1]).unwrap();
        client.flush().unwrap();
        thread::sleep(Duration::from_millis(150));
        client.write_all(&wire[1..]).unwrap();
        client.flush().unwrap();

        // Step 3: send ONLY byte 0 of next frame and stall!
        client.write_all(&[0x81u8]).unwrap();
        client.flush().unwrap();
        thread::sleep(Duration::from_millis(200));
        drop(client);
        server.join().unwrap();
    }
}
