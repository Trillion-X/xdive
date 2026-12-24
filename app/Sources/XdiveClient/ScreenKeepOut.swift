import CoreMedia
import Foundation
import ScreenCaptureKit

/// What the owner keeps out of a whole-screen share. Apps are remembered by bundle id; single windows last for this share.
public struct ScreenKeepOutInputs: Equatable, Sendable {
    public var bundleIDs: Set<String>
    public var windowIDs: Set<UInt32>

    public init(bundleIDs: Set<String> = [], windowIDs: Set<UInt32> = []) {
        self.bundleIDs = bundleIDs
        self.windowIDs = windowIDs
    }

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

    public init(bundleID: String?, processID: Int32, name: String, windows: [ScreenKeepOutWindowRow]) {
        self.bundleID = bundleID
        self.processID = processID
        self.name = name
        self.windows = windows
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
    /// What may be shown. Fails safe: an app is shown only when it is in `apps` now, is not xDive, and is not kept out by
    /// bundle id. Every process with a kept-out bundle id is left out, so one app with two processes goes out whole.
    /// A window of a shown app that is kept out is left out; everything else of a shown app is shown.
    public static func picture(
        apps: [ScreenKeepOutApp],
        windows: [ScreenKeepOutWindow],
        keptOut: ScreenKeepOutInputs,
        ownProcessID: Int32
    ) -> ScreenKeepOutPicture {
        let shown = apps.filter { app in
            if app.processID == ownProcessID { return false }
            if let bundleID = app.bundleID, keptOut.bundleIDs.contains(bundleID) { return false }
            return true
        }
        let shownIDs = Set(shown.map(\.processID))
        let shownProcesses = shownIDs.sorted()
        let leftOut = windows
            .filter { shownIDs.contains($0.processID) && keptOut.windowIDs.contains($0.windowID) }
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
    /// One row per bundle id, with every process of that app and all their windows. An app with no bundle id is one row
    /// per process (it can only be kept out window by window). Remembered apps that are not open are listed too, by their
    /// saved name. xDive's own process is never listed.
    public static func rows(
        _ snapshot: ScreenKeepOutSnapshot, ownProcessID: Int32, remembered: [String: String]
    ) -> [ScreenKeepOutAppRow] {
        var groups: [String: (bundleID: String?, name: String, pids: Set<Int32>)] = [:]
        var order: [String] = []
        for app in snapshot.apps where app.processID != ownProcessID {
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
                bundleID: group.bundleID, processID: group.pids.min() ?? 0, name: group.name, windows: windows
            ))
        }
        let open = Set(rows.compactMap(\.bundleID))
        for (bundleID, name) in remembered where !open.contains(bundleID) {
            rows.append(ScreenKeepOutAppRow(bundleID: bundleID, processID: 0, name: name, windows: []))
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

/// The filter a whole-screen share runs with now, a key that says what it shows (so an update that changes nothing is
/// not sent to the stream), and since when. A picture captured before that is from an older filter and is dropped.
final class ShareFilterState: @unchecked Sendable {
    private let lock = NSLock()
    private var filter: SCContentFilter
    private var key: String
    private var since = CMTime.negativeInfinity

    init(filter: SCContentFilter, key: String) {
        self.filter = filter
        self.key = key
    }

    func current() -> (filter: SCContentFilter, key: String) {
        lock.withLock { (filter, key) }
    }

    func set(_ newFilter: SCContentFilter, key newKey: String) {
        lock.withLock { (filter, key, since) = (newFilter, newKey, CMClockGetTime(CMClockGetHostTimeClock())) }
    }

    func isFromBefore(_ captured: CMTime) -> Bool {
        lock.withLock { captured < since }
    }
}

/// The remembered choice, in UserDefaults: bundle id to the app's name (so the list can say what it is).
public enum ScreenKeepOutStore {
    static let key = "shareKeepOutApps.v1"

    public static func load(_ defaults: UserDefaults = .standard) -> [String: String] {
        (defaults.dictionary(forKey: key) as? [String: String]) ?? [:]
    }

    public static func save(_ apps: [String: String], _ defaults: UserDefaults = .standard) {
        defaults.set(apps, forKey: key)
    }
}
