// One web view with the player in it, and what the stage knows about it. It shows on a display or waits warm.
import WebKit

/// One pointer on its way to the page.
struct Pointed {
    var next: CGPoint?
    var last: CGPoint?
    var when = 0.0
}

@MainActor final class Page: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    /// Each page has its own core, so their numbers clash. The app gets page x span + the core's number.
    static let span = 1_000_000

    let number: Int
    let webView: StageWebView
    private let start: URL
    private let receive: (Page, [String: Any]) -> Void
    private let died: (Page) -> Void

    var panel: MomentPanel?
    var display: CGDirectDisplayID = 0
    private(set) var ready = false
    var dead = false

    var sent = 0
    var heard = 0
    var stopAsked = false
    var sinceStop: [Order] = []
    var pinged: Double?
    var calm: Bool?
    var care: [String: Bool]?

    var taps: [CGRect] = []
    var wantsPointer = false
    var wantsGround = false
    var wantsKeys = false
    var wantsFront = false
    /// Whose pointers are wanted, besides the person's own.
    var others: Set<String> = []
    var pointed: [String: Pointed] = [:]
    var ground: [[Double]]?
    var front: [[Double]]?
    /// Where the Mac asks the person something: nothing of the moment is seen there, and every click passes.
    var holes: [CGRect] = [] { didSet { if holes != oldValue { cutOut() } } }
    var clicked = -1000.0
    var held: [UInt16: String] = [:]
    var sounds: [Int: (run: Int, loop: Bool, key: String?)] = [:]
    /// The keys of the moments on this page, and which run belongs to which.
    var keys: Set<String> = []
    var runKeys: [Int: String] = [:]
    /// Stopped keys: what they still ask to sound stays quiet.
    var muted: Set<String> = []
    /// The games with friends this page plays, by their id.
    var games: Set<String> = []
    var soundsAllowed = true
    /// What was changed of the app's, and under which key, so it can be given back.
    var appThings: [String: String?] = [:]
    var settings: [String: String?] = [:]
    /// Each run and when the separate clock may take it away: nil while it may stay.
    var runs: [Int: Double?] = [:]
    var ended: Set<Int> = []

    private var waiting: [() -> Void] = []

    init(number: Int, files: OwnFiles, size: CGSize, prepare: (WKWebView) -> Void,
         receive: @escaping (Page, [String: Any]) -> Void, died: @escaping (Page) -> Void) {
        self.number = number
        self.receive = receive
        self.died = died
        start = files.start
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(files, forURLScheme: OwnFiles.scheme)
        // A store of its own gives each page its own process, so one that hangs can be ended alone.
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // A warm page is in no window, and must still answer.
        configuration.preferences.inactiveSchedulingPolicy = .none
        webView = StageWebView(frame: CGRect(origin: .zero, size: size), configuration: configuration)
        super.init()
        configuration.userContentController.add(Door(self), name: "moments")
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        webView.underPageBackgroundColor = .clear
        prepare(webView)
    }

    func global(_ local: Int) -> Int { number * Page.span + local }

    private func cutOut() {
        guard !holes.isEmpty else { return _ = webView.layer?.mask = nil }
        // Wider than the page, so it still fits when the display changes.
        let all = CGPath(rect: webView.convertToLayer(webView.bounds).insetBy(dx: -4000, dy: -4000), transform: nil)
        let mask = CAShapeLayer()
        // One after the other is taken away from what is left: several questions often lie over one another.
        mask.path = holes.reduce(all) { left, hole in
            left.subtracting(CGPath(roundedRect: webView.convertToLayer(hole), cornerWidth: 12, cornerHeight: 12, transform: nil))
        }
        webView.layer?.mask = mask
    }

    /// Nothing is loaded until the rule that blocks everything else is in place.
    func load(ownOnly: Bool, failed: @escaping () -> Void) {
        guard ownOnly else {
            webView.load(URLRequest(url: start))
            return
        }
        OwnOnly.load { [weak self] rules in
            guard let self, !self.dead else { return }
            guard let rules else { return failed() }
            self.webView.configuration.userContentController.add(rules)
            self.webView.load(URLRequest(url: self.start))
        }
    }

    /// Runs in the page, in the order asked for, once the page is ready.
    func call(_ body: String, _ arguments: [String: Any] = [:], done: ((Result<Any, Error>) -> Void)? = nil) {
        let run = { [weak self] in
            guard let self, !self.dead else { return }
            self.webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { done?($0) }
        }
        if ready { run() } else { waiting.append(run) }
    }

    /// `first` comes before everything that was asked of it already.
    func becameReady(first: () -> Void) {
        ready = true
        first()
        let queued = waiting
        waiting = []
        queued.forEach { $0() }
    }

    /// What has not run yet never will.
    func drop() {
        waiting = []
        sent = heard
        calm = nil
        care = nil
    }

    /// The panel is gone. What still has to be given back to the app is kept until the page has said so.
    func blank() {
        taps = []
        wantsPointer = false
        wantsGround = false
        wantsKeys = false
        wantsFront = false
        others = []
        pointed = [:]
        ground = nil
        front = nil
        holes = []
        clicked = -1000
        held = [:]
        sounds = [:]
        pinged = nil
    }

    /// The page has nothing left and nothing to give back.
    func forget() {
        blank()
        appThings = [:]
        settings = [:]
        keys = []
        runKeys = [:]
        muted = []
        games = []
        runs = [:]
        ended = []
    }

    func end() {
        waiting = []
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "moments")
        webView.stopLoading()
        // Letting go of a web view does not stop a script that loops, so the process is ended. WebKit clears up after it here and
        // now: later the web view may be gone, and on macOS 26 that ends the whole app.
        let kill = NSSelectorFromString("_killWebContentProcessAndResetState")
        if webView.responds(to: kill) { webView.perform(kill) }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.protocol == OwnFiles.scheme,
              let body = message.body as? [String: Any] else { return }
        receive(self, body)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url
        let ours = url?.scheme == OwnFiles.scheme || url?.absoluteString == "about:blank"
        decisionHandler(ours ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        died(self)
    }
}

/// The content controller keeps its handler alive, so the handler must not keep the page.
private final class Door: NSObject, WKScriptMessageHandler {
    weak var page: Page?
    init(_ page: Page) { self.page = page }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        page?.userContentController(controller, didReceive: message)
    }
}
