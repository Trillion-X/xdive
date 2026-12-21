import AppKit
import XdiveClient
import XdiveCore

/// Settings > Privacy's per-app notes.
/// Embedded Python was removed when xdive moved to pure-Rust `xdive-daemon`.
/// This checks the live `xdive-daemon` binary honestly instead of reporting a stale
/// `"xdive-daemon" not found` error when the native daemon is actually installed.
final class AppNotesModel: ObservableObject {
    static let unsupportedInNativeDaemonMessage =
        "Per-app notes aren't supported in xdive-daemon yet."
    static let daemonMissingMessage =
        "Could not find xdive-daemon. Reinstall xdive or build crates/xdive-daemon."

    @Published private(set) var answer = AppNotes.Answer(ok: true, error: nil, app: nil, apps: [:], enabled: true)
    @Published private(set) var error: String?
    @Published private(set) var working = false
    @Published private(set) var isAvailable = false
    /// The running apps' names, as macOS reports them (localized).
    @Published private(set) var choices: [String] = []
    private let work = DispatchQueue(label: "ai.xdive.app-notes")
    private let appPath: String
    private let fileExists: (String) -> Bool

    init(
        appPath: String = Bundle.main.bundleURL.path,
        fileExists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) {
        self.appPath = appPath
        self.fileExists = fileExists
    }

    func refreshChoices() {
        let running = NSWorkspace.shared.runningApplications.map {
            (name: $0.localizedName, regular: $0.activationPolicy == .regular)
        }
        choices = AppNotes.choices(running: running, own: NSRunningApplication.current.localizedName)
    }

    func refresh() { run(AppNotes.listArguments) }
    func add(app: String, note: String, done: @escaping (Bool) -> Void = { _ in }) {
        run(AppNotes.addArguments(app: app, note: note), done: done)
    }
    func remove(app: String) { run(AppNotes.removeArguments(app: app)) }

    static func resolveAvailabilityMessage(
        bundlePath: String,
        install: BrainLaunch.Install? = BrainProcess.readInstall(),
        exists: (String) -> Bool
    ) -> (available: Bool, message: String) {
        let candidates = BrainLaunch.rustDaemonCandidates(install: install, bundlePath: bundlePath)
        if candidates.contains(where: exists) {
            return (false, unsupportedInNativeDaemonMessage)
        }
        return (false, daemonMissingMessage)
    }

    private func run(_ arguments: [String], done: @escaping (Bool) -> Void = { _ in }) {
        _ = arguments
        guard !working else { return }
        let check = Self.resolveAvailabilityMessage(bundlePath: appPath, exists: fileExists)
        isAvailable = check.available
        error = check.message
        done(false)
    }
}
