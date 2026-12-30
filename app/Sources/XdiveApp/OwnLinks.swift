import AppKit
import XdiveClient

/// Every part of xdive has an address that shows it: `xdive://pane-voice/Speed` is the thing called "Speed" on the screen
/// `screen:xdive/pane-voice`, and without a name it is the whole screen. The parts are those of `tour-words.json`.
enum OwnLinks {
    static let settings = "screen:xdive/settings"
    private static let me = "xdive"

    /// What this address means. Nil: nothing of xdive's own on this Mac, and nothing happens.
    static func target(_ url: URL) -> Tour.Target? {
        guard url.absoluteString.lowercased().hasPrefix("xdive://"), url.query == nil else { return nil }
        func plain(_ name: String) -> String { name.trimmingCharacters(in: .whitespaces).lowercased() }
        let host = url.host(percentEncoded: false) ?? "", name = plain(String(url.path(percentEncoded: false).drop { $0 == "/" }))
        let screen = host.isEmpty && name.isEmpty ? TourWords.popover : "screen:xdive/\(host.lowercased())"
        let things = OwnThing.all.filter { $0.in == screen }
        guard !things.isEmpty else { return nil }
        if name.isEmpty { return Tour.Target(from: .words, screen: screen) }
        return things.first { $0.query.map(plain) == name }.map { Tour.Target(from: .words, screen: screen, query: $0.query) }
    }

    /// The page of Settings it is, or is on.
    static func pane(_ target: Tour.Target) -> SettingsView.Pane? {
        SettingsView.Pane.allCases.first { $0.address == target.screen || target.screen == settings && $0.rawValue == target.query }
    }

    /// Opens the card it is in, or goes through its page until it is there, and circles it. It is never pressed.
    @MainActor static func points(at target: Tour.Target, on marks: LiveMarks) async {
        marks.clear(by: me, ids: [])
        let controls = OwnControls()
        controls.read(true)
        defer { controls.read(false) }
        guard let frame = await pane(target) == nil ? controls.reaches(target) : onItsPage(target, controls), !Task.isCancelled,
              let name = target.query, let thing = TourWords.thing(target), thing.place() != .gone else { return }
        marks.show([NewMark(id: UUID().uuidString, by: me, kind: .circle, at: [MarkSpot(rect: frame, look: { thing.place() })], seconds: 6, says: thing.says ?? name)],
                   now: BuddyModel.now)
    }

    @MainActor private static func onItsPage(_ target: Tour.Target, _ controls: OwnControls) async -> CGRect? {
        guard let screen = target.screen, await controls.reaches(Tour.Target(from: .words, screen: screen)) != nil else { return nil }
        if let frame = await controls.reaches(target, looks: 12) { return frame }
        OwnControls.scrolls(screen, toTop: true)
        repeat {
            if let frame = await controls.reaches(target, looks: 4) { return frame }
        } while !Task.isCancelled && OwnControls.scrolls(screen)
        OwnControls.scrolls(screen, toTop: true)
        return nil
    }
}
