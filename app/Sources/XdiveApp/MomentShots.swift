import AppKit
import MomentMaker
import SwiftUI
import XdiveClient
import XdiveCore

/// `XdiveApp --shot moments-NAME`: the menu with the maker in it, in a window nobody sees. Every moment we ship stands in it,
/// and a small service of its own answers.
///   moments-menu      the menu as it opens, with the button
///   moments-maker     the maker
///   moments-found     something was typed
///   moments-running   something plays
///   moments-card      one of them, to change
@MainActor enum MomentShots {
    static func window(_ name: String, state: AppState, appearance: NSAppearance?, width: CGFloat? = nil, most: CGFloat = 900,
                       ask: (([String: Any]) async throws -> [String: Any])? = nil) -> NSWindow {
        state.controlSocketSend = { _, question, _ in try await ask?(question) ?? MomentShots.answer(question) }
        let moments = state.moments
        moments.makerOpen = name != "moments-menu"
        if name == "moments-found" { moments.maker.typed = "money" }
        let row = (Moments.rows["moments"] as? [String: Any])?["cha-ching"].map { MomentItem(moment: MomentValue(any: $0)) }
        if let row, name == "moments-running" { moments.maker.running = [row] }
        if let row, name == "moments-card" { moments.maker.change(row) }
        let menu = PopoverView(state: state, maximumHeight: most, preferredWidth: width)
            .environment(\.popoverShotStatic, true)
            .environment(\.livingAvatarStatic, true)
            .padding(24)
            .background(P.surfaceSunken)
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentViewController = NSHostingController(rootView: menu)
        return window
    }

    /// What the service would say, from the tables the player ships with.
    static func answer(_ question: [String: Any]) throws -> [String: Any] {
        guard question["op"] as? String == "moments_find" else { throw URLError(.cannotConnectToHost) }
        let rows = Moments.rows["moments"] as? [String: [String: Any]] ?? [:]
        let words = (question["words"] as? String ?? "").lowercased()
        let packs = Moments.rows["packs"] as? [String: [String: Any]] ?? [:]
        let groups: [[String: Any]] = packs.sorted { $0.key < $1.key }.map { id, pack in
            let items = (pack["moments"] as? [String] ?? []).compactMap { id -> [String: Any]? in
                guard let row = rows[id], let name = row["name"] as? String, let says = row["words"] as? String,
                      words.isEmpty || (name + " " + says).lowercased().contains(words) else { return nil }
                return ["id": id, "name": name, "words": says, "value": row]
            }
            return ["id": id, "name": pack["name"] as? String ?? id, "items": items]
        }
        return ["groups": groups]
    }
}
