import AppKit
import Foundation

/// The apps that keep a person's passwords. They stay out of every share by themselves, unless the person wants one shown.
public enum PasswordManagers {
    /// Which of these running apps are such ones, but for those `shown`.
    static func among(_ apps: [pid_t], but shown: Set<String> = [], app: (pid_t) -> (id: String?, at: URL?) = known) -> Set<pid_t> {
        Set(apps.filter { pid in
            let (id, at) = app(pid)
            return isOne(id: id, at: at) && !(id.map(shown.contains) ?? false)
        })
    }

    /// Every one that runs now.
    static func running(but shown: Set<String> = []) -> Set<pid_t> {
        among(NSWorkspace.shared.runningApplications.map(\.processIdentifier), but: shown)
    }

    private static func known(_ pid: pid_t) -> (id: String?, at: URL?) {
        let app = NSRunningApplication(processIdentifier: pid)
        return (app?.bundleIdentifier, app?.bundleURL)
    }

    public static func isOne(id: String) -> Bool { isOne(id: id, at: NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)) }

    /// An app tells macOS that it fills in passwords for other apps, with a part made for that. A browser may do so too, and
    /// is no such app for it.
    static func isOne(id: String?, at app: URL?) -> Bool {
        if let id, others.contains(id) { return true }
        guard let app else { return false }
        if let known = lock.withLock({ seen[app] }) { return known }
        let its = fillsInPasswords(app) && !SecureFieldMask.isBrowser(app)
        lock.withLock { seen[app] = its }
        return its
    }

    /// Those that don't tell macOS: its own two, and those that fill in passwords only through a browser.
    private static let others: Set = [
        "com.apple.Passwords", "com.apple.keychainaccess", "org.keepassxc.keepassxc", "com.hicknhacksoftware.MacPass", "in.sinew.Enpass-Desktop",
        "com.nordsec.nordpass", "com.dashlane.dashlanephonefinal", "com.lastpass.LastPass", "com.siber.gsync", "me.proton.pass.electron",
        "com.callpod.keepermac.lite", "com.bitwarden.desktop", "com.1password.1password", "com.agilebits.onepassword7",
    ]

    private static func fillsInPasswords(_ app: URL) -> Bool {
        let parts = app.appendingPathComponent("Contents/PlugIns")
        return (try? FileManager.default.contentsOfDirectory(at: parts, includingPropertiesForKeys: nil))?.contains { part in
            let its = Bundle(url: part)?.infoDictionary?["NSExtension"] as? [String: Any]
            return its?["NSExtensionPointIdentifier"] as? String == "com.apple.authentication-services-credential-provider-ui"
        } ?? false
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: [URL: Bool] = [:]
}
