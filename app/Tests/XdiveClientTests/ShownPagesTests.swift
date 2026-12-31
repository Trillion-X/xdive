import AppKit
import Network
import Testing
import WebKit
@testable import XdiveClient

@MainActor @Suite(.serialized) struct ShownPagesTests {
    @Test func staysOnItsScreen() {
        let screen = CGRect(x: -1200, y: 100, width: 1200, height: 750)
        let frame = ShownPages.frame(CGRect(x: -450, y: 70, width: 400, height: 300), mainHeight: 900, visible: screen)
        #expect(frame == CGRect(x: -450, y: 530, width: 400, height: 300))
        #expect(ShownPages.frame(CGRect(x: -1400, y: -20, width: 1400, height: 900), mainHeight: 900, visible: screen) == screen)
    }

    @Test func onlyPagesOpenHere() throws {
        for address in ["http://127.0.0.1:9911/shown/a", "https://example.org/", "http://localhost:8000", "http://127.0.0.1:3000/"] {
            let url = try #require(URL(string: address))
            #expect(ShownPages.allows(url, port: 9911))
        }
        for address in ["file:///a", "http://example.org", "http://localhost:9911/shown/a", "http://127.0.0.1:9911/api",
                        "http://127.0.0.1:9911/shown/../api", "javascript:alert(1)", "http://127.0.0.1:9911/shown/%2e%2e/api"] {
            let url = try #require(URL(string: address))
            #expect(!ShownPages.allows(url, port: 9911))
        }
    }

    @Test func aLinkYouPressOpensInYourBrowserAndThePageStays() throws {
        let page = try #require(URL(string: "http://127.0.0.1:9911/shown/a"))
        func way(_ address: String, inside: Bool = false, pressed: Bool = true, from: URL? = nil) throws -> ShownPages.Way {
            ShownPages.way(try #require(URL(string: address)), from: from ?? page, isInside: inside, isPressed: pressed, port: 9911)
        }
        for address in ["https://example.org/a", "http://example.org", "mailto:a@example.org", "http://127.0.0.1:3000/"] {
            #expect(try way(address) == .browser)
        }
        #expect(try way("http://127.0.0.1:9911/shown/a#menu") == .here)
        #expect(try way("https://example.org/b", from: URL(string: "https://example.org/a")) == .here)
        #expect(try way("https://example.org/pay", pressed: false) == .here)
        for address in ["about:srcdoc", "blob:http://127.0.0.1:9911/1", "data:text/html,a"] {
            #expect(try way(address, inside: true, pressed: false) == .here)
            #expect(try way(address) == .nowhere)
        }
        for address in ["file:///a", "javascript:alert(1)", "http://127.0.0.1:9911/api"] { #expect(try way(address) == .nowhere) }
    }

    @Test func theNextVersionKeepsTheWindowUntilItGoesOrYouCloseIt() throws {
        _ = NSApplication.shared
        let ctrl = ScreenLayerHostController()
        ctrl.opensWindows = false
        ctrl.pages.busy = { false }
        var item: [String: Any] = ["id": "page:1", "url": "http://127.0.0.1:9/shown/a", "title": "Test", "source": "a.html",
                                   "made_by": "agent:test", "version": 1, "isNew": true,
                                   "x": 70, "y": 80, "width": 500, "height": 300]
        item["sheet"] = ["lines": "", "first": NSNull()] as [String: Any]
        func there() { ctrl.handleScriptMessage(body: ["type": "page:there", "payload": item]) }
        there()
        let window = try #require(ctrl.pages.windows["page:1"])
        defer { window.close() }
        #expect(!window.isVisible && window.styleMask.contains(.fullSizeContentView))
        let web = try #require(window.contentView?.subviews.compactMap { $0 as? WKWebView }.first)
        #expect(!web.configuration.websiteDataStore.isPersistent && web.configuration.userContentController.userScripts.isEmpty)
        #expect(window.contentView?.subviews.compactMap { $0 as? WKWebView }.count == 2)
        let frame = window.frame
        item["version"] = 2
        item["x"] = 100
        there()
        #expect(ctrl.pages.windows["page:1"] === window && window.frame == frame)
        // Your sheet is still on it: the newer one came in below.
        #expect(window.contentView?.subviews.compactMap { $0 as? WKWebView }.count == 2)
        ctrl.handleScriptMessage(body: ["type": "page:gone", "payload": ["id": "page:1"]])
        #expect(ctrl.pages.windows.isEmpty && ctrl.pendingScripts.isEmpty)
        there()
        let again = try #require(ctrl.pages.windows["page:1"])
        again.close()
        #expect(ctrl.pages.windows.isEmpty && ctrl.pendingScripts.last?.contains("removeItem") == true)
    }

    private static let nobody = URL(string: "http://127.0.0.1:9/shown/b")!

    private func answer(_ version: Int = 1, isNew: Bool = true, at url: URL = nobody) -> [String: Any] {
        ["id": "page:2", "url": url.absoluteString, "title": "Test", "source": "b\(version).html",
         "version": version, "isNew": isNew, "x": 40, "y": 70, "width": 500, "height": 300,
         "sheet": version == 1 && isNew ? ["lines": "", "first": NSNull()] as [String: Any] : NSNull()]
    }

    private func settles(_ isDone: () -> Bool) async {
        for _ in 0..<800 where !isDone() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func page(in window: NSWindow) throws -> WKWebView {
        try #require(window.contentView?.subviews.compactMap { $0 as? WKWebView }.first)
    }

    @Test func aPressElsewhereLeavesThePageSmallAndItsContentsFullSize() throws {
        _ = NSApplication.shared
        let ctrl = ScreenLayerHostController()
        ctrl.opensWindows = false
        ctrl.pages.busy = { true }
        ctrl.handleScriptMessage(body: ["type": "page:there", "payload": answer()])
        let window = try #require(ctrl.pages.windows["page:2"])
        defer { window.close() }
        let screen = try #require(Displays.screen(for: CGMainDisplayID()))
        let frame = window.frame
        #expect(!window.isVisible && frame.width == 300 && frame.height == 180)
        #expect(abs(frame.maxX - screen.visibleFrame.maxX + 20) < 1 && abs(frame.minY - screen.visibleFrame.minY - 20) < 1)
        let views = try #require(window.contentView).subviews.compactMap { $0 as? WKWebView }
        #expect(views.count == 2 && views.allSatisfy { abs($0.frame.width - 500) < 1 && abs($0.frame.height - 300) < 1 })
        #expect(views.first?.alphaValue == 0)
        #expect(ctrl.pendingScripts.isEmpty)
    }

    @Test func aPageThatComesWhileYouDrawLeavesYouThePen() async throws {
        _ = NSApplication.shared
        let ctrl = ScreenLayerHostController(), server = await SlowService(answersAfter: 0)
        ctrl.opensWindows = false
        ctrl.setInteractive(true)
        defer { ctrl.setInteractive(false); server.stop() }
        ctrl.isPressed = { true }
        ctrl.handleScriptMessage(body: ["type": "page:there", "payload": answer(at: server.url)])
        let window = try #require(ctrl.pages.windows["page:2"])
        defer { window.close() }
        await settles { !window.ignoresMouseEvents }
        #expect(window.alphaValue == 1 && ctrl.isInteractive)
    }

    @Test func yourDrawingStaysUntilTheServerOfThePageIsUp() async throws {
        _ = NSApplication.shared
        let ctrl = ScreenLayerHostController(), first = await SlowService(answersAfter: 0)
        ctrl.opensWindows = false
        ctrl.pages.busy = { false }
        let url = first.url, port = try #require(url.port.flatMap { NWEndpoint.Port(rawValue: UInt16($0)) })
        first.stop()
        ctrl.handleScriptMessage(body: ["type": "page:there", "payload": answer(at: url)])
        let window = try #require(ctrl.pages.windows["page:2"])
        defer { window.close() }
        func said(_ version: Int) -> Int { ctrl.pendingScripts.count { $0.contains("stands(\"page:2\",\(version))") } }
        await settles { said(0) == 1 }
        #expect(window.alphaValue == 0 && window.ignoresMouseEvents && said(1) == 0, "nothing stands there, so you keep your drawing")
        func thereAgain() { ctrl.handleScriptMessage(body: ["type": "page:there", "payload": answer(isNew: false, at: url)]) }
        thereAgain()
        #expect(said(0) == 2, "a layer that was made anew hears it too")
        let server = await SlowService(port: port, answersAfter: 0)
        defer { server.stop() }
        await settles { said(1) == 1 && !window.ignoresMouseEvents }
        #expect(window.alphaValue == 1 && said(1) == 1)
        thereAgain()
        #expect(said(1) == 2)
    }

    @Test func aStepBackBringsTheOlderPageAndABrokenOneComesBack() async throws {
        _ = NSApplication.shared
        let ctrl = ScreenLayerHostController(), server = await SlowService(answersAfter: 0)
        ctrl.opensWindows = false
        ctrl.pages.busy = { false }
        defer { server.stop() }
        func says(_ version: Int, isNew: Bool) async {
            let url = server.url.appending(path: "\(version)")
            ctrl.handleScriptMessage(body: ["type": "page:there", "payload": answer(version, isNew: isNew, at: url)])
            await settles { ctrl.pendingScripts.last?.contains("stands(\"page:2\",\(version))") == true }
        }
        await says(2, isNew: true)
        let window = try #require(ctrl.pages.windows["page:2"])
        defer { window.close() }
        let web = try page(in: window)
        #expect(web.url?.lastPathComponent == "2" && window.alphaValue == 1)
        await says(1, isNew: false)
        #expect(web.url?.lastPathComponent == "1" && ctrl.pendingScripts.count == 2 && ctrl.pages.windows["page:2"] === window)
        _ = try await web.evaluateJavaScript("window.isOld = true")
        web.navigationDelegate?.webViewWebContentProcessDidTerminate?(web)
        var isOld = true
        for _ in 0..<500 where isOld {
            try await Task.sleep(for: .milliseconds(10))
            isOld = try await web.evaluateJavaScript("window.isOld === true || document.readyState !== 'complete'") as? Bool ?? true
        }
        #expect(!isOld && window.alphaValue == 1)
    }

    @Test func theSheetSpeaksToThePageThenLetsItTakeThePresses() async throws {
        _ = NSApplication.shared
        let ctrl = ScreenLayerHostController()
        let server = await SlowService(answersAfter: 0, page: "<script>window.share = -1; addEventListener('message', e => window.share = e.data.open)</script>")
        ctrl.opensWindows = false
        ctrl.pages.busy = { true }
        ctrl.pages.sheetSeconds = 60 // a slow computer needs longer than you would wait
        ctrl.isPressed = { false }
        ctrl.setInteractive(true)
        defer { ctrl.setInteractive(false); server.stop() }
        ctrl.handleScriptMessage(body: ["type": "page:there", "payload": ["id": "broken", "isNew": true]])
        #expect(ctrl.isInteractive && ctrl.pages.windows.isEmpty)
        ctrl.handleScriptMessage(body: ["type": "page:there", "payload": answer(at: server.url)])
        let window = try #require(ctrl.pages.windows["page:2"])
        defer { window.close() }
        #expect(ctrl.isInteractive && window.alphaValue == 0, "you keep your drawing until the page stands there")
        await settles { !ctrl.isInteractive }
        #expect(!ctrl.isInteractive && window.alphaValue == 1 && !window.isVisible && window.frame.width == 500)
        #expect(window.level == .normal, "never over a question of xDive's")
        #expect(window.ignoresMouseEvents, "a press on its way still reaches what stood here")
        await settles { !window.ignoresMouseEvents }
        #expect(!window.ignoresMouseEvents)
        let views = try #require(window.contentView).subviews.compactMap { $0 as? WKWebView }
        try #require(views.count == 2)
        let page = views[0], sheet = views[1]
        #expect(sheet.configuration.mediaTypesRequiringUserActionForPlayback.isEmpty)
        #expect(page.configuration.userContentController.userScripts.isEmpty)
        _ = try await sheet.evaluateJavaScript("window.xdiveSheet.setLoudness = v => { window.heard = v }; 0")
        for level in [0.35, 0, 0.58] {
            ctrl.setLoudness(level)
            let heard = try await sheet.evaluateJavaScript("window.heard") as? Double
            #expect(heard == level)
        }
        func receives(_ value: Double) async -> Bool {
            for _ in 0..<200 {
                if let seen = try? await page.evaluateJavaScript("window.share") as? Double, seen == value { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return false
        }
        #expect(await receives(0))
        for _ in 0..<200 where page.alphaValue == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        try #require(sheet.superview != nil && !sheet.isHidden && page.alphaValue == 1)
        _ = try await sheet.evaluateJavaScript("window.webkit.messageHandlers.xdiveSheet.postMessage({open:0.42});0")
        #expect(await receives(0.42))
        _ = try await sheet.evaluateJavaScript("window.webkit.messageHandlers.xdiveSheet.postMessage({open:1});0")
        #expect(await receives(1))
        #expect(sheet.isHidden && !window.isVisible)
        let again = try #require(window.contentView?.subviews.compactMap { $0 as? NSButton }.first)
        _ = again.sendAction(try #require(again.action), to: again.target)
        #expect(await receives(0))
        #expect(!sheet.isHidden && !window.isVisible)
    }
}
