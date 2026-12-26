import AppKit
import ApplicationServices
import ScreenCaptureKit

// The list of AIs on the released xDive, used like a person uses it: a real screen, a real pointer, made-up AIs.
//   living-list APP OUT        APP: the xdive.app that runs   OUT: a folder for pictures and films
// Only for a Mac that nobody uses: it takes the pointer. The way to look at the screen and to move the hand is real-card.swift's.
setbuf(stdout, nil)
let app = CommandLine.arguments[1], out = CommandLine.arguments[2]
let began = Date()
nonisolated(unsafe) var failed = 0
func say(_ s: String) { print(String(format: "%6.1f  %@", Date().timeIntervalSince(began), s)) }
@discardableResult func check(_ what: String, _ ok: Bool, _ more: String = "") -> Bool { say((ok ? "PASS  " : "FAIL  ") + what + (more.isEmpty ? "" : "  [\(more)]")); if !ok { failed += 1 }; return ok }
func wait(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }
@discardableResult func until(_ atMost: Double, _ test: () -> Bool) -> Double? {
    let start = Date()
    while Date().timeIntervalSince(start) < atMost { if autoreleasepool(invoking: test) { return Date().timeIntervalSince(start) }; wait(0.05) }
    return nil
}

// MARK: The screen

nonisolated(unsafe) var xdive: pid_t = 0
func findXdive() -> pid_t { NSRunningApplication.runningApplications(withBundleIdentifier: "ai.xdive.app").first { $0.bundleURL?.path == app }?.processIdentifier ?? 0 }
struct Window { let id: Int, layer: Int, alpha: Double, frame: CGRect }
func windows() -> [Window] {
    (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []).compactMap { w in
        guard w[kCGWindowOwnerPID as String] as? pid_t == xdive, let layer = w[kCGWindowLayer as String] as? Int, let id = w[kCGWindowNumber as String] as? Int,
              let b = w[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: b) else { return nil }
        return Window(id: id, layer: layer, alpha: w[kCGWindowAlpha as String] as? Double ?? 0, frame: frame)
    }
}
func shot() -> CGImage? {
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var image: CGImage?
    Task.detached {
        defer { done.signal() }
        do {
            let all = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = all.displays.first else { return }
            let how = SCStreamConfiguration(), filter = SCContentFilter(display: display, excludingWindows: [])
            (how.width, how.height, how.showsCursor) = (Int(Double(display.width) * Double(filter.pointPixelScale)), Int(Double(display.height) * Double(filter.pointPixelScale)), true)
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: how)
        } catch { say("no picture: \(error.localizedDescription)") }
    }
    _ = done.wait(timeout: .now() + 15)
    return image
}
func keep(_ name: String) {
    guard let image = shot(), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
    try? png.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
}

/// Films the screen, pointer and all, and counts how often what is on it changes.
final class Film: NSObject, SCRecordingOutputDelegate, SCStreamOutput {
    nonisolated(unsafe) private var stream: SCStream?
    nonisolated(unsafe) private var times: [Double] = []
    private let lock = NSLock()
    private func now(_ work: @escaping @Sendable () async throws -> Void) {
        let done = DispatchSemaphore(value: 0)
        Task.detached { do { try await work() } catch { say("no film: \(error.localizedDescription)") }; done.signal() }
        _ = done.wait(timeout: .now() + 20)
    }
    func start(_ name: String) {
        now { [self] in
            guard let display = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).displays.first else { return }
            let how = SCStreamConfiguration(), file = SCRecordingOutputConfiguration(), filter = SCContentFilter(display: display, excludingWindows: [])
            (how.width, how.height, how.showsCursor) = (Int(Double(display.width) * Double(filter.pointPixelScale)), Int(Double(display.height) * Double(filter.pointPixelScale)), true)
            how.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            how.pixelFormat = kCVPixelFormatType_32BGRA // the measuring reads these bytes
            file.outputURL = URL(fileURLWithPath: "\(out)/\(name).mp4"); file.outputFileType = .mp4
            let s = SCStream(filter: filter, configuration: how, delegate: nil)
            try s.addRecordingOutput(SCRecordingOutput(configuration: file, delegate: self))
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "frames", qos: .userInteractive))
            try await s.startCapture()
            stream = s
        }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let about = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = about[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        let at = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        lock.lock(); defer { lock.unlock() }; times.append(at)
        guard let part, let image = sample.imageBuffer, CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA else { return }
        CVPixelBufferLockBaseAddress(image, .readOnly); defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let bytes = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return }
        let row = CVPixelBufferGetBytesPerRow(image); var now: [UInt8] = []
        for y in stride(from: Int(part.minY), to: min(Int(part.maxY), CVPixelBufferGetHeight(image)), by: 2) { for x in stride(from: Int(part.minX), to: min(Int(part.maxX), CVPixelBufferGetWidth(image)), by: 2) { now.append(bytes[y * row + x * 4 + 1]) } }
        if first.isEmpty { first = now }
        looks.append((at, Double(zip(first, now).filter { abs(Int($0) - Int($1)) > 24 }.count) / Double(max(1, now.count))))
    }
    /// Watches one part of the screen, in pixels, until the question how much of it was drawn differently at most, and for how long.
    nonisolated(unsafe) private var part: CGRect?
    nonisolated(unsafe) private var first: [UInt8] = []
    nonisolated(unsafe) private var looks: [(at: Double, changed: Double)] = []
    func watch(_ r: CGRect) { lock.lock(); (part, first, looks) = (r, [], []); lock.unlock() }
    func watched() -> (most: Double, ms: Double, looks: Int) {
        lock.lock(); defer { part = nil; lock.unlock() }
        let ends = looks.dropFirst().map(\.at) + [looks.last?.at ?? 0]
        return (looks.map(\.changed).max() ?? 0, zip(looks, ends).filter { $0.0.changed > 0.02 }.reduce(0) { $0 + ($1.1 - $1.0.at) * 1000 }, looks.count)
    }
    func end() { now { [self] in try await stream?.stopCapture() }; wait(0.6) }
    /// The gaps between new pictures since the last question, in ms.
    func gaps() -> [Double] { lock.lock(); defer { times = []; lock.unlock() }; return zip(times, times.dropFirst()).map { ($1 - $0) * 1000 } }
}
func pace(_ gaps: [Double]) -> (words: String, p95: Double, most: Double, each: Double) {
    guard gaps.count > 5 else { return ("only \(gaps.count) pictures", 999, 999, 0) }
    let g = gaps.sorted(), at = { (p: Double) in g[min(g.count - 1, Int(Double(g.count) * p))] }, each = 1000 * Double(g.count) / g.reduce(0, +)
    return (String(format: "%.0f pictures a second, half within %.0f ms, 95%% within %.0f, 99%% within %.0f, longest %.0f", each, at(0.5), at(0.95), at(0.99), g.last!), at(0.95), g.last!, each)
}

// MARK: Things on it, by the name a screen reader says

struct Thing { let element: AXUIElement, role: String, names: [String], frame: CGRect; var middle: CGPoint { CGPoint(x: frame.midX, y: frame.midY) } }
func value(_ of: AXUIElement, _ name: String) -> CFTypeRef? { var v: CFTypeRef?; AXUIElementCopyAttributeValue(of, name as CFString, &v); return v }
func things() -> [Thing] {
    let program = AXUIElementCreateApplication(xdive); AXUIElementSetMessagingTimeout(program, 3)
    var next: [AXUIElement] = (value(program, "AXWindows") as? [AXUIElement] ?? []) + (value(program, "AXChildren") as? [AXUIElement] ?? []), found: [Thing] = [], seen = Set<CFHashCode>()
    let asked = ["AXRole", "AXDescription", "AXTitle", "AXValue", "AXFrame", "AXChildren", "AXHelp"] as CFArray
    while let one = next.popLast(), found.count < 9000 {
        guard seen.insert(CFHash(one)).inserted else { continue }
        var all: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(one, asked, AXCopyMultipleAttributeOptions(), &all) == .success, let v = all as? [AnyObject], v.count == 7 else { continue }
        let role = v[0] as? String ?? ""
        if role == "AXMenuBar" { continue }
        var frame = CGRect.zero
        if CFGetTypeID(v[4]) == AXValueGetTypeID() { AXValueGetValue(v[4] as! AXValue, .cgRect, &frame) }
        found.append(Thing(element: one, role: role, names: [v[1], v[2], v[3], v[6]].compactMap { $0 as? String }.filter { !$0.isEmpty }, frame: frame))
        next += v[5] as? [AXUIElement] ?? []
    }
    return found
}
func thing(_ name: String, role: String? = nil, in part: CGRect? = nil, whole: Bool = true) -> Thing? {
    things().first { t in
        t.names.contains { whole ? $0 == name : $0.localizedCaseInsensitiveContains(name) } && (role == nil || t.role == role) && t.frame.width > 1 && (part == nil || part!.contains(t.middle))
    }
}
func words(in part: CGRect? = nil) -> [String] {
    var seen = Set<String>()
    return things().filter { part == nil || part!.contains($0.middle) }.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }.flatMap(\.names).filter { seen.insert($0).inserted }
}
/// Everything on the screen, for reading later: where, what, and what it is called.
func tree(_ name: String) {
    let all = things().filter { $0.frame.width > 1 && !($0.names.isEmpty && ["AXGroup", "AXUnknown", "AXImage"].contains($0.role)) }.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
    let lines = windows().map { "window \($0.id) layer \($0.layer) alpha \($0.alpha) \($0.frame)" } + all.map { "\(Int($0.frame.minX)),\(Int($0.frame.minY)) \(Int($0.frame.width))x\(Int($0.frame.height)) \($0.role) \($0.names.joined(separator: " | "))" }
    try? lines.joined(separator: "\n").write(toFile: "\(out)/\(name).tree.txt", atomically: true, encoding: .utf8)
}
func icon() -> CGPoint? {
    guard let bar = value(AXUIElementCreateApplication(xdive), "AXExtrasMenuBar"), let item = (value(bar as! AXUIElement, "AXChildren") as? [AXUIElement])?.first, let frame = value(item, "AXFrame") else { return nil }
    var r = CGRect.zero
    AXValueGetValue(frame as! AXValue, .cgRect, &r)
    return CGPoint(x: r.midX, y: r.midY)
}

// MARK: A hand

func post(_ kind: CGEventType, _ at: CGPoint, _ button: CGMouseButton = .left) {
    let e = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: at, mouseButton: button)
    if kind != .mouseMoved { e?.setIntegerValueField(.mouseEventClickState, value: 1) }
    e?.post(tap: .cghidEventTap)
}
nonisolated(unsafe) var hand = CGEvent(source: nil)?.location ?? .zero
func go(to p: CGPoint, dragging: Bool = false) {
    let from = hand, steps = max(8, Int(hypot(p.x - from.x, p.y - from.y) / 12))
    for i in 1...steps { let t = Double(i) / Double(steps); post(dragging ? .leftMouseDragged : .mouseMoved, CGPoint(x: from.x + (p.x - from.x) * t, y: from.y + (p.y - from.y) * t)); wait(0.008) }
    hand = p
}
func click(_ p: CGPoint) { go(to: p); wait(0.12); post(.leftMouseDown, p); wait(0.05); post(.leftMouseUp, p) }
func rightClick(_ p: CGPoint) { go(to: p); wait(0.12); post(.rightMouseDown, p, .right); wait(0.05); post(.rightMouseUp, p, .right) }
func key(_ code: CGKeyCode, _ flags: CGEventFlags = []) { for down in [true, false] { let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down); e?.flags = flags; e?.post(tap: .cghidEventTap); wait(0.03) } }
func type(_ text: String) {
    for letter in text { for down in [true, false] { let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down); let u = Array(String(letter).utf16); e?.flags = [] /* or the ⌘ of the key before still counts */; e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u); e?.post(tap: .cghidEventTap); wait(0.02) } }
}
/// Two fingers on a trackpad: down for so long, then it runs out.
func scroll(_ points: Double, over seconds: Double) {
    let beats = Int(seconds * 60)
    for n in 0...beats {
        let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: n == beats ? 0 : Int32((points / Double(beats)).rounded()), wheel2: 0, wheel3: 0)
        e?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e?.setIntegerValueField(.scrollWheelEventScrollPhase, value: n == 0 ? 1 : n == beats ? 4 : 2)
        e?.location = hand; e?.post(tap: .cghidEventTap); wait(1.0 / 60)
    }
}

// MARK: Made-up AIs

final class AI: @unchecked Sendable {
    let title: String, kind: String, session: String
    private(set) var program = Process(); private var toIt = Pipe(), fromIt = Pipe(), asked = 0
    init(_ title: String, _ kind: String = "claude-code") { self.title = title; self.kind = kind; session = UUID().uuidString.lowercased() }
    /// `kind` is what the program calls itself; Claude Code also writes its chat down, title first.
    @discardableResult func arrive() -> AI {
        (program, toIt, fromIt) = (Process(), Pipe(), Pipe())
        var names = ProcessInfo.processInfo.environment
        if kind == "claude-code" {
            let folder = NSHomeDirectory() + "/.claude/projects/living-list", now = ISO8601DateFormatter().string(from: Date()), log = "\(folder)/\(session).jsonl"
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: log) {
                try? """
                {"type":"ai-title","aiTitle":"\(title)","sessionId":"\(session)"}
                {"type":"user","timestamp":"\(now)","message":{"role":"user","content":"\(title)"}}

                """.write(toFile: log, atomically: true, encoding: .utf8)
            }
            names["CLAUDE_CODE_SESSION_ID"] = session
        } else if kind == "codex-mcp-client" { names["CODEX_SESSION_ID"] = session }
        // Each real AI is a program of its own, and that program holds the connection.
        program.executableURL = URL(fileURLWithPath: "/bin/sh"); program.arguments = ["-c", "\"$0\" mcp; true", app + "/Contents/MacOS/xdive-daemon"]; program.environment = names
        (program.standardInput, program.standardOutput, program.standardError) = (toIt, fromIt, FileHandle.nullDevice)
        do { try program.run() } catch { say("an AI didn't start: \(error.localizedDescription)"); return self }
        _ = ask("initialize", ["protocolVersion": "2025-06-18", "capabilities": [String: Any](), "clientInfo": ["name": kind, "version": "2"]])
        send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        return self
    }
    func leave() { try? toIt.fileHandleForWriting.close(); wait(0.2); if program.isRunning { program.terminate() }; program.waitUntilExit() }
    var isHere: Bool { program.isRunning }
    private func send(_ m: [String: Any]) { try? toIt.fileHandleForWriting.write(contentsOf: try! JSONSerialization.data(withJSONObject: m) + Data("\n".utf8)) }
    func ask(_ method: String, _ params: [String: Any]) -> String {
        asked += 1
        send(["jsonrpc": "2.0", "id": asked, "method": method, "params": params])
        var line = Data()
        while let byte = try? fromIt.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data("\n".utf8) { line += byte }
        return String(decoding: line, as: UTF8.self)
    }
    func use(_ tool: String, _ arguments: [String: Any] = [:]) -> String {
        let said = ask("tools/call", ["name": tool, "arguments": arguments])
        guard let answer = try? JSONSerialization.jsonObject(with: Data(said.utf8)) as? [String: Any], let result = answer["result"] as? [String: Any], let parts = result["content"] as? [[String: Any]] else { return said }
        return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
    /// The name xDive gave it: "You are Dario, in Claude Code."
    var name: String { let said = use("xdive_actors"); return said.hasPrefix("You are ") ? String(said.dropFirst(8).prefix { $0 != "," && $0 != "." && $0 != "\n" }) : "?" }
}
func service(_ path: String, _ body: [String: Any]? = nil) -> Any? {
    var r = URLRequest(url: URL(string: "http://127.0.0.1:8765" + path)!, timeoutInterval: 5)
    if let body { r.httpMethod = "POST"; r.httpBody = try? JSONSerialization.data(withJSONObject: body); r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    let done = DispatchSemaphore(value: 0); nonisolated(unsafe) var answer: Any?
    URLSession.shared.dataTask(with: r) { data, _, _ in answer = data.flatMap { try? JSONSerialization.jsonObject(with: $0) }; done.signal() }.resume()
    done.wait(); return answer
}
func rows() -> [[String: Any]] { ((service("/api/actors") as? [String: Any])?["actors"] as? [[String: Any]] ?? []).filter { ($0["kind"] as? String) != "person" } }

let titles = ["Fix the login page", "Write the spring newsletter", "Plan a trip to Lisbon", "Sort last year's receipts", "Name the new coffee blend", "Test the checkout", "Draw a map of the garden", "Translate the menu",
              "Shorten the welcome mail", "Find a quieter dishwasher", "Speed up the search", "Learn three chords", "Tidy the photo folder", "Compare two phone plans", "Rewrite the return policy", "Build a chess clock",
              "Check the tax letter", "Make the logo smaller", "Prepare the parents' evening", "Count the stock", "Write unit tests", "Plan Sunday's dinner", "Sketch the treehouse", "Answer the reviews",
              "Clean up the calendar", "Compose a birthday song", "Set up the printer", "Sum up the meeting", "Pick paint for the hall", "Mend the search box"]
let others = ["codex-mcp-client", "codex-mcp-client", "cursor-vscode", "gemini-cli-mcp-client", "opencode", "goose", "codex-mcp-client", "windsurf-client", "cursor-vscode", "gemini-cli-mcp-client", "opencode", "zed"]
nonisolated(unsafe) var here: [AI] = []

// MARK: The menu

func menu() -> CGRect? { windows().filter { $0.alpha > 0.5 && $0.frame.width > 330 && $0.frame.width < 700 && $0.frame.height > 150 && $0.frame.minY < 60 }.max { $0.frame.height < $1.frame.height }?.frame }
@discardableResult func openMenu() -> CGRect? {
    if let there = menu() { return there }
    guard let at = icon() else { say("no icon in the menu bar"); return nil }
    click(at); until(4) { menu() != nil }; wait(0.8)
    return menu()
}
@discardableResult func openList() -> CGRect? {
    guard openMenu() != nil else { return nil }
    if let whole = thing("Whole list", in: menu()) { click(whole.middle); until(2) { thing("Close the list", in: menu()) != nil }; wait(0.7) }
    return menu()
}
/// The room on the screen: a click on its name, then on the one that is wanted.
@discardableResult func goToRoom(_ name: String) -> Bool {
    guard openMenu() != nil, let rooms = thing("Switch or create room", in: menu()) else { return false }
    click(rooms.middle); wait(0.8); keep("15-rooms"); tree("15-rooms")
    guard let one = things().filter({ $0.role != "AXStaticText" && $0.names.contains { $0 == name || $0.hasPrefix(name + ",") || $0.hasPrefix(name + " ·") } }).first ?? thing(name) else { say("no room called \(name): " + words().prefix(50).joined(separator: " | ")); key(53); return false }
    click(one.middle); wait(1.2); return true
}
func closeMenu() { if menu() != nil { key(53); until(2) { menu() == nil } } }
/// A row of the whole list, by the AI's name.
func row(_ name: String) -> Thing? { guard let m = menu() else { return nil }; return things().filter { $0.names.contains { $0 == name || $0.hasPrefix(name + " in ") || $0.hasPrefix(name + ",") } && m.contains($0.middle) && $0.frame.width > 150 && $0.frame.height < 60 }.max { $0.frame.width < $1.frame.width } }

/// The names of the whole list's rows that can be seen, top first.
func shownRows() -> [String] { guard let m = menu() else { return [] }; return things().filter { $0.role == "AXButton" && $0.frame.width > 400 && $0.frame.height < 60 && $0.frame.height > 20 && m.contains($0.middle) }.sorted { $0.frame.minY < $1.frame.minY }.compactMap(\.names.first) }
/// The AIs in the strip, from the left.
func chips() -> [Thing] { guard let m = menu() else { return [] }; return things().filter { t in t.role == "AXButton" && t.names.contains { $0.contains("Click to focus") } && m.contains(t.middle) }.sorted { $0.frame.minX < $1.frame.minX } }
/// A click there. True when the page of another app that lies below got it.
func reached(_ p: CGPoint) -> Bool { let had = page.clicks; click(p); wait(0.25); return page.clicks > had }

func tryIt() {
    let screen = CGDisplayBounds(CGMainDisplayID())
    xdive = findXdive()
    say("macOS \(ProcessInfo.processInfo.operatingSystemVersionString), screen \(Int(screen.width))x\(Int(screen.height)), xdive runs as \(xdive), motion switched off: \(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)")
    guard check("xDive runs", xdive > 0) else { return }
    if let asks = windows().first(where: { $0.layer == 0 && $0.frame.width > 400 })?.frame { go(to: CGPoint(x: asks.minX + 74, y: asks.minY + 217)); wait(0.3); keep("00-before-its-first-start"); click(hand) }
    guard check("its service answers", until(90) { service("/health") != nil } != nil) else { return }
    wait(12)                                                            // who is there when xDive starts didn't just join
    let film = Film()

    // 1. One AI joins.
    film.start("1-one-joins"); wait(1)
    let first = AI(titles[0]); let before = Set(windows().map(\.id)); first.arrive(); here.append(first)
    let after = until(8) { !things().filter { $0.names.contains { $0.contains(" joined") } }.isEmpty }
    keep("1-one-joins"); let name = first.name
    let said = words().filter { $0.contains(name) || $0.contains(titles[0]) }
    check("a card says who joined, with its chat", after != nil && said.contains { $0.contains("\(name) joined") } && said.contains { $0.contains(titles[0]) }, String(format: "%.1f s after it connected: ", after ?? -1) + said.joined(separator: " | "))
    say("windows that are new: \(windows().filter { !before.contains($0.id) }.map { "\(Int($0.frame.width))x\(Int($0.frame.height)) at layer \($0.layer)" })")
    // The card fills the upper part of its window. What lies under the rest can be pressed.
    if let all = windows().first(where: { !before.contains($0.id) && $0.layer > 0 && $0.frame.minY < 60 && $0.frame.width > 200 })?.frame {
        let hi = thing("Say hi", in: all)?.frame, bottom = (hi?.maxY ?? all.minY + 51) + 13, height = screen.height
        DispatchQueue.main.sync { under.setFrame(NSRect(x: all.minX - 40, y: height - all.maxY - 60, width: all.width + 80, height: all.height + 60), display: true); under.orderFrontRegardless() }
        wait(0.4)
        let beside = reached(CGPoint(x: all.minX - 20, y: all.midY)), on = reached(CGPoint(x: all.minX + 90, y: (hi?.midY ?? all.minY + 37)))
        let below = [6.0, 16, 28, 40, 56].filter { bottom + $0 < all.maxY }.map { d in (d, reached(CGPoint(x: all.midX, y: bottom + d))) }
        keep("1-under-the-card"); DispatchQueue.main.sync { under.orderOut(nil) }
        say("the card's window is \(Int(all.width))x\(Int(all.height)) at (\(Int(all.minX)),\(Int(all.minY))), the card ends at \(Int(bottom)); a click beside the window reaches the page: \(beside); on the card: \(on)")
        check("what lies under the card can be pressed", beside && !on && below.filter { $0.0 >= 28 }.allSatisfy(\.1), below.map { "\(Int($0.0)) below the card: \($0.1 ? "pressed" : "lost")" }.joined(separator: ", "))
    } else { check("the card has a window", false) }
    wait(3); film.end()

    // 2. Twenty at once.
    film.start("2-twenty-at-once"); wait(1)
    let many = (1...20).map { AI(titles[$0]) }
    DispatchQueue.concurrentPerform(iterations: 20) { many[$0].arrive() }; here += many
    var cards: [Int] = [], titlesSeen: [String] = []
    for n in 0..<8 {
        cards.append(windows().filter { $0.alpha > 0.3 && $0.layer > 0 && (180...460).contains($0.frame.width) && (36...110).contains($0.frame.height) && $0.frame.minY < 200 }.count)
        titlesSeen += words().filter { $0.contains(" joined") }; if n == 2 { keep("2-twenty-at-once") }; wait(0.7)
    }
    check("twenty at once are one card, not twenty", (cards.max() ?? 0) <= 2 && titlesSeen.contains { $0.contains("AIs joined") }, "cards on the screen, one look after another: \(cards); it said: \(Array(Set(titlesSeen)).sorted().prefix(6))")
    film.end()

    // 3. Forty-two, each with a name of its own.
    let rest = titles[21...].map { AI($0) } + others.map { AI($0, $0) }
    DispatchQueue.concurrentPerform(iterations: rest.count) { rest[$0].arrive() }; here += rest
    wait(4)
    var called = Dictionary(uniqueKeysWithValues: here.map { ($0.session, $0.name) })
    check("each of the \(here.count) AIs has a name, and no two share one", !called.values.contains("?") && Set(called.values).count == here.count, called.values.sorted().joined(separator: ", "))
    let list = rows()
    say("the service's list: \(list.count) entries, names \(Set(list.compactMap { $0["name"] as? String }).count), first: \(list.first.map { $0.keys.sorted().joined(separator: " ") } ?? "-")")
    check("nobody is in the list twice", Set(list.compactMap { $0["canonical_key"] as? String }).count == list.count, "\(list.count) entries")

    // 4. The menu: its list, cards and "Open in".
    film.start("3-menu")
    if !check("a click on the icon opens the menu", openMenu() != nil) { say("windows: \(windows())") }
    keep("3-menu"); tree("3-menu"); say("in the menu: " + words(in: menu()).prefix(60).joined(separator: " | "))
    // On the way to a button beside them the pointer rests on an AI. Its card opens, and the button still works.
    if let first = chips().first, let whole = thing("Whole list", in: menu()) {
        let had = Set(windows().map(\.id)); go(to: first.middle)
        let opens = until(3) { windows().contains { !had.contains($0.id) && $0.alpha > 0.5 && (200...420).contains($0.frame.width) && $0.frame.height > 60 } }; wait(0.4)
        keep("3-over-an-ai"); tree("3-over-an-ai"); let card = windows().first { !had.contains($0.id) && (200...420).contains($0.frame.width) }?.frame ?? .zero
        click(whole.middle); let works = until(1.5) { thing("Close the list", in: menu()) != nil }; wait(0.3); keep("3-the-button-beside-it")
        check("the button beside an AI works while the AI's card is open", opens != nil && works != nil, "the card's window: \(card), the button: \(whole.frame)")
        if works == nil, let m = menu() { go(to: CGPoint(x: m.midX, y: m.maxY - 14)); wait(1); if let again = thing("Whole list", in: menu()) { click(again.middle) } }
    } else { say("no strip, or no button for the whole list") }
    wait(1)
    keep("4-whole-list"); tree("4-whole-list"); let m = menu() ?? CGRect(x: 470, y: 34, width: 548, height: 500)
    let shown = here.compactMap { called[$0.session] }.filter { row($0) != nil }
    check("the whole list shows them", shown.count >= 6, "\(shown.count) of \(here.count) can be seen at once")
    // While the list closes and opens, the menu hangs still from the menu bar: its header, picture by picture.
    for (name, does) in [("Close the list", "closes"), ("Whole list", "opens")] {
        guard let button = thing(name, in: menu()), let m = menu() else { check("there is “\(name)”", false); continue }
        go(to: button.middle); wait(1.2)
        film.watch(CGRect(x: m.midX, y: m.minY + 14, width: m.width / 2 - 20, height: 24)); post(.mouseMoved, button.middle); wait(0.2)
        click(button.middle); wait(1.5); let seen = film.watched()
        check("the menu stays where it is while the list \(does)", seen.most < 0.02 && seen.looks > 1, String(format: "%.0f %% of its header was drawn differently, for %.0f ms, in %d pictures", seen.most * 100, seen.ms, seen.looks))
    }
    film.end()

    // The bell knows who came.
    openMenu(); if let bell = thing("Notifications", in: menu(), whole: false) { click(bell.middle); wait(1.2); keep("14-the-bell"); tree("14-the-bell")
        let listed = { things().filter { t in t.role == "AXButton" && t.names.contains { $0.contains("Joined") } } }
        go(to: CGPoint(x: bell.frame.midX, y: bell.frame.maxY + 260)); for _ in 0..<4 { scroll(-2600, over: 0.5) }; wait(0.6); keep("14-the-bell-further-down"); tree("14-the-bell-further-down")
        let who = listed().first; check("the bell lists who joined, all in one row", who?.names.contains { $0.contains("\(here.count) times") } ?? false, listed().flatMap(\.names).prefix(3).joined(separator: " | "))
        if let who { click(who.middle); wait(0.6); scroll(-420, over: 0.4); wait(0.5); keep("14-who-joined"); check("and the row opens to each of them", listed().count > 4, "\(listed().count) rows: " + listed().flatMap(\.names).prefix(4).joined(separator: " | ")) }
        key(53); wait(0.6) } else { check("there is a bell", false) }
    closeMenu(); wait(0.4)

    // 5. Scrolling, beside the best this Mac can do.
    openList()
    film.start("4-scrolling")
    go(to: CGPoint(x: m.midX, y: m.midY + 60)); wait(0.6); _ = film.gaps()
    for down in [-1.0, 1, -1, 1] { scroll(down * 1500, over: 1.4) }
    let mine = pace(film.gaps()); keep("5-scrolled"); wait(0.5)
    film.end(); say("scrolling the list of \(here.count): " + mine.words)
    closeMenu()
    DispatchQueue.main.sync { plain.orderFrontRegardless() }; wait(0.8)
    film.start("4-scrolling-a-plain-list"); go(to: CGPoint(x: plain.frame.midX, y: screen.height - plain.frame.midY)); wait(0.5); _ = film.gaps()
    for down in [-1.0, 1, -1, 1] { scroll(down * 1500, over: 1.4) }
    let best = pace(film.gaps()); film.end(); DispatchQueue.main.sync { plain.orderOut(nil) }
    say("a plain list of macOS, here: " + best.words)
    check("the list scrolls about as smoothly as a plain one", mine.each > best.each * 0.8 && mine.p95 < best.p95 * 2 + 4, "\(Int(mine.each)) against \(Int(best.each)) pictures a second")

    // 6. A card opens at its full size, and "Open in" opens when the pointer rests on it.
    film.start("5-card")
    openMenu(); if let close = thing("Close the list", in: menu()) { click(close.middle); wait(0.9) }
    let chip = chips().first, someone = chip?.names.first ?? name
    if let r = chip {
        let old = Set(windows().map(\.id)); go(to: CGPoint(x: r.frame.minX + 60, y: r.frame.midY))
        var sizes: [CGSize] = []; let start = Date()
        while Date().timeIntervalSince(start) < 2.2 { if let card = windows().first(where: { !old.contains($0.id) && $0.alpha > 0.05 && (200...420).contains($0.frame.width) && $0.frame.height > 60 }) { if sizes.last != card.frame.size { sizes.append(card.frame.size) } }; wait(0.008) }
        keep("6-card"); tree("6-card")
        check("the card opens at its full size", sizes.count == 1, sizes.isEmpty ? "no card" : sizes.map { "\(Int($0.width))x\(Int($0.height))" }.joined(separator: " then "))
        if let open = thing("Open \(someone) in") {
            let had = Set(windows().map(\.id)); go(to: open.middle)
            let t = until(2.5) { windows().contains { !had.contains($0.id) && $0.frame.height > 60 && $0.alpha > 0.5 } }
            wait(0.6); keep("7-open-in"); tree("7-open-in"); check("“Open in” opens when the pointer rests on it, without a click", t != nil, t.map { String(format: "after %.2f s", $0) } ?? "nothing opened")
        } else { check("the card has “Open in”", false, words().prefix(80).joined(separator: " | ")) }

        // 7. Another name.
        if let pencil = thing("Rename \(someone)") { go(to: pencil.middle); wait(1) }
        let named = here.first { called[$0.session] == someone }!
        if let pencil = thing("Rename \(someone)") {
            click(pencil.middle); wait(0.7); key(0, .maskCommand); wait(0.1); type("Captain Cardigan"); wait(0.2); keep("8-renaming"); key(36); wait(1.5); keep("8-renamed")
            check("a new name is taken", until(4) { named.name == "Captain Cardigan" } != nil, "the AI hears: \(named.name)")
            called[named.session] = named.name
        } else { check("the card has a pencil", false) }
        closeMenu(); film.end()

        named.leave(); wait(2); named.arrive()
        check("the name is still there after the AI came back", until(6) { named.name == "Captain Cardigan" } != nil, named.name)
        // Its program starts anew, and the service tells it last from now on.
        let last = until(45) { rows().last?["name"] as? String == named.name }; say("the service tells \(named.name) last: \(last.map { String(format: "after %.0f s", $0) } ?? "no")")
    } else { check("an AI to rest on", false); closeMenu(); film.end() }

    // 8. Pinned, ordered and grouped, first by hand, then by an AI that was asked.
    film.start("6-arranged")
    openList(); wait(0.5)
    let two = here.compactMap { called[$0.session] }.filter { $0 != "Captain Cardigan" && row($0) != nil }
    if two.count > 2, let r = row(two[1]) {
        let was = shownRows()
        rightClick(r.middle); wait(0.7); keep("9-menu-of-a-row"); tree("9-menu-of-a-row")
        if let pin = thing("Pin", role: "AXMenuItem") { click(pin.middle); wait(1.6); keep("9-pinned"); tree("9-pinned"); let now = shownRows()
            check("a pin puts it on top", now.first == two[1], "\(two[1]); now: " + now.prefix(5).joined(separator: ", "))
            check("and nobody else moves", zip(now.dropFirst(), was.filter { $0 != two[1] }).allSatisfy { $0 == $1 } && now.count > 5, "before: " + was.prefix(6).joined(separator: ", ") + "; now: " + now.prefix(6).joined(separator: ", ")) } else { check("the row's menu has Pin", false, words().suffix(30).joined(separator: " | ")); key(53) }
        if let a = row(two[0]), let b = row(two[2]) {
            go(to: a.middle); wait(0.2); post(.leftMouseDown, a.middle); wait(0.25); go(to: CGPoint(x: b.frame.midX, y: b.frame.maxY - 3), dragging: true); wait(0.5); keep("10-dragging"); post(.leftMouseUp, hand); wait(1.2); keep("10-dragged")
            check("dragging changes the order", (row(two[0])?.frame.minY ?? 0) != a.frame.minY, "\(two[0]) from \(Int(a.frame.minY)) to \(Int(row(two[0])?.frame.minY ?? -1))")
        }
    } else { check("rows to arrange", false, "\(two.count)") }
    let helper = here[5], team = here[8...12].compactMap { called[$0.session] }
    var wish: [String: Any] = ["groups": [["name": "Launch", "of": team, "icon": "🚀", "colour": "#7C5CFF"], ["name": "Home", "of": here[13...16].compactMap { called[$0.session] }, "icon": "🏡"]], "pin": ["Launch"]]
    var told = helper.use("xdive_organize", wish); say("an AI, asked to organize: " + told.prefix(700))
    check("an AI that is asked to organize can do it at its first try", !told.hasPrefix("Nothing changed"))
    if told.hasPrefix("Nothing changed") { wish["room"] = "Main"; told = helper.use("xdive_organize", wish); say("and once more, with the room it was told: " + told.prefix(700)) }
    wait(1.5); keep("11-an-ai-arranged-it"); tree("11-an-ai-arranged-it")
    check("what the AI arranged is on the person's screen", thing("Launch", whole: false).map { menu()?.contains($0.middle) ?? false } ?? false, words(in: menu()).prefix(30).joined(separator: " | "))
    closeMenu(); film.end()

    // 9. Faces from three sets.
    film.start("7-faces")
    for (n, face) in ["dimensional-studio", "bright-badge-animals", "pastel-vinyl-toys"].enumerated() {
        let there = (try? FileManager.default.subpathsOfDirectory(atPath: app + "/Contents/Resources"))?.first { $0.contains("/\(face)/") && ($0.hasSuffix(".png") || $0.hasSuffix(".webp")) }
        let one = there.map { ($0 as NSString).lastPathComponent }.map { ($0 as NSString).deletingPathExtension } ?? "?"
        say("\(face)/\(one): " + helper.use("xdive_change_ai", ["who": called[here[8 + n].session] ?? "", "face": "\(face)/\(one)"]).prefix(200))
    }
    wait(2); openList(); wait(1); keep("12-faces"); tree("12-faces"); closeMenu(); film.end()

    // A second room, made by hand. Each has its own order, and all of them together one more.
    film.start("9-two-rooms")
    if goToRoom("New room") || goToRoom("New room…") {
        type("Studio"); wait(0.3); keep("16-a-new-room"); key(36); wait(1.5)
        for name in ["Paintbrush", "Easel", "Canvas"] { _ = service("/api/peers/spawn", ["harness_kind": "turn", "name": name, "room_id": "studio"]) }
        say("a new AI without a room: \((service("/api/peers/spawn", ["harness_kind": "turn", "name": "Ladder"]) as? [String: Any])?["peer"].map { "\($0)" }?.prefix(400) ?? "-")")
        wait(2); openList(); keep("17-the-second-room"); tree("17-the-second-room")
        check("the new room shows its three, and nobody of the first", ["Paintbrush", "Easel", "Canvas"].allSatisfy { row($0) != nil } && row(called[here[8].session] ?? "-") == nil, words(in: menu()).prefix(40).joined(separator: " | "))
        say("asked to put Canvas first there: " + helper.use("xdive_organize", ["room": "Studio", "pin": ["Canvas"]]).prefix(300))
        say("and across all rooms: " + helper.use("xdive_organize", ["room": "all", "groups": [["name": "Both rooms", "of": ["Paintbrush", called[here[9].session] ?? ""], "icon": "🪐"]], "pin": ["Both rooms"]]).prefix(300))
        wait(1.5); check("one AI put the second room in order, on the person's screen", (row("Canvas")?.frame.minY ?? 9999) < (row("Paintbrush")?.frame.minY ?? 0)); keep("18-the-second-room-in-order")
        closeMenu(); goToRoom("All rooms"); openList(); keep("19-all-rooms"); tree("19-all-rooms")
        check("across all rooms there is a group with one from each", thing("Both rooms", whole: false) != nil); closeMenu()
        goToRoom("Main"); openList(); keep("20-back-in-the-first"); tree("20-back-in-the-first"); check("the first room is as it was left", thing("Launch", whole: false) != nil && thing("Both rooms", whole: false) == nil); closeMenu()
    } else { check("a second room can be made", false) }
    closeMenu(); film.end()

    // 10. xDive ends, all of it, and starts again.
    let old = xdive
    for args in [["-9", "-x", "xdive"], ["-9", "-f", "xdive-daemon serve"]] { let k = Process(); k.executableURL = URL(fileURLWithPath: "/usr/bin/pkill"); k.arguments = args; try? k.run(); k.waitUntilExit() }
    until(10) { service("/health") == nil }; say("xDive (\(old)) and its service are gone: \(service("/health") == nil)")
    let again = Process(); again.executableURL = URL(fileURLWithPath: app + "/Contents/MacOS/xdive"); again.standardOutput = FileHandle.nullDevice; again.standardError = FileHandle.nullDevice; try? again.run()
    until(60) { service("/health") != nil }; wait(6); xdive = findXdive()
    say("xDive runs again as \(xdive)")
    let still = here.filter(\.isHere)
    var now = Dictionary(uniqueKeysWithValues: still.map { ($0.session, $0.name) })
    if still.count < here.count || now.values.contains("?") { for one in here where now[one.session] == nil || now[one.session] == "?" { one.leave(); one.arrive(); now[one.session] = one.name }; say("\(here.count - still.count) had to start their connection again") }
    let changed = here.filter { called[$0.session] != now[$0.session] }.map { "\(called[$0.session] ?? "-") is now \(now[$0.session] ?? "-")" }
    check("after xDive ended and started again, all \(here.count) have the name they had, the given one too", changed.isEmpty, changed.prefix(8).joined(separator: "; "))
    wait(3); film.start("8-after-the-restart"); openList(); wait(1.5); keep("13-after-the-restart"); tree("13-after-the-restart")
    check("and the groups are where they were", thing("Launch", whole: false) != nil); closeMenu(); film.end()
    here.forEach { $0.leave() }
}

/// A page of another app. It counts the clicks that reach it.
final class Page: NSView {
    nonisolated(unsafe) var clicks = 0
    override func mouseDown(with event: NSEvent) { clicks += 1 }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.95, alpha: 1).setFill(); bounds.fill()
        ("A page of another app" as NSString).draw(at: NSPoint(x: 48, y: 20), withAttributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.black])
    }
}

let me = NSApplication.shared
me.setActivationPolicy(.accessory)
/// A list as macOS makes it, to compare with.
let plain = NSPanel(contentRect: NSRect(x: 300, y: 120, width: 400, height: 520), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
final class PlainRows: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { 84 }
    func tableView(_ t: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? { let v = NSTextField(labelWithString: "\(titles[row % titles.count])"); v.font = .systemFont(ofSize: 13); return v }
}
let plainRows = PlainRows(), table = NSTableView(), scroller = NSScrollView(frame: plain.contentLayoutRect)
table.addTableColumn(NSTableColumn(identifier: .init("one"))); table.rowHeight = 40; table.dataSource = plainRows; table.delegate = plainRows; table.headerView = nil
scroller.documentView = table; scroller.hasVerticalScroller = true; scroller.autoresizingMask = [.width, .height]; plain.contentView = scroller; plain.level = .floating
let page = Page(frame: NSRect(x: 0, y: 0, width: 440, height: 200))
let under = NSPanel(contentRect: page.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
under.contentView = page; under.level = .normal; under.hidesOnDeactivate = false; page.autoresizingMask = [.width, .height]
Thread.detachNewThread { wait(1); tryIt(); print(failed == 0 ? "ALL PASSED" : "\(failed) FAILED"); exit(failed == 0 ? 0 : 1) }
me.run()
