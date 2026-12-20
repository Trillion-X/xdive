//! `xdive-daemon` — Standalone native arm64 Rust control-socket & loopback HTTP core daemon.

pub mod actors;
pub mod app_status;
pub mod byo;
pub mod cli_ops;
pub mod doctor;
pub mod flow_dispatch;
pub mod harness_attach;
pub mod http;
pub mod hub_control;
pub mod hub_lifecycle;
pub mod hub_ops;
pub mod mcp_ops;
pub mod moment_tours;
pub mod platform;
pub mod proactive;
pub mod profiles;
pub mod screen_layer;
pub mod socket;
pub mod state;
pub mod tours_engine;
pub mod upstream;
pub mod wake;
pub mod wake_seeds;
pub mod ws;

use crate::http::HttpServer;
use crate::socket::SocketServer;
use crate::state::{DaemonConfig, DaemonState};
use crate::upstream::UpstreamSupervisor;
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
    upstream: Option<UpstreamSupervisor>,
    socket_thread: Option<JoinHandle<()>>,
    http_thread: Option<JoinHandle<()>>,
}

impl DaemonHandle {
    pub fn start(config: DaemonConfig) -> io::Result<Self> {
        let socket_path = config.socket_path.clone();
        let http_host = config.http_host.clone();
        let http_port = config.http_port;
        let url_file = config.screen_layer_url_file.clone();
        let upstream_cmd_json = config.upstream_cmd_json.clone();
        let owner_token = config.owner_token.clone();
        let sl_port = config
            .upstream_screen_layer_http
            .as_deref()
            .and_then(|s| s.rsplit_once(':'))
            .and_then(|(_, p)| p.parse::<u16>().ok());

        let state = Arc::new(DaemonState::new(config));
        let shutdown = Arc::new(AtomicBool::new(false));

        let http_server = HttpServer::bind(&http_host, http_port)?;
        let http_addr = http_server.local_addr();
        state.set_actual_http_port(http_addr.port());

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

        let upstream = if let Some(ref raw_cmd) = upstream_cmd_json {
            match UpstreamSupervisor::spawn_from_json(raw_cmd, owner_token.as_deref(), sl_port) {
                Ok(sup) => Some(sup),
                Err(e) => {
                    eprintln!("xdive-daemon upstream spawn warning: {e}");
                    None
                }
            }
        } else {
            None
        };

        Ok(Self {
            state,
            shutdown,
            socket_path,
            http_addr,
            url_file,
            written_url,
            upstream,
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
        if let Some(mut sup) = self.upstream.take() {
            sup.stop();
        }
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
