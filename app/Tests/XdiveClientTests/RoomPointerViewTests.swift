import AppKit
import Testing
@testable import XdiveClient

@MainActor
@Suite struct RoomPointerViewTests {
    private final class Heard { var all: [RoomVideoSender.Pointing] = []; var mayPoint = true }

    private func made() -> (RoomPointerView, NSWindow, Heard) {
        let heard = Heard()
        let view = RoomPointerView(NSView(), mayPoint: { heard.mayPoint }, show: { heard.all.append($0) })
        // Never put on the screen.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = view
        return (view, window, heard)
    }

    private func mouse(_ kind: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, in window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(with: kind, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    @Test func theMouseOverAFriendsScreenIsThisPersonsCursorThere() {
        let (view, window, heard) = made()
        view.mouseMoved(with: mouse(.mouseMoved, 100, 150, in: window))
        guard case .at(let place, _) = heard.all.last else { Issue.record("no cursor was sent"); return }
        #expect(place == CGPoint(x: 0.25, y: 0.25)) // The window counts up, the picture counts down.
        view.mouseExited(with: mouse(.mouseMoved, 500, 150, in: window))
        guard case .left(let last) = heard.all.last else { Issue.record("the cursor stayed"); return }
        #expect(last == place)
        #expect(heard.all.count == 2)
    }

    @Test func aDragDrawsOneLineAndClearingTakesItBack() {
        let (view, window, heard) = made()
        #expect(view.menu(for: mouse(.rightMouseDown, 10, 10, in: window)) == nil)
        view.mouseDown(with: mouse(.leftMouseDown, 100, 100, in: window))
        view.mouseDragged(with: mouse(.leftMouseDragged, 200, 100, in: window))
        // Dragged out of the picture: the line ends at its edge.
        view.mouseDragged(with: mouse(.leftMouseDragged, 900, 100, in: window))
        view.mouseUp(with: mouse(.leftMouseUp, 900, 100, in: window))
        let drawn = heard.all.compactMap { if case .drew(let id, let points) = $0 { (id, points) } else { nil } }
        #expect(drawn.count == 1 && drawn.first?.1 == [CGPoint(x: 0.25, y: 0.5), CGPoint(x: 0.5, y: 0.5), CGPoint(x: 1, y: 0.5)])
        #expect(view.menu(for: mouse(.rightMouseDown, 10, 10, in: window))?.items.map(\.title) == ["Clear my drawings"])
        view.clearLines()
        guard case .tookBack(let id) = heard.all.last else { Issue.record("the line stayed"); return }
        #expect(id == drawn.first?.0)
        #expect(view.menu(for: mouse(.rightMouseDown, 10, 10, in: window)) == nil)
    }

    @Test func somebodyWhoMayOnlyWatchDrawsNothing() {
        let (view, window, heard) = made()
        heard.mayPoint = false
        view.mouseDown(with: mouse(.leftMouseDown, 100, 100, in: window))
        view.mouseDragged(with: mouse(.leftMouseDragged, 200, 100, in: window))
        view.mouseUp(with: mouse(.leftMouseUp, 200, 100, in: window))
        #expect(!heard.all.contains { if case .drew = $0 { true } else { false } })
    }
}
