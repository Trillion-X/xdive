import AppKit
import Foundation
import WebKit
import XdiveCore

/// Transparent, borderless, non-activating `NSPanel` per display hosting the canonical Screen Layer `WKWebView`.
/// Click-through at rest (`ignoresMouseEvents = true`); switches to interactive only when explicitly toggled
/// (`⌘⇧D`, Settings > Layers button, or menu-bar item). Never activates xdive or steals focus from desktop apps.
public final class ScreenLayerPanel: NSPanel {
    public static let restingLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
    public static let interactiveLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
    /// Visually invisible micro-alpha hit-test surface so macOS WindowServer delivers 100% of clicks and drags
    /// across transparent canvas pixels to WKWebView while interactive (alpha 0.0 passes mouse events through).
    public static let interactiveBackingColor = NSColor.black.withAlphaComponent(0.004)

    public let display: DisplayGeometry
    public var allowKeyFocus = false
    public var onEscape: (() -> Void)?

    public init(display d: DisplayGeometry, mainHeight: Double) {
        self.display = d
        let frame = OverlayGeometry.appKitFrame(of: d, mainHeight: mainHeight)
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = Self.restingLevel
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovable = false
        sharingType = .readOnly
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        setFrame(frame, display: false)
    }

    public func applyInteractiveMode(_ interactive: Bool) {
        if interactive {
            backgroundColor = Self.interactiveBackingColor
            level = Self.interactiveLevel
            ignoresMouseEvents = false
            allowKeyFocus = true
            becomesKeyOnlyIfNeeded = false
        } else {
            backgroundColor = .clear
            level = Self.restingLevel
            ignoresMouseEvents = true
            allowKeyFocus = false
            becomesKeyOnlyIfNeeded = true
        }
    }

    public override var canBecomeKey: Bool { allowKeyFocus }
    public override var canBecomeMain: Bool { false }

    public override var ignoresMouseEvents: Bool {
        didSet { OwnWindows.set(windowNumber, ignoresMouseEvents: ignoresMouseEvents) }
    }

    public override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

/// Transparent `WKWebView` subclass that accepts the very first click even before its hosting panel is key,
/// preventing double-click friction on multi-display canvases and floating toolbars.
final class ScreenLayerWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

/// Weak wrapper avoiding a retain cycle between `WKUserContentController` and `ScreenLayerHostController`.
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: ScreenLayerHostController?

    init(delegate: ScreenLayerHostController) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.handleScriptMessage(name: message.name, body: message.body, from: message.webView)
    }
}

/// Owns the per-display transparent `WKWebView` Screen-Layer panels hosting the canonical
/// `screen-layer-host` (`addressed-marks` + `graph-canvas` + `keep-a-space-board` + `show-any-file-as-itself`
/// + `tools/screens` + `build-a-screen-from-patches` + `screen-look`).
public final class ScreenLayerHostController: NSObject, WKNavigationDelegate {
    /// Posted whenever panels are created/rebuilt or model-capture visibility changes (observed by `Capture.swift`).
    public static let windowsChanged = Notification.Name("XdiveScreenLayerWindowsChanged")
    /// Posted by Settings > Layers ("Drawing tools ⌘⇧D") or other UI surfaces to toggle interactive mode.
    public static let toggleDrawingToolsNotification = Notification.Name("xdive.toggleDrawingTools")
    /// Default live screen-layer daemon URL serving WebSocket `/ws` + REST `/api/*`.
    public static let defaultDaemonURL = URL(string: "http://127.0.0.1:8765/")!
    /// Message handler name registered on `window.webkit.messageHandlers`.
    public static let messageHandlerName = "xdiveLayer"

    struct HostedPanel {
        let panel: ScreenLayerPanel
        let webView: WKWebView
        var ready: Bool = false
        var loadedLiveDaemon: Bool = false
    }

    private var hosts: [HostedPanel] = []
    private var displays: [DisplayGeometry] = []
    private var toggleObserver: NSObjectProtocol?
    private var escapeMonitor: Any?
    private var pendingScripts: [String] = []
    private var lastAppliedTheme: [String: Any]?

    /// True when the Screen Layer is accepting mouse/keyboard input for drawing, panning, zooming,
    /// managing layers, and interacting with placed items & A2UI widgets. False at rest (100% click-through).
    public private(set) var isInteractive: Bool = false
    /// True when the user paused on-screen marks in Settings.
    public private(set) var isPaused: Bool = false
    /// Frames sent to the model include the Screen Layer (default on; Private mode always excludes it).
    public private(set) var visibleToModel: Bool = true
    /// Latest placed items synced from the brain (`placed.updated`).
    public private(set) var currentPlacedItems: [PlacedItem] = []

    /// Legacy draw-event feedback callback for `ClientSession` (cleared / paused / resumed).
    public var onEvent: ((DrawEvent) -> Void)?
    /// Live JS → Swift bridge callback for `mark:*`, `item:*`, `screen:*`, `layer:*`, `camera:*`, `mode:*` events.
    public var onBridgeEvent: ((_ type: String, _ payload: [String: Any]) -> Void)?
    /// Called whenever interactive mode flips (`true` = drawing/editing, `false` = click-through).
    public var onInteractiveChanged: ((Bool) -> Void)?

    public override init() {
        super.init()
        toggleObserver = NotificationCenter.default.addObserver(
            forName: Self.toggleDrawingToolsNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.toggleInteractive()
        }
    }

    deinit {
        if let toggleObserver {
            NotificationCenter.default.removeObserver(toggleObserver)
        }
        removeEscapeMonitor()
    }

    // MARK: - Asset & Daemon URL Resolution

    /// Local compiled `screen-layer-host.html` bundled in `XdiveClient` (`Bundle.module`) for instant offline fallback.
    public static func bundledFallbackURL(bundle: Bundle? = nil) -> URL? {
        let target = bundle ?? .module
        if let url = target.url(forResource: "screen-layer-host", withExtension: "html", subdirectory: "ScreenLayer") {
            return url
        }
        return target.url(forResource: "screen-layer-host", withExtension: "html")
    }

    /// Local compiled `coordinator-desk.html` bundled in `XdiveClient` (`Bundle.module`) for instant offline fallback.
    public static func bundledDeskFallbackURL(bundle: Bundle? = nil) -> URL? {
        let target = bundle ?? .module
        if let url = target.url(forResource: "coordinator-desk", withExtension: "html", subdirectory: "ScreenLayer") {
            return url
        }
        return target.url(forResource: "coordinator-desk", withExtension: "html")
    }

    /// Resolves the live Coordinator Desk URL (`http://127.0.0.1:8765/desk` by default).
    public static func deskURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let base = daemonURL(home: home, environment: environment)
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return URL(string: "http://127.0.0.1:8765/desk")!
        }
        comps.path = "/desk"
        comps.query = nil
        comps.fragment = nil
        return comps.url ?? URL(string: "http://127.0.0.1:8765/desk")!
    }

    /// Resolves the live screen-layer daemon URL from `XDIVE_SCREEN_LAYER_URL`, `~/.xdive/screen-layer-url`,
    /// or default `http://127.0.0.1:8766/`.
    public static func daemonURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let raw = environment["XDIVE_SCREEN_LAYER_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = validatedHTTPURL(raw) {
            return parsed
        }
        let file = home.appendingPathComponent(".xdive/screen-layer-url")
        if let raw = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = validatedHTTPURL(raw) {
            return parsed
        }
        return defaultDaemonURL
    }

    private static func validatedHTTPURL(_ raw: String) -> URL? {
        guard !raw.isEmpty,
              let comps = URLComponents(string: raw),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host, !host.isEmpty,
              let url = comps.url else {
            return nil
        }
        return url
    }

    // MARK: - Window Management & Capture Filter Visibility

    public var windowNumbers: [UInt32] {
        hosts.map { UInt32($0.panel.windowNumber) }
    }

    public var panelCount: Int { hosts.count }
    internal var hostedPanels: [ScreenLayerPanel] { hosts.map(\.panel) }
    internal var hostedWebViews: [WKWebView] { hosts.map(\.webView) }

    public func setVisibleToModel(_ on: Bool) {
        visibleToModel = on
        // Keep sharingType = .readOnly so users can ALWAYS screenshot/record their layers (Cmd+Shift+4).
        // AI model capture visibility is strictly enforced by ScreenCaptureKit's SCContentFilter (OwnWindows).
        for host in hosts {
            host.panel.sharingType = .readOnly
        }
        publishWindows()
    }

    func publishWindows() {
        OwnWindows.setDrawWindows(windowNumbers, visible: visibleToModel)
        NotificationCenter.default.post(name: Self.windowsChanged, object: nil)
    }

    public func show() {
        rebuild()
    }

    public func hide() {
        removeEscapeMonitor()
        for host in hosts {
            host.panel.orderOut(nil)
        }
        OwnWindows.setTakingClicks([], source: "screen-layer")
    }

    public func rebuild() {
        for host in hosts {
            host.webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
            host.panel.orderOut(nil)
            OwnWindows.set(host.panel.windowNumber, ignoresMouseEvents: false)
        }
        hosts = []
        displays = Displays.all()
        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        let targetDaemon = Self.daemonURL()
        let fallback = Self.bundledFallbackURL()

        let pointerAppKit = NSEvent.mouseLocation
        hosts = displays.map { display in
            let panel = ScreenLayerPanel(display: display, mainHeight: mainH)
            panel.sharingType = .readOnly
            panel.applyInteractiveMode(isInteractive)
            panel.onEscape = { [weak self] in self?.setInteractive(false) }

            let webView = makeTransparentWebView(frame: CGRect(origin: .zero, size: panel.frame.size))
            webView.autoresizingMask = [.width, .height]
            panel.contentView = webView
            panel.orderFrontRegardless()
            OwnWindows.set(panel.windowNumber, ignoresMouseEvents: panel.ignoresMouseEvents)

            return HostedPanel(panel: panel, webView: webView, ready: false, loadedLiveDaemon: false)
        }
        if isInteractive, let keyHost = hosts.first(where: { $0.panel.frame.contains(pointerAppKit) }) ?? hosts.first {
            keyHost.panel.makeKey()
            keyHost.panel.makeFirstResponder(keyHost.webView)
        }

        // Load bundled local fallback immediately so zero latency occurs, then upgrade to live daemon if reachable.
        if let fallback {
            for host in hosts {
                host.webView.loadFileURL(fallback, allowingReadAccessTo: fallback.deletingLastPathComponent())
            }
        }
        probeAndUpgradeToLiveDaemon(targetDaemon)
        publishWindows()
    }

    /// Probes the live screen-layer daemon (250ms timeout) and switches WebViews to it when reachable
    /// so `/ws` + `/api/*` sync in real time with `AddressedMarksStore` and `SpaceBoardStore`.
    public func loadLiveDaemonIfReachable(_ url: URL? = nil) {
        probeAndUpgradeToLiveDaemon(url ?? Self.daemonURL())
    }

    private func probeAndUpgradeToLiveDaemon(_ url: URL) {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 0.35
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.35
        cfg.timeoutIntervalForResource = 0.5
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        let task = session.dataTask(with: req) { [weak self] _, response, error in
            defer { session.finishTasksAndInvalidate() }
            guard error == nil, let http = response as? HTTPURLResponse, (200..<500).contains(http.statusCode) else {
                return
            }
            DispatchQueue.main.async {
                guard let self else { return }
                for idx in self.hosts.indices where !self.hosts[idx].loadedLiveDaemon {
                    self.hosts[idx].loadedLiveDaemon = true
                    self.hosts[idx].ready = false
                    self.hosts[idx].webView.load(URLRequest(url: url))
                }
            }
        }
        task.resume()
    }

    private func makeTransparentWebView(frame: CGRect) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(WeakScriptMessageHandler(delegate: self), name: Self.messageHandlerName)
        let bootScriptSource = "window.__xdiveInitialInteractive = \(isInteractive ? "true" : "false");"
        config.userContentController.addUserScript(
            WKUserScript(source: bootScriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        let scriptSource = """
        (function() {
          try {
            document.documentElement.style.background = 'transparent';
            document.body.style.background = 'transparent';
            window.addEventListener('keydown', function(e) {
              if (e.key !== 'Escape') return;
              var t = e.target;
              var editing = t && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA' || t.isContentEditable);
              if (!editing && window.xdiveLayerBridge && window.xdiveLayerBridge.getInteractive()) {
                e.preventDefault();
                window.xdiveLayerBridge.setInteractive(false);
              }
            }, true);
          } catch (_) {}
        })();
        """
        config.userContentController.addUserScript(
            WKUserScript(source: scriptSource, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        let webView = ScreenLayerWebView(frame: frame, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        webView.wantsLayer = true
        webView.layer?.backgroundColor = NSColor.clear.cgColor
        webView.layer?.isOpaque = false
        webView.underPageBackgroundColor = .clear
        webView.navigationDelegate = self
        return webView
    }

    // MARK: - Interactive Mode (Click-Through ↔ Drawing/Editing)

    /// Toggles between click-through at rest (`false`) and live interactive mode (`true`).
    public func toggleInteractive() {
        setInteractive(!isInteractive)
    }

    /// Switches every display's Screen-Layer panel between click-through (`false`) and interactive (`true`)
    /// without ever activating the application or stealing focus from the user's active window.
    public func setInteractive(_ interactive: Bool, notifyWebView: Bool = true) {
        let changed = isInteractive != interactive
        isInteractive = interactive
        let pointerAppKit = NSEvent.mouseLocation
        let keyHost = hosts.first(where: { $0.panel.frame.contains(pointerAppKit) }) ?? hosts.first
        for host in hosts {
            host.panel.applyInteractiveMode(interactive)
            if interactive {
                host.panel.orderFrontRegardless()
                if host.panel === keyHost?.panel {
                    host.panel.makeKey()
                    host.panel.makeFirstResponder(host.webView)
                }
            } else {
                if host.panel.isKeyWindow {
                    host.panel.resignKey()
                }
                host.panel.orderBack(nil)
            }
        }
        if interactive {
            let rects = displays.map(OverlayGeometry.frame(of:))
            OwnWindows.setTakingClicks(rects, source: "screen-layer")
            installEscapeMonitor()
        } else {
            OwnWindows.setTakingClicks([], source: "screen-layer")
            removeEscapeMonitor()
        }
        if notifyWebView {
            evaluateInAll(Self.scriptForSetInteractive(interactive))
        }
        if changed {
            onInteractiveChanged?(interactive)
        }
    }

    private func installEscapeMonitor() {
        guard escapeMonitor == nil else { return }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isInteractive, event.keyCode == 53 else { return event }
            if let win = event.window, self.hosts.contains(where: { $0.panel === win }) {
                self.setInteractive(false)
                return nil
            }
            return event
        }
    }

    private func removeEscapeMonitor() {
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
    }

    // MARK: - Pause / Clear / Protocol Bridge Operations

    public func setPaused(_ on: Bool) {
        guard on != isPaused else { return }
        isPaused = on
        if on { clear(byUser: false) }
        onEvent?(DrawEvent(kind: on ? .paused : .resumed, byUser: true))
    }

    public func clear(byUser: Bool) {
        evaluateInAll(Self.scriptForClearMarks())
        if byUser {
            onEvent?(DrawEvent(kind: .cleared, byUser: true))
        }
    }

    public func pushMarkOperation(_ operation: [String: Any]) {
        guard !isPaused else { return }
        if let script = Self.scriptForPushOperation(operation) {
            evaluateInAll(script)
        }
    }

    public func applyScreenLayerOp(_ op: ScreenLayerOp, mapping: Mapping?, elementFrame: CGRect?) {
        guard !isPaused || op.kind == "erase" else { return }
        if op.kind == "answer" || op.kind == "card" {
            var item: [String: Any] = [
                "id": op.id ?? "item-\(UUID().uuidString.prefix(8).lowercased())",
                "kind": op.kind == "answer" ? "markdown" : "note",
                "layer_path": op.layer ?? "layer:default",
                "made_by": op.by ?? "agent:xdive",
                "data": ["markdown": op.text ?? "", "text": op.text ?? ""],
            ]
            if let f = elementFrame {
                item["x"] = Double(f.maxX + 14)
                item["y"] = Double(f.minY)
            } else if op.nums.count >= 2, let m = mapping {
                let g = m.toGlobal(op.nums[0], op.nums[1])
                item["x"] = g.x
                item["y"] = g.y
            }
            putItem(item)
            return
        }
        let payload = op.bridgeOperationPayload(mapping: mapping, elementFrame: elementFrame)
        pushMarkOperation(payload)
    }

    public func syncPlacedItems(_ items: [PlacedItem]) {
        currentPlacedItems = items
        if let script = Self.scriptForPlacedItems(items) {
            evaluateInAll(script)
        }
    }

    public func putItem(_ item: [String: Any]) {
        if let script = Self.scriptForPutItem(item) {
            evaluateInAll(script)
        }
    }

    public func removeItem(id: String) {
        if let script = Self.scriptForRemoveItem(id: id) {
            evaluateInAll(script)
        }
    }

    public func setLayers(_ layers: [[String: Any]]) {
        if let script = Self.scriptForSetLayers(layers) {
            evaluateInAll(script)
        }
    }

    public func setActiveLayer(_ path: String) {
        if let script = Self.scriptForSetActiveLayer(path) {
            evaluateInAll(script)
        }
    }

    public func toggleLayer(_ path: String) {
        if let script = Self.scriptForToggleLayer(path) {
            evaluateInAll(script)
        }
    }

    public func patchScreenItem(itemId: String, ops: [[String: Any]], actor: String? = nil, note: String? = nil) {
        if let script = Self.scriptForPatchScreen(itemId: itemId, ops: ops, actor: actor, note: note) {
            evaluateInAll(script)
        }
    }

    public func revertScreenItem(itemId: String, targetVersionId: String, actor: String? = nil) {
        if let script = Self.scriptForRevertScreen(itemId: itemId, targetVersionId: targetVersionId, actor: actor) {
            evaluateInAll(script)
        }
    }

    public func setTheme(_ theme: [String: Any]) {
        lastAppliedTheme = theme
        if let script = Self.scriptForSetTheme(theme) {
            evaluateInAll(script)
        }
    }

    // MARK: - JS Evaluation & Queueing

    private func evaluateInAll(_ script: String, excluding excludedWebView: WKWebView? = nil) {
        guard !hosts.isEmpty else {
            queueScript(script)
            return
        }
        var anyPending = false
        for host in hosts {
            if let excludedWebView, host.webView === excludedWebView {
                continue
            }
            if host.ready {
                host.webView.evaluateJavaScript(script, completionHandler: nil)
            } else {
                anyPending = true
            }
        }
        if anyPending {
            queueScript(script)
        }
    }

    private func queueScript(_ script: String) {
        pendingScripts.append(script)
        if pendingScripts.count > 128 {
            pendingScripts.removeFirst(pendingScripts.count - 128)
        }
    }

    // MARK: - WKNavigationDelegate

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let idx = hosts.firstIndex(where: { $0.webView === webView }) else { return }
        hosts[idx].ready = true
        // Synchronize initial click-through/interactive state (overrides screen-layer-host boot default).
        webView.evaluateJavaScript(Self.scriptForSetInteractive(isInteractive), completionHandler: nil)
        if let theme = lastAppliedTheme, let script = Self.scriptForSetTheme(theme) {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
        if !currentPlacedItems.isEmpty, let script = Self.scriptForPlacedItems(currentPlacedItems) {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
        for script in pendingScripts {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
        if hosts.allSatisfy(\.ready) {
            pendingScripts.removeAll()
        }
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fallbackIfLiveFailed(for: webView)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fallbackIfLiveFailed(for: webView)
    }

    private func fallbackIfLiveFailed(for webView: WKWebView) {
        guard let idx = hosts.firstIndex(where: { $0.webView === webView }),
              hosts[idx].loadedLiveDaemon,
              let fallback = Self.bundledFallbackURL() else {
            return
        }
        hosts[idx].loadedLiveDaemon = false
        hosts[idx].ready = false
        webView.loadFileURL(fallback, allowingReadAccessTo: fallback.deletingLastPathComponent())
    }

    // MARK: - Incoming JS → Swift Messages

    public func handleScriptMessage(
        name: String = ScreenLayerHostController.messageHandlerName,
        body: Any,
        from webView: WKWebView? = nil
    ) {
        guard name == Self.messageHandlerName,
              let dict = body as? [String: Any],
              let type = dict["type"] as? String else {
            return
        }
        let payload = dict["payload"] as? [String: Any] ?? [:]

        switch type {
        case "mode:interactive":
            // Ignore any pre-ready boot emission before didFinish has synced Swift's click-through resting state.
            let senderReady: Bool
            if let webView, let host = hosts.first(where: { $0.webView === webView }) {
                senderReady = host.ready
            } else {
                senderReady = hosts.isEmpty || hosts.contains(where: \.ready)
            }
            if senderReady, let interactive = payload["interactive"] as? Bool, interactive != isInteractive {
                setInteractive(interactive, notifyWebView: false)
                if let webView {
                    evaluateInAll(Self.scriptForSetInteractive(interactive), excluding: webView)
                }
            }
        case "toolbar:done":
            if isInteractive {
                setInteractive(false, notifyWebView: true)
            }
        default:
            break
        }
        onBridgeEvent?(type, payload)
    }

    // MARK: - Pure JS Bridge Payload Encoders (Tested Directly)

    public static func encodeJSON(_ object: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }

    public static func encodeJSONString(_ string: String) -> String? {
        guard let data = try? JSONEncoder().encode(string),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }

    public static func scriptForSetInteractive(_ interactive: Bool) -> String {
        if interactive {
            return "window.xdiveLayerBridge?.setState({toolbarVisible:true});window.xdiveLayerBridge?.setInteractive(true);"
        }
        return "window.xdiveLayerBridge?.setState({toolbarVisible:false,layersHudOpen:false});window.xdiveLayerBridge?.setInteractive(false);"
    }

    public static func scriptForPushOperation(_ operation: [String: Any]) -> String? {
        guard let json = encodeJSON(operation) else { return nil }
        return "window.xdiveLayerBridge?.pushOperation(\(json));"
    }

    public static func scriptForPutItem(_ item: [String: Any]) -> String? {
        guard let json = encodeJSON(item) else { return nil }
        return "window.xdiveLayerBridge?.putItem(\(json));"
    }

    public static func placedItemRecord(_ item: PlacedItem) -> [String: Any] {
        var data: [String: Any] = [:]
        for (k, v) in item.payload {
            data[k] = v.anyValue
        }
        var rec: [String: Any] = [
            "id": item.item_id,
            "kind": item.kind,
            "layer_path": item.layer,
            "made_by": item.made_by,
            "data": data,
        ]
        if let title = item.displayTitle { rec["title"] = title }
        if let at = item.at {
            rec["x"] = at.x
            rec["y"] = at.y
        }
        return rec
    }

    public static func scriptForPlacedItems(_ items: [PlacedItem]) -> String? {
        let records = items.map(placedItemRecord)
        guard let json = encodeJSON(["items": records]) else { return nil }
        return "window.xdiveLayerBridge?.setState(\(json));"
    }

    public static func scriptForRemoveItem(id: String) -> String? {
        guard let encoded = encodeJSONString(id) else { return nil }
        return "window.xdiveLayerBridge?.removeItem(\(encoded));"
    }

    public static func scriptForSetLayers(_ layers: [[String: Any]]) -> String? {
        guard let json = encodeJSON(layers) else { return nil }
        return "window.xdiveLayerBridge?.setLayers(\(json));"
    }

    public static func scriptForSetActiveLayer(_ path: String) -> String? {
        guard let encoded = encodeJSONString(path) else { return nil }
        return "window.xdiveLayerBridge?.setActiveLayer(\(encoded));"
    }

    public static func scriptForToggleLayer(_ path: String) -> String? {
        guard let encoded = encodeJSONString(path) else { return nil }
        return "window.xdiveLayerBridge?.toggleLayer(\(encoded));"
    }

    public static func scriptForPatchScreen(
        itemId: String,
        ops: [[String: Any]],
        actor: String?,
        note: String?
    ) -> String? {
        guard let idJSON = encodeJSONString(itemId),
              let opsJSON = encodeJSON(ops) else {
            return nil
        }
        let actorJSON = actor.flatMap(encodeJSONString) ?? "undefined"
        let noteJSON = note.flatMap(encodeJSONString) ?? "undefined"
        return "window.xdiveLayerBridge?.patchScreenItem(\(idJSON),\(opsJSON),\(actorJSON),\(noteJSON));"
    }

    public static func scriptForRevertScreen(
        itemId: String,
        targetVersionId: String,
        actor: String?
    ) -> String? {
        guard let idJSON = encodeJSONString(itemId),
              let targetJSON = encodeJSONString(targetVersionId) else {
            return nil
        }
        let actorJSON = actor.flatMap(encodeJSONString) ?? "undefined"
        return "window.xdiveLayerBridge?.revertScreenItem(\(idJSON),\(targetJSON),\(actorJSON));"
    }

    public static func scriptForClearMarks() -> String {
        "window.xdiveLayerBridge?.setState({operations:[]});"
    }

    public static func scriptForSetTheme(_ theme: [String: Any]) -> String? {
        guard let json = encodeJSON(theme) else { return nil }
        return "window.xdiveLayerBridge?.setTheme(\(json));"
    }

    /// Encode a live window/browser bounds + scroll update for window-anchored notes (`ledger:item:089`).
    public static func scriptForWindowAnchorMove(
        windowId: String,
        frame: CGRect,
        scrollDX: Double = 0,
        scrollDY: Double = 0
    ) -> String? {
        guard let idJSON = encodeJSONString(windowId) else { return nil }
        let frameObj: [String: Any] = [
            "x": Double(frame.origin.x),
            "y": Double(frame.origin.y),
            "width": Double(frame.size.width),
            "height": Double(frame.size.height),
        ]
        guard let frameJSON = encodeJSON(frameObj) else { return nil }
        return "window.xdiveLayerBridge?.syncWindowBounds(\(idJSON),\(frameJSON),\(scrollDX),\(scrollDY));"
    }

    /// Broadcast a browser/app window move or scroll to every hosted Screen-Layer WebView (`ledger:item:089`).
    public func notifyWindowBoundsChanged(
        windowId: String,
        frame: CGRect,
        scrollDX: Double = 0,
        scrollDY: Double = 0
    ) {
        guard let script = Self.scriptForWindowAnchorMove(
            windowId: windowId,
            frame: frame,
            scrollDX: scrollDX,
            scrollDY: scrollDY
        ) else { return }
        evaluateInAll(script)
    }

    // MARK: - Window Hit Lookup (Preserved for ClientSession & Capture)

    /// The frontmost normal window under `p` that is not ours: its id, origin, and owning pid.
    public static func window(
        at p: CGPoint,
        excluding pid: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> (id: UInt32, origin: CGPoint, pid: pid_t)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let owner = w[kCGWindowOwnerPID as String] as? pid_t, owner != pid,
                  ((w[kCGWindowAlpha as String] as? Double) ?? 1) > 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b), r.contains(p),
                  let id = w[kCGWindowNumber as String] as? UInt32 else { continue }
            return (id, r.origin, owner)
        }
        return nil
    }
}

/// Password fields of an app: their frames only (never their values), so nothing is drawn over one.
public enum SecureFields {
    public static func rects(pid: pid_t, maxNodes: Int = 3000) -> [CGRect] {
        var out: [CGRect] = []
        var seen = 0
        var stack = AXNode.application(pid: pid).windows
        while let n = stack.popLast(), seen < maxNodes {
            seen += 1
            if n.isSecure {
                if let f = n.frame { out.append(f) }
                continue  // nothing under a password field is read
            }
            stack.append(contentsOf: n.children)
        }
        return out
    }

    /// True when the mark's bounding box would cover part of a password field.
    public static func covers(_ rect: CGRect, fields: [CGRect]) -> Bool {
        guard !fields.isEmpty else { return false }
        let padded = rect.insetBy(dx: -4, dy: -4)
        return fields.contains { $0.intersects(padded) }
    }
}
