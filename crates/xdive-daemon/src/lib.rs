//! `xdive-daemon` — Standalone native arm64 Rust control-socket & loopback HTTP core daemon.

pub mod http;
pub mod socket;
pub mod state;
pub mod ws;

use crate::http::HttpServer;
use crate::socket::SocketServer;
use crate::state::{DaemonConfig, DaemonState};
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
    socket_thread: Option<JoinHandle<()>>,
    http_thread: Option<JoinHandle<()>>,
}

impl DaemonHandle {
    pub fn start(config: DaemonConfig) -> io::Result<Self> {
        let socket_path = config.socket_path.clone();
        let http_host = config.http_host.clone();
        let http_port = config.http_port;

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

        Ok(Self {
            state,
            shutdown,
            socket_path,
            http_addr,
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
