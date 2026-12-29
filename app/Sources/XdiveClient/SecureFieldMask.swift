import AppKit
import ApplicationServices
import Carbon
import Combine
import Foundation
import XdiveCore

/// Password fields to black out of frames before they are encoded: their
/// bounds only, never their values.
///
/// - **The focused field fails closed.** Every frame asks Accessibility for
///   the focused element: of the focused application on the whole screen (so
///   a password prompt in another process's panel counts), of the shared app
///   in Private mode. The application element gets the short messaging
///   timeout before it is asked. When that element is a password field the
///   frame is masked there.
///   When it cannot tell (an AX error other than "no value", a timeout, an
///   unreadable role, bounds that are missing, empty or not finite) or
///   Accessibility is off, the frame is held: not sent at all.
/// - **Other password fields are best effort.** A scan of the front app's
///   (or the shared app's) windows, bounded by node count, a per-element
///   messaging timeout and a deadline, refreshes asynchronously at most
///   every `ttl` seconds. The first one of an app is waited for. Each field
///   found is asked again where it is. So it is with every other app that
///   can be seen, which is scanned again when something in its windows
///   changes, and ever more rarely when not.
/// - **Nothing of an app is seen before it is scanned.** One that doesn't
///   answer, or whose page only wakes up, gets a few seconds for it. Friends
///   see its windows black until then, and an AI waits.
/// - **A field that took a password stays covered.** Switched to show its
///   letters, it says that it is an ordinary field. It is still the same
///   one, so it is remembered for as long as it is there. When it goes away,
///   its place stays covered until it is known what stands there now.
///
/// Limits: apps that do not report their fields to Accessibility, custom
/// controls, a field past the scan's budget, one that has no name and showed
/// its letters before anybody looked, one that shows them the moment it
/// comes (for half a second), one behind a window that lets it shine
/// through, and windows that macOS shows smaller for a moment (Mission
/// Control).
/// Electron apps and Chromium browsers are asked to expose their tree
/// (AXManualAccessibility, `askForPages`) while capture runs or an AI reads
/// their names, and set back afterwards.
/// When a browser reports the page (AXWebArea) as the focused element, the
/// page is asked for its own focused element, then for the element at the
/// caret (the start of its selected text marker range). Web pages fail
/// closed: the frame is held when the page shows no content to
/// Accessibility (its app is then asked for AXManualAccessibility, whatever
/// it is), when any read on the way fails, and when neither answers, until a
/// check of that page alone (`checkPage`, in the background, cached clean
/// for `pageTTL`) finds no password field in it.
public final class SecureFieldMask: @unchecked Sendable {
    public static let shared = SecureFieldMask()

    /// What to do with one frame.
    public enum Verdict: Equatable, Sendable {
        case mask([CGRect])  // black these out (Quartz global points), then send
        case hold(Hold)  // send nothing
    }

    public enum Hold: String, Equatable, Sendable {
        case focusedUnknown = "frame held: the focused element may be a password field and could not be checked"
        case noBounds = "frame held: focused password field has no bounds"
        case noAccess = "frame held: Accessibility is off, so password fields cannot be hidden"
        case webFieldUnknown = "frame held: the focused field in a web page could not be checked"
        case webPageTooLarge = "frame held: the web page is too large to check for password fields"
        case webPageHidden = "frame held: the web page shows no content to Accessibility"
        case appUnknown = "frame held: an app on the screen could not be checked for password fields yet"
        case onItsWay = "frame held: a password field is being moved"

        /// What the overlay says: "a password field" only when one is focused.
        public var overlayText: String {
            switch self {
            case .noAccess: return "Allow Accessibility to share the screen"
            case .noBounds: return "Screen paused: a password field is focused"
            case .focusedUnknown: return "xdive can't check the focused field for a password. Click into the app to continue."
            case .webFieldUnknown: return "xdive can't check this page for password fields. Click into the page to continue."
            case .webPageTooLarge: return "This page is too large to check for password fields. Click into a field to continue."
            case .webPageHidden: return "xdive can't see this page's content, so it can't check it for password fields."
            case .appUnknown: return "Screen paused: checking an app for password fields"
            case .onItsWay: return "Screen paused: a password field is being moved"
            }
        }
    }

    /// Where the frame comes from.
    public enum Scope: Equatable, Sendable {
        case screen(front: pid_t?)  // the whole display; `front` is the app the scan covers
        case app(pid_t)  // Private mode: the shared app only
    }

    var trusted: () -> Bool = { AXIsProcessTrusted() }
    var focused: (Scope) -> FocusedField = { SecureFieldMask.probeFocused($0) }
    var scan: (pid_t) -> Scan = { SecureFieldMask.scanSecure(pid: $0) }
    /// The same, with what is out of sight in its lists.
    var scanAll: (pid_t) -> Scan = { SecureFieldMask.scanSecure(pid: $0, isAll: true) }
    /// A check of one web page (by `identity`) for password fields.
    var checkPage: (Int) -> PageCheck = { SecureFieldMask.checkRememberedPage($0) }
    /// Local log lines (the client log, never the brain).
    public var onLog: ((String) -> Void)?
    private var cappedLogged = Set<pid_t>()
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
    /// Beside the pictures, and as urgent, also when nobody waits for it: behind builds that took seconds.
    var background: (_ isWaitedFor: Bool, @escaping () -> Void) -> Void = { DispatchQueue.global(qos: .userInteractive).async(execute: $1) }
    let ttl = 0.5
    /// A page check counts for `pageTTL` seconds and is redone after
    /// `pageRefresh`, so a clean page keeps flowing while it is checked again.
    let pageTTL = 1.0
    let pageRefresh = 0.5

    /// The field that has the focus, when it takes a password.
    var inFocus: () -> Field? = { SecureFieldMask.fieldInFocus() }

    /// Every window on the screen, front to back. None: nobody knows.
    var windows: () -> [Window] = { SecureFieldMask.windowsOnScreen() }
    /// One of them.
    var window: (CGWindowID) -> Window? = { SecureFieldMask.window($0) }
    /// Runs this again and again, until it says false.
    var often: (@escaping () -> Bool) -> Void = { step in
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "ai.xdive.follows-a-password", qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: 0.016, leeway: .milliseconds(2))
        timer.setEventHandler { if !step() { timer.cancel() } }
        timer.resume()
    }
    var isRunning: (pid_t) -> Bool = { kill($0, 0) == 0 || errno != ESRCH }
    /// The longest anybody waits for the first scan of an app. It goes on after that, and nothing of the app is seen until its end.
    var firstWait = 0.3
    /// How long an app has to say what it is asked, and an AI waits for that. How long a place stays covered when the app doesn't say
    /// what stands there now.
    static let longestUnknown = 3.0, longestLeft = 10.0

    /// What is known of one app: its password fields, when it is scanned again while it is in front, and how often and when it was.
    private struct Known {
        var fields: [Field] = []
        var next = -Double.infinity
        /// When the first scan began, and the last one that ended.
        var scans = 0, asked: Double?, scanned = 0.0
        /// If not, whoever asks waits for the next scan.
        var isScanned = false
        /// It was asked for everything, and said it or had long enough for it. If not, nothing of it may be seen.
        var isKnown = false
        /// When the rows of its lists that are out of sight are scanned again.
        var deepNext = -Double.infinity
        /// Something changed in its windows since the last scan began, and how long that one took.
        var isChanged = false, took = 0.0
        /// The text fields the last scan found that take no password.
        var ordinary = Set<Int>()
    }

    private let lock = NSCondition()
    private var kept: [pid_t: Known] = [:]
    /// What marks cover on the person's screen.
    private var covers: [UUID: Field] = [:]
    private var scanning = Set<pid_t>()
    /// When the apps behind the one in front are looked for again, and the windows that were there the last time.
    private var othersNext = -Double.infinity
    private var windowsThen = Set<CGWindowID>(), appsThen = Set<pid_t>()
    /// Where the screen changed since then. Nil: anywhere.
    private var changes: [CGRect]?
    private var listeners: [ObjectIdentifier: Hear] = [:]
    private var pageChecks: [Int: (at: Double, result: PageCheck)] = [:]
    private var pageChecking = Set<Int>()
    private var trust: (at: Double, ok: Bool)?
    /// When somebody looked the last time, and whether the passwords that can be read are followed since.
    private var lookedLast = -Double.infinity, isFollowing = false

    /// All that is known now. `known`: the password fields, also when the frame is held. `servesOnce`: one of them shows its
    /// letters or is on its way, so this serves only for the picture it was asked about. `hidden`: where letters are behind
    /// something, so this serves for no picture in which that place changed. `isTooOld`: nobody knows where one was when the screen
    /// showed that picture, because it was found only after that, or nobody looked at it often enough right then.
    public struct Found: Equatable, Sendable {
        public var verdict: Verdict
        public var known: [CGRect] = []
        public var servesOnce = false
        public var hidden: [CGRect] = []
        public var isTooOld = false

        static func mask(_ fields: [CGRect]) -> Found { Found(verdict: .mask(fields), known: fields) }
        static func hold(_ why: Hold) -> Found { Found(verdict: .hold(why)) }
    }

    /// For a picture that the screen showed at `shown`, or now.
    public func verdict(_ scope: Scope, shown: Double? = nil) -> Verdict {
        let found = look(scope, since: shown)
        return found.isTooOld ? .hold(.onItsWay) : found.verdict
    }

    /// For a picture that the screen showed at `since`, or now: whatever could be seen from shortly before that on is covered.
    /// `changed`: where the screen changed since the look before. Nil: anywhere. `without`: the windows that are not in it, so that
    /// what is behind them is. Mostly xdive's own.
    func look(_ scope: Scope, since: Double? = nil, changed: [CGRect]? = nil, without isLeftOut: (Window) -> Bool = { $0.pid == getpid() }) -> Found {
        guard isTrusted() else { return .hold(.noAccess) }
        let pid: pid_t?
        switch scope {
        case .screen(let front): pid = front
        case .app(let p): pid = p
        }
        var focusedField: CGRect?, page: Int?, why: Hold?
        switch focused(scope) {
        case .none: break
        case .webArea(let its): page = its
        case .secure(let rect):
            keep(inFocus())
            focusedField = rect
        case .noBounds: why = .noBounds
        case .unknown: why = .focusedUnknown
        case .hiddenPage: why = .webPageHidden
        case .noAccess: why = .noAccess
        }
        if why == nil {
            // A page that would not say where its focus is: only once a check of
            // that page alone found no password field in it.
            why = page.flatMap { pageHold($0) }
            if case .screen = scope { scanOthers(than: pid, changed) }
            if let pid { scanIfDue([pid]) }
        }
        let shown = since ?? now()
        var now = places(scope, pid, shown, isLeftOut)
        if scanIfDue(now.left) { now = places(scope, pid, shown, isLeftOut) }
        var known = now.rects
        let unknown = unknown(scope, pid, isLeftOut)
        if let unknown {
            // An AI waits for it, but not for ever: then it is black for an AI too, as it is for a friend.
            if unknown.isWaitedFor { why = why ?? .appUnknown }
            known += unknown.places
        }
        if let focusedField { known = [focusedField] + known.filter { $0 != focusedField } }
        return Found(verdict: why.map { .hold($0) } ?? .mask(known), known: known, servesOnce: now.servesOnce || unknown != nil, hidden: now.hidden, isTooOld: now.isTooOld)
    }

    /// Scans these apps, where that is due. What the first scan of one finds is waited for: nothing of that app may be seen before.
    /// True when there was one.
    @discardableResult private func scanIfDue(_ pids: some Collection<pid_t>, waits: Bool = !Thread.isMainThread) -> Bool {
        let end = Date(timeIntervalSinceNow: firstWait)
        lock.lock()
        defer { lock.unlock() }
        func new() -> [pid_t] { pids.filter { kept[$0]?.isScanned != true } }
        let first = waits ? new() : []
        while true {
            let due = pids.filter { !scanning.contains($0) && now() >= kept[$0]?.next ?? -.infinity }
            due.forEach(begin)
            lock.unlock()
            for pid in due {
                // Public #1280: walking our own SwiftUI children from a worker can
                // wait for main while holding the Accessibility lock the next focus
                // check needs, so capture stalled on "may be a password field".
                // Our own windows are scanned on main; other apps stay in the
                // background. The focus check, the mask and every hold are unchanged.
                if pid == getpid() { DispatchQueue.main.async { self.scanNow(pid) } } else { background(first.contains(pid)) { self.scanNow(pid) } }
            }
            lock.lock()
            let left = first.isEmpty ? [] : new()
            guard !left.isEmpty, Date() < end else { return !first.isEmpty }
            if left.contains(where: scanning.contains) { lock.wait(until: end) }
        }
    }

    /// With the lock.
    private func begin(_ pid: pid_t) {
        scanning.insert(pid)
        var its = kept[pid] ?? Known()
        (its.isChanged, its.asked) = (false, its.asked ?? now())
        kept[pid] = its
    }

    /// `isAll`: also the rows of its lists that are out of sight, so they are known before they come into sight. That is slow, so
    /// it takes a hundredth of the time at most, but for the first time and when the app opened a window.
    private func scanNow(_ pid: pid_t, isAll: Bool = false) {
        let began = now()
        let found = isAll ? scanAll(pid) : scan(pid)
        // One that it did not come across may be gone, and what stands there now was found already.
        let missed = lock.withLock { kept[pid]?.fields ?? [] }.filter { field in field.left == nil && !found.fields.contains { $0.id == field.id } }
        let gone = Set(missed.filter { $0.now?() == .gone }.map(\.id)), t = now()
        lock.lock()
        let before = (kept[pid]?.fields ?? []).map { field in
            var field = field
            if field.left == nil, gone.contains(field.id) { field.left = began }
            return field
        }
        var its = kept[pid] ?? Known()
        let fields = Self.toCover(found, before: before, ordinary: its.ordinary, began, t, isAll: isAll)
        // It costs the app time too, so a long one is not made again soon, unless somebody waits for what it finds. On a busy Mac
        // it takes longer than that, and costs no more.
        let took = min(0.3, t - began), goesOn = !isAll && found.isShort && t >= its.deepNext
        if isAll {
            its.deepNext = t + 100 * took
        } else {
            its.isKnown = its.isKnown || !found.isCut && (!found.isPart || t - (its.asked ?? began) >= Self.longestUnknown)
            let isWaitedFor = !its.isKnown || fields.contains { $0.left != nil && $0.ended == nil }
            (its.next, its.scanned, its.took) = (t + (isWaitedFor ? 0.1 : max(ttl, 10 * took)), began, took)
            its.scans += found.isPart ? 0 : 1
        }
        // When a field went away meanwhile, this scan may not have seen what stands there now.
        its.isScanned = !before.contains { $0.left ?? began > began }
        if !its.isScanned { its.next = -.infinity }
        (its.fields, its.ordinary) = (fields, Set(found.fields.map(\.id)).subtracting(fields.map(\.id)))
        kept[pid] = its
        kept = kept.filter { $0.key == pid || isRunning($0.key) || $0.value.fields.contains { t - $0.seen < Self.mostOnItsWay } }
        if !goesOn { scanning.remove(pid) }
        let isLogged = found.capped && !isAll && cappedLogged.insert(pid).inserted
        let hear = fields.allSatisfy { field in before.contains { $0.id == field.id } } ? [] : Array(listeners.values)
        lock.broadcast()
        lock.unlock()
        if isLogged {
            onLog?("password scan of pid \(pid) stopped at its limit: password fields past it are not hidden")
        }
        for tell in hear { tell {} }
        if goesOn { scanNow(pid, isAll: true) }
    }

    /// Every other app in sight may show a password too. They are looked for four times a second. The first scan of one is waited
    /// for, all at the same time. After that it is scanned when something changed in its windows, as often as the one in front. If
    /// not, a second later, then two, four, and at last once a minute. That begins anew when it opens a window.
    private func scanOthers(than front: pid_t?, _ changed: [CGRect]?) {
        lock.lock()
        let t = now(), due = t >= othersNext
        let places = changed.flatMap { new in changes.map { $0 + new } }.flatMap { $0.count > 200 ? nil : $0 }
        changes = due ? [] : places
        if due { othersNext = t + 0.25 }
        lock.unlock()
        guard due else { return }
        let normal = Self.normal
        let open = windows().filter { normal.contains($0.layer) }
        let touched = places.flatMap { Self.owners(of: $0, open) } ?? Set(open.map(\.pid))
        let others = Array(Set(open.map(\.pid)).subtracting([front, getpid()].compactMap(\.self)))
        let before = lock.withLock { () -> Set<CGWindowID> in defer { (windowsThen, appsThen) = (Set(open.map(\.id)), Set(others)) }; return windowsThen }
        let opened = Set(open.filter { !before.contains($0.id) }.map(\.pid))
        lock.withLock {
            for pid in opened {
                kept[pid]?.scans = 0
                kept[pid]?.deepNext = -.infinity
            }
        }
        scanIfDue(lock.withLock { others.filter { kept[$0]?.isScanned != true } })
        let again = others.filter { pid in
            lock.withLock {
                guard var its = kept[pid] else { return false }
                let ago = t - its.scanned
                guard ago > 0 else { return false }
                if touched.contains(pid) { its.isChanged = true }
                kept[pid] = its
                guard its.isScanned, !scanning.contains(pid) else { return false }
                guard opened.contains(pid) || its.isChanged && ago >= max(ttl, 20 * its.took) || ago >= min(60, pow(2, Double(its.scans - 1))) else { return false }
                begin(pid)
                return true
            }
        }
        for pid in again { background(false) { self.scanNow(pid) } }  // each by itself, so that a slow one is in nobody's way
    }

    /// The layers of windows that show what an app has to show.
    private static let normal = 0..<Int(CGWindowLevelForKey(.dockWindow))

    /// The apps whose windows can be seen at these places.
    private static func owners(of places: [CGRect], _ windows: [Window]) -> Set<pid_t>? {
        var rest = places, all = Set<pid_t>()
        for window in windows where !rest.isEmpty {
            if rest.contains(where: window.rect.intersects) { all.insert(window.pid) }
            rest = window.hidden.reduce(rest) { rest, hidden in rest.flatMap { PictureGate.outside($0, hidden) } }
            if rest.count > 400 { return nil }
        }
        return all
    }

    /// What can be seen of the apps that are not known yet, and whether it is worth waiting for one of them. Nil: they all are known.
    private func unknown(_ scope: Scope, _ pid: pid_t?, _ isLeftOut: (Window) -> Bool) -> (places: [CGRect], isWaitedFor: Bool)? {
        let t = now(), apps: Set<pid_t> = if case .app(let its) = scope { [its] } else { lock.withLock { appsThen }.union([pid].compactMap(\.self)) }
        /// Whether each may still say in time what it is asked.
        let news = lock.withLock {
            apps.filter { $0 != getpid() && kept[$0]?.isKnown != true }.reduce(into: [pid_t: Bool]()) { $0[$1] = t - (kept[$1]?.asked ?? t) < Self.longestUnknown }
        }
        guard !news.isEmpty else { return nil }
        if case .app = scope { return ([], true) }
        var parts = [CGRect](), over = [CGRect](), isWaitedFor = false
        for window in windows() where window.hides && !isLeftOut(window) {
            if let isInTime = news[window.pid] {
                let seen = over.reduce([window.rect]) { rest, hidden in rest.flatMap { PictureGate.outside($0, hidden) } }
                parts += seen
                isWaitedFor = isWaitedFor || isInTime && !seen.isEmpty
            }
            over += window.hidden
        }
        guard !parts.isEmpty else { return nil }
        scanIfDue(news.keys, waits: false)
        return (parts, isWaitedFor)
    }

    /// Called when something else has to be hidden than was known. `isHidden`: whoever looks sees nothing any more that was let through before.
    typealias Hear = (_ isHidden: @escaping @Sendable () -> Void) -> Void
    /// `who` hears when a scan found something, and when a mark covers something or doesn't any more, until it says nil.
    func news(for who: AnyObject, _ hear: Hear?) { lock.withLock { listeners[ObjectIdentifier(who)] = hear } }

    // MARK: - What a mark covers

    /// Something stays black in every picture as long as somebody holds this.
    final class Cover: Sendable {
        private let id: UUID, mask: SecureFieldMask
        fileprivate init(_ id: UUID, _ mask: SecureFieldMask) { (self.id, self.mask) = (id, mask) }
        deinit { mask.uncover(id) }
    }

    /// The app of a place that belongs to none. It stands still.
    static let nobody: pid_t = 0

    /// Black from now on, wherever it goes, until nobody holds what comes back. `isBlack` comes once: true when nobody who looks sees it
    /// any more, false when that takes longer than `limit`.
    func cover(_ field: Field, within limit: Double = 2, _ isBlack: @escaping @Sendable (Bool) -> Void) -> Cover {
        let id = UUID()
        var field = field
        field.cover = id
        if field.now != nil { field.isFound(at: now()) }  // what stands still was there before, too
        let hear = lock.withLock { () -> [Hear] in
            covers[id] = field
            return Array(listeners.values)
        }
        let all = hear.count, one = DispatchSemaphore(value: 0), end = DispatchTime.now() + limit
        for tell in hear { tell { one.signal() } }
        DispatchQueue.global(qos: .userInitiated).async { isBlack((0..<all).allSatisfy { _ in one.wait(timeout: end) == .success }) }
        return Cover(id, self)
    }

    private func uncover(_ id: UUID) {
        let hear = lock.withLock { () -> [Hear] in
            covers[id] = nil
            return Array(listeners.values)
        }
        for tell in hear { tell {} }
    }

    // MARK: - The fields that are known

    /// So long before the screen showed a picture, what is in it may have been where it is in the picture. And no picture comes later
    /// than after `mostOnItsWay`.
    static let onItsWay = 0.2, mostOnItsWay = 2.0
    /// What an app says of a field that moves may be this late. The picture is ahead of it then.
    static let late = 0.05
    /// Three looks in this time, one of them after a picture, tell where something was in it, even when it shakes.
    static let threeLooks = 0.08
    /// When an app says nothing for this long, its window is black as long as a password in it could be read.
    static let longestSilent = 0.5

    /// A text field of an app.
    struct Field: @unchecked Sendable {
        /// What it says of itself now.
        enum Now: Equatable {
            case here(CGRect, isSecure: Bool)
            case silent  // no answer in time
            case gone
        }

        /// The app it was found in, and the process that draws it.
        var pid: pid_t, drawnBy: pid_t
        var id: Int
        var isSecure: Bool
        /// Its name says that it takes a password, whatever kind of field it says it is.
        var isNamedSo = false
        /// The last scan came across it. If not, its page may be behind another tab.
        var isFound = true
        /// The mark that covers it. No scan looks for it, and none lets go of it.
        var cover: UUID?
        /// Whether something of it could be seen at the last look, and when that was so the last time.
        var isInSight = false, seen = -Double.infinity
        /// When it went away. Its place is covered until a later scan has found what stands there now.
        var left: Double?
        /// Since then that is known, so only the pictures from before are covered. Some may still be on their way.
        var ended: Double?
        /// When its letters could be read the last time.
        var readable = -Double.infinity
        /// The window it is in.
        var home: Window?
        /// Since when its app doesn't answer, and until when it isn't asked again.
        var silent: Double?, quietUntil = -Double.infinity
        /// Nil: nobody may ask it. It is where the last scan found it.
        var now: (() -> Now)?
        /// Whether its own app says that it can be seen where it is.
        var isSeen: () -> Bool = { true }
        /// Where it was lately, up to now, and when its app said so.
        private var trail: [(at: Double, rect: CGRect)], looks: [Double] = []

        init(pid: pid_t, drawnBy: pid_t? = nil, id: Int, isSecure: Bool, isNamedSo: Bool = false, rect: CGRect, now: (() -> Now)? = nil, isSeen: @escaping () -> Bool = { true }) {
            (self.pid, self.drawnBy, self.id, self.isSecure, self.isNamedSo, self.now, self.isSeen) = (pid, drawnBy ?? pid, id, isSecure, isNamedSo, now, isSeen)
            trail = [(-.infinity, rect)]
        }

        /// It is known from now on, and not where it was before.
        mutating func isFound(at t: Double) { (trail, looks) = ([(t, rect)], [t]) }
        func isKnown(at t: Double) -> Bool { trail[0].at <= t }

        var rect: CGRect { trail[trail.count - 1].rect }
        func isIn(_ window: Window) -> Bool { [pid, drawnBy].contains(window.pid) && window.rect.intersects(rect) }
        /// Whether nobody can tell where it was when the screen showed a picture at `shown`. Its dots tell nobody anything.
        func isLost(at shown: Double, _ t: Double) -> Bool {
            guard now != nil, left == nil, t - readable < SecureFieldMask.mostOnItsWay else { return false }
            let next = looks.firstIndex { $0 >= shown } ?? looks.count
            return next < 2 || (next < looks.count ? looks[next] : t) - looks[next - 2] > SecureFieldMask.threeLooks
        }
        /// Whether somebody has to look at it all the time.
        func isFollowed(_ t: Double) -> Bool { now != nil && left == nil && t >= quietUntil && t - min(readable, seen) < SecureFieldMask.mostOnItsWay }

        /// It moved a moment ago, so by the next picture it may be somewhere else.
        func isMoving(_ t: Double) -> Bool { trail.contains { $0.rect != rect && t - $0.at < SecureFieldMask.onItsWay } }

        mutating func went(to rect: CGRect, at t: Double) {
            if rect == self.rect, trail.count > 1, trail[trail.count - 2].rect == rect { trail.removeLast() }  // at rest
            trail.removeFirst(trail.lastIndex { t - $0.at >= SecureFieldMask.mostOnItsWay } ?? 0)
            trail.append((t, rect))
        }

        /// Its app was asked at `t`: what it says of it, if anything, and the window it is in, as that one is now.
        mutating func heard(_ answer: Now?, in window: Window?, at t: Double) {
            guard t >= trail[trail.count - 1].at else { return }  // somebody else asked after that
            // What its app says may come later than its window moves, or not at all.
            if let window, let old = home, old.id == window.id {
                let (x, y) = (window.rect.minX - old.rect.minX, window.rect.minY - old.rect.minY)
                if x != 0 || y != 0 { went(to: rect.offsetBy(dx: x, dy: y), at: t) }
                home = window
            }
            switch answer {
            case .here(let rect, let isSecure):
                (self.isSecure, silent) = (isSecure, nil)
                went(to: rect, at: t)
                looks.removeFirst(looks.lastIndex { t - $0 >= SecureFieldMask.mostOnItsWay } ?? 0)
                looks.append(t)
            case .silent: silent = silent ?? t
            case .gone: left = t
            case nil: break
            }
            if !isSecure, left == nil { readable = t }
        }

        /// It stands where `former` stood. There may have been more than one, one after the other.
        mutating func follows(_ former: Field, at t: Double) {
            (home, isInSight, seen, readable) = (former.home, isInSight || former.isInSight, max(seen, former.seen), max(readable, former.readable))
            looks = (former.looks + looks).sorted()
            trail = (former.trail + trail.dropLast()).sorted { $0.at < $1.at } + [(t, rect)]
        }

        /// Where it was a moment before `t`, up to now.
        func places(at t: Double) -> [CGRect] { trail.filter { t - $0.at < SecureFieldMask.onItsWay }.map(\.rect) + [rect] }

        /// Every place where a picture that the screen showed at `since` may show it: where it was from then on, what lies between,
        /// and where it is by now if it goes on like that.
        func places(since: Double) -> [CGRect] {
            let trail = trail[(trail.lastIndex { $0.at <= since } ?? 0)...]
            var all = [trail[trail.startIndex].rect]
            for (from, to) in zip(trail, trail.dropFirst()) where to.rect != from.rect {
                let on = to.at > from.at ? SecureFieldMask.late / max(to.at - from.at, 0.008) : 0
                func further(_ by: CGFloat) -> CGFloat { min(100, max(-100, by * on)) }
                let next = to.rect.offsetBy(dx: further(to.rect.minX - from.rect.minX), dy: further(to.rect.minY - from.rect.minY))
                all.append(from.rect.union(to.rect).union(next))
            }
            return all.filter { place in !all.contains { $0 != place && $0.contains(place) } }
        }
    }

    /// The places to cover now.
    private struct Places {
        var rects: [CGRect] = [], hidden: [CGRect] = []
        var servesOnce = false, isTooOld = false
        /// The apps that took a field away, and nobody knows yet what stands there now.
        var left = Set<pid_t>()
    }

    /// Changes what is known of a field, whoever else changed it meanwhile. One that isn't known any more is changed only here.
    private func change(_ field: inout Field, _ how: (inout Field) -> Void) {
        lock.withLock {
            if let cover = field.cover {
                let its = covers[cover]
                if let its { field = its }
                how(&field)
                if its != nil { covers[cover] = field }
                return
            }
            let at = kept[field.pid]?.fields.firstIndex { [id = field.id] in $0.id == id }
            if let at, let its = kept[field.pid]?.fields[at] { field = its }
            how(&field)
            if let at { kept[field.pid]?.fields[at] = field }
        }
    }

    /// Asks where a field is now. `window`: the one it is in, as it is now.
    private func ask(_ field: inout Field, in window: Window?) -> Field.Now? {
        let t = now(), answer = field.left == nil && t >= field.quietUntil ? field.now?() : nil
        change(&field) { $0.heard(answer, in: window, at: t) }
        lock.withLock {
            guard answer == .gone, field.cover == nil, var its = kept[field.pid] else { return }
            // What stands there now has to be known before anybody sees it.
            (its.isScanned, its.next, its.scans) = (false, -.infinity, 0)
            kept[field.pid] = its
        }
        return answer
    }

    /// While somebody looks, a password that can be read is asked about all the time. So it is known where it was in every picture,
    /// however few there are. False: nobody looks any more, or there is none.
    private func follow() -> Bool {
        let t = now()
        let fields = lock.withLock { () -> [Field] in
            let its = t - lookedLast < 1 ? (kept.values.flatMap(\.fields) + covers.values).filter { $0.isFollowed(t) } : []
            isFollowing = !its.isEmpty
            return its
        }
        for var field in fields where ask(&field, in: field.home.flatMap { window($0.id) }) == .gone && field.cover == nil { scanIfDue([field.pid]) }
        return !fields.isEmpty
    }

    /// Where the known fields are and were a moment ago, because a picture on its way may show either. It counts for every app
    /// that can be seen, not only the one in front.
    private func places(_ scope: Scope, _ pid: pid_t?, _ shown: Double, _ isLeftOut: (Window) -> Bool) -> Places {
        let t = now()
        lock.lock()
        lookedLast = t
        var fields = pid.flatMap { kept[$0]?.fields } ?? []
        if case .screen = scope { fields += kept.flatMap { $0.key == pid ? [] : $0.value.fields } }
        fields += covers.values.filter { if case .app = scope { [pid, Self.nobody].contains($0.pid) } else { true } }
        lock.unlock()
        var out = Places(), isFollowed = false
        guard !fields.isEmpty else { return out }
        let all = self.windows()
        let windows: [Window]? = if case .screen = scope, !all.isEmpty { all.filter { !isLeftOut($0) } } else { nil }
        for var field in fields {
            if field.ended == nil {
                let answer = ask(&field, in: all.first { $0.id == field.home?.id })
                let asIts = { if case .here = answer { field.isSeen() } else { true } }
                var (isInSight, home) = Self.sight(of: field, windows, asIts)
                // Wherever the person sees a cover it is black, whatever window that is. Only what is left out of the picture can't be seen in it.
                if !isInSight, field.cover != nil, !all.contains(where: { isLeftOut($0) && field.isIn($0) }) { isInSight = asIts() }
                change(&field) {
                    if isInSight || $0.isInSight { $0.seen = t }
                    $0.isInSight = isInSight
                    let its = windows == nil ? all.first(where: $0.isIn) : home
                    if its?.id != $0.home?.id { $0.home = its }
                    if answer == .silent, $0.pid != pid { $0.quietUntil = t + 2 }  // a program that hangs holds up nobody else's pictures
                }
                if field.left != nil, field.cover == nil { out.left.insert(field.pid) }
                if isInSight {
                    if !field.isSecure || field.isMoving(t) || field.left != nil { out.servesOnce = true }
                } else if !field.isSecure, field.left == nil {
                    out.hidden.append(field.rect)
                }
                isFollowed = isFollowed || field.isFollowed(t)
            }
            // Nobody looked at one that was found only now, so it may have been in sight then.
            guard field.seen > shown - Self.onItsWay || !field.isKnown(at: shown) else { continue }
            out.rects += field.places(since: shown - Self.onItsWay).filter { !out.rects.contains($0) }
            if !field.isKnown(at: shown) { out.isTooOld = true }
            guard field.isLost(at: shown, t) else { continue }
            out.servesOnce = true
            if let silent = field.silent, t - silent >= Self.longestSilent, let home = field.home { out.rects.append(home.rect) } else { out.isTooOld = true }
        }
        if isFollowed, lock.withLock({ defer { isFollowing = true }; return !isFollowing }) { often { [weak self] in self?.follow() ?? false } }
        return out
    }

    /// Whether something of a field can be seen among these windows, front to back, and which one it is in. `asIts`: its own app
    /// says so. That is asked when it may be behind another tab, or another window of the same app. Without windows only that counts.
    private static func sight(of field: Field, _ windows: [Window]?, _ asIts: () -> Bool) -> (Bool, Window?) {
        if field.cover != nil, field.pid == nobody { return (true, nil) }
        guard let windows else { return (field.isFound || asIts(), field.home) }
        let its = windows.indices.filter { field.isIn(windows[$0]) }
        guard let front = its.first else { return (false, nil) }
        let rest = windows[..<front].flatMap(\.hidden).reduce([field.rect]) { rest, hidden in rest.flatMap { PictureGate.outside($0, hidden) } }
        return (!rest.isEmpty && (field.isFound && its.count == 1 || asIts()), windows[front])
    }

    private func keep(_ field: Field?) {
        guard var field else { return }
        field.isFound(at: now())
        lock.withLock { if kept[field.pid]?.fields.contains(where: { $0.id == field.id }) != true { kept[field.pid, default: Known()].fields.append(field) } }
    }

    /// The fields to cover from now on: those that are known (`before`), and every other one a scan (from `began` to `t`) found that
    /// takes a password or stands where one stood that went away. Those the scan did not come across are remembered as long as
    /// they are there.
    static func toCover(_ found: Scan, before: [Field], ordinary: Set<Int> = [], _ began: Double, _ t: Double, isAll: Bool = false) -> [Field] {
        var known = before.compactMap { was -> Field? in
            var was = was
            let its = found.fields.first { $0.id == was.id }
            was.isFound = its != nil || isAll && was.isFound  // that one ends early
            if was.now == nil {
                guard let its else { return nil }
                was.isSecure = its.isSecure
                was.went(to: its.rect, at: t)
            }
            return was
        }
        var new = found.fields.filter { field in !known.contains { $0.id == field.id && $0.left == nil } }, successors = Set<Int>()
        for i in new.indices { new[i].isFound(at: t) }
        for former in known where former.left != nil {
            // While it moves, what its app says of it may be a little late.
            let lately = former.places(at: t)
            func far(_ i: Int) -> CGFloat { lately.map { a in abs(a.minX - new[i].rect.minX) + abs(a.minY - new[i].rect.minY) + abs(a.width - new[i].rect.width) }.min() ?? .infinity }
            let near = former.ended != nil ? [] : new.indices.filter { !ordinary.contains(new[$0].id) && far($0) < 40 }
            guard let i = new.firstIndex(where: { $0.id == former.id }) ?? near.min(by: { far($0) < far($1) }) else { continue }
            new[i].follows(former, at: t)
            successors.insert(new[i].id)
            known.removeAll { $0.id == former.id }
        }
        // Nothing took its place. The app may have been slow to say so.
        for i in known.indices where known[i].ended == nil && began - (known[i].left ?? .infinity) >= (found.isPart ? longestLeft : 0.5) {
            (known[i].ended, known[i].seen) = (began, min(known[i].seen, known[i].left ?? began))
        }
        known.removeAll { t - ($0.ended ?? .infinity) > mostOnItsWay }
        return known + new.filter { $0.isSecure || $0.isNamedSo || successors.contains($0.id) }
    }

    /// Focus is somewhere in this page and the page would not say where. Held
    /// unless a check of the page under `pageTTL` old found no password field;
    /// a page check is started when none is under `pageRefresh` old. Held on
    /// the first frames of a page, while a check fails or times out, and
    /// with its own reason when even the page check stops at its limit.
    private func pageHold(_ page: Int) -> Hold? {
        lock.lock()
        let cached = pageChecks[page]
        let age = cached.map { now() - $0.at } ?? .infinity
        let due = !pageChecking.contains(page) && age >= pageRefresh
        if due { pageChecking.insert(page) }
        lock.unlock()
        if due {
            background(false) { [self] in
                let result = checkPage(page)
                lock.lock()
                let t = now()
                pageChecks = pageChecks.filter { t - $0.value.at < 10 }
                pageChecks[page] = (t, result)
                pageChecking.remove(page)
                lock.unlock()
            }
        }
        guard let cached, age < pageTTL else { return .webFieldUnknown }
        switch cached.result {
        case .clean: return nil
        case .capped: return .webPageTooLarge
        case .found, .failed: return .webFieldUnknown
        }
    }

    private func isTrusted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let t = now()
        if let trust, t - trust.at < 1 { return trust.ok }
        let ok = trusted()
        trust = (t, ok)
        return ok
    }

    // MARK: - The focused element

    /// What the focused element is, for masking.
    public enum FocusedField: Equatable, Sendable {
        case none  // nothing focused, or not a password field
        case webArea(page: Int)  // a web page (its identity) whose focused element could not be found
        case hiddenPage  // a web page with no children: its content is not shown to Accessibility
        case secure(CGRect)
        case noBounds  // a password field whose bounds are missing, empty or not finite
        case unknown  // an AX error, a timeout or an unreadable role: cannot tell
        case noAccess  // kAXErrorAPIDisabled: no Accessibility permission
    }

    /// One attribute read. `absent` is only kAXErrorNoValue or
    /// kAXErrorAttributeUnsupported; every other error is `failed`.
    public enum AXRead<T> {
        case value(T)
        case absent
        case failed(AXError)

        func isValue(_ which: (T) -> Bool) -> Bool { if case .value(let v) = self { which(v) } else { false } }

        init(_ err: AXError, _ value: T?) {
            switch err {
            case .success: self = value.map { .value($0) } ?? .failed(.failure)
            case .noValue, .attributeUnsupported: self = .absent
            default: self = .failed(err)
            }
        }
    }

    /// The decision from the answers, kept pure so every error class is tested.
    public static func classify<E>(focus: AXRead<E>, role: (E) -> AXRead<String>, subrole: (E) -> AXRead<String>,
                                   frame: (E) -> AXRead<CGRect>) -> FocusedField {
        func failed(_ e: AXError) -> FocusedField { e == .apiDisabled ? .noAccess : .unknown }
        let element: E
        switch focus {
        case .value(let e): element = e
        case .absent: return .none
        case .failed(let e): return failed(e)
        }
        var names = [String]()
        for read in [role(element), subrole(element)] {
            switch read {
            case .value(let s): names.append(s)
            case .absent: names.append("")
            case .failed(let e): return failed(e)
            }
        }
        guard ElementContext.isSecure(role: names[0], subrole: names[1]) else { return .none }
        switch frame(element) {
        case .value(let f):
            let parts = [f.origin.x, f.origin.y, f.size.width, f.size.height]
            guard parts.allSatisfy(\.isFinite), f.size.width > 0, f.size.height > 0 else { return .noBounds }
            return .secure(f)
        case .absent: return .noBounds
        case .failed(let e): return e == .apiDisabled ? .noAccess : .noBounds
        }
    }

    /// AX messaging timeout for every element these checks touch, so a hung
    /// app cannot stall capture. Never set on the system-wide element: that
    /// would change it for every AX call in the app.
    static let messagingTimeout: Float = 0.08
    /// The longest a frame waits for the focused-element answer.
    static let focusWait = 0.1
    private static let prober = Prober()

    /// The Accessibility reads the probe makes, as closures so every answer
    /// (and every error) can be stubbed in tests.
    struct AXOps<E> {
        var focusedApp: () -> AXRead<E>  // the system-wide element's focused application
        /// Whether `front` owns the frontmost on-screen window at any level,
        /// apart from windows that never take focus (`frontIsOnTop`), for the
        /// fallback below. False (hold) unless stubbed or live.
        var frontOnTop: (pid_t) -> Bool = { _ in false }
        /// Secure Input is on (`IsSecureEventInputEnabled`): some process is
        /// taking a password or other secret right now.
        var secureInput: () -> Bool = { false }
        var app: (pid_t) -> E
        var setTimeout: (E) -> Void
        var focused: (E) -> AXRead<E>  // kAXFocusedUIElementAttribute
        var role: (E) -> AXRead<String>
        var subrole: (E) -> AXRead<String>
        var frame: (E) -> AXRead<CGRect>
        var caret: (E) -> AXRead<E>  // a web area's element at the start of its selection
        var parent: (E) -> AXRead<E>
        var childCount: (E) -> AXRead<Int>
        var same: (E, E) -> Bool
        var identity: (E) -> Int  // the same for the same element across reads (page ids)
        var onPage: (E) -> Void  // a page that would not say where its focus is (kept for `checkPage`)
        var emptyPage: (E) -> Void  // the app element, when its focused page shows no content
        var secure: (E, _ app: E) -> Void = { _, _ in }  // the password field that has the focus (kept for `inFocus`)
        var children: (E) -> AXRead<[E]>
        var search: (E) -> AXRead<[E]>  // text fields under a page; absent when the browser does not support it
        var now: () -> Double
        /// The elements under a name: an app's windows, what is in an element, the rows of a list that are in sight.
        var parts: (E, _ name: String) -> (AXError, [E]) = { _, _ in (.attributeUnsupported, []) }
    }

    /// The focused field for `scope`. The whole screen asks the focused
    /// application, never the system-wide element for the focused element:
    /// the application element gets the messaging timeout first, so a hung
    /// app answers within it (the system-wide element keeps the default).
    ///
    /// Fallback (public #1217): on some Macs the system-wide focused-application
    /// read fails with kAXErrorCannotComplete every time while each app answers
    /// for itself. Then the frontmost app is asked instead, but only when no
    /// other process has a window above that app's top window, at any level
    /// (`frontIsOnTop`): a password manager's quick panel, a launcher or an
    /// authentication dialog can take focus without its app becoming
    /// frontmost, and keeps the frame held. In the fallback the frame is also
    /// held when the frontmost app names no focused element (the focus may be
    /// in another process) and, unless a password field was found, while
    /// Secure Input is on (some process is taking a secret; this also holds
    /// under Terminal's Secure Keyboard Entry). Every other failure still holds.
    static func focusedField<E>(_ scope: Scope, _ ax: AXOps<E>) -> FocusedField {
        var app: AXRead<E>
        var fallback = false
        switch scope {
        case .screen(let front):
            app = ax.focusedApp()
            if case .failed(.cannotComplete) = app, let front, ax.frontOnTop(front) {
                app = .value(ax.app(front))
                fallback = true
            }
        case .app(let pid): app = .value(ax.app(pid))
        }
        let focus: AXRead<E>
        switch app {
        case .value(let a):
            ax.setTimeout(a)
            focus = ax.focused(a)
        case .absent: focus = .absent
        case .failed(let e): focus = .failed(e)
        }
        if fallback, case .absent = focus { return .unknown }
        if case .value(let e) = focus { ax.setTimeout(e) }
        let field: FocusedField
        switch webFocus(focus, ax) {
        case .element(let resolved):
            field = classify(focus: resolved, role: ax.role, subrole: ax.subrole, frame: ax.frame)
            if case .secure = field, case .value(let e) = resolved, case .value(let a) = app { ax.secure(e, a) }
        case .page(let page):
            ax.onPage(page)
            field = .webArea(page: ax.identity(page))
        case .emptyPage:
            // Its web content is not exposed: ask that app for its tree,
            // whatever it is (a browser this app does not list).
            if case .value(let a) = app { ax.emptyPage(a) }
            field = .hiddenPage
        case .failed(let e): field = e == .apiDisabled ? .noAccess : .unknown
        }
        // Fallback under Secure Input: a secret is being typed somewhere, and
        // the frontmost app found no password field, so it may be elsewhere.
        if fallback, ax.secureInput() {
            switch field {
            case .none, .webArea: return .unknown
            default: break
            }
        }
        return field
    }

    /// What the web path found: an element to classify, a page that would
    /// not say where its focus is, a page with no children, or a failure
    /// (both held as unknown).
    enum WebFocus<E> {
        case element(AXRead<E>)
        case page(E)
        case emptyPage
        case failed(AXError)
    }
    struct WebReadFailed: Error { let error: AXError }

    /// A browser may report the page (AXWebArea) as the focused element. Ask
    /// the page for its focused element (a frame's page is asked in turn), then
    /// for the element at the caret. A caret element inside a password field
    /// counts as that field. Fails closed: a page with no children (its web
    /// content is not exposed, or not built yet), any read that fails (not
    /// merely absent) and frames nested past four levels are `failed`.
    static func webFocus<E>(_ focus: AXRead<E>, _ ax: AXOps<E>) -> WebFocus<E> {
        func get<T>(_ r: AXRead<T>) throws -> T? {
            switch r {
            case .value(let v): return v
            case .absent: return nil
            case .failed(let e): throw WebReadFailed(error: e)
            }
        }
        func isWebArea(_ e: E) throws -> Bool { try get(ax.role(e)) == "AXWebArea" }
        func isSecure(_ e: E) throws -> Bool {
            ElementContext.isSecure(role: try get(ax.role(e)) ?? "", subrole: try get(ax.subrole(e)) ?? "")
        }
        // The caret may sit in a part of the field (its text): up to three parents.
        func field(_ e: E) throws -> E {
            var cur = e
            for _ in 0..<3 {
                guard let p = try get(ax.parent(cur)) else { break }
                ax.setTimeout(p)
                if try isWebArea(p) { break }
                if try isSecure(p) { return p }
                cur = p
            }
            return e
        }
        guard case .value(let top) = focus, case .value("AXWebArea") = ax.role(top) else { return .element(focus) }
        do {
            var area = top
            for _ in 0..<4 {  // nested frames
                guard let n = try get(ax.childCount(area)), n > 0 else { return .emptyPage }
                var inner: E?
                if let f = try get(ax.focused(area)), !ax.same(f, area) {
                    ax.setTimeout(f)
                    if try !isWebArea(f) { return .element(.value(try field(f))) }
                    inner = f
                }
                if let c = try get(ax.caret(area)), !ax.same(c, area) {
                    ax.setTimeout(c)
                    if try !isWebArea(c) { return .element(.value(try field(c))) }
                }
                guard let next = inner else { return .page(area) }
                area = next
            }
            return .failed(.failure)
        } catch let f as WebReadFailed {
            return .failed(f.error)
        } catch {
            return .failed(.failure)
        }
    }

    /// System processes whose windows never take keyboard focus: the Dock,
    /// the menu bar and its system items. Any other process's window above
    /// the frontmost app's keeps the fallback off.
    /// Each name with the exact executables it may run from: the sealed
    /// system volume, never /System/Volumes/ (the writable data volume).
    static let nonFocusOwners: [String: Set<String>] = {
        let windowServer: Set<String> = [
            "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/WindowServer",
            "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer",
        ]
        return [
            "Dock": ["/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"],
            "SystemUIServer": ["/System/Library/CoreServices/SystemUIServer.app/Contents/MacOS/SystemUIServer"],
            "Control Center": ["/System/Library/CoreServices/ControlCenter.app/Contents/MacOS/ControlCenter"],
            "Window Server": windowServer,
            "WindowServer": windowServer,
        ]
    }()

    /// The executable of a process (proc_pidpath); nil when it cannot be read.
    static func processPath(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }

    /// One of `nonFocusOwners`, checked by its executable too: any app can
    /// give itself one of those names, so only that name's exact system
    /// binary counts. A path that cannot be read, any other path, and anything
    /// under /System/Volumes/ do not count (the window then holds).
    static func isSystemNonFocusOwner(name: String?, pid: pid_t, path: (pid_t) -> String?) -> Bool {
        guard let name, let allowed = nonFocusOwners[name], let p = path(pid) else { return false }
        return !p.hasPrefix("/System/Volumes/") && allowed.contains(p)
    }

    /// True when `front` owns the frontmost on-screen window, at any level
    /// (CGWindowList order, front to back): no window of another process sits
    /// above that app's top window. Skipped: our own windows (the overlay),
    /// invisible or empty windows, `nonFocusOwners` running from their exact
    /// system binary, and any app's menu bar item (`isStatusItem`). False when
    /// `front` has no window on screen. `menuBars`: each screen's menu bar
    /// strip, Quartz global points. `path`: a process's executable.
    static func frontIsOnTop(_ windows: [[String: Any]], front: pid_t, excluding own: pid_t,
                             menuBars: [CGRect] = [], path: (pid_t) -> String? = processPath) -> Bool {
        for w in windows {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != own else { continue }
            if let alpha = w[kCGWindowAlpha as String] as? Double, alpha <= 0 { continue }
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  (b["Width"] ?? 0) > 1, (b["Height"] ?? 0) > 1 else { continue }
            if pid == front { return true }
            if isSystemNonFocusOwner(name: w[kCGWindowOwnerName as String] as? String, pid: pid, path: path) { continue }
            let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if isStatusItem(layer: w[kCGWindowLayer as String] as? Int, rect: rect, menuBars: menuBars) { continue }
            return false
        }
        return false
    }

    /// A menu bar item of any app: a window at exactly the status-item level,
    /// at the top of a screen and no taller than that screen's menu bar. It
    /// does not take keyboard focus. Its dropdown or popover, and any taller
    /// or lower window at that level, is not one.
    static func isStatusItem(layer: Int?, rect: CGRect, menuBars: [CGRect]) -> Bool {
        guard layer == Int(CGWindowLevelForKey(.statusWindow)) else { return false }
        let slack: CGFloat = 0.5
        return menuBars.contains { bar in
            bar.height > 0 && rect.height <= bar.height + slack && abs(rect.minY - bar.minY) <= slack
                && rect.minX >= bar.minX - slack && rect.maxX <= bar.maxX + slack
        }
    }

    /// Each screen's menu bar strip in Quartz global points (origin at the
    /// top left of the main screen): the band between the screen's top and
    /// its visible frame. A hidden menu bar has none.
    @MainActor static func menuBarStrips() -> [CGRect] {
        guard let main = NSScreen.screens.first else { return [] }
        let top = main.frame.maxY
        return NSScreen.screens.compactMap { s in
            let height = s.frame.maxY - s.visibleFrame.maxY
            guard height > 0 else { return nil }
            return CGRect(x: s.frame.minX, y: top - s.frame.maxY, width: s.frame.width, height: height)
        }
    }

    /// `menuBarStrips()` read on the main thread and kept, so the capture
    /// thread never touches NSScreen. Refreshed when the screens change.
    /// Before the first read it is empty, so no menu bar item is skipped yet
    /// (the frame holds).
    final class MenuBars: @unchecked Sendable {
        static let shared = MenuBars()
        private let lock = NSLock()
        private var strips: [CGRect] = []
        private var watching = false
        @MainActor private var screens: AnyCancellable?

        var current: [CGRect] {
            lock.lock()
            defer { lock.unlock() }
            if !watching {
                watching = true
                Task { @MainActor in self.watch() }
            }
            return strips
        }

        @MainActor private func watch() {
            refresh()
            screens = Displays.onMove { self.refresh() }
        }

        @MainActor private func refresh() {
            let read = SecureFieldMask.menuBarStrips()
            lock.lock()
            strips = read
            lock.unlock()
        }
    }

    static let liveAX = AXOps<AXUIElement>(
        focusedApp: {
            // Whose window has the keys has the focus, also when another app is in front. For its own ones xdive needs nobody to say so.
            // And on main it never asks the whole Mac: that may come back to main, which would wait for itself.
            if Thread.isMainThread { return MainActor.assumeIsolated { NSApp?.keyWindow != nil } ? .value(AXUIElementCreateApplication(getpid())) : .failed(.failure) }
            return element(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute)
        },
        frontOnTop: { front in
            let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            return frontIsOnTop(info as? [[String: Any]] ?? [], front: front,
                                excluding: ProcessInfo.processInfo.processIdentifier, menuBars: MenuBars.shared.current)
        },
        secureInput: { IsSecureEventInputEnabled() },
        app: { AXUIElementCreateApplication($0) },
        setTimeout: { AXUIElementSetMessagingTimeout($0, messagingTimeout) },
        focused: { element($0, kAXFocusedUIElementAttribute) },
        role: { string($0, kAXRoleAttribute) },
        subrole: { string($0, kAXSubroleAttribute) },
        frame: { frame($0) },
        caret: { caretElement($0) },
        parent: { element($0, kAXParentAttribute) },
        childCount: { el in
            var n: CFIndex = 0
            let err = AXUIElementGetAttributeValueCount(el, kAXChildrenAttribute as CFString, &n)
            return AXRead(err, err == .success ? Int(n) : nil)
        },
        same: { CFEqual($0, $1) },
        identity: { identity($0) },
        onPage: { rememberPage($0) },
        emptyPage: { app in
            var pid: pid_t = 0
            if AXUIElementGetPid(app, &pid) == .success {
                enableManualAccessibility(pid: pid, force: true)
                askForPages(pid: pid)
            }
        },
        secure: { rememberFocused($0, in: $1) },
        children: { el in
            var v: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &v)
            guard err == .success else { return AXRead(err, nil) }
            guard let arr = v as? [AXUIElement] else { return .failed(.illegalArgument) }
            return .value(arr)
        },
        search: { searchTextFields($0) },
        now: { ProcessInfo.processInfo.systemUptime },
        parts: { el, name in
            var v: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(el, name as CFString, &v)
            return (err, err == .success ? v as? [AXUIElement] ?? [] : [])
        })

    // MARK: - One web page

    /// What a check of one page found.
    public enum PageCheck: Equatable, Sendable {
        case clean  // no password field in the page
        case found  // a password field in the page
        case capped  // stopped at its limit: fields past it are not known
        case failed  // a read failed or timed out
    }

    /// Text fields at most: a search that returns this many may have more.
    static let searchLimit = 1000

    /// Password fields in one page: one AXUIElementsForSearchPredicate call
    /// for its text fields, then each one's role and subrole. When the
    /// browser does not support the search, only that page's subtree is
    /// walked, with its own budget. A failed read or a timeout is `failed`:
    /// it never lets frames through.
    static func checkPage<E>(_ page: E, _ ax: AXOps<E>, maxNodes: Int = 3000, deadline: Double = 0.3) -> PageCheck {
        ax.setTimeout(page)
        // nil: a read failed.
        func secure(_ e: E) -> Bool? {
            ax.setTimeout(e)
            let r: String
            switch ax.role(e) {
            case .value(let v): r = v
            case .absent: return false
            case .failed: return nil
            }
            switch ax.subrole(e) {
            case .value(let sr): return ElementContext.isSecure(role: r, subrole: sr)
            case .absent: return ElementContext.isSecure(role: r, subrole: "")
            case .failed: return nil
            }
        }
        switch ax.search(page) {
        case .value(let fields):
            if fields.count >= searchLimit { return .capped }
            for f in fields {
                guard let s = secure(f) else { return .failed }
                if s { return .found }
            }
            return .clean
        case .failed:
            return .failed
        case .absent:
            break  // not supported: walk the page
        }
        let end = ax.now() + deadline
        var stack = [page]
        var seen = 0
        while let el = stack.popLast() {
            guard seen < maxNodes, ax.now() < end else { return .capped }
            seen += 1
            guard let s = secure(el) else { return .failed }
            if s { return .found }  // nothing under a password field is read
            switch ax.children(el) {
            case .value(let kids): stack += kids
            case .absent: break
            case .failed: return .failed
            }
        }
        return .clean
    }

    /// AXUIElementsForSearchPredicate with the text-field search key, from
    /// the start of the page. Absent when the browser does not support it.
    static func searchTextFields(_ page: AXUIElement) -> AXRead<[AXUIElement]> {
        let predicate: [String: Any] = [
            "AXSearchKey": "AXTextFieldSearchKey", "AXResultsLimit": searchLimit, "AXDirection": "AXDirectionNext",
            "AXVisibleOnly": false, "AXImmediateDescendantsOnly": false,
        ]
        var v: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(page, "AXUIElementsForSearchPredicate" as CFString,
                                                             predicate as CFDictionary, &v)
        switch err {
        case .success:
            guard let arr = v as? [AXUIElement] else { return .absent }  // an answer it cannot give: walk
            return .value(arr)
        case .parameterizedAttributeUnsupported, .attributeUnsupported, .illegalArgument, .noValue:
            return .absent
        default:
            return .failed(err)
        }
    }

    // The password field the probe found, for `inFocus`.
    nonisolated(unsafe) private static var passwordInFocus: Field?

    static func rememberFocused(_ el: AXUIElement, in app: AXUIElement) {
        let field = field(el, of: pid(app))
        pagesLock.lock()
        defer { pagesLock.unlock() }
        passwordInFocus = if case .value(let its) = field { its } else { nil }
    }

    static func fieldInFocus() -> Field? {
        pagesLock.lock()
        defer { pagesLock.unlock() }
        return passwordInFocus
    }

    // The pages the probe could not see into, for `checkPage` by identity.
    private static let pagesLock = NSLock()
    nonisolated(unsafe) private static var pages: [Int: AXUIElement] = [:]

    static func rememberPage(_ page: AXUIElement) {
        pagesLock.lock()
        defer { pagesLock.unlock() }
        if pages.count >= 16 { pages.removeAll() }
        pages[identity(page)] = page
    }

    static func checkRememberedPage(_ id: Int) -> PageCheck {
        pagesLock.lock()
        let page = pages[id]
        pagesLock.unlock()
        guard let page else { return .failed }
        return AsksItself.ask(page, otherwise: .failed) { checkPage(page, liveAX) }
    }

    /// An element's identity across reads: CFHash agrees with CFEqual.
    static func identity(_ el: AXUIElement) -> Int { Int(truncatingIfNeeded: CFHash(el)) }

    /// The live probe: the focused application's focus on the whole screen,
    /// the shared app's focus in Private mode, at most `focusWait` seconds.
    /// While the focus may be in one of xdive's own windows, it is asked on main (`AsksItself`). When main has no time, nobody knows, and the picture is held.
    static func probeFocused(_ scope: Scope) -> FocusedField {
        @Sendable func isOurs() -> Bool {
            switch scope {
            case .screen: AsksItself.mayHaveFocus
            case .app(let pid): pid == getpid()
            }
        }
        @Sendable func probe() -> FocusedField {
            switch scope {
            case .screen(let front): if let front { enableManualAccessibility(pid: front) }
            case .app(let pid): enableManualAccessibility(pid: pid)
            }
            return focusedField(scope, liveAX)
        }
        if Thread.isMainThread, isOurs() { return probe() }
        return prober.run(limit: focusWait) { isOurs() ? AsksItself.onMain(within: focusWait, otherwise: .unknown, probe) : probe() }
    }

    /// The element at the start of a web area's selection (the caret):
    /// AXSelectedTextMarkerRange, then AXUIElementForTextMarker on its start.
    static func caretElement(_ area: AXUIElement) -> AXRead<AXUIElement> {
        var range: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(area, "AXSelectedTextMarkerRange" as CFString, &range)
        guard err == .success, let range else { return AXRead(err, nil) }
        guard CFGetTypeID(range) == AXTextMarkerRangeGetTypeID() else { return .failed(.illegalArgument) }
        let start = AXTextMarkerRangeCopyStartMarker(range as! AXTextMarkerRange)
        var el: CFTypeRef?
        let e2 = AXUIElementCopyParameterizedAttributeValue(area, "AXUIElementForTextMarker" as CFString, start, &el)
        guard e2 == .success, let el else { return AXRead(e2, nil) }
        guard CFGetTypeID(el) == AXUIElementGetTypeID() else { return .failed(.illegalArgument) }
        return .value(el as! AXUIElement)
    }

    static func element(_ el: AXUIElement, _ name: String) -> AXRead<AXUIElement> {
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, name as CFString, &v)
        guard err == .success, let v else { return AXRead(err, nil) }
        guard CFGetTypeID(v) == AXUIElementGetTypeID() else { return .failed(.illegalArgument) }
        return .value(v as! AXUIElement)
    }

    static func string(_ el: AXUIElement, _ name: String) -> AXRead<String> {
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, name as CFString, &v)
        guard err == .success else { return AXRead(err, nil) }
        guard let s = v as? String else { return .failed(.illegalArgument) }  // an unreadable role
        return .value(s)
    }

    static func frame(_ el: AXUIElement) -> AXRead<CGRect> {
        var p: CFTypeRef?, s: CFTypeRef?
        let pe = AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &p)
        guard pe == .success else { return AXRead(pe, nil) }
        let se = AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &s)
        guard se == .success else { return AXRead(se, nil) }
        guard let p, let s, CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else {
            return .failed(.illegalArgument)
        }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size) else {
            return .failed(.illegalArgument)
        }
        return .value(CGRect(origin: point, size: size))
    }

    // MARK: - The scan

    /// The text fields in an app's windows: bounds only, never values.
    public struct Scan: Sendable {
        var fields: [Field]
        public var capped = false  // stopped at its limit: fields past it are not found
        var isPart = false  // something did not say what is in it, or changed right then
        var isCut = false  // the app hangs: nobody knows what else is in it
        var isShort = false  // rows of a list that are out of sight may have been left out
        /// Where the fields are that say they take a password.
        public var rects: [CGRect] { fields.filter(\.isSecure).map(\.rect) }
    }

    /// Beside the pictures an answer may take a second. Only xdive's own windows are scanned on main.
    static func scanSecure(pid: pid_t, isAll: Bool = false) -> Scan {
        let isMain = Thread.isMainThread, patience = isMain || isAll ? messagingTimeout : 1
        var ax = liveAX
        ax.setTimeout = { AXUIElementSetMessagingTimeout($0, patience) }
        return scan(AXUIElementCreateApplication(pid), ax, isAll: isAll, isMain: isMain, field: { field($0, of: pid, patience) },
                    askForPages: { DispatchQueue.global(qos: .userInteractive).async { askForPages(pid: pid) } })
    }

    /// Asks an app what is in its windows until it said everything, however long that takes: on a busy Mac a second and more. It ends
    /// sooner after `most` questions, or when the app hangs. Of a list only the rows in sight are opened. There may be a thousand
    /// others, and an app may need a tenth of a second to build each of them. `isAll`: those too, but only for 0.3 s. Nor is main
    /// held up for longer.
    static func scan<E>(_ app: E, _ ax: AXOps<E>, isAll: Bool = false, isMain: Bool = false, most: Int = mostQuestions,
                        field: (E) -> AXRead<Field>, askForPages: () -> Void = {}) -> Scan {
        let end = ax.now() + (isAll || isMain ? 0.3 : .infinity), rounds = isMain ? 1 : 5
        var out = Scan(fields: []), round = 1, asked = 0, silent = 0, pages = 0, last = ax.now()
        // (element, role). What doesn't answer in time is asked again when the rest is through. So is a page that nobody ever asked: the
        // first question wakes it, and it says what is in it some 50 ms later.
        var stack: [(E, String)] = [], again: [(E, String?)] = []
        /// No answer comes only after a while. The same error at once means that nobody is there to answer: the program has no
        /// accessibility, or what drew that part of an app is gone.
        func heard(_ err: AXError) {
            let t = ax.now()
            silent = err != .cannotComplete ? 0 : t - last < 0.5 ? silent : silent + 1
            (asked, last) = (asked + 1, t)
        }
        /// An app hangs when it doesn't answer three times in a row.
        func isOver() -> Bool {
            let isEnough = asked >= most || ax.now() >= end, hangs = silent > 2
            (out.capped, out.isPart, out.isCut) = (out.capped || isEnough, out.isPart || hangs, out.isCut || hangs && round == 1)
            return isEnough || hangs
        }
        // The role is read when an element is pushed, so web areas can go on
        // top and be walked before their siblings.
        func push(_ els: [E]) {
            var tagged: [(E, String)] = []
            for el in els where !isOver() {
                ax.setTimeout(el)
                switch ax.role(el) {
                case .value(let role):
                    heard(.success)
                    if !leaves.contains(role) { tagged.append((el, role)) }
                case .absent: heard(.noValue)
                case .failed(let err):
                    heard(err)
                    if err == .cannotComplete { again.append((el, nil)) } else { out.isPart = true }
                }
            }
            stack += tagged.filter { $0.1 != "AXWebArea" } + tagged.filter { $0.1 == "AXWebArea" }
        }
        func add(_ el: E) {
            switch field(el) {
            case .value(let field):
                heard(.success)
                out.fields.append(field)
            case .absent:
                heard(.noValue)
                out.isPart = true
            case .failed(let err):
                heard(err)
                again.append((el, kAXTextFieldRole))
            }
        }
        ax.setTimeout(app)
        let (err, windows) = ax.parts(app, kAXWindowsAttribute)
        heard(err)
        if err == .cannotComplete { (out.isPart, out.isCut) = (true, silent > 0) }
        push(windows)
        while !(stack.isEmpty && again.isEmpty), !isOver() {
            guard let (el, role) = stack.popLast() else {
                guard round < rounds else { break }
                usleep(30_000)
                (round, silent, last) = (round + 1, 0, ax.now())
                let these = again
                again = []
                stack = these.compactMap { el, role in role.map { (el, $0) } }
                push(these.filter { $0.1 == nil }.map(\.0))
                continue
            }
            if role == "AXWebArea" {
                pages += 1
                // A browser finds the fields of a page itself, also those in its frames, in one call.
                switch ax.search(el) {
                case .value(let fields):
                    heard(.success)
                    for el in fields where !isOver() { add(el) }
                    if fields.count >= searchLimit { out.capped = true }
                    continue
                case .failed(.cannotComplete) where round < rounds:
                    heard(.cannotComplete)
                    again.append((el, role))
                    continue
                default: heard(.noValue)
                }
            }
            if fieldRoles.contains(role) {
                add(el)
                continue  // nothing under a text field is read
            }
            let inSight = isAll ? [] : lists[role] ?? []
            for name in inSight + [kAXChildrenAttribute] {
                let (err, its) = ax.parts(el, name)
                heard(err)
                if err == .success {
                    out.isShort = out.isShort || inSight.contains(name)
                    push(its)
                    break
                }
                // An app that has none of these says so. One that is busy says nothing.
                if err == .cannotComplete || err == .noValue && role == "AXGroup" {
                    again.append((el, role))
                    break
                }
            }
        }
        if !again.isEmpty { out.isPart = true }
        if pages == 0, !windows.isEmpty { askForPages() }
        return out
    }

    static let mostQuestions = 6000
    /// What never has a text field in it, what is one, and what may have a thousand rows, with the names of those in sight.
    private static let leaves: Set = ["AXStaticText", "AXImage", "AXButton", "AXScrollBar"]
    private static let fieldRoles: Set = ["AXTextField", "AXSecureTextField"]
    private static let lists = ["AXTable": [kAXVisibleRowsAttribute, kAXVisibleChildrenAttribute], "AXOutline": [kAXVisibleRowsAttribute, kAXVisibleChildrenAttribute],
                                "AXList": [kAXVisibleChildrenAttribute, kAXVisibleRowsAttribute]]

    /// This element of an app as a text field. Absent when it has no place now. xdive's own are never asked again: that can wait
    /// for main while it holds what the next focus check needs. `patience`: so long an answer may take, but only here.
    static func field(_ el: AXUIElement, of app: pid_t, _ patience: Float = messagingTimeout) -> AXRead<Field> {
        AXUIElementSetMessagingTimeout(el, patience)
        defer { AXUIElementSetMessagingTimeout(el, messagingTimeout) }
        let here = now(el)
        guard case .here(let rect, let isSecure) = here, let isNamedSo = isSecure ? false : namesAPassword(el) else {
            return here == .gone ? .absent : .failed(.cannotComplete)
        }
        var field = Field(pid: app, drawnBy: pid(el), id: identity(el), isSecure: isSecure, isNamedSo: isNamedSo, rect: rect)
        if app != getpid() { (field.now, field.isSeen) = ({ now(el) }, { isSeen(el, in: app) }) }
        return .value(field)
    }

    /// The process that draws this element.
    private static func pid(_ el: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        return pid
    }

    /// A window on the screen. `hides`: nobody sees what is behind it, but at its round corners.
    struct Window {
        var id: CGWindowID = 0
        var pid: pid_t
        var rect: CGRect
        var layer = 0
        var hides = true
        /// Nothing can be seen through these.
        var hidden: [CGRect] { hides ? [rect.insetBy(dx: 26, dy: 0), rect.insetBy(dx: 0, dy: 26)] : [] }
    }

    /// Every window on the screen, front to back. Only ordinary ones hide what is behind them: many apps have a clear one over
    /// the whole screen.
    static func windowsOnScreen() -> [Window] { windows([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) }
    static func window(_ id: CGWindowID) -> Window? { windows(.optionIncludingWindow, id).first }

    private static func windows(_ which: CGWindowListOption, _ id: CGWindowID) -> [Window] {
        (CGWindowListCopyWindowInfo(which, id) as? [[String: Any]] ?? []).compactMap { w in
            guard let id = w[kCGWindowNumber as String] as? CGWindowID, let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  let bounds = w[kCGWindowBounds as String] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
            let layer = w[kCGWindowLayer as String] as? Int ?? -1
            return Window(id: id, pid: pid, rect: rect, layer: layer, hides: layer == 0 && w[kCGWindowAlpha as String] as? Double ?? 0 >= 1)
        }
    }

    /// The name a page or an app gave a field, in the languages of most sign-in pages. For one that showed its letters before
    /// anybody looked.
    private static func namesAPassword(_ el: AXUIElement) -> Bool? {
        var read: CFArray?
        let names = ["AXDOMIdentifier", kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue"] as CFArray
        guard AXUIElementCopyMultipleAttributeValues(el, names, [], &read) != .cannotComplete else { return nil }  // it didn't say
        return namesAPassword((read as? [CFTypeRef] ?? []).compactMap { $0 as? String })
    }

    static func namesAPassword(_ names: [String]) -> Bool {
        let words = ["password", "passwd", "passcode", "passphrase", "pwd", "passwort", "kennwort", "contraseña", "mot de passe", "motdepasse", "senha", "wachtwoord",
                     "lösenord", "adgangskode", "passord", "salasana", "hasło", "heslo", "jelszó", "şifre", "пароль", "密码", "密碼", "パスワード", "비밀번호", "كلمة المرور", "पासवर्ड"]
        return names.contains { name in words.contains { name.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil } }
    }

    /// Whether an app says that something of its field can be seen where it is. No answer counts as yes.
    private static func isSeen(_ el: AXUIElement, in app: pid_t) -> Bool {
        guard case .here(let rect, _) = now(el) else { return true }
        let at = AXUIElementCreateApplication(app)
        AXUIElementSetMessagingTimeout(at, messagingTimeout)
        // Something may be over a part of it.
        return [rect.minX + min(12, rect.width / 4), rect.midX, rect.maxX - min(12, rect.width / 4)].contains { x in
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(at, Float(x), Float(rect.midY), &hit) == .success, var part = hit else { return true }
            for _ in 0..<3 where !CFEqual(part, el) {
                guard case .value(let whole) = element(part, kAXParentAttribute) else { return false }
                part = whole
            }
            return CFEqual(part, el)
        }
    }

    static func now(_ el: AXUIElement) -> Field.Now {
        var read: CFArray?
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute] as CFArray
        let err = AXUIElementCopyMultipleAttributeValues(el, names, [], &read)
        guard err == .success, let all = read as? [CFTypeRef], all.count == 4 else { return err == .invalidUIElement ? .gone : .silent }
        var point = CGPoint.zero, size = CGSize.zero
        guard CFGetTypeID(all[2]) == AXValueGetTypeID(), AXValueGetValue(all[2] as! AXValue, .cgPoint, &point),
              CFGetTypeID(all[3]) == AXValueGetTypeID(), AXValueGetValue(all[3] as! AXValue, .cgSize, &size) else { return .gone }
        return .here(CGRect(origin: point, size: size), isSecure: ElementContext.isSecure(role: all[0] as? String ?? "", subrole: all[1] as? String ?? ""))
    }

    static func elements(_ el: AXUIElement, _ name: String) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let arr = v as? [AXUIElement] else { return [] }
        return arr
    }

    // MARK: - Electron apps and Chromium browsers

    private static let manualLock = NSLock()
    nonisolated(unsafe) private static var manual = ManualLedger()
    /// Writes the flipped list in order, off the probe's lock.
    private static let saveQueue = DispatchQueue(label: "ai.xdive.manual-accessibility-save")
    /// Where the flipped list is kept, so a crash or a forced quit cannot
    /// leave apps changed: set back at the next launch. Set by the app; nil
    /// (tests, tools) keeps the list in memory only.
    nonisolated(unsafe) public static var manualStateFile: URL?

    /// What became of asking one process for the flag.
    enum FlagOutcome: Equatable {
        case flipped  // it was off and this app turned it on: ours to set back
        case alreadyOn  // another assistive app, or the user: not ours to turn off
        case failed  // the set failed: asked again later
    }

    /// Which processes (by process instance, not pid: a process that reuses a
    /// pid is asked again) were asked, skipped, refused the flag, or had it
    /// turned on by this app. Kept apart from AX so its rules are tested.
    struct ManualLedger {
        var askedAt: [ProcessIdentity: Double] = [:]
        /// Checked and not listed (not Electron, not a known Chromium browser).
        var skipped = Set<ProcessIdentity>()
        var failedAt: [ProcessIdentity: Double] = [:]
        /// Turned on by this app: set back when capture stops and when the app quits.
        var flipped: [ProcessIdentity] = []
        /// When each was first asked. It is waited for only then: a window that its own program takes for hidden shows no names however
        /// often it is asked, and all of them once it is seen.
        var firstAsked: [ProcessIdentity: Double] = [:]
        /// The ones that are on only so that an AI can read their names, and when one last did.
        var lastRead: [ProcessIdentity: Double] = [:]
        /// A process whose set failed is asked again after this many seconds.
        static let retryAfter = 2.0
        /// One that shows no page is asked again after this many: another program may have turned it off since.
        static let askAgainAfter = 15.0
        /// After this many seconds without an AI that reads its names, a process goes back as it was.
        static let unread = 120.0
        /// Names took up to 3.6 seconds on a busy Mac.
        static let namesMayTake = 5.0

        func due(_ id: ProcessIdentity, now: Double) -> Bool {
            guard askedAt[id] == nil else { return false }
            return failedAt[id].map { now - $0 >= Self.retryAfter } ?? true
        }

        /// Record an answer. True when the flipped list changed.
        mutating func record(_ id: ProcessIdentity, _ outcome: FlagOutcome, now: Double) -> Bool {
            switch outcome {
            case .flipped, .alreadyOn:
                askedAt[id] = now
                failedAt[id] = nil
                guard outcome == .flipped else { return false }
                wasAsked(id, now: now)
                guard !flipped.contains(id) else { return false }
                flipped.append(id)
                return true
            case .failed:
                failedAt[id] = now
                return false
            }
        }

        mutating func wasAsked(_ id: ProcessIdentity, now: Double) { firstAsked[id] = firstAsked[id] ?? now }

        /// An AI has read what it shows. True while its names are on their way.
        mutating func wasRead(_ id: ProcessIdentity, showsPage: Bool, now: Double) -> Bool {
            if lastRead[id] != nil { lastRead[id] = now }
            return !showsPage && firstAsked[id].map { now - $0 < Self.namesMayTake } ?? false
        }

        /// What no AI has read for a while goes back as it was, and the next AI that reads it asks again. One that can't be turned off
        /// just now stays on the list. True when the list changed.
        mutating func letUnreadGo(now: Double, turnOff: (ProcessIdentity) -> Bool) -> Bool {
            let gone = flipped.filter { id in lastRead[id].map { now - $0 >= Self.unread } ?? false && turnOff(id) }
            for id in gone { (lastRead[id], firstAsked[id], askedAt[id]) = (nil, nil, nil) }
            flipped.removeAll(where: gone.contains)
            return !gone.isEmpty
        }
    }

    /// Chromium browsers by bundle id: like Electron apps, they build the
    /// accessibility tree of their web content only when asked.
    static let chromiumBrowsers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "org.chromium.Chromium",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev", "com.microsoft.edgemac.Canary",
        "com.brave.Browser", "com.brave.Browser.beta", "com.brave.Browser.nightly",
        "company.thebrowser.Browser",  // Arc
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera", "com.operasoftware.OperaGX",
    ]

    /// Is this app asked for AXManualAccessibility: a Chromium browser, or an
    /// app built on Electron.
    static func wantsManualAccessibility(bundleID: String?, electron: Bool) -> Bool {
        electron || bundleID.map(chromiumBrowsers.contains) ?? false
    }

    /// Turn the flag on unless it already is.
    static func turnOn<E>(_ app: E, read: (E) -> AXRead<Bool>, set: (E) -> Bool) -> FlagOutcome {
        if case .value(true) = read(app) { return .alreadyOn }
        return set(app) ? .flipped : .failed
    }

    /// Electron apps and Chromium browsers build their accessibility tree only
    /// when asked, through AXManualAccessibility. That costs the app some
    /// memory and CPU while on, so the value is read first, set only when off,
    /// and set back afterwards (`restoreManualAccessibility`). Once per
    /// process, or again after `ManualLedger.retryAfter` when the set failed.
    /// (AXEnhancedUserInterface is never set: it changes window behaviour.)
    /// `force`: whatever the app (its focused page showed no content).
    /// `toRead`: only for an AI that reads its names and saw no page, so it is asked again after a while, and it doesn't stay on
    /// for as long as the screen is captured.
    static func enableManualAccessibility(pid: pid_t, force: Bool = false, toRead: Bool = false) {
        guard pid != getpid() else { return }  // xdive needs no waking
        manualLock.lock()
        defer { manualLock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        guard let id = ProcessIdentity.of(pid) else { return }
        if !toRead {
            manual.lastRead[id] = nil
        } else if let at = manual.askedAt[id], now - at >= ManualLedger.askAgainAfter {
            manual.askedAt[id] = nil
        }
        guard manual.due(id, now: now) else { return }
        if !force {
            guard !manual.skipped.contains(id) else { return }
            let running = NSRunningApplication(processIdentifier: pid)
            let framework = running?.bundleURL?.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
            guard wantsManualAccessibility(bundleID: running?.bundleIdentifier,
                                           electron: framework.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
            else {
                manual.skipped.insert(id)
                return
            }
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        let outcome = turnOn(app, read: { el in
            var current: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(el, manualAccessibility, &current)
            return AXRead(err, current as? Bool)
        }, set: { AXUIElementSetAttributeValue($0, manualAccessibility, kCFBooleanTrue) == .success })
        guard manual.record(id, outcome, now: now) else { return }
        saveSoon()
        if toRead {
            manual.lastRead[id] = now
            letUnreadGo()
        }
    }

    /// Call it with the lock.
    private static func saveSoon() {
        guard let file = manualStateFile else { return }
        let list = manual.flipped
        saveQueue.async { saveFlipped(list, to: file) }  // enqueued in order; written off the lock
    }

    /// An AI has read this program. Slack, a browser and everything else that is made like a web page has no names until it is
    /// asked, so one that shows no page is asked here. True while its names are on their way.
    static func askForNames(of pid: pid_t, showsPage: Bool) -> Bool {
        if !showsPage {
            enableManualAccessibility(pid: pid, toRead: true)
            askForPages(pid: pid)
        }
        guard let id = ProcessIdentity.of(pid) else { return false }
        return manualLock.withLock { manual.wasRead(id, showsPage: showsPage, now: ProcessInfo.processInfo.systemUptime) }
    }

    nonisolated(unsafe) private static var isWatchingUnread = false

    /// What an AI read goes back as it was once none reads it any more. Call it with the lock.
    private static func letUnreadGo() {
        guard !isWatchingUnread else { return }
        isWatchingUnread = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) {
            manualLock.withLock {
                if manual.letUnreadGo(now: ProcessInfo.processInfo.systemUptime, turnOff: turnOff) { saveSoon() }
                isWatchingUnread = false
                if !manual.lastRead.isEmpty { letUnreadGo() }
            }
        }
    }

    /// Unless another program wants the names too. Since Electron 44 its two flags are one switch, and this one always reads as off.
    /// False when the program was too busy to hear it.
    @discardableResult
    private static func turnOff(_ id: ProcessIdentity) -> Bool {
        guard ProcessIdentity.stillBound(id, current: ProcessIdentity.of(id.pid)) else { return true }
        let app = AXUIElementCreateApplication(id.pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        var wanted: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, enhanced, &wanted) == .success, wanted as? Bool == true { return true }
        return AXUIElementSetAttributeValue(app, manualAccessibility, kCFBooleanFalse) == .success
    }

    /// Browsers built on Chromium no longer know that flag, and describe no page (seen in Chrome 153 and Dia 1.62). They begin two
    /// seconds after AXEnhancedUserInterface goes on, and setting it again starts those two seconds anew. They go on when it is
    /// off again. While it is on, windows move in another way, so it is on for three seconds, and only while a browser shows no page.
    static func askForPages(pid: pid_t) {
        guard pid != getpid(), let id = ProcessIdentity.of(pid) else { return }
        manualLock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        let due = pagesAsked[id].map { now - $0 >= ManualLedger.askAgainAfter } ?? saysPagesOnlyWhenAsked(NSRunningApplication(processIdentifier: pid)?.bundleURL)
        pagesAsked[id] = due ? now : pagesAsked[id] ?? .infinity  // never asked
        manualLock.unlock()
        guard due else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        var on: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, enhanced, &on) == .success, on as? Bool == true { return }  // a screen reader's
        AXUIElementSetAttributeValue(app, enhanced, kCFBooleanTrue)  // it says "not implemented", and does it
        manualLock.withLock { manual.wasAsked(id, now: now) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) { AXUIElementSetAttributeValue(app, enhanced, kCFBooleanFalse) }
    }

    nonisolated(unsafe) private static var pagesAsked: [ProcessIdentity: Double] = [:]
    private static let enhanced = "AXEnhancedUserInterface" as CFString

    /// ChatGPT is a Chromium browser that opens no web addresses. Safari opens them and always says what a page shows.
    static func saysPagesOnlyWhenAsked(_ app: URL?) -> Bool {
        let kind = app.flatMap { Bundle(url: $0)?.infoDictionary?["NSPrincipalClass"] } as? String
        return kind == "BrowserCrApplication" || kind != "BrowserApplication" && isBrowser(app)
    }

    /// Whether macOS opens web addresses in it.
    static func isBrowser(_ app: URL?) -> Bool {
        let kinds = app.flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleURLTypes"] } as? [[String: Any]] ?? []
        return kinds.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains("https") == true }
    }

    /// Turn AXManualAccessibility back off in every process this app turned
    /// it on for, and forget them. Called when the session closes and when
    /// the app quits, never on a capture restart inside a session (a restart
    /// would race the next capture's check). Synchronous and under the lock,
    /// so no check interleaves. A process that restarted under the same pid
    /// is left alone. After a crash or SIGKILL of xdive the saved list is
    /// set back at the next launch (`restoreAfterCrash`).
    public static func restoreManualAccessibility() {
        manualLock.lock()
        manual.flipped.forEach { turnOff($0) }
        manual = ManualLedger()
        manualLock.unlock()
        // After any write still queued, and before returning: the app may be quitting.
        if let file = manualStateFile { saveQueue.sync { saveFlipped([], to: file) } }
    }

    /// The most rows the file keeps (the newest): enough for every app a
    /// session touches, small enough to read at launch.
    static let maxSavedRows = 64

    /// The flipped list on disk: [pid, start seconds, start microseconds]
    /// rows, the newest `maxSavedRows`; no file when empty.
    static func saveFlipped(_ ids: [ProcessIdentity], to file: URL) {
        guard !ids.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        let rows = ids.suffix(maxSavedRows).map { [Int($0.pid), $0.startSec, $0.startUsec] }
        if let data = try? JSONEncoder().encode(rows) { try? data.write(to: file, options: .atomic) }
    }

    static func loadFlipped(from file: URL) -> [ProcessIdentity] {
        guard let data = try? Data(contentsOf: file), let rows = try? JSONDecoder().decode([[Int]].self, from: data) else { return [] }
        return rows.compactMap { r in
            r.count == 3 ? ProcessIdentity(pid: Int32(truncatingIfNeeded: r[0]), startSec: r[1], startUsec: r[2]) : nil
        }
    }

    /// At launch, before any capture: a previous run that crashed or was
    /// killed left these processes with AXManualAccessibility on. Each one
    /// still running as the same process instance is set back; the list is
    /// then forgotten.
    public static func restoreAfterCrash() {
        guard let file = manualStateFile else { return }
        restoreAfterCrash(file: file, current: { ProcessIdentity.of($0) }, setOff: { if let id = ProcessIdentity.of($0) { turnOff(id) } })
    }

    static func restoreAfterCrash(file: URL, current: (pid_t) -> ProcessIdentity?, setOff: (pid_t) -> Void) {
        for id in loadFlipped(from: file) where ProcessIdentity.stillBound(id, current: current(id.pid)) {
            setOff(id.pid)
        }
        try? FileManager.default.removeItem(at: file)
    }

    static let manualAccessibility = "AXManualAccessibility" as CFString
}

/// Runs one focused-element probe at a time on its own queue and waits at
/// most `limit` seconds. A probe still running (a hung app) means the next
/// frames get `unknown` until it returns, so they are held, never sent blind.
final class Prober: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ai.xdive.secure-focus")
    /// One probe at a time. The next waits for its turn within its own limit, and not at all behind one that hangs.
    private let turn = DispatchSemaphore(value: 1)
    private let lock = NSLock()
    private var began: DispatchTime?

    final class Box: @unchecked Sendable { var value = SecureFieldMask.FocusedField.unknown }

    func run(limit: Double, _ work: @escaping () -> SecureFieldMask.FocusedField) -> SecureFieldMask.FocusedField {
        let end = DispatchTime.now() + limit
        guard lock.withLock({ began.map { $0 + limit > .now() } ?? true }), turn.wait(timeout: end) == .success else { return .unknown }
        lock.withLock { began = .now() }
        let done = DispatchSemaphore(value: 0)
        let box = Box()
        queue.async { [self] in
            box.value = work()
            lock.withLock { began = nil }
            turn.signal()
            done.signal()
        }
        return done.wait(timeout: end) == .success ? box.value : .unknown
    }
}
