import AppKit
import Foundation
import Testing
import Network
import WebKit
@testable import XdiveClient
@testable import XdiveCore

@Suite(.serialized) struct ScreenLayerHostControllerTests {
    @MainActor @Test func theBrushHearsTheLatestVolumeOnEveryDisplay() async throws {
        let ctrl = ScreenLayerHostController()
        ctrl.opensWindows = false
        defer { ctrl.hide() }
        #expect(ctrl.loudness == 0)
        ctrl.setLoudness(0.4)
        ctrl.rebuild(on: [DrawingPage.left, DrawingPage.right], service: nil)
        try #require(ctrl.hostedWebViews.count == 2)
        for web in ctrl.hostedWebViews {
            #expect(web.configuration.mediaTypesRequiringUserActionForPlayback.isEmpty)
            for _ in 0..<500 {
                if (try? await web.evaluateJavaScript("!!window.xdiveLayerBridge") as? Bool) == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let initial = try await web.evaluateJavaScript("window.__xdiveInitialLoudness") as? Double
            #expect(initial == 0.4)
            _ = try await web.evaluateJavaScript("window.xdiveLayerBridge.setLoudness = v => { window.heard = v }; 0")
        }
        for level in [0.0, 0.7, -1, 2] {
            ctrl.setLoudness(level)
            for web in ctrl.hostedWebViews {
                let heard = try await web.evaluateJavaScript("window.heard") as? Double
                #expect(heard == min(1, max(0, level)))
            }
        }
    }

    @MainActor @Test func aReloadAfterThePenWasPutAwayStartsWithItAway() async throws {
        let ctrl = ScreenLayerHostController()
        ctrl.opensWindows = false
        defer { ctrl.hide() }
        ctrl.rebuild(on: [DrawingPage.left], service: nil)
        let web = try #require(ctrl.hostedWebViews.first)
        ctrl.setInteractive(true)
        ctrl.setLoudness(0.5)
        ctrl.setInteractive(false)
        #expect(!ctrl.pendingScripts.contains(ScreenLayerHostController.scriptForSetInteractive(true)))
        for _ in 0..<500 {
            if (try? await web.evaluateJavaScript("!!window.xdiveLayerBridge") as? Bool) == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await web.evaluateJavaScript("window.beforeReload = true")
        web.reload()
        var started: Bool?
        for _ in 0..<500 where started == nil {
            started = try? await web.evaluateJavaScript("window.beforeReload ? null : window.__xdiveInitialInteractive") as? Bool
            if started == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(started == false)
    }

    @MainActor private func readyDrawingPages(_ layer: ScreenLayerHostController) async throws -> [WKWebView] {
        layer.opensWindows = false
        layer.rebuild(on: [DrawingPage.left, DrawingPage.right], service: nil)
        let pages = layer.hostedWebViews
        try #require(pages.count == 2)
        for page in pages {
            try await waitForDrawing(page, "!!window.xdiveLayerBridge")
        }
        return pages
    }

    @MainActor private func waitForDrawing(_ page: WKWebView, _ check: String) async throws {
        for _ in 0..<200 {
            if (try? await page.evaluateJavaScript(check) as? Bool) == true { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("The drawing page did not reach: \(check)")
    }

    @MainActor private func startDrawingAcrossTheSeam(_ layer: ScreenLayerHostController, _ pages: [WKWebView]) async throws {
        layer.inkFrame([["id": "across", "by": "pen", "name": "Pen", "color": "#3478ea", "width": 4,
                         "lines": [[[1060, 200], [1180, 200]]], "part": 1, "alpha": 1, "save": true]])
        for page in pages {
            try await waitForDrawing(page, "window.xdiveLayerBridge.getState().operations.some(row=>row.id==='across')")
        }
        _ = try await pages[0].evaluateJavaScript("""
            window.xdiveLayerBridge.pullInk('down',1100,200,0);
            window.xdiveLayerBridge.pullInk('move',1200,200,200);
            0
            """)
    }

    @MainActor @Test func escapePutsBackTheDrawingAndLeavesWhatTheAIsShow() async throws {
        let overlay = OverlayController(), layer = overlay.screenLayer
        let session = ClientSession(config: SessionConfig(), overlay: overlay)
        var quiet = 0
        session.beQuiet = { quiet += 1 }
        let now = BuddyModel.now
        overlay.marks.show([MarkDay.circle("ring", at: MarkDay.spot(150, 300))], now: now)
        defer { layer.hide() }
        let pages = try await readyDrawingPages(layer)
        let left = pages[0]
        try await startDrawingAcrossTheSeam(layer, pages)
        try await waitForDrawing(left, "!!document.querySelector('.sl-lift.is-held')")
        session.escapePressed()
        #expect(quiet == 0)
        overlay.marks.step(now: now + 0.5)
        #expect(overlay.marks.shown.map(\.id) == ["ring"])
        #expect(!layer.isInteractive)
        try await waitForDrawing(left, "!document.querySelector('.sl-lift.is-held')")
        _ = try await left.evaluateJavaScript("window.xdiveLayerBridge.pullInk('up',1300,200,600);0")
        try await waitForDrawing(left, "window.xdiveLayerBridge.editInk('pen',{action:'read'})[0]?.box[0] === 1060")
        #expect(!layer.escapeLeaves())
    }

    @MainActor @Test func reloadingEitherDisplayPutsBackTheHandOnTheOther() async throws {
        for index in 0...1 {
            let layer = ScreenLayerHostController()
            defer { layer.hide() }
            let pages = try await readyDrawingPages(layer)
            try await startDrawingAcrossTheSeam(layer, pages)
            try await waitForDrawing(pages[1], "!!document.querySelector('.sl-lift.is-held')")
            pages[index].reload()
            try await waitForDrawing(pages[1-index], "!document.querySelector('.sl-lift.is-held')")
        }
    }

    @MainActor @Test func undoOnEitherDisplayFollowsTheSameOrderAcrossTheSeam() async throws {
        let layer = ScreenLayerHostController()
        defer { layer.hide() }
        let pages = try await readyDrawingPages(layer)
        let left = pages[0], right = pages[1]
        _ = try await right.evaluateJavaScript("""
            const b = window.xdiveLayerBridge;
            b.inkFrame([{id:'other',by:b.getState().actor,name:'Pen',color:'#3478ea',width:4,
              lines:[[[1400,320],[1500,320]]],part:1,alpha:1,save:true}]);0
            """)
        try await startDrawingAcrossTheSeam(layer, pages)
        _ = try await left.evaluateJavaScript("window.xdiveLayerBridge.pullInk('up',1300,200,600);0")
        let read = "window.xdiveLayerBridge.editInk('pen',{action:'read'})"
        try await waitForDrawing(right, "\(read).some(row=>row.ref==='across:set:0' && row.box[0]===1260)")
        _ = try await right.evaluateJavaScript("window.xdiveLayerBridge.undo();0")
        try await waitForDrawing(left, "\(read).some(row=>row.ref==='across:set:0' && row.box[0]===1060)")
        try await waitForDrawing(right, "\(read).some(row=>row.ref==='other:set:0')")
        _ = try await left.evaluateJavaScript("window.xdiveLayerBridge.undo();0")
        try await waitForDrawing(right, "!\(read).some(row=>row.ref==='other:set:0')")
        _ = try await right.evaluateJavaScript("window.xdiveLayerBridge.redo();0")
        try await waitForDrawing(right, "\(read).some(row=>row.ref==='other:set:0')")
        _ = try await left.evaluateJavaScript("window.xdiveLayerBridge.redo();0")
        try await waitForDrawing(right, "\(read).some(row=>row.ref==='across:set:0' && row.box[0]===1260)")
    }

    @MainActor
    @Test func transparentPanelDefaultsToClickThroughAndNonActivating() {
        let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)
        let panel = ScreenLayerPanel(display: display, mainHeight: 900)
        #expect(!panel.isOpaque)
        #expect(panel.backgroundColor == .clear)
        #expect(!panel.hasShadow)
        #expect(panel.ignoresMouseEvents)
        #expect(!panel.canBecomeMain)
        #expect(!panel.canBecomeKey)
        #expect(panel.styleMask.contains(.borderless))
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.level.rawValue == NSWindow.Level.screenSaver.rawValue - 1)
        #expect(panel.sharingType == .readOnly)
    }

    @MainActor
    @Test func queueOverflowIsCountedNotSilent() {
        _ = NSApplication.shared
        let ctrl = ScreenLayerHostController()
        // No panel is ready, so every update waits in the queue. The newest 128 stay and the rest are counted.
        for i in 0..<130 {
            ctrl.removeItem(id: "note-\(i)")
        }
        #expect(ctrl.droppedQueuedCount == 2)
    }

    @MainActor
    @Test func interactiveModeRaisesPanelWithNonZeroHitBackingAndRestoresCleanly() {
        _ = NSApplication.shared
        let ctrl = ScreenLayerHostController()
        ctrl.opensWindows = false
        ctrl.rebuild()
        defer { ctrl.hide() }

        #expect(!ctrl.hostedPanels.isEmpty)
        for panel in ctrl.hostedPanels {
            #expect(panel.backgroundColor == .clear)
            #expect(panel.backgroundColor.alphaComponent == 0)
            #expect(panel.level == ScreenLayerPanel.restingLevel)
            #expect(panel.ignoresMouseEvents)
            #expect(!panel.allowKeyFocus)
            #expect(!panel.canBecomeKey)
            #expect(panel.sharingType == .readOnly)
        }
        for webView in ctrl.hostedWebViews {
            #expect(webView.acceptsFirstMouse(for: nil))
        }

        ctrl.setInteractive(true)
        #expect(ctrl.isInteractive)
        for panel in ctrl.hostedPanels {
            #expect(panel.backgroundColor.alphaComponent > 0)
            #expect(panel.backgroundColor == ScreenLayerPanel.interactiveBackingColor)
            #expect(panel.level.rawValue > NSWindow.Level.screenSaver.rawValue)
            #expect(panel.level == ScreenLayerPanel.interactiveLevel)
            #expect(!panel.ignoresMouseEvents)
            #expect(panel.allowKeyFocus)
            #expect(panel.canBecomeKey)
            #expect(!panel.becomesKeyOnlyIfNeeded)
            #expect(panel.sharingType == .readOnly)
        }

        ctrl.setInteractive(false)
        #expect(!ctrl.isInteractive)
        for panel in ctrl.hostedPanels {
            #expect(panel.backgroundColor == .clear)
            #expect(panel.backgroundColor.alphaComponent == 0)
            #expect(panel.level == ScreenLayerPanel.restingLevel)
            #expect(panel.ignoresMouseEvents)
            #expect(!panel.allowKeyFocus)
            #expect(!panel.canBecomeKey)
            #expect(panel.becomesKeyOnlyIfNeeded)
            #expect(panel.sharingType == .readOnly)
        }
    }

    @MainActor @Test func onlyThePersonCanPressAQuestionAndOnlyOnceItHasSettled() throws {
        let layer = ScreenLayerHostController()
        var now = 1.0, here = true
        layer.opensWindows = false
        layer.clock = { now }
        layer.isOnDesktop = { _ in here }
        let other = DisplayGeometry(id: 7, x: -1200, y: -800, widthPt: 1200, heightPt: 800, scale: 2)
        layer.rebuild(on: [DrawingPage.left, other], service: nil)
        defer { layer.hide() }
        let panel = try #require(layer.hostedPanels.last), web = try #require(layer.hostedWebViews.last)
        let point = CGPoint(x: -1050, y: -700)
        func show(_ x: Int, id: String = "ask") {
            let card: [String: Any] = ["id": id, "x": x, "y": 80, "width": 360, "height": 270]
            layer.handleScriptMessage(body: ["type": "decision:places", "payload": ["cards": [card]]], from: web)
        }
        func refused(_ p: CGPoint) -> Bool {
            let own = OwnWindows.snapshot()
            let target: [String: Any] = [kCGWindowOwnerPID as String: NSNumber(value: 500),
                kCGWindowBounds as String: ["X": -1200, "Y": -800, "Width": 1200, "Height": 800] as [String: CGFloat]]
            let stack = Executor.clickStack([target], target: 500, own: 700, ownClickThrough: own.clickThrough, ownTakingClicks: own.takingClicks)
            return CaptureSource.offWindow([OSEvent(.mouseDown, x: p.x, y: p.y)], stack: stack, pointer: (0, 0)) != nil
        }

        #expect(!refused(point))
        show(100)
        #expect(panel.ignoresMouseEvents && refused(point), "even before the pointer gets there")
        #expect(!refused(CGPoint(x: -1101, y: -700)))
        now += 0.49
        layer.step(pointer: point, pressed: false)
        #expect(panel.ignoresMouseEvents)
        show(100)
        now += 0.02
        layer.step(pointer: point, pressed: true)
        #expect(panel.ignoresMouseEvents, "a press in progress belongs to the window underneath")
        layer.step(pointer: point, pressed: false)
        #expect(!panel.ignoresMouseEvents && layer.hostedPanels[0].ignoresMouseEvents)
        #expect(!panel.canBecomeKey && !panel.canBecomeMain && panel.becomesKeyOnlyIfNeeded && web.acceptsFirstMouse(for: nil))
        layer.step(pointer: .zero, pressed: false)
        #expect(panel.ignoresMouseEvents && refused(point))
        show(110)
        layer.step(pointer: point, pressed: false)
        #expect(panel.ignoresMouseEvents, "a new place gets its own half second")
        now += 1
        show(110, id: "next")
        layer.step(pointer: point, pressed: false)
        #expect(panel.ignoresMouseEvents, "a new question in the same place waits too")
        now += 1
        layer.step(pointer: point, pressed: false)
        #expect(!panel.ignoresMouseEvents)
        here = false
        layer.step(pointer: point, pressed: false)
        #expect(panel.ignoresMouseEvents && !refused(point))
        here = true
        layer.step(pointer: point, pressed: false)
        #expect(panel.ignoresMouseEvents && refused(point))
        now += 1
        layer.step(pointer: point, pressed: false)
        #expect(!panel.ignoresMouseEvents)
        layer.handleScriptMessage(body: ["type": "decision:places", "payload": ["cards": []]], from: web)
        #expect(panel.ignoresMouseEvents && !refused(point))
        show(100)
        layer.setInteractive(true)
        layer.step(pointer: .zero, pressed: false)
        #expect(!panel.ignoresMouseEvents && panel.canBecomeKey && refused(CGPoint(x: -1180, y: -790)))
        layer.setInteractive(false)
        #expect(refused(point) && !refused(CGPoint(x: -1180, y: -790)))
        layer.webView(web, didCommit: nil)
        #expect(!refused(point))
        show(100)
        layer.rebuild(on: [DrawingPage.left], service: nil)
        show(100)
        #expect(!refused(point), "a page from an unplugged screen cannot take a press")
    }

    @MainActor @Test func noAIAnswersAQuestionAlsoNotWithThePenOut() throws {
        let layer = ScreenLayerHostController()
        layer.opensWindows = false
        layer.rebuild(on: [DrawingPage.left], service: nil)
        defer { layer.hide() }
        let panel = try #require(layer.hostedPanels.first), web = try #require(layer.hostedWebViews.first)
        var answers = 0
        layer.onBridgeEvent = { type, _ in if type == "decision:respond" { answers += 1 } }
        layer.setInteractive(true)
        for isKey in [false, true] {
            for (isAI, count) in [(true, 0), (false, 1)] {
                // A new event each time: macOS lets this mark be written on an event once, and never changed.
                let event = try #require(isKey ? CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)
                    : CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 10, y: 10), mouseButton: .left))
                if isAI { event.setIntegerValueField(.eventSourceUserData, value: Xdive.eventTag) }
                answers = 0
                panel.sendEvent(try #require(NSEvent(cgEvent: event)))
                layer.handleScriptMessage(body: ["type": "decision:respond", "payload": ["item_id": "ask", "choice_id": "Tea"]], from: web)
                #expect(answers == count, "key: \(isKey), AI: \(isAI)")
            }
        }
    }

    @MainActor @Test func theBundledPageProtectsTheVisiblePartOfAQuestionUntilHidden() async throws {
        let layer = ScreenLayerHostController()
        layer.opensWindows = false
        layer.isOnDesktop = { _ in true }
        layer.rebuild(on: [DrawingPage.left], service: nil)
        defer { layer.hide() }
        let web = try #require(layer.hostedWebViews.first)
        let place = CGRect(x: 1000, y: 210, width: 200, height: 240)
        func protected() -> Bool { OwnWindows.snapshot().takingClicks.contains(place) }
        let card: [String: Any] = ["id": "ask", "kind": "decision", "x": 1000, "y": 210, "width": 360, "height": 240,
                                   "data": ["recipe": ["title": "Which drink?", "choices": ["Tea", "Coffee"]]]]
        for _ in 0..<500 where try await web.evaluateJavaScript("Boolean(window.xdiveLayerBridge)") as? Bool != true { try await Task.sleep(for: .milliseconds(10)) }
        let put = try #require(ScreenLayerHostController.scriptForPutItem(card))
        _ = try await web.evaluateJavaScript(put + "0")
        for _ in 0..<100 where !protected() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(protected() && !layer.isInteractive)
        // This page has no line to the service: the app tells it that the answer is taken.
        layer.answered(["item_id": "ask", "status": "Tea", "chosen_id": "Tea"])
        for _ in 0..<100 where protected() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!protected())
        _ = try await web.evaluateJavaScript("window.xdiveLayerBridge.answered({ item_id: 'ask', status: 'pending' })")
        for _ in 0..<100 where !protected() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(protected())
        layer.hide()
        #expect(!protected())
        layer.handleScriptMessage(body: ["type": "decision:places", "payload": ["cards": [card]]], from: web)
        #expect(!protected(), "a late message cannot bring a hidden panel back")
    }

    @MainActor @Test func aConnectionGetsItsNameBeforeThePenEverComesOut() async throws {
        let overlay = OverlayController(), layer = overlay.screenLayer
        (overlay.opensWindows, layer.opensWindows) = (false, false)
        let old = "mcp_rust_01_23", current = "mcp_rust_04_56"
        layer.rebuild(on: [DrawingPage.left], service: nil)
        defer { layer.hide() }
        let web = try #require(layer.hostedWebViews.first)
        layer.syncPlacedItems([PlacedItem(item_id: "ask", space: "screen", kind: "decision", made_by: old,
                                          payload: ["title": .string("Which drink?"), "choices": .array([.string("Tea"), .string("Coffee")])])])
        func check(_ name: String) async throws {
            let lines = "['.sl-item-meta', '.sl-a2ui-decision-subtitle'].map(s => document.querySelector(s)?.textContent ?? '')"
            let expected = [name, name.isEmpty ? "Needs you" : name + " · Needs you"]
            for _ in 0..<250 {
                if try await web.evaluateJavaScript(lines) as? [String] == expected { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(try await web.evaluateJavaScript(lines) as? [String] == expected)
        }
        try await check("")
        var actor = ActorSeen(id: current, name: "Helper", voice: nil, working_on: nil, speaking: false, sessionId: "chat", connections: [old])
        overlay.cursors.know([actor], connected: [])
        try await check("Helper")
        let makers = try #require(layer.makers)
        #expect(!layer.isInteractive && !makers.people.contains { $0.name == "Helper" })
        #expect([old, current, "chat"].allSatisfy { makers.names[$0] == "Helper" })
        actor.name = "Guide"
        overlay.cursors.know([actor], connected: [])
        try await check("Guide")
        overlay.cursors.know([], connected: [])
        try await check("")
    }

    @MainActor
    @Test func allOverlayPanelsDefaultToReadOnlySharingWhileCaptureFilterControlsModelVisibility() {
        _ = NSApplication.shared
        let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)
        let rect = CGRect(x: 0, y: 0, width: 240, height: 120)

        let screenLayerPanel = ScreenLayerPanel(display: display, mainHeight: 900)
        let hoverCardPanel = ActorHoverGlancePanel(contentRect: rect)

        #expect(screenLayerPanel.sharingType == .readOnly)
        #expect(hoverCardPanel.sharingType == .readOnly)

        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let overlayPanel = OverlayPanel(screen: screen, displayID: CGMainDisplayID())
            #expect(overlayPanel.sharingType == .readOnly)
        }

        let overlay = OverlayController()
        overlay.opensWindows = false
        overlay.screenLayer.opensWindows = false
        overlay.show()
        #expect(!overlay.panels.isEmpty && overlay.panels.allSatisfy { !$0.isVisible })
        #expect(!overlay.screenLayer.hostedPanels.isEmpty && overlay.screenLayer.hostedPanels.allSatisfy { !$0.isVisible })
        defer { overlay.hide() }

        overlay.setVisibleToCapture(false)
        for panel in overlay.panels {
            #expect(panel.sharingType == .readOnly)
        }

        overlay.screenLayer.setVisibleToModel(false)
        for panel in overlay.screenLayer.hostedPanels {
            #expect(panel.sharingType == .readOnly)
        }
        let drawLayer = OwnWindows.drawLayer()
        #expect(!drawLayer.visible)
        let filter = OwnWindowFilter.choose(
            includeOwn: false,
            drawVisible: drawLayer.visible,
            drawWindows: drawLayer.ids
        )
        for winID in drawLayer.ids {
            #expect(!filter.shows(winID, isOurs: true))
        }
        overlay.screenLayer.setVisibleToModel(true)
    }

    @MainActor
    @Test func interactiveModeTogglesCleanlyViaAPIAndJSBridge() {
        let ctrl = ScreenLayerHostController()
        var transitions: [Bool] = []
        ctrl.onInteractiveChanged = { transitions.append($0) }

        #expect(!ctrl.isInteractive)
        ctrl.toggleInteractive()
        #expect(ctrl.isInteractive)
        #expect(transitions == [true])

        // Clicking "Done" inside the WebView toolbar returns immediately to click-through.
        ctrl.handleScriptMessage(body: ["type": "toolbar:done", "payload": [:]])
        #expect(!ctrl.isInteractive)
        #expect(transitions == [true, false])

        ctrl.toggleInteractive()
        // Pressing Esc / mode:interactive { interactive: false } in JS exits interactive mode.
        ctrl.handleScriptMessage(body: ["type": "mode:interactive", "payload": ["interactive": false]])
        #expect(!ctrl.isInteractive)
    }

    @MainActor
    @Test func bridgeForwardsMarkItemLayerAndScreenEventsToSwift() {
        let ctrl = ScreenLayerHostController()
        var received: [(String, [String: Any])] = []
        ctrl.onBridgeEvent = { type, payload in received.append((type, payload)) }

        ctrl.handleScriptMessage(body: [
            "type": "mark:operation",
            "payload": ["operation": ["op": "add", "tool": "pen"]],
        ])
        ctrl.handleScriptMessage(body: [
            "type": "item:put",
            "payload": ["item": ["id": "item-1", "kind": "markdown"]],
        ])
        ctrl.handleScriptMessage(body: [
            "type": "screen:improve",
            "payload": ["item_id": "screen-1", "prompt": "Make it higher contrast"],
        ])
        ctrl.handleScriptMessage(body: [
            "type": "layer:toggle",
            "payload": ["path": "layer:review"],
        ])

        #expect(received.map(\.0) == ["mark:operation", "item:put", "screen:improve", "layer:toggle"])
    }

    @Test func jsBridgePayloadEncodersForMarksItemsLayersAndScreens() throws {
        let interactiveOn = ScreenLayerHostController.scriptForSetInteractive(true)
        #expect(interactiveOn.contains("setInteractive(true)"))
        #expect(ScreenLayerHostController.scriptForSetInteractive(false).contains("setInteractive(false)"))

        let markScript = try #require(ScreenLayerHostController.scriptForPushOperation([
            "op": "add",
            "kind": "polygon",
            "sides": 6,
            "made_by": "actor:alex",
        ]))
        #expect(markScript.hasPrefix("window.xdiveLayerBridge?.pushOperation("))
        #expect(markScript.contains("\"polygon\"") && markScript.contains("\"sides\":6"))

        let item = PlacedItem(
            item_id: "note-1",
            space: "desktop",
            kind: "markdown",
            layer: "layer:review",
            made_by: "agent:ada",
            at: PlacedPoint(x: 120, y: 240),
            payload: ["title": .string("Checklist"), "text": .string("Ship Wave 2")]
        )
        let itemsScript = try #require(ScreenLayerHostController.scriptForPlacedItems([item]))
        #expect(itemsScript.hasPrefix("window.xdiveLayerBridge?.setState("))
        #expect(itemsScript.contains("\"note-1\"") && itemsScript.contains("\"layer:review\"") && itemsScript.contains("120"))
    }

    @MainActor
    @Test func windowsChangedNotificationAndCaptureFilterExclusion() {
        let ctrl = ScreenLayerHostController()
        var notifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: ScreenLayerHostController.windowsChanged,
            object: nil,
            queue: nil
        ) { _ in notifications += 1 }
        defer { NotificationCenter.default.removeObserver(token) }

        #expect(ctrl.visibleToModel)
        ctrl.setVisibleToModel(false)
        #expect(!ctrl.visibleToModel)
        #expect(notifications == 1)

        let filterHidden = OwnWindowFilter.choose(
            includeOwn: false,
            drawVisible: OwnWindows.drawLayer().visible,
            drawWindows: [77]
        )
        #expect(!filterHidden.shows(77, isOurs: true))

        ctrl.setVisibleToModel(true)
        #expect(notifications == 2)
        let filterVisible = OwnWindowFilter.choose(
            includeOwn: false,
            drawVisible: OwnWindows.drawLayer().visible,
            drawWindows: [77]
        )
        #expect(filterVisible.shows(77, isOurs: true))
    }

    @Test func bundledFallbackURLExistsAlongsideCompiledJSAndCSS() throws {
        let htmlURL = try #require(ScreenLayerHostController.bundledFallbackURL())
        let dir = htmlURL.deletingLastPathComponent()
        #expect(FileManager.default.fileExists(atPath: htmlURL.path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("screen-layer-host.js").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("screen-layer-host.css").path))

        let html = try String(contentsOf: htmlURL, encoding: .utf8)
        #expect(html.contains("screen-layer-host.js") && html.contains("screen-layer-host.css"))
    }

    @Test func noTestAsksTheXDiveOfThisMac() {
        #expect(ScreenLayerHostController.serviceURL() != ScreenLayerHostController.defaultServiceURL, "run the tests with scripts/test.sh")
    }

    @Test func serviceURLResolutionOrder() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-sl-url-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent(".xdive"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Default when neither env nor file exists
        #expect(ScreenLayerHostController.serviceURL(home: tmp, environment: [:]) == ScreenLayerHostController.defaultServiceURL)

        // Reads ~/.xdive/screen-layer-url when present
        let file = tmp.appendingPathComponent(".xdive/screen-layer-url")
        try "http://127.0.0.1:9911/\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(ScreenLayerHostController.serviceURL(home: tmp, environment: [:]).absoluteString == "http://127.0.0.1:9911/")

        // Environment variable overrides file
        #expect(
            ScreenLayerHostController.serviceURL(
                home: tmp,
                environment: ["XDIVE_SCREEN_LAYER_URL": "http://127.0.0.1:9922/"]
            ).absoluteString == "http://127.0.0.1:9922/"
        )
    }

    @Test func secureFieldsCoversProtectsPasswordRects() {
        let field = CGRect(x: 200, y: 200, width: 180, height: 28)
        #expect(SecureFields.covers(CGRect(x: 210, y: 205, width: 40, height: 20), fields: [field]))
        #expect(!SecureFields.covers(CGRect(x: 10, y: 10, width: 40, height: 20), fields: [field]))
    }

    @MainActor
    @Test func whatTheServiceSaysIsPlacedReachesTheScreenLayer() {
        let overlay = OverlayController()
        var cfg = SessionConfig()
        cfg.inputTap = false
        let session = ClientSession(config: cfg, overlay: overlay)

        let item = PlacedItem(item_id: "p1", space: "desktop", kind: "text", made_by: "agent:codex", payload: ["text": .string("Hi")])
        let env = Envelope(type: EventType.placedUpdated, ts: 1, data: try! JSONValue.from(PlacedUpdated(items: [item])))
        session.handle(env)
        #expect(overlay.screenLayer.currentPlacedItems == [item])
    }

    @MainActor
    @Test func panelEscapeCallbackRestoresClickThrough() {
        let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)
        let panel = ScreenLayerPanel(display: display, mainHeight: 900)
        var escaped = false
        panel.ignoresMouseEvents = false
        panel.allowKeyFocus = true
        panel.onEscape = {
            escaped = true
            panel.ignoresMouseEvents = true
            panel.allowKeyFocus = false
        }
        panel.cancelOperation(nil)
        #expect(escaped)
        #expect(panel.ignoresMouseEvents)
        #expect(!panel.allowKeyFocus)
    }

    @Test func aNewDesktopTouchesTheOtherScreensAtOneCornerOnlySoThePointerCannotSlideOntoIt() {
        let spec = VirtualDisplaySpec(name: "xdive · Worker", width: 1280, height: 800)
        let laptop = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        for real in [[laptop], [laptop, CGRect(x: -1920, y: -200, width: 1920, height: 1080)], [laptop, CGRect(x: 0, y: 1117, width: 1920, height: 1080)]] {
            var screens = real
            for _ in 0..<3 {
                let origin = CoreGraphicsVirtualDisplayBackend.offscreenOrigin(for: spec, existingBounds: screens)
                let new = CGRect(x: Int(origin.x), y: Int(origin.y), width: 1280, height: 800)
                for other in screens {
                    let sideBySide = min(new.maxX, other.maxX) - max(new.minX, other.minX), stacked = min(new.maxY, other.maxY) - max(new.minY, other.minY)
                    #expect(sideBySide <= 0 && stacked <= 0 || sideBySide < 0 || stacked < 0, "no edge shared")
                    #expect(!CoreGraphicsVirtualDisplayBackend.shareAnEdge(new, other))
                }
                screens.append(new)
            }
        }
        // Where macOS puts a new one by itself, and two in the same place.
        for wrong in [CGRect(x: -1280, y: 0, width: 1280, height: 800), CGRect(x: 100, y: 1117, width: 1280, height: 800), laptop] {
            #expect(CoreGraphicsVirtualDisplayBackend.shareAnEdge(wrong, laptop))
        }
    }

    @MainActor @Test func aServiceThatAnswersLateStillGetsWhatYouDraw() async throws {
        let ctrl = ScreenLayerHostController(), service = await SlowService()
        (ctrl.opensWindows, ctrl.isPressed) = (false, { false })
        defer { ctrl.hide(); service.stop() }
        ctrl.rebuild(on: [DrawingPage.left], service: { service.url })
        let web = try #require(ctrl.hostedWebViews.first)
        for _ in 0..<800 where web.url?.scheme != "http" { try await Task.sleep(for: .milliseconds(10)) }
        #expect(web.url == service.url)
    }

    @Test func theDockAndTheMenuBarKeepTheirPlace() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        #expect(ScreenLayerHostController.taken(of: screen, visible: CGRect(x: 0, y: 74, width: 1440, height: 789)) == [37, 0, 74, 0])
        #expect(ScreenLayerHostController.taken(of: screen, visible: CGRect(x: 80, y: 0, width: 1360, height: 876)) == [24, 0, 0, 80])
    }

    @MainActor @Test func unpluggingAScreenKeepsUnsentLinesOnTheRemainingPage() async throws {
        let ctrl = ScreenLayerHostController()
        ctrl.opensWindows = false
        defer { ctrl.hide() }
        func waitForPage(_ web: WKWebView, lines: Int) async throws {
            for _ in 0..<500 {
                let count = try? await web.evaluateJavaScript("window.xdiveLayerBridge?.unsaved().length ?? -1") as? Int
                if !web.isLoading && count == lines { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("Expected \(lines) unsent lines")
        }
        ctrl.rebuild(on: [DrawingPage.left, DrawingPage.right], service: nil)
        for (index, web) in ctrl.hostedWebViews.enumerated() {
            try await waitForPage(web, lines: 0)
            let x = 100 + index * 1200
            _ = try await web.evaluateJavaScript("""
                window.xdiveLayerBridge.save([{ path: '/api/marks', method: 'POST', body: {
                  id: 'line-\(index)', made_by: 'actor:human', body: { coordinate_sets: [{ points: [{ values: [\(x), 200] }, { values: [\(x + 100), 200] }] }] }
                }}])
                """)
        }
        ctrl.rebuild(on: [DrawingPage.left], service: nil)
        let page = try #require(ctrl.hostedWebViews.first)
        try await waitForPage(page, lines: 2)
        let ids = try await page.evaluateJavaScript("window.xdiveLayerBridge.unsaved().map(line => line.body.id).sort()") as? [String]
        #expect(ids == ["line-0", "line-1"])
    }

    @MainActor @Test func aDrawingBelongsToItsScreenAndWaitsEightSeconds() async throws {
        let ctrl = ScreenLayerHostController()
        ctrl.opensWindows = false
        var now = 100.0
        ctrl.clock = { now }
        ctrl.setInteractive(true)
        let page = try await DrawingPage()
        func tell(_ type: String, _ payload: [String: Any]) {
            ctrl.handleScriptMessage(body: ["type": type, "payload": payload], from: page.web)
        }
        tell("drawing:new", ["isNew": true])
        tell("drawing:new", ["isNew": "no"])
        #expect(ctrl.hasNewDrawing)
        ctrl.setInteractive(false)
        now += 7.99
        #expect(ctrl.hasNewDrawing)
        now += 0.02
        #expect(!ctrl.hasNewDrawing)
        ctrl.setInteractive(true)
        defer { ctrl.setInteractive(false) }
        var received: [Drawing] = []
        ctrl.onGive = { received.append($0) }
        var raw: [String: Any] = ["id": "drawing:abcd1234", "paper": true, "words": ["Next"],
                                  "place": ["x": -500, "y": 10, "width": 400, "height": 200],
                                  "picture": "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="]
        raw["clear"] = raw["picture"]
        tell("drawing:give", ["id": "broken"])
        var broken = raw
        broken["clear"] = "not a PNG"
        tell("drawing:give", broken)
        #expect(received.isEmpty)
        tell("drawing:give", raw)
        for _ in 0..<100 where received.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(received.first?.place.minX == -500 && received.first?.words == ["Next"])
        #expect(received.first?.clear != nil && received.first?.clear == received.first?.picture)
        #expect(ctrl.hasNewDrawing, "only the page knows whether you drew more since")
        tell("drawing:new", ["isNew": false])
        #expect(!ctrl.hasNewDrawing)
        tell("drawing:new", ["isNew": true])
        let json = try #require(ScreenLayerHostController.encodeJSON(raw))
        try await page.run("window.xdiveLayerBridge.drawing = async () => (\(json))")
        let drawing = await ctrl.drawing()
        #expect(drawing != nil && drawing == received.first)
    }

    /// Its bundled page takes over what you drew only when it says so. One without a bridge can't.
    @MainActor @Test func whatAPageDidNotTakeOverGoesToTheNextOne() async throws {
        let ctrl = ScreenLayerHostController(), service = await SlowService(answersAfter: 0)
        (ctrl.opensWindows, ctrl.isPressed) = (false, { false })
        defer { ctrl.hide(); service.stop() }
        func lines(_ web: WKWebView) async throws -> Int {
            for _ in 0..<500 {
                if !web.isLoading, let count = try? await web.evaluateJavaScript("window.xdiveLayerBridge?.unsaved().length ?? -1") as? Int, count != 0 { return count }
                try await Task.sleep(for: .milliseconds(10))
            }
            return 0
        }
        ctrl.rebuild(on: [DrawingPage.left], service: nil)
        let first = try #require(ctrl.hostedWebViews.first)
        for _ in 0..<500 where try await first.evaluateJavaScript("Boolean(window.xdiveLayerBridge)") as? Bool != true { try await Task.sleep(for: .milliseconds(10)) }
        _ = try await first.evaluateJavaScript("window.xdiveLayerBridge.save([{ path: '/api/marks', method: 'POST', body: { id: 'line-1', made_by: 'actor:human', body: {} } }])")
        ctrl.rebuild(on: [DrawingPage.left], service: { service.url })
        let web = try #require(ctrl.hostedWebViews.first)
        for _ in 0..<800 where web.url?.scheme != "http" || web.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try await lines(web) == -1, "this page has no place for them")
        ctrl.rebuild(on: [DrawingPage.left], service: nil)
        #expect(try await lines(try #require(ctrl.hostedWebViews.first)) == 1)
    }

    /// The service answers at once that it's there, and then takes a second for its page. You draw on.
    @MainActor @Test func aLineYouDrawWhileTheServicesPageLoadsIsKept() async throws {
        let ctrl = ScreenLayerHostController(), service = await SlowService()
        (ctrl.opensWindows, ctrl.isPressed) = (false, { false })
        defer { ctrl.hide(); service.stop() }
        func hears(_ web: WKWebView) async throws {
            for _ in 0..<500 where try await web.evaluateJavaScript("Boolean(window.xdiveLayerBridge)") as? Bool != true { try await Task.sleep(for: .milliseconds(10)) }
        }
        ctrl.rebuild(on: [DrawingPage.left], service: { service.url })
        let web = try #require(ctrl.hostedWebViews.first)
        ctrl.isPressed = { [weak web] in web?.url?.scheme == "http" } // you begin your line as soon as the page is on its way, however busy the Mac is
        try await hears(web)
        for _ in 0..<800 where web.url?.scheme != "http" { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .seconds(1.5))
        #expect(try await web.evaluateJavaScript("location.protocol") as? String == "file:", "not in the middle of a line")
        _ = try await web.evaluateJavaScript("window.xdiveLayerBridge.save([{ path: '/api/marks', method: 'POST', body: { id: 'line-1', made_by: 'actor:human', body: {} } }])")
        ctrl.isPressed = { false }
        for _ in 0..<800 where try await web.evaluateJavaScript("location.protocol") as? String != "http:" || web.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        ctrl.rebuild(on: [DrawingPage.left], service: nil)
        let next = try #require(ctrl.hostedWebViews.first)
        try await hears(next)
        for _ in 0..<500 where try await next.evaluateJavaScript("window.xdiveLayerBridge.unsaved().length") as? Int != 1 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try await next.evaluateJavaScript("window.xdiveLayerBridge.unsaved().length") as? Int == 1)
    }

    /// The pen can go away in many ways. What lies on your sheet meanwhile goes back down after each of them.
    @MainActor @Test(arguments: ["the shortcut", "Escape", "Done", "the page itself", "a page that comes", "other screens"])
    func whatTheAIsDrawLiesOnYourSheetAsLongAsThePenIsOut(_ way: String) throws {
        let overlay = OverlayController(), layer = overlay.screenLayer
        (overlay.opensWindows, layer.opensWindows, layer.isPressed) = (false, false, { false })
        overlay.rebuild()
        layer.rebuild(on: [DrawingPage.left], service: nil)
        defer { overlay.hide() }
        let sheet = try #require(layer.hostedPanels.first), card = overlay.actorHoverGlance
        func levels() -> [Int] {
            overlay.step()
            return Set(overlay.panels.map(\.level.rawValue)).sorted() + [card.panelLevel.rawValue]
        }
        let rest = NSWindow.Level.screenSaver.rawValue
        #expect(levels() == [rest, rest + 1] && !overlay.model.isPenOut)
        layer.setInteractive(true)
        #expect(levels() == [sheet.level.rawValue + 1, sheet.level.rawValue + 2] && overlay.model.isPenOut, "the sheet, what the AIs draw, the card")
        switch way {
        case "the shortcut": layer.toggleInteractive()
        case "Escape": #expect(layer.escapeLeaves())
        case "Done": layer.handleScriptMessage(body: ["type": "toolbar:done"])
        case "the page itself": sheet.cancelOperation(nil)
        case "a page that comes": layer.landed("page:1", version: 1, isNew: true)
        default:
            overlay.rebuild()
            #expect(levels() == [sheet.level.rawValue + 1, sheet.level.rawValue + 2], "new panels lie there too")
            layer.setInteractive(false)
        }
        #expect(levels() == [rest, rest + 1] && !overlay.model.isPenOut)
    }

    @MainActor @Test func aPageIsNeverSwappedWhileYouWriteOnIt() async throws {
        let ctrl = ScreenLayerHostController(), service = await SlowService(answersAfter: 0)
        (ctrl.opensWindows, ctrl.isPressed) = (false, { true })
        defer { ctrl.hide(); service.stop() }
        ctrl.rebuild(on: [DrawingPage.left], service: { service.url })
        let web = try #require(ctrl.hostedWebViews.first)
        for _ in 0..<500 where try await web.evaluateJavaScript("Boolean(window.xdiveLayerBridge)") as? Bool != true { try await Task.sleep(for: .milliseconds(10)) }
        _ = try await web.evaluateJavaScript("window.words = document.createElement('div'); words.contentEditable = 'true'; document.body.append(words); words.focus()")
        ctrl.isPressed = { false }
        ctrl.loadLiveServiceIfReachable()
        for _ in 0..<100 where web.url?.isFileURL == true { try await Task.sleep(for: .milliseconds(10)) }
        #expect(web.url?.isFileURL == true)
        _ = try await web.evaluateJavaScript("words.blur()")
        for _ in 0..<800 where web.url?.scheme != "http" { try await Task.sleep(for: .milliseconds(10)) }
        #expect(web.url == service.url)
    }
}

/// A service on a Mac with much to do: every answer takes a second.
final class SlowService: @unchecked Sendable {
    private let listener: NWListener
    var url: URL { URL(string: "http://127.0.0.1:\(listener.port?.rawValue ?? 0)/")! }

    init(port: NWEndpoint.Port = .any, answersAfter seconds: Double = 1, page: String = "<p>Hi</p>") async {
        let here = NWParameters.tcp
        here.allowLocalEndpointReuse = true
        here.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        listener = try! NWListener(using: here)
        listener.newConnectionHandler = { one in
            one.start(queue: .global())
            one.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                    let answer = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)"
                    one.send(content: Data(answer.utf8), completion: .contentProcessed { _ in one.cancel() })
                }
            }
        }
        await withCheckedContinuation { ready in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            listener.start(queue: .global())
        }
    }

    func stop() { listener.cancel() }
}

extension ScreenLayerHostControllerTests {
    @MainActor @Test func onlyTheInkButtonsTakeAPressAndOnlyInkReceivesMotion() async throws {
        let layer = ScreenLayerHostController()
        layer.opensWindows = false
        layer.isOnDesktop = { _ in true }
        layer.rebuild(on: [DrawingPage.left], service: nil)
        defer { layer.hide() }
        let panel = try #require(layer.hostedPanels.first)
        let web = try #require(layer.hostedWebViews.first)
        for _ in 0..<300 where try await web.evaluateJavaScript("!!window.xdiveLayerBridge") as? Bool != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await web.evaluateJavaScript("window.moves = []; window.xdiveLayerBridge.restAt = (...p) => moves.push(p); 0")
        let box = ["x": 100, "y": 180, "width": 900, "height": 40]
        let undo = ["x": 120, "y": 130, "width": 90, "height": 28]
        let all = ["x": 218, "y": 130, "width": 180, "height": 28]
        layer.handleScriptMessage(body: ["type": "ink:places", "payload": ["boxes": [box], "buttons": [undo, all]]], from: web)
        for x in 100..<700 { layer.step(pointer: CGPoint(x: x, y: 250), pressed: false) }
        #expect(try await web.evaluateJavaScript("moves.length") as? Int == 0)
        layer.step(pointer: CGPoint(x: 150, y: 200), pressed: false)
        layer.step(pointer: CGPoint(x: 151, y: 200), pressed: false)
        layer.step(pointer: CGPoint(x: 151, y: 250), pressed: false)
        layer.step(pointer: CGPoint(x: 152, y: 250), pressed: false)
        #expect(try await web.evaluateJavaScript("JSON.stringify(moves)") as? String == "[[150,200],[151,200],[]]")
        #expect(panel.ignoresMouseEvents)
        for x in [150.0, 300.0] {
            let button = CGPoint(x: x, y: 140)
            #expect(OwnWindows.snapshot().takingClicks.contains { $0.contains(button) })
            layer.step(pointer: button, pressed: true)
            #expect(panel.ignoresMouseEvents)
            layer.step(pointer: button, pressed: false)
            #expect(!panel.ignoresMouseEvents && !panel.canBecomeKey)
            layer.step(pointer: CGPoint(x: 214, y: 140), pressed: false)
            #expect(panel.ignoresMouseEvents)
        }
    }

    @MainActor @Test func aPressStopsThePenInThePageAndTheApp() throws {
        let layer = ScreenLayerHostController()
        layer.opensWindows = false
        layer.rebuild(on: [DrawingPage.left], service: nil)
        defer { layer.hide() }
        let web = try #require(layer.hostedWebViews.first)
        let day = MarkDay()
        day.marks.layer = { layer.inkFrame($0) }
        layer.onInkTaken = { day.marks.tookOff(ids: $0, batches: $1) }
        day.marks.show([MarkDay.circle("now", at: MarkDay.spot(100, 100))], now: day.now)
        day.pass(0.55)
        layer.handleScriptMessage(body: ["type": "ink:taken", "payload": ["ids": ["now"]]], from: web)
        #expect(day.marks.shown.isEmpty)
    }
}

extension ScreenLayerHostControllerTests {
    @MainActor @Test func theNewestButtonTakesThePressWhileEarlierButtonsStillCatchDoubleClicks() throws {
        let layer = ScreenLayerHostController()
        layer.opensWindows = false
        layer.isOnDesktop = { _ in true }
        layer.isPressed = { false }
        let other = DisplayGeometry(id: 8, x: -1200, y: -800, widthPt: 1200, heightPt: 800, scale: 1)
        layer.rebuild(on: [DrawingPage.left, other], service: nil)
        defer { layer.hide() }
        let web = try #require(layer.hostedWebViews.last)
        let panel = try #require(layer.hostedPanels.last)
        let buttons = (0..<5).map { ["x": 50 + $0 * 100, "y": 200, "width": 28, "height": 28] }
        let point = CGPoint(x: -740, y: -590)
        func report(_ places: [[String: Int]]) {
            layer.handleScriptMessage(body: ["type": "ink:places", "payload": ["boxes": buttons, "buttons": places]], from: web)
        }
        report([])
        layer.step(pointer: point, pressed: false)
        #expect(panel.ignoresMouseEvents)
        report(buttons)
        #expect(!panel.ignoresMouseEvents)
        #expect(OwnWindows.snapshot().takingClicks.contains { $0.contains(point) })
        #expect(layer.inkButtons.count == 5 && layer.inkButtons.contains { $0.contains(point) }, "the cursors hear where they are")
        report([buttons[0]])
        #expect(panel.ignoresMouseEvents)
        layer.step(pointer: point, pressed: true)
        layer.isPressed = { true }
        report(buttons)
        #expect(panel.ignoresMouseEvents)
        layer.step(pointer: point, pressed: false)
        #expect(!panel.ignoresMouseEvents)
        layer.hide()
        report(buttons)
        #expect(panel.ignoresMouseEvents)
        #expect(!OwnWindows.snapshot().takingClicks.contains { $0.contains(point) })
    }

    @MainActor @Test func aKeyForTheEditorCannotPressAnInkButton() throws {
        let layer = ScreenLayerHostController()
        layer.opensWindows = false
        layer.rebuild(on: [DrawingPage.left], service: nil)
        defer { layer.hide() }
        layer.setInteractive(true)
        let panel = try #require(layer.hostedPanels.first)
        let web = try #require(layer.hostedWebViews.first)
        let button = ["x": 80, "y": 200, "width": 28, "height": 28]
        for focused in [true, false] {
            let payload: [String: Any] = ["buttons": [button], "focused": focused]
            layer.handleScriptMessage(body: ["type": "ink:places", "payload": payload], from: web)
            #expect(panel.acceptsInjected(.keyDown) == !focused)
            #expect(panel.acceptsInjected(.keyUp) == !focused)
            #expect(!panel.acceptsInjected(.leftMouseDown))
        }
        layer.setInteractive(false)
        #expect(!panel.acceptsInjected(.keyDown))
    }

    @MainActor @Test func areaClearDropsPendingSavedInkInThatAreaOnly() async {
        let layer = ScreenLayerHostController()
        layer.opensWindows = false
        layer.rebuild(on: [DrawingPage.left], service: nil)
        defer { layer.hide() }
        layer.inkFrame([
            ["id": "inside", "by": "ai", "save": true, "lines": [[[120.0, 120.0], [180.0, 180.0]]]],
            ["id": "outside", "by": "ai", "save": true, "lines": [[[620.0, 620.0], [680.0, 680.0]]]],
        ])
        let cleared = await layer.clearInk("ai", ids: [], area: [100, 100, 150, 150])
        #expect(cleared == 1)
        let rest = await layer.clearInk("ai", ids: [], area: nil)
        #expect(rest == 1)
    }
}
