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
        return screens.view(address)
    }

    /// Every address xdive opens.
    public static let xdiveAddresses = [
        "menu-bar-popover", "floating-command-panel", "settings", "onboarding", "disclosure", "guide", "history", "default-window",
        "invite-popover", "share-qr-popover", "screen-access-popover", "drops-inbox-popover", "quick-drop-popover",
        "sound-mixer-popover", "room-switcher", "room-messages", "filter-popover", "add-peer", "peer-decision-card",
        "connection-notice", "talk-moved-notice", "update-notice", "problem-or-answer-card", "chat-composer", "task-card",
        "surface-viewer", "spatial-canvas", "gifs-and-stickers", "sticker-overlay", "actor-hover-card", "actor-open-in-popover",
        "actor-quick-action-card", "screen-overlay", "room-message-toast", "setting-help",
        "pane-general", "pane-layers", "pane-sharing", "pane-history", "pane-profiles", "pane-voice", "pane-harnesses",
        "pane-models", "pane-safety", "pane-shortcuts", "pane-privacy", "pane-about",
        "chime-sound-popover", "membership-card", "add-access-editor", "voice-signature-sheet", "face-recognition-sheet", "silent-speech-sheet",
        "custom-gestures-sheet",
        "onboarding-express", "onboarding-express-customize", "onboarding-welcome", "onboarding-agent",
        "onboarding-what-is-sent", "onboarding-permissions", "onboarding-voice", "onboarding-personalize", "onboarding-practice",
    ].map { "screen:xdive/\($0)" }

    private final class ThisCode {}

    private static let shippedList: ScreenList = {
        // The second folder holds the resource bundle when `swift test` runs this code.
        let folders = [Bundle.main.resourceURL, Bundle(for: ThisCode.self).bundleURL.deletingLastPathComponent()]
        let files = folders.compactMap { folder in
            folder.flatMap { Bundle(url: $0.appendingPathComponent("xdive_XdiveApp.bundle")) }?
                .url(forResource: "screens-in-this-project", withExtension: "json")
        }
        return xdiveList(from: files.first)
    }()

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
