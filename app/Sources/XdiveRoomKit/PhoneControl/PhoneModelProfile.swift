import Foundation

/// Selects whether phone-control vision runs 100% locally on the iPhone (GGUF + Metal, zero API key)
/// or calls a user-owned remote/self-hosted chat-completions endpoint.
public enum PhoneBrainMode: String, Codable, Sendable, Equatable {
    case onDeviceLocal
    case remoteEndpoint
}

/// User-editable model endpoint profile for phone control.
/// Open-DATA design: any chat-completions HTTP endpoint and model ID can be configured at runtime,
/// including local/self-hosted servers (Mac, home server) that require no API key.
public struct PhoneModelProfile: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var displayName: String
    public var endpointURL: String
    public var modelID: String
    /// `"points"` (default) or `"normalized1000"`.
    public var coordinateMode: String
    public var sendsScreenshot: Bool
    public var timeoutSeconds: Double
    public var keychainKey: String
    public var requiresAPIKey: Bool

    public init(
        id: String = "local-server",
        displayName: String = "Self-Hosted / Mac",
        endpointURL: String = "http://127.0.0.1:8080/v1/chat/completions",
        modelID: String = "local-vision",
        coordinateMode: String = "normalized1000",
        sendsScreenshot: Bool = true,
        timeoutSeconds: Double = 30,
        keychainKey: String = "phone_agent_api_key",
        requiresAPIKey: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.endpointURL = endpointURL
        self.modelID = modelID
        self.coordinateMode = coordinateMode
        self.sendsScreenshot = sendsScreenshot
        self.timeoutSeconds = timeoutSeconds
        self.keychainKey = keychainKey
        self.requiresAPIKey = requiresAPIKey
    }

    private enum CodingKeys: String, CodingKey {
        case id, displayName, endpointURL, modelID, coordinateMode, sendsScreenshot, timeoutSeconds, keychainKey, requiresAPIKey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        endpointURL = try c.decode(String.self, forKey: .endpointURL)
        modelID = try c.decode(String.self, forKey: .modelID)
        coordinateMode = try c.decode(String.self, forKey: .coordinateMode)
        sendsScreenshot = try c.decode(Bool.self, forKey: .sendsScreenshot)
        timeoutSeconds = try c.decode(Double.self, forKey: .timeoutSeconds)
        keychainKey = try c.decode(String.self, forKey: .keychainKey)
        requiresAPIKey = try c.decodeIfPresent(Bool.self, forKey: .requiresAPIKey) ?? true
    }

    public var resolvedCoordinates: ModelCoordinates {
        coordinateMode.lowercased() == "normalized1000" ? .normalized1000 : .points
    }

    public static let defaultProfile = starterProfiles[0]

    /// Editable open-DATA starter presets with zero vendor lock-in.
    public static let starterProfiles: [PhoneModelProfile] = [
        PhoneModelProfile(
            id: "local-server",
            displayName: "Self-Hosted / Mac",
            endpointURL: "http://127.0.0.1:8080/v1/chat/completions",
            modelID: "local-vision",
            coordinateMode: "normalized1000",
            sendsScreenshot: true,
            timeoutSeconds: 45,
            keychainKey: "phone_agent_api_key",
            requiresAPIKey: false
        ),
        PhoneModelProfile(
            id: "openrouter-fast",
            displayName: "OpenRouter Fast",
            endpointURL: "https://openrouter.ai/api/v1/chat/completions",
            modelID: "deepseek/deepseek-v4.1-flash-1214",
            coordinateMode: "points",
            sendsScreenshot: true,
            timeoutSeconds: 30,
            keychainKey: "phone_agent_api_key",
            requiresAPIKey: true
        ),
        PhoneModelProfile(
            id: "openrouter-vision",
            displayName: "OpenRouter Vision",
            endpointURL: "https://openrouter.ai/api/v1/chat/completions",
            modelID: "qwen/qwen2.5-vl-72b-instruct",
            coordinateMode: "points",
            sendsScreenshot: true,
            timeoutSeconds: 45,
            keychainKey: "phone_agent_api_key",
            requiresAPIKey: true
        ),
        PhoneModelProfile(
            id: "custom-endpoint",
            displayName: "Custom Endpoint",
            endpointURL: "https://openrouter.ai/api/v1/chat/completions",
            modelID: "deepseek/deepseek-v4.1-flash-1214",
            coordinateMode: "points",
            sendsScreenshot: true,
            timeoutSeconds: 30,
            keychainKey: "phone_agent_api_key",
            requiresAPIKey: false
        ),
    ]
}

public enum PhoneModelTesterError: Error, Equatable, Sendable, LocalizedError {
    case invalidEndpoint(String)
    case missingModelID
    case missingAPIKey
    case httpError(status: Int, message: String)
    case network(String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let url):
            return "Invalid model endpoint URL: \(url)"
        case .missingModelID:
            return "Enter a model ID before testing."
        case .missingAPIKey:
            return "Enter an API key before testing."
        case .httpError(let status, let message):
            return "Endpoint returned HTTP \(status): \(message)"
        case .network(let reason):
            return "Connection failed: \(reason)"
        case .invalidResponse:
            return "Endpoint returned a non-HTTP response."
        }
    }
}

/// Verifies a `PhoneModelProfile` + Bearer API key against its `/chat/completions` endpoint
/// using a tiny `max_tokens: 16` non-streaming request, strictly redacting the key from all errors.
public enum PhoneModelTester {
    public static func testConnection(
        profile: PhoneModelProfile,
        apiKey: String,
        session: URLSession? = nil
    ) async throws -> String {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if profile.requiresAPIKey && trimmedKey.isEmpty {
            throw PhoneModelTesterError.missingAPIKey
        }

        let trimmedModel = profile.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else { throw PhoneModelTesterError.missingModelID }

        let trimmedURL = profile.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil else {
            throw PhoneModelTesterError.invalidEndpoint(trimmedURL)
        }

        let timeout = min(max(profile.timeoutSeconds, 5), 30)
        let activeSession: URLSession
        if let session {
            activeSession = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = timeout
            config.timeoutIntervalForResource = timeout
            config.urlCache = nil
            activeSession = URLSession(configuration: config)
        }

        let payload: JSONValue = [
            "model": .string(trimmedModel),
            "stream": false,
            "max_tokens": 16,
            "messages": [
                ["role": "user", "content": "Reply with OK."],
            ],
        ]

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        if !trimmedKey.isEmpty {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(payload)

        do {
            let (data, response) = try await activeSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw PhoneModelTesterError.invalidResponse
            }
            guard (200..<300).contains(http.statusCode) else {
                let rawMessage = extractServerMessage(from: data)
                    ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                throw PhoneModelTesterError.httpError(
                    status: http.statusCode,
                    message: redact(trimmedKey, in: rawMessage)
                )
            }
            let snippet = extractReplySnippet(from: data)
            if let snippet, !snippet.isEmpty {
                return "Connected to \(trimmedModel) (\(snippet))"
            }
            return "Connected to \(trimmedModel) (HTTP \(http.statusCode))"
        } catch let error as PhoneModelTesterError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PhoneModelTesterError.network(redact(trimmedKey, in: error.localizedDescription))
        }
    }

    static func redact(_ key: String, in text: String) -> String {
        guard !key.isEmpty else { return text }
        guard key.count >= 12 else { return text.replacingOccurrences(of: key, with: "[key]") }
        return [key, String(key.prefix(8)), String(key.suffix(4))].reduce(text) {
            $0.replacingOccurrences(of: $1, with: "[key]")
        }
    }

    private static func extractServerMessage(from data: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let err = json["error"] as? [String: Any], let msg = err["message"] as? String {
                return msg
            }
            if let msg = (json["message"] ?? json["error"] ?? json["detail"]) as? String {
                return msg
            }
        }
        let text = String(decoding: data.prefix(400), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func extractReplySnippet(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            return nil
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(40))
    }
}
