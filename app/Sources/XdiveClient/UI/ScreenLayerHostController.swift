import AppKit
import Foundation
import WebKit
import XdiveCore

/// Transparent, borderless, non-activating `NSPanel` per display hosting the canonical Screen Layer `WKWebView`.
/// At rest a question, an ink button or an open hand can take a press. Only drawing mode can take the keyboard.
public final class ScreenLayerPanel: NSPanel {
    public static let restingLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
    public static let interactiveLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
    /// What lies on your sheet while the pen is out: what the AIs draw for you, and xDive's questions.
    static let onTheSheet = NSWindow.Level(rawValue: interactiveLevel.rawValue + 1)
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

    /// The last press here was xDive's own, for an AI. No AI answers a question, also not with the pen out.
    private(set) var isPressedByAI = false

    let inkPress = InkPress()
    var inkButtonFocused = false

    func acceptsInjected(_ type: NSEvent.EventType) -> Bool {
        allowKeyFocus && !inkButtonFocused && [.keyDown, .keyUp, .flagsChanged].contains(type)
    }

    public override func sendEvent(_ event: NSEvent) {
        let isOurs = OverlayPanel.dropsInjected(event.type, event.cgEvent)
        if [.keyDown, .leftMouseDown].contains(event.type) { isPressedByAI = isOurs }
        // With the pen out only its keys come through: what you say is written that way, too.
        if isOurs && !acceptsInjected(event.type) { return }
        if inkPress.gesture(event, editing: allowKeyFocus) { return }
        if !allowKeyFocus, let cg = event.cgEvent, inkPress.receive(cg) { return }
        super.sendEvent(event)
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
        guard message.frameInfo.isMainFrame else { return }
        delegate?.handleScriptMessage(name: message.name, body: message.body, from: message.webView)
    }
}

/// Owns the per-display transparent `WKWebView` Screen-Layer panels hosting the canonical
/// `screen-layer-host` (`addressed-marks` + `graph-canvas` + `keep-a-space-board` + `show-any-file-as-itself`
/// + `tools/screens` + `build-a-screen-from-patches` + `screen-look`).
public final class ScreenLayerHostController: NSObject, WKNavigationDelegate {
    /// Posted whenever panels are created/rebuilt or model-capture visibility changes (observed by `Capture.swift`).
    public static let windowsChanged = Notification.Name("XdiveScreenLayerWindowsChanged")
    /// Default live screen-layer service URL serving WebSocket `/ws` + REST `/api/*`.
    public static let defaultServiceURL = URL(string: "http://127.0.0.1:8765/")!
    /// Message handler name registered on `window.webkit.messageHandlers`.
    public static let messageHandlerName = "xdiveLayer"

    struct Question: Equatable {
        let place: CGRect
        var since: Double
    }

    struct HostedPanel {
        var questions: [String: Question] = [:]
        var inkBoxes: [CGRect] = []
        var inkButtons: [CGRect] = []
        var lastPoint: CGPoint?
        var onDesktop = false
        let panel: ScreenLayerPanel
        let webView: WKWebView
        var ready: Bool = false
        var loadedLiveService: Bool = false
        /// The service's page is on its way, and until it's here you draw on the one before.
        var isStillThere = false
    }

    private var hosts: [HostedPanel] = []
    private weak var holdingInk: WKWebView?
    private var putInkBackWithKey: UInt64?
    private struct InkStep: Equatable {
        let page: WKWebView
        let key: Int

        @MainActor func run(_ command: String) {
            page.evaluateJavaScript("window.xdiveLayerBridge?.inkStep?.(\(key),'\(command)')", completionHandler: nil)
        }
    }
    private var inkDone: [InkStep] = []
    private var inkUndone: [InkStep] = []
    private var hidden = false
    private var watchesPointer = false
    var isOnDesktop: (ScreenLayerPanel) -> Bool = { $0.isVisible && $0.isOnActiveSpace }
    /// Where the service is. It may have moved by the time somebody asks.
    private var service: (@Sendable () -> URL)?
    private var asking: Task<Void, Never>?
    /// The old page can answer before or after its replacement opens, even with no screens left.
    private var unsaved: [UInt32: [Any]] = [:]
    /// In tests even the transparent panels stay off the screen.
    var opensWindows = true
    var clock = { CACurrentMediaTime() }
    var isPressed = { NSEvent.pressedMouseButtons != 0 }
    public var onGive: ((Drawing) -> Void)?
    var onReceiverNeeded: (() -> Void)?
    private var receiverScript: String?
    private var newOn: [WKWebView] = []
    public var hasNewDrawing: Bool { !newOn.isEmpty && (isInteractive || clock() - leftAt < 8) }
    @MainActor lazy var pages = ShownPages(layer: self)
    private(set) var loudness = 0.0

    @MainActor public func setLoudness(_ share: Double) {
        loudness = share.isFinite ? min(1, max(0, share)) : 0
        for host in hosts {
            installBootScript(in: host.webView.configuration.userContentController, on: host.panel.display)
            host.webView.evaluateJavaScript(soundScript, completionHandler: nil)
        }
        pages.setLoudness(loudness)
    }

    private var soundScript: String {
        "window.__xdiveInitialLoudness = \(loudness); window.xdiveLayerBridge?.setLoudness?.(\(loudness));"
    }

    @MainActor public func drawing() async -> Drawing? {
        guard hasNewDrawing, let web = newOn.last,
              let raw = try? await web.callAsyncJavaScript("return await window.xdiveLayerBridge.drawing()", contentWorld: .page),
              let payload = raw as? [String: Any], let drawing = Self.readDrawing(payload) else { return nil }
        return await lookingUnder(drawing)
    }

    /// The page you can see under it is the one to change.
    @MainActor private func lookingUnder(_ drawing: Drawing) async -> Drawing {
        guard !drawing.isOnPaper, let below = await pages.under(drawing.place) else { return drawing }
        var drawing = drawing
        (drawing.under, drawing.page) = (below.picture, below.page.source)
        if let id = Self.encodeJSONString(drawing.id), let page = Self.encodeJSONString(below.id) {
            evaluateInAll("window.xdiveLayerBridge?.drawnOn(\(id),\(page));")
        }
        return drawing
    }

    static func place(_ raw: [String: Any]) -> CGRect? {
        let values = ["x", "y", "width", "height"].compactMap { raw[$0] as? NSNumber }
        guard values.count == 4, values.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && abs($0.doubleValue) < 1_000_000 }),
              values[2].doubleValue > 0, values[3].doubleValue > 0 else { return nil }
        return CGRect(x: values[0].doubleValue, y: values[1].doubleValue, width: values[2].doubleValue, height: values[3].doubleValue)
    }

    private static func readDrawing(_ raw: [String: Any]) -> Drawing? {
        func png(_ key: String) -> Data? {
            let prefix = "data:image/png;base64,"
            guard let link = raw[key] as? String, link.hasPrefix(prefix),
                  let data = Data(base64Encoded: String(link.dropFirst(prefix.count))),
                  data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { return nil }
            return data
        }
        guard let id = raw["id"] as? String, id.range(of: #"^drawing:[a-z0-9]{8}$"#, options: .regularExpression) != nil,
              let box = raw["place"] as? [String: Any], let place = Self.place(box),
              let paper = raw["paper"] as? Bool, let picture = png("picture"), let words = raw["words"] as? [String] else { return nil }
        let clear = png("clear")
        guard raw["clear"] == nil || clear != nil else { return nil }
        return Drawing(id: id, place: place, isOnPaper: paper, picture: picture, clear: clear, words: words)
    }

    func setReceiver(_ who: [String: String]?) {
        let script = "window.xdiveLayerBridge?.setReceiver(\(who.flatMap(Self.encodeJSON) ?? "null"));"
        guard script != receiverScript else { return }
        receiverScript = script
        evaluateInAll(script)
    }

    func given(_ id: String, to who: [String: String]) {
        guard let id = Self.encodeJSONString(id), let actor = Self.encodeJSON(who) else { return }
        evaluateInAll("window.xdiveLayerBridge?.given(\(id),\(actor));")
    }

    /// The service took this answer. Its own word to the page may not get there: the page of the app itself has no line to the service.
    public func answered(_ decision: [String: Any]) {
        guard let decision = Self.encodeJSON(decision) else { return }
        evaluateInAll("window.xdiveLayerBridge?.answered(\(decision));")
    }

    /// Nobody has it yet, so the button is there for it again.
    func notGiven(_ id: String) {
        if let id = Self.encodeJSONString(id) { evaluateInAll("window.xdiveLayerBridge?.notGiven(\(id));") }
    }

    /// Which version of a page you see now. Nil: none, so your drawing stays there.
    @MainActor func stands(_ id: String, version: Int?) {
        if let id = Self.encodeJSONString(id) { evaluateInAll("window.xdiveLayerBridge?.stands(\(id),\(version ?? 0));") }
    }

    /// You see this page now. The pen goes away for a new one, unless you're drawing the next thing.
    @MainActor func landed(_ id: String, version: Int, isNew: Bool) {
        stands(id, version: version)
        if isNew, isInteractive, !hasNewDrawing, !isPressed() { setInteractive(false) }
    }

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
    /// managing layers, and interacting with placed items & A2UI widgets. False while the pen is away.
    public private(set) var isInteractive: Bool = false {
        didSet {
            if !isInteractive { places = [:] }
            if isInteractive != oldValue { onPen?(isInteractive) }
        }
    }
    /// In the same moment, however short the pen was out: the microphone that opened with it closes with it.
    var onPen: ((Bool) -> Void)?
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
    var onInkTaken: (@MainActor (Set<String>, Set<String>) -> Void)?
    /// A face at the drawing bar was pressed: only this one's things, or everybody's again.
    public var onOnly: ((_ id: String) -> Void)?

    public override init() {
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(changedSpace),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        removeEscapeMonitor()
    }

    // A panel can join every Space and never become inactive during the switch.
    @objc private func changedSpace() {
        for idx in hosts.indices { resetOffer(idx) }
        publishPlaces()
    }

    private func resetOffer(_ idx: Int) {
        hosts[idx].panel.inkPress.reset()
        hosts[idx].panel.inkButtonFocused = false
        hosts[idx].inkButtons = []
        hosts[idx].lastPoint = nil
        if !isInteractive { hosts[idx].panel.ignoresMouseEvents = true }
        hosts[idx].webView.evaluateJavaScript("window.xdiveLayerBridge?.dismissInk?.()", completionHandler: nil)
    }

    // MARK: - Asset & Service URL Resolution

    /// What each page is told before it starts: the screen it lies on and all the others, in the points all screens share. So a
    /// line shows where it was drawn and nowhere else, and what is yours on a screen that is gone comes to the main one.
    static func scriptForScreen(_ display: DisplayGeometry, of all: [DisplayGeometry], main: UInt32, sharedHistory: Bool = false) -> String {
        func box(_ one: DisplayGeometry) -> [Double] { [one.x, one.y, one.widthPt, one.heightPt] }
        let screen = encodeJSON(["here": box(display), "main": display.id == main, "all": all.map(box), "sharedHistory": sharedHistory])
        return "window.__xdiveScreen = \(screen ?? "undefined");"
    }

    /// The `screen-layer-host.html` that ships with the app, for when its service does not answer.
    public static func bundledFallbackURL(bundle: Bundle = .xdiveClient) -> URL? {
        bundle.file("screen-layer-host.html", in: "ScreenLayer")
    }

    /// Resolves the live screen-layer service URL from `XDIVE_SCREEN_LAYER_URL`, `~/.xdive/screen-layer-url`,
    /// or default `http://127.0.0.1:8766/`.
    public static func serviceURL(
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
        return defaultServiceURL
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
        asking?.cancel()
        removeEscapeMonitor()
        hidden = true
        putInkBack()
        for idx in hosts.indices {
            hosts[idx].inkBoxes = []
            hosts[idx].questions = [:]
            hosts[idx].panel.inkPress.reset()
            hosts[idx].inkButtons = []
            hosts[idx].panel.ignoresMouseEvents = true
            hosts[idx].panel.orderOut(nil)
        }
        publishPlaces()
    }

    /// macOS says so for the Dock too: only for other screens the pages are made anew, and what you are writing stays.
    public func screensChanged() {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        if Displays.all() != displays || hosts.contains(where: { $0.panel.frame != OverlayGeometry.appKitFrame(of: $0.panel.display, mainHeight: mainHeight) }) { rebuild() }
    }

    public func rebuild() {
        rebuild(on: Displays.all(), service: { Self.serviceURL() })
    }

    func rebuild(on screens: [DisplayGeometry], service: (@Sendable () -> URL)?) {
        self.service = service
        holdingInk = nil
        inkDone.removeAll()
        inkUndone.removeAll()
        for host in hosts {
            if host.ready || host.isStillThere { handOver(host) }
            host.webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
            host.panel.orderOut(nil)
            OwnWindows.set(host.panel.windowNumber, ignoresMouseEvents: false)
        }
        hosts = []
        hidden = false
        newOn = []
        displays = screens
        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        let fallback = Self.bundledFallbackURL()

        let pointerAppKit = NSEvent.mouseLocation
        hosts = displays.map { display in
            let panel = ScreenLayerPanel(display: display, mainHeight: mainH)
            panel.sharingType = .readOnly
            panel.applyInteractiveMode(isInteractive)
            panel.onEscape = { [weak self] in _ = self?.escapeLeaves(NSApp.currentEvent?.cgEvent?.timestamp) }

            let webView = makeTransparentWebView(on: display, size: panel.frame.size)
            webView.autoresizingMask = [.width, .height]
            panel.contentView = webView
            panel.inkPress.release = { [weak panel] in panel?.ignoresMouseEvents = true }
            panel.inkPress.lift = { [weak self, weak panel] point in
                guard let self, let host = self.hosts.first(where: { $0.panel === panel }),
                      !self.isInteractive, !self.hidden else { return }
                self.routePress(on: host, at: point, button: host.inkButtons.contains { $0.contains(point) },
                                pressed: false, now: self.clock())
            }
            panel.inkPress.turn = { [weak webView] kind, scale, angle in
                webView?.evaluateJavaScript("window.xdiveLayerBridge?.turnInk?.('\(kind)',\(scale),\(angle))", completionHandler: nil)
            }
            panel.inkPress.send = { [weak webView] kind, point, time in
                let x = point.x - display.x, y = point.y - display.y
                webView?.evaluateJavaScript("window.xdiveLayerBridge?.pullInk?.('\(kind)',\(x),\(y),\(time))", completionHandler: nil)
            }
            if opensWindows { panel.orderFrontRegardless() }
            OwnWindows.set(panel.windowNumber, ignoresMouseEvents: panel.ignoresMouseEvents)

            return HostedPanel(panel: panel, webView: webView, ready: false, loadedLiveService: false)
        }
        if opensWindows, isInteractive, let keyHost = hosts.first(where: { $0.panel.frame.contains(pointerAppKit) }) ?? hosts.first {
            keyHost.panel.makeKey()
            keyHost.panel.makeFirstResponder(keyHost.webView)
        }

        publishPlaces()
        // Load bundled local fallback immediately so zero latency occurs, then upgrade to live service if reachable.
        if let fallback {
            for host in hosts { host.webView.loadFileURL(fallback, allowingReadAccessTo: fallback.deletingLastPathComponent()) }
        }
        loadLiveServiceIfReachable()
        publishWindows()
    }

    /// The page that ships with the app is there at once, so nobody waits. The service's own takes its place as soon as the service
    /// answers. On the first start, or on a Mac with much to do, that takes a while, and until then nothing you draw is kept.
    public func loadLiveServiceIfReachable() {
        asking?.cancel()
        guard let service else { return }
        asking = Task { @MainActor [weak self] in
            var wait = 0.25
            while await self?.isLive(at: service()) == false, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(wait))
                wait = min(wait * 2, 4)
            }
        }
    }

    /// Whether every page is the service's now, or on its way.
    @MainActor private func isLive(at url: URL) async -> Bool {
        guard hosts.contains(where: { !$0.loadedLiveService }) else { return true }
        var ask = URLRequest(url: url, timeoutInterval: 4)
        ask.httpMethod = "HEAD"
        guard let http = try? await Self.direct.data(for: ask).1 as? HTTPURLResponse, (200..<500).contains(http.statusCode),
              !Task.isCancelled else { return false }
        for host in hosts where !host.loadedLiveService { if await isBusy(host.webView) { return false } }
        for idx in hosts.indices where !hosts[idx].loadedLiveService {
            (hosts[idx].loadedLiveService, hosts[idx].isStillThere, hosts[idx].ready) = (true, hosts[idx].ready, false)
            hosts[idx].webView.load(URLRequest(url: url))
        }
        return true
    }

    /// You're in the middle of a line or a word.
    @MainActor private func isBusy(_ page: WKWebView) async -> Bool {
        if isPressed() { return true }
        return (try? await page.evaluateJavaScript("document.activeElement?.isContentEditable === true") as? Bool) == true
    }

    /// The service's page is at the door. It waits for your line or your word, and takes along all you made up to this moment.
    @MainActor public func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard response.isForMainFrame, let host = hosts.first(where: { $0.webView === webView }), host.loadedLiveService, host.isStillThere else { return .allow }
        var made: [Any] = []
        repeat {
            while await isBusy(webView) { try? await Task.sleep(for: .milliseconds(100)) }
            made = (try? await webView.evaluateJavaScript("window.xdiveLayerBridge?.unsaved() ?? []") as? [Any]) ?? []
        } while isPressed()
        guard hosts.contains(where: { $0.webView === webView }) else { return .cancel }
        unsaved[host.panel.display.id, default: []] += made
        return .allow
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let idx = hosts.firstIndex(where: { $0.webView === webView }) {
            hosts[idx].ready = false
            hosts[idx].isStillThere = false
            clearPlaces(idx)
        }
    }

    private func clearPlaces(_ idx: Int) {
        putInkBack()
        let page = hosts[idx].webView
        inkDone.removeAll { $0.page === page }
        inkUndone.removeAll { $0.page === page }
        tellInkHistory()
        hosts[idx].panel.inkPress.reset()
        hosts[idx].panel.inkButtonFocused = false
        hosts[idx].inkBoxes = []
        hosts[idx].inkButtons = []
        hosts[idx].lastPoint = nil
        hosts[idx].questions = [:]
        if !isInteractive { hosts[idx].panel.ignoresMouseEvents = true }
        publishPlaces()
    }

    private static let direct: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }()

    private func handOver(_ host: HostedPanel) {
        let display = host.panel.display.id, page = host.webView
        page.evaluateJavaScript("window.xdiveLayerBridge?.unsaved() ?? []") { [weak self] made, _ in
            withExtendedLifetime(page) {}  // its screen may be gone, and it still has to answer
            guard let self else { return }
            if let made = made as? [Any], !made.isEmpty { self.unsaved[display, default: []] += made }
            self.restoreUnsaved()
        }
    }

    private func restoreUnsaved() {
        for (display, made) in unsaved {
            // What was on a screen that went away belongs on the main screen now.
            let next = hosts.first { $0.panel.display.id == display } ?? hosts.first { $0.panel.display.id == CGMainDisplayID() } ?? hosts.first
            guard let next, next.ready, let json = Self.encodeJSON(made) else { continue }
            unsaved[display] = nil
            next.webView.evaluateJavaScript("window.xdiveLayerBridge?.save(\(json))") { [weak self] taken, _ in
                // A page that broke off didn't take them. The next one gets them.
                if taken as? Bool != true { self?.unsaved[display, default: []].insert(contentsOf: made, at: 0) }
            }
        }
    }

    // A page that reloads during a call must start quietly too.
    private func installBootScript(in controller: WKUserContentController, on display: DisplayGeometry) {
        let source = soundScript + "window.__xdiveInitialInteractive = \(isInteractive);"
            + Self.scriptForScreen(display, of: displays, main: CGMainDisplayID(), sharedHistory: displays.count > 1)
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    private func makeTransparentWebView(on display: DisplayGeometry, size: CGSize) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(WeakScriptMessageHandler(delegate: self), name: Self.messageHandlerName)
        installBootScript(in: config.userContentController, on: display)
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

    // MARK: - Questions while the pen is away

    /// The page reports points from the top left of its display, also on a Retina screen.
    private func questions(_ cards: [[String: Any]], on idx: Int) {
        let host = hosts[idx], frame = OverlayGeometry.frame(of: host.panel.display)
        var next: [String: Question] = [:]
        let now = clock()
        for card in cards {
            guard let id = card["id"] as? String, !id.isEmpty, let local = Self.place(card) else { continue }
            let place = local.offsetBy(dx: frame.minX, dy: frame.minY).intersection(frame)
            guard !place.isEmpty else { continue }
            if let old = host.questions[id], old.place == place { next[id] = old }
            else { next[id] = Question(place: place, since: now) }
        }
        guard next != host.questions else { return }
        hosts[idx].questions = next
        hosts[idx].onDesktop = isOnDesktop(host.panel)
        if !isInteractive && !host.panel.ignoresMouseEvents { host.panel.ignoresMouseEvents = true }
        publishPlaces()
    }

    /// A drive click must be refused even before the pointer reaches the question.
    private func publishPlaces() {
        watchesPointer = hosts.contains { !$0.inkBoxes.isEmpty || !$0.inkButtons.isEmpty || !$0.questions.isEmpty }
        let places = isInteractive ? displays.map(OverlayGeometry.frame(of:))
            : hosts.filter(\.onDesktop).flatMap { $0.questions.values.map(\.place) + $0.inkButtons }
        OwnWindows.setTakingClicks(hidden ? [] : places, source: "screen-layer")
    }

    /// The buttons that stand on a drawing on your screens now.
    var inkButtons: [CGRect] { hidden || isInteractive ? [] : hosts.filter(\.onDesktop).flatMap(\.inkButtons) }

    /// Shares the overlay's pointer and clock tick. Never take over a press that began elsewhere.
    func step(pointer: CGPoint, pressed: Bool) {
        guard watchesPointer, !hidden, !isInteractive else { return }
        let now = clock()
        for idx in hosts.indices where !hosts[idx].inkBoxes.isEmpty || !hosts[idx].inkButtons.isEmpty || !hosts[idx].questions.isEmpty {
            let panel = hosts[idx].panel
            let here = isOnDesktop(panel)
            if hosts[idx].onDesktop != here {
                hosts[idx].onDesktop = here
                if !here { resetOffer(idx) }
                if here {
                    for id in hosts[idx].questions.keys { hosts[idx].questions[id]?.since = now }
                }
                publishPlaces()
            }
            let frame = OverlayGeometry.frame(of: panel.display)
            let button = hosts[idx].inkButtons.contains { $0.contains(pointer) }
            let overInk = button || hosts[idx].inkBoxes.contains { $0.contains(pointer) }
            let point = here && overInk ? pointer : nil
            if !pressed, hosts[idx].lastPoint != point {
                panel.inkPress.openAt = nil
                if point == nil { panel.inkPress.under.leave() }
                hosts[idx].lastPoint = point
                let at = point.map { "\($0.x - frame.minX),\($0.y - frame.minY)" } ?? ""
                hosts[idx].webView.evaluateJavaScript("window.xdiveLayerBridge?.restAt?.(\(at))", completionHandler: nil)
            }
            routePress(on: hosts[idx], at: pointer, button: button, pressed: pressed, now: now)
        }
    }

    private func routePress(on host: HostedPanel, at pointer: CGPoint, button: Bool, pressed: Bool, now: Double) {
        let panel = host.panel
        let hand = panel.inkPress
        if hand.busy { return }
        var take = false
        hand.takes = false
        if host.onDesktop && !hand.passing && (!pressed || !panel.ignoresMouseEvents) {
            if !button, hand.openAt == pointer, !host.questions.values.contains(where: { $0.place.contains(pointer) }) {
                hand.takes = hand.under.mayTake(at: pointer, pressed: pressed, taking: !panel.ignoresMouseEvents) { [weak self, weak panel] in
                    guard let self, let host = self.hosts.first(where: { $0.panel === panel }),
                          host.lastPoint == pointer, !self.isInteractive, !self.hidden else { return }
                    self.routePress(on: host, at: pointer, button: host.inkButtons.contains { $0.contains(pointer) },
                                    pressed: self.isPressed(), now: self.clock())
                }
            }
            take = button || hand.takes
            for question in host.questions.values where question.place.contains(pointer) {
                // A new question can lie over an older one.
                take = now - question.since >= 0.5
                if !take { break }
            }
        }
        if panel.ignoresMouseEvents == take { panel.ignoresMouseEvents = !take }
    }

    // MARK: - Interactive Mode (Click-Through ↔ Drawing/Editing)

    /// Takes the pen out or puts it away.
    public func toggleInteractive() {
        setInteractive(!isInteractive)
    }

    /// Switches every display's Screen-Layer panel between click-through (`false`) and interactive (`true`)
    /// without ever activating the application or stealing focus from the user's active window.
    public func setInteractive(_ interactive: Bool, notifyWebView: Bool = true) {
        let changed = isInteractive != interactive
        isInteractive = interactive
        for idx in hosts.indices {
            hosts[idx].panel.inkPress.reset()
            hosts[idx].inkButtons = []
            hosts[idx].lastPoint = nil
        }
        let pointerAppKit = NSEvent.mouseLocation
        let keyHost = hosts.first(where: { $0.panel.frame.contains(pointerAppKit) }) ?? hosts.first
        for host in hosts {
            host.panel.applyInteractiveMode(interactive)
            if changed { installBootScript(in: host.webView.configuration.userContentController, on: host.panel.display) }
            guard opensWindows else { continue }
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
                host.webView.removeAllToolTips()  // nothing tells it that your pointer left
            }
        }
        publishPlaces()
        if interactive { installEscapeMonitor() } else { removeEscapeMonitor() }
        if interactive { hosts.forEach(tellTaken) }
        if notifyWebView { tellInteractive() }
        if changed {
            if !interactive { leftAt = clock() }
            else { receiverScript = nil }
            onInteractiveChanged?(interactive)
            if interactive { onReceiverNeeded?() }
        }
    }

    /// One Esc reaches both the panel and the input tap, in either order. True: this one was for the drawing.
    public func escapeLeaves(_ keyTime: UInt64? = nil) -> Bool {
        if escapePutsInkBack(keyTime) { return true }
        guard isInteractive else { return clock() - leftAt < 0.3 }
        setInteractive(false)
        return true
    }

    func escapePutsInkBack(_ keyTime: UInt64?) -> Bool {
        if let keyTime, keyTime == putInkBackWithKey { return true }
        guard putInkBack() else { return false }
        putInkBackWithKey = keyTime
        return true
    }

    @discardableResult
    private func putInkBack() -> Bool {
        guard let owner = holdingInk ?? hosts.first(where: { $0.panel.inkPress.isHolding })?.webView else { return false }
        holdingInk = nil
        for host in hosts {
            if host.webView === owner { host.panel.inkPress.cancel() }
            if host.ready {
                host.webView.evaluateJavaScript("window.xdiveLayerBridge?.dismissInk?.()", completionHandler: nil)
            }
        }
        return true
    }

    private func installEscapeMonitor() {
        guard escapeMonitor == nil else { return }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isInteractive, event.keyCode == 53 else { return event }
            if let win = event.window, self.hosts.contains(where: { $0.panel === win }) {
                _ = self.escapeLeaves(event.cgEvent?.timestamp)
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
    @MainActor func editInk(_ by: String, edit: JSONValue, display: UInt32) async -> JSONValue? {
        guard !hidden, !isPaused, visibleToModel, let host = hosts.first(where: { $0.ready && $0.panel.display.id == display }),
              let result = try? await host.webView.callAsyncJavaScript("return window.xdiveLayerBridge.editInk(by, edit)",
                arguments: ["by": by, "edit": edit.anyValue], contentWorld: .page),
              let data = try? JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed])
        else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    private static func waitingRowIntersects(_ row: [String: Any], area: CGRect) -> Bool {
        var box = CGRect.null
        if let lines = row["lines"] as? [[[Double]]] {
            for stroke in lines {
                for pt in stroke where pt.count >= 2 {
                    box = box.union(CGRect(x: pt[0], y: pt[1], width: 0, height: 0))
                }
            }
        }
        if let areas = row["areas"] as? [[Double]] {
            for rect in areas where rect.count >= 4 {
                box = box.union(CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3]))
            }
        }
        if let labels = row["labels"] as? [[Any]] {
            for label in labels where label.count >= 4 {
                guard let x = (label[1] as? NSNumber)?.doubleValue, let y = (label[2] as? NSNumber)?.doubleValue else { continue }
                let w = label.count >= 5 ? (label[4] as? NSNumber)?.doubleValue ?? 0 : 0
                let h = label.count >= 6 ? (label[5] as? NSNumber)?.doubleValue ?? 0 : 0
                box = box.union(CGRect(x: x, y: y, width: w, height: h))
            }
        }
        return !box.isNull && area.contains(CGPoint(x: box.midX, y: box.midY))
    }

    @MainActor func clearInk(_ by: String, ids: [String], area: [Double]?) async -> Int {
        var count = 0
        let box = area.flatMap { $0.count == 4 ? CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) : nil }
        let pending = waitingOrder.filter { id in
            guard let row = waitingInk[id], row["save"] as? Bool == true else { return false }
            guard (by.isEmpty ? row["cover"] as? Bool != true : row["by"] as? String == by),
                  ids.isEmpty || ids.contains(id) else { return false }
            guard let box else { return true }
            return Self.waitingRowIntersects(row, area: box)
        }
        for id in pending { waitingInk[id] = nil }
        waitingOrder.removeAll { waitingInk[$0] == nil }
        count = pending.count
        if hosts.contains(where: { !$0.ready }),
           let byJSON = Self.encodeJSONString(by), let idsJSON = Self.encodeJSON(ids),
           let areaJSON = area.flatMap(Self.encodeJSON) {
            pendingScripts.append("window.xdiveLayerBridge?.clearInk(\(byJSON), \(idsJSON), \(areaJSON));")
        } else if hosts.contains(where: { !$0.ready }), area == nil,
                  let byJSON = Self.encodeJSONString(by), let idsJSON = Self.encodeJSON(ids) {
            pendingScripts.append("window.xdiveLayerBridge?.clearInk(\(byJSON), \(idsJSON));")
        }
        for host in hosts where host.ready {
            let raw = try? await host.webView.callAsyncJavaScript("return window.xdiveLayerBridge.clearInk(by, ids, area.length === 4 ? area : undefined)",
                arguments: ["by": by, "ids": ids, "area": area ?? []], contentWorld: .page)
            count = max(count, raw as? Int ?? 0)
        }
        return count
    }

    // A page may still be loading. Coalesce motion by mark instead of putting
    // sixty scripts per second in the bounded queue used by other controls.
    private var waitingInk: [String: [String: Any]] = [:]
    private var waitingOrder: [String] = []

    func inkFrame(_ rows: [[String: Any]]) {
        guard let json = Self.encodeJSON(rows) else { return }
        for host in hosts where host.ready {
            host.webView.evaluateJavaScript("window.xdiveLayerBridge?.inkFrame(\(json));", completionHandler: nil)
        }
        // A replacement page needs geometry even if the last delta was sent to a ready page.
        let delivered = !hosts.isEmpty && hosts.allSatisfy(\.ready)
        for row in rows {
            guard let id = row["id"] as? String else { continue }
            if row["gone"] as? Bool == true || (delivered && row["save"] as? Bool == true) {
                waitingInk[id] = nil
                waitingOrder.removeAll { $0 == id }
            } else {
                if waitingInk[id] == nil { waitingOrder.append(id) }
                waitingInk[id, default: [:]].merge(row) { _, next in next }
            }
        }
    }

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
        /// The names we know even before the drawing bar opens.
        public var names: [String: String] = [:]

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

    // A page still loading gets the current pen at startup. Replaying earlier changes would wake the sound card.
    private func tellInteractive(excluding sender: WKWebView? = nil) {
        for host in hosts where host.ready && host.webView !== sender {
            host.webView.evaluateJavaScript(Self.scriptForSetInteractive(isInteractive), completionHandler: nil)
        }
    }

    private func evaluateInAll(_ script: String) {
        guard !hosts.isEmpty else {
            queueScript(script)
            return
        }
        var anyPending = false
        for host in hosts {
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

    /// What the menu bar and the Dock take at each edge of a screen: top, right, bottom, left.
    static func taken(of frame: CGRect, visible: CGRect) -> [CGFloat] {
        [frame.maxY - visible.maxY, frame.maxX - visible.maxX, visible.minY - frame.minY, visible.minX - frame.minX]
    }

    /// The drawing bar and the sheet stand beside the Dock, wherever it is by now.
    private func tellTaken(_ host: HostedPanel) {
        guard let screen = Displays.screen(for: host.panel.display.id) else { return }
        let taken = Self.taken(of: screen.frame, visible: screen.visibleFrame)
        host.webView.evaluateJavaScript("window.xdiveLayerBridge?.setTaken(\(taken))", completionHandler: nil)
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
        // A late finish from the bundled page must not take ink meant for the live page.
        if hosts[idx].loadedLiveService && webView.url?.isFileURL == true { return }
        begin(idx)
    }

    /// The page can hear the app now.
    private func begin(_ idx: Int) {
        let webView = hosts[idx].webView
        (hosts[idx].ready, hosts[idx].isStillThere) = (true, false)
        tellTaken(hosts[idx])
        if hosts.count > 1 { tellInkHistory() }
        // Synchronize initial click-through/interactive state (overrides screen-layer-host boot default).
        webView.evaluateJavaScript(soundScript, completionHandler: nil)
        webView.evaluateJavaScript(Self.scriptForSetInteractive(isInteractive), completionHandler: nil)
        if let theme = lastAppliedTheme, let script = Self.scriptForSetTheme(theme) {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
        webView.evaluateJavaScript(Self.scriptForSetPointerStyle(lastAppliedPointerStyle), completionHandler: nil)
        if let makers { webView.evaluateJavaScript(Self.scriptForMakers(makers), completionHandler: nil) }
        if !currentPlacedItems.isEmpty, let script = Self.scriptForPlacedItems(currentPlacedItems) {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
        if !waitingOrder.isEmpty, let json = Self.encodeJSON(waitingOrder.compactMap({ waitingInk[$0] })) {
            webView.evaluateJavaScript("window.xdiveLayerBridge?.inkFrame(\(json));", completionHandler: nil)
        }
        for script in pendingScripts {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
        if let receiverScript { webView.evaluateJavaScript(receiverScript, completionHandler: nil) }
        restoreUnsaved()
        if hosts.allSatisfy(\.ready) {
            waitingInk = waitingInk.filter { $0.value["save"] as? Bool != true }
            waitingOrder.removeAll { waitingInk[$0] == nil }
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
              hosts[idx].loadedLiveService,
              let fallback = Self.bundledFallbackURL() else {
            return
        }
        hosts[idx].loadedLiveService = false
        if hosts[idx].isStillThere {
            // The page before never went, and has all you made.
            unsaved[hosts[idx].panel.display.id] = nil
            begin(idx)
        } else {
            hosts[idx].ready = false
            webView.loadFileURL(fallback, allowingReadAccessTo: fallback.deletingLastPathComponent())
        }
        loadLiveServiceIfReachable()
    }

    /// macOS ended the page's process. The service still has everything that was on it.
    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let idx = hosts.firstIndex(where: { $0.webView === webView }) else { return }
        hosts[idx].ready = false
        clearPlaces(idx)
        webView.reload()
    }

    /// Each page keeps the work of a step. Only the desk keeps their order.
    @MainActor private func inkStep(_ payload: [String: Any], from page: WKWebView) {
        let step = (payload["key"] as? Int).map { InkStep(page: page, key: $0) }
        switch payload["command"] as? String {
        case "remember":
            guard let step else { return }
            inkDone.append(step)
            for stale in inkUndone { stale.run("forget") }
            inkUndone.removeAll()
        case "restore":
            guard let step, let index = inkDone.firstIndex(of: step) else { return }
            inkUndone.append(inkDone.remove(at: index))
            step.run("back")
        case "back":
            if let last = inkDone.popLast() {
                step?.run("forget")
                inkUndone.append(last)
                last.run("back")
            } else if let step {
                inkUndone.append(step)
                step.run("back")
            }
        case "again":
            guard let last = inkUndone.popLast() else { return }
            inkDone.append(last)
            last.run("again")
        default: return
        }
        tellInkHistory()
    }

    private func tellInkHistory() {
        for host in hosts where host.ready {
            host.webView.evaluateJavaScript(
                "window.xdiveLayerBridge?.inkHistory?.(\(!inkDone.isEmpty),\(!inkUndone.isEmpty))", completionHandler: nil)
        }
    }

    // MARK: - Incoming JS → Swift Messages

    @MainActor public func handleScriptMessage(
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
        case "decision:respond" where hosts.contains { $0.webView === webView && $0.panel.isPressedByAI }:
            return
        case "ink:taken":
            guard !hidden, hosts.contains(where: { $0.webView === webView && !$0.panel.isPressedByAI }),
                  let ids = payload["ids"] as? [String], !ids.isEmpty else { return }
            let batches = Set(payload["batches"] as? [String] ?? [])
            onInkTaken?(Set(ids), batches)
            for id in ids { waitingInk[id] = nil }
            waitingOrder.removeAll { waitingInk[$0] == nil }
            return
        case "mark:operation":
            // The service also sends it back. Each page accepts a name just once, even without the service.
            if hosts.count > 1, let operation = payload["operation"] as? [String: Any],
               let script = Self.scriptForPushOperation(operation) {
                for host in hosts where host.webView !== webView && host.ready {
                    host.webView.evaluateJavaScript(script, completionHandler: nil)
                }
            }
        case "ink:step":
            guard !hidden, hosts.count > 1, let webView,
                  hosts.contains(where: { $0.ready && $0.webView === webView }) else { return }
            inkStep(payload, from: webView)
            return
        case "ink:carry":
            guard !hidden, let from = hosts.first(where: { $0.webView === webView && $0.ready }), !from.panel.isPressedByAI,
                  let json = Self.encodeJSON(payload) else { return }
            if payload["refs"] != nil { holdingInk = from.webView }
            if payload["refs"] == nil && payload["answer"] == nil && payload["offer"] == nil &&
                holdingInk !== from.webView { return }
            if payload["end"] as? Bool == true { holdingInk = nil }
            for host in hosts where host.webView !== webView && host.ready {
                host.webView.evaluateJavaScript("window.xdiveLayerBridge?.carryInk?.(\(json))", completionHandler: nil)
            }
            return
        case "ink:open":
            guard !hidden, let host = hosts.first(where: { $0.webView === webView }) else { return }
            let panel = host.panel
            panel.inkPress.openAt = nil
            if let x = payload["x"] as? Double, let y = payload["y"] as? Double {
                let at = CGPoint(x: panel.display.x + x, y: panel.display.y + y)
                if (isInteractive || at == host.lastPoint) && host.inkBoxes.contains(where: { $0.contains(at) }) { panel.inkPress.openAt = at }
            }
            if !isInteractive, let last = host.lastPoint {
                routePress(on: host, at: last, button: host.inkButtons.contains { $0.contains(last) }, pressed: isPressed(), now: clock())
            }
            return
        case "ink:places":
            guard !hidden, let idx = hosts.firstIndex(where: { $0.webView === webView }) else { return }
            let panel = hosts[idx].panel, frame = OverlayGeometry.frame(of: panel.display)
            let buttons = payload["buttons"] as? [[String: Any]] ?? []
            panel.inkButtonFocused = payload["focused"] as? Bool == true
            let boxes = payload["boxes"] as? [[String: Any]] ?? []
            hosts[idx].inkBoxes = boxes.prefix(40).compactMap(Self.place)
                .map { $0.offsetBy(dx: frame.minX, dy: frame.minY).intersection(frame) }
                .filter { !$0.isEmpty }
            hosts[idx].onDesktop = isOnDesktop(panel)
            hosts[idx].inkButtons = isInteractive || !hosts[idx].onDesktop ? [] : buttons.compactMap(Self.place)
                .map { $0.offsetBy(dx: frame.minX, dy: frame.minY).intersection(frame) }
                .filter { !$0.isEmpty && $0.width <= 360 && $0.height <= 80 }
            let last = hosts[idx].lastPoint
            if hosts[idx].inkBoxes.isEmpty && hosts[idx].inkButtons.isEmpty { hosts[idx].lastPoint = nil }
            if !isInteractive && hosts[idx].inkButtons.isEmpty && hosts[idx].questions.isEmpty && !panel.inkPress.busy { panel.ignoresMouseEvents = true }
            publishPlaces()
            // A button can arrive or move before the next pointer tick.
            if !isInteractive, let last {
                let button = hosts[idx].inkButtons.contains { $0.contains(last) }
                routePress(on: hosts[idx], at: last, button: button, pressed: isPressed(), now: clock())
            }
            return
        case "decision:places":
            guard !hidden, let idx = hosts.firstIndex(where: { $0.webView === webView }) else { return }
            questions(payload["cards"] as? [[String: Any]] ?? [], on: idx)
        case "drawing:new":
            guard let webView, let isNew = payload["isNew"] as? Bool else { return }
            newOn.removeAll { $0 === webView }
            if isNew { newOn.append(webView) }
        case "drawing:give":
            guard let drawing = Self.readDrawing(payload) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let ready = await lookingUnder(drawing)
                onGive?(ready)
            }
        case "page:there":
            pages.show(payload)
        case "page:gone":
            if let id = payload["id"] as? String { pages.remove(id) }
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
                    tellInteractive(excluding: webView)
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
