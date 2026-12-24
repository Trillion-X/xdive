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
/// Also handles native macOS drag-and-drop of `.png`/`.webp`/`.jpg` files and `Cmd+V` clipboard image paste
/// ONLY while interactive mode is active (preserving 100% click-through and zero focus-stealing at rest).
final class ScreenLayerWebView: WKWebView {
    var isInteractiveMode: () -> Bool = { false }
    var onDropImageURLs: (([URL], CGPoint) -> Void)?
    var onPasteImage: ((ExtractedStickerAsset) -> Void)?

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard isInteractiveMode() else { return [] }
        if !supportedImageURLs(from: sender).isEmpty {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard isInteractiveMode() else { return [] }
        if !supportedImageURLs(from: sender).isEmpty {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard isInteractiveMode() else { return false }
        let urls = supportedImageURLs(from: sender)
        guard !urls.isEmpty else {
            return super.performDragOperation(sender)
        }
        let loc = convert(sender.draggingLocation, from: nil)
        let topLeft = CGPoint(x: loc.x, y: bounds.height - loc.y)
        onDropImageURLs?(urls, topLeft)
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isInteractiveMode(),
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "v",
           let asset = StickerPasteAndDropHelper.extractStickerPayload(from: .general) {
            onPasteImage?(asset)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func supportedImageURLs(from info: NSDraggingInfo) -> [URL] {
        guard let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return []
        }
        return urls.filter(StickerPasteAndDropHelper.isSupportedImageURL)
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
    /// The layer a placement lands on when none is named. The web host resolves it to the layer the person has active.
    public static let defaultLayerPath = "layer:default"
    private static let maxPendingQueued = 128
    /// Queued updates dropped because no panel was ready to take them. Counted, so none is lost in silence.
    public private(set) var droppedQueuedCount = 0
    private var pendingScripts: [String] = []
    private var pendingMarkOperations: [[String: Any]] = []
    private var pendingItems: [[String: Any]] = []
    private var lastAppliedTheme: [String: Any]?
    private var lastAppliedPointerStyle: PointerStyleID = .standard
    private var lastAppliedMakers: String?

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

    /// The `screen-layer-host.html` that ships with the app, for when its service does not answer.
    public static func bundledFallbackURL(bundle: Bundle = .xdiveClient) -> URL? {
        bundle.file("screen-layer-host.html", in: "ScreenLayer")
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

            let isVirtual = Self.isVirtualDisplay(display)
            let webView = makeTransparentWebView(
                frame: CGRect(origin: .zero, size: panel.frame.size),
                displayID: display.id,
                isVirtual: isVirtual
            )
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
                let display = host.panel.display
                let scopedFallback = Self.urlWithDisplayID(
                    fallback,
                    displayID: display.id,
                    isVirtual: Self.isVirtualDisplay(display)
                )
                host.webView.loadFileURL(scopedFallback, allowingReadAccessTo: fallback.deletingLastPathComponent())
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
                    let display = self.hosts[idx].panel.display
                    let scopedURL = Self.urlWithDisplayID(
                        url,
                        displayID: display.id,
                        isVirtual: Self.isVirtualDisplay(display)
                    )
                    self.hosts[idx].loadedLiveDaemon = true
                    self.hosts[idx].ready = false
                    self.hosts[idx].webView.load(URLRequest(url: scopedURL))
                }
            }
        }
        task.resume()
    }

    private func makeTransparentWebView(
        frame: CGRect,
        displayID: UInt32 = CGMainDisplayID(),
        isVirtual: Bool = false
    ) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(WeakScriptMessageHandler(delegate: self), name: Self.messageHandlerName)
        let bootScriptSource = "window.__xdiveInitialInteractive = \(isInteractive ? "true" : "false");window.__xdiveDisplayId = \(displayID);window.__xdiveIsVirtual = \(isVirtual ? "true" : "false");"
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
        webView.isInteractiveMode = { [weak self] in self?.isInteractive ?? false }
        webView.onDropImageURLs = { [weak self] urls, dropPt in
            guard let self else { return }
            for (idx, url) in urls.enumerated() {
                guard let asset = StickerPasteAndDropHelper.extractStickerPayload(from: url) else { continue }
                let sticker = StickerPlacement(
                    title: asset.title,
                    src: asset.dataURI,
                    origin: CGPoint(
                        x: max(16, dropPt.x - asset.size.width * 0.5 + CGFloat(idx) * 24),
                        y: max(16, dropPt.y - asset.size.height * 0.5 + CGFloat(idx) * 24)
                    ),
                    size: asset.size,
                    mime: asset.mime
                )
                self.placeSticker(sticker.toBridgePayload())
            }
        }
        webView.onPasteImage = { [weak self] asset in
            guard let self else { return }
            let sticker = StickerPlacement(
                title: asset.title,
                src: asset.dataURI,
                size: asset.size,
                mime: asset.mime
            )
            self.placeSticker(sticker.toBridgePayload())
        }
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
        guard !hosts.isEmpty else {
            queueMarkOperation(operation)
            return
        }
        var anyPending = false
        for host in hosts {
            let display = host.panel.display
            guard Self.operationTargetsDisplay(operation, display: display) else { continue }
            if host.ready {
                let localized = Self.localizedMarkOperation(operation, for: display)
                if let script = Self.scriptForPushOperation(localized) {
                    host.webView.evaluateJavaScript(script, completionHandler: nil)
                }
            } else {
                anyPending = true
            }
        }
        if anyPending {
            queueMarkOperation(operation)
        }
    }

    public func applyScreenLayerOp(_ op: ScreenLayerOp, mapping: Mapping?, elementFrame: CGRect?) {
        guard !isPaused || op.kind == "erase" else { return }
        if op.kind == "answer" || op.kind == "card" {
            var item: [String: Any] = [
                "id": op.id ?? "item-\(UUID().uuidString.prefix(8).lowercased())",
                "kind": op.kind == "answer" ? "markdown" : "note",
                "layer_path": op.layer ?? Self.defaultLayerPath,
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
                item["display_id"] = m.display.id
            }
            putItemLocalized(item)
            return
        }
        var payload = op.bridgeOperationPayload(mapping: mapping, elementFrame: elementFrame)
        if let m = mapping, op.kind != "erase", op.kind != "clear", payload["display_id"] == nil {
            payload["display_id"] = m.display.id
        }
        pushMarkOperation(payload)
    }

    private func putItemLocalized(_ item: [String: Any]) {
        guard !hosts.isEmpty else {
            queueItem(item)
            return
        }
        var anyPending = false
        for host in hosts {
            let display = host.panel.display
            guard Self.operationTargetsDisplay(item, display: display) else { continue }
            let localized = Self.localizedCoordinates(item, for: display)
            if let script = Self.scriptForPutItem(localized) {
                if host.ready {
                    host.webView.evaluateJavaScript(script, completionHandler: nil)
                } else {
                    anyPending = true
                }
            }
        }
        if anyPending {
            queueItem(item)
        }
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

    public func moveItem(id: String, to origin: CGPoint) {
        guard let id = Self.encodeJSONString(id) else { return }
        evaluateInAll("window.xdiveLayerBridge?.moveItem(\(id),\(origin.x),\(origin.y));")
    }

    public func resizeItem(id: String, to size: CGSize) {
        guard let id = Self.encodeJSONString(id) else { return }
        evaluateInAll("window.xdiveLayerBridge?.resizeItem(\(id),\(size.width),\(size.height));")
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

    public func placeSticker(_ sticker: [String: Any]) {
        if let script = Self.scriptForPlaceSticker(sticker) {
            evaluateInAll(script)
        }
    }

    public func setPointerStyle(_ style: PointerStyleID) {
        lastAppliedPointerStyle = style
        evaluateInAll(Self.scriptForSetPointerStyle(style))
    }

    // MARK: - Whose things

    /// One thing on the panels, and the name it was made under. `kind`: an item's kind, or `mark` for a line.
    public struct MadeThing: Equatable, Sendable {
        public var id: String, by: String, kind: String

        public init(id: String, by: String, kind: String) {
            (self.id, self.by, self.kind) = (id, by, kind)
        }
    }

    /// Whose things show: by the names they are made under, in small letters, and everybody else. A panel that opens later is told too.
    public func setMakers(others: Bool, by makers: [String: Bool]) {
        guard let script = Self.scriptForMakers(others: others, by: makers), script != lastAppliedMakers else { return }
        lastAppliedMakers = script
        evaluateInAll(script)
    }

    /// Everything on the panels, also what is hidden. The same thing on two screens counts once.
    @MainActor
    public func whose() async -> [MadeThing] {
        var things: [String: MadeThing] = [:]
        for host in hosts where host.ready {
            let rows = try? await host.webView.evaluateJavaScript("window.xdiveLayerBridge?.whose() ?? []") as? [[String: Any]]
            for row in rows ?? [] {
                guard let id = row["id"] as? String, let by = row["by"] as? String, let kind = row["kind"] as? String else { continue }
                things[id] = MadeThing(id: id, by: by, kind: kind)
            }
        }
        return things.values.sorted { $0.id < $1.id }
    }

    /// Takes everything off that was made under these names, for good.
    public func takeAway(_ makers: [String]) {
        if !makers.isEmpty, let script = Self.scriptForTakeAway(makers) { evaluateInAll(script) }
    }

    static func scriptForMakers(others: Bool, by makers: [String: Bool]) -> String? {
        encodeJSON(["others": others, "by": makers]).map { "window.xdiveLayerBridge?.setMakers(\($0));" }
    }

    static func scriptForTakeAway(_ makers: [String]) -> String? {
        encodeJSON(makers).map { "window.xdiveLayerBridge?.takeAway(\($0));" }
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
        enqueue(script, into: &pendingScripts)
    }

    private func queueMarkOperation(_ operation: [String: Any]) {
        enqueue(operation, into: &pendingMarkOperations)
    }

    private func queueItem(_ item: [String: Any]) {
        enqueue(item, into: &pendingItems)
    }

    /// Keeps the newest `maxPendingQueued` entries. Each one dropped is counted and logged.
    private func enqueue<T>(_ element: T, into queue: inout [T]) {
        queue.append(element)
        guard queue.count > Self.maxPendingQueued else { return }
        queue.removeFirst()
        droppedQueuedCount += 1
        NSLog("xdive: screen layer queue full, dropped the oldest update (%d dropped so far)", droppedQueuedCount)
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
        webView.evaluateJavaScript(Self.scriptForSetPointerStyle(lastAppliedPointerStyle), completionHandler: nil)
        if let lastAppliedMakers { webView.evaluateJavaScript(lastAppliedMakers, completionHandler: nil) }
        if !currentPlacedItems.isEmpty, let script = Self.scriptForPlacedItems(currentPlacedItems) {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
        for script in pendingScripts {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
        let display = hosts[idx].panel.display
        for op in pendingMarkOperations where Self.operationTargetsDisplay(op, display: display) {
            let localized = Self.localizedMarkOperation(op, for: display)
            if let script = Self.scriptForPushOperation(localized) {
                webView.evaluateJavaScript(script, completionHandler: nil)
            }
        }
        for item in pendingItems where Self.operationTargetsDisplay(item, display: display) {
            let localized = Self.localizedCoordinates(item, for: display)
            if let script = Self.scriptForPutItem(localized) {
                webView.evaluateJavaScript(script, completionHandler: nil)
            }
        }
        if hosts.allSatisfy(\.ready) {
            pendingScripts.removeAll()
            pendingMarkOperations.removeAll()
            pendingItems.removeAll()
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
        let display = hosts[idx].panel.display
        let scopedFallback = Self.urlWithDisplayID(
            fallback,
            displayID: display.id,
            isVirtual: Self.isVirtualDisplay(display)
        )
        hosts[idx].loadedLiveDaemon = false
        hosts[idx].ready = false
        webView.loadFileURL(scopedFallback, allowingReadAccessTo: fallback.deletingLastPathComponent())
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

    // MARK: - Pure JS Bridge Payload Encoders & Display Coordinate Localization (Tested Directly)

    /// Determines whether `display` is an off-screen virtual display rather than the primary physical Display 1.
    public static func isVirtualDisplay(
        _ display: DisplayGeometry,
        mainDisplayID: UInt32 = CGMainDisplayID()
    ) -> Bool {
        if display.id == mainDisplayID {
            return false
        }
        if display.x < 0 && display.x + display.widthPt <= 0 {
            return true
        }
        return CGDisplayVendorNumber(display.id) == 0x5844
    }

    /// Appends or replaces `?display_id=<id>&is_virtual=<bool>` on the screen-layer-host URL so each display's
    /// WebView (Display 1 vs. off-screen virtual displays) stays scoped cleanly without cross-display bleed.
    public static func urlWithDisplayID(_ url: URL, displayID: UInt32, isVirtual: Bool = false) -> URL {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        var items = comps.queryItems ?? []
        items.removeAll { $0.name == "display_id" || $0.name == "is_virtual" }
        items.append(URLQueryItem(name: "display_id", value: String(displayID)))
        items.append(URLQueryItem(name: "is_virtual", value: isVirtual ? "true" : "false"))
        comps.queryItems = items
        return comps.url ?? url
    }

    /// Returns `true` when `operation` should be dispatched to `display`:
    /// - If an explicit `display_id` is present on `operation`, matches strictly by ID.
    /// - Otherwise, if spatial coordinates are present (`center`, `points`, `coordinates`, `rect`, `x`/`y`, `from`/`to`,
    ///   `x1`/`y1`/`x2`/`y2`, `body.coordinate_sets`), dispatches ONLY to displays whose Quartz bounds contain/intersect it.
    /// - Non-spatial operations (e.g. `clear`, `erase`, `undo`) target all displays.
    public static func operationTargetsDisplay(_ operation: [String: Any], display: DisplayGeometry) -> Bool {
        func toDouble(_ value: Any) -> Double? {
            if let d = value as? Double { return d }
            if let i = value as? Int { return Double(i) }
            if let u = value as? UInt32 { return Double(u) }
            if let n = value as? NSNumber { return n.doubleValue }
            return nil
        }

        func toUInt32(_ value: Any) -> UInt32? {
            if let u = value as? UInt32 { return u }
            if let i = value as? Int, i >= 0 { return UInt32(i) }
            if let n = value as? NSNumber, n.int64Value >= 0 { return UInt32(n.uint64Value) }
            if let s = value as? String, let parsed = UInt32(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return parsed
            }
            return nil
        }

        if let explicitID = operation["display_id"].flatMap(toUInt32), explicitID != 0 {
            return explicitID == display.id
        }

        let displayRect = CGRect(x: display.x, y: display.y, width: display.widthPt, height: display.heightPt)
        var foundSpatial = false
        var points: [CGPoint] = []

        func extractPair(_ raw: Any) -> CGPoint? {
            guard let arr = raw as? [Any], arr.count >= 2,
                  let px = toDouble(arr[0]), let py = toDouble(arr[1]) else {
                return nil
            }
            return CGPoint(x: px, y: py)
        }

        if let center = operation["center"].flatMap(extractPair) {
            foundSpatial = true
            let r = operation["radius"].flatMap(toDouble) ?? 0
            if r > 0 {
                let circleRect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                if displayRect.intersects(circleRect) { return true }
            }
            points.append(center)
        }
        if let rect = operation["rect"] as? [Any], rect.count >= 4,
           let rx = toDouble(rect[0]), let ry = toDouble(rect[1]),
           let rw = toDouble(rect[2]), let rh = toDouble(rect[3]) {
            foundSpatial = true
            let opRect = CGRect(x: rx, y: ry, width: max(1, rw), height: max(1, rh))
            if displayRect.intersects(opRect) { return true }
            points.append(CGPoint(x: rx, y: ry))
        }
        if let pts = operation["points"] as? [Any] {
            for raw in pts {
                if let p = extractPair(raw) {
                    foundSpatial = true
                    points.append(p)
                }
            }
        }
        if let coords = operation["coordinates"] as? [[String: Any]] {
            for entry in coords {
                if let vals = entry["values"], let p = extractPair(vals) {
                    foundSpatial = true
                    points.append(p)
                }
            }
        }
        if let fromPt = operation["from"].flatMap(extractPair) {
            foundSpatial = true
            points.append(fromPt)
        }
        if let toPt = operation["to"].flatMap(extractPair) {
            foundSpatial = true
            points.append(toPt)
        }
        if let x1 = operation["x1"].flatMap(toDouble), let y1 = operation["y1"].flatMap(toDouble) {
            foundSpatial = true
            points.append(CGPoint(x: x1, y: y1))
        }
        if let x2 = operation["x2"].flatMap(toDouble), let y2 = operation["y2"].flatMap(toDouble) {
            foundSpatial = true
            points.append(CGPoint(x: x2, y: y2))
        }
        if let x = operation["x"].flatMap(toDouble), let y = operation["y"].flatMap(toDouble) {
            foundSpatial = true
            points.append(CGPoint(x: x, y: y))
        }
        if let body = operation["body"] as? [String: Any],
           let sets = body["coordinate_sets"] as? [Any] {
            for rawSet in sets {
                guard let setArr = rawSet as? [Any] else { continue }
                for pt in setArr {
                    if let obj = pt as? [String: Any], let vals = obj["values"], let p = extractPair(vals) {
                        foundSpatial = true
                        points.append(p)
                    } else if let p = extractPair(pt) {
                        foundSpatial = true
                        points.append(p)
                    }
                }
            }
        }

        if !foundSpatial {
            return true
        }
        return points.contains { display.contains(Double($0.x), Double($0.y)) }
    }

    /// Converts global Quartz mark coordinates into display-local viewport coordinates by subtracting
    /// `display.x` and `display.y` so marks (`circle`, `arrow`, `point`, `box`, `text`, `stroke`)
    /// render visibly inside off-screen virtual displays (`x < 0`) and secondary monitors.
    public static func localizedMarkOperation(_ operation: [String: Any], for display: DisplayGeometry) -> [String: Any] {
        localizedCoordinates(operation, for: display)
    }

    private static func localizedCoordinates(_ dict: [String: Any], for display: DisplayGeometry) -> [String: Any] {
        let ox = display.x
        let oy = display.y
        guard ox != 0 || oy != 0 else { return dict }
        var out = dict

        func toDouble(_ value: Any) -> Double? {
            if let d = value as? Double { return d }
            if let i = value as? Int { return Double(i) }
            if let n = value as? NSNumber { return n.doubleValue }
            return nil
        }

        func shiftPair(_ raw: Any) -> [Double]? {
            guard let arr = raw as? [Any], arr.count >= 2,
                  let x = toDouble(arr[0]), let y = toDouble(arr[1]) else {
                return nil
            }
            var shifted = [x - ox, y - oy]
            for extra in arr.dropFirst(2) {
                if let v = toDouble(extra) { shifted.append(v) }
            }
            return shifted
        }

        if let pts = out["points"] as? [Any] {
            out["points"] = pts.map { shiftPair($0) ?? $0 }
        }
        if let coords = out["coordinates"] as? [[String: Any]] {
            out["coordinates"] = coords.map { entry -> [String: Any] in
                var copy = entry
                if let vals = entry["values"], let shifted = shiftPair(vals) {
                    copy["values"] = shifted
                }
                return copy
            }
        }
        if let center = out["center"], let shifted = shiftPair(center) {
            out["center"] = shifted
        }
        if let fromPt = out["from"], let shifted = shiftPair(fromPt) {
            out["from"] = shifted
        }
        if let toPt = out["to"], let shifted = shiftPair(toPt) {
            out["to"] = shifted
        }
        if let rect = out["rect"] as? [Any], rect.count >= 4,
           let rx = toDouble(rect[0]), let ry = toDouble(rect[1]),
           let rw = toDouble(rect[2]), let rh = toDouble(rect[3]) {
            out["rect"] = [rx - ox, ry - oy, rw, rh]
        }
        if let x = out["x"].flatMap(toDouble) {
            out["x"] = x - ox
        }
        if let y = out["y"].flatMap(toDouble) {
            out["y"] = y - oy
        }
        if let x1 = out["x1"].flatMap(toDouble) {
            out["x1"] = x1 - ox
        }
        if let y1 = out["y1"].flatMap(toDouble) {
            out["y1"] = y1 - oy
        }
        if let x2 = out["x2"].flatMap(toDouble) {
            out["x2"] = x2 - ox
        }
        if let y2 = out["y2"].flatMap(toDouble) {
            out["y2"] = y2 - oy
        }
        if var body = out["body"] as? [String: Any],
           let sets = body["coordinate_sets"] as? [Any] {
            body["coordinate_sets"] = sets.map { rawSet -> Any in
                guard let setArr = rawSet as? [Any] else { return rawSet }
                return setArr.map { pt -> Any in
                    if var obj = pt as? [String: Any], let vals = obj["values"], let shifted = shiftPair(vals) {
                        obj["values"] = shifted
                        return obj
                    }
                    if let shifted = shiftPair(pt) {
                        return shifted
                    }
                    return pt
                }
            }
            out["body"] = body
        }
        return out
    }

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

    public static func scriptForPlaceSticker(_ sticker: [String: Any]) -> String? {
        guard let json = encodeJSON(sticker) else { return nil }
        return "window.xdiveLayerBridge?.placeSticker(\(json));"
    }

    public static func scriptForSetPointerStyle(_ style: PointerStyleID) -> String {
        let raw = encodeJSONString(style.rawValue) ?? "\"standard\""
        return "window.xdiveLayerBridge?.setPointerStyle(\(raw));"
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
