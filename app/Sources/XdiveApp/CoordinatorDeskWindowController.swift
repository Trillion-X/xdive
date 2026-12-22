import AppKit
import Combine
import Foundation
import SwiftUI
import WebKit
import XdiveClient
import XdiveCore

// MARK: - Non-Activating Floating Coordinator Desk Panel

/// Floating, non-activating `NSPanel` mirroring `SurfaceViewerPanel` so Jibran can converse,
/// approve `DecisionCard` prompts, and jump to worker surfaces without stealing focus from
/// the active foreground application.
final class CoordinatorDeskPanel: NSPanel {
    static let compactSize = NSSize(width: 380, height: 420)
    static let expandedSize = NSSize(width: 480, height: 600)
    static let minimumSize = NSSize(width: 340, height: 320)

    init(contentViewController: NSViewController) {
        super.init(
            contentRect: NSRect(origin: .zero, size: Self.compactSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.contentViewController = contentViewController
        title = ""
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        sharingType = .readOnly
        minSize = Self.minimumSize
    }
}

/// `WKWebView` subclass that accepts the very first click even before the floating panel is key.
final class CoordinatorDeskWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

/// Weak wrapper avoiding a retain cycle between `WKUserContentController` and `CoordinatorDeskWindowController`.
private final class WeakDeskScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: CoordinatorDeskWindowController?

    init(delegate: CoordinatorDeskWindowController) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        Task { @MainActor [weak self] in
            self?.delegate?.handleScriptMessage(name: message.name, body: message.body)
        }
    }
}

private struct CoordinatorDeskWebViewHost: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView {
        webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

// MARK: - Minimal Translucent Floating Glass Shell + Embedded WKWebView

@MainActor
private final class CoordinatorDeskChromeModel: ObservableObject {
    @Published var isExpanded: Bool = false
}

private struct CoordinatorDeskShellView: View {
    @ObservedObject var state: AppState
    @ObservedObject var chrome: CoordinatorDeskChromeModel
    let webView: WKWebView
    let onToggleExpanded: () -> Void
    let onOpenSurfaceViewer: ([ActorSeen]) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var isVoiceLive: Bool {
        state.listening || state.live
    }

    private var strip: ActiveActors.Strip {
        ActiveActors.strip(from: state.actors, connectedNames: state.connectedActorNames)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.14)
            CoordinatorDeskWebViewHost(webView: webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            ZStack(alignment: .top) {
                shape.fill(P.popoverGlassBacking)
                LinearGradient(
                    stops: [
                        .init(color: P.glassRim.opacity(colorScheme == .dark ? 0.42 : 0.72), location: 0.0),
                        .init(color: P.glassRim.opacity(colorScheme == .dark ? 0.10 : 0.22), location: 0.18),
                        .init(color: Color.clear, location: 0.40),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)
            }
            .clipShape(shape)
        }
        .overlay(shape.strokeBorder(P.glassBorder, lineWidth: 0.75))
    }

    private var headerBar: some View {
        let iconShape = RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
        return HStack(spacing: 6) {
            Spacer().frame(width: SurfaceViewerChrome.trafficLightLeadingClearance)

            XdiveMark(size: 13)

            Text(state.coordinatorDisplayName)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(P.ink)
                .lineLimit(1)

            if !strip.visible.isEmpty {
                Text("· \(strip.visible.count) MCP")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(P.ink3)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button {
                onToggleExpanded()
            } label: {
                Image(systemName: chrome.isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(P.ink2)
                    .frame(width: 24, height: 22)
                    .background(iconShape.fill(P.glassWell))
                    .overlay(iconShape.strokeBorder(P.glassBorder, lineWidth: 0.5))
                    .contentShape(iconShape)
            }
            .buttonStyle(.plain)
            .xdiveTooltip(chrome.isExpanded ? "Compact drawer (380×420)" : "Expand drawer (480×600)")

            Button {
                onOpenSurfaceViewer(strip.visible)
            } label: {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(P.ink2)
                    .frame(width: 24, height: 22)
                    .background(iconShape.fill(P.glassWell))
                    .overlay(iconShape.strokeBorder(P.glassBorder, lineWidth: 0.5))
                    .contentShape(iconShape)
            }
            .buttonStyle(.plain)
            .xdiveTooltip("Open live actor surfaces")
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
    }
}

// MARK: - Window Controller & JS <-> Swift Bridge

@MainActor
final class CoordinatorDeskWindowController: NSObject, NSWindowDelegate, WKNavigationDelegate {
    static let messageHandlerName = ScreenLayerHostController.messageHandlerName
    static let defaultDeskURL = URL(string: "http://127.0.0.1:8765/desk")!
    static let compactSize = CoordinatorDeskPanel.compactSize
    static let expandedSize = CoordinatorDeskPanel.expandedSize
    static let menuBarAnchorGap: CGFloat = 8

    private let state: AppState
    private let chrome = CoordinatorDeskChromeModel()
    private let onOpenSurfaceViewer: ([ActorSeen]) -> Void
    private let onOpenSourceURL: (URL) -> Void

    private(set) var window: NSWindow?
    private var webView: CoordinatorDeskWebView?
    private var ready = false
    private var loadedLiveDaemon = false
    private var pendingScripts: [String] = []
    private var cancellables: Set<AnyCancellable> = []

    var isExpanded: Bool { chrome.isExpanded }

    /// Optional injectable override for unit-testing `desk:send` routing without a live socket.
    var onDeskSendOverride: ((_ text: String, _ targetActorIDs: [String]) -> Void)?
    /// Optional injectable override for unit-testing `desk:mic` routing without CoreAudio.
    var onDeskMicOverride: ((_ active: Bool) -> Void)?

    init(
        state: AppState,
        onOpenSurfaceViewer: @escaping ([ActorSeen]) -> Void,
        onOpenSourceURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        self.state = state
        self.onOpenSurfaceViewer = onOpenSurfaceViewer
        self.onOpenSourceURL = onOpenSourceURL
        super.init()
        bindState()
    }

    /// Computes a top-center floating frame anchored cleanly below the Mac menu bar,
    /// clamped inside `visibleFrame`.
    static func anchoredFrame(
        size: NSSize,
        visibleFrame: NSRect,
        topGap: CGFloat = menuBarAnchorGap,
        edgeMargin: CGFloat = 12
    ) -> NSRect {
        let clampedW = min(size.width, max(200, visibleFrame.width - edgeMargin * 2))
        let clampedH = min(size.height, max(200, visibleFrame.height - topGap - edgeMargin))
        let rawX = (visibleFrame.midX - clampedW * 0.5).rounded()
        let minX = visibleFrame.minX + edgeMargin
        let maxX = visibleFrame.maxX - edgeMargin - clampedW
        let x = minX <= maxX ? min(max(rawX, minX), maxX) : visibleFrame.minX
        let rawY = (visibleFrame.maxY - topGap - clampedH).rounded()
        let minY = visibleFrame.minY + edgeMargin
        let y = max(minY, rawY)
        return NSRect(x: x, y: y, width: clampedW, height: clampedH)
    }

    func tearDown() {
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
        window?.orderOut(nil)
        webView = nil
        window = nil
        ready = false
        loadedLiveDaemon = false
    }

    /// Resolves the live Coordinator Desk endpoint (`http://127.0.0.1:8765/desk` by default,
    /// honoring `XDIVE_SCREEN_LAYER_URL` / `~/.xdive/screen-layer-url` when configured).
    static func resolveDeskURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        ScreenLayerHostController.deskURL(home: home, environment: environment)
    }

    func toggleExpanded() {
        chrome.isExpanded.toggle()
        let targetSize = chrome.isExpanded ? Self.expandedSize : Self.compactSize
        guard let panel = window else { return }
        let current = panel.frame
        let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first
        let nextFrame: NSRect
        if let vf = screen?.visibleFrame {
            // Preserve the current horizontal center and top edge while resizing cleanly inside visibleFrame.
            let clampedW = min(targetSize.width, max(200, vf.width - 24))
            let clampedH = min(targetSize.height, max(200, vf.height - Self.menuBarAnchorGap - 12))
            let rawX = (current.midX - clampedW * 0.5).rounded()
            let minX = vf.minX + 12
            let maxX = vf.maxX - 12 - clampedW
            let x = minX <= maxX ? min(max(rawX, minX), maxX) : vf.minX
            let topY = min(current.maxY, vf.maxY - Self.menuBarAnchorGap)
            let y = max(vf.minY + 12, (topY - clampedH).rounded())
            nextFrame = NSRect(x: x, y: y, width: clampedW, height: clampedH)
        } else {
            nextFrame = NSRect(
                x: (current.midX - targetSize.width * 0.5).rounded(),
                y: (current.maxY - targetSize.height).rounded(),
                width: targetSize.width,
                height: targetSize.height
            )
        }
        panel.setFrame(nextFrame, display: true, animate: true)
    }

    func show() {
        if let existing = window {
            existing.appearance = state.appearanceMode.nsAppearance
            existing.orderFront(nil)
            state.setCoordinatorDeskVisible(true)
            probeAndUpgradeToLiveDaemon(Self.resolveDeskURL())
            syncAllStateToWebView()
            return
        }

        let wv = makeWebView()
        webView = wv

        let root = CoordinatorDeskShellView(
            state: state,
            chrome: chrome,
            webView: wv,
            onToggleExpanded: { [weak self] in
                self?.toggleExpanded()
            },
            onOpenSurfaceViewer: onOpenSurfaceViewer
        )
        let host = NSHostingController(rootView: root)
        host.safeAreaRegions = []

        let panel = CoordinatorDeskPanel(contentViewController: host)
        panel.appearance = state.appearanceMode.nsAppearance
        let initialSize = chrome.isExpanded ? Self.expandedSize : Self.compactSize
        if let vf = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            panel.setFrame(Self.anchoredFrame(size: initialSize, visibleFrame: vf), display: false)
        } else {
            panel.setContentSize(initialSize)
            panel.center()
        }
        panel.delegate = self
        panel.setAccessibilityLabel("xdive coordinator desk")
        window = panel

        // Instant first paint from bundled fallback, then upgrade seamlessly to http://127.0.0.1:8765/desk.
        let targetDeskURL = Self.resolveDeskURL()
        if let fallback = ScreenLayerHostController.bundledDeskFallbackURL() {
            wv.loadFileURL(fallback, allowingReadAccessTo: fallback.deletingLastPathComponent())
            probeAndUpgradeToLiveDaemon(targetDeskURL)
        } else {
            loadedLiveDaemon = true
            wv.load(URLRequest(url: targetDeskURL))
        }

        panel.orderFront(nil)
        state.setCoordinatorDeskVisible(true)
    }

    func toggle() {
        if let existing = window, existing.isVisible {
            close()
        } else {
            show()
        }
    }

    func close() {
        window?.orderOut(nil)
        state.setCoordinatorDeskVisible(false)
    }

    private func makeWebView() -> CoordinatorDeskWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(WeakDeskScriptMessageHandler(delegate: self), name: Self.messageHandlerName)
        let wv = CoordinatorDeskWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = self
        wv.setValue(false, forKey: "drawsBackground")
        return wv
    }

    private func bindState() {
        state.$actors
            .receive(on: RunLoop.main)
            .sink { [weak self] actors in
                self?.syncActors(actors)
            }
            .store(in: &cancellables)

        state.$listening
            .combineLatest(state.$live, state.$label)
            .receive(on: RunLoop.main)
            .sink { [weak self] listening, live, label in
                self?.syncVoiceState(listening: listening, live: live, label: label.rawValue)
            }
            .store(in: &cancellables)

        state.$appearanceMode
            .receive(on: RunLoop.main)
            .sink { [weak self] mode in
                guard let self else { return }
                let nsApp = mode.nsAppearance
                self.window?.appearance = nsApp
                self.syncTheme(isDark: self.isDarkAppearance(nsApp))
            }
            .store(in: &cancellables)

        state.$screenLookRevision
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let nsApp = self.state.appearanceMode.nsAppearance
                self.window?.appearance = nsApp
                self.syncTheme(isDark: self.isDarkAppearance(nsApp))
            }
            .store(in: &cancellables)
        state.$daemonCoordinatorName
            .combineLatest(state.$daemonCoordinatorProvider, state.$daemonCoordinatorModel)
            .combineLatest(state.$provider, state.$model)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in
                self?.syncCoordinatorIdentity()
            }
            .store(in: &cancellables)

        state.overlay.model.audioMeter.$bands
            .combineLatest(state.overlay.model.audioMeter.$level)
            .throttle(for: .milliseconds(33), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] bands, level in
                guard let self else { return }
                let voiceLive = self.state.listening || self.state.live
                guard self.window?.isVisible == true, voiceLive else { return }
                self.syncVoiceSignal(level: level, bands: bands)
            }
            .store(in: &cancellables)
    }

    private func isDarkAppearance(_ appearance: NSAppearance?) -> Bool {
        if let appearance {
            return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        return NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private func syncAllStateToWebView() {
        syncTheme(isDark: isDarkAppearance(state.appearanceMode.nsAppearance))
        syncActors(state.actors)
        syncCoordinatorIdentity()
        syncContextPointers()
        syncVoiceState(listening: state.listening, live: state.live, label: state.label.rawValue)
    }

    func syncContextPointers() {
        let count = state.actors.count
        if let script = Self.scriptForSetContextSummary(mountsCount: 0, mcpConnected: count) {
            evaluate(script)
        }
        let contextURL = CoordinatorDeskWindowController.resolveDeskURL()
            .deletingLastPathComponent()
            .appendingPathComponent("v1/coordinator/context")
        var req = URLRequest(url: contextURL)
        req.httpMethod = "GET"
        req.timeoutInterval = 1.0
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.0
        cfg.timeoutIntervalForResource = 1.5
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        let task = session.dataTask(with: req) { [weak self] data, response, error in
            defer { session.finishTasksAndInvalidate() }
            guard error == nil,
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let mountsCount = obj["mounts_count"] as? Int else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let script = Self.scriptForSetContextSummary(
                    mountsCount: mountsCount,
                    mcpConnected: self.state.actors.count
                ) {
                    self.evaluate(script)
                }
            }
        }
        task.resume()
    }

    func syncCoordinatorIdentity() {
        var payload: [String: Any] = [
            "id": "coordinator:local",
            "name": state.coordinatorDisplayName,
        ]
        if let prov = state.resolvedCoordinatorProvider {
            payload["provider"] = prov
        }
        if let model = state.daemonCoordinatorModel {
            payload["model"] = model
        }
        if let json = ScreenLayerHostController.encodeJSON(payload) {
            evaluate("window.xdiveDeskBridge?.setCoordinator?.(\(json));")
        }
    }

    private func probeAndUpgradeToLiveDaemon(_ url: URL) {
        guard !loadedLiveDaemon else { return }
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
            Task { @MainActor [weak self] in
                guard let self, let wv = self.webView, !self.loadedLiveDaemon else { return }
                self.loadedLiveDaemon = true
                self.ready = false
                wv.load(URLRequest(url: url))
            }
        }
        task.resume()
    }

    // MARK: - Swift -> JS Push Methods

    func pushTranscript(role: String, text: String, partial: Bool, modality: String = "voice", id: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let mine = role == "user"
        var event: [String: Any] = [
            "actor_id": mine ? "user" : (state.coordinatorActor?.id ?? "coordinator:local"),
            "actor_name": mine ? "You" : state.coordinatorDisplayName,
            "mine": mine,
            "modality": modality,
            "text": trimmed,
            "partial": partial,
            "ts_iso": ISO8601DateFormatter().string(from: Date()),
        ]
        if let id, !id.isEmpty { event["id"] = id }
        if let script = Self.scriptForPushEvent(event) {
            evaluate(script)
        }
    }

    func pushSay(_ text: String) {
        pushTranscript(role: "assistant", text: text, partial: false, modality: "voice")
    }

    func syncActors(_ actors: [ActorSeen]) {
        if let script = Self.scriptForSetActors(actors) {
            evaluate(script)
        }
    }

    func syncVoiceState(listening: Bool, live: Bool, label: String) {
        if let script = Self.scriptForSetVoiceState(listening: listening, live: live, label: label) {
            evaluate(script)
        }
        if !listening && !live {
            syncVoiceSignal(level: 0, bands: Array(repeating: 0, count: AudioSignalMeter.bandCount))
        }
    }

    func syncVoiceSignal(level: Double, bands: [Double]) {
        if let script = Self.scriptForSetVoiceSignal(level: level, bands: bands) {
            evaluate(script)
        }
    }

    func pushStatusNotice(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let encoded = ScreenLayerHostController.encodeJSONString(trimmed) else { return }
        evaluate("window.xdiveDeskBridge?.setStatusNotice?.(\(encoded));")
    }

    func syncTheme(isDark: Bool) {
        if let script = Self.scriptForSetTheme(isDark: isDark) {
            evaluate(script)
        }
    }

    func focusWorkerContext(_ actorId: String) {
        if let script = Self.scriptForFocusWorkerContext(actorId) {
            evaluate(script)
        }
    }

    private func evaluate(_ script: String) {
        guard let wv = webView, ready else {
            pendingScripts.append(script)
            if pendingScripts.count > 128 {
                pendingScripts.removeFirst(pendingScripts.count - 128)
            }
            return
        }
        wv.evaluateJavaScript(script, completionHandler: nil)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready = true
        syncAllStateToWebView()
        let queued = pendingScripts
        pendingScripts.removeAll()
        for script in queued {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fallbackIfLiveFailed(for: webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fallbackIfLiveFailed(for: webView)
    }

    private func fallbackIfLiveFailed(for webView: WKWebView) {
        guard loadedLiveDaemon, let fallback = ScreenLayerHostController.bundledDeskFallbackURL() else {
            return
        }
        loadedLiveDaemon = false
        ready = false
        webView.loadFileURL(fallback, allowingReadAccessTo: fallback.deletingLastPathComponent())
    }

    // MARK: - Incoming JS -> Swift Messages

    func handleScriptMessage(name: String? = nil, body: Any) {
        let resolvedName = name ?? Self.messageHandlerName
        guard resolvedName == Self.messageHandlerName,
              let dict = body as? [String: Any],
              let type = dict["type"] as? String else {
            return
        }
        let payload = dict["payload"] as? [String: Any] ?? [:]

        switch type {
        case "desk:send":
            let text = (payload["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let explicitTargetIDs = (payload["target_actor_ids"] as? [String] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let resolvedTargetIDs = explicitTargetIDs.isEmpty
                ? Self.resolveMentionedActorIDs(in: text, actors: state.actors)
                : explicitTargetIDs
            if let override = onDeskSendOverride {
                override(text, resolvedTargetIDs)
                return
            }
            if !resolvedTargetIDs.isEmpty {
                let socketPath = state.controlSocketPath
                let send = state.controlSocketSend
                let steerPayload: [String: Any] = [
                    "op": "actor_steer",
                    "targeted_actor_ids": resolvedTargetIDs,
                    "text": text,
                    "modality": "text",
                ]
                Task {
                    _ = try? await send(socketPath, steerPayload, 5.0)
                }
            } else {
                state.ask(text)
            }

        case "desk:mic":
            let active = (payload["active"] as? Bool) ?? !(state.listening || state.live)
            let cancel = (payload["cancel"] as? Bool) ?? false
            if let override = onDeskMicOverride {
                override(active)
                return
            }
            if active {
                state.startDeskHandsFreeVoice()
            } else if cancel {
                state.cancelDeskVoice()
            } else {
                state.stopDeskVoice()
            }
            syncVoiceState(listening: state.listening, live: state.live, label: state.label.rawValue)

        case "worker:focus":
            let actorID = (payload["actor_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !actorID.isEmpty else { return }
            if let actor = resolveActor(idOrName: actorID) {
                onOpenSurfaceViewer([actor])
            } else {
                onOpenSurfaceViewer(state.actors)
            }

        case "decision:respond":
            let choiceKind = (payload["choice_kind"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if choiceKind == "jump_to_worker",
               let workerID = payload["worker_id"] as? String,
               !workerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let actor = resolveActor(idOrName: workerID) {
                    onOpenSurfaceViewer([actor])
                } else {
                    onOpenSurfaceViewer(state.actors)
                }
            }
            Task { @MainActor [weak self] in
                await self?.state.refreshPendingDecisions()
            }

        case "source:open":
            if let urlStr = payload["url"] as? String,
               let url = URL(string: urlStr),
               let scheme = url.scheme?.lowercased(),
               scheme == "https" || scheme == "http" {
                onOpenSourceURL(url)
            } else if let path = payload["path"] as? String, !path.isEmpty {
                let expanded = (path as NSString).expandingTildeInPath
                if FileManager.default.fileExists(atPath: expanded) {
                    onOpenSourceURL(URL(fileURLWithPath: expanded))
                }
            }

        default:
            break
        }
    }

    private func resolveActor(idOrName raw: String) -> ActorSeen? {
        let needle = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        if let exact = state.actors.first(where: { $0.id.lowercased() == needle }) {
            return exact
        }
        return state.actors.first(where: { $0.name.lowercased() == needle })
    }

    // MARK: - Pure JS Encoders (Unit-Tested Directly)

    static func scriptForPushEvent(_ event: [String: Any]) -> String? {
        guard let json = ScreenLayerHostController.encodeJSON(event) else { return nil }
        return "window.xdiveDeskBridge?.pushEvent(\(json));"
    }

    static func scriptForSetActors(_ actors: [ActorSeen]) -> String? {
        let rows: [[String: Any]] = actors.map { actor in
            var rec: [String: Any] = [
                "id": actor.id,
                "name": actor.name,
                "speaking": actor.speaking,
            ]
            if let workingOn = actor.working_on { rec["working_on"] = workingOn }
            if let provider = actor.provider { rec["provider"] = provider }
            if let onCall = actor.on_call { rec["on_call"] = onCall }
            return rec
        }
        guard let json = ScreenLayerHostController.encodeJSON(rows) else { return nil }
        return "window.xdiveDeskBridge?.setActors(\(json));"
    }

    static func scriptForSetVoiceState(listening: Bool, live: Bool, label: String) -> String? {
        let payload: [String: Any] = [
            "listening": listening,
            "live": live,
            "label": label,
        ]
        guard let json = ScreenLayerHostController.encodeJSON(payload) else { return nil }
        return "window.xdiveDeskBridge?.setVoiceState(\(json));"
    }

    static func scriptForSetVoiceSignal(level: Double, bands: [Double]) -> String? {
        let clampedLevel = level.isFinite ? min(1.0, max(0.0, level)) : 0.0
        let count = AudioSignalMeter.bandCount
        let normalizedBands: [Double]
        if bands.isEmpty {
            normalizedBands = Array(repeating: 0.0, count: count)
        } else {
            normalizedBands = (0..<count).map { idx in
                let raw = bands[idx % bands.count]
                let clamped = raw.isFinite ? min(1.0, max(0.0, raw)) : 0.0
                return (clamped * 1000.0).rounded() / 1000.0
            }
        }
        let payload: [String: Any] = [
            "level": (clampedLevel * 1000.0).rounded() / 1000.0,
            "bands": normalizedBands,
        ]
        guard let json = ScreenLayerHostController.encodeJSON(payload) else { return nil }
        return "window.xdiveDeskBridge?.setVoiceSignal?.(\(json));"
    }

    static func scriptForSetTheme(isDark: Bool) -> String? {
        guard let encoded = ScreenLayerHostController.encodeJSONString(isDark ? "dark" : "light") else { return nil }
        return "window.xdiveDeskBridge?.setTheme(\(encoded));"
    }

    /// Resolves `@Name` mentions in a typed desk message directly to connected external harness IDs
    /// so xdive steers external harnesses over `xdive-daemon mcp` instead of routing to an internal agent loop.
    static func resolveMentionedActorIDs(in text: String, actors: [ActorSeen]) -> [String] {
        guard !actors.isEmpty, text.contains("@") else { return [] }
        let lower = text.lowercased()
        var matched: [String] = []
        for actor in actors {
            let candidates = [
                actor.name.trimmingCharacters(in: .whitespacesAndNewlines),
                ActiveActors.shortName(for: actor.name).trimmingCharacters(in: .whitespacesAndNewlines),
            ].filter { !$0.isEmpty }
            let hit = candidates.contains { candidate in
                let token = "@\(candidate.lowercased())"
                guard let range = lower.range(of: token) else { return false }
                let beforeOK = range.lowerBound == lower.startIndex
                    || lower[lower.index(before: range.lowerBound)].isWhitespace
                let afterOK = range.upperBound == lower.endIndex
                    || !lower[range.upperBound].isLetter && !lower[range.upperBound].isNumber
                return beforeOK && afterOK
            }
            if hit && !matched.contains(actor.id) {
                matched.append(actor.id)
            }
        }
        return matched
    }

    static func scriptForSetContextSummary(mountsCount: Int, mcpConnected: Int) -> String? {
        let payload: [String: Any] = [
            "mounts_count": max(0, mountsCount),
            "mcp_connected": max(0, mcpConnected),
        ]
        guard let json = ScreenLayerHostController.encodeJSON(payload) else { return nil }
        return "window.xdiveDeskBridge?.setContextSummary?.(\(json));"
    }

    static func scriptForFocusWorkerContext(_ actorId: String) -> String? {
        guard let encoded = ScreenLayerHostController.encodeJSONString(actorId) else { return nil }
        return "window.xdiveDeskBridge?.focusWorkerContext(\(encoded));"
    }
}
