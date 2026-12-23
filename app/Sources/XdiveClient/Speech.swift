import AVFoundation
import Foundation
import XdiveCore

/// Spoken replies: every `say` line is spoken as it arrives.
///
/// The default engine is this Mac's voice server on 127.0.0.1:8179 (tools/voice-local-server, or the voice that ships in
/// the app): it makes each line with the speech model on this Mac and plays it here, in order, at the seat's speed. A Mac built-in voice never speaks: when the
/// server does not answer, the line is shown and not spoken. The optional cloud voice uses the OpenAI key the app already
/// keeps for the brain and streams PCM; it is off by default and, without a key, the voice server speaks.
/// `stop()` silences either engine at once (talk shortcut, Esc).
public protocol SpeechEngine: AnyObject {
    var name: String { get }
    /// Queue one line; lines play in order.
    func speak(_ text: String)
    /// Stop now and drop everything queued.
    func stop()
}

/// What the user picked in Settings > Voice.
public struct SpeechSettings: Equatable, Sendable {
    public enum Engine: String, CaseIterable, Sendable {
        case voiceServer  // this Mac's voice server, default
        case openai  // cloud, optional
    }

    /// Spoken replies are opt-in: off unless the user turned them on.
    public var enabled = false
    public var engine: Engine = .voiceServer
    /// Voice server: a voice row id (nil = the default row). Cloud: an OpenAI voice name.
    public var voice: String?
    /// 0...1, 0.5 is normal speed (the cloud voice's speed; the voice server speaks at each seat's speed).
    public var rate: Double = 0.5

    public init(enabled: Bool = false, engine: Engine = .voiceServer, voice: String? = nil, rate: Double = 0.5) {
        self.enabled = enabled
        self.engine = engine
        self.voice = voice
        self.rate = rate
    }

    public static let cloudVoices = ["alloy", "ash", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer"]
}

public enum Speech {
    /// The engine for these settings, or nil when voice is off. The cloud voice needs an OpenAI key; without one the
    /// voice server speaks.
    public static func make(_ s: SpeechSettings, openAIKey: () -> String?) -> SpeechEngine? {
        guard s.enabled else { return nil }
        let local = VoiceServerSpeech(voice: s.engine == .voiceServer ? s.voice : nil)
        if s.engine == .openai, let key = openAIKey()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            let voice = s.voice.flatMap { SpeechSettings.cloudVoices.contains($0) ? $0 : nil } ?? "alloy"
            return OpenAISpeech(key: key, voice: voice, rate: s.rate)
        }
        return local
    }
}


// MARK: - This Mac's voice server

/// Spoken lines through the local voice server (tools/voice-local-server). The server makes each line with the speech
/// model on this Mac, plays it on this Mac's speakers in the order asked, and applies each seat's speed.
public final class VoiceServerSpeech: SpeechEngine {
    public let name = "voice-server"
    public static let base = URL(string: "http://127.0.0.1:8179/v1")!
    /// Requests start in the order asked; the server plays lines in the order it receives them.
    private static let order = DispatchQueue(label: "ai.xdive.voice-server.order")
    public var onError: ((String) -> Void)?
    let voice: String?

    public init(voice: String? = nil) { self.voice = voice }

    public func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        var body: [String: Any] = ["input": t]
        if let voice { body["voice"] = voice }
        send("audio/say", body)
    }

    public func stop() { send("audio/stop", [:]) }

    private func send(_ path: String, _ body: [String: Any]) {
        var request = URLRequest(url: Self.base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let onError = self.onError
        Self.order.async {
            URLSession.shared.dataTask(with: request) { _, response, error in
                if error != nil {
                    onError?("no voice on this Mac is answering; the line is shown, not spoken. Settings > Voice downloads one")
                } else if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    onError?("the voice server refused the line: HTTP \(http.statusCode)")
                }
            }.resume()
        }
    }

    /// The voices the server offers (GET /v1/audio/voices), for the Settings picker.
    public static func voices() async -> [VoiceChoice] {
        guard let result = try? await URLSession.shared.data(from: base.appendingPathComponent("audio/voices")),
              let object = try? JSONSerialization.jsonObject(with: result.0) as? [String: Any],
              let list = object["voices"] as? [[String: Any]] else { return [] }
        return list.compactMap { row in
            guard let id = row["id"] as? String else { return nil }
            return VoiceChoice(id: id, label: (row["name"] as? String) ?? id, default: (row["default"] as? Bool) ?? false)
        }
    }
}

// MARK: - Cloud (OpenAI), streamed

/// Where streamed PCM16 24 kHz mono audio goes. `VoicePlayer` plays it.
public protocol PCMSink: AnyObject {
    func play(_ pcm: Data)
    func flush()
}

extension VoicePlayer: PCMSink {}

public final class OpenAISpeech: SpeechEngine {
    public let name = "openai"
    public static let endpoint = URL(string: "https://api.openai.com/v1/audio/speech")!
    public static let model = "gpt-4o-mini-tts"
    /// 100 ms of PCM16 at 24 kHz: the first chunk played, and each after it.
    static let chunkBytes = 4_800

    /// Bytes of the response body as they arrive; throws on a non-2xx status.
    public typealias Fetch = (URLRequest) -> AsyncThrowingStream<Data, Error>

    let key: String
    let voice: String
    let speed: Double
    let sink: PCMSink
    let fetch: Fetch
    /// Plain-words errors (never the key), for the client log.
    public var onError: ((String) -> Void)?

    private let lock = NSLock()
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var generation = 0

    public init(key: String, voice: String = "alloy", rate: Double = 0.5, sink: PCMSink = VoicePlayer(),
                fetch: @escaping Fetch = OpenAISpeech.urlSessionFetch) {
        self.key = key
        self.voice = voice
        // 0.5 -> 1x; 0 -> 0.5x; 1 -> 2x (the API takes 0.25...4).
        self.speed = pow(2, (min(1, max(0, rate)) - 0.5) * 2)
        self.sink = sink
        self.fetch = fetch
    }

    public func request(for text: String) -> URLRequest {
        var r = URLRequest(url: Self.endpoint)
        r.httpMethod = "POST"
        r.timeoutInterval = 20
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["model": Self.model, "input": text, "voice": voice, "response_format": "pcm",
                                   "speed": (speed * 100).rounded() / 100]
        r.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return r
    }

    public func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        lock.lock()
        queue.append(String(t.prefix(4_000)))
        let start = worker == nil
        let gen = generation
        if start { worker = Task { [weak self] in await self?.drain(gen) } }
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        generation += 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        lock.unlock()
        sink.flush()
    }

    func next(_ gen: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, !queue.isEmpty else {
            if gen == generation { worker = nil }
            return nil
        }
        return queue.removeFirst()
    }

    func current(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generation && !Task.isCancelled
    }

    /// One line at a time; each line's audio is scheduled while it streams,
    /// so the player starts on the first chunk and lines stay in order.
    func drain(_ gen: Int) async {
        while let text = next(gen) {
            var pending = Data()
            do {
                for try await bytes in fetch(request(for: text)) {
                    guard current(gen) else { return }
                    pending.append(bytes)
                    while pending.count >= Self.chunkBytes {
                        sink.play(pending.prefix(Self.chunkBytes))
                        pending.removeFirst(Self.chunkBytes)
                    }
                }
                guard current(gen) else { return }
                let even = pending.count - pending.count % 2
                if even > 0 { sink.play(pending.prefix(even)) }
            } catch {
                guard current(gen) else { return }
                onError?("cloud voice failed: \(Self.describe(error)); the line is shown, not spoken")
            }
        }
    }

    public enum FetchError: Error, Equatable { case status(Int) }

    static func describe(_ error: Error) -> String {
        if case FetchError.status(let code) = error { return "HTTP \(code)" }
        return (error as? URLError).map { "network error \($0.code.rawValue)" } ?? "error"
    }

    /// URLSession streaming: yields the body in pieces as they arrive.
    public static func urlSessionFetch(_ request: URLRequest) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        throw FetchError.status(http.statusCode)
                    }
                    var buf = Data()
                    buf.reserveCapacity(chunkBytes)
                    for try await b in bytes {
                        buf.append(b)
                        if buf.count >= chunkBytes {
                            continuation.yield(buf)
                            buf = Data()
                            buf.reserveCapacity(chunkBytes)
                        }
                    }
                    if !buf.isEmpty { continuation.yield(buf) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
