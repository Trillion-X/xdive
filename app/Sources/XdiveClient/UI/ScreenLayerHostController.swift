import AppKit
import Foundation
import WebKit
import XdiveCore

/// Transparent, borderless, non-activating `NSPanel` per display hosting the canonical Screen Layer `WKWebView`.
/// Click-through at rest (`ignoresMouseEvents = true`); switches to interactive only when explicitly toggled
/// (`⌘⇧D`, Settings > On your screen, or the menu-bar item). Never activates xdive or steals focus from desktop apps.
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
    /// Default live screen-layer daemon URL serving WebSocket `/ws` + REST `/api/*`.
    public static let defaultDaemonURL = URL(string: "http://127.0.0.1:8765/")!
    /// Message handler name registered on `window.webkit.messageHandlers`.
    public static let messageHandlerName = "xdiveLayer"

    struct HostedPanel {
        let panel: ScreenLayerPanel
        let webView: WKWebView
        var ready: Bool = false
        var loadedLiveDaemon: Bool = false
        /// What was made on this screen before the service answered.
        var unsaved: String?
    }

    private var hosts: [HostedPanel] = []
    private var displays: [DisplayGeometry] = []
    private var escapeMonitor: Any?
    /// The layer a placement lands on when none is named. The web host resolves it to the layer the person has active.
    public static let defaultLayerPath = "layer:default"
    private static let maxPendingQueued = 128
    /// Queued updates dropped because no panel was ready to take them. Counted, so none is lost in silence.
    public private(set) var droppedQueuedCount = 0
    private(set) var pendingScripts: [String] = []
    private var lastAppliedTheme: [String: Any]?
    private var lastAppliedPointerStyle: PointerStyleID = .standard
    private(set) var makers: Makers?
    private var leftAt = -Double.infinity

    /// True when the Screen Layer is accepting mouse/keyboard input for drawing, panning, zooming,
    /// managing layers, and interacting with placed items & A2UI widgets. False at rest (100% click-through).
    public private(set) var isInteractive: Bool = false { didSet { if !isInteractive { places = [:] } } }
    private var places: [String: CGRect] = [:]
    /// Nobody but the person draws: they turned it off for the AIs in Settings. What is there already stays.
    public var isPaused = false
    /// Frames sent to the model include the Screen Layer (default on; Private mode always excludes it).
    public private(set) var visibleToModel: Bool = true
    /// Latest placed items synced from the brain (`placed.updated`).
    public private(set) var currentPlacedItems: [PlacedItem] = []

    /// Live JS → Swift bridge callback for `mark:*`, `item:*`, `screen:*`, `layer:*`, `camera:*`, `mode:*` events.
    public var onBridgeEvent: ((_ type: String, _ payload: [String: Any]) -> Void)?
    /// Called whenever interactive mode flips (`true` = drawing/editing, `false` = click-through).
    public var onInteractiveChanged: ((Bool) -> Void)?
    /// A face at the drawing bar was pressed: only this one's things, or everybody's again.
    public var onOnly: ((_ id: String) -> Void)?

    deinit { removeEscapeMonitor() }

    // MARK: - Asset & Daemon URL Resolution

    /// What each page is told before it starts: the screen it lies on and all the others, in the points all screens share. So a
    /// line shows where it was drawn and nowhere else, and what is yours on a screen that is gone comes to the main one.
    static func scriptForScreen(_ display: DisplayGeometry, of all: [DisplayGeometry], main: UInt32) -> String {
        func box(_ one: DisplayGeometry) -> [Double] { [one.x, one.y, one.widthPt, one.heightPt] }
        let screen = encodeJSON(["here": box(display), "main": display.id == main, "all": all.map(box)])
        return "window.__xdiveScreen = \(screen ?? "undefined");"
    }

    /// The `screen-layer-host.html` that ships with the app, for when its service does not answer.
    public static func bundledFallbackURL(bundle: Bundle = .xdiveClient) -> URL? {
        bundle.file("screen-layer-host.html", in: "ScreenLayer")
    }

    /// Resolves the live screen-layer daemon URL from `XDIVE_SCREEN_LAYER_URL`, `~/.xdive/screen-layer-url`,
    /// or default `http://127.0.0.1:8765/`.
    public static func daemonURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ownEnvironment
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

    /// The tests never ask the xDive that runs on this Mac: its AIs would stand in their lists, and a test could change its voice
    /// settings. Nothing answers at the address they get.
    public static var ownEnvironment: [String: String] {
        let given = ProcessInfo.processInfo.environment
        return ProcessInfo.processInfo.isTheTests ? given.merging(["XDIVE_SCREEN_LAYER_URL": "http://127.0.0.1:9/"]) { given, _ in given } : given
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

    /// macOS says so for the Dock too: only for other screens the pages are made anew, and what you are writing stays.
    public func screensChanged() {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        if Displays.all() != displays || hosts.contains(where: { $0.panel.frame != OverlayGeometry.appKitFrame(of: $0.panel.display, mainHeight: mainHeight) }) { rebuild() }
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

            let webView = makeTransparentWebView(on: display, size: panel.frame.size)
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
            for host in hosts { host.webView.loadFileURL(fallback, allowingReadAccessTo: fallback.deletingLastPathComponent()) }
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
                for host in self.hosts where !host.loadedLiveDaemon { self.open(url, in: host.webView) }
            }
        }
        task.resume()
    }

    /// The service's page in place of the one that ships with the app. What was made meanwhile comes along.
    private func open(_ url: URL, in webView: WKWebView) {
        guard let idx = hosts.firstIndex(where: { $0.webView === webView }) else { return }
        hosts[idx].loadedLiveDaemon = true
        webView.evaluateJavaScript("window.xdiveLayerBridge?.unsaved() ?? []") { [weak self] made, _ in
            if let self, let idx = self.hosts.firstIndex(where: { $0.webView === webView }) {
                self.hosts[idx].ready = false
                self.hosts[idx].unsaved = (made as? [Any]).flatMap { $0.isEmpty ? nil : Self.encodeJSON($0) }
            }
            webView.load(URLRequest(url: url))
        }
    }

    private func makeTransparentWebView(on display: DisplayGeometry, size: CGSize) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(WeakScriptMessageHandler(delegate: self), name: Self.messageHandlerName)
        let bootScriptSource = "window.__xdiveInitialInteractive = \(isInteractive);" + Self.scriptForScreen(display, of: displays, main: CGMainDisplayID())
        config.userContentController.addUserScript(
            WKUserScript(source: bootScriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        let webView = ScreenLayerWebView(frame: CGRect(origin: .zero, size: size), configuration: config)
        webView.isInteractiveMode = { [weak self] in self?.isInteractive ?? false }
        webView.onDropImageURLs = { [weak self] urls, dropPt in
            guard let self else { return }
            for (idx, url) in urls.enumerated() {
                guard let asset = StickerPasteAndDropHelper.extractStickerPayload(from: url) else { continue }
                let sticker = StickerPlacement(
                    title: asset.title,
                    src: asset.dataURI,
                    origin: CGPoint(
                        x: display.x + max(16, dropPt.x - asset.size.width * 0.5 + CGFloat(idx) * 24),
                        y: display.y + max(16, dropPt.y - asset.size.height * 0.5 + CGFloat(idx) * 24)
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
            if !interactive { leftAt = CACurrentMediaTime() }
            onInteractiveChanged?(interactive)
        }
    }

    /// One Esc reaches both the panel and the input tap, in either order. True: this one was for the drawing.
    func escapeLeaves() -> Bool {
        guard isInteractive else { return CACurrentMediaTime() - leftAt < 0.3 }
        setInteractive(false)
        return true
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

    // MARK: - What others put there

    /// Places are in the points all screens share; each page shows what is on its own screen.
    public func pushMarkOperation(_ operation: [String: Any]) {
        guard !isPaused, let script = Self.scriptForPushOperation(operation) else { return }
        evaluateInAll(script)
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
            }
            if let script = Self.scriptForPutItem(item) { evaluateInAll(script) }
            return
        }
        pushMarkOperation(op.bridgeOperationPayload(mapping: mapping, elementFrame: elementFrame))
    }

    public func syncPlacedItems(_ items: [PlacedItem]) {
        currentPlacedItems = items
        if let script = Self.scriptForPlacedItems(items) {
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

    /// Whose things show. `MakersShown` in the page's `types.ts`.
    public struct Makers: Encodable, Equatable {
        /// Everybody who is not in `by`.
        public var others = true
        /// By the names their things are made under, in small letters.
        public var by: [String: Bool] = [:]
        public var people: [Person] = []

        /// Somebody whose things are there. `face`: a picture as a `data:` link, for the drawing bar.
        public struct Person: Encodable, Equatable {
            public var id: String, name: String, isYou: Bool, face: String, shown: Bool, makers: [String]
        }
    }

    /// A panel that opens later is told too.
    public func setMakers(_ next: Makers) {
        guard next != makers else { return }
        makers = next
        evaluateInAll(Self.scriptForMakers(next))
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

    static func scriptForMakers(_ makers: Makers) -> String {
        "window.xdiveLayerBridge?.setMakers(\((try? JSONEncoder().encode(makers)).map { String(decoding: $0, as: UTF8.self) } ?? "{others:true,by:{}}"));"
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

    /// Keeps the newest `maxPendingQueued`, in the order they came. Each one dropped is counted and logged.
    private func queueScript(_ script: String) {
        pendingScripts.append(script)
        guard pendingScripts.count > Self.maxPendingQueued else { return }
        pendingScripts.removeFirst()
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
        if let makers { webView.evaluateJavaScript(Self.scriptForMakers(makers), completionHandler: nil) }
        if !currentPlacedItems.isEmpty, let script = Self.scriptForPlacedItems(currentPlacedItems) {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
        for script in pendingScripts {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
        if let unsaved = hosts[idx].unsaved {
            hosts[idx].unsaved = nil
            webView.evaluateJavaScript("window.xdiveLayerBridge?.save(\(unsaved));", completionHandler: nil)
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

    /// macOS ended the page's process. The service still has everything that was on it.
    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let idx = hosts.firstIndex(where: { $0.webView === webView }) else { return }
        hosts[idx].ready = false
        webView.reload()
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
        case "people:only":
            if let id = payload["id"] as? String { onOnly?(id) }
        default:
            break
        }
        onBridgeEvent?(type, payload)
    }

    /// Where something of the drawing bar is, by its name, in the points all screens share. The page is asked again each time, and until
    /// it answers the place before counts.
    public func place(of name: String) -> CGRect? {
        guard isInteractive, let text = Self.encodeJSONString(name) else { return nil }
        let script = """
        (() => { for (const one of document.querySelectorAll('[aria-label], button')) {
          if ((one.getAttribute('aria-label') ?? one.textContent.trim()) !== \(text)) continue;
          const at = one.getBoundingClientRect(); if (at.width > 4 && at.height > 4) return [at.x, at.y, at.width, at.height];
        } return null })()
        """
        for host in hosts {
            let corner = OwnControls.shared(host.panel.frame).origin
            host.webView.evaluateJavaScript(script) { [weak self] found, _ in
                guard let at = found as? [Double], at.count == 4 else { return }
                self?.places[name] = CGRect(x: corner.x + at[0], y: corner.y + at[1], width: at[2], height: at[3])
            }
        }
        return places[name]
    }

    // MARK: - What the pages are told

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
        "window.xdiveLayerBridge?.setInteractive(\(interactive));"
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
