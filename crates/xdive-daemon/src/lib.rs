//! `xdive-daemon` — Standalone native arm64 Rust control-socket & loopback HTTP core daemon.

pub mod action_ladder;
pub mod actors;
pub mod app_status;
pub mod byo;
pub mod check_verifier;
pub mod cli_ops;
pub mod computer_rpc;
pub mod coordinator;
pub mod device_sync;
pub mod doctor;
pub mod element_store;
pub mod flow_dispatch;
pub mod flow_engine;
pub mod harness_attach;
pub mod http;
pub mod hub_control;
pub mod hub_lifecycle;
pub mod hub_ops;
pub mod instructions;
pub mod litert_coreai;
pub mod mcp_ops;
pub mod mcp_stdio;
pub mod moment_tours;
pub mod platform;
pub mod proactive;
pub mod profiles;
pub mod routines;
pub mod screen_audio_share;
pub mod screen_drafts;
pub mod screen_items_ops;
pub mod screen_layer;
pub mod screen_pages;
pub mod screen_safety_a11y;
pub mod socket;
pub mod sound_gestures;
pub mod state;
pub mod stickers_media;
pub mod surfaces_party;
pub mod target_resolver;
pub mod tours_engine;
pub mod voice;
pub mod wake;
pub mod wake_seeds;
pub mod ws;

use crate::http::HttpServer;
use crate::socket::SocketServer;
use crate::state::{DaemonConfig, DaemonState};
use std::fs;
use std::io;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};

pub struct DaemonHandle {
    state: Arc<DaemonState>,
    shutdown: Arc<AtomicBool>,
    socket_path: PathBuf,
    http_addr: SocketAddr,
    url_file: Option<PathBuf>,
    written_url: Option<String>,
    socket_thread: Option<JoinHandle<()>>,
    http_thread: Option<JoinHandle<()>>,
}

impl DaemonHandle {
    pub fn start(config: DaemonConfig) -> io::Result<Self> {
        let socket_path = config.socket_path.clone();
        let http_host = config.http_host.clone();
        let http_port = config.http_port;
        let url_file = config.screen_layer_url_file.clone();

        let state = Arc::new(DaemonState::new(config));
        let shutdown = Arc::new(AtomicBool::new(false));

        let http_server = HttpServer::bind(&http_host, http_port)?;
        let http_addr = http_server.local_addr();
        state.set_actual_http_port(http_addr.port());

        // Immediately warm loopback Splash (:8181) weights + static KV prefix in the background
        // at daemon startup so the user's very first voice or chat turn hits warm TTFT (~36-55ms).
        if http_port > 0 || std::env::var("XDIVE_COORDINATOR_KEEP_WARM").as_deref() == Ok("1") {
            state.coordinator_runtime().start_background_keep_warm();
        }

        let socket_server = SocketServer::bind(socket_path.clone())?;

        let st_sock = Arc::clone(&state);
        let sd_sock = Arc::clone(&shutdown);
        let socket_thread = thread::Builder::new()
            .name("xdive-sock-accept".to_string())
            .spawn(move || socket_server.run(st_sock, sd_sock))?;

        let st_http = Arc::clone(&state);
        let sd_http = Arc::clone(&shutdown);
        let http_thread = thread::Builder::new()
            .name("xdive-http-accept".to_string())
            .spawn(move || http_server.run(st_http, sd_http))?;

        let mut written_url = None;
        if let Some(ref uf) = url_file {
            if let Some(parent) = uf.parent() {
                let _ = fs::create_dir_all(parent);
            }
            let u = format!("http://{http_addr}\n");
            if fs::write(uf, &u).is_ok() {
                written_url = Some(u);
            }
        }

        Ok(Self {
            state,
            shutdown,
            socket_path,
            http_addr,
            url_file,
            written_url,
            socket_thread: Some(socket_thread),
            http_thread: Some(http_thread),
        })
    }

    pub fn state(&self) -> &Arc<DaemonState> {
        &self.state
    }

    pub fn shutdown_flag(&self) -> Arc<AtomicBool> {
        Arc::clone(&self.shutdown)
    }

    pub fn socket_path(&self) -> &Path {
        &self.socket_path
    }

    pub fn http_addr(&self) -> SocketAddr {
        self.http_addr
    }

    pub fn http_port(&self) -> u16 {
        self.http_addr.port()
    }

    pub fn stop(&mut self) {
        if let (Some(ref uf), Some(ref ours)) = (&self.url_file, &self.written_url) {
            if fs::read_to_string(uf).ok().as_deref() == Some(ours.as_str()) {
                let _ = fs::remove_file(uf);
            }
        }
        self.shutdown.store(true, Ordering::Release);
        // Unblock blocking accept() calls immediately on shutdown
        let _ = std::os::unix::net::UnixStream::connect(&self.socket_path);
        let _ = std::net::TcpStream::connect(self.http_addr);
        if let Some(h) = self.socket_thread.take() {
            let _ = h.join();
        }
        if let Some(h) = self.http_thread.take() {
            let _ = h.join();
        }
    }
}

impl Drop for DaemonHandle {
    fn drop(&mut self) {
        self.stop();
    }
}
