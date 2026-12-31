import Foundation
import ScreenCaptureKit
import XdiveCore

/// What the owner keeps out of a whole-screen share. Apps are remembered by bundle id; single windows last for this share.
public struct ScreenKeepOutInputs: Equatable, Sendable {
    public var bundleIDs: Set<String>
    public var windowIDs: Set<UInt32>
    /// Password managers stay out by themselves. These the owner wants in the picture all the same.
    public var shownManagers: Set<String>

    public init(bundleIDs: Set<String> = [], windowIDs: Set<UInt32> = [], shownManagers: Set<String> = []) {
        self.bundleIDs = bundleIDs
        self.windowIDs = windowIDs
        self.shownManagers = shownManagers
    }

    /// The owner keeps nothing out.
    public var isEmpty: Bool { bundleIDs.isEmpty && windowIDs.isEmpty }
}

/// An app process as the screen sees it. `bundleID` is nil for an app that has none; it can then be kept out only window by window.
public struct ScreenKeepOutApp: Equatable, Sendable {
    public var processID: Int32
    public var bundleID: String?
    public var name: String

    public init(processID: Int32, bundleID: String?, name: String) {
        self.processID = processID
        self.bundleID = bundleID
        self.name = name
    }
}

/// A window as the screen sees it, with the process that owns it.
public struct ScreenKeepOutWindow: Equatable, Sendable {
    public var windowID: UInt32
    public var processID: Int32
    public var title: String

    public init(windowID: UInt32, processID: Int32, title: String) {
        self.windowID = windowID
        self.processID = processID
        self.title = title
    }
}

/// The capture filter's two lists, when something is kept out: the processes the picture MAY show (an including filter),
/// and the windows of those processes that stay out.
public struct ScreenKeepOutPicture: Equatable, Sendable {
    public var shownProcessIDs: [Int32]
    public var leftOutWindowIDs: [UInt32]

    public init(shownProcessIDs: [Int32], leftOutWindowIDs: [UInt32]) {
        self.shownProcessIDs = shownProcessIDs
        self.leftOutWindowIDs = leftOutWindowIDs
    }
}

/// One open app and its windows, as the keep-out list shows them.
public struct ScreenKeepOutAppRow: Equatable, Sendable, Identifiable {
    public var id: String { bundleID ?? "process-\(processID)" }
    public var bundleID: String?
    public var processID: Int32
    public var name: String
    public var windows: [ScreenKeepOutWindowRow]
    /// It keeps the owner's passwords, so it stays out unless they want it shown.
    public var isPasswordManager: Bool

    public init(bundleID: String?, processID: Int32, name: String, windows: [ScreenKeepOutWindowRow], isPasswordManager: Bool = false) {
        self.bundleID = bundleID
        self.processID = processID
        self.name = name
        self.windows = windows
        self.isPasswordManager = isPasswordManager
    }
}

public struct ScreenKeepOutWindowRow: Equatable, Sendable, Identifiable {
    public var id: UInt32 { windowID }
    public var windowID: UInt32
    public var title: String

    public init(windowID: UInt32, title: String) {
        self.windowID = windowID
        self.title = title
    }
}

public enum ScreenKeepOut {
    /// What may be shown: governed generically by `keptOut` and `WindowPolicyStore` (zero hardcoded xDive-only exclusion).
    public static func picture(
        apps: [ScreenKeepOutApp],
        windows: [ScreenKeepOutWindow],
        keptOut: ScreenKeepOutInputs,
        ownProcessID: Int32,
        policy: WindowPolicyStore = .shared,
        actorScope: String = "share",
        excludeOwnProcess: Bool = false
    ) -> ScreenKeepOutPicture {
        let shown = apps.filter { app in
            if excludeOwnProcess && app.processID == ownProcessID { return false }
            if let bundleID = app.bundleID, keptOut.bundleIDs.contains(bundleID) { return false }
            let target = WindowPolicyTarget.forApp(bundleID: app.bundleID, appName: app.name)
            let decision = policy.evaluate(target: target, actorScope: actorScope)
            if decision.see == .hide {
                if decision.ruleID == "password-managers", let bid = app.bundleID, keptOut.shownManagers.contains(bid) {
                    return true
                }
                return false
            }
            return true
        }
        let shownIDs = Set(shown.map(\.processID))
        let shownByPID = Dictionary(shown.map { ($0.processID, $0) }, uniquingKeysWith: { first, _ in first })
        let shownProcesses = shownIDs.sorted()
        let leftOut = windows
            .filter { w in
                guard shownIDs.contains(w.processID) else { return false }
                if keptOut.windowIDs.contains(w.windowID) { return true }
                let owner = shownByPID[w.processID]
                let target = WindowPolicyTarget.forApp(bundleID: owner?.bundleID, appName: owner?.name, windowTitle: w.title, windowID: UInt64(w.windowID))
                return policy.evaluate(target: target, actorScope: actorScope).see == .hide
            }
            .map(\.windowID)
            .sorted()
        return ScreenKeepOutPicture(shownProcessIDs: shownProcesses, leftOutWindowIDs: leftOut)
    }
}

/// The open apps and windows as the screen reports them, before they are grouped into rows.
public struct ScreenKeepOutSnapshot: Equatable, Sendable {
    public var apps: [ScreenKeepOutApp]
    public var windows: [ScreenKeepOutWindow]

    public init(apps: [ScreenKeepOutApp], windows: [ScreenKeepOutWindow]) {
        self.apps = apps
        self.windows = windows
    }
}

extension ScreenKeepOut {
    /// One row per bundle id, with every process of that app and all their windows (including xDive itself — no special cases).
    public static func rows(
        _ snapshot: ScreenKeepOutSnapshot, ownProcessID: Int32, remembered: [String: String],
        isPasswordManager: (String) -> Bool = { PasswordManagers.isOne(id: $0) }
    ) -> [ScreenKeepOutAppRow] {
        var groups: [String: (bundleID: String?, name: String, pids: Set<Int32>)] = [:]
        var order: [String] = []
        for app in snapshot.apps {
            let key = app.bundleID.map { "bundle:\($0)" } ?? "process:\(app.processID)"
            if groups[key] == nil {
                groups[key] = (app.bundleID, app.name, [])
                order.append(key)
            }
            groups[key]?.pids.insert(app.processID)
        }
        var rows: [ScreenKeepOutAppRow] = []
        for key in order {
            guard let group = groups[key] else { continue }
            let windows = snapshot.windows
                .filter { group.pids.contains($0.processID) }
                .map { ScreenKeepOutWindowRow(windowID: $0.windowID, title: $0.title) }
                .sorted { $0.windowID < $1.windowID }
            // An app with no bundle id and no window has nothing to switch.
            if group.bundleID == nil && windows.isEmpty { continue }
            rows.append(ScreenKeepOutAppRow(
                bundleID: group.bundleID, processID: group.pids.min() ?? 0, name: group.name, windows: windows,
                isPasswordManager: group.bundleID.map(isPasswordManager) ?? false
            ))
        }
        let open = Set(rows.compactMap(\.bundleID))
        for (bundleID, name) in remembered where !open.contains(bundleID) {
            rows.append(ScreenKeepOutAppRow(bundleID: bundleID, processID: 0, name: name, windows: [], isPasswordManager: isPasswordManager(bundleID)))
        }
        return rows.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

/// Applies the owner's keep-out choice to the running share, one application at a time. A choice that arrives while one
/// is running is kept and applied as soon as that one finishes, so an older choice is never the last one applied.
@MainActor
public final class ScreenKeepOutApplier {
    private let apply: (ScreenKeepOutInputs) async -> String?
    private let onFailure: (String) -> Void
    private var wanted: ScreenKeepOutInputs?
    private var running = false

    /// `apply` returns nil when the choice is in, or why it is not; a failure is reported once through `onFailure`.
    public init(apply: @escaping (ScreenKeepOutInputs) async -> String?, onFailure: @escaping (String) -> Void) {
        self.apply = apply
        self.onFailure = onFailure
    }

    /// Asks for `inputs` to be applied. Returns at once when another application is running: that one applies it next.
    public func request(_ inputs: ScreenKeepOutInputs) async {
        wanted = inputs
        guard !running else { return }
        running = true
        defer { running = false }
        while let next = wanted {
            wanted = nil
            if let why = await apply(next) {
                wanted = nil
                onFailure(why)
                return
            }
        }
    }
}

/// What a whole-screen share shows: its filter, a key that says so (an update that changes nothing is not sent to the
/// stream), and the windows that are not in it.
struct ShareFilter: @unchecked Sendable {
    var filter: SCContentFilter
    var key: String
    var protectedOwnWindows: Set<CGWindowID> = []
    var isLeftOut: (SecureFieldMask.Window) -> Bool
}

/// The filter a whole-screen share runs with now, and since when. A picture captured before that is from an older filter
/// and is dropped.
final class ShareFilterState: @unchecked Sendable {
    private let lock = NSLock()
    private var now: ShareFilter, choice: ScreenKeepOutInputs
    /// On the computer's own clock, in nanoseconds.
    private var since: UInt64 = 0
    private var isFollowing = false
    private var turn: Task<String?, Never>?
    /// Only on the queue of the pictures. Respects explicit `WindowPolicyStore` `see: allow` overrides so allowed password managers never stall capture.
    lazy var watch = ManagerWatch(isLeftOut: { [unowned self] app in
        current().isLeftOut(.init(pid: app, rect: .zero))
            || PasswordManagers.among([app], but: keptOut.shownManagers).isEmpty
            || WindowPolicyStore.shared.maySee(target: WindowPolicyTarget.forProcess(app), actorScope: "owner_ai")
    })
    /// Brings the filter up to date. Set before the first picture comes.
    var follow: @Sendable () async -> Void = {}

    init(_ filter: ShareFilter, keptOut: ScreenKeepOutInputs) { (now, choice) = (filter, keptOut) }

    func current() -> ShareFilter { lock.withLock { now } }
    /// What the owner keeps out.
    var keptOut: ScreenKeepOutInputs {
        get { lock.withLock { choice } }
        set { lock.withLock { choice = newValue } }
    }

    /// One after the other.
    func inTurn(_ change: @escaping @Sendable () async -> String?) async -> String? {
        await lock.withLock {
            let before = turn
            let its = Task {
                _ = await before?.value
                return await change()
            }
            turn = its
            return its
        }.value
    }

    /// Returns when every picture taken from then on is made with it. One that was made with the old one may still be on its way, and
    /// a little newer than now.
    func set(_ filter: ShareFilter) async {
        let soon = 0.1
        lock.withLock { (now, since) = (filter, ScreenCapturer.nanoseconds(mach_absolute_time()) + UInt64(soon * 1e9)) }
        try? await Task.sleep(for: .seconds(soon))
    }

    @Sendable func isLeftOut(_ window: SecureFieldMask.Window) -> Bool { current().isLeftOut(window) }

    /// On the queue of the pictures. Also when a password manager may be in it, that opened its first window during the share: macOS
    /// leaves out only apps that have one already. No picture goes out then until the filter has followed.
    @Sendable func isFromBefore(_ captured: UInt64) -> Bool {
        let protected = OwnWindows.screensCaptureProtection()
        guard captured >= protected.since, protectsOwnWindows(protected.ids, at: captured) else { return true }
        guard watch.mayShowOne() else { return lock.withLock { captured < since } }
        requestFollow()
        return true
    }

    func protectsOwnWindows(_ ids: Set<CGWindowID>, at captured: UInt64) -> Bool {
        let (covered, fresh) = lock.withLock { (ids.isSubset(of: now.protectedOwnWindows), captured >= since) }
        if !covered { requestFollow() }
        return covered && fresh
    }

    private func requestFollow() {
        if lock.withLock({ defer { isFollowing = true }; return !isFollowing }) {
            Task {
                await follow()
                lock.withLock { isFollowing = false }
            }
        }
    }
}

/// The remembered choice, in UserDefaults: bundle id to the app's name (so the list can say what it is).
public enum ScreenKeepOutStore {
    static let key = "shareKeepOutApps.v1"
    static let shownKey = "shareShownPasswordManagers"

    public static func load(_ defaults: UserDefaults = .standard) -> [String: String] {
        (defaults.dictionary(forKey: key) as? [String: String]) ?? [:]
    }

    public static func save(_ apps: [String: String], _ defaults: UserDefaults = .standard) {
        defaults.set(apps, forKey: key)
    }

    /// The password managers the owner wants in the picture all the same, by bundle id.
    public static func loadShownManagers(_ defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: shownKey) ?? [])
    }

    public static func saveShownManagers(_ ids: Set<String>, _ defaults: UserDefaults = .standard) {
        defaults.set(ids.sorted(), forKey: shownKey)
    }
}
