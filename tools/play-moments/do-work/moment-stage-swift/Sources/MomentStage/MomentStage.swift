// Shows the web player over the person's desktop and answers for the Mac: sound, clicks, pointer,
// windows and keys. It knows nothing about any app, any row or any piece.
import AppKit
import WebKit

public struct MomentSound: Equatable, Sendable {
    public var name: String
    public var kind: String
    /// Nil when the player named a file that is not one of ours.
    public var file: URL?
    public var startsMs: Double
    /// One round of a loop. The file may end in silence that isn't part of it.
    public var ms: Double?
    public var loud: Double
    public var loop: Bool
    public var speed: Double
    public var piece: Int
    public var run: Int
    /// The moment's key, when whoever started it gave one.
    public var key: String?
    /// A part of the file (`with.cut`): where it ends, and where each round after the first begins. Nil and 0: the file as it is.
    public var to: Double? = nil
    public var back: Double = 0
}

@MainActor public final class MomentStage {
    public struct Host {
        public var sound: (MomentSound) -> Void
        /// One piece, or everything.
        public var hush: (Int?) -> Void
        /// The key lets the app apply the same sound rule to speech and music.
        private let speech: (String, String?, Double, String?) -> Void
        public func say(_ words: String, _ voice: String?, _ loud: Double, key: String? = nil) {
            speech(words, voice, loud, key)
        }
        /// The app's own things: cursor, view, icon, stickers.
        public var app: ([String: Any]) -> Void
        /// tell, count, words, ended, set, unset.
        public var told: (String, [String: Any]) -> Void
        /// A game speaks to the others: the message, its lane (`cursor` or `control`), and to whom. Nil: to all of them.
        public var send: ([String: Any], String, String?) -> Void

        public init(sound: @escaping (MomentSound) -> Void, hush: @escaping (Int?) -> Void,
                    say: @escaping (String, String?, Double, String?) -> Void, app: @escaping ([String: Any]) -> Void,
                    told: @escaping (String, [String: Any]) -> Void,
                    send: @escaping ([String: Any], String, String?) -> Void = { _, _, _ in }) {
            (self.sound, self.hush, self.speech, self.app, self.told, self.send) = (sound, hush, say, app, told, send)
        }
    }

    /// Which of the stage's windows let clicks through, and where (global points from the top left) they don't.
    /// An app that clicks for the person needs to know both. A window that is gone is said once, as not through.
    public var onWindows: ((_ through: [Int: Bool], _ takingClicks: [CGRect]) -> Void)?

    /// Whose pointers, besides the person's own, something on the screen waits for. Give them with `pointer(who:at:)`.
    public var onPointers: ((Set<String>) -> Void)?

    public var playing: Bool { !live.isEmpty }

    let files: OwnFiles
    private var learned: [String: [String: Any]] = [:]
    let host: Host
    var mac: Mac
    var waits = Waits()
    /// Tests only.
    var ownOnly = true
    var prepare: (WKWebView) -> Void = { _ in }
    var drawn: ((_ ms: Double, _ cold: Bool) -> Void)?

    private(set) var live: [Page] = []
    private(set) var spares: [Page] = []
    /// Told to stop and not yet answered.
    private(set) var stopping: [Page] = []
    private var pagesMade = 0
    let timers = Timers()
    private var monitors: [Any] = []
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var asleep = false
    private var saidWindows: [Int: Bool] = [:]
    private var saidClicks: [CGRect] = []
    private var saidPointers: Set<String> = []
    /// Programs whose windows ask something that matters (`askers.json`), and which of them have one now.
    private var askers: Set<String> = []
    private var programs: [pid_t: Bool] = [:]
    private var keepsAsked = 0

    /// The one page all pictures share, who has it and who asked next.
    var picturePage: Page?
    weak var pictureHolder: MomentPictureBox?
    weak var nextPicture: MomentPictureBox?
    var freezing = false
    var freezeWaiters: [() -> Void] = []

    /// `files`: the folder of the player. `own`: where the app keeps the person's own pictures and sounds, which rows write
    /// as `own/…`.
    public convenience init(files: URL, own: URL? = nil, host: Host) {
        self.init(files: files, own: own, host: host, mac: .real)
    }

    init(files: URL, own: URL? = nil, host: Host, mac: Mac) {
        self.files = OwnFiles(root: files, own: own)
        self.host = host
        self.mac = mac
        OwnOnly.load { _ in }  // Ready before the first moment asks for it.
    }

    // MARK: - What the app asks

    /// Rows the player doesn't have: an app's own events, a person's own pictures and sounds. Tables of rows by their id.
    /// Every page knows them before it plays anything.
    public func learn(_ rows: [String: [String: Any]]) {
        guard JSONSerialization.isValidJSONObject(rows) else { return }
        for (table, more) in rows { learned[table, default: [:]].merge(more) { _, new in new } }
        for page in live + spares + stopping + [picturePage].compactMap({ $0 }) where page.ready { teach(page, rows) }
    }

    private func teach(_ page: Page, _ rows: [String: [String: Any]]) {
        if !rows.isEmpty { page.call("window.moments.data(rows); return 1", ["rows": rows]) }
    }

    /// The page can be called now.
    func ready(_ page: Page) {
        guard !page.ready else { return }
        timers.cancel("ready-\(page.number)")
        page.becameReady { teach(page, learned) }
    }

    /// False when the row or `with` is not plain data, or there is no display to play on.
    @discardableResult
    public func play(_ row: [String: Any], with: [String: Any] = [:]) -> Bool {
        let asked = mac.now()
        var options = with
        let wanted = (options.removeValue(forKey: "display") as? NSNumber)?.uint32Value
        let handed = options.removeValue(forKey: "pieces") as? [String: Any]
        guard JSONSerialization.isValidJSONObject(row), JSONSerialization.isValidJSONObject(options),
              let screen = display(for: wanted) else { return false }
        // Under the same key it is the same moment, wherever the pointer is by now.
        let key = options["key"] as? String
        let page = key.flatMap { key in live.first { $0.keys.contains(key) } } ?? showing(on: screen)
        if let handed { options["pieces"] = files.hand(handed, on: screen.id) }
        send(Order(row: row, options: options, asked: asked, cold: !page.ready), to: page)
        return true
    }

    // MARK: - A game with friends

    /// The same call on every computer, with `id`, `me`, `from` (who started it) and `people` in `with`. It stands on the
    /// display the person is on. False when it can't: nothing to show on, or a question of the Mac is waiting there.
    @discardableResult
    public func game(_ row: [String: Any], with: [String: Any]) -> Bool {
        let asked = mac.now()
        var options = with
        let wanted = (options.removeValue(forKey: "display") as? NSNumber)?.uint32Value
        let handed = options.removeValue(forKey: "pieces") as? [String: Any]
        guard let id = options["id"] as? String, !id.isEmpty, JSONSerialization.isValidJSONObject(row),
              JSONSerialization.isValidJSONObject(options), let screen = display(for: wanted), !isAsking(on: screen) else { return false }
        // Invited twice is invited once.
        if live.contains(where: { $0.games.contains(id) }) { return true }
        // A game is stopped and told of by its id.
        options["key"] = id
        let page = showing(on: screen)
        page.games.insert(id)
        if let handed { options["pieces"] = files.hand(handed, on: screen.id) }
        send(Order(row: row, options: options, asked: asked, cold: !page.ready, game: true), to: page)
        return true
    }

    /// What came over the road for a game. `from`: the name that belongs to the connection it came on.
    public func heard(_ message: [String: Any], from: String) {
        guard let id = message["id"] as? String, JSONSerialization.isValidJSONObject(message) else { return }
        for page in live where page.games.contains(id) {
            page.call("window.moments.heard(message, from); return 1", ["message": message, "from": from])
        }
    }

    /// Somebody's connection to this game was closed.
    public func left(id: String, name: String) {
        for page in live where page.games.contains(id) {
            page.call("window.moments.left(id, name); return 1", ["id": id, "name": name])
        }
    }

    /// Is a program that asks for a password, a permission or a payment on this display? Programs a page named, or else
    /// the ones the player's own rows name.
    private func isAsking(on screen: Screen) -> Bool {
        if askers.isEmpty { askers = files.askers() }
        guard !askers.isEmpty else { return false }
        let windows = mac.windows()
        let asking = Set(Set(windows.map(Ledges.owner)).filter { mac.program($0).map(askers.contains) ?? false })
        let display = CGRect(x: screen.frame.minX, y: mac.mainHeight() - screen.frame.maxY, width: screen.frame.width, height: screen.frame.height)
        return !Ledges.asking(windows, on: display, by: asking).isEmpty
    }

    public func hear(_ event: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(event) else { return }
        for page in live { page.call("window.moments.hear(event); return 1", ["event": event]) }
    }

    public func fill(_ run: Int, _ blanks: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(blanks), let page = holding(run: run) else { return }
        page.call("window.moments.fill(run, blanks); return 1", ["run": run % Page.span, "blanks": blanks])
    }

    public func fill(key: String, _ blanks: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(blanks) else { return }
        for page in live where page.keys.contains(key) {
            page.call("window.moments.fill(key, blanks); return 1", ["key": key, "blanks": blanks])
        }
    }

    /// Switches a moment off: what stays leaves and its goodbye plays.
    public func end(key: String) {
        for page in live where page.keys.contains(key) {
            page.call("window.moments.end(key); return 1", ["key": key])
        }
    }

    public func stop(key: String) {
        for page in live where page.keys.contains(key) {
            page.muted.insert(key)
            for (piece, sound) in page.sounds where sound.key == key {
                host.hush(page.global(piece))
                page.sounds[piece] = nil
            }
            let script = "window.moments.stop(key); return 1"
            // A page that is still loading reads it after the play.
            if page.ready { askToStop(page, script, ["key": key]) } else { page.call(script, ["key": key]) }
        }
    }

    /// What stays, to give back as `kept` when it is played again: `[{key, kept}]` of every page that answers in time.
    public func keep() async -> [[String: Any]] {
        await withCheckedContinuation { done in keep { done.resume(returning: $0) } }
    }

    func keep(then: @escaping ([[String: Any]]) -> Void) {
        guard !live.isEmpty else { return then([]) }
        keepsAsked += 1
        let name = "keep-\(keepsAsked)"
        var kept: [[String: Any]] = []
        var waiting = live.count
        var given = false
        let give: () -> Void = { [weak self] in
            guard !given else { return }
            given = true
            self?.timers.cancel(name)
            then(kept)
        }
        timers.after(name, waits.keep) { give() }
        for page in live {
            page.call("return await window.moments.keep?.() ?? []") { result in
                if case .success(let value) = result { kept += value as? [[String: Any]] ?? [] }
                waiting -= 1
                if waiting == 0 { give() }
            }
        }
    }

    /// Another person's or AI's pointer, in global points from the top left of the main display.
    public func pointer(who: String, at: CGPoint) {
        for page in live where page.others.contains(who) {
            guard let frame = page.panel?.frame else { continue }
            point(page, who, CGPoint(x: at.x - frame.minX, y: at.y - (mac.mainHeight() - frame.maxY)))
        }
    }

    /// Nil: everything, at once. Sound and picture go before the page is even asked.
    public func stop(run: Int? = nil) {
        guard let run else { return stopAll() }
        guard let page = holding(run: run) else { return }
        let local = run % Page.span
        for (piece, sound) in page.sounds where sound.run == local {
            host.hush(page.global(piece))
            page.sounds[piece] = nil
        }
        askToStop(page, "window.moments.stop(run); return 1", ["run": local])
    }

    // MARK: - Pages and panels

    private func holding(run: Int) -> Page? { live.first { $0.number == run / Page.span } }

    private func display(for wanted: CGDirectDisplayID?) -> Screen? {
        let screens = mac.screens()
        if let wanted, let screen = screens.first(where: { $0.id == wanted }) { return screen }
        let at = mac.mouse()
        return screens.first { NSMouseInRect(at, $0.frame, false) } ?? screens.first
    }

    /// The page that shows on this display: the one already there, else a warm one, else a new one.
    private func showing(on screen: Screen) -> Page {
        if let page = live.first(where: { $0.display == screen.id }) { return page }
        let page: Page
        if let at = spares.lastIndex(where: { $0.display == screen.id }) ?? spares.indices.last {
            page = spares.remove(at: at)
        } else if let at = stopping.lastIndex(where: { $0.display == screen.id }) {
            page = stopping.remove(at: at)  // It reads the stop before the new play.
        } else {
            page = newPage(size: screen.frame.size)
        }
        page.display = screen.id
        live.append(page)
        open(page, on: screen)
        settle()
        return page
    }

    func newPage(size: CGSize) -> Page {
        pagesMade += 1
        let page = Page(number: pagesMade, files: files, size: size, prepare: prepare) { [weak self] page, message in
            self?.receive(page, message)
        } died: { [weak self] page in
            self?.discard(page)
        }
        timers.after("ready-\(page.number)", waits.ready) { [weak self, weak page] in
            guard let self, let page, !page.ready else { return }
            self.discard(page, words: Self.notReady)
        }
        page.load(ownOnly: ownOnly) { [weak self, weak page] in
            if let self, let page { self.discard(page, words: Self.notReady) }
        }
        return page
    }

    private func open(_ page: Page, on screen: Screen) {
        let panel = MomentPanel(frame: screen.frame)
        page.webView.frame = CGRect(origin: .zero, size: screen.frame.size)
        page.webView.autoresizingMask = [.width, .height]
        panel.contentView = page.webView
        panel.onKey = { [weak self, weak page] event in
            if let self, let page { self.key(page, event) }
        }
        page.panel = panel
        if !asleep { panel.orderFrontRegardless() }
    }

    private func close(_ page: Page) {
        giveKeysBack(page)
        guard let panel = page.panel else { return }
        page.panel = nil
        panel.onKey = nil
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
    }

    private func send(_ order: Order, to page: Page) {
        page.sent += 1
        if page.stopAsked { page.sinceStop.append(order) }
        let key = order.options["key"] as? String
        if let key {
            page.keys.insert(key)
            page.muted.remove(key)
        }
        care(page)
        // The first line runs inside the page, so a `rest` that arrives before it is from before this moment.
        page.call("""
            window.webkit.messageHandlers.moments.postMessage({c: '_heard', nth});
            return await window.moments[verb](row, options);
            """, ["nth": page.sent, "verb": order.game ? "game" : "play", "row": order.row, "options": order.options]) { [weak self, weak page] result in
            guard let self, let page, !page.dead else { return }
            switch result {
            case .success(let value):
                if let run = (value as? NSNumber)?.intValue {
                    if page.runs.index(forKey: run) == nil { page.runs.updateValue(nil, forKey: run) }
                    page.runKeys[run] = key
                }
                guard self.drawn != nil else { return }
                // A page that left the screen draws no more: its answer comes when it is ended, long after. So nothing
                // is held for it.
                page.call("await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done))); return 1") { [weak self] result in
                    guard let self, case .success = result else { return }
                    self.drawn?((self.mac.now() - order.asked) * 1000, order.cold)
                }
            case .failure(let error):
                let words = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
                var body: [String: Any] = ["why": "failed", "words": words]
                if order.game, let id = order.options["id"] as? String { page.games.remove(id) }
                if let key {
                    let left = page.runKeys.filter { $0.value == key && !page.ended.contains($0.key) }.count
                    body["key"] = key
                    body["left"] = left
                    if left == 0 { page.keys.remove(key) }
                }
                self.host.told("ended", body)
                // A page that refused a row may not say `rest`, and an empty panel must not stay.
                if page.heard == page.sent, page.runs.keys.allSatisfy(page.ended.contains) { self.rest(page) }
            }
        }
    }

    private func rest(_ page: Page) {
        guard page.panel != nil else { return }
        for (piece, sound) in page.sounds where sound.loop { host.hush(page.global(piece)) }
        close(page)
        page.forget()
        timers.cancel("clock-\(page.number)")
        timers.cancel(startingWith: "pointer-\(page.number)-")
        live.removeAll { $0 === page }
        spares.append(page)
        settle()
    }

    private func stopAll() {
        host.hush(nil)
        stopPictures()
        let gone = live
        live = []
        for page in gone {
            close(page)
            page.blank()
            timers.cancel("clock-\(page.number)")
            timers.cancel(startingWith: "pointer-\(page.number)-")
            stopping.append(page)
        }
        settle()
        for page in gone {
            guard page.ready else {
                // Nothing of it has run yet: what was waiting is simply dropped.
                page.drop()
                stopping.removeAll { $0 === page }
                page.forget()
                spares.append(page)
                continue
            }
            askToStop(page, "window.moments.stop(); return 1")
        }
        settle()
    }

    func askToStop(_ page: Page, _ script: String, _ arguments: [String: Any] = [:]) {
        guard page.ready else { return page.drop() }
        page.sinceStop = []
        page.stopAsked = true
        timers.after("stop-\(page.number)", waits.answer) { [weak self, weak page] in
            if let self, let page { self.discard(page) }
        }
        page.call(script, arguments) { [weak self, weak page] _ in
            guard let self, let page, !page.dead else { return }
            self.timers.cancel("stop-\(page.number)")
            page.stopAsked = false
            page.sinceStop = []
            if let at = self.stopping.firstIndex(where: { $0 === page }) {
                self.stopping.remove(at: at)
                page.forget()
                self.spares.append(page)
                self.settle()
            }
        }
    }

    private static let notReady = "It could not be shown. Try it again."

    /// A page that hangs, died or stayed too long: everything it had going is taken back, and it is never used again.
    /// `words`: why, for whoever asked for a moment that was never there.
    private func discard(_ page: Page, words: String? = nil) {
        guard !page.dead else { return }
        page.dead = true
        for name in ["ready", "stop", "clock"] { timers.cancel("\(name)-\(page.number)") }
        timers.cancel(startingWith: "pointer-\(page.number)-")
        if page === picturePage { return lostPicturePage(page) }
        live.removeAll { $0 === page }
        spares.removeAll { $0 === page }
        stopping.removeAll { $0 === page }
        for piece in page.sounds.keys { host.hush(page.global(piece)) }
        // A game is not begun a second time: the others are in the middle of theirs.
        let again = page.sinceStop.filter { !$0.game }
        func keyed(_ body: [String: Any], _ key: String?) -> [String: Any] {
            body.merging(key.map { ["key": $0] } ?? [:]) { old, _ in old }
        }
        for (thing, key) in page.appThings { host.app(keyed(["thing": thing, "back": true], key)) }
        for (name, key) in page.settings { host.told("unset", keyed(["name": name], key)) }
        let open = page.runs.keys.filter { !page.ended.contains($0) }
        for run in open {
            let key = page.runKeys[run]
            var body: [String: Any] = ["run": page.global(run), "why": "stopped"]
            if key != nil { body["left"] = 0 }
            host.told("ended", keyed(body, key))
        }
        // A key that never got as far as a run is over too.
        let told = Set(open.compactMap { page.runKeys[$0] } + again.compactMap { $0.options["key"] as? String })
        let why: [String: Any] = words.map { ["why": "failed", "words": $0] } ?? ["why": "stopped"]
        for key in page.keys.subtracting(told) { host.told("ended", ["key": key, "left": 0].merging(why) { $1 }) }
        close(page)
        page.end()
        // Plays that came after a stop the page never answered were never run.
        if !again.isEmpty, let screen = display(for: page.display) {
            let next = showing(on: screen)
            for order in again { send(order, to: next) }
        }
        settle()
    }

    /// Frees everything, the warm pages too.
    func shutDown() {
        stopAll()
        for page in spares + stopping + [picturePage].compactMap({ $0 }) { discard(page) }
        timers.cancelAll()
        settle()
    }

    // MARK: - What the page says

    private func receive(_ page: Page, _ message: [String: Any]) {
        guard !page.dead, let c = message["c"] as? String else { return }
        if page === picturePage { return receivePicture(page, message) }
        var body = message
        body["c"] = nil
        let shown = page.panel != nil
        let run = (message["run"] as? NSNumber)?.intValue
        let piece = (message["piece"] as? NSNumber)?.intValue
        let key = message["key"] as? String
        switch c {
        case "ready":
            askers = Set(message["askers"] as? [String] ?? [])
            ready(page)
            settle()
        case "_heard":
            page.heard = max(page.heard, (message["nth"] as? NSNumber)?.intValue ?? 0)
        case "rest":
            if page.heard == page.sent { rest(page) }
        case "taps":
            guard shown else { return }
            page.taps = (message["boxes"] as? [[String: Any]] ?? []).compactMap { item in
                guard let box = (item["box"] as? [NSNumber])?.map(\.doubleValue), box.count == 4 else { return nil }
                return CGRect(x: box[0], y: box[1], width: box[2], height: box[3])
            }
            settle()
            mouseChanged()
        case "wants":
            guard shown else { return }
            let pointer = message["pointer"] as? Bool ?? false
            let ground = message["ground"] as? Bool ?? false
            page.wantsKeys = message["keys"] as? Bool ?? false
            page.others = Set(message["pointers"] as? [String] ?? [])
            let front = message["front_window"] as? Bool ?? false
            let newFront = front && !page.wantsFront
            page.wantsFront = front
            if newFront { page.front = nil }
            let newPointer = pointer && !page.wantsPointer
            let newGround = ground && !page.wantsGround
            page.wantsPointer = pointer
            page.wantsGround = ground
            if !pointer { page.pointed[""] = nil }
            if newGround { page.ground = nil }
            if !page.wantsKeys { giveKeysBack(page) }
            else if mac.now() - page.clicked < waits.keysAfterClick { takeKeys(page) }
            settle()
            if newGround || newFront { look() }
            if newPointer { mouseChanged() }
        case "sound":
            if let key, page.muted.contains(key) { return }
            guard shown, let asked = soundAsked(page, message) else { return }
            register(page, asked.run % Page.span)
            host.sound(asked)
        case "hush":
            guard let piece else { return }
            page.sounds[piece] = nil
            host.hush(page.global(piece))
        case "say":
            guard shown, let words = message["words"] as? String else { return }
            host.say(words, message["voice"] as? String, (message["loud"] as? NSNumber)?.doubleValue ?? 1, key: key)
        case "tap":
            if shown { mac.tap(message["name"] as? String ?? "") }
        case "app":
            if let thing = message["thing"] as? String {
                if message["back"] as? Bool == true { page.appThings[thing] = nil } else { page.appThings.updateValue(key, forKey: thing) }
            }
            host.app(body)
        case "set", "unset":
            if let name = message["name"] as? String {
                if c == "set" { page.settings.updateValue(key, forKey: name) } else { page.settings[name] = nil }
            }
            host.told(c, body)
        case "send":
            // Also from a page that was just stopped: that is how the others hear of it.
            guard var letter = message["message"] as? [String: Any], letter["say"] as? String == "game",
                  let id = letter["id"] as? String, page.games.contains(id) else { return }
            letter["type"] = "moment"
            host.send(letter, message["lane"] as? String == "cursor" ? "cursor" : "control", message["to"] as? String)
        case "words", "count", "ended", "tell":
            if c != "tell", let run {
                body["run"] = page.global(run)
                if let key { page.runKeys[run] = key }
                if c == "words" { register(page, run) }
                if c == "ended" {
                    // While a play is still on its way, the key may be about to get another run.
                    if let key, (message["left"] as? NSNumber)?.intValue ?? 0 == 0, page.heard == page.sent {
                        page.keys.remove(key)
                    }
                    page.ended.insert(run)
                    page.runs.updateValue(mac.now() + waits.grace, forKey: run)
                    clock(page)
                }
            }
            host.told(c, body)
        case "lasts":
            guard shown, let run else { return }
            let ms = (message["ms"] as? NSNumber)?.doubleValue
            page.runs.updateValue(ms.map { mac.now() + $0 / 1000 + waits.grace }, forKey: run)
            clock(page)
        default:
            break
        }
    }

    /// The sound a page asks for, noted so it can be hushed.
    func soundAsked(_ page: Page, _ message: [String: Any]) -> MomentSound? {
        guard let piece = (message["piece"] as? NSNumber)?.intValue, let run = (message["run"] as? NSNumber)?.intValue,
              let name = message["name"] as? String else { return nil }
        let loop = message["loop"] as? Bool ?? false
        let kind = message["kind"] as? String ?? "sound"
        let key = message["key"] as? String
        page.sounds[piece] = (run, loop, key)
        var sound = MomentSound(
            name: name, kind: kind,
            file: (message["file"] as? String).flatMap { files.sound($0, kind: kind) },
            startsMs: (message["starts_ms"] as? NSNumber)?.doubleValue ?? 0, ms: (message["ms"] as? NSNumber)?.doubleValue,
            loud: (message["loud"] as? NSNumber)?.doubleValue ?? 1, loop: loop,
            speed: (message["speed"] as? NSNumber)?.doubleValue ?? 1,
            piece: page.global(piece), run: page.global(run), key: key)
        if let cut = message["cut"] as? [Any], let from = (cut.first as? NSNumber)?.doubleValue {
            (sound.startsMs, sound.back, sound.to) = (from, from, (cut.last as? NSNumber)?.doubleValue)
            // One round is then what is left of the file's own.
            sound.ms = sound.ms.map { max(0, min($0, sound.to ?? $0) - from) }
        }
        return sound
    }

    private func register(_ page: Page, _ run: Int) {
        guard page.runs.index(forKey: run) == nil else { return }
        page.runs.updateValue(nil, forKey: run)
        clock(page)
    }

    /// The separate clock: once every run is past its own end, the page gets `grace` to say `rest`.
    private func clock(_ page: Page) {
        let key = "clock-\(page.number)"
        let ends = page.runs.values.compactMap { $0 }
        guard page.panel != nil, !ends.isEmpty, ends.count == page.runs.count else { return timers.cancel(key) }
        timers.after(key, max(0, ends.max()! - mac.now())) { [weak self, weak page] in
            if let self, let page { self.discard(page) }
        }
    }

    // MARK: - Only while something shows

    /// Turns on exactly what the pages that show need, and off all the rest.
    func settle() {
        let pictured = pictureHolder?.playing == true
        if live.isEmpty && !pictured {
            timers.cancel("ping")
        } else if !timers.has("ping") {
            timers.after("ping", waits.ping, repeats: true) { [weak self] in self?.ping() }
        }
        if picturePage == nil || pictured {
            timers.cancel("warm-picture")
        } else if !timers.has("warm-picture") {
            timers.after("warm-picture", waits.warm) { [weak self] in
                guard let self, let page = self.picturePage else { return }
                self.discard(page)
            }
        }
        if live.isEmpty {
            if spares.isEmpty {
                timers.cancel("warm")
            } else if !timers.has("warm") {
                timers.after("warm", waits.warm) { [weak self] in
                    guard let self else { return }
                    for page in self.spares { self.discard(page) }
                    if self.picturePage == nil { self.files.forget() }
                }
            }
        } else {
            timers.cancel("warm")
        }
        watch("ground", every: 0.1, live.contains { $0.wantsGround || $0.wantsFront })
        // A question of the Mac can come at any time.
        watch("askers", every: 0.25, !askers.isEmpty && !live.isEmpty && !timers.has("ground"))
        watchMouse(live.contains { !$0.taps.isEmpty || $0.wantsPointer || $0.wantsKeys })
        watchMac(!live.isEmpty || pictured)
        sayWindows()
        sayPointers()
    }

    /// Reads the windows again and again while somebody needs to know.
    private func watch(_ name: String, every seconds: Double, _ on: Bool) {
        guard on else { return timers.cancel(name) }
        guard !timers.has(name) else { return }
        timers.after(name, seconds, repeats: true) { [weak self] in self?.look() }
        look()
    }

    private func sayPointers() {
        let wanted = live.reduce(into: Set<String>()) { $0.formUnion($1.others) }
        guard wanted != saidPointers else { return }
        saidPointers = wanted
        onPointers?(wanted)
    }

    private func ping() {
        let now = mac.now()
        let pictured = pictureHolder?.playing == true ? [picturePage].compactMap { $0 } : []
        for page in live + pictured where page.ready {
            if let asked = page.pinged {
                if now - asked > waits.silent { discard(page) }
            } else {
                page.pinged = now
                page.call("return 1") { [weak page] _ in page?.pinged = nil }
            }
        }
    }

    /// All the stage watches of other programs: the mouse. Never a key, so nothing typed elsewhere can leave with a game.
    static let watched: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                                 .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp]

    private func watchMouse(_ on: Bool) {
        if !on {
            for monitor in monitors { NSEvent.removeMonitor(monitor) }
            monitors = []
            return
        }
        guard monitors.isEmpty else { return }
        let events = Self.watched
        // Others' events come to the global monitor, ours to the local one. Neither needs a permission for the mouse.
        if let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] event in
            MainActor.assumeIsolated {
                if event.type == .leftMouseDown || event.type == .rightMouseDown { self?.pressedElsewhere() }
                self?.mouseChanged()
            }
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            MainActor.assumeIsolated {
                if event.type == .leftMouseDown, let panel = event.window as? MomentPanel { self?.clicked(panel) }
                self?.mouseChanged()
            }
            return event
        }) {
            monitors.append(local)
        }
    }

    func mouseChanged() {
        let at = mac.mouse()
        // While a button is held nothing changes hands: a press stays where it started until it is let go.
        let held = mac.buttons() != 0
        for page in live {
            guard let panel = page.panel else { continue }
            let local = CGPoint(x: at.x - panel.frame.minX, y: panel.frame.maxY - at.y)
            if !held {
                let through = page.holes.contains { $0.contains(local) } || !page.taps.contains { $0.contains(local) }
                if panel.ignoresMouseEvents != through { panel.ignoresMouseEvents = through }
            }
            if page.wantsPointer { point(page, "", local) }
        }
        sayWindows()
    }

    /// The person's own pointer is `""`. Each is pushed at most 60 times a second, and where it stops is never lost.
    private func point(_ page: Page, _ who: String, _ at: CGPoint) {
        page.pointed[who, default: Pointed()].next = at
        let key = "pointer-\(page.number)-\(who)"
        guard !timers.has(key) else { return }
        let due = page.pointed[who, default: Pointed()].when + 1.0 / 60 - mac.now()
        if due <= 0 { return sendPointer(page, who) }
        timers.after(key, due) { [weak self, weak page] in
            if let self, let page { self.sendPointer(page, who) }
        }
    }

    private func sendPointer(_ page: Page, _ who: String) {
        guard who.isEmpty ? page.wantsPointer : page.others.contains(who),
              let pointed = page.pointed[who], let at = pointed.next, at != pointed.last else { return }
        page.pointed[who] = Pointed(next: at, last: at, when: mac.now())
        let spot = [Double(at.x), Double(at.y)]
        if who.isEmpty {
            page.call("window.moments.pointer(at); return 1", ["at": spot])
        } else {
            page.call("window.moments.pointer(who, at); return 1", ["who": who, "at": spot])
        }
    }

    private func look() {
        let windows = mac.windows()
        let own = ProcessInfo.processInfo.processIdentifier
        let owners = Set(windows.map(Ledges.owner))
        programs = programs.filter { owners.contains($0.key) }
        for owner in owners where programs[owner] == nil { programs[owner] = mac.program(owner).map(askers.contains) ?? false }
        let asking = Set(programs.filter(\.value).keys)
        for page in live {
            guard let frame = page.panel?.frame else { continue }
            let display = CGRect(x: frame.minX, y: mac.mainHeight() - frame.maxY, width: frame.width, height: frame.height)
            page.holes = Ledges.asking(windows, on: display, by: asking)
            if page.wantsGround {
                let boxes = Ledges.seen(windows, on: display, not: own, asking: asking)
                if boxes != page.ground {
                    page.ground = boxes
                    page.call("window.moments.ground(boxes); return 1", ["boxes": boxes])
                }
            }
            if page.wantsFront {
                // Empty: no window is on this display.
                let front = Ledges.front(windows, on: display, not: own).map { [$0] } ?? []
                if front != page.front {
                    page.front = front
                    page.call("window.moments.front_window(box); return 1", ["box": front.first ?? NSNull() as Any])
                }
            }
        }
    }

    // MARK: - Keys

    func clicked(_ panel: MomentPanel) {
        guard let page = live.first(where: { $0.panel === panel }) else { return }
        page.clicked = mac.now()
        if page.wantsKeys { takeKeys(page) }
    }

    func lostKeys(_ window: NSWindow?) {
        guard let page = live.first(where: { $0.panel === window && $0.panel?.mayBeKey == true }) else { return }
        page.clicked = -1000
        giveKeysBack(page)
    }

    /// A press in another program: the keys are theirs again.
    func pressedElsewhere() {
        for page in live {
            page.clicked = -1000
            giveKeysBack(page)
        }
    }

    private func takeKeys(_ page: Page) {
        guard let panel = page.panel, !panel.mayBeKey else { return }
        panel.mayBeKey = true
        mac.takeKeys(panel)
    }

    private func giveKeysBack(_ page: Page) {
        guard let panel = page.panel, panel.mayBeKey else { return }
        panel.mayBeKey = false
        for name in page.held.values { send(key: name, down: false, to: page) }
        page.held = [:]
        mac.dropKeys(panel)
    }

    private func key(_ page: Page, _ event: NSEvent) {
        let down = event.type == .keyDown
        if !event.modifierFlags.isDisjoint(with: [.command, .control]) {
            page.clicked = -1000
            giveKeysBack(page)
            // The modifier may already have been held when the game took focus.
            if down { event.cgEvent?.copy()?.post(tap: .cgSessionEventTap) }
            return
        }
        if down, event.keyCode == 53 {
            giveKeysBack(page)
            if !page.games.isEmpty { leaveGames(page) }
            return
        }
        guard event.keyCode != 53, let name = Keys.name(event) else { return }
        if down {
            guard !event.isARepeat, page.held[event.keyCode] == nil else { return }
            page.held[event.keyCode] = name
            send(key: name, down: true, to: page)
        } else if let held = page.held.removeValue(forKey: event.keyCode) {
            send(key: held, down: false, to: page)
        }
    }

    /// Every game on this page, at once: what sounds is hushed, then the page takes it away and tells the others.
    private func leaveGames(_ page: Page) {
        for id in page.games { stop(key: id) }
    }

    private func send(key: String, down: Bool, to page: Page) {
        page.call("window.moments.key(name, down); return 1", ["name": key, "down": down])
    }

    // MARK: - The Mac changes

    private func watchMac(_ on: Bool) {
        if !on {
            for (center, observer) in observers { center.removeObserver(observer) }
            observers = []
            return
        }
        guard observers.isEmpty else { return }
        func watch(_ center: NotificationCenter, _ name: Notification.Name, _ then: @escaping (MomentStage) -> Void) {
            observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { then(self) } }
            }))
        }
        let workspace = NSWorkspace.shared.notificationCenter
        watch(workspace, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification) { $0.careAll() }
        watch(workspace, NSWorkspace.screensDidSleepNotification) { $0.sleep(true) }
        watch(workspace, NSWorkspace.screensDidWakeNotification) { $0.sleep(false) }
        watch(.default, Notification.Name.NSProcessInfoPowerStateDidChange) { $0.careAll() }
        watch(.default, ProcessInfo.thermalStateDidChangeNotification) { $0.careAll() }
        watch(.default, NSApplication.didChangeScreenParametersNotification) { $0.screensChanged() }
        observers.append((.default, NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
            let gone = note.object as? NSWindow
            MainActor.assumeIsolated { self?.lostKeys(gone) }
        }))
    }

    private func careAll() {
        for page in live + [picturePage].compactMap({ $0 }) { care(page) }
    }

    func care(_ page: Page) {
        let calm = mac.reduceMotion()
        if page.calm != calm {
            page.calm = calm
            page.call("window.moments.calm(calm); return 1", ["calm": calm])
        }
        let state = ["low_power": mac.lowPower(), "hot": mac.hot(), "asleep": asleep]
        if page.care != state {
            page.care = state
            page.call("window.moments.care?.(state); return 1", ["state": state])
        }
    }

    private func sleep(_ sleeping: Bool) {
        asleep = sleeping
        for page in live {
            if sleeping { page.panel?.orderOut(nil) } else { page.panel?.orderFrontRegardless() }
        }
        careAll()
    }

    private func screensChanged() {
        let screens = mac.screens()
        guard let first = screens.first else { return stopAll() }
        for page in live {
            let screen = screens.first { $0.id == page.display } ?? first
            page.display = screen.id
            page.panel?.setFrame(screen.frame, display: true)
            page.ground = nil
            page.front = nil
        }
        mouseChanged()
    }

    private func sayWindows() {
        guard let onWindows else { return }
        var through: [Int: Bool] = [:]
        var clicks: [CGRect] = []
        for page in live {
            guard let panel = page.panel, panel.windowNumber > 0 else { continue }
            through[panel.windowNumber] = panel.ignoresMouseEvents
            clicks += page.taps.map {
                $0.offsetBy(dx: panel.frame.minX, dy: mac.mainHeight() - panel.frame.maxY)
            }
        }
        var said = through
        for number in saidWindows.keys where through[number] == nil { said[number] = false }
        guard through != saidWindows || clicks != saidClicks else { return }
        (saidWindows, saidClicks) = (through, clicks)
        onWindows(said, clicks)
    }

    // MARK: - For tests

    var census: (panels: Int, monitors: Int, timers: [String], observers: Int) {
        (live.filter { $0.panel != nil }.count, monitors.count, timers.names, observers.count)
    }
}

/// One play, kept until the page has surely run it.
struct Order {
    var row: [String: Any]
    var options: [String: Any]
    var asked: Double
    var cold: Bool
    var game = false
}

struct Waits {
    var warm = 60.0
    var grace = 30.0
    var answer = 1.0
    var ready = 20.0
    var ping = 2.0
    var silent = 3.0
    var keysAfterClick = 1.0
    var keep = 0.3
}
