import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveCore

/// Everybody's cursors on one screen.
struct LiveCursorsView: View {
    @ObservedObject var cursors: LiveCursors
    /// The card you have open to talk to one of them.
    @ObservedObject var talk: ActorHoverGlanceState
    /// This screen, in the points all screens share.
    let screen: CGRect

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(cursors.shown.filter { $0.screen == screen }) { cursor in
                LiveCursorView(cursor: cursor, place: cursor.place, screen: screen,
                               chosen: talk.isPresented && talk.actor?.id == cursor.actor.id) { cursors.onTouch?(cursor, $0) }
            }
            if let more = cursors.more, screen.contains(more.spot.tip) {
                CursorMore(count: more.count).offset(x: more.spot.tip.x - screen.minX, y: more.spot.tip.y - screen.minY)
            }
        }
    }
}

/// One cursor at its place. While it flies only this is worked out again, not what it looks like.
private struct LiveCursorView: View {
    let cursor: LiveCursor
    @ObservedObject var place: LiveCursor.Place
    let screen: CGRect
    let chosen: Bool
    let touch: (LiveCursors.Touch) -> Void

    @Environment(\.macLook) private var look

    var body: some View {
        if let arm = place.arm {
            StretchyPointingArmView(geometry: arm.offset(dx: -screen.minX, dy: -screen.minY), accent: look.cursorColour(cursor.colour), actorLabel: cursor.name)
                .frame(width: screen.width, height: screen.height)
        }
        LiveCursorFigure(cursor: cursor, chosen: chosen, touch: touch)
            .offset(x: place.tip.x - screen.minX, y: place.tip.y - screen.minY)
    }
}

/// What one cursor looks like. It draws around its own tip.
struct LiveCursorFigure: View {
    @ObservedObject var cursor: LiveCursor
    var chosen = false
    var touch: (LiveCursors.Touch) -> Void = { _ in }

    @Environment(\.macLook) private var look

    var body: some View {
        let rows = look.rows(CursorLook.self)
        let colour = look.cursorColour(cursor.colour)
        CursorWithCard(
            pointer: CursorPointer(colour: colour, steps: cursor.steps, clicks: cursor.clicks, nods: cursor.nods),
            card: CursorCard(name: cursor.name, word: cursor.word.isEmpty ? nil : cursor.word, lines: cursor.lines, open: cursor.open || chosen,
                             onLeft: cursor.onLeft, chosen: chosen ? colour : nil) {
                ActorIdentityStack(actorId: cursor.name, size: rows.card.face, status: cursor.status, provider: cursor.isPerson ? nil : ActiveActors.provider(for: cursor.actor))
                    // Its eyes follow you and blink while it has something to say. The rest of the time it costs nothing.
                    .environment(\.livingAvatarStatic, !cursor.open)
            },
            here: cursor.here,
            onCardSize: { cursor.cardSize = $0 }
        )
        .overlay(alignment: .topLeading) {
            let area = rows.arrow.union(rows.card(of: cursor.cardSize, onLeft: cursor.onLeft))
            CursorTouch(touch: touch).frame(width: area.width, height: area.height).offset(x: area.minX, y: area.minY)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Write to \(cursor.name)") { touch(.write) }
        .accessibilityAction(named: "Everything about \(cursor.name)") { touch(.everything) }
    }
}

/// A click writes to it; a right or Control click shows everything else. What xdive itself clicks never counts.
private struct CursorTouch: NSViewRepresentable {
    let touch: (LiveCursors.Touch) -> Void

    final class TouchView: NSView {
        var touch: ((LiveCursors.Touch) -> Void)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { touched(event, event.modifierFlags.contains(.control) ? .everything : .write) }
        override func rightMouseDown(with event: NSEvent) { touched(event, .everything) }

        private func touched(_ event: NSEvent, _ what: LiveCursors.Touch) {
            if !OverlayPanel.dropsInjected(event.type, event.cgEvent) { touch?(what) }
        }
    }

    func makeNSView(context: Context) -> TouchView { TouchView() }
    func updateNSView(_ view: TouchView, context: Context) { view.touch = touch }
}

extension MacLook {
    /// A cursor's own colour. The same on a light and a dark screen: it lies on somebody else's window.
    func cursorColour(_ at: Int) -> Color {
        let colours = rows(CursorLook.self).colours
        return colours.isEmpty ? .accentColor : colour(colours[at % colours.count], scheme: .light)
    }

    /// The same colours for a friend's computer, as "#RRGGBB".
    var cursorHexes: [String] {
        rows(CursorLook.self).colours.indices.map { at in
            guard let colour = NSColor(cursorColour(at)).usingColorSpace(.sRGB) else { return "" }
            return "#" + [colour.redComponent, colour.greenComponent, colour.blueComponent].map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
        }
    }
}
