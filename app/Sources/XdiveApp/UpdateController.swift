import AppKit
import ScreenLookMacChrome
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
    /// Shows a question and returns the answer; a test answers for the user.
    var ask: @MainActor (BigQuestionWords) async -> BigQuestionAnswer = { await BigQuestionWindow.ask($0) { BigQuestionThing.icon(NSApp.applicationIconImage) }.answer }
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
        Task { if phase == .available { await offer() } else { await check(.user) } }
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
        case (.available, .user): await offer()
        case (.available, .daily): state.updateNote = Self.isNew
        case (_, .daily): break
        case (.upToDate, _): _ = await ask(BigQuestionWords("You have the newest xDive.", press: "OK"))
        case (.ownBuild, _):
            let words = BigQuestionWords("This xDive was built from source.", text: "It can't tell whether the public one is newer.", press: "OK", more: "See the public one")
            if await ask(words) == .more { open(UpdateCheck.notes) }
        case (.failed(let why), _):
            if await ask(BigQuestionWords("xDive couldn't check for updates.", text: why, press: "Try again", later: "Not now")) == .press { await check(.user) }
        }
    }

    @MainActor private func answer() async -> UpdateCheck.Outcome {
        guard let request = UpdateCheck.request(commit: commit) else { return .ownBuild }
        do {
            let (body, response) = try await fetch(request)
            return UpdateCheck.outcome(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: body)
        } catch {
            return .failed("GitHub didn't answer. Is this Mac online?")
        }
    }

    private static let isNew = "There's a new xDive."

    @MainActor private func offer() async {
        state.updateNote = nil
        let words = BigQuestionWords(Self.isNew, text: "Your browser downloads it. Quit xDive, open the file and drag xDive into Applications. Your settings stay.",
                                     press: "Download", later: "Later", more: "What's new")
        switch await ask(words) {
        case .press: open(UpdateCheck.download)
        case .more: open(UpdateCheck.notes)
        case .later: break  // It stays in the menu.
        }
    }
}
