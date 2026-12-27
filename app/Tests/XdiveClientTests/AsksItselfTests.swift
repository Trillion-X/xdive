import AppKit
import Testing
import WebKit
import XdiveCore

@testable import XdiveClient

/// On Dec 26 xdive went down under somebody's hands: its drawing layer had the focus, the check for passwords asked from its own thread
/// who has the focus, macOS answered inside xdive on that thread, and WebKit ended the program.
@Suite(.serialized) @MainActor struct AsksItselfTests {
    /// A window that has the keys, out of sight.
    private func window(with view: NSView) -> NSWindow {
        _ = NSApplication.shared.setActivationPolicy(.accessory)
        let panel = KeyPanel(contentRect: CGRect(x: -3000, y: -3000, width: 300, height: 200), styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        view.frame = CGRect(x: 10, y: 10, width: 200, height: 100)
        panel.contentView?.addSubview(view)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(view)
        return panel
    }

    @Test func aWebPageOfItsOwnWithTheFocusIsAskedOnMain() async throws {
        let web = WKWebView(frame: .zero)
        let window = window(with: web)
        defer { window.close() }
        web.loadHTMLString("<input id=a autofocus>", baseURL: nil)
        try await Task.sleep(for: .milliseconds(600))
        try #require(NSApp.keyWindow === window, "without the keys this shows nothing")
        for _ in 0 ..< 20 {
            await Task.detached {
                _ = SecureFieldMask.probeFocused(.app(getpid()))
                _ = SecureFieldMask.probeFocused(.screen(front: getpid()))
                _ = AXSearch.focus(of: .current)
                _ = try? Executor(mode: .background).whoHasTheKeys()
                _ = AXNode.application(pid: getpid()).first { _ in false }
            }.value
        }
    }

    /// A key that is typed in this moment lands in the next window, and that one can be a password app's.
    @Test func aWindowThatHasJustClosedHasTheKeysNoMore() throws {
        let window = window(with: NSTextField(string: ""))
        try #require(NSApp.keyWindow === window)
        #expect(try Executor(mode: .background).whoHasTheKeys() == getpid())
        window.close()
        #expect(try Executor(mode: .background).whoHasTheKeys() != getpid())
    }

    /// Then nobody knows who gets what is typed, and it can be a password app.
    @Test func whileMainCannotSayWhoHasTheKeysNothingIsTyped() async throws {
        let window = window(with: NSTextField(string: ""))
        defer { window.close() }
        try #require(NSApp.keyWindow === window)
        let typed = Task.detached { () -> (ok: Bool, sent: Int) in
            let poster = RecordingPoster(), hands = Executor(mode: .drive, poster: poster)
            hands.isClosed = { $0 == 7 }
            hands.frontmostPID = { 8 }
            let out = hands.execute(.type(text: "hi"), mapping: Mapping(shotW: 100, shotH: 100, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 100, heightPt: 100, scale: 1)))
            return (out.ok, poster.log.count)
        }
        Thread.sleep(forTimeInterval: 1)  // main is busy
        let (ok, sent) = await typed.value
        #expect(!ok && sent == 0, "\(sent) pieces went out")
    }

    @Test func whenMainHasNoTimeNobodyWaitsLongAndNothingHappensLater() async throws {
        nonisolated(unsafe) var isDone = false
        let asks = Task.detached { () -> (String, Double) in
            let start = Date()
            let said = AsksItself.onMain(within: 0.1, otherwise: "no time") { isDone = true; return "done" }
            return (said, Date().timeIntervalSince(start))
        }
        Thread.sleep(forTimeInterval: 0.6)  // main is busy
        let (said, took) = await asks.value
        try await Task.sleep(for: .milliseconds(100))
        #expect(said == "no time" && took < 0.4 && !isDone, "\(said) after \(took) s")
    }

    @Test func whatHasBegunIsWaitedFor() async {
        let said = await Task.detached { AsksItself.onMain(within: 0.1, otherwise: "no time") { Thread.sleep(forTimeInterval: 0.3); return "done" } }.value
        #expect(said == "done")
    }

    private final class KeyPanel: NSPanel { override var canBecomeKey: Bool { true } }
}
