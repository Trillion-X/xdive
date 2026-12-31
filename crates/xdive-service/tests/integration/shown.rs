use super::*;
use std::os::unix::fs::{symlink, PermissionsExt};

fn drawing(h: &TempHarness, id: &str, to: &str) {
    let item = json!({
        "kind": "drawing", "id": id, "x": 20, "y": 30, "width": 400, "height": 200,
        "layer_path": "desk", "data": {"to_actor_id": to}
    });
    assert_eq!(http_request(h.http_port(), "POST", "/api/items", Some(&item)).0, 200);
}

fn call(h: &TempHarness, args: Value) -> Result<Value, String> {
    let ask = json!({"jsonrpc":"2.0", "id":1, "method":"tools/call",
        "params":{"name":"act", "arguments":{"action":"show","input":args}}});
    let (code, reply) = http_request(h.http_port(), "POST", "/mcp", Some(&ask));
    assert_eq!(code, 200);
    let result = &reply["result"];
    let said = result["content"][0]["text"].as_str().unwrap();
    if result["isError"] == true {
        Err(said.into())
    } else {
        Ok(serde_json::from_str(said).unwrap())
    }
}

fn page(h: &TempHarness) -> PathBuf {
    drawing(h, "drawing:one", "other");
    let folder = h.dir.join("site");
    fs::create_dir(&folder).unwrap();
    fs::write(folder.join("index.html"), "the page").unwrap();
    folder
}

fn show(h: &TempHarness, source: &Path) -> String {
    call(h, json!({"on":"drawing:one","page":source})).unwrap();
    url(h).strip_prefix(&h.service.state().http_url()).unwrap().into()
}

/// Where the page stands, as the app reads it from the board. No AI is told.
fn url(h: &TempHarness) -> String {
    h.service.state().get_placed_item("page:one").unwrap()["data"]["url"].as_str().unwrap().into()
}

fn request(h: &TempHarness, method: &str, path: &str, headers: &str) -> (u16, String, String) {
    let mut stream = TcpStream::connect(h.service.http_addr()).unwrap();
    stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    write!(stream, "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{}\r\n{headers}Connection: close\r\n\r\n", h.http_port())
        .unwrap();
    let mut raw = String::new();
    stream.read_to_string(&mut raw).unwrap();
    let (head, body) = raw.split_once("\r\n\r\n").unwrap();
    (head.split_whitespace().nth(1).unwrap().parse().unwrap(), head.into(), body.into())
}

#[test]
fn file_in_the_drawings_place() {
    let h = TempHarness::start(false);
    let file = page(&h).join("a + b#1.html");
    fs::write(&file, "hello").unwrap();
    let (_, events) = h.service.state().subscribe_ws();
    let answer = call(
        &h,
        json!({"page":file, "on":"drawing:one", "title":"First look",
        "made_by":"other","actor_id":"other","client":"other"}),
    )
    .unwrap();
    assert_eq!(
        answer,
        json!({"ok":true, "on":"drawing:one", "id":"page:one", "version":1, "place":{"x":20,"y":30,"width":400,"height":200}}),
        "and not where its files can be read"
    );
    let placed = h.service.state().get_placed_item("page:one").unwrap();
    assert_eq!(placed["kind"], "page");
    let actor = placed["made_by"].as_str().unwrap();
    let history = h.service.state().screen_items_store().read().unwrap();
    assert_eq!(history.undo_stacks[actor].last().unwrap().current.as_ref(), Some(&placed));
    drop(history);
    assert_eq!(placed["title"], "First look");
    assert_eq!(placed["layer_path"], "desk");
    assert!(placed["made_by"].as_str().unwrap().starts_with("mcp_web_"));
    assert_eq!(placed["data"], json!({"answers":["drawing:one"], "version":1, "source":file, "url":url(&h)}));
    assert!(events
        .try_iter()
        .any(|event| serde_json::from_str::<Value>(&event).unwrap() == json!({"type":"item:put", "item":placed})));
    let address = url(&h);
    let path = address.strip_prefix(&h.service.state().http_url()).unwrap();
    assert!(path.starts_with("/shown/") && path.split('/').nth(2).unwrap().len() >= 32);
    assert_eq!(request(&h, "GET", path, "").2, "hello");
}

#[test]
fn next_version_keeps_the_new_place() {
    let h = TempHarness::start(false);
    let folder = page(&h);
    let path = show(&h, &folder);
    for change in [
        json!({"action":"move","id":"page:one","x":4,"y":5,"layer_path":"second"}),
        json!({"action":"resize","id":"page:one","width":123,"height":456}),
    ] {
        assert_eq!(http_request(h.http_port(), "POST", "/api/items", Some(&change)).0, 200);
    }
    let answer = call(&h, json!({"on":"drawing:one","page":folder.join("index.html")})).unwrap();
    assert_eq!(answer["id"], "page:one");
    assert_eq!(answer["version"], 2);
    assert_eq!(answer["place"], json!({"x":4.0,"y":5.0,"width":123.0,"height":456.0}));
    assert_eq!(url(&h), format!("{}{path}", h.service.state().http_url()));
    assert_eq!(h.service.state().get_placed_item("page:one").unwrap()["layer_path"], "second");
}

#[test]
fn a_drawing_on_a_page_changes_that_page() {
    let h = TempHarness::start(false);
    let folder = page(&h);
    call(&h, json!({"on":"drawing:one", "page":folder, "title":"First look"})).unwrap();
    let on_it = |id: &str, page: &str| {
        let item = json!({"kind":"drawing", "id":id, "x":60, "y":70, "width":90, "height":80, "data":{"page":page}});
        assert_eq!(http_request(h.http_port(), "POST", "/api/items", Some(&item)).0, 200);
        call(&h, json!({"on":id, "page":folder})).unwrap()
    };
    let answer = on_it("drawing:two", "page:one");
    assert_eq!((&answer["id"], &answer["version"], &answer["on"]), (&json!("page:one"), &json!(2), &json!("drawing:two")));
    assert_eq!(answer["place"], json!({"x":20,"y":30,"width":400,"height":200}));
    assert_eq!(h.service.state().get_placed_item("page:one").unwrap()["title"], "First look");
    assert_eq!(on_it("drawing:three", "page:gone")["id"], "page:three", "that page is gone, so a new one comes");
    assert_eq!(h.service.state().snapshot_placed_items().iter().filter(|item| item["kind"] == "page").count(), 2);
}

#[test]
fn what_it_drew_goes_when_its_page_comes() {
    let h = TempHarness::start(false);
    let folder = page(&h);
    show(&h, &folder);
    let change = json!({"action":"move","id":"page:one","x":-125,"y":5});
    assert_eq!(http_request(h.http_port(), "POST", "/api/items", Some(&change)).0, 200);
    let (tell, told) = std::sync::mpsc::channel::<String>();
    let state = std::sync::Arc::clone(h.service.state());
    state.computer_rpc().attach_session("app", tell);
    let app = std::thread::spawn(move || loop {
        let asked: Value = serde_json::from_str(&told.recv_timeout(Duration::from_secs(5)).expect("the app hears of it")).unwrap();
        if asked["type"] == "mark.clear" {
            let done = json!({"cmd_id":asked["data"]["cmd_id"], "ok":true, "observed":{"cleared":2}});
            state.computer_rpc().resolve_command_results(&done);
            return asked["data"].clone();
        }
    });
    call(&h, json!({"on":"drawing:one", "page":folder})).unwrap();
    let cleared = app.join().unwrap();
    assert_eq!(cleared["ids"], json!([]));
    assert_eq!(cleared["in"], json!([-125.0, 5.0, 400, 200]), "only where the page now is");
    assert_eq!(cleared["by"], h.service.state().get_placed_item("page:one").unwrap()["made_by"], "and nobody else's");
}

#[test]
fn sound_and_film_come_in_parts() {
    let h = TempHarness::start(false);
    let path = show(&h, &page(&h));
    for (asked, code, range, body) in [
        ("bytes=0-1", 206, "Content-Range: bytes 0-1/8", "th"),
        ("bytes=4-", 206, "Content-Range: bytes 4-7/8", "page"),
        ("bytes=-4", 206, "Content-Range: bytes 4-7/8", "page"),
        ("bytes=2-99", 206, "Content-Range: bytes 2-7/8", "e page"),
        ("bytes=99-", 200, "Accept-Ranges: bytes", "the page"),
        ("lines=1-2", 200, "Accept-Ranges: bytes", "the page"),
    ] {
        let answer = request(&h, "GET", &path, &format!("Range: {asked}\r\n"));
        assert_eq!((answer.0, answer.2.as_str()), (code, body), "{asked}");
        assert!(answer.1.contains(range) && answer.1.contains(&format!("Content-Length: {}\r\n", body.len())), "{}", answer.1);
    }
}

#[test]
fn missing_drawing_and_newest_for_this_ai() {
    let h = TempHarness::start(false);
    let ask = json!({"page":"https://example.org/"});
    let why = call(&h, ask.clone()).unwrap_err();
    assert!(why.contains("drawing") && why.contains("on"), "{why}");
    drawing(&h, "drawing:first", "other");
    assert!(call(&h, ask.clone()).unwrap_err().contains("drawing:first"));
    let args = json!({"page":"https://example.org/","on":"absent"});
    let err = xdive_service::socket::dispatch_op(h.service.state(), "show", args.as_object().unwrap(), Some("mcp_example"), None)
        .unwrap_err();
    assert_eq!(err.http_status(), 404);
    assert!(err.message().contains("drawing:first"));
    call(&h, json!({"page":"https://example.org/","on":"drawing:first"})).unwrap();
    let ai = h.service.state().get_placed_item("page:first").unwrap()["made_by"].as_str().unwrap().to_owned();
    for (id, time) in [("drawing:new", "2026-01-02T00:00:00.000Z"), ("drawing:old", "2026-01-01T00:00:00.000Z")] {
        drawing(&h, id, &ai);
        h.service.state().mutate_board_item(id, |item| item.get_mut("data").unwrap()["given_at"] = json!(time)).unwrap();
    }
    drawing(&h, "drawing:last", "other");
    assert_eq!(call(&h, ask).unwrap()["on"], "drawing:new");
}

#[test]
fn files_stay_in_the_folder() {
    let h = TempHarness::start(false);
    let folder = page(&h);
    fs::write(h.dir.join("outside.txt"), "outside").unwrap();
    fs::write(folder.join(".hidden.txt"), "hidden").unwrap();
    symlink(h.dir.join("outside.txt"), folder.join("link.txt")).unwrap();
    symlink(".hidden.txt", folder.join("alias.txt")).unwrap();
    fs::create_dir(folder.join("empty")).unwrap();
    let path = show(&h, &folder);
    let root = path.rsplit_once('/').unwrap().0;
    for name in [
        "../outside.txt",
        "%2e%2E/outside.txt",
        "..%2Foutside.txt",
        "link.txt",
        ".hidden.txt",
        "%2ehidden.txt",
        "alias.txt",
        "empty/",
    ] {
        assert_eq!(request(&h, "GET", &format!("{root}/{name}"), "").0, 404, "{name}");
    }
    let home = PathBuf::from(std::env::var_os("HOME").unwrap());
    for bad in [Path::new("/"), Path::new("/tmp"), &home, home.parent().unwrap()] {
        assert!(call(&h, json!({"on":"drawing:one","page":bad})).unwrap_err().contains("folder of its own"));
    }
    assert!(call(&h, json!({"on":"drawing:one","page":folder.join("empty")})).is_err());
}

#[test]
fn null_origin_can_only_read_shown_files() {
    let h = TempHarness::start(false);
    let folder = page(&h);
    let path = show(&h, &folder);
    let origin = "Origin: null\r\n";
    for method in ["GET", "HEAD"] {
        let (code, head, body) = request(&h, method, &path, origin);
        assert_eq!(code, 200);
        assert_eq!(body, if method == "HEAD" { "" } else { "the page" });
        for field in ["Content-Length: 8","Content-Type: text/html","Access-Control-Allow-Origin: null",
            "Cache-Control: no-store","X-Content-Type-Options: nosniff","Referrer-Policy: no-referrer",
            "Content-Security-Policy: sandbox allow-scripts allow-forms allow-popups allow-pointer-lock allow-modals; frame-ancestors 'self'"] {
            assert!(head.contains(field),"{head}");
        }
    }
    for (method, target) in [("GET", "/api/items"), ("HEAD", "/api/items"), ("POST", "/mcp"), ("POST", path.as_str())] {
        let (code, head, _) = request(&h, method, target, origin);
        assert_eq!(code, 403);
        assert!(!head.contains("Access-Control-Allow-Origin"));
    }
    for target in ["/ws", "/v1/session", path.as_str()] {
        assert_eq!(request(&h, "GET", target, "Origin: null\r\nUpgrade: websocket\r\nSec-WebSocket-Key: test\r\n").0, 403);
    }
    assert_eq!(request(&h, "GET", &path, "Origin: https://example.org\r\n").0, 403);
}

#[test]
fn files_are_still_there_after_a_restart() {
    let mut h = TempHarness::start(false);
    let path = show(&h, &page(&h));
    let mut config = h.service.state().config().clone();
    config.http_port = h.http_port();
    h.service.stop();
    h.service = ServiceHandle::start(config).unwrap();
    assert_eq!(url(&h), format!("{}{path}", h.service.state().http_url()));
    assert_eq!(request(&h, "GET", &path, "").2, "the page");
}

#[test]
fn web_addresses_and_local_servers() {
    let h = TempHarness::start(false);
    drawing(&h, "drawing:one", "other");
    let ask = |page: &str| call(&h, json!({"on":"drawing:one","page":page}));
    assert_eq!(
        ask("https://example.org/page").unwrap(),
        json!({
            "ok":true, "id":"page:one", "on":"drawing:one", "version":1,
            "place":{"x":20,"y":30,"width":400,"height":200}
        })
    );
    assert_eq!(url(&h), "https://example.org/page");
    for page in ["http://localhost:3000/", "http://127.0.0.1:8080/"] {
        ask(page).unwrap();
        assert_eq!(url(&h), page);
    }
    for page in [
        "http://example.org:8080/",
        "http://localhost",
        "http://localhost:3000@example.org/",
        "file:///tmp/index.html",
        &format!("http://127.0.0.1:{}/", h.http_port()),
        &format!("http://localhost:{}/", h.http_port()),
    ] {
        assert!(ask(page).is_err(), "{page}");
    }
}

#[test]
fn a_page_can_load_its_files() {
    let h = TempHarness::start(false);
    let folder = page(&h);
    let path = show(&h, &folder);
    let root = path.rsplit_once('/').unwrap().0;
    fs::create_dir(folder.join("sub")).unwrap();
    fs::write(folder.join("sub/index.html"), "another page").unwrap();
    assert_eq!(request(&h, "GET", &format!("{root}/sub/"), "").2, "another page");
    for (ext, kind) in [
        ("html", "text/html"),
        ("css", "text/css"),
        ("js", "text/javascript"),
        ("mjs", "text/javascript"),
        ("json", "application/json"),
        ("svg", "image/svg+xml"),
        ("png", "image/png"),
        ("jpg", "image/jpeg"),
        ("webp", "image/webp"),
        ("avif", "image/avif"),
        ("gif", "image/gif"),
        ("woff2", "font/woff2"),
        ("woff", "font/woff"),
        ("ttf", "font/ttf"),
        ("mp4", "video/mp4"),
        ("webm", "video/webm"),
        ("mp3", "audio/mpeg"),
        ("wav", "audio/wav"),
        ("wasm", "application/wasm"),
        ("glb", "model/gltf-binary"),
        ("txt", "text/plain"),
    ] {
        fs::write(folder.join(format!("sub/a+b.{ext}")), "asset").unwrap();
        let (code, head, body) = request(&h, "GET", &format!("{root}/sub/a+b.{ext}?v=1"), "Origin: null\r\n");
        assert_eq!(code, 200, "{ext}");
        assert!(head.contains(&format!("Content-Type: {kind}")), "{head}");
        assert!(head.contains("Access-Control-Allow-Origin: null"));
        assert_eq!(body, "asset");
    }
}

fn source(h: &TempHarness, id: &str) -> PathBuf {
    let item = h.service.state().get_placed_item(id).unwrap();
    PathBuf::from(item["data"]["source"].as_str().unwrap())
}

#[test]
fn each_page_of_html_keeps_its_own_files() {
    let h = TempHarness::start(false);
    drawing(&h, "drawing:one", "other");
    let html = " \n<!doctype html><p>first</p>";
    let first = show(&h, Path::new(html));
    let file = source(&h, "page:one");
    let folder = file.parent().unwrap();
    assert_eq!(file.file_name().unwrap(), "index.html");
    assert_eq!(folder.parent().unwrap(), h.dir.canonicalize().unwrap().join("shown-pages"));
    assert_eq!(folder.metadata().unwrap().permissions().mode() & 0o777, 0o700);
    let second = show(&h, Path::new("<p>second</p>"));
    assert_ne!(source(&h, "page:one").parent().unwrap(), folder);
    assert_eq!(request(&h, "GET", &second, "").2, "<p>second</p>");
    let (code, head, body) = request(&h, "GET", &first, "");
    assert_eq!(code, 200);
    assert!(head.contains("Content-Type: text/html"));
    assert_eq!(body, html);
}

#[test]
fn two_megabytes_fit_in_the_call() {
    let h = TempHarness::start(false);
    drawing(&h, "drawing:one", "other");
    let html = format!("<p>{}", "a".repeat(2 * 1024 * 1024 - 3));
    let reply = send_socket(h.sock(), &json!({"op":"show", "client":"mcp_example", "on":"drawing:one", "page":html}));
    assert_eq!(reply["value"]["ok"], true, "{reply}");
    assert_eq!(fs::read_to_string(source(&h, "page:one")).unwrap(), html);
    let why = call(&h, json!({"on":"drawing:one", "page":format!("{html}x")})).unwrap_err();
    assert!(why.contains("folder") && why.contains("path"), "{why}");
}

#[test]
fn only_the_drawings_pictures_come_along() {
    // The harness sets the data folder. Give just this test its own HOME, too.
    let h = TempHarness::start(false);
    let Some(home) = std::env::var_os("XDIVE_TEST_PHOTO_HOME") else {
        let status = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "shown::only_the_drawings_pictures_come_along", "--nocapture"])
            .env("HOME", &h.dir).env("XDIVE_TEST_PHOTO_HOME", &h.dir).status().unwrap();
        assert!(status.success());
        return;
    };
    assert_eq!(std::env::var_os("HOME").unwrap(), home);
    let photos = PathBuf::from(home).join(".xdive/dropped-photos");
    fs::create_dir_all(&photos).unwrap();
    let name = "CC802AFC-360A-47EE-85BE-EE8C969360A4.png";
    let link = "9d737a32-c919-49fa-9b43-e30152792cd5.jpg";
    let other = "12345678-1234-1234-1234-123456789abc.jpeg";
    let missing = "9d737a32-c919-49fa-9b43-e30152792cd6.png";
    fs::write(photos.join(name), "a picture").unwrap();
    fs::write(photos.join("notes.png"), "notes").unwrap();
    fs::write(photos.parent().unwrap().join(other), "outside").unwrap();
    symlink(photos.join(name), photos.join(link)).unwrap();
    let dir = photos.display();
    let outside = photos.parent().unwrap().display();
    let untouched = format!("<img src='{dir}/../{other}'><img src='{dir}/notes.png'><img src='file://{dir}/{link}'>\
        <img src='{outside}/{other}'><img src='{dir}/{missing}'><img src='/elsewhere{dir}/{name}'><img src='{dir}/{name}.txt'>");
    let html = format!("<img src='{dir}/{name}'><img src=\"file://{dir}/{name}\">{untouched}");
    drawing(&h, "drawing:one", "other");
    let path = show(&h, Path::new(&html));
    assert_eq!(request(&h, "GET", &path, "").2, format!("<img src='{name}'><img src=\"{name}\">{untouched}"));
    assert_eq!(fs::read_dir(source(&h, "page:one").parent().unwrap()).unwrap().count(), 2);
    fs::remove_file(photos.join(name)).unwrap();
    let root = path.rsplit_once('/').unwrap().0;
    let (code, head, body) = request(&h, "GET", &format!("{root}/{name}"), "");
    assert_eq!(code, 200);
    assert!(head.contains("Content-Type: image/png"));
    assert_eq!(body, "a picture");
}

#[test]
fn the_saved_page_can_be_shown_again() {
    let mut h = TempHarness::start(false);
    let mut config = h.service.state().config().clone();
    config.auto_approve_rules_path = h.dir.join(".xdive/auto-approve-rules.json");
    h.service.stop();
    h.service = ServiceHandle::start(config).unwrap();
    drawing(&h, "drawing:one", "other");
    let first = show(&h, Path::new("<p>first</p>"));
    let file = source(&h, "page:one");
    fs::write(&file, "edited").unwrap();
    assert_eq!(show(&h, &file), first);
    assert_eq!(request(&h, "GET", &first, "").2, "edited");
    let pages = file.parent().unwrap().parent().unwrap();
    for folder in [pages.to_owned(), pages.join(".hidden"), h.dir.join(".other")] {
        fs::create_dir_all(&folder).unwrap();
        fs::write(folder.join("index.html"), "private").unwrap();
        assert!(call(&h, json!({"on":"drawing:one","page":folder})).is_err());
    }
}

#[test]
fn a_page_remembers_the_drawings_it_answers() {
    let h = TempHarness::start(false);
    let folder = page(&h);
    show(&h, &folder);
    for (id, to, page, day) in [
        ("second", "me", "page:one", 2), ("first", "me", "page:one", 1),
        ("third", "me", "page:one", 3), ("later", "me", "page:one", 4),
        ("theirs", "other", "page:one", 1), ("elsewhere", "me", "page:two", 1),
    ] {
        drawing(&h, id, to);
        h.service.state().mutate_board_item(id, |item| {
            item.get_mut("data").unwrap()["page"] = json!(page);
            item.get_mut("data").unwrap()["given_at"] = json!(format!("2026-01-0{day}T00:00:00.000Z"));
        }).unwrap();
    }
    for _ in 0..2 {
        call(&h, json!({"on":"third","page":folder})).unwrap();
        let placed = h.service.state().get_placed_item("page:one").unwrap();
        assert_eq!(placed["data"]["answers"], json!(["drawing:one", "first", "second", "third"]));
    }
}

#[test]
fn only_old_pages_off_the_board_go() {
    let h = TempHarness::start(false);
    drawing(&h, "drawing:one", "other");
    let gone = show(&h, Path::new("<p>gone</p>"));
    let old = source(&h, "page:one");
    let kept = show(&h, Path::new("<p>kept</p>"));
    let live = source(&h, "page:one");
    for file in [&old, &live] {
        let past = std::time::SystemTime::now() - Duration::from_secs(2 * 86400);
        fs::File::open(file.parent().unwrap()).unwrap().set_modified(past).unwrap();
    }
    drawing(&h, "drawing:two", "other");
    call(&h, json!({"on":"drawing:two","page":"<p>new</p>"})).unwrap();
    assert!(!old.parent().unwrap().exists());
    assert_eq!(request(&h, "GET", &kept, "").2, "<p>kept</p>");
    fs::create_dir(old.parent().unwrap()).unwrap();
    fs::write(old, "unrelated").unwrap();
    assert_eq!(request(&h, "GET", &gone, "").0, 404);
}
