//! A page laid over the drawing it answers. Only the files in its own folder travel with it.

use crate::screen_pages::content_type_for_path;
use crate::state::{now_iso_utc, ServiceError, ServiceState};
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

const OWN_FOLDER: &str = "The page needs a folder of its own. Put it and the files it uses together there.";
const NEED_PAGE: &str = "Give the full path to an HTML file or a folder with index.html, or the page itself as HTML when you can't write files. \
    In that HTML, name the pictures you got by their full paths, and they come along. Give the page and its files a folder of their own. \
    You can also give an https:// address or a local server with its port.";
const MAX_HTML: usize = 2 * 1024 * 1024;
// Leave room for quotes and newlines escaped in JSON and for the rest of the call.
pub(crate) const MAX_PAGE_REQUEST: usize = 2 * MAX_HTML + 64 * 1024;

/// The name the screen gives a drawing, as distinct from other items on the board.
pub(crate) fn drawing_name(name: &str) -> bool {
    name.strip_prefix("drawing:").is_some_and(|id| id.len() == 8 && id.bytes().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit()))
}

pub(crate) fn drawing(state: &ServiceState, on: Option<&str>, client: &str) -> Result<Value, ServiceError> {
    let mut names = state.chats().names_of_listener(None, Some(client));
    names.push(client.to_owned());
    names.extend(state.session_of(client));
    let mine = |item: &Value| names.iter().any(|name| !name.is_empty() && item["data"]["to_actor_id"] == name.as_str());
    // Whoever has the name was given it, also by the AI that got the drawing and hands the work on.
    if let Some(id) = on {
        if let Some(item) = state.get_placed_item(id).filter(|item| item["kind"] == "drawing") {
            return Ok(item);
        }
    }
    let items = state.snapshot_placed_items();
    // A drawing sent to another chat doesn't turn up in a list of suggestions.
    let drawings = items.iter().filter(|item| item["kind"] == "drawing" && (!item["id"].as_str().is_some_and(drawing_name) || mine(item)));
    if on.is_none() {
        // The drawing may have moved since it was given. The screen dates each handoff in UTC.
        let mine = drawings.clone().filter(|item| mine(item));
        if let Some(item) = mine.max_by(|a, b| a["data"]["given_at"].as_str().cmp(&b["data"]["given_at"].as_str())) {
            return Ok(item.clone());
        }
    }
    let ids: Vec<_> = drawings.filter_map(|item| item["id"].as_str()).collect();
    let why = match on {
        Some(id) => format!("There is no drawing called {id} here."),
        None => "No drawing was given to you.".into(),
    };
    let next = if ids.is_empty() {
        "Ask the person to send you one.".into()
    } else {
        format!("The drawings here are {}. Give the name of the one you mean.", ids.join(", "))
    };
    Err(ServiceError::NotFound(format!("{why} {next}")))
}

/// The picture can extend past the sheet it was drawn on.
pub(crate) fn drawing_place(drawing: &Value) -> &Value {
    let picture = &drawing["data"]["picture_place"];
    if ["x", "y", "width", "height"].iter().all(|key| picture[*key].is_number()) {
        picture
    } else {
        drawing
    }
}

pub(crate) fn show(state: &ServiceState, req: &Map<String, Value>, client: &str) -> Result<Value, ServiceError> {
    let text = |key: &str| req.get(key).and_then(Value::as_str).filter(|s| !s.is_empty());
    let source = text("page").ok_or_else(|| ServiceError::BadRequest(NEED_PAGE.into()))?;
    let drawing = drawing(state, text("on"), client)?;
    let on = drawing["id"].as_str().ok_or_else(|| ServiceError::NotFound("This drawing needs a name.".into()))?;
    // Drawn on a page that is there: that page changes. Else a new one lies where the drawing is.
    let is_there = |id: &&str| state.get_placed_item(id).is_some_and(|item| item["kind"] == "page");
    let id = match drawing["data"]["page"].as_str().filter(is_there) {
        Some(page) => page.to_owned(),
        None => format!("page:{}", on.strip_prefix("drawing:").unwrap_or(on)),
    };
    let inline = source.trim_start().starts_with('<');
    let written;
    let source = if inline {
        if source.len() > MAX_HTML {
            return Err(ServiceError::BadRequest("For more than 2 MB of HTML, put the page in a folder and give its path.".into()));
        }
        written = write_page(state, source).map_err(|e| ServiceError::Internal(format!("Could not save the page: {e}")))?;
        written.to_str().ok_or_else(|| ServiceError::BadRequest(NEED_PAGE.into()))?
    } else {
        source
    };
    let url = address(state, source)?;
    let earlier = earlier_drawings(state, &id, &drawing["data"]);
    let now = now_iso_utc();
    let stored = crate::screen_items_ops::put_on_board(state, client, &id, |previous| {
        let previous = previous.filter(|item| item["kind"] == "page");
        let place = previous.unwrap_or_else(|| drawing_place(&drawing));
        // Every drawing it answers, the newest one last. A page takes only these away.
        let mut seen = HashSet::new();
        let mut answers: Vec<_> = previous.and_then(|item| item["data"]["answers"].as_array()).into_iter().flatten()
            .filter_map(Value::as_str)
            .chain(earlier.iter().map(String::as_str))
            .filter(|&id| id != on && seen.insert(id))
            .collect();
        answers.push(on);
        let version = previous.and_then(|item| item["data"]["version"].as_u64()).unwrap_or(0).saturating_add(1);
        json!({
            "id": id, "item_id": id, "kind": "page", "made_by": client,
            "x": place["x"], "y": place["y"], "width": place["width"], "height": place["height"],
            "layer_path": previous.unwrap_or(&drawing)["layer_path"], "title": text("title").or(previous.and_then(|item| item["title"].as_str())).unwrap_or(""),
            "created_at": previous.and_then(|item| item["created_at"].as_str()).unwrap_or(&now), "updated_at": now,
            "data": {"url": url, "answers": answers, "version": version, "source": source}
        })
    });
    if inline {
        state.tidy_shown_pages();
    }
    // Its address isn't told: with it, an AI that may open no files could read what else lies in that folder.
    Ok(json!({
        "ok": true, "id": id, "on": on, "version": stored["data"]["version"],
        "place": {"x": stored["x"], "y": stored["y"], "width": stored["width"], "height": stored["height"]}
    }))
}

fn earlier_drawings(state: &ServiceState, page: &str, data: &Value) -> Vec<String> {
    let text = |key: &str| data[key].as_str().filter(|s| !s.is_empty());
    let (Some(to), Some(until)) = (text("to_actor_id"), text("given_at")) else { return Vec::new() };
    let items = state.snapshot_placed_items();
    let mut earlier: Vec<_> = items.iter().filter_map(|item| {
        let data = &item["data"];
        let when = data["given_at"].as_str()?;
        if item["kind"] != "drawing" || data["page"] != page || data["to_actor_id"] != to || when.is_empty() || when > until {
            return None;
        }
        Some((when, item["id"].as_str()?))
    }).collect();
    earlier.sort_by_key(|&(when, _)| when);
    earlier.into_iter().map(|(_, id)| id.to_owned()).collect()
}

fn write_page(state: &ServiceState, html: &str) -> io::Result<PathBuf> {
    let pages = state.data_dir_resolved().join("shown-pages");
    fs::DirBuilder::new().recursive(true).mode(0o700).create(&pages)?;
    if !pages.symlink_metadata()?.is_dir() {
        return Err(io::Error::other(OWN_FOLDER));
    }
    let folder = pages.canonicalize()?.join(crate::surfaces_party::random_hex(16));
    fs::DirBuilder::new().mode(0o700).create(&folder)?;
    let index = folder.join("index.html");
    let save = || {
        let html = with_pictures(html, &folder)?;
        File::create_new(&index)?.write_all(html.as_bytes())
    };
    if let Err(error) = save() {
        let _ = fs::remove_dir_all(&folder);
        return Err(error);
    }
    Ok(index)
}

fn with_pictures(html: &str, folder: &Path) -> io::Result<String> {
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from).filter(|p| p.is_absolute()) else {
        return Ok(html.into());
    };
    // Without the slash at its end: with it, a link would count as the folder it leads to.
    let photos = home.join(crate::computer_rpc::GIVEN.trim_end_matches('/'));
    let Some(path) = photos.to_str() else { return Ok(html.into()) };
    if !html.contains(path) || !photos.ancestors().take(2).all(|p| p.symlink_metadata().is_ok_and(|m| m.is_dir())) {
        return Ok(html.into());
    }
    let prefix = format!("{path}/");
    let mut page = String::with_capacity(html.len());
    let mut copied = HashSet::new();
    let mut from = 0;
    for (at, _) in html.match_indices(&prefix) {
        let before = &html[..at];
        let before = before.strip_suffix("file://").unwrap_or(before);
        if !before.is_empty() && !before.ends_with(|c: char| c.is_whitespace() || "'\"=>([,`".contains(c)) {
            continue;
        }
        let rest = &html[at + prefix.len()..];
        let Some(uuid) = rest.get(..36).filter(|s| crate::identities::is_uuid_like(s)) else { continue };
        let suffix = &rest[uuid.len()..];
        let Some(ext) = [".png", ".jpg", ".jpeg"].into_iter().find(|ext| suffix.starts_with(*ext)) else { continue };
        let name = &rest[..uuid.len() + ext.len()];
        let after = &rest[name.len()..];
        if !after.is_empty() && !after.starts_with("/>") && !after.starts_with(|c: char| c.is_whitespace() || "'\"<>),]?#;`".contains(c)) {
            continue;
        }
        if !copied.contains(name) {
            let file = photos.join(name);
            let Ok(info) = file.symlink_metadata() else { continue };
            if !info.is_file() || info.nlink() != 1 {
                continue;
            }
            let Ok(mut picture) = File::options().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(file) else {
                continue;
            };
            let opened = picture.metadata()?;
            if opened.dev() != info.dev() || opened.ino() != info.ino() || opened.nlink() != 1 {
                continue;
            }
            io::copy(&mut picture, &mut File::create_new(folder.join(name))?)?;
            copied.insert(name);
        }
        page.push_str(&html[from..before.len()]);
        page.push_str(name);
        from = at + prefix.len() + name.len();
    }
    page.push_str(&html[from..]);
    Ok(page)
}

fn address(state: &ServiceState, source: &str) -> Result<String, ServiceError> {
    let invalid = || ServiceError::BadRequest(NEED_PAGE.into());
    if let Some((scheme, rest)) = source.split_once("://") {
        let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
        let (host, port) = match authority.rsplit_once(':') {
            Some((host, port)) => (host, port.parse::<u16>().map_err(|_| invalid())?),
            None => (authority, 0),
        };
        if host.is_empty() || authority.contains(['@', '\\']) || source.contains(|c: char| c.is_control() || c.is_whitespace()) {
            return Err(invalid());
        }
        let is_local = matches!(host, "localhost" | "127.0.0.1");
        if is_local && port == state.http_port() {
            return Err(ServiceError::BadRequest("Use a different port for the page, away from xDive.".into()));
        }
        return match scheme {
            "https" => Ok(source.into()),
            "http" if is_local && port != 0 => Ok(source.into()),
            _ => Err(invalid()),
        };
    }

    let path = Path::new(source);
    let (folder, name) = if path.is_dir() {
        (path, "index.html")
    } else {
        let name = path.file_name().and_then(|n| n.to_str()).ok_or_else(invalid)?;
        (path.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new(".")), name)
    };
    let root = folder.canonicalize().map_err(|_| invalid())?;
    let pages = state.data_dir_resolved().join("shown-pages");
    let real_pages = pages.parent().and_then(|p| p.canonicalize().ok()).map(|dir| dir.join("shown-pages"));
    let inside = |base: &Path| folder.strip_prefix(base).is_ok_and(|p| !hidden(p));
    let managed = real_pages.as_deref().is_some_and(|base| {
        root.strip_prefix(base).is_ok_and(|p| !p.as_os_str().is_empty() && !hidden(p)) && (inside(&pages) || inside(base))
    });
    if real_pages.as_ref() == Some(&root) || (!managed && (!own_folder(&root) || hidden(folder))) {
        return Err(ServiceError::BadRequest(OWN_FOLDER.into()));
    }
    let (_, kind) = file_in(&root, name).ok_or_else(invalid)?;
    if !kind.starts_with("text/html") {
        return Err(invalid());
    }
    let key = state.key_for_folder(root);
    Ok(format!("{}/shown/{key}/{}", state.http_url(), crate::device_sync::percent_encode(name)))
}

fn hidden(path: &Path) -> bool {
    path.iter().any(|part| part.as_encoded_bytes().starts_with(b".") && part != ".")
}

fn own_folder(root: &Path) -> bool {
    if root.parent().is_none() || hidden(root) || Path::new("/tmp").canonicalize().is_ok_and(|tmp| tmp == root) {
        return false;
    }
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else { return false };
    let home = home.canonicalize().unwrap_or(home);
    !home.starts_with(root)
        && !["Desktop", "Documents", "Downloads"].iter().any(|name| {
            let dir = home.join(name);
            dir == root || dir.canonicalize().is_ok_and(|real| real == root)
        })
}

/// Follow links within the folder. Check the whole name again after following them, including an index.
fn file_in(root: &Path, name: &str) -> Option<(File, &'static str)> {
    if name.contains(['\\', '\0']) || name.split('/').any(|part| part.starts_with('.')) || name.starts_with('/') {
        return None;
    }
    let mut path = root.join(name);
    if path.is_dir() {
        path.push("index.html");
    }
    let kind = match path.extension()?.to_str()?.to_ascii_lowercase().as_str() {
        "avif" => Some("image/avif"),
        "gif" => Some("image/gif"),
        "woff" => Some("font/woff"),
        "ttf" => Some("font/ttf"),
        "mp4" => Some("video/mp4"),
        "webm" => Some("video/webm"),
        "mp3" => Some("audio/mpeg"),
        "wav" => Some("audio/wav"),
        "glb" => Some("model/gltf-binary"),
        _ => content_type_for_path(&path),
    }?;
    let real = path.canonicalize().ok()?;
    if hidden(real.strip_prefix(root).ok()?) || !real.is_file() {
        return None;
    }
    Some((File::open(&real).ok()?, kind))
}

/// One part of a file, the way a player asks for it: "bytes=0-1", "bytes=500-", or the last ones, "bytes=-500".
fn part(asked: &str, length: u64) -> Option<(u64, u64)> {
    let (from, to) = asked.strip_prefix("bytes=")?.split_once('-')?;
    let (from, to) = match (from.parse::<u64>(), to.parse::<u64>()) {
        (Ok(from), Ok(to)) => (from, to.saturating_add(1).min(length)),
        (Ok(from), Err(_)) if to.is_empty() => (from, length),
        (Err(_), Ok(last)) if from.is_empty() => (length.saturating_sub(last), length),
        _ => return None,
    };
    (from < to).then_some((from, to))
}

/// `range`: the part that was asked for. Without parts, Safari's engine plays no sound and no film.
pub(crate) fn serve(state: &ServiceState, stream: &mut impl Write, path: &str, head: bool, range: Option<&str>) -> io::Result<()> {
    let find = || {
        let (key, rest) = path.split_once('/')?;
        // A plus in the name of a file is a plus.
        file_in(&state.shown_folder(key)?, &crate::http::percent_decode(&rest.replace('+', "%2B")))
    };
    let Some((mut file, kind)) = find() else {
        return stream
            .write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n");
    };
    let length = file.metadata()?.len();
    let part = range.and_then(|asked| part(asked, length));
    let (from, to) = part.unwrap_or((0, length));
    match part {
        Some(_) => write!(stream, "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {from}-{}/{length}\r\n", to - 1)?,
        None => write!(stream, "HTTP/1.1 200 OK\r\n")?,
    }
    write!(stream, "Content-Type: {kind}\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\n\
        Content-Security-Policy: sandbox allow-scripts allow-forms allow-popups allow-pointer-lock allow-modals; frame-ancestors 'self'\r\n\
        X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nCache-Control: no-store\r\n\
        Access-Control-Allow-Origin: null\r\nConnection: close\r\n\r\n", to - from)?;
    if !head {
        file.seek(SeekFrom::Start(from))?;
        io::copy(&mut file.take(to - from), stream)?;
    }
    Ok(())
}
