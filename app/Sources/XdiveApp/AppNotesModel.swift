import AppKit
import XdiveClient
import XdiveCore

/// Settings > Privacy's notes for one app, kept by xdive-daemon (`/api/app-notes`).
@MainActor
final class AppNotesModel: ObservableObject {
    static let unreachable = "xdive isn't running in the background. Quit and reopen it, then try again."

    @Published private(set) var answer = AppNotes.Answer(ok: true, error: nil, app: nil, apps: [:], enabled: true)
    @Published private(set) var error: String?
    @Published private(set) var working = false
    /// The running apps' names, as macOS reports them (localized).
    @Published private(set) var choices: [String] = []
    private let send: (URLRequest) async throws -> Data

    init(send: @escaping (URLRequest) async throws -> Data = { try await URLSession.shared.data(for: $0).0 }) {
        self.send = send
    }

    func refreshChoices() {
        let running = NSWorkspace.shared.runningApplications.map {
            (name: $0.localizedName, regular: $0.activationPolicy == .regular)
        }
        choices = AppNotes.choices(running: running, own: NSRunningApplication.current.localizedName)
    }

    func refresh() { Task { await run("GET") } }
    func add(app: String, note: String, done: @escaping (Bool) -> Void = { _ in }) {
        Task { done(await run("POST", ["app": app, "note": note])) }
    }
    func remove(app: String) { Task { await run("DELETE", ["app": app]) } }

    @discardableResult
    func run(_ method: String, _ body: [String: String]? = nil) async -> Bool {
        guard !working else { return false }
        working = true
        defer { working = false }
        var request = URLRequest(url: ScreenLayerHostController.daemonURL().appendingPathComponent("api/app-notes"))
        request.httpMethod = method
        request.timeoutInterval = 3
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? body.map(JSONEncoder().encode)
        guard let data = try? await send(request),
              let next = try? JSONDecoder().decode(AppNotes.Answer.self, from: data) else {
            error = Self.unreachable
            return false
        }
        error = next.error
        if next.ok { answer = next }
        return next.ok
    }
}
