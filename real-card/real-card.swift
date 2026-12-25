import AppKit
import ScreenCaptureKit

// Tries the card over an AI's cursor on the real app, with a real pointer. Only for a Mac that nobody uses: it takes the pointer.
//   real-card APP OUT [button]    APP: the xdive.app that runs   OUT: a folder for the pictures   button: its card has a close button
// It opens a window, connects an AI from there and gives it a step to be at work on. xDive then shows the AI's cursor beside the
// window. It clicks on the cursor, closes the card in each way, measures how long that takes and what xDive uses, and films it.
setbuf(stdout, nil)
let app = CommandLine.arguments[1], out = CommandLine.arguments[2], hasButton = CommandLine.arguments.contains("button")
let began = Date()
var failed = 0
func say(_ s: String) { print(String(format: "%6.1f  %@", Date().timeIntervalSince(began), s)) }
func check(_ what: String, _ ok: Bool) { say((ok ? "PASS  " : "FAIL  ") + what); if !ok { failed += 1 } }
func wait(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

// MARK: What is on the screen

func windows(of pid: pid_t) -> [(layer: Int, frame: CGRect)] {
    (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []).compactMap { w in
        guard w[kCGWindowOwnerPID as String] as? pid_t == pid, (w[kCGWindowAlpha as String] as? Double ?? 0) > 0.5, let layer = w[kCGWindowLayer as String] as? Int,
              let b = w[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: b) else { return nil }
        return (layer, frame)
    }
}
func card() -> CGRect? {
    autoreleasepool { windows(of: xdive).first { $0.layer > 900 && (300...420).contains($0.frame.width) && (150...900).contains($0.frame.height) }?.frame }
}
/// How long until the card is there, or gone.
func until(_ there: Bool, atMost: Double) -> Double? {
    let start = Date()
    while Date().timeIntervalSince(start) < atMost { if (card() != nil) == there { return Date().timeIntervalSince(start) }; wait(0.02) }
    return nil
}
func shot(pointer: Bool) -> CGImage? {
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var image: CGImage?
    Task.detached {
        defer { done.signal() }
        do {
            let all = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = all.displays.first else { return }
            let how = SCStreamConfiguration()
            (how.width, how.height, how.showsCursor) = (display.width, display.height, pointer)
            image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: how)
        } catch { say("no picture: \(error.localizedDescription)") }
    }
    _ = done.wait(timeout: .now() + 15)
    return image
}
func keep(_ name: String) {
    guard let image = shot(pointer: true), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
    try? png.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
}
/// How different two pictures of the screen are in one part of it.
func difference(_ a: CGImage, _ b: CGImage, in part: CGRect) -> Double {
    let (w, h) = (Int(part.width), Int(part.height))
    func colours(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        guard let piece = image.cropping(to: part) else { return bytes }
        CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?
            .draw(piece, in: CGRect(x: 0, y: 0, width: w, height: h))
        return bytes
    }
    return zip(colours(a), colours(b)).reduce(0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(w * h * 4)
}
/// xDive's icon in the menu bar.
func icon() -> CGPoint? {
    func value(_ of: AXUIElement, _ name: String) -> CFTypeRef? { var v: CFTypeRef?; AXUIElementCopyAttributeValue(of, name as CFString, &v); return v }
    guard let bar = value(AXUIElementCreateApplication(xdive), "AXExtrasMenuBar"), let item = (value(bar as! AXUIElement, "AXChildren") as? [AXUIElement])?.first,
          let frame = value(item, "AXFrame") else { return nil }
    var r = CGRect.zero
    AXValueGetValue(frame as! AXValue, .cgRect, &r)
    return CGPoint(x: r.midX, y: r.midY)
}
/// The middle of a control in a part of the screen, found by the name a screen reader says.
func control(_ name: String, in part: CGRect) -> CGPoint? {
    for y in stride(from: part.minY + 4, to: part.maxY, by: 8) {
        for x in stride(from: part.maxX - 4, to: part.minX, by: -8) {
            var found: AXUIElement?, words: CFTypeRef?, frame: CFTypeRef?, r = CGRect.zero
            guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(xdive), Float(x), Float(y), &found) == .success, let found else { continue }
            AXUIElementCopyAttributeValue(found, kAXDescriptionAttribute as CFString, &words)
            guard words as? String == name, AXUIElementCopyAttributeValue(found, "AXFrame" as CFString, &frame) == .success else { continue }
            AXValueGetValue(frame as! AXValue, .cgRect, &r)
            return CGPoint(x: r.midX, y: r.midY)
        }
    }
    return nil
}
#if compiler(>=6)
/// Films the screen, pointer and all.
@available(macOS 15, *) final class Film: NSObject, SCRecordingOutputDelegate {
    nonisolated(unsafe) private var stream: SCStream?
    private func now(_ work: @escaping @Sendable () async throws -> Void) {
        let done = DispatchSemaphore(value: 0)
        Task.detached { do { try await work() } catch { say("no film: \(error.localizedDescription)") }; done.signal() }
        _ = done.wait(timeout: .now() + 20)
    }
    func start() {
        now { [self] in
            guard let display = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).displays.first else { return }
            let how = SCStreamConfiguration(), file = SCRecordingOutputConfiguration()
            (how.width, how.height, how.showsCursor, how.minimumFrameInterval) = (display.width, display.height, true, CMTime(value: 1, timescale: 20))
            file.outputURL = URL(fileURLWithPath: "\(out)/film.mp4"); file.outputFileType = .mp4
            let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: how, delegate: nil)
            try s.addRecordingOutput(SCRecordingOutput(configuration: file, delegate: self))
            try await s.startCapture()
            stream = s
        }
    }
    func end() { now { [self] in try await stream?.stopCapture() }; wait(1) }
}
#endif

// MARK: A hand

func post(_ kind: CGEventType, _ at: CGPoint) {
    let e = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: at, mouseButton: .left)
    if kind != .mouseMoved { e?.setIntegerValueField(.mouseEventClickState, value: 1) }
    e?.post(tap: .cghidEventTap)
}
var hand = CGEvent(source: nil)?.location ?? .zero
func go(to p: CGPoint) {
    let from = hand, steps = max(8, Int(hypot(p.x - from.x, p.y - from.y) / 12))
    for i in 1...steps { let t = Double(i) / Double(steps); post(.mouseMoved, CGPoint(x: from.x + (p.x - from.x) * t, y: from.y + (p.y - from.y) * t)); wait(0.008) }
    hand = p
}
func click(_ p: CGPoint) { post(.leftMouseDown, p); wait(0.05); post(.leftMouseUp, p) }
func key(_ code: CGKeyCode, _ text: String? = nil) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        if let text { let u = Array(text.utf16); e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u) }
        e?.post(tap: .cghidEventTap); wait(0.03)
    }
}

// MARK: What xDive uses

let xdive: pid_t = NSRunningApplication.runningApplications(withBundleIdentifier: "ai.xdive.app").first { $0.bundleURL?.path == app }?.processIdentifier ?? 0
func used() -> Double {
    var info = rusage_info_v2(), clock = mach_timebase_info()
    mach_timebase_info(&clock)
    _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(xdive, RUSAGE_INFO_V2, $0) } }
    return Double(info.ri_user_time + info.ri_system_time) * Double(clock.numer) / Double(clock.denom) / 1e9
}
func share(over seconds: Double) -> Double { let (a, start) = (used(), Date()); wait(seconds); return (used() - a) / Date().timeIntervalSince(start) * 100 }

// MARK: An AI that is at work

final class AI {
    let program = Process(), toIt = Pipe(), fromIt = Pipe(), session = UUID().uuidString.lowercased()
    private var asked = 0
    /// `title`: what Claude Code calls the chat once it knows what it's about. Until then a chat has none.
    init(title: String?) throws {
        let folder = NSHomeDirectory() + "/.claude/projects/real-card", now = ISO8601DateFormatter().string(from: Date())
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        // What Claude Code writes by itself: the chat's title, what somebody asked for, and that it runs the tests now.
        let log = (title.map { "{\"type\":\"ai-title\",\"aiTitle\":\"\($0)\",\"sessionId\":\"\(session)\"}\n" } ?? "") + """
        {"type":"user","timestamp":"\(now)","message":{"role":"user","content":"Run the tests"}}
        {"type":"assistant","timestamp":"\(now)","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"cargo test","description":"Run the tests"}}],"stop_reason":"tool_use"}}

        """
        try log.write(toFile: "\(folder)/\(session).jsonl", atomically: true, encoding: .utf8)
        program.executableURL = URL(fileURLWithPath: app + "/Contents/MacOS/xdive-daemon")
        program.arguments = ["mcp"]
        program.environment = ProcessInfo.processInfo.environment.merging(["CLAUDE_CODE_SESSION_ID": session]) { $1 }
        (program.standardInput, program.standardOutput) = (toIt, fromIt)
        try program.run()
        _ = ask("initialize", ["protocolVersion": "2025-06-18", "capabilities": [String: Any](), "clientInfo": ["name": "claude-code", "version": "2"]])
        send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }
    private func send(_ m: [String: Any]) { toIt.fileHandleForWriting.write(try! JSONSerialization.data(withJSONObject: m) + Data("\n".utf8)) }
    func ask(_ method: String, _ params: [String: Any]) -> String {
        asked += 1
        send(["jsonrpc": "2.0", "id": asked, "method": method, "params": params])
        var line = Data()
        while let byte = try? fromIt.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data("\n".utf8) { line += byte }
        return String(decoding: line, as: UTF8.self)
    }
}

// MARK: The window of the AI's program

final class Page: NSView {
    nonisolated(unsafe) static var clicks = 0
    override func mouseDown(with event: NSEvent) { Self.clicks += 1 }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill(); dirtyRect.fill()
        ("An AI works in this program." as NSString).draw(at: NSPoint(x: 24, y: bounds.maxY - 48), withAttributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.labelColor])
    }
}

func tryIt() {
    let screen = CGDisplayBounds(CGMainDisplayID())
    say("macOS \(ProcessInfo.processInfo.operatingSystemVersionString), screen \(Int(screen.width))x\(Int(screen.height)), xdive runs as \(xdive), may move the pointer: \(CGPreflightPostEventAccess()), motion switched off: \(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)")
    guard xdive > 0, let mine = windows(of: getpid()).first(where: { $0.layer == 0 })?.frame else { return check("xDive and my window are there", false) }
    // Where the picture on a cursor can be: beside the window (mac-look/cursor.json, `place`), or further down when something is in its way.
    let places = (0..<8).map { CGRect(x: mine.maxX + 28, y: mine.minY + 104 + 50 * Double($0), width: 30, height: 30) }
    let away = CGPoint(x: mine.minX + 60, y: mine.maxY - 40)           // in my window, far from the card
    // Before its first start xDive says what it sends, and waits for "I understand".
    if let asks = windows(of: xdive).first(where: { $0.layer == 0 && $0.frame.width > 400 })?.frame {
        go(to: CGPoint(x: asks.minX + 74, y: asks.minY + 217)); wait(0.3); keep("0-before-its-first-start"); click(hand)
    }
    var answers = false
    for _ in 1...90 where !answers { answers = (try? Data(contentsOf: URL(string: "http://127.0.0.1:8765/health")!)) != nil; if !answers { wait(1) } }
    say("xDive's service answers: \(answers)")
    wait(5)
    go(to: away); wait(0.5)
    guard let empty = shot(pointer: false) else { return check("a picture of the screen", false) }
    keep("1-before")

    func cursor() -> CGPoint? {
        guard let now = shot(pointer: false), let best = places.map({ ($0, difference(now, empty, in: $0)) }).max(by: { $0.1 < $1.1 }), best.1 > 12 else { return nil }
        return CGPoint(x: best.0.midX, y: best.0.midY)
    }
    /// Connects an AI and waits for its cursor.
    func arrives(_ title: String?, within seconds: Double) -> (ai: AI, after: Double?)? {
        guard let ai = try? AI(title: title) else { return nil }
        let start = Date()
        var looks = seconds > 30 ? icon() : nil                        // opening its menu makes xDive look again who is here
        while Date().timeIntervalSince(start) < seconds {
            if cursor() != nil { return (ai, Date().timeIntervalSince(start)) }
            if let menu = looks, Date().timeIntervalSince(start) > 10 {
                looks = nil; say("no cursor yet: a click on xDive's icon in the menu bar")
                go(to: menu); wait(0.3); click(menu); wait(2); keep("1-menu"); click(menu); wait(0.5); go(to: away)
            }
            wait(0.5)
        }
        return (ai, nil)
    }
    say("its icon in the menu bar: \(icon().map { "\(Int($0.x)),\(Int($0.y))" } ?? "not found"), may read other programs: \(AXIsProcessTrusted())")
    var here = arrives(nil, within: 25)
    say("an AI whose chat has no title yet: " + (here?.after.map { String(format: "its cursor came after %.1f s", $0) } ?? "no cursor"))
    if here?.after == nil { here?.ai.program.terminate(); wait(2); here = arrives("Fix the login page", within: 60) }
    guard let ai = here?.ai else { return check("the AI connects", false) }
    say("who is here: " + String(ai.ask("tools/call", ["name": "xdive_actors", "arguments": [String: Any]()]).prefix(1600)))
    wait(1.5)
    keep("2-cursor")
    check("the AI's cursor stands beside its window" + (here?.after.map { String(format: " after %.1f s", $0) } ?? ""), here?.after != nil)
    guard here?.after != nil else { return }
    #if compiler(>=6)
    var film: AnyObject?
    if #available(macOS 15, *) { let f = Film(); f.start(); film = f }
    defer { if #available(macOS 15, *) { (film as? Film)?.end() } }
    #endif
    wait(4)                                                            // its word closes again
    let quiet = share(over: 8)
    say(String(format: "xDive with the cursor there and no card: %.1f%% of a core", quiet))

    /// Goes onto the cursor, rests and clicks, like a person.
    func open(_ name: String? = nil) -> CGRect? {
        for _ in 1...3 {
            var at: CGPoint?                                           // a cursor makes room for the pointer, so first it has to come to rest
            for _ in 1...12 { let now = cursor(); if now != nil, now == at { break }; at = now; wait(0.5) }
            guard let at else { say("no cursor to click on"); continue }
            go(to: CGPoint(x: at.x - 6, y: at.y + 60)); go(to: at); wait(0.7)
            if let name { keep(name) }
            click(at)
            if let t = until(true, atMost: 3), let frame = card() { say(String(format: "the card opened %.2f s after the click, %.0fx%.0f at %.0f,%.0f", t, frame.width, frame.height, frame.minX, frame.minY)); return frame }
            go(to: away); wait(1)
        }
        return nil
    }

    guard open("3-resting-on-it") != nil else { keep("4-no-card"); return check("a click on the cursor opens the card", false) }
    check("a click on the cursor opens the card", true)
    wait(1.5); keep("4-card")
    let withCard = share(over: 8)
    say(String(format: "xDive with the card open and the pointer on it: %.1f%% of a core", withCard))
    check("the card stays while the pointer is on it", card() != nil)

    go(to: away)
    let alone = until(false, atMost: 60)
    check("it closes by itself once the pointer has left" + (alone.map { String(format: ", after %.1f s", $0) } ?? "; still open after 60 s"), (alone ?? 99) < 4)
    wait(2)
    let after = share(over: 8)
    check(String(format: "xDive is quiet again: %.1f%% of a core, %.1f%% before the card", after, quiet), after < quiet + 5)
    keep("5-after")

    if open() != nil {
        wait(1); key(53)
        let t = until(false, atMost: 5)
        check("Esc closes it" + (t.map { String(format: ", after %.2f s", $0) } ?? ""), t != nil && t! < 1)
    } else { check("the card opens again, for Esc", false) }
    go(to: away); wait(1)

    if open() != nil {
        wait(1); for letter in "hello" { key(0, String(letter)) }
        wait(0.5); keep("6-typed"); go(to: away); wait(5)
        check("with words begun in it, it stays after the pointer has left", card() != nil)
        let before = Page.clicks
        click(away)
        let t = until(false, atMost: 5)
        check("a click elsewhere closes it" + (t.map { String(format: ", after %.2f s", $0) } ?? ""), t != nil && t! < 1)
        wait(0.3); check("and that click still reaches the window under it", Page.clicks == before + 1)
    } else { check("the card opens again, for a click elsewhere", false) }
    wait(1)

    if hasButton {
        if let frame = open() {
            wait(1)
            if let button = control("Close", in: CGRect(x: frame.midX, y: frame.minY, width: frame.width / 2, height: 80)) {
                go(to: button); wait(0.8); keep("7-on-the-close-button")
                click(hand)
                let t = until(false, atMost: 5)
                check(String(format: "its close button at %.0f,%.0f closes it", button.x, button.y) + (t.map { String(format: ", after %.2f s", $0) } ?? ""), t != nil && t! < 1)
            } else { keep("7-no-close-button"); check("the card has a control named Close", false) }
        } else { check("the card opens again, for its close button", false) }
    }
    keep("8-end")
    ai.program.terminate()
}

let me = NSApplication.shared
me.setActivationPolicy(.regular)
let top = NSScreen.main!.frame.maxY
let window = NSWindow(contentRect: NSRect(x: 50, y: top - 520, width: 480, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
window.title = "A program with an AI"
window.contentView = Page()
window.makeKeyAndOrderFront(nil)
me.activate(ignoringOtherApps: true)
Thread.detachNewThread {
    wait(2); tryIt(); print(failed == 0 ? "ALL PASSED" : "\(failed) FAILED"); exit(failed == 0 ? 0 : 1)
}
me.run()
