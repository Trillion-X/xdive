import AppKit
import ApplicationServices
import XdiveCore

/// Generic Accessibility window focuser using `NSRunningApplication` + `AXNode` (`AX.swift`).
/// Resolves exclusively from caller-supplied `bundleIDs` and `titleCandidates` (zero hardcoded app names).
public enum WindowFocusRouter {
    /// Selects the highest-priority window index whose title contains one of `titleCandidates`
    /// (case-insensitive). Returns `0` when `titleCandidates` is empty and at least one window exists.
    public static func matchingWindowIndex(windowTitles: [String], titleCandidates: [String]) -> Int? {
        guard !windowTitles.isEmpty else { return nil }
        let needles = titleCandidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !needles.isEmpty else { return 0 }
        let lowered = windowTitles.map { $0.lowercased() }
        for needle in needles {
            if let idx = lowered.firstIndex(where: { !$0.isEmpty && $0.contains(needle) }) {
                return idx
            }
        }
        return nil
    }

    /// Raises and focuses the first matching window across running applications matching `bundleIDs`.
    /// Returns `true` when a matching window was found and raised/activated, `false` otherwise.
    @discardableResult
    public static func focus(bundleIDs: [String], titleCandidates: [String]) -> Bool {
        let bundles = bundleIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !bundles.isEmpty else { return false }

        for bundleID in bundles {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { !$0.isTerminated }
            for app in apps {
                let windows = AXNode.application(pid: app.processIdentifier).allWindows
                guard let idx = matchingWindowIndex(
                    windowTitles: windows.map(\.title),
                    titleCandidates: titleCandidates
                ) else { continue }

                let window = windows[idx]
                let raised = window.perform(kAXRaiseAction)
                let setMain = window.set(kAXMainAttribute, kCFBooleanTrue)
                let activated = app.activate(options: [.activateAllWindows])
                if raised || setMain || activated {
                    return true
                }
            }
        }
        return false
    }

    @discardableResult
    public static func focus(hint: WindowFocusHint) -> Bool {
        focus(bundleIDs: hint.bundleIDs, titleCandidates: hint.titleContainsAny)
    }
}
