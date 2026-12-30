import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// `xdive://pane-voice/Speed` shows somebody that part of xdive, and only shows it.
@MainActor struct OwnLinksTests {
    /// As another page writes it.
    static func address(_ thing: OwnThing) throws -> URL {
        let name = thing.query?.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        return try #require(URL(string: "xdive://\(thing.in.dropFirst("screen:xdive/".count))\(name.map { "/\($0)" } ?? "")"))
    }
    private func target(_ address: String) -> Tour.Target? { URL(string: address).flatMap(OwnLinks.target) }

    @Test func everyThingOnTheListHasAnAddress() throws {
        let things = OwnThing.all.filter { $0.in.hasPrefix("screen:xdive/") }
        #expect(things.count > 40)
        for thing in things {
            let address = try Self.address(thing), meant = try #require(OwnLinks.target(address), "\(address)")
            #expect(TourWords.thing(meant) == thing)
            let loud = try #require(URL(string: address.absoluteString.replacingOccurrences(of: "xdive:", with: "XDIVE:")))
            #expect(OwnLinks.target(loud) == meant)
            // It is in the popover itself, on a page of Settings, or in a card something on the list opens.
            #expect(thing.in == TourWords.popover || OwnLinks.pane(meant) != nil || TourWords.opener(meant) != nil, "nothing opens \(address)")
        }
    }

    @Test func anAddressNamesAScreenOrAThingOnIt() {
        let popover = Tour.Target(from: .words, screen: TourWords.popover)
        for address in ["xdive://", "xdive:///", "xdive://menu-bar-popover", "xdive://menu-bar-popover/"] { #expect(target(address) == popover, "\(address)") }
        #expect(target("xdive://settings") == Tour.Target(from: .words, screen: OwnLinks.settings))
        #expect(target("xdive://settings/vOICE").flatMap(OwnLinks.pane) == .voice)
        #expect(target("xdive://pane-voice").flatMap(OwnLinks.pane) == .voice)
        #expect(target("xdive://menu-bar-popover/message") == Tour.Target(from: .words, screen: TourWords.popover, query: "Message "))
        // A whole card is opened by what opens it, and the popover by nothing in it.
        #expect(target("xdive://controls-popover").flatMap(TourWords.opener)?.query == "Controls and settings")
        #expect(target("xdive://invite-popover").flatMap(TourWords.opener)?.query == "Invite")
        #expect(TourWords.opener(popover) == nil)
    }

    @Test(arguments: ["xdive://room/abc", "xdive://room", "xdive://agent", "xdive://open?room=1", "xdive://settings/Nothing", "xdive://nowhere/Voice", "xdive:///Voice",
                      "xdive://menu-bar", "xdive://menu-bar/xdive", "xdive://drawing-bar/Done", "xdive://settings/Voice?press=1", "xdive:pane-voice", "https://settings/Voice"])
    func whatItDoesNotKnowIsNothing(_ address: String) {
        #expect(target(address) == nil)
    }
}

/// With xdive's real windows, which nobody sees. They are looked at by their names, as in the tests of the tours, and never at the same time.
extension TourTests {
    /// SwiftUI draws a window nobody sees only when it is asked to.
    private func whileDrawn(_ look: () async throws -> Void) async throws {
        let drawing = Task { @MainActor in
            while !Task.isCancelled {
                for window in NSApp.windows where OwnControls.isOpen(window) { window.contentView?.layoutSubtreeIfNeeded() }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { drawing.cancel() }
        try await look()
    }

    @Test func anAddressOpensAPageOfSettingsAndFindsWhatIsFurtherDown() async throws {
        let suite = "ai.xdive.tests.links.\(UUID().uuidString)", store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let state = AppState(store: store), navigation = SettingsNavigationState(), marks = LiveMarks()
        state.surfaceShare = LiveSurfaceShareController(transport: { _ in ["ok": true] })
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
        let window = NSWindow(contentViewController: AppWindows.host(OwnLinks.settings) {
            SettingsView(state: state, navigation: navigation).frame(minWidth: 820, maxWidth: 820, minHeight: 600, maxHeight: .infinity)
        })
        window.setContentSize(NSSize(width: 820, height: 600))
        window.isReleasedWhenClosed = false
        let was = (OwnControls.isOpen, OwnControls.isInSight)
        OwnControls.isOpen = { $0 === window }
        OwnControls.isInSight = { _, _ in true }
        defer { (OwnControls.isOpen, OwnControls.isInSight) = was; window.close() }

        try await whileDrawn {
            try await settle(window, 8)
            #expect(!OwnControls.open.contains("screen:xdive/pane-voice"))
            let page = try #require(URL(string: "xdive://settings/Voice").flatMap(OwnLinks.target).flatMap(OwnLinks.pane))
            navigation.navigate(to: page)
            try await settle(window, 8)
            #expect(OwnControls.open.contains("screen:xdive/pane-voice"))

            // How they may interrupt is there once the service has said how they can.
            state.voiceStack.apply(try VoiceStackTests.snapshot(VoiceStackTests.answer()))
            for thing in OwnThing.all where ["screen:xdive/pane-voice", "screen:xdive/pane-sharing"].contains(thing.in) {
                let target = try #require(OwnLinks.target(OwnLinksTests.address(thing)))
                navigation.navigate(to: try #require(OwnLinks.pane(target)))
                await OwnLinks.points(at: target, on: marks)
                #expect(marks.shown.last?.says == thing.says, "\(thing.query ?? "") isn't circled")
            }
            #expect(!state.surfaceShare.isSharing, "“Live share” is only pointed at")
        }
    }

    @Test func anAddressOpensTheCardAndPressesNothingInIt() async throws {
        let suite = "ai.xdive.tests.links.\(UUID().uuidString)", store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let state = AppState(store: store), group = ScreenLookHoverPopoverGroup.xdive(), marks = LiveMarks()
        state.status = .connected
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
        state.actors = [ActorSeen(id: "live:1", name: "Ada", voice: nil, working_on: nil, speaking: false, provider: "claude-code", on_call: true)]
        state.surfaceShare = LiveSurfaceShareController(transport: { payload in
            guard payload["op"] as? String == "surface_share" else { return ["ok": true] }
            return ["ok": true, "room_id": "room-1", "public_url": "https://join.example/r/room-1#t=p", "reach_scope": "global"]
        })
        group.ordersPanelFront = false
        group.submenu.ordersPanelFront = false
        let window = NSWindow(contentViewController: AppWindows.host(TourWords.popover) { PopoverView(state: state, hoverGroup: group) })
        window.isReleasedWhenClosed = false
        let others = NSApp.windows.filter { $0 !== window }, was = (OwnControls.isOpen, OwnControls.isInSight)
        OwnControls.isOpen = { one in
            one === window || (one as? ScreenLookHoverPopoverPanel).map { !$0.ordersFront } == true && !others.contains { $0 === one }
        }
        OwnControls.isInSight = { _, _ in true }
        defer { group.dismissAll(); (OwnControls.isOpen, OwnControls.isInSight) = was; window.close() }

        try await whileDrawn {
            try await settle(window, 8)
            for (screen, name) in [("menu-bar-popover", "Live"), ("controls-popover", "AI cursors"), ("invite-popover", "Send link and share your screen"),
                                   ("invite-popover", "Copy link and share your screen")] {
                let thing = try #require(OwnThing.all.first { $0.in == "screen:xdive/\(screen)" && $0.query == name })
                await OwnLinks.points(at: try #require(OwnLinks.target(OwnLinksTests.address(thing))), on: marks)
                #expect(marks.shown.last?.says == thing.says, "\(name) isn't circled")
            }
            #expect(!state.live && !state.surfaceShare.isSeen, "it was pressed")
            let controls = OwnControls()
            controls.read(true)
            defer { controls.read(false) }
            for card in ["room-switcher", "notifications-popover", "screen-access-popover", "drops-inbox-popover", "sound-mixer-popover", "invite-popover", "add-peer"] {
                let whole = try #require(URL(string: "xdive://\(card)").flatMap(OwnLinks.target))
                #expect(await controls.reaches(whole) != nil, "\(card) isn't open")
            }
            #expect(!state.live && !state.surfaceShare.isSeen, "it was pressed")
        }
    }
}
