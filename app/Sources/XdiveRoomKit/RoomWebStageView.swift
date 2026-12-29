#if os(iOS)
import AVFoundation
import SwiftUI
import WebKit

/// The one place that shows the room page. The page is the room's real client: it carries the picture, the voices and the
/// drawings, and locks them for the room. `RoomPage` holds it, so it goes on while the screen around it is drawn anew.
public struct RoomWebStageView: UIViewRepresentable {
    let page: RoomPage

    public init(page: RoomPage) { self.page = page }

    public func makeUIView(context: Context) -> UIView { page.view }
    public func updateUIView(_ view: UIView, context: Context) {}
}

/// How loud each person is right now. It changes many times a second, so whoever draws it reads it while drawing, and nothing
/// is drawn anew for it.
@MainActor
public final class RoomVoices: ObservableObject {
    /// Who is heard now. While somebody is quiet their ring stands still, and costs the phone nothing.
    @Published private(set) var speaking: Set<String> = []
    private var heard: [String: (level: Double, at: TimeInterval)] = [:]

    func hear(_ id: String, _ level: Double) {
        // A voice is heard by its loudness as an ear has it: quiet speech already fills half.
        heard[id] = (min(1, pow(max(0, level) * 6, 0.6)), Date().timeIntervalSinceReferenceDate)
        guard level > 0.001, !speaking.contains(id) else { return }
        speaking.insert(id)
        Task { [weak self] in
            while let self, let last = heard[id], Date().timeIntervalSinceReferenceDate - last.at < 0.6 { try? await Task.sleep(nanoseconds: 300_000_000) }
            self?.speaking.remove(id)
        }
    }

    /// 0 when nothing was heard of them for a moment.
    public func level(of id: String, at now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> Double {
        guard let last = heard[id] else { return 0 }
        return last.level * max(0, 1 - max(0, now - last.at - 0.12) / 0.3)
    }
}

/// The room page, and what the phone may ask of it.
@MainActor
public final class RoomPage: NSObject, ObservableObject {
    public enum Line: Equatable, Sendable { case opening, live, lost, over(String) }
    public struct Screen: Equatable, Sendable, Identifiable { public let id: Int; public let name: String; public let isShown: Bool }

    @Published public private(set) var line = Line.opening
    /// The shared picture's own size, nil while nobody shares.
    @Published public private(set) var picture: CGSize?
    @Published public private(set) var isVoiceOn = false
    @Published public private(set) var screens: [Screen] = []
    /// Nine colours of the picture, row by row, as CSS.
    @Published public private(set) var light: [String] = []
    /// What the page last told the person, in its own words.
    @Published public private(set) var said: String?
    /// The page is not the one these keys were made for, so it shows its own.
    @Published public private(set) var keepsOwnKeys = false
    @Published public private(set) var isReady = false
    /// The phone may not use the microphone at all.
    @Published public private(set) var isMicrophoneRefused = false
    public let voices = RoomVoices()
    /// Whose voice one of the page's connections carries.
    var person: (String) -> String? = { _ in nil }
    var me: () -> String? = { nil }
    var onMe: (String) -> Void = { _ in }

    private(set) var link: URL?
    private var wantsVoiceUntil = Date.distantPast
    private lazy var web = makeWeb()
    var view: UIView { web }

    // MARK: Opening and closing

    /// Opens the page from the link exactly as it was given. The part after its # is the room's key: the page takes it out of
    /// its own address at once, and here it is only ever held in memory.
    func open(_ link: URL) {
        guard self.link != link else { return }
        self.link = link
        fresh()
        web.load(URLRequest(url: link, cachePolicy: .reloadRevalidatingCacheData))
    }

    func close() {
        guard link != nil else { return }
        link = nil
        fresh()
        web.loadHTMLString("", baseURL: nil)
    }

    private func fresh() {
        line = .opening
        picture = nil
        isVoiceOn = false
        screens = []
        light = []
        said = nil
        keepsOwnKeys = false
        isReady = false
        isMicrophoneRefused = false
        web.isUserInteractionEnabled = false
    }

    private func makeWeb() -> WKWebView {
        let setup = WKWebViewConfiguration()
        setup.allowsInlineMediaPlayback = true
        setup.mediaTypesRequiringUserActionForPlayback = []
        setup.userContentController.addUserScript(WKUserScript(source: RoomPageScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        setup.userContentController.add(Ear(self), name: RoomPageScript.handler)
        let web = WKWebView(frame: .zero, configuration: setup)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.isScrollEnabled = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.isUserInteractionEnabled = false
        web.navigationDelegate = self
        web.uiDelegate = self
        return web
    }

    // MARK: What the phone asks

    /// Opens the microphone, or closes it. The page asks the phone for it, and only this lets it have it.
    public func turnVoice(on isOn: Bool) {
        said = nil
        wantsVoiceUntil = isOn ? Date().addingTimeInterval(20) : .distantPast
        isMicrophoneRefused = isOn && AVAudioApplication.shared.recordPermission == .denied
        if !isMicrophoneRefused { run("voice(on)", ["on": isOn]) }
    }

    public func quiet(_ isQuiet: Bool) { run("quiet(on)", ["on": isQuiet]) }
    public func show(_ screen: Screen) { run("show(index)", ["index": screen.id]) }
    func point(at spot: CGPoint) { run("point(u, v)", ["u": spot.x, "v": spot.y]) }
    func lift() { run("lift()") }

    /// Puts a finished stroke on the shared screen. Answers once the page has it.
    func draw(_ id: String, _ points: [CGPoint], colour: String, width: Double, fades: Bool) async -> Bool {
        let fade: Any = fades ? ["hold_ms": 3000, "fade_ms": 1500, "tick_ms": 60] : NSNull()
        return await ask("draw(id, points, colour, width, fades)",
                         ["id": id, "points": points.map { [$0.x, $0.y] }, "colour": colour, "width": width, "fades": fade])
    }

    func erase(_ marks: [String]) { run("erase(id, marks)", ["id": "mark:\(UUID().uuidString)", "marks": marks]) }

    private func run(_ call: String, _ with: [String: Any] = [:]) { Task { _ = await ask(call, with) } }

    private func ask(_ call: String, _ with: [String: Any]) async -> Bool {
        guard link != nil else { return false }
        let answer = try? await web.callAsyncJavaScript("return window.__xdiveRoom?.\(call)", arguments: with, contentWorld: .page)
        return answer as? Bool ?? false
    }

    // MARK: What the page says

    /// Everything the page says is only shown. It opens nothing and starts nothing.
    fileprivate func hear(_ body: [String: Any]) {
        guard link != nil else { return }
        switch body["kind"] as? String {
        case "state": state(body)
        case "voices":
            if let id = me(), let level = body["me"] as? Double { voices.hear(id, level) }
            for (name, level) in body["others"] as? [String: Double] ?? [:] { if let id = person(name) { voices.hear(id, level) } }
        case "light": light = (body["colours"] as? [String] ?? []).prefix(9).map { String($0.prefix(9)) }
        case "said": said = (body["words"] as? String).map { String($0.prefix(140)) }
        case "ready": isReady = true
        case "own":
            keepsOwnKeys = true
            web.isUserInteractionEnabled = true
        default: break
        }
    }

    private func state(_ body: [String: Any]) {
        let now: Line = switch body["line"] as? String {
        case "Live": .live
        case "Reconnecting": .lost
        case "Ended", "Unavailable": .over(String((body["words"] as? String ?? "").prefix(140)))
        default: .opening
        }
        if line != now { line = now }
        if let width = body["w"] as? Double, let height = body["h"] as? Double {
            let size = width > 0 && height > 0 ? CGSize(width: width, height: height) : nil
            // A picture whose line is lost stays as it was.
            if picture != size, size != nil || now == .live { picture = size }
        }
        if let isOn = body["voice"] as? Bool, isOn != isVoiceOn { isVoiceOn = isOn }
        if let actorID = body["me"] as? String, !actorID.isEmpty { onMe(actorID) }
        let shown = (body["screens"] as? [[String: Any]] ?? []).enumerated().map { Screen(id: $0.offset, name: $0.element["name"] as? String ?? "", isShown: $0.element["on"] as? Bool ?? false) }
        if shown != screens { screens = shown }
    }

    /// The web view keeps whoever listens to it. This keeps only a loose hold, so the page can go.
    private final class Ear: NSObject, WKScriptMessageHandler {
        weak var page: RoomPage?
        init(_ page: RoomPage) { self.page = page }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
            page?.hear(body)
        }
    }
}

extension RoomPage: WKNavigationDelegate, WKUIDelegate {
    private func isRoom(_ url: URL?) -> Bool {
        guard let link, let url else { return false }
        return url.scheme == link.scheme && url.host == link.host && url.port == link.port
    }

    /// The room page leads nowhere but to itself.
    public func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        let url = action.request.url
        return isRoom(url) || url?.absoluteString == "about:blank" ? .allow : .cancel
    }

    public func webView(_ web: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { again() }
    public func webView(_ web: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { again() }
    public func webViewWebContentProcessDidTerminate(_ web: WKWebView) { again() }

    /// The page did not come, or the phone took it away. It is opened again, from the same link.
    private func again() {
        guard let link else { return }
        line = .lost
        isReady = false
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, self.link == link, !self.isReady else { return }
            self.web.load(URLRequest(url: link))
        }
    }

    /// Only the room itself, only the microphone, and only just after the person pressed its key.
    public func webView(_ web: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        let isAsked = frame.isMainFrame && type == .microphone && origin.host == link?.host && Date() < wantsVoiceUntil
        wantsVoiceUntil = .distantPast
        return isAsked ? .grant : .deny
    }
}
#endif
