import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveCore

/// Everybody's cursors on one screen.
struct LiveCursorsView: View {
    @ObservedObject var cursors: LiveCursors
    /// The card you have open to talk to one of them.
    @ObservedObject var talk: ActorHoverGlanceState
    /// Shared listening state: rendered on the sole visible hearing cursor when present.
    @ObservedObject var model: BuddyModel
    /// This screen, in the points all screens share.
    let screen: CGRect

    init(cursors: LiveCursors, talk: ActorHoverGlanceState, model: BuddyModel = BuddyModel(), screen: CGRect) {
        self.cursors = cursors
        self.talk = talk
        self.model = model
        self.screen = screen
    }

    var body: some View {
        if cursors.away != screen { cursorsHere }
    }

    private var cursorsHere: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(cursors.all.filter { $0.screen == screen }) { cursor in
                let hearing = model.hearsCursorIDs.contains(cursor.id) ? model.hears : nil
                let notice = cursor.id == model.noticeCursorID ? model.notice : nil
                LiveCursorView(cursor: cursor, place: cursor.place, model: model, screen: screen, menus: cursors.menus, chosen: talk.isPresented && talk.actor?.id == cursor.actor.id)
                    .accessibilityElement(children: .combine)
                    .accessibilityAction(named: "Write to \(cursor.name)") { cursors.onTouch?(cursor, .write) }
                    .accessibilityAction(named: "Everything about \(cursor.name)") { cursors.onTouch?(cursor, .everything) }
                    .accessibilityAction(named: cursor.quiet ? "Unmute voice" : "Mute voice") { cursors.toggleVoice(cursor) }
                    .accessibilityAction(named: hearing?.isOpen == false ? "Talk" : "Stop listening") {
                        if hearing != nil { cursors.onHearsAction?() }
                    }
                    .modifier(CursorNoticeAccessibility(notice: notice) { cursors.onNoticeAction?($0) })
                    .accessibilityHidden(cursor === cursors.you)
            }
            if let more = cursors.more, screen.contains(more.spot.tip) {
                CursorMore(count: more.count)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { cursors.moreSize = $0 }
                    .offset(x: more.spot.tip.x - screen.minX, y: more.spot.tip.y - screen.minY)
                    .clipShape(BesideMenus(menus: cursors.menus, screen: screen))
            }
            if let note = cursors.note, screen.contains(note.tip) {
                CursorNote(note.words, action: "Undo")
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { cursors.measured(note, $0) }
                    .offset(x: note.tip.x - screen.minX, y: note.tip.y - screen.minY)
                    .clipShape(BesideMenus(menus: cursors.menus, screen: screen))
                    .transition(.opacity)
                    .accessibilityAction { cursors.takeBack() }
            }
        }
        .animation(.easeOut(duration: Theme.Duration.fast), value: cursors.note)
        // `CursorTouch` takes the clicks.
        .allowsHitTesting(false)
    }
}

/// One cursor at its place. While it flies only this is worked out again, not what it looks like.
private struct LiveCursorView: View {
    @ObservedObject var cursor: LiveCursor
    @ObservedObject var place: LiveCursor.Place
    @ObservedObject var model: BuddyModel
    let screen: CGRect
    let menus: [CGRect]
    let chosen: Bool

    @Environment(\.macLook) private var look

    var body: some View {
        Group {
            if let arm = place.arm {
                StretchyPointingArmView(geometry: arm.offset(dx: -screen.minX, dy: -screen.minY), accent: look.cursorColour(cursor.colour), actorLabel: cursor.name)
                    .frame(width: screen.width, height: screen.height)
            }
            let hears = model.hearsCursorIDs.contains(cursor.id) ? model.hears : nil
            let notice = cursor.id == model.noticeCursorID ? model.notice : nil
            let spoken = hears != nil && model.hearsCursorIDs.first == cursor.id ? model.spoken : nil
            LiveCursorFigure(cursor: cursor, model: model, hears: hears, spoken: spoken, notice: notice, chosen: chosen)
                .transformEffect(PointerShape.pulled(to: place.pull, size: cursor.size))
                .offset(x: place.tip.x - screen.minX, y: place.tip.y - screen.minY)
                .acknowledge(place.contact, at: place.tip, on: screen)
            if let button = cursor.quietFrame {
                IconButtonDrawing(symbol: cursor.quiet ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                  size: .large, isActive: cursor.quiet, tint: cursor.quiet ? Theme.Palette.cutaway : nil)
                    .id(cursor.quiet)
                    .frame(width: button.width, height: button.height)
                    .offset(x: button.minX - screen.minX, y: button.minY - screen.minY)
                    .accessibilityLabel(cursor.quiet ? "Voice muted" : "Voice on")
            }
        }
        .clipShape(BesideMenus(menus: menus.filter { !place.isOver($0) }, screen: screen))
        .opacity(place.givesWay ? 0 : 1)
        .animation(.easeOut(duration: Theme.Duration.fast), value: place.givesWay)
    }
}

/// The screen without the menus that are open. What is cut to it lies under them.
struct BesideMenus: Shape {
    let menus: [CGRect], screen: CGRect

    func path(in _: CGRect) -> Path {
        menus.reduce(Path(CGRect(origin: .zero, size: screen.size))) { rest, menu in
            rest.subtracting(Path(roundedRect: menu.offsetBy(dx: -screen.minX, dy: -screen.minY), cornerRadius: Self.round, style: .continuous))
        }
    }

    /// As round as a menu is at least, so nothing stands over its corners.
    private static let round: CGFloat = 6
}

/// What one cursor looks like. It draws around its own tip.
struct LiveCursorFigure: View {
    @ObservedObject var cursor: LiveCursor
    /// Only for what a press does and for the sound. What it shows comes as a value, or it would go on showing the old one.
    var model: BuddyModel? = nil
    var hears: BuddyModel.Hears?
    var spoken: BuddyModel.Speech?
    var notice: PersonNotice? = nil
    var chosen = false

    @Environment(\.macLook) private var look

    var body: some View {
        let card = look.rows(CursorLook.self).sized(cursor.size).card
        let colour = look.cursorColour(cursor.colour)
        let open = cursor.open || chosen || hears != nil || notice != nil
        // Which program it lives in is said with its name. Closed there is only its face, on its own.
        let face = ActorIdentityStack(actorId: cursor.name, size: card.face, status: cursor.status,
                                      provider: cursor.isPerson ? nil : ActiveActors.provider(for: cursor.actor), showsLogos: open,
                                      cutOut: FaceCutOut(card.figure, status: cursor.status, look: look))
        // The face reaches out of its room, so words right beside it stand that much farther away.
        let isBesideWords = (open || cursor.parts.contains(.name)) && face.badgeCount == 0
        let extra = [hears?.onCursor, spoken?.label, notice?.textOnCard(for: cursor.name), notice?.problem].compactMap { $0 }.joined(separator: ", ")
        let detail: AnyView? = {
            let speechView = spoken.map { HearingBar.speech($0) }
            let noticeView = notice.map { n in
                CursorNotice(
                    notice: n,
                    actorName: cursor.name,
                    isOpen: Binding(get: { cursor.noticeDetailsOpen }, set: { cursor.noticeDetailsOpen = $0 }),
                    answer: { pressed in model?.answerNotice(pressed, to: n.id, mark: n.mark) },
                    onFrames: { cursor.noticeFramesInCard = $0 }
                )
                .id(n.identity)
            }
            switch (speechView, noticeView) {
            case (let s?, let n?): return AnyView(VStack(alignment: .leading, spacing: 6) { s; n })
            case (let s?, nil): return AnyView(s)
            case (nil, let n?): return AnyView(n)
            case (nil, nil): return nil
            }
        }()
        CursorWithCard(
            pointer: cursor.parts.contains(.arrow) ? CursorPointer(colour: colour, plays: cursor.arrow, clicks: cursor.clicks, ringID: cursor.gesture) : nil,
            card: CursorCard(name: cursor.name, word: cursor.displayedWord, says: cursor.says, lines: cursor.displayedLines, past: cursor.displayedPast,
                             open: open, showsName: cursor.parts.contains(.name),
                             faceWidth: cursor.parts.contains(.face) ? face.totalWidth + (isBesideWords ? face.overhang : 0) : 0,
                             onLeft: cursor.onLeft, fixedWidth: hears != nil ? HearingBar.cursorWidth : nil,
                             extraAccessibility: extra.isEmpty ? nil : extra,
                             trailing: hears.flatMap { h in model.map { m in AnyView(HearingBar(hears: h, meter: m.audioMeter, onCursor: true, onStop: { m.onHangUp?() }, onTalk: { m.onTalk?() }, onActionFrame: { cursor.hearsActionInCard = $0 })) } },
                             detail: detail) {
                face.withFace(onLeft: cursor.onLeft) { $0.plays(cursor.face, light: colour) }.environment(\.livingAvatarStatic, !cursor.awake)
            },
            size: cursor.size,
            here: cursor.here,
            up: cursor.up,
            over: cursor.over,
            onCardSize: {
                if cursor.cardSize != $0 {
                    cursor.cardSize = $0
                    cursor.staysOnTheScreen(look.rows())
                }
            }
        )
        // A new input must be visible even when it interrupts the arrival fade.
        .id(cursor.acting)
    }
}

/// Exposes notice button actions to accessibility only while a notice stands on this cursor.
private struct CursorNoticeAccessibility: ViewModifier {
    let notice: PersonNotice?
    let answer: (Bool) -> Void

    func body(content: Content) -> some View {
        if let notice {
            content
                .accessibilityAction(named: notice.close) { answer(false) }
                .accessibilityAction(named: notice.button) { answer(true) }
        } else {
            content
        }
    }
}

/// Your hand on the cursors of one screen: what lies under your pointer is asked when you press. It lies under everything else
/// of ours, and what xdive itself clicks never counts.
struct CursorTouch: NSViewRepresentable {
    let cursors: LiveCursors

    final class TouchView: NSView {
        var cursors: LiveCursors?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            guard isYours(event) else { return }
            if event.modifierFlags.contains(.control) { open(cursors?.menu(), event) } else { cursors?.press() }
        }
        override func mouseUp(with event: NSEvent) {
            if isYours(event) { open(cursors?.letGo(), event) }
        }
        override func rightMouseDown(with event: NSEvent) {
            if isYours(event) { open(cursors?.menu(), event) }
        }
        override func magnify(with event: NSEvent) { cursors?.pinch(by: 1 + event.magnification) }

        private func isYours(_ event: NSEvent) -> Bool { !OverlayPanel.dropsInjected(event.type, event.cgEvent) }
        private func open(_ menu: NSMenu?, _ event: NSEvent) {
            if let menu { NSMenu.popUpContextMenu(menu, with: event, for: self) }
        }
    }

    func makeNSView(context: Context) -> TouchView { TouchView() }
    func updateNSView(_ view: TouchView, context: Context) { view.cursors = cursors }
}

public extension FaceCutOut {
    /// The face beside an arrow, as its rows say. Everybody with a cursor is at work, so a colour for that would say nothing:
    /// the edge has one when somebody needs you, or speaks.
    init(_ rows: CursorFigureRows, status: ActorAvatarStatus, look: MacLook) {
        let calls = status == .needsYou || status == .speaking
        self.init(longest: rows.longest, edge: calls ? rows.callingEdge : rows.edge,
                  colour: calls ? status.ringColor : look.colour(rows.colour, scheme: .light))
    }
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
