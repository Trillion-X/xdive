import Foundation

/// Checks a pasted API key before it is saved to the Keychain: one free question to the company, which lists its models or says what
/// it knows about the key. No screenshot, no prompt, nothing billed. Who is asked, and where, stands in `vendors.json`, the rows that
/// the service reads too.
public enum KeyCheck {
    public enum Verdict: Equatable, Sendable {
        /// The company accepted the key.
        case valid
        /// The company accepted the key but is limiting it (quota or rate).
        case limited
        /// The company refused the key.
        case refused
        /// No answer we can trust (offline, a server error): the user decides.
        case unreachable

        /// Whether to save without asking again.
        public var saves: Bool { self == .valid || self == .limited }

        public var message: String {
            switch self {
            case .valid: "Key checked and saved in the Keychain."
            case .limited: "Key accepted and saved, but the company says it is over its limit or out of credit."
            case .refused: "The company refused this key. Check it and paste it again."
            case .unreachable: "Could not check the key (no connection?). Save it anyway, or try again."
            }
        }
    }

    /// The question for a key that is saved under `account`, nil when no company with models takes it.
    public static func request(account: String, key: String) -> URLRequest? {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, let row = XdiveDataRegistry.maker(withKey: account), let base = row["base_url"] as? String,
              let chat = row["chat_path"] as? String,
              let url = URL(string: base + chat.replacingOccurrences(of: "/chat/completions", with: row["key_check_path"] as? String ?? "/models"))
        else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        for (name, value) in row["headers"] as? [String: String] ?? [:] { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// The HTTP status of the check -> a verdict. nil = no response at all.
    public static func verdict(status: Int?) -> Verdict {
        switch status {
        case .some(200..<300): .valid
        case 400, 401, 403: .refused  // Gemini answers 400 API_KEY_INVALID
        case 402, 429: .limited
        default: .unreachable
        }
    }

    /// Runs the check. `send` is the network, a stub in tests.
    public static func check(_ request: URLRequest, send: (URLRequest) async -> Int? = KeyCheck.ask) async -> Verdict {
        verdict(status: await send(request))
    }

    public static func ask(_ request: URLRequest) async -> Int? {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        return (try? await session.data(for: request).1 as? HTTPURLResponse)?.statusCode
    }
}
