import AppKit
import Foundation

/// The apps that keep a person's passwords. They stay out of every shared screen by themselves (ManagerWatch), unless the person wants one shown.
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
        if let app = NSRunningApplication(processIdentifier: pid), let id = app.bundleIdentifier { return (id, app.bundleURL) }
        // macOS doesn't know it yet: it has only just started.
        var at = SecureFieldMask.processPath(pid).map { URL(fileURLWithPath: $0) }
        while let its = at, its.pathExtension != "app" { at = its.path == "/" ? nil : its.deletingLastPathComponent() }
        return (at.flatMap { Bundle(url: $0)?.bundleIdentifier }, at)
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

/// The ones that are open now, by name, so that an AI that asks for one hears why it doesn't get it. Only on the main thread.
final class OpenManagers {
    static let shared = OpenManagers()
    private(set) var names: [String] = []
    private var watch: [NSObjectProtocol] = []

    private init() {
        look()
        watch = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification].map { name in
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.look() }
        }
    }

    private func look() {
        names = PasswordManagers.running().compactMap(NSRunningApplication.init(processIdentifier:)).flatMap { [$0.localizedName, $0.bundleIdentifier].compactMap { $0 } }.sorted()
    }
}

/// Looks out for password managers while a screen is shared. macOS leaves an app out of the pictures only when it has a window already.
/// So when one opens its first window during a share, it is in them until the filter follows. None of these may go out.
///
/// Used by one thread at a time.
final class ManagerWatch {
    private let windows: () -> [CGWindowID]?
    private let owner: (CGWindowID) -> pid_t?
    private let isOne: (pid_t) -> Bool
    private let isLeftOut: (pid_t) -> Bool
    /// All windows there were the last time, and the managers' ones among them.
    private var known: [CGWindowID] = []
    private var its: [CGWindowID: pid_t] = [:]

    /// `isLeftOut`: the pictures are made without this app.
    init(windows: @escaping () -> [CGWindowID]? = ManagerWatch.allWindows, owner: @escaping (CGWindowID) -> pid_t? = ManagerWatch.owner,
         isOne: @escaping (pid_t) -> Bool = { !PasswordManagers.among([$0]).isEmpty }, isLeftOut: @escaping (pid_t) -> Bool) {
        (self.windows, self.owner, self.isOne, self.isLeftOut) = (windows, owner, isOne, isLeftOut)
    }

    /// Whether a picture that was taken until now may show one. It costs next to nothing as long as no window opens anywhere.
    func mayShowOne() -> Bool {
        guard let all = windows() else { return true }
        if all != known {
            let before = Set(known), now = Set(all)
            its = its.filter { now.contains($0.key) }
            known = all.filter { id in
                if before.contains(id) { return true }
                guard let app = owner(id) else { return false }  // it is gone again, or will be asked about once more
                if isOne(app) { its[id] = app }
                return true
            }
        }
        return its.values.contains { !isLeftOut($0) }
    }

    // MARK: The window server

    /// The numbers of all windows there are, also of those that aren't on the screen. Swift doesn't know this one by its name.
    static func allWindows() -> [CGWindowID]? {
        guard let list = numbers?(CGWindowListOption.optionAll.rawValue, kCGNullWindowID)?.takeRetainedValue() else { return nil }
        let count = CFArrayGetCount(list)
        return [CGWindowID](unsafeUninitializedCapacity: count) { all, n in
            for i in 0..<count { all[i] = CGWindowID(truncatingIfNeeded: UInt(bitPattern: CFArrayGetValueAtIndex(list, i))) }
            n = count
        }
    }

    private static let numbers: (@convention(c) (UInt32, CGWindowID) -> Unmanaged<CFArray>?)? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreate").map {
        unsafeBitCast($0, to: (@convention(c) (UInt32, CGWindowID) -> Unmanaged<CFArray>?).self)
    }

    /// Whose a window is, from its first moment on, long before it is on the screen.
    static func owner(_ window: CGWindowID) -> pid_t? {
        var number = UnsafeRawPointer(bitPattern: UInt(window))
        return (CGWindowListCreateDescriptionFromArray(CFArrayCreate(nil, &number, 1, nil)) as? [[String: Any]])?.first?[kCGWindowOwnerPID as String] as? pid_t
    }
}
