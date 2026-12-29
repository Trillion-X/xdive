//! Pure-Rust HTTP/1.1 + Chunked + SSE streaming client for the local voice server (`speak_client.py` parity).
//!
//! Zero hardcoded endpoints: every request targets the open-DATA `base_url` configured in `VoiceClientConfig`.
//! Supports:
//! - `say` (`POST /audio/say`, fires `on_headers` immediately upon status+headers arrival)
//! - `hold` (`POST /audio/hold`)
//! - `resume` (`POST /audio/resume`)
//! - `stop` (`POST /audio/stop`, tolerates unreachable server)
//! - `speech_stream` (`POST /audio/speech/stream`, non-blocking chunked or fixed-length PCM/WAV byte stream)
//! - `speech_sse_stream` (`POST /audio/speech/stream`, incremental Server-Sent Events frame parser)
//! - `playback_status` (`GET /audio/playback`)
//! - `voices` (`GET /audio/voices`)
//! - `speed_at` (`GET /audio/speed?path=...`)
//! - `speed_set` (`POST /audio/speed/set`)

use crate::config::VoiceClientConfig;
use crate::error::VoiceClientError;
use percent_encoding::{utf8_percent_encode, NON_ALPHANUMERIC};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::thread;
use std::time::Duration;
use url::Url;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SayResult {
    /// A legacy 200 accepts a line without certifying its hardware output.
    pub spoken: bool,
    #[serde(default)]
    pub audible: bool,
    #[serde(default)]
    pub verified: bool,
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub receipt: Value,
    pub status_code: u16,
    pub detail: Option<String>,
    pub headers: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SseFrame {
    pub event: Option<String>,
    pub id: Option<String>,
    pub data: String,
}

#[derive(Debug, Clone)]
pub struct VoiceServerClient {
    config: VoiceClientConfig,
    parsed_base: Url,
}

impl VoiceServerClient {
    pub fn new(config: VoiceClientConfig) -> Result<Self, VoiceClientError> {
        config.validate()?;
        let parsed_base = Url::parse(config.base_url.trim()).map_err(|e| {
            VoiceClientError::InvalidEndpointUrl {
                url: config.base_url.clone(),
                reason: e.to_string(),
            }
        })?;
        Ok(Self {
            config,
            parsed_base,
        })
    }

    pub fn from_base_url(base_url: impl Into<String>) -> Result<Self, VoiceClientError> {
        Self::new(VoiceClientConfig::with_base_url(base_url))
    }

    pub fn config(&self) -> &VoiceClientConfig {
        &self.config
    }

    fn endpoint_path(&self, suffix: &str) -> String {
        let base_path = self.parsed_base.path().trim_end_matches('/');
        if suffix.starts_with('/') {
            format!("{base_path}{suffix}")
        } else {
            format!("{base_path}/{suffix}")
        }
    }

    fn host_header(&self) -> String {
        let host = self.parsed_base.host_str().unwrap_or("127.0.0.1");
        match self.parsed_base.port() {
            Some(port) => format!("{host}:{port}"),
            None => host.to_string(),
        }
    }

    fn connect(&self, timeout: Duration) -> Result<TcpStream, VoiceClientError> {
        let host = self.parsed_base.host_str().unwrap_or("127.0.0.1");
        let port = self.parsed_base.port_or_known_default().unwrap_or(80);
        let addr_str = format!("{host}:{port}");
        let mut addrs =
            addr_str
                .to_socket_addrs()
                .map_err(|e| VoiceClientError::ConnectionFailed {
                    endpoint: self.config.base_url.clone(),
                    message: e.to_string(),
                })?;
        let sock_addr = addrs.next().ok_or_else(|| VoiceClientError::ConnectionFailed {
            endpoint: self.config.base_url.clone(),
            message: "DNS returned no socket addresses".to_string(),
        })?;
        let stream = TcpStream::connect_timeout(&sock_addr, timeout).map_err(|e| {
            VoiceClientError::ConnectionFailed {
                endpoint: self.config.base_url.clone(),
                message: e.to_string(),
            }
        })?;
        stream.set_read_timeout(Some(timeout))?;
        stream.set_write_timeout(Some(timeout))?;
        let _ = stream.set_nodelay(true);
        Ok(stream)
    }

    fn open_request(
        &self,
        method: &str,
        path_and_query: &str,
        body: Option<&[u8]>,
        extra_headers: &[(&str, &str)],
        timeout: Duration,
    ) -> Result<(u16, BTreeMap<String, String>, BufReader<TcpStream>), VoiceClientError> {
        let mut stream = self.connect(timeout)?;
        let mut req = format!(
            "{method} {path_and_query} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\n",
            self.host_header()
        );
        for (k, v) in extra_headers {
            req.push_str(&format!("{k}: {v}\r\n"));
        }
        if let Some(b) = body {
            req.push_str(&format!("Content-Length: {}\r\n", b.len()));
        }
        req.push_str("\r\n");
        let mut req_bytes = req.into_bytes();
        if let Some(b) = body {
            req_bytes.extend_from_slice(b);
        }
        stream.write_all(&req_bytes)?;
        stream.flush()?;

        let mut reader = BufReader::new(stream);
        let mut status_line = String::new();
        let n = reader.read_line(&mut status_line)?;
        if n == 0 {
            return Err(VoiceClientError::ProtocolError {
                message: "server closed connection before HTTP status line".to_string(),
            });
        }
        let mut parts = status_line.split_whitespace();
        let _http_ver = parts.next();
        let status_code: u16 = parts
            .next()
            .ok_or_else(|| VoiceClientError::ProtocolError {
                message: format!("malformed status line: '{status_line}'"),
            })?
            .parse()
            .map_err(|_| VoiceClientError::ProtocolError {
                message: format!("non-numeric status code in '{status_line}'"),
            })?;

        let mut headers = BTreeMap::new();
        loop {
            let mut line = String::new();
            let read_n = reader.read_line(&mut line)?;
            if read_n == 0 || line == "\r\n" || line == "\n" {
                break;
            }
            let trimmed = line.trim_end_matches(&['\r', '\n'][..]);
            if let Some((k, v)) = trimmed.split_once(':') {
                headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
            }
        }

        Ok((status_code, headers, reader))
    }

    fn read_response_body(
        &self,
        headers: &BTreeMap<String, String>,
        reader: &mut BufReader<TcpStream>,
    ) -> Result<Vec<u8>, VoiceClientError> {
        let mut out = Vec::new();
        self.stream_response_body(headers, reader, |chunk| {
            if out.len() + chunk.len() > self.config.max_response_bytes {
                return Err(VoiceClientError::ResponseTooLarge {
                    actual: out.len() + chunk.len(),
                    max: self.config.max_response_bytes,
                });
            }
            out.extend_from_slice(chunk);
            Ok(())
        })?;
        Ok(out)
    }

    fn stream_response_body<F>(
        &self,
        headers: &BTreeMap<String, String>,
        reader: &mut BufReader<TcpStream>,
        mut on_chunk: F,
    ) -> Result<(), VoiceClientError>
    where
        F: FnMut(&[u8]) -> Result<(), VoiceClientError>,
    {
        let is_chunked = headers
            .get("transfer-encoding")
            .is_some_and(|v| v.to_ascii_lowercase().contains("chunked"));

        if is_chunked {
            loop {
                let mut size_line = String::new();
                let n = reader.read_line(&mut size_line)?;
                if n == 0 {
                    break;
                }
                let size_hex = size_line
                    .trim()
                    .split(';')
                    .next()
                    .unwrap_or("")
                    .trim();
                if size_hex.is_empty() {
                    continue;
                }
                let chunk_len = usize::from_str_radix(size_hex, 16).map_err(|_| {
                    VoiceClientError::ProtocolError {
                        message: format!("invalid chunked size hex: '{size_hex}'"),
                    }
                })?;
                if chunk_len == 0 {
                    // Drain trailing CRLF / trailers
                    let mut trailer = String::new();
                    let _ = reader.read_line(&mut trailer);
                    break;
                }
                let mut remaining = chunk_len;
                let mut buf = [0u8; 8192];
                while remaining > 0 {
                    let want = remaining.min(buf.len());
                    reader.read_exact(&mut buf[..want])?;
                    on_chunk(&buf[..want])?;
                    remaining -= want;
                }
                // Consume chunk-terminating CRLF
                let mut crlf = [0u8; 2];
                let _ = reader.read_exact(&mut crlf);
            }
            return Ok(());
        }

        if let Some(cl_str) = headers.get("content-length") {
            let mut remaining: usize =
                cl_str.parse().map_err(|_| VoiceClientError::ProtocolError {
                    message: format!("invalid content-length: '{cl_str}'"),
                })?;
            let mut buf = [0u8; 8192];
            while remaining > 0 {
                let want = remaining.min(buf.len());
                let n = reader.read(&mut buf[..want])?;
                if n == 0 {
                    break;
                }
                on_chunk(&buf[..n])?;
                remaining -= n;
            }
            return Ok(());
        }

        // Read until EOF
        let mut buf = [0u8; 8192];
        loop {
            let n = reader.read(&mut buf)?;
            if n == 0 {
                break;
            }
            on_chunk(&buf[..n])?;
        }
        Ok(())
    }

    fn execute_with_retry<T, F>(&self, retryable: bool, mut op: F) -> Result<T, VoiceClientError>
    where
        F: FnMut() -> Result<T, VoiceClientError>,
    {
        let attempts = if retryable {
            self.config.max_retries + 1
        } else {
            1
        };
        let mut last_err: Option<VoiceClientError> = None;
        for attempt in 0..attempts {
            match op() {
                Ok(val) => return Ok(val),
                Err(err) => {
                    let should_retry = attempt + 1 < attempts && err.is_retryable();
                    last_err = Some(err);
                    if !should_retry {
                        break;
                    }
                    let backoff = self
                        .config
                        .retry_base_backoff_ms
                        .saturating_mul(1u64 << attempt.min(6));
                    thread::sleep(Duration::from_millis(backoff));
                }
            }
        }
        Err(last_err.unwrap_or_else(|| VoiceClientError::ProtocolError {
            message: "retry loop exited without error".to_string(),
        }))
    }

    /// `POST /audio/say` — fires `on_headers` as soon as the server sends its status/headers.
    pub fn say<F>(
        &self,
        text: &str,
        voice: Option<&str>,
        mut on_headers: Option<F>,
    ) -> Result<SayResult, VoiceClientError>
    where
        F: FnMut(&BTreeMap<String, String>),
    {
        let body = match voice.filter(|v| !v.is_empty()) {
            Some(v) => json!({ "input": text, "voice": v }),
            None => json!({ "input": text }),
        };
        let payload = serde_json::to_vec(&body)?;
        let path = self.endpoint_path("/audio/say");
        let timeout = Duration::from_millis(self.config.say_timeout_ms);
        let (status, headers, mut reader) = self.open_request(
            "POST",
            &path,
            Some(&payload),
            &[("Content-Type", "application/json")],
            timeout,
        )?;
        if let Some(cb) = on_headers.as_mut() {
            cb(&headers);
        }
        let bytes = self.read_response_body(&headers, &mut reader)?;
        let receipt: Value = serde_json::from_slice(&bytes).unwrap_or_default();
        let route = &receipt["output_route"];
        let system_muted = route["system_muted"].as_bool();
        let system_volume = route["system_volume"].as_f64();
        let effective_volume = receipt["effective_volume"].as_f64();
        let audible = (200..300).contains(&status)
            && receipt["audible"] == true && receipt["backend"] == "coreaudio"
            && receipt["stopped"] != true && receipt["ok"] != false
            && receipt["error"].is_null() && receipt["error_code"].is_null()
            && receipt["interrupted_by"].is_null() && route["alive"] == true
            && system_muted == Some(false) && route["is_virtual"] != true && receipt["partial"] != true
            && route["device_uid"].as_str().is_some_and(|uid| !uid.is_empty())
            && (receipt["target_uid"].is_null() || receipt["target_uid"] == route["device_uid"])
            && receipt["request_volume"].as_f64().is_none_or(|v| v > 0.)
            && system_volume.is_some_and(|v| v > 0.)
            && effective_volume.is_some_and(|v| v > 0.)
            && receipt["rendered_ratio"].as_f64().is_some_and(|v| v >= 0.9)
            && receipt["expected_frames"].as_u64().is_some_and(|n| n > 0
                && receipt["rendered_frames"].as_u64().is_some_and(|r| r as f64 / n as f64 >= 0.9));
        let legacy = status == 200 && (receipt.is_object() || bytes == b"ok" || bytes.is_empty())
            && receipt["ok"] != false && receipt["stopped"] != true && receipt["stopped_early"] != true
            && receipt["error"].is_null() && receipt["error_code"].is_null() && receipt["interrupted_by"].is_null()
            && receipt["partial"] != true && receipt["audible"].is_null() && receipt["output_route"].is_null()
            && receipt["rendered_frames"].is_null() && receipt["expected_frames"].is_null()
            && !matches!(receipt["backend"].as_str(), Some("coreaudio" | "stream" | "mute"));
        let spoken = audible;
        let state = if audible { "rendered_audible" } else if legacy { "dispatched_to_sink" }
            else if (200..300).contains(&status) { "rendered_unverified_or_mismatch" } else { "failed" };
        let detail = (!audible).then(|| {
            if legacy { return "unverified_legacy_server".to_owned(); }
            if receipt["backend"] == "coreaudio" && receipt["error_code"].is_null() && receipt["error"].is_null() {
                if system_muted.is_none() { return "mute_state_unknown".to_owned(); }
                if system_volume.is_none() || effective_volume.is_none() { return "volume_state_unknown".to_owned(); }
            }
            ["error_code", "error", "interrupted_by", "audible_reason"].iter()
                .find_map(|key| receipt[*key].as_str().filter(|s| *s != "rendered"))
                .map(str::to_owned).unwrap_or_else(|| format!("Playback unverified (HTTP {status})"))
        });
        Ok(SayResult { spoken, audible, verified: audible, state: state.into(), receipt, status_code: status, detail, headers })
    }

    /// `POST /audio/hold` — pause the line currently playing without dropping queued sentences.
    pub fn hold(&self) -> Result<Value, VoiceClientError> {
        self.post_json_endpoint("/audio/hold", None, self.config.control_timeout_ms, true)
    }

    /// `POST /audio/resume` — resume a held line from where it paused.
    pub fn resume(&self) -> Result<Value, VoiceClientError> {
        self.post_json_endpoint("/audio/resume", None, self.config.control_timeout_ms, true)
    }

    /// `POST /audio/stop` — silences the playing line; an unreachable server is not an error.
    pub fn stop(&self) {
        let _ = self.stop_checked();
    }

    /// Checked version of `stop` returning connection/HTTP errors explicitly.
    pub fn stop_checked(&self) -> Result<u16, VoiceClientError> {
        let path = self.endpoint_path("/audio/stop");
        let timeout = Duration::from_millis(self.config.control_timeout_ms);
        let (status, headers, mut reader) = self.open_request("POST", &path, Some(b""), &[], timeout)?;
        let _ = self.read_response_body(&headers, &mut reader);
        Ok(status)
    }

    /// `POST /audio/speech/stream` — non-blocking audio chunk stream (`pcm` or `wav`) for direct CoreAudio playback.
    pub fn speech_stream<H, C>(
        &self,
        text: &str,
        voice: Option<&str>,
        response_format: &str,
        mut on_headers: Option<H>,
        mut on_chunk: C,
    ) -> Result<usize, VoiceClientError>
    where
        H: FnMut(&BTreeMap<String, String>),
        C: FnMut(&[u8]) -> Result<(), VoiceClientError>,
    {
        let fmt = if response_format.trim().is_empty() {
            "pcm"
        } else {
            response_format.trim()
        };
        let body = match voice.filter(|v| !v.is_empty()) {
            Some(v) => json!({ "input": text, "response_format": fmt, "voice": v }),
            None => json!({ "input": text, "response_format": fmt }),
        };
        let payload = serde_json::to_vec(&body)?;
        let path = self.endpoint_path("/audio/speech/stream");
        let timeout = Duration::from_millis(self.config.say_timeout_ms);
        let (status, headers, mut reader) = self.open_request(
            "POST",
            &path,
            Some(&payload),
            &[("Content-Type", "application/json")],
            timeout,
        )?;
        if status < 200 || status >= 300 {
            let err_bytes = self.read_response_body(&headers, &mut reader).unwrap_or_default();
            return Err(VoiceClientError::HttpStatus {
                status,
                detail: String::from_utf8_lossy(&err_bytes).chars().take(200).collect(),
            });
        }
        if let Some(cb) = on_headers.as_mut() {
            cb(&headers);
        }
        let mut total = 0usize;
        self.stream_response_body(&headers, &mut reader, |chunk| {
            if !chunk.is_empty() {
                total += chunk.len();
                on_chunk(chunk)?;
            }
            Ok(())
        })?;
        Ok(total)
    }

    /// `POST /audio/speech/stream` with `Accept: text/event-stream` — incremental SSE frame reader.
    pub fn speech_sse_stream<H, E>(
        &self,
        text: &str,
        voice: Option<&str>,
        response_format: &str,
        mut on_headers: Option<H>,
        mut on_event: E,
    ) -> Result<usize, VoiceClientError>
    where
        H: FnMut(&BTreeMap<String, String>),
        E: FnMut(SseFrame) -> Result<(), VoiceClientError>,
    {
        let fmt = if response_format.trim().is_empty() {
            "pcm"
        } else {
            response_format.trim()
        };
        let body = match voice.filter(|v| !v.is_empty()) {
            Some(v) => json!({ "input": text, "response_format": fmt, "voice": v }),
            None => json!({ "input": text, "response_format": fmt }),
        };
        let payload = serde_json::to_vec(&body)?;
        let path = self.endpoint_path("/audio/speech/stream");
        let timeout = Duration::from_millis(self.config.say_timeout_ms);
        let (status, headers, mut reader) = self.open_request(
            "POST",
            &path,
            Some(&payload),
            &[
                ("Content-Type", "application/json"),
                ("Accept", "text/event-stream"),
            ],
            timeout,
        )?;
        if status < 200 || status >= 300 {
            let err_bytes = self.read_response_body(&headers, &mut reader).unwrap_or_default();
            return Err(VoiceClientError::HttpStatus {
                status,
                detail: String::from_utf8_lossy(&err_bytes).chars().take(200).collect(),
            });
        }
        if let Some(cb) = on_headers.as_mut() {
            cb(&headers);
        }

        let mut parser = SseParser::default();
        let mut count = 0usize;
        self.stream_response_body(&headers, &mut reader, |chunk| {
            for frame in parser.feed(chunk) {
                count += 1;
                on_event(frame)?;
            }
            Ok(())
        })?;
        if let Some(frame) = parser.finish() {
            count += 1;
            on_event(frame)?;
        }
        Ok(count)
    }

    /// `GET /audio/playback` — current playback backend, hold state, epoch generation, and latency.
    pub fn playback_status(&self) -> Option<Value> {
        let path = self.endpoint_path("/audio/playback");
        let timeout = Duration::from_millis(self.config.status_timeout_ms);
        let res = self.execute_with_retry(true, || {
            let (status, headers, mut reader) = self.open_request("GET", &path, None, &[], timeout)?;
            if status != 200 {
                return Err(VoiceClientError::HttpStatus {
                    status,
                    detail: "playback status non-200".to_string(),
                });
            }
            let raw = self.read_response_body(&headers, &mut reader)?;
            let parsed: Value = serde_json::from_slice(&raw)?;
            Ok(parsed)
        });
        res.ok()
    }

    /// `GET /audio/voices` — returns `[{id, name, default, sex}]` filtered to objects with string `id`.
    pub fn voices(&self) -> Option<Vec<Value>> {
        let path = self.endpoint_path("/audio/voices");
        let timeout = Duration::from_millis(self.config.status_timeout_ms);
        let res = self.execute_with_retry(true, || {
            let (status, headers, mut reader) = self.open_request("GET", &path, None, &[], timeout)?;
            if status != 200 {
                return Err(VoiceClientError::HttpStatus {
                    status,
                    detail: "voices non-200".to_string(),
                });
            }
            let raw = self.read_response_body(&headers, &mut reader)?;
            let parsed: Value = serde_json::from_slice(&raw)?;
            Ok(parsed)
        });
        let val = res.ok()?;
        let rows = val.get("voices")?.as_array()?;
        Some(
            rows.iter()
                .filter(|v| v.as_object().and_then(|m| m.get("id")).and_then(Value::as_str).is_some())
                .cloned()
                .collect(),
        )
    }

    /// `GET /audio/speed?path=...` — returns the server's current effective speed for `path`.
    pub fn speed_at(&self, speed_path: &str) -> Result<f64, VoiceClientError> {
        let encoded = utf8_percent_encode(speed_path, NON_ALPHANUMERIC).to_string();
        let path = format!("{}?path={encoded}", self.endpoint_path("/audio/speed"));
        let timeout = Duration::from_millis(self.config.speed_timeout_ms);
        self.execute_with_retry(true, || {
            let (status, headers, mut reader) = self.open_request("GET", &path, None, &[], timeout)?;
            let raw = self.read_response_body(&headers, &mut reader)?;
            if status < 200 || status >= 300 {
                return Err(VoiceClientError::HttpStatus {
                    status,
                    detail: String::from_utf8_lossy(&raw).chars().take(200).collect(),
                });
            }
            let parsed: Value = serde_json::from_slice(&raw)?;
            let speed = parsed
                .get("speed")
                .and_then(Value::as_f64)
                .filter(|s| s.is_finite() && *s > 0.0)
                .ok_or_else(|| VoiceClientError::ProtocolError {
                    message: "response JSON missing positive numeric 'speed'".to_string(),
                })?;
            Ok(speed)
        })
    }

    /// `POST /audio/speed/set` — writes one speed row and returns `{path, speed, group}`.
    /// Only retries idempotent ops (`"set"`, `"join"`); relative ops (`"faster"`, `"slower"`) never retry.
    pub fn speed_set(&self, body: &Value) -> Result<Value, VoiceClientError> {
        let is_idempotent = matches!(
            body.get("op").and_then(Value::as_str),
            Some("set" | "join")
        );
        self.post_json_endpoint(
            "/audio/speed/set",
            Some(body),
            self.config.control_timeout_ms,
            is_idempotent,
        )
    }

    fn post_json_endpoint(
        &self,
        suffix: &str,
        body: Option<&Value>,
        timeout_ms: u64,
        retryable: bool,
    ) -> Result<Value, VoiceClientError> {
        let payload = match body {
            Some(v) => serde_json::to_vec(v)?,
            None => Vec::new(),
        };
        let path = self.endpoint_path(suffix);
        let timeout = Duration::from_millis(timeout_ms);
        self.execute_with_retry(retryable, || {
            let extra: &[(&str, &str)] = if body.is_some() {
                &[("Content-Type", "application/json")]
            } else {
                &[]
            };
            let (status, headers, mut reader) =
                self.open_request("POST", &path, Some(&payload), extra, timeout)?;
            let raw = self.read_response_body(&headers, &mut reader)?;
            if status < 200 || status >= 300 {
                return Err(VoiceClientError::HttpStatus {
                    status,
                    detail: String::from_utf8_lossy(&raw).chars().take(200).collect(),
                });
            }
            let parsed: Value = serde_json::from_slice(&raw)?;
            Ok(parsed)
        })
    }
}

/// Incremental UTF-8 Server-Sent Events (SSE) parser (byte-buffered until `\n` so multi-byte UTF-8 never corrupts across chunks).
#[derive(Default)]
pub struct SseParser {
    buf: Vec<u8>,
    event: Option<String>,
    id: Option<String>,
    data_lines: Vec<String>,
}

impl SseParser {
    pub fn feed(&mut self, bytes: &[u8]) -> Vec<SseFrame> {
        self.buf.extend_from_slice(bytes);
        let mut frames = Vec::new();
        while let Some(pos) = self.buf.iter().position(|&b| b == b'\n') {
            let mut line_bytes: Vec<u8> = self.buf.drain(..=pos).collect();
            line_bytes.pop(); // strip '\n'
            if line_bytes.last() == Some(&b'\r') {
                line_bytes.pop();
            }
            let line = String::from_utf8_lossy(&line_bytes);
            if line.is_empty() {
                if let Some(frame) = self.flush_frame() {
                    frames.push(frame);
                }
            } else if !line.starts_with(':') {
                let (field, val) = match line.split_once(':') {
                    Some((k, v)) => (k, v.strip_prefix(' ').unwrap_or(v)),
                    None => (line.as_ref(), ""),
                };
                match field {
                    "event" => self.event = Some(val.to_string()),
                    "id" => self.id = Some(val.to_string()),
                    "data" => self.data_lines.push(val.to_string()),
                    _ => {}
                }
            }
        }
        frames
    }

    pub fn finish(&mut self) -> Option<SseFrame> {
        if !self.buf.is_empty() {
            let mut leftover = std::mem::take(&mut self.buf);
            if leftover.last() == Some(&b'\r') {
                leftover.pop();
            }
            let line = String::from_utf8_lossy(&leftover);
            if let Some((field, val)) = line.split_once(':') {
                let v = val.strip_prefix(' ').unwrap_or(val);
                if field == "data" {
                    self.data_lines.push(v.to_string());
                }
            }
        }
        self.flush_frame()
    }

    fn flush_frame(&mut self) -> Option<SseFrame> {
        if self.data_lines.is_empty() && self.event.is_none() && self.id.is_none() {
            return None;
        }
        let data = self.data_lines.join("\n");
        self.data_lines.clear();
        Some(SseFrame {
            event: self.event.take(),
            id: self.id.take(),
            data,
        })
    }
}
