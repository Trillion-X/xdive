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
            ctrl.setActiveLayer("layer:\(i)")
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
        let tooltipPanel = XdiveTooltipPanel(contentRect: rect)

        #expect(screenLayerPanel.sharingType == .readOnly)
        #expect(hoverCardPanel.sharingType == .readOnly)
        #expect(tooltipPanel.sharingType == .readOnly)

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
    @Test func interactiveModeTogglesCleanlyViaAPIAndNotificationAndJSBridge() {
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

        // Notification from Settings > Layers ("Drawing tools ⌘⇧D") toggles interactive mode.
        NotificationCenter.default.post(name: ScreenLayerHostController.toggleDrawingToolsNotification, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(ctrl.isInteractive)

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
        #expect(interactiveOn.contains("toolbarVisible:true"))
        #expect(interactiveOn.contains("setInteractive(true)"))
        let interactiveOff = ScreenLayerHostController.scriptForSetInteractive(false)
        #expect(interactiveOff.contains("toolbarVisible:false"))
        #expect(interactiveOff.contains("layersHudOpen:false"))
        #expect(interactiveOff.contains("setInteractive(false)"))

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

        let layersScript = try #require(ScreenLayerHostController.scriptForSetLayers([
            ["path": "layer:review", "name": "Review", "visible": true],
        ]))
        #expect(layersScript.hasPrefix("window.xdiveLayerBridge?.setLayers("))
        #expect(layersScript.contains("\"layer:review\""))

        let patchScript = try #require(ScreenLayerHostController.scriptForPatchScreen(
            itemId: "screen-42",
            ops: [["op": "replace", "path": "/title", "value": "Updated"]],
            actor: "actor:alex",
            note: "Tighten copy"
        ))
        #expect(patchScript.hasPrefix("window.xdiveLayerBridge?.patchScreenItem("))
        #expect(patchScript.contains("\"screen-42\"") && patchScript.contains("\"Tighten copy\""))

        let revertScript = try #require(ScreenLayerHostController.scriptForRevertScreen(
            itemId: "screen-42",
            targetVersionId: "v1",
            actor: "actor:alex"
        ))
        #expect(revertScript.hasPrefix("window.xdiveLayerBridge?.revertScreenItem("))
        #expect(revertScript.contains("\"v1\""))

        #expect(ScreenLayerHostController.scriptForClearMarks().contains("operations:[]"))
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
    @Test func clientSessionPauseAndPlacedItemsSyncIntoScreenLayer() {
        let overlay = OverlayController()
        var cfg = SessionConfig()
        cfg.inputTap = false
        let session = ClientSession(config: cfg, overlay: overlay)

        var emitted: [DrawEvent] = []
        overlay.screenLayer.onEvent = { emitted.append($0) }
        overlay.screenLayer.setPaused(true)
        #expect(overlay.screenLayer.isPaused)
        #expect(emitted.last?.kind == "paused")
        overlay.screenLayer.setPaused(false)
        #expect(!overlay.screenLayer.isPaused)
        #expect(emitted.last?.kind == "resumed")

        let item = PlacedItem(item_id: "p1", space: "desktop", kind: "text", made_by: "agent:codex", payload: ["text": .string("Hi")])
        let env = Envelope(type: EventType.placedUpdated, ts: 1, data: try! JSONValue.from(PlacedUpdated(items: [item])))
        session.handle(env)
        #expect(overlay.screenLayer.currentPlacedItems == [item])
    }

    @MainActor
    @Test func liveWebViewHidesChromeAtRestRendersMarksAndTogglesCleanly() async throws {
        let htmlURL = try #require(ScreenLayerHostController.bundledFallbackURL())

        final class NavSpy: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
            var onFinish: (() -> Void)?
            var messages: [[String: Any]] = []
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                onFinish?()
                onFinish = nil
            }
            func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
                if let dict = message.body as? [String: Any] {
                    messages.append(dict)
                }
            }
        }

        let spy = NavSpy()
        let config = WKWebViewConfiguration()
        config.userContentController.add(spy, name: ScreenLayerHostController.messageHandlerName)
        config.userContentController.addUserScript(
            WKUserScript(source: "window.__xdiveInitialInteractive = false;", injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        config.userContentController.addUserScript(
            WKUserScript(
                source: """
                window.addEventListener('keydown', function(e) {
                  if (e.key === 'Escape' && window.xdiveLayerBridge && window.xdiveLayerBridge.getInteractive()) {
                    e.preventDefault();
                    window.xdiveLayerBridge.setInteractive(false);
                  }
                }, true);
                """,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
        )

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        webView.navigationDelegate = spy
        defer {
            config.userContentController.removeScriptMessageHandler(forName: ScreenLayerHostController.messageHandlerName)
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            spy.onFinish = { cont.resume() }
            webView.loadFileURL(htmlURL, allowingReadAccessTo: htmlURL.deletingLastPathComponent())
        }

        func eval(_ js: String) async throws -> Any? {
            try await withCheckedThrowingContinuation { cont in
                webView.evaluateJavaScript(js) { value, error in
                    if let error { cont.resume(throwing: error) }
                    else { cont.resume(returning: value) }
                }
            }
        }

        let inspectJS = """
        (function() {
          var root = document.querySelector('[data-testid="screen-layer-host"]');
          var tb = document.querySelector('[data-testid="mark-toolbar"]');
          var hud = document.querySelector('[data-testid="stacked-layers-hud"]');
          var svg = document.querySelector('[data-testid="addressed-marks-svg"]');
          var items = document.querySelector('[data-testid="placed-items-layer"]');
          var tbCS = tb ? getComputedStyle(tb) : null;
          var hudCS = hud ? getComputedStyle(hud) : null;
          return {
            interactive: window.xdiveLayerBridge ? window.xdiveLayerBridge.getInteractive() : null,
            rootInteractive: root ? root.dataset.interactive : null,
            toolbarHidden: tb ? tb.hidden : null,
            toolbarDisplay: tbCS ? tbCS.display : null,
            toolbarOpacity: tbCS ? tbCS.opacity : null,
            toolbarPointerEvents: tbCS ? tbCS.pointerEvents : null,
            toolbarChildCount: tb ? tb.children.length : -1,
            hudHidden: hud ? hud.hidden : null,
            hudDisplay: hudCS ? hudCS.display : null,
            hudOpacity: hudCS ? hudCS.opacity : null,
            hudPointerEvents: hudCS ? hudCS.pointerEvents : null,
            hudChildCount: hud ? hud.children.length : -1,
            markGroupCount: svg ? svg.querySelectorAll('g[data-mark-ref]').length : -1,
            markPathCount: svg ? svg.querySelectorAll('g[data-mark-ref] path').length : -1,
            markText: svg ? Array.from(svg.querySelectorAll('g[data-mark-ref] text')).map(function(t){return t.textContent;}).join('|') : '',
            itemCardCount: items ? items.querySelectorAll('.sl-item-card').length : -1,
            itemPointerEvents: items && items.querySelector('.sl-item-card') ? getComputedStyle(items.querySelector('.sl-item-card')).pointerEvents : null
          };
        })()
        """

        // 1. At rest (interactive=false): bottom toolbar AND top-right HUD must be 100% hidden.
        let atRest = try #require(try await eval(inspectJS) as? [String: Any])
        #expect(atRest["interactive"] as? Bool == false)
        #expect(atRest["rootInteractive"] as? String == "false")
        #expect(atRest["toolbarHidden"] as? Bool == true)
        #expect(atRest["toolbarDisplay"] as? String == "none")
        #expect(atRest["toolbarOpacity"] as? String == "0")
        #expect(atRest["toolbarPointerEvents"] as? String == "none")
        #expect(atRest["toolbarChildCount"] as? Int == 0)
        #expect(atRest["hudHidden"] as? Bool == true)
        #expect(atRest["hudDisplay"] as? String == "none")
        #expect(atRest["hudOpacity"] as? String == "0")
        #expect(atRest["hudPointerEvents"] as? String == "none")
        #expect(atRest["hudChildCount"] as? Int == 0)

        // 2. Incoming bridge draw commands (circle, arrow, text) + placed item render visibly while staying click-through with hidden chrome.
        let circleOp = ScreenLayerOp(kind: "circle", nums: [300, 300, 50], id: "c1").bridgeOperationPayload()
        let arrowOp = ScreenLayerOp(kind: "arrow", nums: [100, 100, 260, 220], id: "a1").bridgeOperationPayload()
        let textOp = ScreenLayerOp(kind: "text", nums: [120, 180], text: "Look here", id: "t1").bridgeOperationPayload()
        _ = try await eval(try #require(ScreenLayerHostController.scriptForPushOperation(circleOp)))
        _ = try await eval(try #require(ScreenLayerHostController.scriptForPushOperation(arrowOp)))
        _ = try await eval(try #require(ScreenLayerHostController.scriptForPushOperation(textOp)))
        _ = try await eval(try #require(ScreenLayerHostController.scriptForPutItem([
            "id": "note-rest-1",
            "kind": "note",
            "layer_path": "/workspace/default",
            "made_by": "agent:xdive",
            "x": 40,
            "y": 60,
            "data": ["text": "Visible at rest"],
        ])))

        let withMarks = try #require(try await eval(inspectJS) as? [String: Any])
        #expect(withMarks["interactive"] as? Bool == false)
        #expect(withMarks["toolbarDisplay"] as? String == "none")
        #expect(withMarks["hudDisplay"] as? String == "none")
        #expect(withMarks["markGroupCount"] as? Int == 3)
        #expect((withMarks["markPathCount"] as? Int ?? 0) >= 4) // circle + arrow shaft + 2 arrow wings
        #expect(withMarks["markText"] as? String == "Look here")
        #expect(withMarks["itemCardCount"] as? Int == 1)
        #expect(withMarks["itemPointerEvents"] as? String == "none")

        // 3. Clear marks while at rest clears SVG without flipping interactive or showing chrome.
        _ = try await eval(ScreenLayerHostController.scriptForClearMarks())
        let afterClear = try #require(try await eval(inspectJS) as? [String: Any])
        #expect(afterClear["interactive"] as? Bool == false)
        #expect(afterClear["toolbarDisplay"] as? String == "none")
        #expect(afterClear["hudDisplay"] as? String == "none")
        #expect(afterClear["markGroupCount"] as? Int == 0)

        // 4. Toggle interactive ON -> reveals BOTH bottom drawing toolbar and top-right HUD pill.
        _ = try await eval(ScreenLayerHostController.scriptForSetInteractive(true))
        let interactiveOn = try #require(try await eval(inspectJS) as? [String: Any])
        #expect(interactiveOn["interactive"] as? Bool == true)
        #expect(interactiveOn["rootInteractive"] as? String == "true")
        #expect(interactiveOn["toolbarHidden"] as? Bool == false)
        #expect(interactiveOn["toolbarDisplay"] as? String == "flex")
        #expect((interactiveOn["toolbarChildCount"] as? Int ?? 0) > 0)
        #expect(interactiveOn["hudHidden"] as? Bool == false)
        #expect(interactiveOn["hudDisplay"] as? String == "flex")
        #expect((interactiveOn["hudChildCount"] as? Int ?? 0) > 0)

        // 5. Clicking Done hides toolbar + HUD and exits interactive mode immediately.
        _ = try await eval("""
        Array.from(document.querySelectorAll('[data-testid="mark-toolbar"] button'))
          .find(function(b) { return b.textContent === 'Done'; }).click();
        """)
        let afterDone = try #require(try await eval(inspectJS) as? [String: Any])
        #expect(afterDone["interactive"] as? Bool == false)
        #expect(afterDone["toolbarDisplay"] as? String == "none")
        #expect(afterDone["hudDisplay"] as? String == "none")

        // 6. Re-enabling interactive mode after Done restores BOTH toolbar and HUD cleanly, then clicking HUD toggle exits.
        _ = try await eval(ScreenLayerHostController.scriptForSetInteractive(true))
        let reopened = try #require(try await eval(inspectJS) as? [String: Any])
        #expect(reopened["interactive"] as? Bool == true)
        #expect(reopened["toolbarDisplay"] as? String == "flex")
        #expect(reopened["hudDisplay"] as? String == "flex")

        _ = try await eval("document.querySelector('[data-testid=\"interactive-toggle\"]').click();")
        let afterHudToggle = try #require(try await eval(inspectJS) as? [String: Any])
        #expect(afterHudToggle["interactive"] as? Bool == false)
        #expect(afterHudToggle["toolbarDisplay"] as? String == "none")
        #expect(afterHudToggle["hudDisplay"] as? String == "none")

        // 7. Re-enabling interactive mode then pressing Escape exits cleanly and hides toolbar + HUD.
        _ = try await eval(ScreenLayerHostController.scriptForSetInteractive(true))
        _ = try await eval("window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));")
        let afterEsc = try #require(try await eval(inspectJS) as? [String: Any])
        #expect(afterEsc["interactive"] as? Bool == false)
        #expect(afterEsc["toolbarDisplay"] as? String == "none")
        #expect(afterEsc["hudDisplay"] as? String == "none")

        // Verify Done, HUD toggle, and Escape all posted mode:interactive(false) back to Swift.
        let falseModeMessages = spy.messages.filter {
            ($0["type"] as? String) == "mode:interactive"
                && (($0["payload"] as? [String: Any])?["interactive"] as? Bool) == false
        }
        #expect(falseModeMessages.count >= 3)
    }

    @MainActor
    @Test func webSocketStateAndMarkOperationsKeepChromeHiddenAtRest() async throws {
        let htmlURL = try #require(ScreenLayerHostController.bundledFallbackURL())
        let wsURL = try #require(URL(string: "\(htmlURL.absoluteString)?ws=ws://mock.local/ws"))

        final class NavSpy: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
            var onFinish: (() -> Void)?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                onFinish?()
                onFinish = nil
            }
            func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {}
        }

        let spy = NavSpy()
        let config = WKWebViewConfiguration()
        config.userContentController.add(spy, name: ScreenLayerHostController.messageHandlerName)
        let mockWsBoot = """
        window.__xdiveInitialInteractive = false;
        window.__mockSockets = [];
        window.WebSocket = function(url) {
          this.url = url;
          this.readyState = 1;
          this._listeners = {};
          this.addEventListener = function(type, fn) {
            (this._listeners[type] = this._listeners[type] || []).push(fn);
          };
          this.send = function() {};
          this.close = function() {};
          this._deliver = function(obj) {
            var data = JSON.stringify(obj);
            (this._listeners.message || []).forEach(function(fn) { fn({ data: data }); });
          };
          window.__mockSockets.push(this);
        };
        window.WebSocket.OPEN = 1;
        """
        config.userContentController.addUserScript(
            WKUserScript(source: mockWsBoot, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        webView.navigationDelegate = spy
        defer {
            config.userContentController.removeScriptMessageHandler(forName: ScreenLayerHostController.messageHandlerName)
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            spy.onFinish = { cont.resume() }
            webView.loadFileURL(wsURL, allowingReadAccessTo: htmlURL.deletingLastPathComponent())
        }

        func eval(_ js: String) async throws -> Any? {
            try await withCheckedThrowingContinuation { cont in
                webView.evaluateJavaScript(js) { value, error in
                    if let error { cont.resume(throwing: error) }
                    else { cont.resume(returning: value) }
                }
            }
        }

        let inspectJS = """
        (function() {
          var tb = document.querySelector('[data-testid="mark-toolbar"]');
          var hud = document.querySelector('[data-testid="stacked-layers-hud"]');
          var svg = document.querySelector('[data-testid="addressed-marks-svg"]');
          return {
            socketCount: window.__mockSockets.length,
            interactive: window.xdiveLayerBridge.getInteractive(),
            toolbarDisplay: getComputedStyle(tb).display,
            hudDisplay: getComputedStyle(hud).display,
            toolbarChildCount: tb.children.length,
            hudChildCount: hud.children.length,
            markGroupCount: svg.querySelectorAll('g[data-mark-ref]').length,
            markText: Array.from(svg.querySelectorAll('g[data-mark-ref] text')).map(function(t){return t.textContent;}).join('|')
          };
        })()
        """

        // 1. Initial screen_layer_bridge WS "state" message (even if contaminated with interactive/toolbarVisible flags)
        //    must keep overlay click-through with both toolbar and HUD 100% hidden.
        _ = try await eval("""
        window.__mockSockets[0]._deliver({
          type: 'state',
          state: {
            interactive: true,
            toolbarVisible: true,
            layersHudOpen: true,
            operations: [],
            items: [],
            layers: [{ path: '/workspace/default', name: 'Default', made_by: 'actor:human', visible: true, opacity: 1 }],
            activeLayerPath: '/workspace/default'
          }
        });
        """)
        let afterState = try #require(try await eval(inspectJS) as? [String: Any])
        #expect(afterState["socketCount"] as? Int == 1)
        #expect(afterState["interactive"] as? Bool == false)
        #expect(afterState["toolbarDisplay"] as? String == "none")
        #expect(afterState["hudDisplay"] as? String == "none")
        #expect(afterState["toolbarChildCount"] as? Int == 0)
        #expect(afterState["hudChildCount"] as? Int == 0)

        // 2. AI sends WS mark:operation (circle, arrow, text) -> marks render visibly while staying click-through with hidden chrome.
        _ = try await eval("""
        var ws = window.__mockSockets[0];
        ws._deliver({ type: 'mark:operation', operation: { id: 'ws-c1', kind: 'circle', center: [300, 300], radius: 48, made_by: 'agent:xdive' } });
        ws._deliver({ type: 'mark:operation', operation: { id: 'ws-a1', kind: 'arrow', points: [[100, 100], [260, 220]], made_by: 'agent:xdive' } });
        ws._deliver({ type: 'mark:operation', operation: { id: 'ws-t1', kind: 'text', points: [[120, 180]], text: 'WS Mark', made_by: 'agent:xdive' } });
        """)
        let afterMarks = try #require(try await eval(inspectJS) as? [String: Any])
        #expect(afterMarks["interactive"] as? Bool == false)
        #expect(afterMarks["toolbarDisplay"] as? String == "none")
        #expect(afterMarks["hudDisplay"] as? String == "none")
        #expect(afterMarks["markGroupCount"] as? Int == 3)
        #expect(afterMarks["markText"] as? String == "WS Mark")

        // 3. AI sends WS mark:operation clear -> clears all marks while staying click-through with hidden chrome.
        _ = try await eval("""
        window.__mockSockets[0]._deliver({ type: 'mark:operation', operation: { id: 'ws-clear', kind: 'clear', made_by: 'agent:xdive' } });
        """)
        let afterClear = try #require(try await eval(inspectJS) as? [String: Any])
        #expect(afterClear["interactive"] as? Bool == false)
        #expect(afterClear["toolbarDisplay"] as? String == "none")
        #expect(afterClear["hudDisplay"] as? String == "none")
        #expect(afterClear["markGroupCount"] as? Int == 0)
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

    @Test func localizedMarkOperationSubtractsVirtualDisplayOriginForVisibleRendering() throws {
        let virtualDisplay = DisplayGeometry(id: 99, x: -1280, y: -40, widthPt: 1280, heightPt: 800, scale: 1)
        let mapping = Mapping(shotW: 1280, shotH: 800, display: virtualDisplay)

        // Circle at (300, 240) on the virtual display -> global (-979.5, 200.5) -> localized back to (300.5, 240.5)
        let circleOp = ScreenLayerOp(kind: "circle", nums: [300, 240, 50], id: "vc1")
            .bridgeOperationPayload(mapping: mapping)
        let expectedCenter = mapping.toGlobal(300, 240)
        let localizedCircle = ScreenLayerHostController.localizedMarkOperation(circleOp, for: virtualDisplay)
        let center = try #require(localizedCircle["center"] as? [Double])
        #expect(abs(center[0] - (expectedCenter.x - virtualDisplay.x)) < 0.01)
        #expect(abs(center[1] - (expectedCenter.y - virtualDisplay.y)) < 0.01)
        #expect(center[0] > 0 && center[0] < virtualDisplay.widthPt)
        let circlePts = try #require(localizedCircle["points"] as? [[Double]])
        #expect(abs(circlePts[0][0] - (expectedCenter.x - 50.0 - virtualDisplay.x)) < 0.01)
        #expect(abs(circlePts[0][1] - (expectedCenter.y - 50.0 - virtualDisplay.y)) < 0.01)

        // Arrow across virtual display -> localized inside [0..1280, 0..800]
        let arrowOp = ScreenLayerOp(kind: "arrow", nums: [100, 120, 420, 360], id: "va1")
            .bridgeOperationPayload(mapping: mapping)
        let arrowStart = mapping.toGlobal(100, 120)
        let arrowEnd = mapping.toGlobal(420, 360)
        let localizedArrow = ScreenLayerHostController.localizedMarkOperation(arrowOp, for: virtualDisplay)
        let arrowPts = try #require(localizedArrow["points"] as? [[Double]])
        #expect(abs(arrowPts[0][0] - (arrowStart.x - virtualDisplay.x)) < 0.01)
        #expect(abs(arrowPts[0][1] - (arrowStart.y - virtualDisplay.y)) < 0.01)
        #expect(abs(arrowPts[1][0] - (arrowEnd.x - virtualDisplay.x)) < 0.01)
        #expect(abs(arrowPts[1][1] - (arrowEnd.y - virtualDisplay.y)) < 0.01)

        // Display 1 at (0, 0) preserves raw global coords (outside Display 1 viewport)
        let mainDisplay = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)
        let onMain = ScreenLayerHostController.localizedMarkOperation(arrowOp, for: mainDisplay)
        let mainPts = try #require(onMain["points"] as? [[Double]])
        #expect(abs(mainPts[0][0] - arrowStart.x) < 0.01)
        #expect(mainPts[0][0] < 0)
    }

    @Test func operationTargetsDisplayScopesVirtualDisplayMarksAwayFromDisplay1() throws {
        let mainDisplay = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1728, heightPt: 1117, scale: 2)
        let virtualDisplay = DisplayGeometry(id: 27, x: -1920, y: 0, widthPt: 1920, heightPt: 1080, scale: 1)
        let vdMapping = Mapping(shotW: 1920, shotH: 1080, display: virtualDisplay)

        // Spatial marks on VD at x = -1920 (`circle`, `arrow`, `point`) target ONLY VD and NEVER Display 1
        let vdCircle = ScreenLayerOp(kind: "circle", nums: [640, 360, 120], id: "c-vd")
            .bridgeOperationPayload(mapping: vdMapping)
        let vdArrow = ScreenLayerOp(kind: "arrow", nums: [300, 240, 600, 340], id: "a-vd")
            .bridgeOperationPayload(mapping: vdMapping)
        let vdPoint = ScreenLayerOp(kind: "point", nums: [640, 360], text: "LIVE XDIVE POINTER", id: "p-vd")
            .bridgeOperationPayload(mapping: vdMapping)

        for op in [vdCircle, vdArrow, vdPoint] {
            #expect(ScreenLayerHostController.operationTargetsDisplay(op, display: virtualDisplay))
            #expect(!ScreenLayerHostController.operationTargetsDisplay(op, display: mainDisplay))
            let localized = ScreenLayerHostController.localizedMarkOperation(op, for: virtualDisplay)
            let pts = try #require(localized["points"] as? [[Double]])
            #expect(pts[0][0] >= 0 && pts[0][0] < virtualDisplay.widthPt)
            #expect(pts[0][1] >= 0 && pts[0][1] < virtualDisplay.heightPt)
        }

        // Explicit display_id strictly routes only to that display
        var scoped = vdPoint
        scoped["display_id"] = virtualDisplay.id
        #expect(ScreenLayerHostController.operationTargetsDisplay(scoped, display: virtualDisplay))
        #expect(!ScreenLayerHostController.operationTargetsDisplay(scoped, display: mainDisplay))

        // Non-spatial global clear targets all displays
        let clearOp: [String: Any] = ["op": "clear", "kind": "clear", "made_by": "agent:xdive"]
        #expect(ScreenLayerHostController.operationTargetsDisplay(clearOp, display: mainDisplay))
        #expect(ScreenLayerHostController.operationTargetsDisplay(clearOp, display: virtualDisplay))
    }

    @Test func urlWithDisplayIDAppendsAndReplacesDisplayAndVirtualParamsCleanly() {
        let base = URL(string: "http://127.0.0.1:8765/")!
        let virtualScoped = ScreenLayerHostController.urlWithDisplayID(base, displayID: 77, isVirtual: true)
        #expect(virtualScoped.absoluteString == "http://127.0.0.1:8765/?display_id=77&is_virtual=true")

        let mainScoped = ScreenLayerHostController.urlWithDisplayID(virtualScoped, displayID: 1, isVirtual: false)
        #expect(mainScoped.absoluteString == "http://127.0.0.1:8765/?display_id=1&is_virtual=false")

        let mainDisplay = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1728, heightPt: 1117, scale: 2)
        let virtualDisplay = DisplayGeometry(id: 27, x: -1920, y: 0, widthPt: 1920, heightPt: 1080, scale: 1)
        #expect(!ScreenLayerHostController.isVirtualDisplay(mainDisplay, mainDisplayID: 1))
        #expect(ScreenLayerHostController.isVirtualDisplay(virtualDisplay, mainDisplayID: 1))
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
