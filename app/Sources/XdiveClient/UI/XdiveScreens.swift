import Foundation
import SwiftUI
import TrillionScreens

/// xdive's screens open by address, from screens-in-this-project.json at the project root.
extension ScreenOpener {
    /// An opener holds the values its screens were given, so each window, and each drawing of a view, makes its own.
    public convenience init() {
        self.init(list: Self.shippedList, host: "mac")
    }

    /// Opens one screen where it should appear. The screen is built right here, so it reads the same values and follows
    /// the same changes as a view written in this place.
    public static func open<Screen: View>(_ address: String, @ViewBuilder _ screen: () -> Screen) -> AnyView {
        let built = screen()
        let screens = ScreenOpener()
        screens.finished(address) { built }
        return screens.marked(address)
    }

    /// The screen at this address, which can be found while it is open (`OwnControls`).
    public func marked(_ address: String) -> AnyView { AnyView(view(address).modifier(ScreenMark(address))) }

    /// Every address xdive opens.
    public static let xdiveAddresses = [
        "menu-bar-popover", "moment-maker", "moment-wheel", "moment-from-a-friend", "floating-command-panel", "settings", "first-minute", "disclosure", "history", "default-window",
        "invite-popover", "share-qr-popover", "screen-access-popover", "drops-inbox-popover", "notifications-popover", "quick-drop-popover",
        "sound-mixer-popover", "room-switcher", "room-messages", "filter-popover", "add-peer", "peer-decision-card",
        "connection-notice", "talk-moved-notice", "update-notice", "problem-or-answer-card", "chat-composer", "task-card",
        "step-back", "surface-viewer", "hand-over-shelf", "spatial-canvas", "gifs-and-stickers", "sticker-overlay", "actor-hover-card", "actor-open-in-popover",
        "screen-overlay", "room-message-toast", "setting-help",
        "pane-general", "pane-on-your-screen", "pane-sharing", "pane-history", "pane-profiles", "pane-voice", "pane-harnesses",
        "pane-models", "pane-safety", "pane-shortcuts", "pane-privacy", "pane-about",
        "chime-sound-popover", "membership-card", "add-access-editor", "voice-signature-sheet", "face-recognition-sheet", "silent-speech-sheet",
        "custom-gestures-sheet",
    ].map { "screen:xdive/\($0)" }

    private static let shippedList = xdiveList(from: Bundle.xdiveApp.url(forResource: "screens-in-this-project", withExtension: "json"))

    /// The list in this file. When it is missing or damaged, a list of just the addresses above: their screens are built
    /// into the app, so they open all the same. One unusable row counts as damage, so taking `mac` out of a row's
    /// `opens_on` does not stop its screen from opening here. To close a screen, take it out of the code.
    public static func xdiveList(
        from file: URL?,
        inApp: Bool = Bundle.main.bundleURL.pathExtension == "app",
        log: (String) -> Void = { NSLog("%@", $0) }
    ) -> ScreenList {
        do {
            guard let file else { throw CocoaError(.fileNoSuchFile) }
            let list = try ScreenList.load(from: file)
            let opening = Set(list.screens.filter { $0.level == 1 && $0.opensOn.contains("mac") }.map(\.address))
            let lost = xdiveAddresses.filter { !opening.contains($0) }
            if lost.isEmpty { return list }
            log("xdive: the screen list cannot open \(lost.joined(separator: ", ")), so xdive uses its built-in list")
        } catch {
            // The command-line client ships without the app's bundle, so for it a missing list is normal.
            if file != nil || inApp {
                log("xdive: the screen list could not be read, so xdive uses its built-in list: \(error.localizedDescription)")
            }
        }
        let rows = xdiveAddresses.map {
            #"{"address":"\#($0)","title":"xdive","level":1,"made_from":{"file":"xdive","symbol":"xdive"},"opens_on":["mac"]}"#
        }
        return try! ScreenList(json: Data(#"{"schema":"\#(ScreenList.schema)","screens":[\#(rows.joined(separator: ","))]}"#.utf8))
    }
}
