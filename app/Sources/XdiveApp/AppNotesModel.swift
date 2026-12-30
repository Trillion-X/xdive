import Foundation
import XdiveClient
import XdiveCore

/// Settings > "What AIs see and know"'s notes for one app, kept by xdive-service (`/api/app-notes`).
@MainActor
final class AppNotesModel: ObservableObject {
    static let unreachable = AppState.noService

    @Published private(set) var answer = AppNotes.Answer(ok: true, error: nil, app: nil, apps: [:], enabled: true)
    @Published private(set) var error: String?
    @Published private(set) var working = false
    private let send: (URLRequest) async throws -> Data

    init(send: @escaping (URLRequest) async throws -> Data = { try await URLSession.shared.data(for: $0).0 }) {
        self.send = send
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
        var request = URLRequest(url: ScreenLayerHostController.serviceURL().appendingPathComponent("api/app-notes"))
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
