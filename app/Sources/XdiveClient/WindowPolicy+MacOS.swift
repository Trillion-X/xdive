import AppKit
import Foundation
import XdiveCore

/// Single canonical bridge from macOS process/app/window metadata to `WindowPolicyTarget`
/// so Executor, Capture, ScreenKeepOut, HostControlDoor, RoomVideoSender, and SurfacePlaces
/// all evaluate ONE generic DATA-driven policy (`~/.xdive/window-policy.json`).
public extension WindowPolicyTarget {
    static func forProcess(
        _ pid: pid_t,
        appName: String? = nil,
        windowTitle: String? = nil,
        windowID: UInt64? = nil,
        ownPID: pid_t = getpid(),
        isPasswordManager: ((pid_t) -> Bool)? = nil
    ) -> WindowPolicyTarget {
        let app = NSRunningApplication(processIdentifier: pid)
        let bundleID = app?.bundleIdentifier ?? (pid == ownPID ? (Bundle.main.bundleIdentifier ?? "ai.xdive.app") : nil)
        let resolvedAppName = app?.localizedName ?? (appName?.isEmpty == false ? appName : nil) ?? (pid == ownPID ? "xDive" : nil)
        let checkPM = isPasswordManager ?? { !PasswordManagers.among([$0]).isEmpty }
        var categories: [String] = []
        if checkPM(pid) {
            categories.append("password_managers")
        }
        return WindowPolicyTarget(
            bundleID: bundleID,
            app: resolvedAppName,
            windowTitle: windowTitle,
            windowID: windowID,
            categories: categories
        )
    }

    static func forApp(
        bundleID: String?,
        appName: String?,
        windowTitle: String? = nil,
        windowID: UInt64? = nil,
        isPasswordManager: Bool? = nil
    ) -> WindowPolicyTarget {
        let pm = isPasswordManager ?? (bundleID.map { PasswordManagers.isOne(id: $0) } ?? false)
        return WindowPolicyTarget(
            bundleID: bundleID,
            app: appName,
            windowTitle: windowTitle,
            windowID: windowID,
            categories: pm ? ["password_managers"] : []
        )
    }
}
