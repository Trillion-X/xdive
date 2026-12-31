import AppKit
import Testing
import XdiveCore
@testable import XdiveClient

@Suite("A drawing in the hand", .serialized)
@MainActor struct InkPressTests {
    @Test func aControlKeepsItsPress() async throws {
        let layer = ScreenLayerHostController()
        layer.opensWindows = false
        layer.isOnDesktop = { _ in true }
        layer.isPressed = { false }
        layer.rebuild(on: [DrawingPage.left], service: nil)
        defer { layer.hide() }
        let panel = try #require(layer.hostedPanels.first)
        let web = try #require(layer.hostedWebViews.first)
        let point = CGPoint(x: panel.display.x + 150, y: panel.display.y + 200)
        let box = ["x": 100, "y": 180, "width": 900, "height": 40]
        layer.handleScriptMessage(body: ["type": "ink:places", "payload": ["boxes": [box]]], from: web)
        layer.step(pointer: point, pressed: false)
        #expect(panel.ignoresMouseEvents)
        let under = panel.inkPress.under
        for control in [true, false] {
            under.leave()
            under.controlBeneath = { at in control ? CGRect(origin: at, size: CGSize(width: 40, height: 40)) : nil }
            layer.handleScriptMessage(body: ["type": "ink:open", "payload": ["x": 150.0, "y": 200.0]], from: web)
            for _ in 0..<100 where under.isAsking { await Task.yield() }
            #expect(panel.ignoresMouseEvents == control)
        }
        layer.step(pointer: CGPoint(x: point.x + 30, y: point.y), pressed: false)
        #expect(panel.ignoresMouseEvents)
    }

    @Test func releasingAfterTheOnlyDrawingGoesLetsClicksThrough() throws {
        let layer = ScreenLayerHostController()
        layer.opensWindows = false
        layer.isOnDesktop = { _ in true }
        layer.rebuild(on: [DrawingPage.left], service: nil)
        defer { layer.hide() }
        let panel = try #require(layer.hostedPanels.first)
        let web = try #require(layer.hostedWebViews.first)
        let point = CGPoint(x: panel.display.x + 150, y: panel.display.y + 200)
        let hand = panel.inkPress
        hand.openAt = point
        hand.takes = true
        panel.ignoresMouseEvents = false
        func press(_ type: CGEventType, _ dx: CGFloat) throws -> CGEvent {
            try #require(CGEvent(mouseEventSource: nil, mouseType: type,
                                 mouseCursorPosition: CGPoint(x: point.x + dx, y: point.y), mouseButton: .left))
        }
        #expect(try hand.receive(press(.leftMouseDown, 0)))
        #expect(try hand.receive(press(.leftMouseDragged, 30)))
        for type in ["ink:open", "ink:places"] {
            layer.handleScriptMessage(body: ["type": type], from: web)
        }
        #expect(!panel.ignoresMouseEvents)
        #expect(try hand.receive(press(.leftMouseUp, 30)))
        #expect(panel.ignoresMouseEvents)
        #expect(!hand.busy)
        #expect(try !hand.receive(press(.leftMouseDown, 30)))
    }

    @Test func aClickAndScrollGoThroughButOurOwnPressDoesNot() throws {
        let hand = InkPress()
        let at = CGPoint(x: 250, y: 180)
        var sent = [CGEvent](), moves = [String]()
        hand.send = { kind, _, _ in moves.append(kind) }
        hand.release = { #expect(!hand.takes) }
        hand.post = { event in
            #expect(!hand.takes)
            #expect(InjectedInput.isOurs(event))
            sent.append(event)
        }
        func press(_ type: CGEventType, _ distance: CGFloat = 0) throws -> CGEvent {
            let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type,
                                             mouseCursorPosition: CGPoint(x: at.x + distance, y: at.y), mouseButton: .left))
            event.flags = .maskShift
            event.setIntegerValueField(.mouseEventClickState, value: 2)
            return event
        }
        hand.openAt = at
        hand.takes = true
        let ours = try press(.leftMouseDown)
        ours.setIntegerValueField(.eventSourceUserData, value: Xdive.eventTag)
        #expect(hand.receive(ours))
        #expect(!hand.busy && sent.isEmpty)
        for event in try [press(.leftMouseDown), press(.leftMouseDragged, 3), press(.leftMouseUp, 3)] {
            #expect(hand.receive(event))
        }
        #expect(sent.map(\.type) == [.leftMouseDown, .leftMouseUp])
        #expect(sent.allSatisfy { $0.flags.contains(.maskShift) && $0.getIntegerValueField(.mouseEventClickState) == 2 })
        #expect(moves.isEmpty)
        hand.takes = true
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 21, wheel2: 6, wheel3: 0))
        #expect(hand.receive(wheel))
        #expect(sent.last?.type == .scrollWheel)
        hand.takes = true
        for event in try [press(.leftMouseDown), press(.leftMouseDragged, 4), press(.leftMouseUp, 40)] {
            #expect(hand.receive(event))
        }
        #expect(sent.count == 3)
        #expect(moves == ["down", "move", "up"])
    }
}
