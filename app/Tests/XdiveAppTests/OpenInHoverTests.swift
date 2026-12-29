import AppKit
import ScreenLookMacChrome
import Testing
import XdiveCore
@testable import XdiveClient

/// "Open in" on the hover card. Nothing here is put on screen and the pointer is never moved: the views are told what
/// the pointer did, as AppKit would tell them.
@MainActor
@Suite(.serialized)
struct OpenInHoverTests {
    static let harnesses = [
        InstalledHarnessItem(id: "t3-code", name: "T3 Code", provider: "t3-code", category: "ide", launch_kind: "app", is_host: true),
        InstalledHarnessItem(id: "claude-code", name: "Claude Code", provider: "claude", category: "cli", launch_kind: "terminal", is_host: false),
        InstalledHarnessItem(id: "terminal", name: "Terminal", provider: "local", category: "terminal", launch_kind: "terminal", is_host: false),
    ]
    static let ada = ActorSeen(id: "open:1", name: "Ada", voice: nil, working_on: "Reviewing", speaking: false, provider: "claude", on_call: true)
    static let theo = ActorSeen(id: "open:2", name: "Theo", voice: nil, working_on: nil, speaking: false, provider: "claude", on_call: true)

    final class Mouse { var at = CGPoint(x: -5000, y: -5000) }

    struct Card {
        let glance: ActorHoverGlanceController
        let panel: NSPanel
        /// The part of the button that hears the pointer.
        let button: NSView
        let others: Set<ObjectIdentifier>

        /// The list this card opened, if it has opened one.
        @MainActor var list: ScreenLookHoverPopoverPanel? {
            NSApp.windows.compactMap { $0 as? ScreenLookHoverPopoverPanel }.first { !others.contains(ObjectIdentifier($0)) }
        }
    }

    static func lists() -> Set<ObjectIdentifier> {
        Set(NSApp.windows.filter { $0 is ScreenLookHoverPopoverPanel }.map { ObjectIdentifier($0) })
    }

    /// A card at the level the card of a cursor has, which is above a popover's.
    /// It opens as a resting pointer opens it, or, given a mouse, as a click on a cursor does.
    static func card(harnesses: [InstalledHarnessItem]? = nil, loading: Bool = false, clickedWith mouse: Mouse? = nil) async throws -> Card {
        _ = NSApplication.shared
        let glance = ActorHoverGlanceController(panelLevel: NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1),
                                                hoverDelayMs: 0, captureSnapshot: { _, _ in nil })
        glance.ordersPanelFront = false
        glance.onOpenIn = { _, _ in }
        glance.state.installedHarnesses = harnesses ?? Self.harnesses
        glance.state.loadingHarnesses = loading
        let others = lists()
        let anchor = try HoverCardFullSizeTests.anchor(1)
        if let mouse {
            glance.pointer = { mouse.at }
            glance.presentImmediately(actor: ada, anchorRect: anchor)
        } else {
            try await HoverCardFullSizeTests.rest(glance, on: ada, anchor: anchor)
        }
        try await HoverCardFullSizeTests.settleCard(glance)
        let panel = try HoverCardFullSizeTests.cardPanel(of: glance)
        func hearers(_ view: NSView?) -> [NSView] {
            guard let view else { return [] }
            // The view that listens, not SwiftUI's wrapper around it, whose name holds the same words.
            return (String(describing: type(of: view)) == "ScreenLookHoverAnchorNSView" ? [view] : []) + view.subviews.flatMap(hearers)
        }
        let button = try #require(hearers(panel.contentView).first, "nothing opens as the pointer rests on \"Open in\"")
        return Card(glance: glance, panel: panel, button: button, others: others)
    }

    static func pointer(_ type: NSEvent.EventType, _ view: NSView) throws {
        let event = try #require(NSEvent.enterExitEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                                        windowNumber: view.window?.windowNumber ?? 0, context: nil,
                                                        eventNumber: 0, trackingNumber: 0, userData: nil))
        if type == .mouseEntered { view.mouseEntered(with: event) } else { view.mouseExited(with: event) }
    }

    static func wait(until done: () -> Bool) async throws {
        for _ in 0 ..< 200 where !done() {
            // A window that is never shown lays itself out only when asked.
            for window in NSApp.windows where window.accessibilityIdentifier() == "xdive.actorHoverGlancePanel" {
                window.contentView?.layoutSubtreeIfNeeded()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Somebody can pick Light in xdive while macOS is dark, or the other way round.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func theListIsAsLightOrDarkAsWhatItOpenedFrom(_ name: NSAppearance.Name) async throws {
        let card = try await Self.card()
        defer { card.glance.dismissImmediately() }
        card.panel.appearance = NSAppearance(named: name)
        try Self.pointer(.mouseEntered, card.button)
        try await Self.wait { card.list != nil }
        #expect(try #require(card.list).effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == name)
    }

    @Test func restingOnOpenInOpensItsListAboveTheCard() async throws {
        let card = try await Self.card()
        defer { card.glance.dismissImmediately() }
        #expect(card.list == nil && !card.glance.state.openInPresented)

        try Self.pointer(.mouseEntered, card.button)
        try await Self.wait { card.glance.state.openInPresented && card.list != nil }
        #expect(card.glance.state.openInPresented, "the card knows its list is open, so it stays")
        let list = try #require(card.list)
        #expect(list.level.rawValue > card.panel.level.rawValue, "the list would open behind its card")

        // Every straight way from the bottom of the button to any part of the list is safe, at any speed.
        let button = list.triggerScreenRect
        let ends = list.frame.insetBy(dx: 3, dy: 3)
        #expect(list.frame.maxY <= button.minY && !button.isEmpty)
        var steps = 0
        for from in [button.minX + 1, button.midX, button.maxX - 1].map({ CGPoint(x: $0, y: button.minY) }) {
            list.safeCorridorExitPoint = from
            for to in [CGPoint(x: ends.minX, y: ends.minY), CGPoint(x: ends.maxX, y: ends.minY), CGPoint(x: ends.minX, y: ends.maxY),
                       CGPoint(x: ends.maxX, y: ends.maxY), CGPoint(x: ends.midX, y: ends.midY)] {
                for n in 0 ... 60 {
                    let t = CGFloat(n) / 60
                    let point = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
                    #expect(list.isPointerInSafeRegion(mouseLocation: point), "the list would close on the way, at \(point)")
                    steps += 1
                }
            }
        }
        print("MEASURED open in: button \(button), list \(list.frame), \(steps) points on the way are safe")
        #expect(!list.isPointerInSafeRegion(mouseLocation: CGPoint(x: list.frame.maxX + 200, y: button.maxY + 100)))

        // The pointer has left the AI and the card for the list: the card stays under it.
        card.glance.endHover(actorID: Self.ada.id)
        card.glance.cardHoverChanged(false)
        try await Task.sleep(for: .milliseconds(800))
        #expect(card.glance.isPresented, "the card closed under its open list")
    }

    /// The list is a window of its own. A click in it belongs to the card, and choosing a row opens the chat there.
    @Test func aClickInItsListDoesNotCloseACardOpenedByAClick() async throws {
        let card = try await Self.card(clickedWith: Mouse())
        defer { card.glance.dismissImmediately() }
        var chosen: [String] = []
        card.glance.onOpenIn = { _, harness in chosen.append(harness.id) }
        try Self.pointer(.mouseEntered, card.button)
        try await Self.wait { card.glance.state.openInPresented && card.list != nil }
        let list = try #require(card.list)
        card.glance.clicked(in: list)
        card.glance.clicked(in: card.panel)
        #expect(card.glance.isPresented && card.glance.state.openInPresented, "a click in the list closed the card")
        try await withAScreenReader {
            // The list fades in as it draws, and a window that is never shown draws only when asked.
            try await Self.wait {
                list.contentView?.layoutSubtreeIfNeeded()
                return labels(in: list.contentView).contains("Open in T3 Code")
            }
            print("MEASURED open in: a screen reader finds \(labels(in: list.contentView))")
            try press("Open in T3 Code", in: list.contentView)
            try await Self.wait { !chosen.isEmpty }
        }
        #expect(chosen == ["t3-code"])
    }

    @Test func noOtherAppStillLetsMeWriteHere() async throws {
        let card = try await Self.card(harnesses: [], clickedWith: Mouse())
        defer { card.glance.dismissImmediately() }
        try Self.pointer(.mouseEntered, card.button)
        try await Self.wait { card.glance.state.openInPresented && card.list != nil }
        let list = try #require(card.list)
        try await withAScreenReader {
            try await Self.wait {
                list.contentView?.layoutSubtreeIfNeeded()
                return labels(in: list.contentView).contains("Chat here")
            }
            try press("Chat here", in: list.contentView)
            try await Self.wait { card.glance.state.messageExpanded && !card.glance.state.openInPresented }
        }
    }

    @Test func aCardOpenedByAClickStaysWhileThePointerIsOnItsList() async throws {
        let mouse = Mouse()
        let card = try await Self.card(clickedWith: mouse)
        defer { card.glance.dismissImmediately() }
        try Self.pointer(.mouseEntered, card.button)
        try await Self.wait { card.glance.state.openInPresented && card.list != nil }
        let list = try #require(card.list)
        // Well below the card, at the foot of the list.
        mouse.at = CGPoint(x: list.frame.midX, y: list.frame.minY + 6)
        #expect(!card.panel.frame.contains(mouse.at))
        try await Task.sleep(for: .milliseconds(1200))
        #expect(card.glance.isPresented, "the card closed while the pointer was on its list")
        // The pointer leaves both: the list closes, then the card.
        try Self.pointer(.mouseExited, card.button)
        mouse.at = CGPoint(x: -4000, y: -4000)
        try await Self.wait { !card.glance.isPresented }
        #expect(!card.glance.isPresented)
    }

    @Test func aClickInAnotherAppClosesTheCardAndItsList() async throws {
        let card = try await Self.card(clickedWith: Mouse())
        defer { card.glance.dismissImmediately() }
        try Self.pointer(.mouseEntered, card.button)
        try await Self.wait { card.glance.state.openInPresented && card.list != nil }
        let list = try #require(card.list)
        list.safeCorridorExitPoint = list.frame.origin
        card.glance.clicked(in: nil)
        #expect(!card.glance.isPresented)
        #expect(list.safeCorridorExitPoint == nil, "the list was put away")
    }

    @Test func theListClosesAMomentAfterThePointerLeavesBoth() async throws {
        let card = try await Self.card()
        defer { card.glance.dismissImmediately() }
        try Self.pointer(.mouseEntered, card.button)
        try await Self.wait { card.glance.state.openInPresented && card.list != nil }
        _ = try #require(card.list)
        // Off the button and onto nothing.
        try Self.pointer(.mouseExited, card.button)
        #expect(card.glance.state.openInPresented, "it waits a moment")
        try await Self.wait { !card.glance.state.openInPresented }
        #expect(!card.glance.state.openInPresented)
    }

    /// A click, the keyboard and a screen reader all press the button: it opens and stays, and a second press closes it.
    @Test func pressingOpensItAndKeepsItOpen() async throws {
        let card = try await Self.card()
        defer { card.glance.dismissImmediately() }
        try await withAScreenReader {
            try press("Open Ada in", in: card.panel.contentView)
            try await Self.wait { card.glance.state.openInPresented && card.list != nil }
            _ = try #require(card.list)
            try Self.pointer(.mouseEntered, card.button)
            try Self.pointer(.mouseExited, card.button)
            try await Task.sleep(for: .milliseconds(600))
            #expect(card.glance.state.openInPresented, "a pressed list stays when the pointer is elsewhere")
            try press("Open Ada in", in: card.panel.contentView)
            try await Self.wait { !card.glance.state.openInPresented }
            #expect(!card.glance.state.openInPresented)
        }
    }

    @Test func theListClosesWithItsCard() async throws {
        let card = try await Self.card()
        defer { card.glance.dismissImmediately() }
        try Self.pointer(.mouseEntered, card.button)
        try await Self.wait { card.glance.state.openInPresented && card.list != nil }
        let list = try #require(card.list)
        list.safeCorridorExitPoint = list.frame.origin
        card.glance.beginHover(actor: Self.theo, anchorRect: try HoverCardFullSizeTests.anchor(2))
        #expect(list.safeCorridorExitPoint == nil, "the list was put away")
        #expect(!card.glance.state.openInPresented)
    }

    @Test func aListOpenedBeforeTheAppsAreFoundGrowsWhenTheyArrive() async throws {
        let card = try await Self.card(harnesses: [], loading: true)
        defer { card.glance.dismissImmediately() }
        try await withAScreenReader {
            try press("Open Ada in", in: card.panel.contentView)
            try await Self.wait { card.list != nil }
        }
        let list = try #require(card.list)
        let waiting = list.frame.height
        card.glance.state.installedHarnesses = Self.harnesses
        card.glance.state.loadingHarnesses = false
        try await HoverCardFullSizeTests.settleCard(card.glance)
        try await Self.wait { list.frame.height > waiting }
        print("MEASURED open in: list \(waiting) while looking, \(list.frame.height) with three apps")
        #expect(list.frame.height > waiting)
    }
}
