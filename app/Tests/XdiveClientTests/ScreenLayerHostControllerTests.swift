import AppKit
import Foundation
import Testing
import WebKit
@testable import XdiveClient
@testable import XdiveCore

@Suite(.serialized) struct ScreenLayerHostControllerTests {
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
        overlay.show()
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
        #expect(ScreenLayerHostController.daemonURL() != ScreenLayerHostController.defaultDaemonURL, "run the tests with scripts/test.sh")
    }

    @Test func daemonURLResolutionOrder() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-sl-url-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent(".xdive"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Default when neither env nor file exists
        #expect(ScreenLayerHostController.daemonURL(home: tmp, environment: [:]) == ScreenLayerHostController.defaultDaemonURL)

        // Reads ~/.xdive/screen-layer-url when present
        let file = tmp.appendingPathComponent(".xdive/screen-layer-url")
        try "http://127.0.0.1:9911/\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(ScreenLayerHostController.daemonURL(home: tmp, environment: [:]).absoluteString == "http://127.0.0.1:9911/")

        // Environment variable overrides file
        #expect(
            ScreenLayerHostController.daemonURL(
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
}
