import AppKit
import XdiveClient
import XdiveCore

/// "Check for Updates..." and the opt-in daily check. It asks, tells, and offers the download.
/// Nothing runs until the user clicks or turns the daily check on, and nothing installs by itself.
final class UpdateController: NSObject {
    enum Phase: Equatable { case idle, checking, available }
    typealias Fetch = (URLRequest) async throws -> (Data, URLResponse)

    let state: AppState
    let commit: String
    private let fetch: Fetch
    private(set) var phase: Phase = .idle { didSet { changed() } }
    /// Keeps the menu item current (set by the app delegate).
    var changed: () -> Void = {}
    /// Shows a question and returns the button pressed; a test answers for the user.
    lazy var ask: @MainActor (_ title: String, _ info: String, _ buttons: [String]) -> Int = Self.alert
    var open: (URL) -> Void = { NSWorkspace.shared.open($0) }
    private var timer: Timer?

    /// The app's own folder; a dev or test run sets XDIVE_UPDATE_PROFILE
    /// so it never touches the real one.
    static var profile: URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["XDIVE_UPDATE_PROFILE"] ?? XdiveDataMove.legacyEnv("UPDATE_PROFILE", in: env), p.hasPrefix("/") {
            return URL(fileURLWithPath: p)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("xdive")
    }

    init(state: AppState, commit: String = Bundle.main.infoDictionary?["XdiveGitSHA"] as? String ?? "",
         fetch: @escaping Fetch = { try await URLSession.shared.data(for: $0) }) {
        self.state = state
        self.commit = commit
        self.fetch = fetch
        super.init()
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check(.daily) }
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            await self?.check(.daily)
        }
    }

    var menuTitle: String {
        switch phase {
        case .idle: return "Check for Updates…"
        case .checking: return "Checking for Updates…"
        case .available: return "Download the New xdive…"
        }
    }

    var menuEnabled: Bool { phase != .checking }

    @MainActor @objc func menuAction() {
        if phase == .available { offer() } else { Task { await check(.user) } }
    }

    @MainActor func check(_ trigger: UpdateCheck.Trigger) async {
        guard phase == .idle, UpdateCheck.shouldCheck(
            trigger, dailyOptIn: state.updateDaily,
            lastCheck: state.defaults.object(forKey: "updateLastCheck") as? Date) else { return }
        phase = .checking
        let outcome = await answer()
        phase = outcome == .available ? .available : .idle
        // A check that failed is not today's check: the next hour tries again.
        if case .failed = outcome {} else { state.defaults.set(Date(), forKey: "updateLastCheck") }
        switch (outcome, trigger) {
        case (.available, .user): offer()
        case (.available, .daily): state.updateNote = "A newer xdive is available."
        case (_, .daily): break
        case (.upToDate, _): _ = ask("You have the newest xdive.", "", ["OK"])
        case (.ownBuild, _):
            let info = "xdive cannot tell whether the public release is newer than it."
            if ask("This copy was built from source.", info, ["OK", "View release"]) == 1 { open(UpdateCheck.notes) }
        case (.failed(let why), _): _ = ask("xdive could not check for updates.", why, ["OK"])
        }
    }

    @MainActor private func answer() async -> UpdateCheck.Outcome {
        guard let request = UpdateCheck.request(commit: commit) else { return .ownBuild }
        do {
            let (body, response) = try await fetch(request)
            return UpdateCheck.outcome(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: body)
        } catch {
            return .failed("xdive could not reach GitHub. Check your connection and try again.")
        }
    }

    @MainActor private func offer() {
        state.updateNote = nil
        let info = "Your browser downloads it. Quit xdive, open the file and drag xdive to Applications. "
            + "Your settings stay. If macOS blocks it, go to System Settings > Privacy & Security and click Open Anyway."
        switch ask("A newer xdive is available.", info, ["Download", "Later", "What's new"]) {
        case 0: open(UpdateCheck.download)
        case 2: open(UpdateCheck.notes)
        default: break  // It stays in the menu.
        }
    }

    @MainActor private static func alert(_ title: String, _ info: String, _ buttons: [String]) -> Int {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        for b in buttons { a.addButton(withTitle: b) }
        return a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }
}
