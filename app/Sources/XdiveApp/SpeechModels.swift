import Foundation
import Network
import Combine
import XdiveClient
import XdiveCore

/// What xdive has downloaded to hear and speak with, and what is on its way. It runs the service's `speech-model` command, one
/// call after the other, and follows what that prints.
@MainActor
final class SpeechModels: ObservableObject {
    struct Coming: Equatable {
        /// A model and what its files are for: "a-model:speaking".
        let group: String
        /// How much of it is here, from 0 to 1.
        var part = 0.0
        fileprivate let id = UUID()
    }

    /// How many bytes of a group are still to come; 0 when it is here.
    @Published private(set) var toCome: [String: Int64]
    @Published private(set) var coming: Coming?
    /// The model that is being removed.
    @Published private(set) var removing: String?
    /// Why a group didn't come, or why a model is still here.
    @Published private(set) var problems: [String: String] = [:]
    /// Only the app itself fetches what nobody picked. A test never does.
    var mayFetch = false
    /// Why nobody can hear them yet, in one line: how far the download is, or what it waits for. nil: nothing is missing.
    @Published private(set) var soon: String?
    /// Tells how this Mac is on the internet, now and whenever that changes. A made-up one in tests.
    var internet: (@escaping (Internet.Way) -> Void) -> AnyObject = { Internet($0) }
    var triesAgainAfter = 15.0
    private var watch: AnyObject?
    private var way = Internet.Way.gone
    private var whole: Int64 = 0
    private var fetches = false
    /// What broke off last, and what came whole and was no good.
    private var broke: String?
    private var wrong: Set<String> = []
    private var process: Process?
    private var last: Task<Bool, Never>?
    /// The command line for `speech-model ...`; a made-up one in tests.
    var tool: ([String]) throws -> (executable: String, arguments: [String]) = {
        let c = try BrainProcess.tool($0)
        return (c.executable, c.arguments)
    }

    /// Made-up downloads, for pictures.
    init(toCome: [String: Int64] = [:], coming: Coming? = nil) {
        (self.toCome, self.coming) = (toCome, coming)
    }

    /// The voice your AIs speak with, without the model that hears you. Nil until it is known what there is.
    var voice: String? {
        if let model = Self.defaultModel, toCome[model + ":speaking"] != nil { return model + ":speaking" }
        let voices = toCome.keys.filter { $0.hasSuffix(":speaking") }
        return voices.count == 1 ? voices.first : nil
    }

    /// The models of which something is here.
    var here: [String] {
        Set(toCome.filter { $0.value == 0 }.keys.compactMap { $0.lastIndex(of: ":").map($0.prefix(upTo:)) }).map(String.init).sorted()
    }

    /// Whose files a model has, and how big what is here of it is.
    func about(_ model: String) -> (hears: String, bytes: Int64)? {
        guard let row = Self.files[model] else { return nil }
        return (row.hears, max(0, row.bytes - (toCome[model + ":hearing"] ?? toCome[model + ":speech to text"] ?? 0) - (toCome[model + ":speaking"] ?? 0)))
    }

    private static let files: [String: (hears: String, bytes: Int64, speaks: String?)] = {
        let list = XdiveDataRegistry.discoverJSON(relativePath: "tools/talk-to-my-ais-by-voice/read-data/voice-model-files.json")
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        return (list?["models"] as? [String: [String: Any]] ?? [:]).compactMapValues { model in
            let files = (model["groups"] as? [[String: Any]] ?? []).flatMap { $0["files"] as? [[Any]] ?? [] }
            let bytes = files.compactMap { ($0.dropFirst().first as? NSNumber)?.int64Value }.reduce(0, +)
            return (model["hears"] as? String).map { ($0, bytes + ((model["voice_bytes"] as? NSNumber)?.int64Value ?? 0), model["speaks"] as? String) }
        }
    }()

    /// The same entry as the service uses for the first voice on this Mac.
    private static let defaultModel: String? = {
        let list = XdiveDataRegistry.discoverJSON(relativePath: "tools/talk-to-my-ais-by-voice/read-data/tts-engines.json")
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let policy = list?["default_selection_policy"] as? [String: Any]
        guard let id = (policy?["desktop_macos_arm64"] ?? policy?["fallback_engine_id"]) as? String else { return nil }
        return files.first { $0.value.speaks == id }?.key
    }()

    func refresh() async {
        _ = await run(["status"]) { [weak self] line in
            guard let at = line.lastIndex(of: " "), let bytes = Int64(line[line.index(after: at)...]) else { return }
            self?.toCome[String(line[..<at])] = bytes
        }
    }

    /// Fetches what this Mac still needs to speak and to hear, though nobody picked it in Settings. It waits as long as this Mac is on
    /// somebody's phone, and when it breaks off, it says so and goes on by itself.
    func bring() {
        guard mayFetch, watch == nil else { return }
        watch = internet { [weak self] way in
            guard let self else { return }
            self.way = way
            if fetches { stopUnlessThere() } else { goOn() }
        }
    }

    /// Whoever hasn't begun to run yet can't be stopped, so every line that comes asks again.
    private func stopUnlessThere() {
        if way != .there, let process, process.isRunning { process.terminate() }
    }

    private func goOn() {
        guard watch != nil, !fetches else { return }
        // The first minute may be looking what is here at this very moment.
        guard process == nil else { return DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.goOn() } }
        fetches = true
        Task {
            await refresh()
            fetches = false
            bringNext()
        }
    }

    /// The voice, then the smallest. What just broke off lets the others go first.
    private func bringNext() {
        guard let model = Self.defaultModel else { watch = nil; return }
        let ears = model + (toCome[model + ":hearing"] == nil ? ":speech to text" : ":hearing")
        let missing = toCome.filter { ($0.key == ears || $0.key == model + ":speaking") && $0.value > 0 && !wrong.contains($0.key) }
        func rank(_ group: (key: String, value: Int64)) -> Int64 { group.key == broke ? .max : group.key == voice ? 0 : group.value }
        func tell(_ line: String?) { soon = toCome[ears] == 0 ? nil : line }
        guard let next = missing.min(by: { rank($0) < rank($1) }) else {
            tell(wrong.isEmpty ? nil : soon)
            return (watch, whole, broke, wrong) = (nil, 0, nil, [])
        }
        let left = missing.values.reduce(0, +), all = max(whole, left), before = all - left
        whole = all
        switch way {
        case .gone: return tell("No internet, so nobody can hear you yet…")
        case .somebodysPhone: return tell("To hear you, xdive needs Wi-Fi once. Or type…")
        case .there: break
        }
        var why = "The download stopped.", came = 0.0
        fetches = true
        Task {
            let ok = await run(["install", model, String(next.key.dropFirst(model.count + 1))]) { [self] line in
                stopUnlessThere()
                switch SpeechModelState(line: line) {
                case .downloading(let far):
                    came = far
                    tell("Getting ready to hear you: \((before + Int64(Double(next.value) * far)) / 1_000_000) of \(all / 1_000_000) MB. Or type…")
                case .failed(let reason): why = reason
                default: break
                }
            }
            fetches = false
            guard !ok, way == .there else { return goOn() }
            broke = next.key
            if came >= 1 { wrong.insert(next.key) }  // it all came and is no good: nobody's internet is used up for it again and again
            tell(why)
            retryLater()
        }
    }

    private func retryLater() {
        DispatchQueue.main.asyncAfter(deadline: .now() + triesAgainAfter) { [weak self] in self?.goOn() }
    }

    /// Downloads a group, one at a time. True once it is here.
    @discardableResult
    func bring(_ group: String) async -> Bool {
        guard coming == nil, let at = group.lastIndex(of: ":") else { return false }
        let new = Coming(group: group)
        (coming, problems[group]) = (new, nil)
        var end: SpeechModelState?
        let went = await run(["install", String(group[..<at]), String(group[group.index(after: at)...])]) { [weak self] line in
            guard let self, coming?.id == new.id, let state = SpeechModelState(line: line) else { return }
            if case .downloading(let part) = state { coming?.part = max(coming?.part ?? 0, part) } else { end = state }
        }
        guard coming?.id == new.id else { return false }  // cancelled
        coming = nil
        await refresh()
        if went, end == .ready { return true }
        if case .failed(let why) = end { problems[group] = why } else { problems[group] = "The download stopped. Try again." }
        return false
    }

    func cancel() {
        guard coming != nil else { return }
        coming = nil
        last?.cancel()
        process?.terminate()
    }

    /// Takes away everything that was downloaded for a model.
    func remove(_ model: String) async {
        guard removing == nil else { return }
        removing = model
        var said: [String] = []
        let went = await run(["remove", model]) { said.append($0) }
        problems[model] = SpeechModelState.removalError(succeeded: went, output: said)
        await refresh()
        removing = nil
        if went, here.contains(model) { problems[model] = "xdive didn't download this one, so it stays." }
    }

    /// True when the command ended well. Its lines come one by one.
    private func run(_ action: [String], line: @escaping @MainActor (String) -> Void) async -> Bool {
        let before = last
        let now = Task { () -> Bool in
            _ = await before?.value
            guard !Task.isCancelled, let command = try? tool(["speech-model"] + action) else { return false }
            let process = Process(), out = Pipe()
            process.executableURL = URL(fileURLWithPath: command.executable)
            process.arguments = command.arguments
            (process.standardOutput, process.standardError, process.standardInput) = (out, FileHandle.nullDevice, FileHandle.nullDevice)
            guard (try? process.run()) != nil else { return false }
            self.process = process
            defer { self.process = nil }
            for await text in Self.lines(of: out.fileHandleForReading) { line(text) }
            return await Task.detached {
                process.waitUntilExit()
                return process.terminationStatus == 0
            }.value
        }
        last = now
        return await now.value
    }

    private nonisolated static func lines(of file: FileHandle) -> AsyncStream<String> {
        AsyncStream { lines in
            DispatchQueue.global().async {
                var buffer = Data()
                while case let new = file.availableData, !new.isEmpty {
                    buffer.append(new)
                    while let end = buffer.firstIndex(of: 10) {
                        lines.yield(String(decoding: buffer[..<end], as: UTF8.self))
                        buffer.removeSubrange(...end)
                    }
                }
                lines.finish()
            }
        }
    }
}

/// How this Mac is on the internet, now and whenever that changes.
final class Internet {
    enum Way { case there, somebodysPhone, gone }
    private let monitor = NWPathMonitor()

    init(_ tell: @escaping (Way) -> Void) {
        monitor.pathUpdateHandler = { path in tell(path.status != .satisfied ? .gone : path.isExpensive || path.isConstrained ? .somebodysPhone : .there) }
        monitor.start(queue: .main)
    }
    deinit { monitor.cancel() }
}
