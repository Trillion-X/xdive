import AppKit
import MomentMaker
import XdiveCore

/// What only the app can see, for a moment that waits for it: that nobody touched this Mac for a while, that somebody is
/// back, a shaken pointer, a show that starts or ends, and Escape where macOS doesn't say which keys are pressed. While no
/// moment waits for any of it, nothing here looks or listens.
@MainActor final class MomentSenses {
    /// Something the person did, or didn't do, for the service.
    var tell: (_ event: [String: Any]) -> Void = { _ in }
    /// Escape went down.
    var escape: () -> Void = {}

    // This Mac. A test brings its own.
    /// Seconds since somebody touched the mouse, the trackpad or a key. What an AI presses doesn't count.
    var sinceTouched: () -> TimeInterval = { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!) }
    var isEscapeDown: () -> Bool = { CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(Shortcut.escapeKeyCode)) }
    /// Whether macOS tells this app which keys are pressed in other apps.
    var hearsKeys: () -> Bool = { AXIsProcessTrusted() }
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// The words of `events.json` that a moment waits for now, as the service says them.
    var awaited: Set<String> = [] {
        didSet {
            guard awaited != oldValue else { return }
            if awaited.isDisjoint(with: Self.away) { minutes = 0 } else if oldValue.isDisjoint(with: Self.away) { minutes = Int(sinceTouched() / 60) }
            listen()
        }
    }

    private static let away: Set<String> = ["idle", "back"]
    private let shake: () -> MomentValue
    private lazy var shaken = Shaken(shake())
    /// The full minutes nobody touched anything, as far as they were told.
    private var minutes = 0
    private var clock: Timer?
    private var pointer: [Any] = []
    private var keys: Timer?
    private var wasDown = false
    /// Nil until xDive knows whether one is on. `since`: when it saw it start.
    private var show: (isOn: Bool, since: TimeInterval?)?

    /// - Parameter shake: What counts as a shake: the row of `events.json`, the same as in the player.
    init(shake: @autoclosure @escaping () -> MomentValue) { self.shake = shake }

    var isListening: (clock: Bool, pointer: Bool, keys: Bool) { (clock != nil, !pointer.isEmpty, keys != nil) }

    private func listen() {
        clock?.invalidate()
        clock = awaited.isDisjoint(with: Self.away) ? nil : after(untilNextLook()) { $0.look() }
        // Mouse events of other apps come without a permission, keys don't.
        let follows = awaited.contains("shake") || (minutes > 0 && awaited.contains("back"))
        if follows, pointer.isEmpty {
            let kinds: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseDown, .scrollWheel]
            pointer = [
                NSEvent.addGlobalMonitorForEvents(matching: kinds) { [weak self] event in MainActor.assumeIsolated { self?.touched(event) } },
                NSEvent.addLocalMonitorForEvents(matching: kinds) { [weak self] event in
                    MainActor.assumeIsolated { self?.touched(event) }
                    return event
                },
            ].compactMap { $0 }
        } else if !follows, !pointer.isEmpty {
            pointer.forEach(NSEvent.removeMonitor)
            pointer = []
        }
    }

    /// Once, also while a menu is open.
    private func after(_ seconds: TimeInterval, repeats: Bool = false, _ then: @escaping @MainActor (MomentSenses) -> Void) -> Timer {
        let timer = Timer(timeInterval: seconds, repeats: repeats) { [weak self] _ in MainActor.assumeIsolated { if let self { then(self) } } }
        timer.tolerance = seconds / 10
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    // MARK: - Away and back

    /// The next full minute. Of somebody who is away, a key may be the first sign, and nobody says that one was pressed.
    private func untilNextLook() -> TimeInterval {
        let minute = 60 - sinceTouched().truncatingRemainder(dividingBy: 60) + 0.05
        return minutes > 0 && awaited.contains("back") ? min(minute, 5) : minute
    }

    func look() {
        let full = Int(sinceTouched() / 60)
        let before = minutes
        minutes = full
        if full > before {
            if awaited.contains("idle") { tell(["on": "idle", "minutes": full]) }
        } else if before > 0, full == 0, awaited.contains("back") {
            tell(["on": "back", "minutes": before])
        }
        listen()
    }

    private func touched(_ event: NSEvent) {
        // An AI's pointer is nobody's hand.
        guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Xdive.eventTag else { return }
        if minutes > 0 { look() }
        if awaited.contains("shake"), event.type == .mouseMoved || event.type == .leftMouseDragged { moved(to: NSEvent.mouseLocation.x, at: event.timestamp) }
    }

    func moved(to x: CGFloat, at time: TimeInterval) {
        if shaken?.moved(to: x, at: time) == true { tell(["on": "shake"]) }
    }

    // MARK: - On air

    /// One that was on when xDive came started without it, and is no news.
    func begin(show isOn: Bool) { show = (isOn, nil) }

    func show(_ isOn: Bool) {
        guard let before = show, before.isOn != isOn else { return }
        show = (isOn, isOn ? now() : nil)
        let word = isOn ? "on-air" : "off-air"
        guard awaited.contains(word) else { return }
        var event: [String: Any] = ["on": word]
        if let since = before.since { event["minutes"] = Int((now() - since) / 60) }
        tell(event)
    }

    // MARK: - Escape

    /// While something plays. Without Accessibility macOS keeps other apps' keys to itself, but whether one is down can be seen.
    func watchEscape(_ on: Bool) {
        guard on, !hearsKeys() else {
            keys?.invalidate()
            keys = nil
            return
        }
        guard keys == nil else { return }
        // One that is held since before was for something else.
        wasDown = isEscapeDown()
        keys = after(0.04, repeats: true) { $0.lookAtEscape() }
    }

    private func lookAtEscape() {
        let isDown = isEscapeDown()
        defer { wasDown = isDown }
        if isDown, !wasDown { escape() }
    }
}

/// A pointer that goes to and fro a few times in no time. The player does the same with the same row (`shaking` in `stage.mjs`).
struct Shaken {
    /// Shorter steps don't count, a turn counts after so far one way, and so many turns within this time are a shake.
    private let step: CGFloat, far: CGFloat, turns: Int, within: TimeInterval, rest: TimeInterval
    private var x: CGFloat?
    private var way: CGFloat = 0
    private var gone: CGFloat = 0
    private var turned: [TimeInterval] = []
    private var until: TimeInterval = 0

    init?(_ row: MomentValue) {
        guard let step = row["step"].number, let far = row["far"].number, let turns = row["turns"].number,
              let within = row["within"].number, let rest = row["rest"].number else { return nil }
        self.step = step
        self.far = far
        self.turns = Int(turns)
        self.within = within / 1000
        self.rest = rest / 1000
    }

    mutating func moved(to new: CGFloat, at now: TimeInterval) -> Bool {
        guard let x else {
            self.x = new
            return false
        }
        let moved = new - x
        guard abs(moved) >= step else { return false }
        let way: CGFloat = moved < 0 ? -1 : 1
        if way != self.way {
            if gone > far { turned.append(now) }
            (self.way, gone) = (way, 0)
        }
        gone += abs(moved)
        self.x = new
        turned.removeAll { now - $0 >= within }
        guard turned.count >= turns, now > until else { return false }
        (until, turned) = (now + rest, [])
        return true
    }
}
