import AppKit
import WebKit
import XdiveCore

/// A page lives in an ordinary window. The drawing layer knows where it stands.
@MainActor final class ShownPages {
    private weak var layer: ScreenLayerHostController?
    private var shown: [String: ShownPage] = [:]
    var windows: [String: NSWindow] { shown.mapValues(\.window) }
    var busy = { ShownPages.sincePress() < 15 }
    /// A page doesn't wait longer than this for your sheet to lie on it.
    var sheetSeconds = 2.0
    private let port: Int

    init(layer: ScreenLayerHostController) {
        self.layer = layer
        port = ScreenLayerHostController.serviceURL().port ?? 80
    }

    static func sincePress() -> Double {
        [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].map {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0)
        }.min() ?? .infinity
    }

    static func frame(_ place: CGRect, mainHeight: CGFloat, visible: CGRect) -> CGRect {
        let w = min(place.width, visible.width), h = min(place.height, visible.height)
        return CGRect(x: min(max(place.minX, visible.minX), visible.maxX - w),
                      y: min(max(mainHeight - place.maxY, visible.minY), visible.maxY - h), width: w, height: h)
    }

    static func corner(_ frame: CGRect, in visible: CGRect) -> CGRect {
        let width = min(300, visible.width - 40, (visible.height - 40) * frame.width / frame.height)
        return CGRect(x: visible.maxX - 20 - width, y: visible.minY + 20, width: width, height: width * frame.height / frame.width)
    }

    static func allows(_ url: URL, port: Int) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty, url.user == nil, url.password == nil else { return false }
        if url.scheme?.lowercased() == "https" { return true }
        guard url.scheme?.lowercased() == "http", host == "127.0.0.1" || host == "localhost" else { return false }
        guard (url.port ?? 80) == port else { return true }
        let path = url.path(percentEncoded: true)
        guard host == "127.0.0.1", path.hasPrefix("/shown/"), let decoded = path.removingPercentEncoding,
              !decoded.contains("\\"), !decoded.contains("%") else { return false }
        return !decoded.split(separator: "/").contains { $0 == ".." || $0 == "." }
    }

    enum Way { case here, browser, nowhere }

    /// What you press opens in your own browser when it leads away from the page. What a page carries inside itself stays.
    static func way(_ url: URL, from page: URL?, isInside: Bool, isPressed: Bool, port: Int) -> Way {
        let kind = url.scheme?.lowercased() ?? ""
        if isInside, ["about", "blob", "data"].contains(kind) { return .here }
        let leaves = url.host != page?.host || url.port != page?.port
        if isPressed, leaves, ["http", "https", "mailto", "tel"].contains(kind) { return .browser }
        return allows(url, port: port) ? .here : .nowhere
    }

    /// One version of a page, and where the AI works on it.
    struct Version {
        let url: URL, source: String, number: Int, isNew: Bool
    }

    /// The same page may be told more than once. An older version comes when an AI takes its last step back.
    func show(_ item: [String: Any]) {
        guard let layer, let id = item["id"] as? String, !id.isEmpty,
              let address = item["url"] as? String, let url = URL(string: address), Self.allows(url, port: port),
              let number = item["version"] as? Int, number > 0, let isNew = item["isNew"] as? Bool,
              let place = ScreenLayerHostController.place(item), let title = item["title"] as? String else { return }
        let version = Version(url: url, source: item["source"] as? String ?? address, number: number, isNew: isNew)
        if let page = shown[id] {
            page.window.title = title
            if number != page.asked.number { page.replace(version) } else if page.isStanding || page.isDown {
                // The layer's page was made anew, and takes for granted that each window stands.
                layer.stands(id, version: page.isStanding ? page.shows?.number : nil)
            }
            return
        }
        let display = OverlayGeometry.display(for: CGPoint(x: place.midX, y: place.midY), in: Displays.all()) ?? Displays.main
        let height = Displays.main.heightPt
        let visible = Displays.screen(for: display.id)?.visibleFrame ?? OverlayGeometry.appKitFrame(of: display, mainHeight: height)
        let frame = Self.frame(place, mainHeight: height, visible: visible)
        let small = isNew && !layer.isInteractive && busy()
        let page = ShownPage(version, frame: frame, corner: small ? Self.corner(frame, in: visible) : nil, port: port)
        shown[id] = page
        page.window.title = title
        page.closed = { [weak self] in
            guard let self, self.shown.removeValue(forKey: id) != nil else { return }
            self.layer?.removeItem(id: id)
        }
        page.changed = { [weak layer] before, after in
            if before.origin != after.origin { layer?.moveItem(id: id, to: after.origin) }
            if before.size != after.size { layer?.resizeItem(id: id, to: after.size) }
        }
        page.comes = { [weak self, weak page] in
            guard let page, let layer = self?.layer else { return }
            page.isSoft = !layer.isInteractive
            guard layer.opensWindows else { return }
            if isNew { page.window.orderFrontRegardless() } else { page.window.orderBack(nil) }
        }
        page.landed = { [weak self, weak page] in
            guard let self, let page, self.shown[id] === page, let shows = page.shows else { return }
            self.layer?.landed(id, version: shows.number, isNew: shows.isNew)
        }
        page.isMissing = { [weak self] in self?.layer?.stands(id, version: nil) }
        page.loudness = layer.loudness
        page.begin(sheet: isNew && number == 1 ? item["sheet"] as? [String: Any] : nil, within: sheetSeconds)
    }

    func setLoudness(_ share: Double) {
        for page in shown.values { page.loudness = share }
    }

    func remove(_ id: String) {
        shown.removeValue(forKey: id)?.window.close()
    }

    /// Only a page you can see may stand in for the screen below a drawing.
    func under(_ place: CGRect) async -> (picture: Data, page: Version, id: String)? {
        guard !shown.isEmpty else { return nil }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        for info in windows ?? [] {
            guard info[kCGWindowLayer as String] as? Int == 0, info[kCGWindowAlpha as String] as? Double != 0, let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.contains(CGPoint(x: place.midX, y: place.midY)) else { continue }
            guard let number = info[kCGWindowNumber as String] as? Int,
                  let (id, page) = shown.first(where: { $0.value.window.windowNumber == number }),
                  !page.small, let shows = page.shows else { return nil }
            let part = frame.intersection(place)
            guard part.width * part.height > place.width * place.height / 2 else { return nil }
            let config = WKSnapshotConfiguration()
            config.rect = part.offsetBy(dx: -frame.minX, dy: -frame.minY)
            guard let image = try? await page.web.takeSnapshot(configuration: config), page.shows?.number == shows.number,
                  let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return nil }
            return (png, shows, id)
        }
        return nil
    }
}

/// Nothing on the page has a way to talk to the app. Only the sheet that ships with it does.
@MainActor private final class SheetMessages: NSObject, WKScriptMessageHandler {
    weak var page: ShownPage?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
        page?.hear(body)
    }
}

/// The first press counts, also while another program is in front: you rub, and it opens.
private final class PressedAtOnce: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor private final class ShownPage: NSObject, NSWindowDelegate, WKNavigationDelegate {
    let window: NSWindow
    let web: WKWebView
    private let port: Int
    /// The newest version an AI laid down, the one that is loading, and the one you see.
    private(set) var asked: ShownPages.Version
    private var coming: ShownPages.Version?
    private(set) var shows: ShownPages.Version?
    private(set) var small: Bool
    private let full: CGRect
    private var last: CGRect
    var closed: (() -> Void)?
    var changed: ((CGRect, CGRect) -> Void)?
    /// Its window may take its place on the screen, still clear, and then you see this version.
    var comes: (() -> Void)?
    var landed: (() -> Void)?
    /// It was asked for a few times, and nobody answers.
    var isMissing: (() -> Void)?
    var isDown: Bool { tries >= 3 && shows == nil }
    var isStanding: Bool { shows != nil && window.alphaValue == 1 }

    private let top = PageTop()
    private let coverAgain = NSButton()
    private let press = PagePress()
    private var sheet: WKWebView?
    var loudness = 0.0 {
        didSet {
            guard let sheet else { return }
            installSound(in: sheet.configuration.userContentController)
            sheet.evaluateJavaScript(soundScript, completionHandler: nil)
        }
    }
    private var soundScript: String {
        "window.__xdiveInitialLoudness = \(loudness); window.xdiveSheet?.setLoudness?.(\(loudness));"
    }
    private func installSound(in controller: WKUserContentController) {
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: soundScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }
    private var paper: [String: Any]?
    private var timeout: Task<Void, Never>?
    private var waiting: Task<Void, Never>?
    /// What happens if the page isn't there by then.
    private var later: Task<Void, Never>?
    private var tries = 0
    private var loaded = false
    private var isThere = false
    /// While you draw, your own sheet still lies where the window comes, so it changes without a blink.
    var isSoft = true
    private var ran = false
    private var open = 0.0
    private var scroll: [Double]?

    init(_ version: ShownPages.Version, frame: CGRect, corner: CGRect?, port: Int) {
        (self.port, asked) = (port, version)
        (full, small, last) = (frame, corner != nil, OwnControls.shared(frame))
        window = NSWindow(contentRect: corner ?? frame, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        let setup = WKWebViewConfiguration()
        setup.websiteDataStore = .nonPersistent()
        setup.mediaTypesRequiringUserActionForPlayback = []
        setup.preferences.javaScriptCanOpenWindowsAutomatically = false
        web = PressedAtOnce(frame: CGRect(origin: .zero, size: frame.size), configuration: setup)
        super.init()
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.isMovable = true
        window.contentView = top
        window.setFrame(corner ?? frame, display: false)
        window.alphaValue = 0
        takesPresses(false)
        window.delegate = self
        web.navigationDelegate = self
        web.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        top.addSubview(web)
        top.hover = { [weak self] in self?.buttons() }
        coverAgain.image = NSImage(systemSymbolName: "doc", accessibilityDescription: "Cover it again")
        coverAgain.imagePosition = .imageOnly
        coverAgain.title = ""
        coverAgain.toolTip = "Cover it again"
        coverAgain.isBordered = false
        coverAgain.target = self
        coverAgain.action = #selector(cover)
        top.addSubview(coverAgain)
        press.onPress = { [weak self] event in
            guard let self else { return }
            if self.small { self.grow() } else { self.window.performDrag(with: event) }
        }
        top.addSubview(press, positioned: .below, relativeTo: coverAgain)
        layout()
    }

    /// Nobody sees the window before the page is in it and your sheet lies on it. Until then your drawing stays where it is.
    private func arrive() {
        guard loaded, paper == nil, let coming, coming.number != shows?.number else { return }
        shows = coming
        if isThere {
            landed?()
            return
        }
        isThere = true
        comes?()
        // A picture that is made still has to reach the screen. A window nobody can see gets no turn to paint, and then the time counts.
        (sheet ?? web).callAsyncJavaScript("await new Promise(done => { requestAnimationFrame(() => requestAnimationFrame(done)); setTimeout(done, 300) })",
                                           arguments: [:], in: nil, in: .defaultClient) { [weak self] _ in self?.land() }
    }

    private func land() {
        let isSeen: @MainActor () -> Void = { [weak self] in
            self?.landed?()
            self?.run()
            Task { [weak self] in
                // You may be about to press what stood here until now. For a moment your press still goes there.
                try? await Task.sleep(for: .seconds(0.6))
                self?.takesPresses(true)
            }
        }
        guard isSoft else {
            window.alphaValue = 1
            return isSeen()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            window.animator().alphaValue = 1
        } completionHandler: { Task { @MainActor in isSeen() } }
    }

    private func takesPresses(_ takes: Bool) {
        window.ignoresMouseEvents = !takes
        OwnWindows.set(window.windowNumber, ignoresMouseEvents: !takes)
    }

    private func buttons() {
        let hide = small || !top.over
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(kind)?.isHidden = hide
        }
        coverAgain.isHidden = hide || sheet?.isHidden != true
    }

    private func layout() {
        // Page and sheet stay at their full size even when only a little picture of them shows.
        if small { top.bounds.size = full.size }
        let bounds = top.bounds
        web.frame = bounds
        web.alphaValue = paper != nil || (small && sheet != nil) ? 0 : 1
        sheet?.frame = bounds
        press.frame = small ? bounds : CGRect(x: 0, y: bounds.maxY - 12, width: bounds.width, height: 12)
        coverAgain.frame = CGRect(x: 72, y: bounds.maxY - 25, width: 24, height: 24)
        buttons()
    }

    func begin(sheet what: [String: Any]?, within seconds: Double) {
        if let what, let file = Bundle.xdiveClient.file("sheet.html", in: "ScreenLayer") {
            paper = what
            let config = WKWebViewConfiguration(), messages = SheetMessages()
            config.mediaTypesRequiringUserActionForPlayback = []
            installSound(in: config.userContentController)
            messages.page = self
            config.websiteDataStore = .nonPersistent()
            config.userContentController.add(messages, name: "xdiveSheet")
            let view = PressedAtOnce(frame: top.bounds, configuration: config)
            view.setValue(false, forKey: "drawsBackground")
            view.underPageBackgroundColor = .clear
            view.navigationDelegate = self
            sheet = view
            top.addSubview(view, positioned: .below, relativeTo: press)
            window.initialFirstResponder = view
            view.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
            timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled { self?.uncover() }
            }
            layout()
        } else { uncover() }
        load()
    }

    private func load() {
        later?.cancel()
        (coming, loaded) = (asked, false)
        web.load(URLRequest(url: asked.url, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    private func failed(_ view: WKWebView, _ error: Error) {
        if view === sheet { return uncover() }
        let error = error as NSError
        guard view === web, error.domain == NSURLErrorDomain, error.code != NSURLErrorCancelled else { return }
        again()
    }

    /// The server an AI runs for its page may still be starting, or the page broke down. It's asked again, each time after a longer wait.
    private func again() {
        let wait = min(30, 0.5 * pow(2, Double(tries)))
        tries += 1
        if tries == 3, isDown { isMissing?() }
        after(wait) { $0.load() }
    }

    private func after(_ seconds: Double, _ then: @escaping @MainActor (ShownPage) -> Void) {
        later?.cancel()
        later = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled, let self { then(self) }
        }
    }

    private func uncover() {
        timeout?.cancel()
        waiting?.cancel()
        paper = nil
        sheet?.removeFromSuperview()
        sheet = nil
        window.initialFirstResponder = web
        layout()
        tell(small ? 0 : 1)
        arrive()
    }

    private func grow() {
        press.onPress = nil
        let finish: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.small = false
            self.top.bounds.size = self.top.frame.size
            self.layout()
            self.press.onPress = { [weak self] in self?.window.performDrag(with: $0) }
            self.window.makeFirstResponder(self.sheet ?? self.web)
            if self.sheet == nil { self.tell(1) } else { self.run() }
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            window.setFrame(full, display: true)
            finish()
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.35
                window.animator().setFrame(full, display: true)
            } completionHandler: { Task { @MainActor in finish() } }
        }
    }

    /// A newer one slips in where the old one was. Under a sheet you haven't rubbed free yet nobody sees it change.
    func replace(_ version: ShownPages.Version) {
        (asked, tries) = (version, 0)
        web.evaluateJavaScript("[scrollX,scrollY]") { [weak self] value, _ in
            guard let self, self.asked.number == version.number else { return }
            self.scroll = value as? [Double]
            self.load()
        }
    }

    /// A page that answered may take its time with its pictures. After two seconds you see it all the same.
    func webView(_ view: WKWebView, didCommit navigation: WKNavigation!) {
        if view === web { after(2) { $0.finished() } }
    }

    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(view, error) }
    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(view, error) }
    func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
        if view === web { again() } else { uncover() }
    }

    private func finished() {
        later?.cancel()
        loaded = true
        if let scroll, scroll.count == 2 {
            web.evaluateJavaScript("window.scrollTo(\(scroll[0]),\(scroll[1]))", completionHandler: nil)
            self.scroll = nil
        }
        tell(open)
        arrive()
        run()
    }

    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
        if view === web {
            finished()
        } else if view === sheet, let paper {
            view.evaluateJavaScript(soundScript, completionHandler: nil)
            view.callAsyncJavaScript("await window.xdiveSheet.show(paper); return true", arguments: ["paper": paper],
                                     in: nil, in: .page) { [weak self, weak view] result in
                guard let self, let view, view === self.sheet else { return }
                guard case .success = result else { return self.uncover() }
                self.timeout?.cancel()
                self.paper = nil
                self.layout()
                self.arrive()
            }
        }
    }

    private func run() {
        guard isThere, !small, !ran, let sheet, !sheet.isHidden else { return }
        let moved = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved)
        if min(moved, ShownPages.sincePress()) < 5 {
            ran = true
            sheet.evaluateJavaScript("void window.xdiveSheet.run()", completionHandler: nil)
        } else {
            waiting = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { self?.run() }
            }
        }
    }

    @objc private func cover() {
        guard let sheet, !small else { return }
        sheet.isHidden = false
        buttons()
        tell(0)
        sheet.evaluateJavaScript("window.xdiveSheet.cover()", completionHandler: nil)
        window.makeFirstResponder(sheet)
    }

    func hear(_ body: [String: Any]) {
        guard let sheet, !sheet.isHidden, !small, let share = body["open"] as? Double, (0...1).contains(share) else { return }
        tell(share)
        guard share == 1 else { return }
        sheet.isHidden = true
        buttons()
        window.makeFirstResponder(web)
    }

    private func tell(_ share: Double) {
        if (share == 0) != (open == 0) { web.setAllMediaPlaybackSuspended(share == 0, completionHandler: nil) }
        open = share
        web.evaluateJavaScript("window.postMessage({open:\(share)}, '*')", completionHandler: nil)
    }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if view === sheet {
            return url == Bundle.xdiveClient.file("sheet.html", in: "ScreenLayer") ? .allow : .cancel
        }
        let isApart = action.targetFrame == nil
        switch ShownPages.way(url, from: view.url, isInside: action.targetFrame?.isMainFrame == false,
                              isPressed: isApart || action.navigationType == .linkActivated, port: port) {
        case .here where isApart: view.load(action.request)
        case .here: return .allow
        case .browser: NSWorkspace.shared.open(url)
        case .nowhere: break
        }
        return .cancel
    }

    /// Check the final address too, in case the server sent the page somewhere else.
    func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard let url = response.response.url else { return .cancel }
        if view === sheet { return url == Bundle.xdiveClient.file("sheet.html", in: "ScreenLayer") ? .allow : .cancel }
        return ShownPages.way(url, from: view.url, isInside: !response.isForMainFrame, isPressed: false, port: port) == .here ? .allow : .cancel
    }

    func windowDidMove(_ notification: Notification) { report() }
    func windowDidResize(_ notification: Notification) { layout(); report() }
    private func report() {
        guard !small else { return }
        let place = OwnControls.shared(window.frame)
        changed?(last, place)
        last = place
    }
    func windowWillClose(_ notification: Notification) {
        [timeout, waiting, later].forEach { $0?.cancel() }
        web.stopLoading()
        web.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        sheet?.stopLoading()
        closed?()
    }
}

@MainActor private final class PageTop: NSView {
    var hover: (() -> Void)?
    private(set) var over = false
    private var band: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let band { removeTrackingArea(band) }
        let area = NSTrackingArea(rect: CGRect(x: 0, y: bounds.maxY - 44, width: bounds.width, height: 44),
                                  options: [.activeAlways, .mouseEnteredAndExited], owner: self, userInfo: nil)
        band = area
        addTrackingArea(area)
    }
    override func mouseEntered(with event: NSEvent) { over = true; hover?() }
    override func mouseExited(with event: NSEvent) { over = false; hover?() }
}

/// A press anywhere on the small sheet, or in the top twelve points of the full window.
@MainActor private final class PagePress: NSView {
    var onPress: ((NSEvent) -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onPress?(event) }
}
