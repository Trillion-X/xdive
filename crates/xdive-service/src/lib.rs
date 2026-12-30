//! `xdive-service` — Standalone native arm64 Rust control-socket & loopback HTTP core service.

pub mod action_ladder;
pub mod actors;
pub mod app_notes;
pub mod app_status;
pub mod at_work;
pub mod by_hand;
pub mod change_ai;
pub mod chats;
pub mod check_verifier;
pub mod cli_ops;
pub mod computer_rpc;
pub mod context_pointer;
mod cut_off;
pub mod decision_exec;
pub mod device_sync;
pub mod output_router;
pub mod visual_sources;
pub mod doctor;
mod doors;
pub mod element_store;
pub mod endpoint_cfg;
pub mod flow_dispatch;
pub mod harness_attach;
pub mod http;
pub mod hub_control;
pub mod hub_lifecycle;
pub mod hub_ops;
pub mod identities;
pub mod lists;
pub mod litert_coreai;
pub mod live_half;
mod within;
mod acp;
pub mod live_pictures;
pub mod look_up;
pub mod mcp_ops;
pub mod mcp_stdio;
pub mod mcp_web;
pub mod memory_store;
pub mod moments;
pub mod on_your_screen;
pub mod owner_rules;
pub mod compiled_bindings;
pub mod window_policy;
pub mod user_settings;
pub mod platform;
pub mod profiles;
pub mod programs;
pub mod screen_audio_share;
pub mod screen_drafts;
mod activity_field;
pub mod screen_items_ops;
pub mod screen_layer;
pub mod screen_pages;
pub mod screen_safety_a11y;
pub mod grants;
pub mod shared_tools;
mod shown;
pub mod socket;
pub mod sound_gestures;
pub mod state;
pub mod stickers_media;
pub mod room_bridge;
pub mod said;
pub mod surfaces_party;
pub mod target_resolver;
pub mod title_resolver;
pub mod tours;
pub mod voice;
pub mod wake;
pub mod ws;

use crate::http::HttpServer;
use crate::socket::SocketServer;
use crate::state::{ServiceConfig, ServiceState};
use std::fs;
use std::io;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};

pub struct ServiceHandle {
    state: Arc<ServiceState>,
    shutdown: Arc<AtomicBool>,
    socket_path: PathBuf,
    http_addr: SocketAddr,
    url_file: Option<PathBuf>,
    written_url: Option<String>,
    socket_thread: Option<JoinHandle<()>>,
    http_thread: Option<JoinHandle<()>>,
    keeper: Option<crate::on_your_screen::Keeper>,
}

impl ServiceHandle {
    pub fn start(config: ServiceConfig) -> io::Result<Self> {
        crate::voice::thinks_with::take_the_keys_of_servers();
        let socket_path = config.socket_path.clone();
        let http_host = config.http_host.clone();
        let http_port = config.http_port;
        let url_file = config.screen_layer_url_file.clone();

        let state = Arc::new(ServiceState::new(config));
        state.surfaces_party().attach_owner(Arc::downgrade(&state));
        let keeper = crate::on_your_screen::Keeper::start(Arc::clone(&state))?;
        let shutdown = Arc::new(AtomicBool::new(false));

        let http_server = HttpServer::bind(&http_host, http_port)?;
        let http_addr = http_server.local_addr();
        state.set_actual_http_port(http_addr.port());

        let socket_server = SocketServer::bind(socket_path.clone())?;
        crate::live_half::clears_papers(&state);

        if let Err(err) = crate::mcp_stdio::migrate_saved_catalog(&state.data_dir_resolved()) {
            eprintln!("[xdive] saved tool catalog migration: {err}");
        }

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

        crate::at_work::start(Arc::clone(&state), Arc::clone(&shutdown))?;
        let routing = Arc::downgrade(&state);
        let stopping = Arc::clone(&shutdown);
        thread::Builder::new().name("xdive-output".into()).spawn(move || {
            let mut previous_loss = None;
            while !stopping.load(std::sync::atomic::Ordering::Acquire) {
                let Some(state) = routing.upgrade() else { break };
                if let Some(payload) = state.device_sync().poll_output_change(&mut previous_loss) {
                    state.broadcast_ws(&serde_json::json!({"type":"devices.attention_changed","payload":payload}));
                }
                state.resume_waiting_speech();
                drop(state);
                thread::sleep(std::time::Duration::from_millis(500));
            }
        })?;
        crate::lists::arrive::start(Arc::clone(&state), Arc::clone(&shutdown))?;
        crate::moments::start(&state, Arc::clone(&shutdown))?;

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
            keeper: Some(keeper),
        })
    }

    pub fn state(&self) -> &Arc<ServiceState> {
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
        self.state.moments().save();
        // Unblock blocking accept() calls immediately on shutdown
        let _ = std::os::unix::net::UnixStream::connect(&self.socket_path);
        let _ = std::net::TcpStream::connect(self.http_addr);
        if let Some(h) = self.socket_thread.take() {
            let _ = h.join();
        }
        if let Some(h) = self.http_thread.take() {
            let _ = h.join();
        }
        if let Some(keeper) = self.keeper.take() {
            keeper.end();
        }
    }
}

impl Drop for ServiceHandle {
    fn drop(&mut self) {
        self.stop();
    }
}
