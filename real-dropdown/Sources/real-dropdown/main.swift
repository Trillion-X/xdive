import AppKit
import ScreenCaptureKit
import ScreenLookMacChrome
import SwiftUI

// Tries the shared dropdown with a real pointer and real keys, with 300 models in it and with three. Only for a Mac that nobody uses.
//   real-dropdown OUT LOOK      OUT: a folder for the pictures   LOOK: the folder with mac-look/ and Resources/Tokens/ (app/Sources/XdiveClient)
setbuf(stdout, nil)
let out = CommandLine.arguments[1], rows = URL(fileURLWithPath: CommandLine.arguments[2])
let began = Date()
var failed = 0
func say(_ s: String) { print(String(format: "%6.1f  %@", Date().timeIntervalSince(began), s)) }
func check(_ what: String, _ ok: Bool, _ why: @autoclosure () -> String = "") { say((ok ? "PASS  " : "FAIL  ") + what + (ok ? "" : "  " + why())); if !ok { failed += 1 } }
func wait(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

// MARK: The page

final class Picked: ObservableObject { @Published var model = "Google 20"; @Published var fruit = "Apple" }
let makers = ["Anthropic", "OpenAI", "Google", "DeepSeek", "OpenRouter"]
let models = makers.flatMap { maker in (0..<60).map { ScreenLookDropdownOption(value: "\(maker) \($0)", label: "Model \($0)", group: maker) } }

struct Page: View {
    @ObservedObject var picked: Picked
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScreenLookDropdown(selection: $picked.model, options: models, minWidth: 200, maxWidth: 200, popoverMinWidth: 280, accessibilityLabel: "Thinks with").frame(width: 200)
            Spacer().frame(height: 40)
            ScreenLookDropdown(selection: $picked.fruit, simpleOptions: ["Apple", "Banana", "Cherry"].map { ($0, $0) }, minWidth: 200, maxWidth: 200, accessibilityLabel: "Fruit").frame(width: 200)
        }
        .padding(40).frame(width: 560, height: 480, alignment: .topLeading).background(Color(nsColor: .windowBackgroundColor))
    }
}
/// The page beside a real sidebar, with the search field that Settings has there.
struct Whole: View {
    @State private var words = ""
    var body: some View {
        NavigationSplitView {
            List { ScreenLookSearchField(prompt: "Search settings", text: $words); ForEach(["General", "Voice", "Models"], id: \.self) { Text($0) } }
                .listStyle(.sidebar).navigationSplitViewColumnWidth(220)
        } detail: { Page(picked: picked) }
    }
}
let picked = Picked()
let app = NSApplication.shared
app.setActivationPolicy(.regular)
MacLook.current = try! MacLook.load(palette: rows.appendingPathComponent("Resources/Tokens/screen-look-palette.json"), rows: rows.appendingPathComponent("mac-look"), rows.appendingPathComponent("mac-look-app"))
let window = NSWindow(contentRect: NSRect(x: 60, y: 260, width: 800, height: 480), styleMask: [.titled, .closable], backing: .buffered, defer: false)
window.title = "Dropdown"; window.contentView = NSHostingView(rootView: Whole()); window.isReleasedWhenClosed = false
window.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)

func main<T>(_ work: @escaping () -> T) -> T { DispatchQueue.main.sync(execute: work) }
func list() -> CGRect? {
    main {
        guard let w = app.windows.first(where: { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }) else { return nil }
        return CGRect(x: w.frame.minX, y: NSScreen.screens[0].frame.maxY - w.frame.maxY, width: w.frame.width, height: w.frame.height)
    }
}
/// Every text a screen reader finds in our windows, with its place.
func everything() -> [(text: String, at: CGRect)] {
    var found: [(String, CGRect)] = []
    func value(_ of: AXUIElement, _ name: String) -> CFTypeRef? { var v: CFTypeRef?; AXUIElementCopyAttributeValue(of, name as CFString, &v); return v }
    func walk(_ e: AXUIElement, _ depth: Int) {
        var r = CGRect.zero
        if let f = value(e, "AXFrame") { AXValueGetValue(f as! AXValue, .cgRect, &r) }
        for name in ["AXTitle", "AXValue", "AXDescription"] { if let s = value(e, name) as? String, !s.isEmpty { found.append((s, r)); break } }
        if depth < 40 { (value(e, "AXChildren") as? [AXUIElement])?.forEach { walk($0, depth + 1) } }
    }
    (value(AXUIElementCreateApplication(getpid()), "AXWindows") as? [AXUIElement])?.forEach { walk($0, 0) }
    return found
}
/// Those in the open list.
func texts() -> [(text: String, at: CGRect)] {
    guard let part = list() else { return [] }
    return everything().filter { part.contains(CGPoint(x: $0.at.midX, y: $0.at.midY)) && !$0.text.contains(":") && $0.text != "Dropdown" }
}
/// Where a dropdown is, by its name.
func trigger(_ name: String) -> CGPoint {
    let at = everything().first { $0.text.hasPrefix(name + ":") }?.at ?? .zero
    return CGPoint(x: at.midX, y: at.midY)
}
func shot() -> CGImage? {
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var image: CGImage?
    Task.detached {
        defer { done.signal() }
        do {
            guard let display = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).displays.first else { return }
            let how = SCStreamConfiguration(); (how.width, how.height) = (display.width * 2, display.height * 2)
            image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: how)
        } catch { say("no picture: \(error.localizedDescription)") }
    }
    _ = done.wait(timeout: .now() + 15)
    return image
}
func keep(_ name: String) {
    guard let image = shot() else { return }
    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
}
/// How well the words in a part of the screen can be read: the strongest contrast to what is behind them, taken from the part's right end.
func contrast(_ part: CGRect) -> Double {
    guard let piece = shot()?.cropping(to: CGRect(x: part.minX * 2, y: part.minY * 2, width: part.width * 2, height: part.height * 2)) else { return 0 }
    let picture = NSBitmapImageRep(cgImage: piece)
    func light(_ x: Int, _ y: Int) -> Double {
        guard let c = picture.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return 0 }
        func part(_ v: CGFloat) -> Double { v <= 0.03928 ? Double(v) / 12.92 : pow((Double(v) + 0.055) / 1.055, 2.4) }
        return 0.2126 * part(c.redComponent) + 0.7152 * part(c.greenComponent) + 0.0722 * part(c.blueComponent)
    }
    let ground = light(picture.pixelsWide - 6, picture.pixelsHigh / 2)
    var most = 1.0
    for x in 0..<(picture.pixelsWide / 2) { for y in 4..<(picture.pixelsHigh - 4) { let l = light(x, y); most = max(most, (max(l, ground) + 0.05) / (min(l, ground) + 0.05)) } }
    return most
}
func hint(_ words: String) -> Double { everything().first { $0.text == words }.map { contrast($0.at) } ?? 0 }

// MARK: A hand

func click(_ p: CGPoint) {
    for kind in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        let e = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: p, mouseButton: .left)
        if kind != .mouseMoved { e?.setIntegerValueField(.mouseEventClickState, value: 1) }
        e?.post(tap: .cghidEventTap); wait(0.05)
    }
}
func key(_ code: CGKeyCode, _ text: String? = nil) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        if let text { let u = Array(text.utf16); e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u) }
        e?.post(tap: .cghidEventTap); wait(0.02)
    }
}
func type(_ words: String) { words.forEach { key(0, String($0)); wait(0.03) }; wait(0.4) }
let (enter, escape, down, up): (CGKeyCode, CGKeyCode, CGKeyCode, CGKeyCode) = (36, 53, 125, 126)
/// Clicks on a dropdown. How long until its list is there.
func open(_ name: String) -> Double? {
    let at = trigger(name)
    click(CGPoint(x: at.x + 200, y: at.y)); wait(0.2)                       // beside it first, so nothing is open
    CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: at, mouseButton: .left)?.post(tap: .cghidEventTap); wait(0.2)
    for kind in [CGEventType.leftMouseDown, .leftMouseUp] { let e = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: at, mouseButton: .left); e?.setIntegerValueField(.mouseEventClickState, value: 1); e?.post(tap: .cghidEventTap) }
    let start = Date()
    while Date().timeIntervalSince(start) < 5 { if list() != nil { let t = Date().timeIntervalSince(start); wait(0.7); return t }; wait(0.005) }
    return nil
}
func model() -> String { main { picked.model } }
func ms(_ t: Double?) -> String { t.map { "\(Int($0 * 1000)) ms" } ?? "never" }

func tryIt() {
    say("macOS \(ProcessInfo.processInfo.operatingSystemVersionString), may move the pointer: \(CGPreflightPostEventAccess()), may read programs: \(AXIsProcessTrusted())")
    let (long, short) = ("Thinks with", "Fruit")
    keep("0-page")
    var reads = hint("Search settings")
    check(String(format: "the hint in the sidebar can be read (contrast %.1f)", reads), reads >= 4.4)
    var took = open(long)
    keep("1-open")
    check("a list of 300 opens (\(ms(took)))", took != nil)
    var seen = texts().map(\.text)
    check("it opens at the model that is picked", seen.contains("Model 20") && !seen.contains("Model 2"), "\(seen)")
    reads = hint("Search")
    check(String(format: "the hint in the list can be read (contrast %.1f)", reads), reads >= 4.4)
    say("rows made: \(seen.filter { $0.hasPrefix("Model ") }.count) of 300")

    type("openr 17"); keep("2-typed")
    seen = texts().map(\.text)
    check("typing finds the one model of that maker", seen.filter { $0.hasPrefix("Model ") } == ["Model 17"] && seen.contains("OpenRouter"), "\(seen)")
    key(enter); wait(0.5)
    check("Return picks it and closes the list", model() == "OpenRouter 17" && list() == nil, model())

    took = open(long)
    key(down); key(down); wait(0.2); key(enter); wait(0.5)
    check("two arrows down and Return pick the second one below (opened in \(ms(took)))", model() == "OpenRouter 19" && list() == nil, model())

    _ = open(long)
    for _ in 1...15 { key(down) }
    wait(0.5); keep("3-arrows")
    let place = list() ?? .zero, reached = texts().first { $0.text == "Model 34" }
    check("the list follows the arrows", reached.map { place.contains($0.at) } ?? false, "\(texts().map(\.text))")
    key(up); wait(0.1); key(enter); wait(0.5)
    check("and Return picks where they stopped", model() == "OpenRouter 33", model())

    _ = open(long)
    type("zz"); keep("4-nothing")
    seen = texts().map(\.text)
    check("words that nothing has say so", seen.contains("Nothing found"), "\(seen)")
    key(enter); wait(0.3)
    check("Return then picks nothing", model() == "OpenRouter 33" && list() != nil, model())
    key(escape); wait(0.5)
    check("Escape closes the list and changes nothing", model() == "OpenRouter 33" && list() == nil, model())

    _ = open(long)
    if let row = texts().first(where: { $0.text == "Model 31" }) { click(CGPoint(x: row.at.midX, y: row.at.midY)); wait(0.5) }
    check("a click picks", model() == "OpenRouter 31" && list() == nil, model())

    took = open(short); keep("5-short")
    seen = texts().map(\.text)
    check("a short list has no search field (\(ms(took)))", took != nil && !seen.contains("Search") && seen.contains("Cherry"), "\(seen)")
    type("c"); key(enter); wait(0.5)
    check("there a letter jumps, as before", main { picked.fruit } == "Cherry", main { picked.fruit })

    main { app.appearance = NSAppearance(named: .darkAqua) }
    wait(0.5); reads = hint("Search settings")
    check(String(format: "in dark mode too: sidebar (contrast %.1f)", reads), reads >= 4.4)
    _ = open(long); keep("6-dark"); reads = hint("Search")
    check(String(format: "and list (contrast %.1f)", reads), reads >= 4.4)
    type("opena"); keep("7-dark-typed"); key(escape)
    print(failed == 0 ? "ALL PASSED" : "FAILED: \(failed)")
    exit(failed == 0 ? 0 : 1)
}
DispatchQueue.global().asyncAfter(deadline: .now() + 2) { tryIt() }
app.run()
