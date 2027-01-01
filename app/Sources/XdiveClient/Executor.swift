import AppKit
import ApplicationServices
import Foundation
import XdiveCore

/// What happened when one command ran.
public struct ExecOutcome: Sendable {
    public var ok: Bool
    public var error: String?
    /// How it was done: "ax-press", "ax-focus", "ax-insert", "ax-value", "ax-confirm", "pid-events",
    /// "hid-events", "dry-run", "virtual", "noop".
    public var via: String
    /// Session-clock time when the OS event (or AX call) was issued.
    public var postedAt: Double?
    /// AX read-back and other facts for `computer.command.results.observed`.
    public var observed: [String: String]
    /// The OS events this command maps to (always filled, also in dry-run).
    public var planned: [OSEvent]
    /// Global point the companion should fly to, if any.
    public var cursor: CGPoint?
    /// For the user only (client log, pill), never sent to the brain: may
    /// name other apps, e.g. "Blocked by Slack".
    public var localNote: String?
    /// `point #N`: the element's frame now (global points), for the overlay.
    /// Local only, never sent.
    public var area: CGRect?
    /// The button a held-back key would press. Local only: `observed` says it.
    var heldBack: KeyOnButton?
    /// What macOS said when a press by name failed. For the log only.
    var axError: AXError?

    public init(ok: Bool, error: String? = nil, via: String, postedAt: Double? = nil, observed: [String: String] = [:],
                planned: [OSEvent] = [], cursor: CGPoint? = nil)
    {
        self.ok = ok
        self.error = error
        self.via = via
        self.postedAt = postedAt
        self.observed = observed
        self.planned = planned
        self.cursor = cursor
    }

    public var observedJSON: JSONValue {
        var o: [String: JSONValue] = ["via": .string(via)]
        for (k, v) in observed { o[k] = .string(v) }
        return .object(o)
    }
}

/// Runs parsed commands in one of three modes.
///
/// * dry-run: plans OS events, posts nothing.
/// * background: AX first (press, focus, insert text, confirm), else
///   `CGEventPostToPid` to the target app; the real pointer never moves.
/// * drive: real `CGEventPost` to the HID stream (moves the pointer).
///
/// Tracks held keys and buttons and releases them on stop, NACK or crash.
/// Every posted event carries `Xdive.eventTag`.
public final class Executor {
    public var mode: InputMode {
        willSet { if newValue != mode { releaseAll(); forgetWindows(); lastPoint = nil } }  // what is held went out the old way
        didSet { if mode != oldValue, !isPosterGiven { poster = Self.poster(for: mode) } }
    }
    /// A target set by an AI belongs to its chat. A target picked by the person has no owner.
    public var targetApp: String? {
        didSet {
            guard oldValue != targetApp else { return }
            shown = nil
            forgetWindows()
        }
    }
    var targetOwner: String?
    private var actingChat: String?
    private var recent: [String?: (process: ProcessIdentity, number: CGWindowID)] = [:]

    func forgetWindows() {
        recent.removeAll()
        worksIn = nil
        lastFocused = nil
        selectedAll = nil
    }
    public private(set) var poster: EventPoster
    private let isPosterGiven: Bool
    public let clock: SessionClock
    public private(set) var held = HeldState()
    /// Where the last posted pointer event went, and where the held mouse
    /// button went down (global points). A stop lets go there, not over
    /// whatever the pointer was dragged onto.
    var lastPoint: CGPoint?
    /// One signal for the command, even if it sends many chunks or has to return borrowed focus.
    var delivered: (() -> Void)?
    func didDeliver() {
        delivered?()
        delivered = nil
    }
    /// Actual drag samples, only after the poster accepted each one.
    var dragged: ((CGPoint) -> Void)?
    public private(set) var pressedAt: CGPoint?
    /// On an AI's own desktop: the windows there, front to back. Its hands reach those and nothing else.
    public var desktop: (() -> [PlacedWindow])?
    /// Makes one of those windows the one its app listens to, and says how to give that back. Replaceable in tests.
    var borrowKeys: (PlacedWindow) -> AXWindowMover.Keys = { AXWindowMover.borrowKeys(for: $0) }
    /// How long ago the person last pressed a key or the button. Replaceable in tests.
    var personPause: () -> Double = {
        [CGEventType.keyDown, .leftMouseDown].map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? .infinity
    }
    /// How long ago they last clicked, wherever. Replaceable in tests.
    var personClick: () -> Double = { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDown) }
    static let personIsThere = "the person is using this app right now. Try again in a moment, or work in another app"
    static let windowLeft = "your window just moved or closed. Look at the screen before you try again"
    static let nameFirst = "Choose the app with xdive_set_target or name a control from xdive_elements before sending input."
    static let noWindow = "nothing was typed: this app has no window open. Open one first, for example with press cmd+n, then type again"
    static let anotherIsThere = "another AI is doing something in this app right now. Try again in a moment"
    /// Who acts in which app, and how long to wait for them. Replaceable in tests.
    var appKeys = AppKeys.shared
    var waitsForOthers: Double = 4
    static let personSteppedBack = "the person stepped back from their screen to look at everybody. Try again in a moment"
    /// Whether the room they look at them in lies over one of these points, and how long an action waits for that. Replaceable in tests.
    var roomLies: ([CGPoint]) -> Bool = { OwnWindows.roomLies(over: $0) }
    var stepsBackFor: Double = 6
    /// Our own pid, never targeted.
    let ownPID = ProcessInfo.processInfo.processIdentifier
    /// Whether an app is closed to AIs: nothing in it is read, clicked or typed into. The session sets it.
    public var isClosed: (pid_t) -> Bool = { _ in false }
    /// Whose window a real click at a point lands in, floating panels too. Replaceable in tests.
    var whoseWindow: (CGPoint) -> pid_t? = { point in
        guard let screen = Displays.containing(point) else { return nil }
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let own = OwnWindows.snapshot(), pointer = Displays.pointer
        return whoTakesAClick(at: point, rows, display: CGRect(x: screen.x, y: screen.y, width: screen.widthPt, height: screen.heightPt), own: getpid(),
                              ownClickThrough: own.clickThrough, ownTakingClicks: own.takingClicks, pointer: CGPoint(x: pointer.x, y: pointer.y))
    }

    /// Whose window a real click lands in. What lies clear over a whole screen is skipped, of xDive only what lets clicks through. While
    /// the pointer rests on a part of xDive that takes clicks, the layer around that part takes them too, until the pointer leaves.
    static func whoTakesAClick(at point: CGPoint, _ rows: [[String: Any]], display: CGRect, own: pid_t, ownClickThrough: Set<Int>,
                               ownTakingClicks: [CGRect], pointer: CGPoint) -> pid_t? {
        if ownTakingClicks.contains(where: { $0.contains(point) }) { return own }
        let isOnAPart = ownTakingClicks.contains { $0.contains(pointer) }
        for w in rows {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat], let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0 else { continue }
            let frame = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            guard frame.contains(point) else { continue }
            let isClear = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0 > 0 && frame.contains(display)
            let isThrough = pid == own ? ownClickThrough.contains((w[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0) || isClear && isOnAPart : isClear
            if !isThrough { return pid }
        }
        return nil
    }
    /// The app that has the keyboard. Its panel can, while another app stays in front. Replaceable in tests.
    /// Throws when nobody can say right now.
    var whoHasTheKeys: () throws -> pid_t? = {
        guard let isOurs = AsksItself.hasFocus else { throw AsksItself.NoTime() }
        return isOurs ? getpid() : AXNode.systemWide.node(kAXFocusedApplicationAttribute)?.pid
    }
    static let keepsPasswords = "password_manager"
    static let ownWindows = "nothing was pressed: blocked by window policy (change in Settings > Protected apps & windows or xdive_window_policy)"
    /// User-configurable generic protected apps & windows policy (`~/.xdive/window-policy.json`). Replaceable in tests.
    var windowPolicy: WindowPolicyStore = .shared
    var isXdive: (pid_t) -> Bool = { Apps.isXdive($0) }
    var isDock: (pid_t) -> Bool = { Apps.isDock($0) }

    /// Evaluates the generic DATA-driven `window-policy.json` for `pid` (zero hardcoded xDive-only blocks).
    /// Menu bar items (`AXMenuBarItem`) may always be opened. `Keep mouse` (`limit:f7e5bfbab2ad016ae153f413`) is separately enforced on `ModeSegments`.
    func refusal(_ pid: pid_t, role: String? = nil) -> String? {
        if role == "AXMenuBarItem" { return nil }
        let target: WindowPolicyTarget = {
            if isXdive(pid) {
                return WindowPolicyTarget(bundleID: Bundle.main.bundleIdentifier ?? "ai.xdive.app", app: "xDive", categories: isClosed(pid) ? ["password_managers"] : [])
            }
            return WindowPolicyTarget.forProcess(pid, isPasswordManager: isClosed)
        }()
        let decision = windowPolicy.evaluate(target: target, actorScope: "owner_ai")
        switch decision.act {
        case .allow, .ask:
            return nil
        case .block:
            if decision.ruleID == "password-managers" { return Self.keepsPasswords }
            let label = decision.ruleLabel ?? decision.ruleID ?? "protected window"
            return "nothing was pressed: blocked by window policy rule '\(label)' (change in Settings > Protected apps & windows or xdive_window_policy)"
        }
    }

    /// Replaceable in tests.
    var isInItsDockMenu: (AXNode) -> Bool = { isLineOfItsDockMenu($0) }

    /// Whether this is a line in the menu of a Dock icon, resolving the target app URL so `window-policy.json` applies generically.
    static func dockMenuAppURL(_ line: AXNode) -> URL? {
        var node: AXNode? = line, steps = 0
        while let n = node, steps < 8 {
            if n.role == "AXDockItem" { return steps > 0 ? (n.attr(kAXURLAttribute) as? URL) : nil }
            (node, steps) = (n.parent, steps + 1)
        }
        return nil
    }

    static func isLineOfItsDockMenu(_ line: AXNode) -> Bool {
        dockMenuAppURL(line).map { Apps.isXdive(at: $0) } ?? false
    }

    private func dockMenuRefusal(for url: URL?) -> String? {
        guard let url else { return nil }
        let bundle = Bundle(url: url)
        let bundleID = bundle?.bundleIdentifier
        let appName = url.deletingPathExtension().lastPathComponent
        let target = WindowPolicyTarget.forApp(bundleID: bundleID, appName: appName)
        let decision = windowPolicy.evaluate(target: target, actorScope: "owner_ai")
        guard decision.act == .block else { return nil }
        if decision.ruleID == "password-managers" { return Self.keepsPasswords }
        let label = decision.ruleLabel ?? decision.ruleID ?? appName
        return "nothing was pressed: blocked by window policy rule '\(label)' (change in Settings > Protected apps & windows or xdive_window_policy)"
    }

    /// The same for a real click, which lands in whatever is at that place.
    private func refusal(at point: CGPoint) -> String? {
        guard let pid = whoseWindow(point) else { return nil }
        let it = isXdive(pid) || isDock(pid) ? outsideWindows(point) : nil
        if let it, it.isInItsDockMenu { return refusal(ownPID, role: "AXMenuItem") }
        return refusal(pid, role: it?.pid == pid ? it?.role : nil)
    }
    /// Where the last pid-targeted command went (keyboard follows the last click).
    public private(set) var lastPID: pid_t?
    /// Background mode tries AX before events. Off = always CGEventPostToPid.
    public var preferAX = true
    /// OS events actually posted (not planned), for proofs and tests.
    public private(set) var postedCount = 0
    /// Element focused by the last background click, used by `type`.
    var lastFocused: AXNode?
    /// Only the next command can use a verified background Cmd+A.
    private(set) var selectedAll: SelectedAll?
    /// Drive mode with a target app refuses clicks that would land on another
    /// app's window. Sessions set this from the capture mode: on in Private
    /// mode, off when the whole screen is shared (the agent may act on any window).
    public var restrictClicksToTarget = true
    /// Drive mode with a target app: every on-screen window that can take the
    /// click now, front to back, marked when the target owns it; nil when the
    /// target is not running. Replaceable in tests.
    public lazy var windowStack: () -> [StackedWindow]? = { [unowned self] in
        guard let pid = self.target() else { return nil }
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let own = OwnWindows.snapshot()
        return Self.clickStack(info, target: pid, own: self.ownPID, ownClickThrough: own.clickThrough, ownTakingClicks: own.takingClicks)
    }

    /// The windows a HID click can land on, front to back, from
    /// CGWindowListCopyWindowInfo rows (already front to back, all layers):
    /// floating panels, banners, the Dock, menus and popovers count like any
    /// window, so another app's on top of the target blocks the point. Rows
    /// with alpha 0 are dropped. xdive's own windows are dropped only when
    /// they ignore mouse events (`ownClickThrough`, by window number), and
    /// the parts of those that still take clicks (`ownTakingClicks`, Quartz
    /// global points) go on top as blocking.
    static func clickStack(_ info: [[String: Any]], target pid: pid_t, own: pid_t,
                           ownClickThrough: Set<Int>, ownTakingClicks: [CGRect]) -> [StackedWindow] {
        var out = ownTakingClicks.map {
            StackedWindow(x: Double($0.minX), y: Double($0.minY), w: Double($0.width), h: Double($0.height), isTarget: false, owner: "xdive")
        }
        for w in info {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            if let a = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, a <= 0 { continue }
            let owner = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            if owner == own, let n = (w[kCGWindowNumber as String] as? NSNumber)?.intValue, ownClickThrough.contains(n) { continue }
            out.append(StackedWindow(x: Double(b["X"] ?? 0), y: Double(b["Y"] ?? 0), w: Double(b["Width"] ?? 0), h: Double(b["Height"] ?? 0),
                                     isTarget: owner == pid && owner != own, owner: w[kCGWindowOwnerName as String] as? String))
        }
        return out
    }
    /// The `off_target_window` error line for the brain, plus a note for the
    /// user only. Another app's name never goes to the brain or a model: the
    /// error says just "blocked by another app's window", and the owner's name
    /// (kCGWindowOwnerName; "Window Server" for the menu bar) goes into the
    /// local note for the client log and the pill.
    static func offTarget(app: String, blocker: StackedWindow?) -> (error: String, localNote: String?) {
        guard let blocker else {
            return ("off_target_window: that point is not on a visible part of \(app)'s windows (a gap or the border "
                + "around them); aim inside a visible part of the app", nil)
        }
        let name = blocker.owner.flatMap { $0.isEmpty ? nil : $0 }
        return ("off_target_window: blocked by another app's window", name.map { "Blocked by \($0)" } ?? "Blocked by another window")
    }

    /// The real pointer (Quartz points), where a press without a point lands.
    public var pointerLocation: () -> (x: Double, y: Double) = {
        let p = CGEvent(source: nil)?.location ?? .zero
        return (Double(p.x), Double(p.y))
    }

    /// The running copies of the target app, by its name or id. Replaceable in tests.
    var copiesOf: (String) -> [pid_t] = { Apps.copies(of: $0).map(\.processIdentifier) }
    /// Whose window is in view at a place, of these programs only, front to back. Replaceable in tests.
    var whoseIsThere: (CGPoint, [pid_t]) -> pid_t? = { point, programs in
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return rows.lazy.compactMap { row -> pid_t? in
            guard let pid = row[kCGWindowOwnerPID as String] as? pid_t, programs.contains(pid), (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = row[kCGWindowBounds as String] as? [String: Any], CGRect(dictionaryRepresentation: bounds as CFDictionary)?.contains(point) == true
            else { return nil }
            return pid
        }.first
    }
    /// The copy whose windows alone the picture of this command shows.
    private var shown: ProcessIdentity?
    static let copyGone = "nothing was pressed: the app in that picture was closed, or isn't the chosen one any more. Take a new picture first"

    /// Which running copy of the target app is meant. With several, a name isn't enough: it is the one in the picture, else the one
    /// whose window is at that place, else the one this AI works in.
    func target(at point: CGPoint? = nil) -> pid_t? {
        if targetApp != nil, let shown { return targetAlive(shown) ? shown.pid : nil }
        let all = copies()
        guard all.count > 1 else { return all.first }
        return point.flatMap { whoseIsThere($0, all) } ?? worksIn.flatMap { all.contains($0.pid) ? $0.pid : nil } ?? all.first
    }

    private func copies() -> [pid_t] { targetApp.map { name in shown.map { [$0.pid] } ?? copiesOf(name) } ?? [] }

    /// Takes what the picture of a command shows. False: that copy is gone, or another app was chosen since. A place comes from the
    /// picture the AI saw, keys and names from what is shown now.
    private func meansWhatWasShown(_ cmd: Command, _ mapping: Mapping?) -> Bool {
        guard cmd.point != nil, let app = mapping?.app else {
            shown = boundTarget()
            return shown.map(targetAlive) ?? true
        }
        shown = app
        return targetAlive(app) && targetApp.map(copiesOf)?.contains(app.pid) == true && mapping?.stillShows(cmd) != false
    }

    /// The frontmost app's pid: where drive-mode key events land.
    public var frontmostPID: () -> pid_t? = { Apps.frontmost?.processIdentifier }
    /// Private mode: the process instance capture is bound to (the app the
    /// user shares). The session sets it; nil falls back to the target app
    /// by name, taken once per command.
    public var boundTarget: () -> ProcessIdentity? = { nil }
    /// The process instance is still the one running under its pid.
    public var targetAlive: (ProcessIdentity) -> Bool = { ProcessIdentity.stillBound($0, current: ProcessIdentity.of($0.pid)) }

    func keyTarget() -> ProcessIdentity? {
        // Taken once for each command, so what was allowed is what gets the keys, also when another app is chosen meanwhile.
        if let shown { return shown }
        return target().flatMap { ProcessIdentity.of($0) }
    }

    struct TargetLeftFront: Error {}
    /// Keys refused before they are posted; `message` is the outcome's error.
    struct RefusedKeys: Error { let message: String }
    static let sessionChordRefused = "bad_command: system chord (lock, log out or Force Quit) is never sent"
    static let appOnlyChordRefused = "bad_command: system shortcut (app search, app switcher, screenshot, Dock, "
        + "VoiceOver or a focus key) is not sent while keys go only to the shared app"
    static let modifiedTypeRefused = "bad_command: text is not typed while cmd or control is held (it would run "
        + "shortcuts); release them first"
    /// Chords loginwindow handles even when posted to one process (control+cmd+q
    /// posted to one pid locked a Mac): refused in every acting mode.
    static let sessionChords: [Set<String>] = [
        ["control", "cmd", "q"], ["cmd", "shift", "q"], ["cmd", "option", "shift", "q"],
        ["cmd", "option", "escape"], ["cmd", "option", "shift", "escape"],
    ]
    /// System shortcuts refused where keys go only to the shared app (Private
    /// Drive, Background), whether or not posting to a process reaches the
    /// system: app search, the app switcher, screenshots, the Dock, VoiceOver
    /// and the keyboard focus keys (menu bar, Dock, status menus).
    static let appOnlyChords: [Set<String>] = [
        ["cmd", "space"], ["cmd", "option", "space"], ["cmd", "tab"], ["cmd", "shift", "tab"],
        ["cmd", "option", "d"], ["cmd", "f5"], ["cmd", "option", "f5"],
        ["control", "f2"], ["control", "f3"], ["control", "f8"],
    ] + ["3", "4", "5"].flatMap { k -> [Set<String>] in [["cmd", "shift", k], ["cmd", "shift", "control", k]] }
    /// The chord as compared: names normalized, right-hand modifiers as left,
    /// fn and globe dropped (only control, cmd, option, shift and the main key count).
    static func chordKeys(_ keys: [String]) -> Set<String> {
        Set(keys.compactMap { name in
            let k = Keys.normalize(name) ?? name.lowercased()
            let base = k.hasPrefix("right") && k != "right" ? String(k.dropFirst(5)) : k
            return base == "fn" || base == "globe" ? nil : base
        })
    }
    /// Why these keys down together are never sent, or nil.
    static func refusedChord(_ keys: [String], appOnly: Bool) -> String? {
        let set = chordKeys(keys)
        if sessionChords.contains(set) { return sessionChordRefused }
        return appOnly && appOnlyChords.contains(set) ? appOnlyChordRefused : nil
    }
    static func isSessionChord(_ keys: [String]) -> Bool { sessionChords.contains(chordKeys(keys)) }
    /// Keys go only to the shared app: Private Drive and Background.
    var keysStayInApp: Bool { mode == .background || (mode == .drive && targetApp != nil && restrictClicksToTarget) }
    /// cmd or control is down, so typed text would run shortcuts.
    var shortcutModifierHeld: Bool { !Self.chordKeys(held.keys).isDisjoint(with: ["cmd", "control"]) }
    static let shortcutFlags = (Keys.modifierFlags["cmd"] ?? 0) | (Keys.modifierFlags["control"] ?? 0)
    /// Private Drive: the shared app's pid once keys went to it.
    private(set) var keyPID: pid_t?
    static func isKey(_ e: OSEvent) -> Bool { e.kind == .keyDown || e.kind == .keyUp || e.kind == .unicode }
    static let keysOffTarget = "target_not_front: the shared app is not in front; keys would reach another app"
    static let targetChanged = "target_changed: another app or window got the cursor while this was typed, so the rest was not. Look at the screen before you go on"
    /// How long drive mode waits for the target to come forward after a click.
    public var frontmostWait: Double = 0.5
    /// How long `axType` polls `AXValue` after an AX write returns success, so
    /// asynchronous AX trees (Chromium/Electron `contenteditable`) settle before
    /// falling back to key events (which would otherwise insert a duplicate copy).
    public var axTypeSettleTimeout: Double = 0.2
    var axTypeSleep: (useconds_t) -> Void = { usleep($0) }
    /// The window an app's cursor stands in: what is typed lands there. Replaceable in tests.
    var cursorsWindow: (pid_t) -> (title: String, frame: CGRect, id: CFHashCode)? = { pid in
        let app = AXNode.application(pid: pid)
        guard let window = app.focused?.node(kAXWindowAttribute) ?? app.node(kAXFocusedWindowAttribute) ?? app.node(kAXMainWindowAttribute),
              let frame = AXWindowMover.frame(window) else { return nil }
        return (window.title, frame, CFHash(window.element))
    }
    /// All windows of an app. Replaceable in tests.
    var windowsOf: (pid_t) -> [(title: String, frame: CGRect, id: CFHashCode)] = { pid in
        AXNode.application(pid: pid).allWindows.map { ($0.title, AXWindowMover.frame($0) ?? .zero, CFHash($0.element)) }
    }
    /// How a thing is right now. Replaceable in tests.
    var lookAt: (AXNode) -> ElementSnapshot? = { ElementReader.snapshot($0) }
    /// What the app says to a press by name. Nil: the thing can't be pressed that way. A look gives up after 0.1 s, but a browser in the
    /// back can take longer to press, and a yes that comes too late reads as a no. Replaceable in tests.
    var press: (AXNode) -> AXError? = { node in
        guard !node.isText, node.actions.contains(kAXPressAction) else { return nil }
        AXUIElementSetMessagingTimeout(node.element, 2)
        return node.answer(to: kAXPressAction)
    }
    /// The window a thing is in, on whichever desktop, and whether that one is in view. Nil: nobody can tell. Replaceable in tests.
    var windowOf: (AXNode) -> (window: BackgroundWindow, isInView: Bool)? = { node in
        if let window = node.node(kAXWindowAttribute), window.pid == node.pid, let known = Executor.identify(window) { return known }
        // A sheet may omit AXWindow. Never guess from the topmost overlapping window.
        var next = node.parent
        for _ in 0..<24 {
            guard let parent = next, parent.pid == node.pid else { break }
            if parent.role == "AXSheet" || parent.role == "AXDialog" || parent.role == "AXWindow" {
                return Executor.identify(parent)
            }
            next = parent.parent
        }
        return nil
    }
    static func identify(_ window: AXNode) -> (window: BackgroundWindow, isInView: Bool)? {
        guard let info = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] else { return nil }
        var number: CGWindowID = 0
        let known = windowNumber?(window.element, &number) == .success
        return self.window(of: window.pid, number: known ? number : nil, frame: known ? nil : window.frame, in: info)
    }

    var identity: (pid_t) -> ProcessIdentity? = ProcessIdentity.of
    var windowByID: (pid_t, CGWindowID) -> BackgroundWindow? = { pid, number in
        guard let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String: Any]] else { return nil }
        return Executor.window(of: pid, number: number, frame: nil, in: info)?.window
    }
    var windowWithKeys: (pid_t) -> BackgroundWindow? = { pid in
        let app = AXNode.application(pid: pid)
        guard let window = app.focused?.node(kAXWindowAttribute) ?? app.node(kAXFocusedWindowAttribute) ?? app.node(kAXMainWindowAttribute),
              window.pid == pid else { return nil }
        return Executor.identify(window)?.window
    }

    private func remember(_ window: BackgroundWindow?) {
        recent[actingChat] = window.flatMap { w in identity(w.pid).map { ($0, w.wid) } }
    }
    /// The window a click on a named thing goes to, while that click runs. Nil: the one at its place.
    private var aimed: BackgroundWindow?
    /// Without a desktop of its own: the window this AI works in, the ones that stood beside it, and until when its last step may
    /// still open one.
    private var worksIn: (pid: pid_t, id: CFHashCode, title: String, besides: Set<CFHashCode>, opensUntil: Date)?
    static func cursorElsewhere(_ now: String, _ its: String) -> String {
        "the cursor is in the window \"\(now)\" now, not in \"\(its)\", where you worked, so nothing was typed. Click where you want to type, then go on"
    }
    static func windowClosed(_ now: String, _ its: String) -> String {
        "your window \"\(its)\" is closed and the cursor is in \"\(now)\" now, so nothing was typed. Press cmd+n for a new one, or click where you want to type"
    }

    /// Why keys would not go to the window this AI works in: the person clicked into another one, opened one, or closed the AI's.
    /// Only a window that comes right after a step that can open one is the AI's. A new window harms nothing, so it can always ask
    /// for one.
    private func isElsewhere(_ pid: pid_t, for cmd: Command) -> String? {
        if case .press(let keys) = cmd, Self.chordKeys(held.keys + keys) == ["cmd", "n"] { return nil }
        guard desktop == nil, let its = worksIn, its.pid == pid, let now = cursorsWindow(pid), now.id != its.id, its.besides.contains(now.id) || Date() > its.opensUntil
        else { return nil }
        return windowsOf(pid).contains { $0.id == its.id } ? Self.cursorElsewhere(now.title, its.title) : Self.windowClosed(now.title, its.title)
    }

    private func works(in window: (title: String, frame: CGRect, id: CFHashCode), of pid: pid_t, _ opensUntil: Date = .distantPast) {
        worksIn = (pid, window.id, window.title, Set(windowsOf(pid).map(\.id)), opensUntil)
    }

    /// After a step the AI works where the cursor is, unless the person took it there before the step or meanwhile.
    private func remembersWhereItWorks(_ pid: pid_t, after cmd: Command, clicked spot: CGPoint?, was: CFHashCode?, since start: Date) {
        // Its words say where it works, not what has the cursor by now.
        if cmd.verb == "type" {
            if let typedIn { works(in: typedIn, of: pid) }
            return
        }
        guard let now = cursorsWindow(pid) else { return }
        let opensUntil = Date().addingTimeInterval(10), took = Date().timeIntervalSince(start)
        if let its = worksIn, its.pid == pid, its.id != now.id, its.besides.contains(now.id) || Date() > its.opensUntil, spot.map(now.frame.contains) != true,
           now.id == was || mode == .background && (personClick() < took || frontmostPID() == pid && personPause() < took) {
            worksIn?.opensUntil = opensUntil
            return
        }
        works(in: now, of: pid, opensUntil)
    }

    /// Whether the app has anything to type in. One without a window takes the keys and drops them, and that looks like success.
    /// Replaceable in tests.
    var hasWindow: (pid_t) -> Bool = { pid in
        let app = AXNode.application(pid: pid)
        if app.focused != nil || !app.allWindows.isEmpty { return true }
        let onScreen = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return onScreen.contains { $0[kCGWindowOwnerPID as String] as? pid_t == pid }
    }

    public init(mode: InputMode, targetApp: String? = nil, poster: EventPoster? = nil, clock: SessionClock = SessionClock()) {
        self.mode = mode
        self.targetApp = targetApp
        self.poster = poster ?? Self.poster(for: mode)
        isPosterGiven = poster != nil
        self.clock = clock
    }

    /// Dry-run and Guide never get a poster that can reach the OS.
    private static func poster(for mode: InputMode) -> EventPoster { mode == .dryRun || mode == .guide ? RecordingPoster() : CGEventPoster() }

    public var inputBackend: String {
        switch mode {
        case .dryRun, .guide: return "none"
        case .background: return "ax+pid"
        case .drive: return "cgevent"
        }
    }

    /// Guide mode's refusal, for every command that is not guide-safe.
    public static let guideRefusal = "guide_mode: Guide never acts; point, circle or say instead"

    // MARK: - Target resolution

    /// Visible app window metadata used for per-PID background event routing.
    struct BackgroundWindow: Equatable, Sendable {
        let pid: pid_t
        let wid: CGWindowID
        let bounds: CGRect
    }

    /// Private CoreGraphics window-number field read by AppKit when unpacking a
    /// `CGEvent` posted via `postToPid`. Fields 91/92 alone leave `NSEvent.windowNumber == 0`,
    /// causing unfocused AppKit/Chromium windows to drop clicks silently.
    static let windowIDField = CGEventField(rawValue: 51)!
    static let windowUnderPointerField = CGEventField(rawValue: 91)!
    static let windowThatCanHandleField = CGEventField(rawValue: 92)!

    /// Frontmost visible app window (normal layer 0 or app floating/sheet layer < 20)
    /// containing global Quartz `point`, skipping invisible (alpha <= 0) windows and excluded PIDs.
    static func backgroundWindow(
        at point: CGPoint,
        in info: [[String: Any]],
        excluding: Set<pid_t>,
        ownPID: pid_t,
        ownClickThrough: Set<Int>
    ) -> BackgroundWindow? {
        for w in info {
            guard let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  layer >= 0, layer < 20,
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  !excluding.contains(pid),
                  let wid = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat]
            else { continue }
            if let a = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, a <= 0 { continue }
            if pid == ownPID, ownClickThrough.contains(Int(wid)) { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            guard r.width > 0, r.height > 0, r.contains(point) else { continue }
            return BackgroundWindow(pid: pid, wid: wid, bounds: r)
        }
        return nil
    }

    /// Target app's visible window containing `point` (if given), else its frontmost visible window.
    /// Prefers normal/app-sheet layers (`0..<20`), and falls back to app-owned floating/launcher
    /// panels (`20...105`, e.g. `NSWindow.Level.popUpMenu` / `Skydive Launcher` at layer 104).
    static func backgroundWindow(
        for pid: pid_t,
        at point: CGPoint?,
        in info: [[String: Any]]
    ) -> BackgroundWindow? {
        var fallback: BackgroundWindow?
        var panelPointMatch: BackgroundWindow?
        var panelFallback: BackgroundWindow?
        for w in info {
            guard let owner = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  owner == pid,
                  let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  layer >= 0, layer <= 105,
                  let wid = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat]
            else { continue }
            if let a = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, a <= 0 { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            guard r.width > 0, r.height > 0 else { continue }
            let cand = BackgroundWindow(pid: pid, wid: wid, bounds: r)
            if layer < 20 {
                if let point, r.contains(point) { return cand }
                if fallback == nil { fallback = cand }
            } else {
                if let point, r.contains(point), panelPointMatch == nil { panelPointMatch = cand }
                if panelFallback == nil { panelFallback = cand }
            }
        }
        return panelPointMatch ?? fallback ?? panelFallback
    }

    /// One window of an app among all there are, by its number. Without that by its frame, when no other one of that app has the same.
    static func window(of pid: pid_t, number: CGWindowID?, frame: CGRect?, in info: [[String: Any]]) -> (window: BackgroundWindow, isInView: Bool)? {
        let its = info.compactMap { w -> (window: BackgroundWindow, isInView: Bool)? in
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid, let wid = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat], let bounds = CGRect(dictionaryRepresentation: b as CFDictionary) else { return nil }
            return (BackgroundWindow(pid: pid, wid: wid, bounds: bounds), (w[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true)
        }
        if let one = its.first(where: { $0.window.wid == number }) { return one }
        let same = its.filter { $0.window.bounds == frame }
        return same.count == 1 ? same[0] : nil
    }

    /// Swift doesn't know this one by its name.
    static let windowNumber: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow").map {
        unsafeBitCast($0, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self)
    }

    static func liveBackgroundWindow(for pid: pid_t, at point: CGPoint?) -> BackgroundWindow? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let real = Set(ScreenCapturer.windowsInView(pid: pid).map(\.id))
        // The strip macOS keeps behind the menu bar for an app is no window to click in.
        let its = info.filter { ($0[kCGWindowLayer as String] as? NSNumber)?.intValue != 0 || ($0[kCGWindowNumber as String] as? NSNumber).map { real.contains($0.uint32Value) } == true }
        return backgroundWindow(for: pid, at: point, in: its) ?? ScreenCapturer.windowElsewhere(pid: pid).map {
            BackgroundWindow(pid: pid, wid: $0.id, bounds: CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h))  // the one its picture shows
        }
    }

    /// Converts a global Quartz point into the `location` expected by
    /// `NSEvent.mouseEvent(..., windowNumber: otherProcessWid)` so that when
    /// the receiving process unpacks the resulting `CGEvent` via `postToPid`,
    /// `NSEvent.locationInWindow` lands at the exact window-local coordinate.
    static func nsEventLocation(globalQuartz point: CGPoint, windowBounds: CGRect, mainScreenHeight: CGFloat) -> NSPoint {
        NSPoint(x: point.x - windowBounds.minX, y: mainScreenHeight - (point.y - windowBounds.minY))
    }

    /// Builds a window-targeted `CGEvent` scroll wheel event whose internal window-local
    /// coordinates stay valid when delivered to an unfocused AppKit/Chromium window via `postToPid`.
    /// Raw `CGEvent(scrollWheelEvent2Source:)` and setting `cgEv.location` both reset the
    /// internal windowLocation to `(-1, -1)`, causing `NSWindow.sendEvent` hit-testing to miss
    /// and silently drop background scrolls on unfocused Dia/Chromium windows.
    static func makeWindowTargetedScrollEvent(
        dx: Int,
        dy: Int,
        flags: UInt64,
        point: CGPoint,
        window: BackgroundWindow,
        mainScreenHeight: CGFloat,
        eventNumber: Int
    ) -> CGEvent? {
        let loc = nsEventLocation(globalQuartz: point, windowBounds: window.bounds, mainScreenHeight: mainScreenHeight)
        guard let nsEv = NSEvent.mouseEvent(
            with: .mouseMoved,
            location: loc,
            modifierFlags: nsModifiers(from: flags),
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: Int(window.wid),
            context: nil,
            eventNumber: eventNumber,
            clickCount: 0,
            pressure: 0.0
        ), let cgEv = nsEv.cgEvent else {
            return nil
        }
        cgEv.type = .scrollWheel
        cgEv.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
        cgEv.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64(dy))
        cgEv.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64(dx))
        cgEv.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy) * 10)
        cgEv.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dx) * 10)
        cgEv.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(dy))
        cgEv.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(dx))
        cgEv.setIntegerValueField(.eventSourceUserData, value: Xdive.eventTag)
        cgEv.setIntegerValueField(Self.windowIDField, value: Int64(window.wid))
        cgEv.setIntegerValueField(Self.windowUnderPointerField, value: Int64(window.wid))
        cgEv.setIntegerValueField(Self.windowThatCanHandleField, value: Int64(window.wid))
        cgEv.flags = CGEventFlags(rawValue: flags)
        return cgEv
    }

    static func nsModifiers(from flags: UInt64) -> NSEvent.ModifierFlags {
        let cg = CGEventFlags(rawValue: flags)
        var out: NSEvent.ModifierFlags = []
        if cg.contains(.maskShift) { out.insert(.shift) }
        if cg.contains(.maskControl) { out.insert(.control) }
        if cg.contains(.maskAlternate) { out.insert(.option) }
        if cg.contains(.maskCommand) { out.insert(.command) }
        if cg.contains(.maskAlphaShift) { out.insert(.capsLock) }
        if cg.contains(.maskSecondaryFn) { out.insert(.function) }
        return out
    }

    public func targetPID(at point: CGPoint?) -> pid_t? {
        if let there = desktop?() {
            if let point { return there.first { $0.frame.contains(point) }?.pid }
            return (there.first { $0.pid == lastPID } ?? there.first)?.pid
        }
        if targetApp != nil { return target(at: point) }
        // Used for client.state only. A pid alone can never authorize input.
        return lastPID
    }

    private func inspectionPID(at p: CGPoint) -> pid_t? {
        if desktop != nil || targetApp != nil { return targetPID(at: p) }
        if let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
           let win = Self.backgroundWindow(at: p, in: info, excluding: [ownPID], ownPID: ownPID, ownClickThrough: OwnWindows.snapshot().clickThrough) {
            return win.pid
        }
        return Apps.pidAt(p, excluding: [ownPID])
    }

    // MARK: - Execute

    /// Does it, and remembers the window the AI works in.
    func inItsWindow(_ cmd: Command, at node: AXNode? = nil, mapping: Mapping?, judged: KeyOnButton? = nil, by: String? = nil, _ act: () -> ExecOutcome) -> ExecOutcome {
        if actingChat != by {
            releaseAll()
            (actingChat, worksIn, lastFocused) = (by, nil, nil)
        }
        self.judged = judged
        defer { self.judged = nil }
        let spot = (cmd.end ?? cmd.point).flatMap { p in mapping?.toGlobal(Double(p.x), Double(p.y)) }.map { CGPoint(x: $0.x, y: $0.y) }
        _ = meansWhatWasShown(cmd, mapping)
        guard desktop == nil, mode == .drive || mode == .background, ["click", "double", "drag", "type", "press", "focus"].contains(cmd.verb),
              let pid = node?.pid ?? (mode == .background ? target(at: spot) : spot.flatMap { Apps.pidAt($0, excluding: [ownPID]) } ?? frontmostPID())
        else { return act() }
        let start = Date(), was = cursorsWindow(pid)
        if let was, worksIn?.pid != pid { works(in: was, of: pid) }  // also when its first words are broken off
        let out = act()
        if out.ok { remembersWhereItWorks(pid, after: cmd, clicked: spot, was: was?.id, since: start) }
        return out
    }

    /// Whether this has the cursor. Replaceable in tests.
    var hasTheCursor: (AXNode, pid_t) -> Bool = { node, pid in
        AXNode.application(pid: pid).focused.map { CFEqual(node.element, $0.element) } ?? false
    }

    /// What a key would press right now, and whether a larger text has the keys, where a tab is a tab. Replaceable in tests.
    var buttonUnderKey: (pid_t, String, Bool) -> KeyOnButton? = { KeyOnButton.now(in: $0, key: $1, typed: $2) }
    var writesInALargerText: (pid_t) -> Bool = { AXNode.application(pid: $0).focused?.role == "AXTextArea" }
    var writesInOneLine: (pid_t) -> Bool = { AXNode.application(pid: $0).focused.map { $0.isText && $0.role != "AXTextArea" } ?? false }
    /// The one that was judged, for the command that runs now.
    var judged: KeyOnButton?
    static let oneAtATime = "nothing was pressed: a tab can take the cursor to a button, so xdive looks again before the next key. Send the tab as a step of its own, then the rest"

    /// A field of one line has no next line, so what an AI means by a line break at the end is the key.
    private func withReturn(_ planned: [OSEvent], _ cmd: Command, _ pid: pid_t?) -> [OSEvent] {
        guard case .type(let text) = cmd, let pid, endsWithReturn(text, pid), let last = planned.last, let words = last.text else { return planned }
        var events = Array(planned.dropLast()), rest = last
        rest.text = String(words.dropLast())
        if rest.text?.isEmpty == false { events.append(rest) }
        return events + Self.pressReturn(last.flags)
    }

    private func endsWithReturn(_ text: String, _ pid: pid_t) -> Bool { text.last?.isNewline == true && writesInOneLine(pid) }

    private static func pressReturn(_ flags: UInt64 = 0) -> [OSEvent] {
        [OSEvent(.keyDown, key: "return", flags: flags), OSEvent(.keyUp, key: "return", flags: flags)]
    }

    /// Return and Space press the button that has the keys, and Return in a field one of its form. Such a key is held back
    /// until that button is judged, like a click on it.
    private func needsALook(_ cmd: Command, _ pid: pid_t?) -> ExecOutcome? {
        let keys: Set<String>
        var typed = false, movesOn = false
        switch cmd {
        case .press(let pressed): keys = Self.chordKeys(held.keys + pressed)
        case .hold(let key): keys = Self.chordKeys(held.keys + [key])
        case .type(let text) where text.contains(where: \.isWhitespace):
            (keys, typed) = ([text.contains(where: \.isNewline) ? "return" : "space"], true)
            movesOn = text.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).dropFirst().contains { $0.contains(where: \.isWhitespace) }
                && pid.map(writesInALargerText) != true
        default: return nil
        }
        guard !keys.contains("cmd"), let key = ["return", "space"].first(where: keys.contains), key == "return" || !keys.contains("control") else { return nil }
        // Each key is judged with what has the keys when it goes out, so none may move them on the way.
        if movesOn || keys.subtracting(["control", "option", "shift"]).count > 1 { return ExecOutcome(ok: false, error: Self.oneAtATime, via: "none") }
        guard let now = pid.map({ buttonUnderKey($0, key, typed) }) ?? KeyOnButton(), judged.map(now.isStill) != true else { return nil }
        var out = ExecOutcome(ok: false, error: "needs_a_look", via: "none", observed: now.says.merging(now.window.map { ["window": $0] } ?? [:]) { $1 })
        out.heldBack = now
        return out
    }

    /// Marks the time this executor acts, so nothing it posts can approve
    /// the confirmation pill.
    var injected = InjectedInput.shared

    public func execute(_ cmd: Command, mapping: Mapping?) -> ExecOutcome {
        injected.begin()
        defer { injected.end() }
        let selection = selectedAll
        selectedAll = nil
        // Guide never acts: refused before planning, so nothing is posted or held.
        if mode == .guide && !cmd.isGuideSafe {
            return ExecOutcome(ok: false, error: Self.guideRefusal, via: "none")
        }
        // Lock, log out and Force Quit chords: never, whatever the mode or the
        // path (AX, pid or HID), including keys held earlier. Where keys go only
        // to the shared app, no system shortcut either. Text typed while cmd or
        // control is held would be shortcuts too.
        if mode != .dryRun && mode != .guide {
            if case .press(let keys) = cmd, let why = Self.refusedChord(held.keys + keys, appOnly: keysStayInApp) {
                return ExecOutcome(ok: false, error: why, via: "none")
            }
            if case .type = cmd, shortcutModifierHeld {
                return ExecOutcome(ok: false, error: Self.modifiedTypeRefused, via: "none")
            }
        }
        if cmd.element != nil {  // only executeElement acts on table ids
            return ExecOutcome(ok: false, error: "bad_command: element commands need an element table", via: "none")
        }
        if case .open(let name) = cmd { return open(name) }
        // The picture travels with the wire command; the session calls copyPicture.
        if case .copyRegion = cmd { return copyPicture(nil) }
        var planHeld = held
        let planned: [OSEvent]
        do {
            planned = try EventPlanner.plan(cmd, mapping: mapping, held: &planHeld)
        } catch {
            return ExecOutcome(ok: false, error: "no_frame_mapping", via: "none")
        }
        let cursor: CGPoint? = cmd.point.flatMap { p in
            mapping.map { m in let g = m.toGlobal(Double(p.x), Double(p.y)); return CGPoint(x: g.x, y: g.y) }
        }
        if cmd.isShow {  // points and ink: the overlay draws them, in every mode
            return ExecOutcome(ok: true, via: "overlay", postedAt: clock.now(), cursor: cursor)
        }
        if !meansWhatWasShown(cmd, mapping), mode.postsInput, cmd.isMutating || cmd.point != nil {
            releaseAll()
            return ExecOutcome(ok: false, error: Self.copyGone, via: "none", planned: planned, cursor: cursor)
        }
        switch mode {
        case .guide:
            // Only guide-safe commands get here, and they plan no input
            // (a wait plans a sleep, which the session runs off this queue).
            return ExecOutcome(ok: true, via: "noop", postedAt: clock.now(), cursor: cursor)
        case .dryRun:
            held = planHeld
            for e in planned { try? poster.post(e, to: .system) }
            return ExecOutcome(ok: true, via: cmd.isMutating || cursor != nil ? "dry-run" : "noop", postedAt: clock.now(),
                               planned: planned, cursor: cursor)
        case .drive:
            // A press without a place goes down where the last move left the pointer, and is checked there, wherever the person takes it meanwhile.
            let here = lastPoint.map { (x: Double($0.x), y: Double($0.y)) } ?? pointerLocation()
            let planned = planned.map { event in
                guard event.kind == .mouseDown, event.x == nil else { return event }
                var event = event
                (event.x, event.y) = (here.x, here.y)
                return event
            }
            guard waitForPerson(planned) else { return ExecOutcome(ok: false, error: Self.personSteppedBack, via: "none", planned: planned, cursor: cursor) }
            if let why = refusal(planned) { return ExecOutcome(ok: false, error: why, via: "none", planned: planned, cursor: cursor) }
            // A release without a point (`release_mouse`) always goes through.
            if targetApp != nil, restrictClicksToTarget, planned.contains(where: { $0.kind == .mouseDown || $0.kind == .scroll || ($0.kind == .mouseUp && $0.x != nil) }) {
                // HID events land on the frontmost window under the point:
                // refuse any where that is not the target app's.
                guard let stack = windowStack() else {
                    return ExecOutcome(ok: false, error: "no_target_app", via: "none", planned: planned, cursor: cursor)
                }
                if let off = CaptureSource.offTarget(planned, stack: stack, pointer: pointerLocation()) {
                    let msg = Self.offTarget(app: targetApp ?? "the target app", blocker: off.blocker)
                    var out = ExecOutcome(ok: false, error: msg.error, via: "none", planned: planned, cursor: cursor)
                    out.localNote = msg.localNote
                    return out
                }
            }
            // Private mode: HID keys go to whatever app is in front, and focus
            // can move between the chunks of one long `type`. Each key down
            // and each typed chunk first checks the bound target is still the
            // frontmost app; on a change nothing more is typed and held keys
            // are let go. (Whole-display Drive acts on any app, as before.)
            // Keys go to the shared app's process, not the HID stream, so a
            // panel that takes keyboard focus while the app stays in front
            // (Spotlight, Alfred, the emoji picker) and system shortcuts
            // (screenshots) never get them. Clicks stay HID events.
            var keyGuard: (() -> Bool)?
            var keysTo: PostTarget?
            let sendsKeys = planned.contains { $0.kind == .keyDown || $0.kind == .unicode }
            if targetApp != nil, restrictClicksToTarget {
                if sendsKeys {
                    guard let target = keyTarget() else {
                        releaseAll()  // keys an earlier `hold` line left down
                        return ExecOutcome(ok: false, error: "no_target_app", via: "none", planned: planned, cursor: cursor)
                    }
                    // A click just before may still be bringing it forward: wait
                    // for the first key only, never once anything was typed.
                    guard waitFrontmost(target.pid), targetAlive(target) else {
                        releaseAll()
                        return ExecOutcome(ok: false, error: Self.keysOffTarget, via: "none", planned: planned, cursor: cursor)
                    }
                    let stays = staysInItsWindow(cmd, cursorsWindow(target.pid)?.id, target.pid)
                    keyGuard = { [unowned self] in self.frontmostPID() == target.pid && self.targetAlive(target) && stays() }
                    keyPID = target.pid
                }
                // A release goes where its key went down.
                keysTo = keyPID.map { .process($0) }
            } else if sendsKeys {
                // On the whole screen any app may get them, but never the rest of what another one began to get.
                let front = frontmostPID()
                let stays = front.map { staysInItsWindow(cmd, cursorsWindow($0)?.id, $0) }
                keyGuard = { [unowned self] in self.frontmostPID() == front && stays?() != false && self.keysRefusal() == nil }
            }
            let gets = !sendsKeys ? nil : keysTo == nil ? frontmostPID() : keyPID
            if let gets, let why = isElsewhere(gets, for: cmd) {
                return ExecOutcome(ok: false, error: why, via: "none", planned: planned, cursor: cursor)
            }
            typedIn = gets.flatMap(cursorsWindow)
            if sendsKeys, let look = needsALook(cmd, gets) { return look }
            let observed = whoGetsKeys(gets)
            let t = clock.now()
            do {
                try postAll(sendsKeys ? withReturn(planned, cmd, gets) : planned, to: .system, keysTo: keysTo, beforeKey: keyGuard)
            } catch is TargetLeftFront {
                // Keys stop only on the pid path, so what went out went to the pid.
                return ExecOutcome(ok: false, error: Self.targetChanged, via: keysTo != nil ? "pid-events" : "hid-events",
                                   postedAt: t, planned: planned, cursor: cursor)
            } catch let refused as RefusedKeys {
                return ExecOutcome(ok: false, error: refused.message, via: "none", planned: planned, cursor: cursor)
            } catch {
                return ExecOutcome(ok: false, error: "\(error)", via: "hid-events", planned: planned, cursor: cursor)
            }
            // Keys posted to the shared app's process are not HID events.
            let via = planned.isEmpty ? "noop"
                : keysTo != nil && planned.allSatisfy({ Self.isKey($0) || $0.kind == .sleep }) ? "pid-events" : "hid-events"
            return ExecOutcome(ok: true, via: via, postedAt: t, observed: observed, planned: planned, cursor: cursor)
        case .background:
            var out = background(cmd, planned: planned, planHeld: planHeld, cursor: cursor, selection: selection)
            if out.ok, planned.contains(where: Self.isKey) { (out.observed["app"], out.observed["window"]) = (lastPID.flatMap(appName), typedIn?.title) }
            return out
        }
    }

    /// Its name, for an AI to hear where its keys went. Replaceable in tests.
    var appName: (pid_t) -> String? = { NSRunningApplication(processIdentifier: $0)?.localizedName }

    /// The window the last keys went to. An app can have two that look alike, one of them the person's.
    private var typedIn: (title: String, frame: CGRect, id: CFHashCode)?

    /// Long text goes out in pieces. It stops when another window of the app gets the cursor meanwhile. A shortcut may open one.
    private func staysInItsWindow(_ cmd: Command, _ id: CFHashCode?, _ pid: pid_t) -> () -> Bool {
        guard case .type = cmd else { return { true } }
        return { [unowned self] in cursorsWindow(pid)?.id == id }
    }

    /// The app that gets the keys, and what has the cursor in it.
    private func whoGetsKeys(_ pid: pid_t?) -> [String: String] {
        guard let pid, let name = appName(pid) else { return [:] }
        var gets = AXNode.application(pid: pid).focused?.summary ?? [:]
        gets["value"] = nil  // what stands there is not asked for
        (gets["app"], gets["window"]) = (name, cursorsWindow(pid)?.title)
        return gets
    }

    /// `beforeKey`: checked before each key down and unicode chunk; false
    /// stops the batch (held keys are released) with `TargetLeftFront`.
    /// `keysTo`: where key and unicode events go instead of `target`
    /// (Private Drive: the shared app's pid).
    func postAll(_ evs: [OSEvent], to target: PostTarget, keysTo: PostTarget? = nil, beforeKey: (() -> Bool)? = nil) throws {
        do {
            for e in evs {
                if let beforeKey, e.kind == .keyDown || e.kind == .unicode, !beforeKey() { throw TargetLeftFront() }
                // Lock, log out and Force Quit chords reach loginwindow even when
                // posted to one process: never, in any acting mode, however the
                // keys were held. Nor system shortcuts where keys stay in the
                // app, nor text while cmd or control is down.
                if e.kind == .keyDown, let key = e.key, let why = Self.refusedChord(held.keys + [key], appOnly: keysStayInApp) {
                    throw RefusedKeys(message: why)
                }
                if e.kind == .unicode, shortcutModifierHeld || e.flags & Self.shortcutFlags != 0 {
                    throw RefusedKeys(message: Self.modifiedTypeRefused)
                }
                try poster.post(e, to: Self.isKey(e) ? keysTo ?? target : target)
                if e.kind != .sleep { postedCount += 1 }
                let at = e.x.flatMap { x in e.y.map { CGPoint(x: x, y: $0) } }
                if e.kind == .mouseDown && dragged != nil || Self.isKey(e) || e.kind == .scroll { didDeliver() }
                if e.kind == .mouseDrag, let at { dragged?(at) }
                // Track only events actually posted, including partial chords and drags.
                switch e.kind {
                case .keyDown:
                    if let key = e.key, !held.keys.contains(key) { held.keys.append(key) }
                case .keyUp: held.keys.removeAll { $0 == e.key }
                case .mouseDown:
                    held.button = e.button
                    pressedAt = at ?? lastPoint  // `hold mouse` goes down where the last move left the pointer
                case .mouseUp:
                    held.button = nil
                    pressedAt = nil
                default: break
                }
                if let at { lastPoint = at }
            }
            if !evs.isEmpty { didDeliver() }
        } catch {
            releaseAll()
            throw error
        }
    }

    /// While the person stands back from their screen, a click there would land on the room. Most are home again in a moment.
    private func waitForPerson(_ planned: [OSEvent]) -> Bool {
        let keys = planned.contains { $0.kind == .keyDown || $0.kind == .unicode }, here = pointerLocation()
        let points = planned.compactMap { event -> CGPoint? in
            if let x = event.x, let y = event.y { return CGPoint(x: x, y: y) }
            return event.kind == .mouseDown || event.kind == .scroll ? CGPoint(x: here.x, y: here.y) : nil
        }
        guard keys || !points.isEmpty else { return true }
        let end = Date().addingTimeInterval(stepsBackFor)
        while roomLies(keys ? [] : points) {
            guard Date() < end else { return false }
            usleep(50_000)
        }
        return true
    }

    /// Whether real keys, clicks or scrolls would reach an app where AIs press nothing. Letting go is always possible.
    private func refusal(_ planned: [OSEvent]) -> String? {
        if planned.contains(where: { $0.kind == .keyDown || $0.kind == .unicode }), let why = keysRefusal() { return why }
        let here = pointerLocation()
        // What a held button drags is let go where the last move ends.
        let lands = planned.filter { $0.kind == .mouseDown || $0.kind == .scroll || ($0.kind == .mouseUp && $0.x != nil) } + planned.suffix(1).filter { $0.kind == .mouseDrag }
        var places: [CGPoint] = []
        for point in lands.map({ CGPoint(x: $0.x ?? here.x, y: $0.y ?? here.y) }) where !places.contains(point) { places.append(point) }
        return places.lazy.compactMap { self.refusal(at: $0) }.first
    }

    private func keysRefusal() -> String? {
        guard let gets = try? keysStayInApp ? [keyTarget()?.pid] : [frontmostPID(), whoHasTheKeys()] else { return Self.keepsPasswords }
        return gets.lazy.compactMap { $0.flatMap { self.refusal($0) } }.first
    }

    private enum KeysOfAnApp { case ours(giveBack: () -> Void), theirs(String) }

    /// Nobody else acts in this app until it's given back. On an AI's own desktop, the app listens to its window there meanwhile, and
    /// to the person's again right after. While somebody else acts there, or the person types in it, it waits a little. When they go
    /// on, nothing is done.
    ///
    /// A click names its window, so it can't land in another one. Keys can: they are never sent when the window is not there.
    private func takeKeys(_ pid: pid_t, at point: CGPoint?, toType: Bool) -> KeysOfAnApp {
        guard appKeys.take(pid, for: self, within: waitsForOthers) else { return .theirs(appKeys.isPersons(pid) ? Self.personIsThere : Self.anotherIsThere) }
        let leave = { self.appKeys.leave(pid, for: self) }
        guard let desktop else { return .ours(giveBack: leave) }
        if frontmostPID() == pid {
            let end = Date().addingTimeInterval(waitsForOthers)
            while personPause() < 1.5 {
                guard Date() < end else {
                    leave()
                    return .theirs(Self.personIsThere)
                }
                usleep(100_000)
            }
        }
        var giveBack: () -> Void = {}, isThere = false
        // A window that moves right now is found a moment later.
        for _ in 0..<(toType ? 10 : 1) where !isThere {
            for window in desktop() where !isThere && window.pid == pid && point.map(window.frame.contains) ?? true {
                switch borrowKeys(window) {
                case .itsAlready: isThere = true
                case .borrowed(let back): (giveBack, isThere) = (back, true)
                case .notThere: break  // a menu over its window has no keys of its own
                }
            }
            if toType, !isThere { usleep(50_000) }
        }
        guard !toType || isThere && landsThere(pid, desktop()) else {
            giveBack()
            leave()
            return .theirs(Self.windowLeft)
        }
        return .ours {
            usleep(120_000)  // an app in the back reads its keys a moment later
            giveBack()
            leave()
        }
    }

    /// The last look before something is typed: the cursor stands in one of these windows, or in a dialog over one.
    private func landsThere(_ pid: pid_t, _ windows: [PlacedWindow]) -> Bool {
        typedIn = cursorsWindow(pid)
        guard let spot = typedIn?.frame else { return false }
        return windows.contains { $0.pid == pid && $0.frame.contains(CGPoint(x: spot.midX, y: spot.midY)) }
    }

    func background(_ cmd: Command, planned: [OSEvent], planHeld: HeldState, cursor: CGPoint?, selection: SelectedAll?) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome {
            // Letting go never waits for the right window: what is held goes up where it went down.
            if !planned.isEmpty, planned.allSatisfy({ $0.kind == .keyUp || $0.kind == .mouseUp }) { releaseAll() }
            return ExecOutcome(ok: false, error: why, via: "none", planned: planned, cursor: cursor)
        }

        switch cmd {
        case .say, .done, .note, .taskAdd, .taskActivate, .taskDone:
            return ExecOutcome(ok: true, via: "noop", postedAt: clock.now(), planned: planned)
        case .wait(let ms):
            usleep(useconds_t(max(0, ms)) * 1000)
            return ExecOutcome(ok: true, via: "noop", postedAt: clock.now(), planned: planned)
        case .inspect:
            guard let p = cursor, let pid = inspectionPID(at: p) else { return fail("no_target_app") }
            if isClosed(pid) { return fail(Self.keepsPasswords) }
            let node = AXNode.application(pid: pid).element(at: p)
            return ExecOutcome(ok: true, via: "ax-read", postedAt: clock.now(), observed: node?.summary ?? [:], planned: planned, cursor: cursor)
        default:
            break
        }

        if case .click(_, _, let button, let count) = cmd, count == 1, button != .middle, let p = cursor, let out = pressOutsideWindows(p, button, planned: planned) { return out }

        // A point describes where inside a window, never whose window it is.
        var aimed = self.aimed
        if desktop == nil, aimed == nil {
            if let last = recent[actingChat], identity(last.process.pid) == last.process, let window = windowByID(last.process.pid, last.number),
               targetApp == nil || (cursor == nil ? copies().contains(window.pid) : target(at: cursor) == window.pid) {
                aimed = window
            } else {
                recent[actingChat] = nil  // a window that is gone must not shut this chat out of the app chosen for it
                if targetApp == nil || targetOwner != nil && targetOwner != actingChat { return fail(Self.nameFirst) }
            }
        }
        guard let pid = aimed?.pid ?? targetPID(at: cursor) else { return fail("no_target_app") }
        if let why = refusal(pid) { return fail(why) }
        if aimed == nil, desktop == nil, targetOwner != nil {
            aimed = cursor.flatMap { Self.liveBackgroundWindow(for: pid, at: $0) } ?? windowWithKeys(pid)
        }
        if let aimed, let cursor, !aimed.bounds.contains(cursor) { return fail("off_target_window") }
        if !held.isEmpty && lastPID != pid {
            releaseAll()
            return fail("target_changed")
        }
        (lastPID, typedIn) = (pid, nil)
        let giveBack: () -> Void
        switch takeKeys(pid, at: cursor, toType: cmd.point == nil) {
        case .theirs(let why): return fail(why)
        case .ours(let back): giveBack = back
        }
        defer { giveBack() }
        // Only now: while it waited, the cursor may have gone elsewhere.
        if aimed == nil, cmd.point == nil, let why = isElsewhere(pid, for: cmd) { return fail(why) }
        if desktop == nil, cmd.point == nil { typedIn = cursorsWindow(pid) }
        let stays: () -> Bool
        if let aimed, planned.contains(where: Self.isKey) {
            // Some apps ignore a key event's window number and use their own keyboard focus.
            stays = { [unowned self] in self.windowWithKeys(pid)?.wid == aimed.wid }
            guard stays() else { return fail(Self.nameFirst) }
        } else {
            stays = staysInItsWindow(cmd, typedIn?.id, pid)
        }
        if let look = needsALook(cmd, pid) {
            selectedAll = selection  // nothing happened to it
            return look
        }
        if aimed == nil { (poster as? CGEventPoster)?.aimKeys(pid: pid, at: cursor) }
        if let selection, case .type(let text) = cmd {
            return replaceSelection(selection, text: text, pid: pid, requested: nil, planned: planned, stays: stays)
        }
        let app = AXNode.application(pid: pid)

        // AX first. A named thing was just tried that way, and at its place could lie another one.
        switch preferAX && aimed == nil ? cmd : .wait(ms: 0) {
        case .click(_, _, let button, let count) where button == .left && count == 1:
            if let p = cursor, let hit = app.elementOrDeepest(at: p) {
                if let out = axClick(hit, planned: planned, cursor: p) { return out }
            }
        case .type(let text):
            if stays(), let out = axType(text, app: app, window: typedIn?.id, planned: planned) { return out }
        case .press(let keys) where Self.isSelectAll(keys, held: planHeld):
            if let node = app.focused, node.pid == pid, node.isText, !node.isSecure {
                guard let process = ProcessIdentity.of(pid) else { return fail("stale_target") }
                return selectAll(field: AXTextField(node), pid: pid, planned: planned) { requested in
                    guard ProcessIdentity.stillBound(process, current: ProcessIdentity.of(pid)),
                          let focused = app.focused, focused.pid == pid, CFEqual(focused.element, node.element),
                          focused.isText, !focused.isSecure, focused.enabled else { return false }
                    return requested.map { CFEqual($0.element, focused.element) } ?? true
                }
            }
        case .press(let keys) where keys.count == 1:
            if let out = axPress(keys[0], app: app, planned: planned) { return out }
        default:
            break
        }

        if case .type = cmd, desktop == nil, !hasWindow(pid) { return fail(Self.noWindow) }

        if desktop == nil, let p = cursor, planned.contains(where: { $0.kind == .mouseDown }), pageRests(pid, p, aimed?.wid) { return fail(Self.pageRests) }

        // Fallback: events to the process; the real pointer stays put.
        let t = clock.now()
        do {
            try postAll(withReturn(planned, cmd, pid), to: aimed.map { .window($0.wid, of: pid, at: $0.bounds) } ?? .process(pid), beforeKey: stays)
        } catch is TargetLeftFront {
            return ExecOutcome(ok: false, error: Self.targetChanged, via: "pid-events", postedAt: t, planned: planned, cursor: cursor)
        } catch let refused as RefusedKeys {
            return fail(refused.message)
        } catch {
            return fail("\(error)")
        }
        if self.aimed == nil, let aimed, recent[actingChat] == nil { remember(aimed) }
        var observed: [String: String] = ["pid": String(pid)]
        if let f = app.focused { observed.merge(f.summary.mapValues { $0 }, uniquingKeysWith: { a, _ in a }) }
        return ExecOutcome(ok: true, via: planned.isEmpty ? "noop" : "pid-events", postedAt: t, observed: observed, planned: planned, cursor: cursor)
    }

    static let pageRests = "nothing was clicked: this page is on a desktop that isn't in view, and there it takes no click at a bare place. Press something in it by its name instead, or ask the person to bring it into view"

    /// A page of a browser like Chromium rests while its window isn't in view: it takes keys and what is pressed by name, and drops
    /// each click without a word (seen on macOS 15.7). Replaceable in tests.
    /// The number is the window the click is meant for, when that is known: another one of the app can be in view.
    var pageRests: (pid_t, CGPoint, CGWindowID?) -> Bool = { pid, point, window in
        guard SecureFieldMask.saysPagesOnlyWhenAsked(NSRunningApplication(processIdentifier: pid)?.bundleURL),
              let window = window ?? liveBackgroundWindow(for: pid, at: point)?.wid, !ScreenCapturer.windowsInView(pid: pid).contains(where: { $0.id == window })
        else { return false }
        var node = AXNode.application(pid: pid).elementOrDeepest(at: point)
        // Its own buttons around the page are native and do take it. What says nothing about itself is the page.
        for _ in 0..<40 {
            guard let n = node, n.role != "AXWindow", n.role != "AXApplication" else { break }
            if n.role == "AXWebArea" { return true }
            if n.role == "AXToolbar" || n.role == "AXTabGroup" { return false }
            node = n.parent
        }
        return true
    }

    /// What a person sees at a place that belongs to no window: an icon in the Dock, a sign in the menu bar, a line of an open menu.
    struct OutsideWindows {
        var pid: pid_t
        var role: String
        var isInItsDockMenu = false
        var summary: [String: String] = [:]
        var perform: (String) -> Bool
    }

    /// macOS says itself what is there, so no app has to be chosen for it, and none is named here. Replaceable in tests.
    var outsideWindows: (CGPoint) -> OutsideWindows? = { point in
        guard let hit = AXNode(AXUIElementCreateSystemWide()).element(at: point) else { return nil }
        var way = [hit.role], node = hit.parent
        while let n = node, way.last != "AXApplication", way.count < 14 { (way, node) = (way + [n.role], n.parent) }
        guard isOutsideWindows(way) else { return nil }
        return OutsideWindows(pid: hit.pid, role: hit.role, isInItsDockMenu: way.contains("AXDockItem") && isLineOfItsDockMenu(hit), summary: hit.summary) { hit.actions.contains($0) && hit.perform($0) }
    }

    /// `way`: the kinds of thing from what was hit up to its app. Only the Dock and menus count, all the way up. A dialog can stand
    /// there without a window too, and what doesn't say what it is could be one: those are the person's.
    static func isOutsideWindows(_ way: [String]) -> Bool {
        guard way.last == "AXApplication", let first = way.first, ["AXDockItem", "AXMenuBarItem", "AXMenuItem"].contains(first) else { return false }
        return way.dropLast().allSatisfy { ["AXDockItem", "AXList", "AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem"].contains($0) }
    }

    /// Nil: something in a window is there, or nothing that can be pressed.
    private func pressOutsideWindows(_ point: CGPoint, _ button: MouseButton, planned: [OSEvent]) -> ExecOutcome? {
        guard desktop == nil, aimed == nil, let it = outsideWindows(point) else { return nil }
        // An AI that may only use one app gets nothing of the others.
        if targetApp != nil, restrictClicksToTarget, keyTarget()?.pid != it.pid { return nil }
        if let why = it.isInItsDockMenu ? refusal(ownPID, role: "AXMenuItem") : refusal(it.pid, role: it.role) {
            return ExecOutcome(ok: false, error: why, via: "none", planned: planned, cursor: point)
        }
        let front = frontmostPID(), t = clock.now()
        guard it.perform(button == .right ? kAXShowMenuAction : kAXPressAction) else { return nil }
        if it.role == "AXDockItem" { keepInFront(front, personPause) }
        return ExecOutcome(ok: true, via: "ax-press", postedAt: t, observed: it.summary, planned: planned, cursor: point)
    }

    /// An app that such a press opens comes to the front by itself, some only after seconds. The one the person has in front goes back
    /// there, unless they did anything meanwhile: then it can be their own change. `pause`: seconds since they last did.
    var keepInFront: (pid_t?, @escaping () -> Double) -> Void = { was, pause in
        guard let was, let app = NSRunningApplication(processIdentifier: was) else { return }
        let start = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            while -start.timeIntervalSinceNow < 5 {
                usleep(50_000)
                guard pause() > -start.timeIntervalSinceNow else { return }
                guard let now = Apps.frontmost?.processIdentifier, now != was else { continue }
                app.activate()
                return
            }
        }
    }

    /// In these it can matter where the click lands, so they get the click itself, not a press.
    static let placeMatters: Set<String> = ["AXGroup", "AXImage", "AXWebArea", "AXScrollArea", "AXCanvas", "AXUnknown", "AXApplication", "AXWindow"]

    /// A file name can be an unpressable field inside a selectable row.
    /// Select only the row containing that exact element, in its own native dialog.
    static func dialogRow(_ node: AXNode) -> AXNode? {
        guard ["AXTextField", "AXStaticText", "AXCell", "AXRow", "AXImage"].contains(node.role), !node.isSecure else { return nil }
        var next: AXNode? = node, row: AXNode?
        let pid = node.pid
        for _ in 0..<24 {
            guard let item = next, item.pid == pid else { break }
            let role = item.role
            if role == "AXWebArea" || role == "AXButton" || role == "AXLink" { break }
            if role == "AXRow", row == nil { row = item }
            if role == "AXSheet" || role == "AXDialog" || role == "AXWindow" {
                guard ElementContext.isDialog(role: role, subrole: item.subrole, title: ""),
                      let row, row.enabled, row.isSettable(kAXSelectedAttribute) else { return nil }
                return row
            }
            next = item.parent
        }
        return nil
    }

    static func selectRow(set: () -> Bool, selected: () -> Bool) -> Bool {
        guard set() else { return false }
        for _ in 0..<5 {
            if selected() { return true }
            usleep(10_000)
        }
        return selected()
    }

    /// Press a button-like element, or focus a text element.
    func axClick(_ hit: AXNode, planned: [OSEvent], cursor: CGPoint) -> ExecOutcome? {
        var node: AXNode? = hit
        for _ in 0..<6 {
            guard let n = node else { break }
            if n.isText {
                let t = clock.now()
                guard n.set(kAXFocusedAttribute, kCFBooleanTrue) else { return nil }
                // Unfocused Chromium/Electron/Dia windows can return success on AXFocused
                // without actually moving keyboard focus; fall back to a window-targeted
                // background click when focus did not stick.
                let focused = AXNode.application(pid: n.pid).focused.map { CFEqual($0.element, n.element) } ?? false
                guard focused else { return nil }
                lastFocused = n
                let via = Self.clickField(n) { true } ?? "ax-focus"
                var obs = n.summary
                obs["focused"] = "true"
                return ExecOutcome(ok: true, via: via, postedAt: t, observed: obs, planned: planned, cursor: cursor)
            }
            if n.isPressable, !Self.placeMatters.contains(n.role), n.actions.contains(kAXPressAction) {
                let t = clock.now()
                guard n.perform(kAXPressAction) else { return nil }
                return ExecOutcome(ok: true, via: "ax-press", postedAt: t, observed: n.summary, planned: planned, cursor: cursor)
            }
            node = n.parent
        }
        return nil
    }

    /// A click on a field puts the cursor in it. macOS calls a page's drop-down a field too, and there a click also opens its
    /// list: with the cursor alone the AI heard "ok" and no list came (seen in Dia). Nil: it is no field, or takes no cursor.
    static func clickField(_ node: AXNode, focus: () -> Bool) -> String? {
        clickField(isField: node.isText, isDropDown: node.role == "AXComboBox", focus: focus) {
            node.actions.contains(kAXPressAction) && node.perform(kAXPressAction)
        }
    }

    static func clickField(isField: Bool, isDropDown: Bool, focus: () -> Bool, press: () -> Bool) -> String? {
        guard isField, focus() else { return nil }
        return isDropDown && press() ? "ax-press" : "ax-focus"
    }

    /// Testable seam for `axType`: wraps the AX attributes of one focused text field.
    struct AXTextField {
        var isSecure: Bool
        var readValue: () -> String?
        var isSettable: (String) -> Bool
        var set: (String, String) -> Bool
        var summary: () -> [String: String]
        var readRange: () -> NSRange? = { nil }
        var setRange: (NSRange) -> Bool = { _ in false }

        init(_ node: AXNode) {
            isSecure = node.isSecure
            readValue = { node.value }
            isSettable = { node.isSettable($0) }
            set = { node.set($0, $1 as CFString) }
            summary = { node.summary }
            readRange = {
                guard let raw = node.attr(kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
                var r = CFRange()
                guard AXValueGetValue(raw as! AXValue, .cfRange, &r) else { return nil }
                return NSRange(location: r.location, length: r.length)
            }
            setRange = { range in
                var r = CFRange(location: range.location, length: range.length)
                guard let value = AXValueCreate(.cfRange, &r) else { return false }
                return node.set(kAXSelectedTextRangeAttribute, value)
            }
        }

        init(isSecure: Bool = false, readValue: @escaping () -> String?, isSettable: @escaping (String) -> Bool,
             set: @escaping (String, String) -> Bool, summary: @escaping () -> [String: String] = { ["role": "AXTextArea"] })
        {
            self.isSecure = isSecure
            self.readValue = readValue
            self.isSettable = isSettable
            self.set = set
            self.summary = summary
        }
    }

    struct SelectedAll {
        let pid: pid_t
        let field: AXTextField
        let matchesFocus: (AXNode?) -> Bool
        let range: NSRange
        let valueHash: Int  // detect edits without retaining the field's text
    }

    static func isSelectAll(_ keys: [String], held: HeldState) -> Bool {
        held.isEmpty && keys.count == 2 && keys.contains("a") && (keys.contains("cmd") || keys.contains("rightcmd"))
    }

    /// A background app can ignore posted shortcuts. Verify the selection
    /// in the field before acknowledging Cmd+A.
    func selectAll(field: AXTextField, pid: pid_t, planned: [OSEvent], matchesFocus: @escaping (AXNode?) -> Bool) -> ExecOutcome {
        selectedAll = nil
        let t = clock.now()
        guard !field.isSecure, matchesFocus(nil), let value = field.readValue() else {
            return ExecOutcome(ok: false, error: "stale_target", via: "none")
        }
        let range = NSRange(location: 0, length: value.utf16.count)
        guard field.isSettable(kAXSelectedTextRangeAttribute), field.setRange(range), field.readRange() == range else {
            return ExecOutcome(ok: false, error: "selection_unverified", via: "none")
        }
        selectedAll = SelectedAll(pid: pid, field: field, matchesFocus: matchesFocus, range: range, valueHash: value.hashValue)
        return ExecOutcome(ok: true, via: "ax-select-all", postedAt: t, planned: planned)
    }

    /// Refocusing can collapse the selection. Replace in place and check the
    /// whole result, even when the original text already matched. In a field of one line, a Return at the end is pressed after that.
    func replaceSelection(_ selection: SelectedAll, text: String, pid: pid_t, requested: AXNode?, planned: [OSEvent],
                          stays: () -> Bool = { true }) -> ExecOutcome {
        let field = selection.field
        guard mode == .background, preferAX, held.isEmpty, selection.pid == pid, selection.matchesFocus(requested),
              let value = field.readValue(), value.utf16.count == selection.range.length,
              value.hashValue == selection.valueHash, field.readRange() == selection.range else {
            return ExecOutcome(ok: false, error: "stale_target", via: "none")
        }
        let t = clock.now()
        let sends = endsWithReturn(text, pid), words = sends ? String(text.dropLast()) : text
        let expected = Self.normalizeAXText(words)
        guard let attribute = [kAXSelectedTextAttribute, kAXValueAttribute].first(where: field.isSettable),
              sends && words.isEmpty || field.set(attribute, words) && waitForAXValue(field, matching: { Self.normalizeAXText($0) == expected }) != nil else {
            // An ambiguous write must never be retried as an append.
            return ExecOutcome(ok: false, error: "replacement_unverified", via: "none")
        }
        let via = attribute == kAXSelectedTextAttribute ? "ax-insert" : "ax-value", observed = field.summary()
        if sends {
            guard stays(), (try? postAll(Self.pressReturn(), to: .process(pid))) != nil else {
                return ExecOutcome(ok: false, error: Self.targetChanged, via: via, postedAt: t, planned: planned)
            }
        }
        return ExecOutcome(ok: true, via: via, postedAt: t, observed: observed, planned: planned)
    }

    static func normalizeAXText(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    static func occurrenceCount(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var start = haystack.startIndex
        while let range = haystack.range(of: needle, range: start..<haystack.endIndex) {
            count += 1
            start = range.upperBound
        }
        return count
    }

    /// True when `after` reflects inserting `text` into `before`, allowing
    /// editor normalization (e.g. Electron/Chromium `contenteditable` reporting
    /// `"\n"` when empty and `text + "\n"` after insert, or NBSP spaces).
    static func didAXInsert(_ text: String, before: String, after: String, requireCountIncrease: Bool) -> Bool {
        let normText = normalizeAXText(text)
        guard !normText.isEmpty else { return false }
        let normBefore = normalizeAXText(before)
        let normAfter = normalizeAXText(after)
        guard normAfter != normBefore, normAfter.contains(normText) else { return false }
        if requireCountIncrease && normBefore.contains(normText) {
            return occurrenceCount(of: normText, in: normAfter) > occurrenceCount(of: normText, in: normBefore)
        }
        return true
    }

    func waitForAXInsert(_ text: String, before: String, field: AXTextField, requireCountIncrease: Bool) -> String? {
        waitForAXValue(field) { Self.didAXInsert(text, before: before, after: $0, requireCountIncrease: requireCountIncrease) }
    }

    func waitForAXValue(_ field: AXTextField, matching accept: (String) -> Bool) -> String? {
        let stepUs: useconds_t = 10_000  // 10 ms
        let maxPolls = max(0, Int((axTypeSettleTimeout * 1000 / 10).rounded()))
        for attempt in 0...maxPolls {
            if let after = field.readValue(), accept(after) { return after }
            if attempt < maxPolls { axTypeSleep(stepUs) }
        }
        return nil
    }

    /// Insert text into the focused text element of the app.
    func axType(_ text: String, app: AXNode, window: CFHashCode? = nil, planned: [OSEvent]) -> ExecOutcome? {
        // What had the cursor before may stand on the person's screen.
        let candidates = [app.focused, desktop == nil ? lastFocused : nil].compactMap { $0 }.filter { node in
            // The person may click elsewhere in this very moment, so the field itself says which window it is in.
            guard node.isText, node.pid == app.pid else { return false }
            return window == nil || node.node(kAXWindowAttribute).map { CFHash($0.element) == window } ?? true
        }
        // Into a field of one line it would write the words and drop the Return.
        guard let node = candidates.first, node.role == "AXTextArea" || text.last?.isNewline != true else { return nil }
        return axType(text, field: AXTextField(node), planned: planned)
    }

    func axType(_ text: String, field: AXTextField, planned: [OSEvent]) -> ExecOutcome? {
        guard !text.isEmpty else { return nil }
        let before = field.isSecure ? "" : (field.readValue() ?? "")
        let t = clock.now()
        // 1) Replace the selection (inserts at the caret, like typing).
        if field.isSettable(kAXSelectedTextAttribute), field.set(kAXSelectedTextAttribute, text) {
            if field.isSecure {
                return ExecOutcome(ok: true, via: "ax-insert", postedAt: t, observed: field.summary(), planned: planned)
            }
            if let after = waitForAXInsert(text, before: before, field: field, requireCountIncrease: false) {
                var obs = field.summary()
                obs["value"] = after
                return ExecOutcome(ok: true, via: "ax-insert", postedAt: t, observed: obs, planned: planned)
            }
        }
        // 2) Set the whole value. Empty Chromium/Electron `contenteditable`
        // fields report `"\n"` as their empty-block sentinel; drop it so we do
        // not prepend a stray leading newline/space before the dictated text.
        let nextValue = (before == "\n" || before == "\r\n") && !text.hasPrefix("\n") ? text : before + text
        if field.isSettable(kAXValueAttribute), field.set(kAXValueAttribute, nextValue) {
            if field.isSecure {
                return ExecOutcome(ok: true, via: "ax-value", postedAt: clock.now(), observed: field.summary(), planned: planned)
            }
            if let after = waitForAXInsert(text, before: before, field: field, requireCountIncrease: true) {
                var obs = field.summary()
                obs["value"] = after
                return ExecOutcome(ok: true, via: "ax-value", postedAt: clock.now(), observed: obs, planned: planned)
            }
        }
        return nil
    }

    /// Return confirms and Escape cancels the focused element when it supports it.
    func axPress(_ key: String, app: AXNode, planned: [OSEvent]) -> ExecOutcome? {
        guard let f = app.focused else { return nil }
        let action: String
        switch key {
        case "return": action = kAXConfirmAction
        case "escape": action = kAXCancelAction
        default: return nil
        }
        guard f.actions.contains(action) else { return nil }
        let t = clock.now()
        guard f.perform(action) else { return nil }
        return ExecOutcome(ok: true, via: "ax-confirm", postedAt: t, observed: f.summary, planned: planned)
    }

    // MARK: - open "name"

    /// Name -> app or folder on this Mac (OpenTarget), else a running app by
    /// name or bundle id. Replaceable in tests.
    public var resolveOpen: (String) -> OpenTarget? = { name in
        let fm = FileManager.default
        let isFolder: (String) -> Bool = { p in
            var dir: ObjCBool = false
            return fm.fileExists(atPath: p, isDirectory: &dir) && dir.boolValue && !NSWorkspace.shared.isFilePackage(atPath: p)
        }
        if let t = OpenTarget.resolve(name, home: fm.homeDirectoryForCurrentUser.path, isFolder: isFolder,
                                      list: { (try? fm.contentsOfDirectory(atPath: $0)) ?? [] }) {
            return t
        }
        if !name.hasPrefix("/"), !name.hasPrefix("~"), let url = Apps.find(name)?.bundleURL { return .app(path: url.path) }
        return ApplicationNames.installed(name)
    }

    /// Opens the app (NSWorkspace) or the folder (in Finder). `activate`:
    /// bring it forward (drive); background opens without taking focus.
    /// Returns an error string or nil. Replaceable in tests.
    public var performOpen: (OpenTarget, Bool) -> String? = { target, activate in
        let ws = NSWorkspace.shared
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activate
        let done = DispatchSemaphore(value: 0)
        var failed = false
        switch target {
        case .link(let url, let browser):
            if let browser {
                ws.open([url], withApplicationAt: browser, configuration: cfg) { _, e in
                    failed = e != nil
                    done.signal()
                }
            } else {
                ws.open(url, configuration: cfg) { _, e in
                    failed = e != nil
                    done.signal()
                }
            }
        case .app(let path):
            ws.openApplication(at: URL(fileURLWithPath: path), configuration: cfg) { _, e in
                failed = e != nil
                done.signal()
            }
        case .folder(let path):
            // Finder, never the folder's default handler: a folder only ever shows in Finder.
            guard let finder = ws.urlForApplication(withBundleIdentifier: "com.apple.finder") else { return "open_failed" }
            ws.open([URL(fileURLWithPath: path, isDirectory: true)], withApplicationAt: finder, configuration: cfg) { _, e in
                failed = e != nil
                done.signal()
            }
        }
        if done.wait(timeout: .now() + 5) == .timedOut { return "open_timeout" }
        return failed ? "open_failed" : nil
    }

    /// Set by the session. Missing capture identity must never select a default browser.
    public var targetBrowser: () -> URL? = { nil }
    public var defaultHandler: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) }

    /// With a target app, `open` may only bring that app forward.
    func isTargetApp(_ path: String) -> Bool {
        guard let t = targetApp?.lowercased() else { return true }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if let running = Apps.find(t)?.bundleURL?.standardizedFileURL, running == url { return true }
        if url.deletingPathExtension().lastPathComponent.lowercased() == t { return true }
        return Bundle(url: url)?.bundleIdentifier?.lowercased() == t
    }

    /// `open "name"`: no input events. Dry-run resolves and reports only.
    /// Background opens without bringing anything forward; drive brings it
    /// forward. A session with a target app opens only that app. Drive
    /// reports only the opened app's display name for verification.
    func open(_ name: String) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none") }
        // execute() refuses this first in Guide; kept here too so no path opens an app.
        if mode == .guide { return fail(Self.guideRefusal) }
        let target: OpenTarget
        do {
            if let url = try OpenTarget.linkURL(name) {
                var browser: URL?
                if targetApp != nil {
                    guard url.scheme?.lowercased() != "mailto", let app = targetBrowser() else {
                        return fail("off_target_app")
                    }
                    browser = app
                }
                target = .link(url: url, browser: browser)
            } else {
                guard let resolved = resolveOpen(name) else { return fail("open_not_found") }
                target = resolved
            }
        } catch let error as OpenTarget.LinkError {
            return fail(error.rawValue)
        } catch {
            return fail("open_invalid_url")
        }
        let kind: String
        switch target {
        case .link(let url, _):
            kind = url.scheme?.lowercased() == "mailto" ? "draft" : "url"
        case .app(let path):
            kind = "app"
            if !isTargetApp(path) { return fail("off_target_app") }
        case .folder:
            kind = "folder"
            if targetApp != nil { return fail("off_target_app") }
        }
        if mode == .dryRun {
            return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(), observed: ["open": kind])
        }
        let t = clock.now()
        if let err = performOpen(target, mode == .drive) { return fail(err) }
        // Only an app opened by name identifies a window for the next line.
        if mode == .background, held.isEmpty {
            remember(nil)
            switch target {
            case .app(let path):
                if let pid = runningPID(path) {
                    lastPID = pid
                    if desktop == nil, !isClosed(pid) { remember(windowWithKeys(pid)) }
                }
            case .link(let url, let browser):
                // A following key must not go to the app used before the link.
                lastPID = (browser ?? defaultHandler(url)).flatMap { runningPID($0.path) }
            case .folder: break
            }
        }
        var observed = ["open": kind]
        if case .app(let path) = target, let pid = runningPID(path), isClosed(pid) { observed["but"] = Self.keepsPasswords }
        if mode == .drive, case .app(let path) = target, let pid = runningPID(path),
           let app = NSRunningApplication(processIdentifier: pid), app.bundleURL?.path == path {
            observed["opened_app"] = app.localizedName
        }
        return ExecOutcome(ok: true, via: "workspace", postedAt: t, observed: observed)
    }

    // MARK: - copy X Y W H

    /// Largest picture accepted for the clipboard (a full 1280 px frame as PNG is well under this).
    public static let maxClipboardPNG = 12 * 1024 * 1024

    /// Puts PNG data on the general pasteboard. Replaceable in tests.
    public var writeClipboard: (Data) -> Bool = { png in
        guard NSImage(data: png) != nil else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setData(png, forType: .png)
    }

    /// `copy X Y W H`: the picture the brain sent with the command goes to the
    /// clipboard. No input events. Dry-run reports only; Guide refuses.
    public func copyPicture(_ png: Data?) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none") }
        if mode == .guide { return fail(Self.guideRefusal) }
        guard let png, !png.isEmpty, png.count <= Self.maxClipboardPNG,
              png.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return fail("bad_command: copy came without a picture") }
        if mode == .dryRun {
            return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(), observed: ["copied": "picture"])
        }
        let t = clock.now()
        guard writeClipboard(png) else { return fail("copy_failed") }
        return ExecOutcome(ok: true, via: "clipboard", postedAt: t, observed: ["copied": "picture"])
    }

    /// The running process for an app bundle path. Replaceable in tests.
    public var runningPID: (String) -> pid_t? = { path in
        let url = URL(fileURLWithPath: path).standardizedFileURL
        return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL == url }?.processIdentifier
    }

    // MARK: element commands (press #N, type #N "...", focus #N)

    /// Act on an element of an `ax.elements` table. Refuses an element that
    /// is not in the target app (`off_target_element`) and one whose role,
    /// name or frame changed since the table was sent (`stale_target`).
    /// Dry-run only re-reads it. Otherwise the AX action comes first; when the
    /// element has none, the command falls back to a click or typed keys at
    /// the element (the same path, and checks, as pixel commands).
    /// `axOnly` (the brain's fast safety path): never fall back to a click or
    /// typed keys at the element's centre when AX focus or press fails;
    /// refuse with `ax_focus_failed` instead, so the brain checks the line
    /// the normal way before it is sent again.
    public func executeElement(_ cmd: Command, node: AXNode, expected: ElementSnapshot, mapping: Mapping?,
                               axOnly: Bool = false) -> ExecOutcome {
        injected.begin()
        defer { injected.end() }
        let selection = selectedAll
        selectedAll = nil
        func fail(_ why: String, _ detail: String? = nil) -> ExecOutcome {
            ExecOutcome(ok: false, error: why, via: "none", observed: detail.map { ["detail": $0] } ?? [:])
        }
        if mode == .guide && !cmd.isGuideSafe { return fail(Self.guideRefusal) }
        // On an AI's own desktop it works in whatever stands there. Without a target app, the thing's own program is the one it is in.
        let pid: pid_t
        if let there = desktop?() {
            guard let found = there.first(where: { $0.pid == node.pid })?.pid else { return fail("no_target_app") }
            pid = found
        } else if targetApp != nil {
            guard meansWhatWasShown(cmd, mapping) else { return fail(Self.copyGone) }
            guard let found = copies().first(where: { $0 == expected.pid }) ?? copies().first else { return fail("no_target_app") }
            pid = found
        } else {
            pid = expected.pid
        }
        guard expected.pid == pid, node.pid == pid else { return fail("off_target_element") }
        // Showing the person something in xDive presses nothing.
        if !cmd.isShow || isClosed(pid), let why = refusal(pid, role: expected.role) { return fail(why) }
        if !cmd.isShow, expected.role == "AXMenuItem", let why = dockMenuRefusal(for: Self.dockMenuAppURL(node)) ?? (isInItsDockMenu(node) ? refusal(ownPID, role: "AXMenuItem") : nil) { return fail(why) }
        let now = lookAt(node)
        if let why = ElementCheck.changed(expected, now) { return fail("stale_target", why) }
        guard let now else { return fail("stale_target", "element gone") }
        let center = now.center.map { CGPoint(x: $0.x, y: $0.y) }
        // Its window went back to the person: not this AI's to press any more.
        if desktop != nil, center.flatMap({ mapping?.toShot(Double($0.x), Double($0.y)) }) == nil { return fail("off_target_element") }
        if cmd.isShow {
            // Re-read and checked like any element line; then only shown.
            var out = ExecOutcome(ok: true, via: "overlay", postedAt: clock.now(), observed: node.summary, cursor: center)
            if now.frame.count == 4 { out.area = CGRect(x: now.frame[0], y: now.frame[1], width: now.frame[2], height: now.frame[3]) }
            return out
        }
        if case .focusElement = cmd {} else if !now.enabled { return fail("element_disabled") }
        if mode == .dryRun {
            return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(), observed: node.summary, cursor: center)
        }
        if !held.isEmpty && lastPID != pid {
            releaseAll()
            return fail("target_changed")
        }
        lastPID = pid
        // Asked before the press: that can close the window.
        let aims = mode == .background && desktop == nil, its = aims ? windowOf(node) : nil
        if aims && its?.isInView != true { delivered = nil }
        if aims {
            remember(nil)
            aimed = its?.window
        }
        defer { aimed = nil }
        let result = performElement(cmd, node: node, mapping: mapping, axOnly: axOnly, selection: selection, center: center, its: its)
        if aims, result.ok { remember(its?.window) }
        return result
    }

    private func performElement(_ cmd: Command, node: AXNode, mapping: Mapping?, axOnly: Bool, selection: SelectedAll?,
                                center: CGPoint?, its: (window: BackgroundWindow, isInView: Bool)?) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none") }
        let pid = node.pid, aims = mode == .background && desktop == nil
        if cmd.point != nil {
            guard aims, its != nil else { return fail("window_unknown") }
            return execute(cmd, mapping: mapping)
        }
        var away: [String: String] = [:]
        if case .pressElement = cmd, its?.isInView == false {
            away = ["away": "true", "app": appName(pid), "window": node.node(kAXWindowAttribute)?.title].compactMapValues { $0 }
        }
        // A press by name doesn't touch what the app listens to, so it never waits for the person.
        var axError: AXError?
        if case .pressElement = cmd {
            if aims, let row = Self.dialogRow(node) {
                guard Self.selectRow(set: { row.set(kAXSelectedAttribute, kCFBooleanTrue) },
                                     selected: { row.attr(kAXSelectedAttribute) as? Bool == true })
                else { return fail("press_unsure") }
                return ExecOutcome(ok: true, via: "ax-select", postedAt: clock.now(), observed: away, cursor: center)
            }
            axError = press(node)
            if axError == .success {
                return ExecOutcome(ok: true, via: "ax-press", postedAt: clock.now(), observed: node.summary.merging(away) { $1 }, cursor: center)
            }
            if axError == .cannotComplete {  // it may have pressed: a click could press twice
                var out = fail("press_unsure")
                out.axError = axError
                return out
            }
        }
        let giveBack: () -> Void
        switch takeKeys(pid, at: center, toType: { if case .pressElement = cmd { false } else { true } }()) {
        case .theirs(let why): return fail(why)
        case .ours(let back): giveBack = back
        }
        defer { giveBack() }
        let app = AXNode.application(pid: pid)
        let t = clock.now()
        // It names the thing, so it works in the window that is in.
        typedIn = desktop == nil ? node.node(kAXWindowAttribute).map { ($0.title, .zero, CFHash($0.element)) } : nil
        if let typedIn { works(in: typedIn, of: pid) }

        // A yes is not enough: what is typed goes to the cursor, and that may still stand in another window.
        func focus() -> Bool {
            guard node.set(kAXFocusedAttribute, kCFBooleanTrue) else { return false }
            for _ in 0..<5 {
                if hasTheCursor(node, pid) {
                    lastFocused = node
                    return true
                }
                usleep(10_000)
            }
            return false
        }
        // The pixel path at the element's centre, for elements without the AX action.
        func atCenter(_ c: Command) -> ExecOutcome {
            if axOnly { return Self.axFocusFailed }
            if aims {  // the click goes to its window, whatever lies over it
                guard let its, center.map(its.window.bounds.contains) ?? true else { return fail("window_unknown") }
            } else if targetApp == nil, let p = center, Apps.pidAt(p, excluding: [ownPID]) != pid {
                return fail("covered")  // the click would go to the window in front of it
            }
            guard let p = center, let m = mapping, let shot = m.toShot(Double(p.x), Double(p.y)) else {
                return fail("no_frame_mapping")
            }
            switch c {
            case .click: return execute(.click(x: shot.x, y: shot.y, button: .left, count: 1), mapping: m)
            default: return execute(c, mapping: m)
            }
        }

        switch cmd {
        case .pressElement:
            if let via = Self.clickField(node, focus: focus) { return ExecOutcome(ok: true, via: via, postedAt: t, observed: node.summary.merging(away) { $1 }, cursor: center) }
            var out = atCenter(.click(x: 0, y: 0, button: .left, count: 1))
            if out.ok { out.observed.merge(away) { $1 } }
            out.axError = axError
            return out
        case .focusElement:
            if focus() { return ExecOutcome(ok: true, via: "ax-focus", postedAt: t, observed: node.summary, cursor: center) }
            guard node.isText else { return fail("takes_no_keys") }  // a click would press it, and nobody was asked about that
            return atCenter(.click(x: 0, y: 0, button: .left, count: 1))
        case .typeElement(_, let text):
            if let selection {
                if let look = needsALook(.type(text: text), pid) {
                    selectedAll = selection
                    return look
                }
                var out = replaceSelection(selection, text: text, pid: pid, requested: node, planned: [])
                if out.ok { out.cursor = center }
                return out
            }
            var out = typeIntoElement(text, isField: node.isText, pid: pid, mapping: mapping, focus: focus, axOnly: axOnly,
                                      axInsert: { self.axType(text, app: app, window: self.typedIn?.id, planned: []) },
                                      clickCenter: { atCenter(.click(x: 0, y: 0, button: .left, count: 1)) })
            if out.ok { out.cursor = center }
            return out
        default:
            return fail("bad_command: not an element command")
        }
    }

    /// `type #N`: focus the field (or click it), insert the text through AX,
    /// else fall back to key events. In drive mode key events go to the
    /// system, that is to the frontmost app, and AX focus does not bring the
    /// target forward, so the fallback runs only while the target is
    /// frontmost: if it is not, the element's centre is clicked (the pixel
    /// path, with its window checks) and the target must then be frontmost,
    /// otherwise nothing is typed (`off_target_element`). Background mode
    /// posts keys to the target's pid, so it needs no such check.
    /// `axOnly`: no click at the centre; a field that refuses AX focus, or a
    /// drive-mode target that is not frontmost, refuses with `ax_focus_failed`.
    /// Only a field is clicked: a click would press anything else, and nobody was asked about that.
    static let axFocusFailed = ExecOutcome(ok: false, error: "ax_focus_failed", via: "none",
                                           observed: ["detail": "the field refused AX focus; nothing was clicked or typed"])

    func typeIntoElement(_ text: String, isField: Bool, pid: pid_t, mapping: Mapping?, focus: () -> Bool, axOnly: Bool = false,
                         axInsert: () -> ExecOutcome?, clickCenter: () -> ExecOutcome) -> ExecOutcome {
        var clicked = false
        func click() -> ExecOutcome { isField ? clickCenter() : ExecOutcome(ok: false, error: "takes_no_keys", via: "none") }
        if !focus() {
            if axOnly { return Self.axFocusFailed }
            let c = click()
            guard c.ok else { return c }
            clicked = true
        }
        if let out = axInsert() { return out }
        if mode == .drive && frontmostPID() != pid {
            if !clicked {
                if axOnly { return Self.axFocusFailed }
                let c = click()
                guard c.ok else { return c }
            }
            guard waitFrontmost(pid) else {
                return ExecOutcome(ok: false, error: "off_target_element", via: "none",
                                   observed: ["detail": "target app is not frontmost; keys would reach another app"])
            }
        }
        let prevPreferAX = preferAX
        preferAX = false
        defer { preferAX = prevPreferAX }
        return execute(.type(text: text), mapping: mapping)  // keys to the focused field
    }

    func waitFrontmost(_ pid: pid_t) -> Bool {
        let deadline = Date().addingTimeInterval(frontmostWait)
        while true {
            if frontmostPID() == pid { return true }
            if !(Date() < deadline) { return false }  // `<` only: see #1167
            usleep(20_000)
        }
    }

    // MARK: - Stop

    /// Release every held key and button. Returns the names released
    /// (for `computer.input.nack.released`).
    @discardableResult
    public func releaseAll() -> [String] {
        selectedAll = nil
        let names = held.names
        guard !names.isEmpty else { return [] }
        // Esc twice, a takeover, a closed connection or a crash: the button
        // goes back to where it went down before it is let go.
        let evs = EventPlanner.releaseAll(&held, at: pressedAt.map { (x: Double($0.x), y: Double($0.y)) })
        pressedAt = nil
        switch mode {
        case .dryRun, .guide: break
        case .drive:
            // Private Drive posted keys to the shared app: release them there.
            let keys: PostTarget = keyPID.map { .process($0) } ?? .system
            for e in evs { try? poster.post(e, to: Self.isKey(e) ? keys : .system) }
        case .background:
            if let pid = lastPID { for e in evs { try? poster.post(e, to: .process(pid)) } }
        }
        return names
    }
}
