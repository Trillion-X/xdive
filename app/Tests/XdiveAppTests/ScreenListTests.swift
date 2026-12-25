import AppKit
import SwiftUI
import Testing
import TrillionScreens
@testable import XdiveApp
import XdiveClient

/// xdive opens its screens by address, from screens-in-this-project.json at the project root.
@Suite(.serialized) struct ScreenListTests {
    /// Menus and alerts belong to the system, and nothing shows the model offer.
    static let opensAnotherWay = ["app-menu-bar", "dock-menu", "model-offer-notice", "rename-seat-alert", "status-menu", "talk-submenu", "voices-submenu"]
        .map { "screen:xdive/\($0)" }
    static let listFile = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("screens-in-this-project.json")

    @MainActor @Test func theAppShipsTheProjectsListAndItNamesEveryScreen() throws {
        let list = try ScreenList.load(from: Self.listFile)
        #expect(list.refused.isEmpty)
        #expect(ScreenOpener.xdiveList(from: Self.listFile) == list, "a screen has no usable row, so the built-in list was used")
        #expect(list.screens.map(\.address).sorted() == (ScreenOpener.xdiveAddresses + Self.opensAnotherWay).sorted())
        #expect(Set(AppWindows.frames.keys).isSubset(of: ScreenOpener.xdiveAddresses))
        for row in list.screens {
            #expect(ScreenOpener().row(row.address) == row, "the app does not ship this row")
        }
    }

    @MainActor @Test func everyScreenOpensWhenTheListIsMissingOrDamaged() throws {
        let whole = try String(contentsOf: Self.listFile, encoding: .utf8)
        let settings = #""address": "screen:xdive/settings""#
        try #require(whole.contains(settings))
        let damaged = [
            "empty": "",
            "cut short": String(whole.prefix(whole.count / 2)),
            "not text": "\u{0}\u{1}",
            "another schema": whole.replacingOccurrences(of: "trillion.screen-list.v1", with: "trillion.screen-list.v9"),
            "no screens": #"{"schema":"trillion.screen-list.v1","screens":[]}"#,
            "settings row lost": whole.replacingOccurrences(of: settings, with: #""address": "screen:xdive/other""#),
            "pane row lost": whole.replacingOccurrences(of: "xdive/pane-voice\"", with: "xdive/pane-other\""),
            "settings row damaged": whole.replacingOccurrences(of: settings, with: settings + #", "level": 1, "level": 1"#),
            "opens nowhere": whole.replacingOccurrences(of: #""mac""#, with: #""web""#),
        ]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-screen-list-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var files: [(String, URL?)] = [("no file name", nil), ("no file", folder.appendingPathComponent("none.json"))]
        for (name, text) in damaged {
            let file = folder.appendingPathComponent("\(name).json")
            try Data(text.utf8).write(to: file)
            files.append((name, file))
        }

        for (name, file) in files {
            let screens = ScreenOpener(list: ScreenOpener.xdiveList(from: file), host: "mac")
            var drawn: [String] = []
            screens.drawNotices { notice in
                let _ = Issue.record("\(name): \(notice.address) shows \"\(notice.sentence)\"")
                Text(notice.sentence)
            }
            for address in ScreenOpener.xdiveAddresses {
                screens.finished(address) {
                    let _ = drawn.append(address)
                    Color.red
                }
                #expect(ImageRenderer(content: screens.view(address).frame(width: 40, height: 40)).cgImage != nil)
            }
            #expect(Set(drawn) == Set(ScreenOpener.xdiveAddresses), "\(name)")
        }
    }

    /// The command-line client ships alone, so a missing list says nothing there. A damaged one always does.
    @MainActor @Test func onlyTheAppComplainsThatItsListIsMissing() {
        func says(_ file: URL?, inApp: Bool) -> Int {
            var said: [String] = []
            let list = ScreenOpener.xdiveList(from: file, inApp: inApp) { said.append($0) }
            #expect(list.screens.count == ScreenOpener.xdiveAddresses.count)
            return said.count
        }
        #expect(says(nil, inApp: true) == 1)
        #expect(says(nil, inApp: false) == 0)
        #expect(says(URL(fileURLWithPath: #filePath), inApp: false) == 1)
    }

    @MainActor @Test func everyWindowKeepsItsFrameAndAnUnknownNameGetsTheDefaultWindow() throws {
        let state = try sampleState()
        let plain: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        let settings = plain.union([.resizable, .fullSizeContentView])
        let expected: [(name: String, title: String, style: NSWindow.StyleMask, size: CGSize?)] = [
            ("settings", "", settings, CGSize(width: SettingsMetrics.windowWidth, height: SettingsMetrics.windowHeight)),
            ("history", "", settings, CGSize(width: SettingsMetrics.windowWidth, height: SettingsMetrics.windowHeight)),
            ("disclosure", "What xdive sends", plain, nil),
            ("default-window", "xdive", plain, nil),
            ("no window has this name", "xdive", plain, nil),
        ]
        #expect(expected.count == AppWindows.frames.count + 1)
        for window in expected {
            let w = AppWindows.make(window.name, state: state)
            w.isReleasedWhenClosed = false
            #expect(w.title == window.title, "\(window.name)")
            #expect(w.styleMask == window.style, "\(window.name)")
            #expect(w.isVisible == false)
            let fits = w.contentViewController?.view.fittingSize ?? .zero
            #expect(fits.width > 100 && fits.height > 100, "\(window.name) is empty")
            if let size = window.size { #expect(w.frame.size == size, "\(window.name)") }
        }
    }

    /// The menu-bar popover is measured before its panel exists and again as it grows, so the opener must add nothing.
    @MainActor @Test func theOpenerAddsNothingToThePopoversSizeOrPicture() async throws {
        let state = try sampleState()
        let anchor = PopoverAnchorState()
        func popover() -> some View {
            PopoverPanelHostView(
                anchor: anchor,
                buildContent: { _, _, _, width, height in PopoverView(state: state, preferredWidth: width, preferredHeight: height) },
                onSizeChange: { _ in }
            )
            .environment(\.popoverShotStatic, true)
            .environment(\.livingAvatarStatic, true)
        }
        let direct = NSHostingController(rootView: popover())
        let opened = AppWindows.host("screen:xdive/menu-bar-popover") { popover() }
        let limit = CGSize(width: 900, height: 2_000)
        var widths = Set<CGFloat>()
        for width in [nil, 420, 560] as [CGFloat?] {
            anchor.customWidth = width
            // A busy Mac takes a moment to follow.
            for _ in 0..<60 {
                for host in [direct.view, opened.view] { host.layoutSubtreeIfNeeded() }
                try await Task.sleep(for: .milliseconds(50))
                let size = direct.sizeThatFits(in: limit).width
                if !widths.contains(size), opened.sizeThatFits(in: limit).width == size { break }
            }
            let size = direct.sizeThatFits(in: limit)
            #expect(opened.sizeThatFits(in: limit) == size)
            widths.insert(size.width)
        }
        #expect(widths.count == 3, "the popover did not follow its anchor")
        func picture(_ view: some View) -> NSBitmapImageRep? {
            // A still picture has no mark by which a screen is found: it is none.
            let renderer = ImageRenderer(content: view.environment(\.livingAvatarStatic, true))
            return renderer.nsImage?.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))
        }
        /// How much two pictures differ: how many bytes, the first and the last row, and the most in one byte. Nothing when they are the same.
        func difference(_ one: NSBitmapImageRep, _ other: NSBitmapImageRep) -> String {
            guard one.size == other.size, one.bytesPerPlane == other.bytesPerPlane, let a = one.bitmapData, let b = other.bitmapData else { return "\(one.size) and \(other.size)" }
            let off = (0..<one.bytesPerPlane).filter { a[$0] != b[$0] }
            guard let first = off.first, let last = off.last else { return "" }
            return "\(off.count) of \(one.bytesPerPlane) bytes, rows \(first / one.bytesPerRow) to \(last / one.bytesPerRow), at most \(off.map { abs(Int(a[$0]) - Int(b[$0])) }.max() ?? 0)"
        }
        _ = picture(direct.rootView)  // the first picture brings what the next ones find ready
        let before = try #require(picture(direct.rootView)), again = try #require(picture(direct.rootView)), after = try #require(picture(opened.rootView))
        #expect(difference(before, again) == "", "the popover alone is not the same twice")
        #expect(difference(before, after) == "")
    }

    @MainActor private func sampleState() throws -> AppState {
        _ = NSApplication.shared
        let suite = "ai.xdive.tests.screen-list"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        let state = AppState(store: store)
        state.keyIsSaved = { _ in true }
        return state
    }
}
