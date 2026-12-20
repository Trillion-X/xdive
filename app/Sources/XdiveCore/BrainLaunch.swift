import CryptoKit
import Foundation

/// Pure logic for starting the local brain from the app: which provider spec,
/// which keys, which command, and what to tell the user when it fails.
/// The process itself lives in XdiveClient/BrainProcess.swift.
public enum BrainLaunch {
    /// A provider the app offers, with the brain's vendor prefix and key name.
    public struct Provider: Equatable, Sendable {
        public let name: String  // shown in the UI and stored in UserDefaults
        public let vendor: String  // brain spec prefix
        public let keyAccount: String?  // Keychain account = env var name
        public let defaultModel: String
        public let keyHint: String  // where to get a key, plain words
        /// Replays a fixed script without looking at the screen: dry run only.
        public var scripted: Bool { vendor == "fake" }
    }

    /// What a change of provider, model or key does to a running setup.
    public enum SettingsChange: Equatable, Sendable {
        /// Nothing is connected (first run): the next connect uses the new settings.
        case nothing
        /// A brain someone else started: reopen the session (re-applies the mode; Demo = dry run).
        case reconnect
        /// The brain the app started: stop it and start it again with the new model and keys.
        case restart
    }

    public static func settingsChange(brainRunning: Bool, sessionOpen: Bool) -> SettingsChange {
        if brainRunning { return .restart }
        return sessionOpen ? .reconnect : .nothing
    }

    /// The mode a session really gets. The Demo model is always a dry run (its
    /// script would click and type blindly) or Guide (which never acts), and
    /// Drive needs consent.
    public static func effectiveMode(requested: InputMode, provider name: String, driveConsent: Bool) -> InputMode {
        if provider(named: name).scripted { return requested == .guide ? .guide : .dryRun }
        if requested == .drive && !driveConsent { return .background }
        return requested
    }

    public static let providers: [Provider] = [
        Provider(name: "OpenRouter", vendor: "openrouter", keyAccount: "OPENROUTER_API_KEY",
                 defaultModel: "anthropic/claude-haiku-5.5", keyHint: "One key for many models: openrouter.ai/keys"),
        Provider(name: "OpenAI", vendor: "openai", keyAccount: "OPENAI_API_KEY",
                 defaultModel: "gpt-6-luna", keyHint: "platform.openai.com/api-keys"),
        Provider(name: "Anthropic", vendor: "anthropic", keyAccount: "ANTHROPIC_API_KEY",
                 defaultModel: "claude-haiku-5-5", keyHint: "console.anthropic.com/settings/keys"),
        Provider(name: "Gemini", vendor: "gemini", keyAccount: "GEMINI_API_KEY",
                 defaultModel: "gemini-3.1-flash-lite", keyHint: "aistudio.google.com/apikey"),
        Provider(name: "DeepSeek", vendor: "deepseek", keyAccount: "DEEPSEEK_API_KEY",
                 defaultModel: "deepseek-flash", keyHint: "platform.deepseek.com/api_keys"),
        Provider(name: "Local", vendor: "ollama", keyAccount: nil,
                 defaultModel: "qwen3-vl:4b-instruct", keyHint: "Runs on this Mac with Ollama, no key needed"),
        Provider(name: ChatGPTPlan.providerName, vendor: "chatgpt", keyAccount: nil,
                 defaultModel: "default", keyHint: "Uses your own Codex CLI (codex login), no API key"),
        Provider(name: "Demo", vendor: "fake", keyAccount: nil,
                 defaultModel: "demo", keyHint: "A scripted model for a first look: no key, no network"),
    ]

    /// Every Keychain account the app can store (Settings > Models > API keys).
    public static var keyAccounts: [String] { providers.compactMap(\.keyAccount) }

    /// The accounts handed to the brain the app starts: the selected
    /// provider's key, the Live model's key, and the OpenAI key, which the
    /// brain uses for push-to-talk speech-to-text and the safety checker (it
    /// falls back to an offline checker without one). Other saved keys stay
    /// in the Keychain.
    public static func brainKeyAccounts(provider name: String, liveProvider: String) -> [String] {
        let liveVendor = liveProvider.split(separator: ":").first.map { $0.lowercased() } ?? ""
        let liveKey = ["gemini-live": "GEMINI_API_KEY", "gemini": "GEMINI_API_KEY", "gemini-duplex": "GEMINI_API_KEY",
                       "openai-realtime": "OPENAI_API_KEY", "realtime": "OPENAI_API_KEY",
                       "openai": "OPENAI_API_KEY"][liveVendor]
        var out: [String] = []
        for a in [provider(named: name).keyAccount, liveKey, "OPENAI_API_KEY"].compactMap({ $0 }) where !out.contains(a) {
            out.append(a)
        }
        return out
    }

    /// A model API key the app's own environment may carry (exported in a
    /// shell the app was opened from, or set with launchctl): any `*_API_KEY`
    /// and every Keychain account name, in any case (public #1220).
    static func isInheritedAPIKeyEnv(_ name: String) -> Bool {
        let upper = name.uppercased()
        return upper.hasSuffix("_API_KEY") || keyAccounts.contains(upper)
    }

    /// Environment for the brain the app starts: the app's own environment
    /// without inherited model API keys (public #1220: the app names only the
    /// companies whose key is saved in it, so only those keys may reach its
    /// brain), plus the Keychain keys (child process only; never arguments,
    /// files or the WebSocket), plus the key names (never values) so the brain
    /// can say where its key came from, plus the exit-with-app switch: the
    /// brain quits when the app closes its stdin, so a crashed app never
    /// leaves a brain with stale keys behind. A brain started by hand keeps
    /// its own environment; this is only the app's launch.
    public static func childEnvironment(base: [String: String], keys: [String: String],
                                        ownerToken: String? = nil) -> [String: String] {
        var env = base.filter { !isInheritedAPIKeyEnv($0.key) }
        env.removeValue(forKey: ownerTokenEnv)  // only the token made for this launch
        let given = keys.filter { !$0.value.isEmpty }
        for (k, v) in given { env[k] = v }
        if let ownerToken { env[ownerTokenEnv] = ownerToken }
        let appKeys = given.keys.sorted().joined(separator: ",")
        env["XDIVE_APP_KEYS"] = appKeys
        env["XDIVE_EXIT_WITH_APP"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        XdiveDataMove.mirrorLegacyBrainEnv(&env, appKeys: appKeys, ownerToken: ownerToken)
        return env
    }

    /// The brain reads its owner token from here once at start and removes
    /// it from its environment (public #958).
    public static let ownerTokenEnv = "XDIVE_OWNER_TOKEN"

    /// A fresh owner token for each brain the app starts: 32 random bytes
    /// as hex. The app sends it in session.create so the brain knows the
    /// session is the app that started it, the only client whose Drive
    /// consent, confirmations and Live provider count as the user's
    /// settings. Kept in memory only: never in arguments, files or logs.
    public static func newOwnerToken() -> String {
        var rng = SystemRandomNumberGenerator()  // the system CSPRNG
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &rng)) }.joined()
    }

    /// Who signs an owner proof. The two labels keep the app's proof from
    /// being replayed as the brain's (src/xdive/server/__init__.py).
    public enum OwnerRole: String, Sendable {
        case app = "xdive owner app\n"
        case brain = "xdive owner brain\n"
    }

    /// hex HMAC-SHA256(token, role + nonce). The token never crosses the
    /// socket: the app sends a fresh nonce and its proof in session.create,
    /// and opens nothing to a brain whose session.created lacks the brain's.
    public static func ownerProof(token: String, role: OwnerRole, nonce: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data((role.rawValue + nonce).utf8),
                                                  using: SymmetricKey(data: Data(token.utf8)))
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    /// What the app says when another program holds the port of the brain it
    /// would start. That program gets no session.
    public static func foreignListenerNote(url: String) -> String {
        let place = localEndpoint(url).map { "port \($0.port)" } ?? "the brain's port"
        return "A xdive brain this app did not start is using \(place), so xdive did not connect to it. "
            + "Quit that brain, or to use a brain you started yourself, turn off Start the brain automatically "
            + "in Settings > Brain."
    }

    /// The brain URL's port and the next `count` are all held by other programs.
    public static func portsTakenMessage(port: Int, count: Int) -> String {
        "Port \(port) and the next \(count) are used by other programs (not a xdive brain), so xdive's brain "
            + "could not start. Quit one of them (to see which: lsof -nP -iTCP:\(port) -sTCP:LISTEN), "
            + "or set another port in Settings > Brain."
    }

    /// What the app says when auto-start is on but the brain it started is
    /// not there to prove itself; it opens no session then.
    public static let ownBrainMissingNote = "The brain xdive started is not running, so xdive did not connect. Retry, "
        + "or to use a brain you started yourself, turn off Start the brain automatically in Settings > Brain."

    /// Constant-time comparison of two proofs.
    public static func proofsMatch(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// In-memory fingerprint of the keys a brain was started with, so a
    /// changed key restarts it. Hasher is seeded per process; never persisted.
    public static func fingerprint(_ keys: [String: String]) -> Int {
        var h = Hasher()
        for (k, v) in keys.filter({ !$0.value.isEmpty }).sorted(by: { $0.key < $1.key }) {
            h.combine(k)
            h.combine(v)
        }
        return h.finalize()
    }

    /// Plain words when the app talks to a brain it did not start: keys saved
    /// in the app are not pushed to it.
    public static func externalBrainNote(brainURL: String, provider name: String, keySaved: Bool) -> String {
        let p = provider(named: name)
        var note = "Using the brain already running at \(brainURL)."
        if let account = p.keyAccount, keySaved {
            note += " Your \(p.name) key is saved in xdive, but this brain was started outside the app and uses its own environment (\(account))."
        }
        return note
    }

    /// Auth schemes beyond Bearer and Basic (src/xdive/redact.py
    /// `_AUTH_SCHEMES`): after `Authorization:` the token is the word after
    /// the scheme.
    static let authSchemes = #"(?:Token|ApiKey|API-Key|OAuth|Digest|Negotiate|Hawk|Mutual|HOBA|MAC|HMAC|AWS4-HMAC-SHA256|SCRAM-SHA-[0-9]+)"#

    /// The same shapes as the brain's `redact.py` `_PATTERNS`, plus Groq
    /// (`gsk_`) and xAI (`xai-`) keys: (pattern, template, case-insensitive).
    static let redactPatterns: [(String, String, Bool)] = [
        (#"\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=\-]{6,}"#, "$1 [redacted]", true),
        (#"(authorization"?\s*[:=]\s*"?"# + authSchemes + #"\s+)[^\s"',;&}]{6,}"#, "$1[redacted]", true),
        (#"(authorization"?\s*[:=]\s*"?)(?!\s*(?:(?:Bearer|Basic)|"# + authSchemes + #")\b)[^\r\n"']+"#,
         "$1[redacted]", true),
        (#"([?&;](?:key|api[_-]?key|apikey|access[_-]?token|token|secret|sig|signature"#
            + #"|x-amz-signature|x-amz-security-token|x-amz-credential|x-goog-signature|x-goog-credential)=)"#
            + #"[^&\s"'<>]+"#, "$1[redacted]", true),
        (#"((?:x-goog-api-key|x-api-key|api[_-]?key|access[_-]?token|authorization)"?\s*[:=]\s*"?)"#
            + #"(?!Bearer\b|Basic\b|"# + authSchemes + #"\b)[^\s"',;&}]{6,}"#, "$1[redacted]", true),
        (#"(\b(?:signature|accountkey|sharedaccesskey|sharedaccesssignature)"?\s*=\s*"?)[^\s"',;&}]{6,}"#,
         "$1[redacted]", true),
        (#"\bsk-[A-Za-z0-9_\-]{8,}"#, "[redacted]", false),
        (#"\bgsk_[A-Za-z0-9]{16,}"#, "[redacted]", false),
        (#"\bxai-[A-Za-z0-9]{16,}"#, "[redacted]", false),
        (#"\bxox[abposr]-[A-Za-z0-9\-]{8,}"#, "[redacted]", false),
        (#"\bvck_[A-Za-z0-9_\-]{16,}"#, "[redacted]", false),
        (#"\bAIza[0-9A-Za-z_\-]{30,}"#, "[redacted]", false),
        (#"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}"#, "[redacted]", false),
    ]

    /// user:password@ in a URL (a proxy URL in a connection error): from the
    /// first "://" to the last "@" of the whitespace-free token, as the
    /// brain does (the password may hold "/" or "@"). The host stays.
    static func scrubURLCredentials(_ text: String) -> String {
        guard text.contains("://") else { return text }
        var out = ""
        var token = ""
        func flush() {
            if let scheme = token.range(of: "://"), let at = token.range(of: "@", options: .backwards),
               at.lowerBound > scheme.upperBound {
                out += token[..<scheme.upperBound] + "[redacted]" + token[at.lowerBound...]
            } else {
                out += token
            }
            token = ""
        }
        for ch in text {
            if ch.isWhitespace {
                flush()
                out.append(ch)
            } else {
                token.append(ch)
            }
        }
        flush()
        return out
    }

    /// Scrub key values and common token shapes from text shown in the UI or
    /// copied into a report. `secrets` are replaced longest first, so a key
    /// that starts with a shorter one never leaves its tail visible.
    public static func redact(_ text: String, secrets: [String]) -> String {
        var t = text
        for s in Set(secrets).filter({ $0.count >= 8 }).sorted(by: { $0.count > $1.count }) {
            t = t.replacingOccurrences(of: s, with: "[redacted]")
        }
        t = scrubURLCredentials(t)
        for (p, r, ci) in redactPatterns {
            t = t.replacingOccurrences(of: p, with: r, options: ci ? [.regularExpression, .caseInsensitive] : .regularExpression)
        }
        return t
    }

    /// Every Keychain account a key may be saved under: each provider's, the
    /// Live models' and any other the app stored (`stored`, read from the
    /// Keychain). A report scrubs them all: an older brain log may come from
    /// another provider than the one selected now.
    public static func everyKeyAccount(stored: [String]) -> [String] {
        var out: [String] = []
        let known = providers.compactMap(\.keyAccount) + ["GEMINI_API_KEY", "OPENAI_API_KEY"]
        for a in known + stored where !a.isEmpty && !out.contains(a) { out.append(a) }
        return out
    }

    public static func provider(named name: String) -> Provider {
        providers.first { $0.name.lowercased() == name.lowercased() } ?? providers[0]
    }

    /// What to run once before the Local model works: the exact `ollama pull`
    /// for the model that will be used (the default when the field is empty).
    /// xdive never downloads it, so the onboarding names the command.
    public static func localPullHint(model: String) -> String {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let local = provider(named: "Local")
        let name = m.isEmpty ? local.defaultModel : m
        let size = name == local.defaultModel ? " (a 3.3 GB download)" : ""
        return "Ollama on this Mac. No key, no cloud. Install Ollama, then run ollama pull \(name) once in "
            + "Terminal\(size). xdive never downloads it for you."
    }

    /// "OpenRouter" + "google/gemini-3.1-flash-lite" -> "openrouter:google/gemini-3.1-flash-lite".
    public static func spec(provider name: String, model: String) -> String {
        let p = provider(named: name)
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(p.vendor):\(m.isEmpty ? p.defaultModel : m)"
    }

    /// An absolute WebSocket endpoint from the app's Brain settings.
    public static func sessionURL(_ value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), ["ws", "wss"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true
        else { return nil }
        return components.url
    }

    /// Host and port when the brain URL points at this Mac (the only case the app starts a brain).
    public static func localEndpoint(_ urlString: String) -> (host: String, port: Int)? {
        guard let u = URL(string: urlString), let host = u.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1"].contains(host) else { return nil }
        return (host == "localhost" ? "127.0.0.1" : host, u.port ?? 8765)
    }

    /// Where `make app` / `scripts/install.sh` recorded the brain.
    public struct Install: Codable, Equatable, Sendable {
        public var python: String?
        public var root: String?
        public init(python: String? = nil, root: String? = nil) {
            self.python = python
            self.root = root
        }
    }

    public struct Command: Equatable, Sendable {
        public var executable: String
        public var arguments: [String]
        /// True for the brain shipped inside xdive.app (the DMG build).
        public var bundled = false
    }

    /// The brain shipped inside xdive.app by scripts/build_dmg.sh: a
    /// relocatable CPython with the pinned brain in its site-packages.
    public static let bundledBrainDir = "Contents/Resources/brain"
    public static func bundledPython(bundlePath: String) -> String {
        bundlePath + "/" + bundledBrainDir + "/python/bin/python3"
    }

    /// Flags for the bundled interpreter: -I isolates it from the user's
    /// Python (no PYTHON* variables, user site-packages or current folder on
    /// the path), -B never writes bytecode into the signed bundle (it ships
    /// compiled), -u keeps the log unbuffered (-I ignores PYTHONUNBUFFERED).
    public static let bundledFlags = ["-I", "-B", "-u"]

    public enum LaunchError: Error, Equatable {
        case notInstalled
    }

    /// The repo root when the app runs from `<root>/app/build/xdive.app`.
    public static func rootNextTo(bundlePath: String) -> String {
        URL(fileURLWithPath: bundlePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().path
    }

    /// Voice settings for the brain the app starts. `local` keeps the audio on
    /// this Mac: speech-to-text runs via the staged DATA route row (`answerRoutes`,
    /// e.g. native `parakeet-mlx`), an on-device speech model (`LocalSpeechModel`,
    /// default `parakeet:v3`), or an optional DATA/env-configured loopback STT
    /// endpoint (non-loopback hosts are refused). `language` is an ISO 639-1 code,
    /// "" = detect. Command and setting names stay English whatever it is.
    public struct Voice: Equatable, Sendable {
        public var local: Bool
        public var language: String
        /// A speech model the brain runs on this Mac (LocalSpeechModel id),
        /// "" = none. When set it is the speech-to-text, whatever `local` says.
        public var model: String
        /// The answer routes file staged in the app bundle (`bundledAnswerRoutesFile`), "" = none found.
        /// When set, `local` hears with the answer row's native model in the brain (`--stt local --answer-routes ...`).
        public var answerRoutes: String
        /// Optional explicit user/DATA STT spec override (e.g. `parakeet:v3`, `local`, or a loopback STT spec).
        /// Validated so stored values can never inject another CLI flag.
        public var sttOverride: String
        /// When `true` and `local` is enabled without a staged `answerRoutes` file or explicit `model`,
        /// defaults to the native on-device Parakeet model (`nativeLocalSTT` = `parakeet:v3`) rather than
        /// the legacy loopback compat fallback.
        public var preferNativeLocal: Bool

        public init(local: Bool = false, language: String = "", model: String = "", answerRoutes: String = "",
                    sttOverride: String = "", preferNativeLocal: Bool = false) {
            self.local = local
            self.language = language
            self.model = model
            self.answerRoutes = answerRoutes
            self.sttOverride = sttOverride
            self.preferNativeLocal = preferNativeLocal
        }

        /// Canonical local-voice configuration: prefers staged route-row hearing (`parakeet-mlx`),
        /// falling back to native on-device `parakeet:v3` instead of a legacy loopback Whisper server,
        /// while still honoring an explicit user `sttOverride`.
        public static func nativeLocal(language: String = "", model: String = "", answerRoutes: String = "",
                                       sttOverride: String = "") -> Voice {
            Voice(local: true, language: language, model: model, answerRoutes: answerRoutes,
                  sttOverride: sttOverride, preferNativeLocal: true)
        }

        /// Native on-device speech-to-text default (`parakeet:v3`).
        public static let nativeLocalSTT = LocalSpeechModel.defaultID
        /// Route-row hearing mode (`model-routes.json`, native `parakeet-mlx` on Apple Silicon).
        public static let hearingSTT = "local"
        /// Legacy loopback STT vendor alias retained only for backwards compatibility with older callers/configs.
        public static let legacyLoopbackSTT = "whisper-local"
        /// Backwards-compatibility alias for legacy callers referencing `BrainLaunch.Voice.localSTT`.
        public static let localSTT = legacyLoopbackSTT

        /// Canonical environment variable for overriding the optional loopback STT endpoint.
        public static let sttBaseURLEnv = "XDIVE_STT_BASE_URL"
        /// Legacy environment variable alias for overriding the optional loopback STT endpoint.
        public static let legacySTTBaseURLEnv = "XDIVE_WHISPER_LOCAL_BASE_URL"

        /// DATA-configured loopback STT endpoint: checks explicit user env override (`XDIVE_STT_BASE_URL`,
        /// then legacy `XDIVE_WHISPER_LOCAL_BASE_URL` / `FREEFALL_WHISPER_LOCAL_BASE_URL`), then reads
        /// `vendors.json` DATA (`stt-local`, falling back to compat alias `whisper-local`).
        public static var localURL: String { configuredLocalSTTURL() }

        /// Validates that a URL string is a plain loopback HTTP endpoint (127.0.0.1, localhost, or ::1)
        /// with no userinfo, query, or fragment.
        public static func validatedLoopbackURL(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let components = URLComponents(string: trimmed),
                  components.scheme?.lowercased() == "http",
                  let host = components.host?.lowercased(),
                  ["127.0.0.1", "localhost", "::1"].contains(host),
                  components.user == nil,
                  components.password == nil,
                  components.query == nil,
                  components.fragment == nil,
                  components.port.map({ (1...65535).contains($0) }) ?? true
            else { return nil }
            var normalized = components
            if host == "localhost" { normalized.host = "127.0.0.1" }
            return normalized.url?.absoluteString
        }

        /// Reads the loopback STT endpoint from a `vendors.json` DATA blob (`stt-local` first, then
        /// legacy compat key `whisper-local`).
        public static func sttEndpointFromVendors(_ data: Data, vendor: String = "stt-local",
                                                  legacyVendor: String = legacyLoopbackSTT) -> String? {
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let vendors = root["vendors"] as? [String: Any] else { return nil }
            for key in [vendor, legacyVendor] {
                if let entry = vendors[key] as? [String: Any],
                   let baseURL = entry["base_url"] as? String,
                   let valid = validatedLoopbackURL(baseURL) {
                    return valid
                }
            }
            return nil
        }

        /// Candidate DATA locations for `vendors.json`: app Resources, staged brain tools in the bundle,
        /// repo root next to the app, and source-tree checkout during tests.
        public static func vendorsFileCandidates(resources: URL? = Bundle.main.resourceURL,
                                                 bundlePath: String = Bundle.main.bundlePath) -> [URL] {
            var out: [URL] = []
            if let resources {
                out.append(resources.appendingPathComponent("vendors.json"))
            }
            if bundlePath.hasPrefix("/") {
                out.append(URL(fileURLWithPath: bundlePath)
                    .appendingPathComponent("Contents/Resources/brain/tools/route-model-calls/read-data/vendors.json"))
                let root = URL(fileURLWithPath: BrainLaunch.rootNextTo(bundlePath: bundlePath))
                out.append(root.appendingPathComponent("src/xdive/vendors.json"))
                out.append(root.appendingPathComponent("tools/route-model-calls/read-data/vendors.json"))
            }
            let sourceRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            out.append(sourceRoot.appendingPathComponent("src/xdive/vendors.json"))
            out.append(sourceRoot.appendingPathComponent("tools/route-model-calls/read-data/vendors.json"))
            return out
        }

        /// Resolves the loopback STT endpoint from user override env vars first, then `vendors.json` DATA.
        /// Returns an unpinned loopback base URL (`http://127.0.0.1/v1`) only if no DATA file is readable.
        public static func configuredLocalSTTURL(environment: [String: String] = ProcessInfo.processInfo.environment,
                                                 vendorsData: Data? = nil,
                                                 candidates: [URL]? = nil) -> String {
            let envCandidates = [
                environment[sttBaseURLEnv],
                environment[legacySTTBaseURLEnv],
                XdiveDataMove.legacyEnv("WHISPER_LOCAL_BASE_URL", in: environment),
            ]
            for raw in envCandidates.compactMap({ $0 }) {
                if let valid = validatedLoopbackURL(raw) { return valid }
            }
            if let vendorsData, let fromData = sttEndpointFromVendors(vendorsData) {
                return fromData
            }
            for url in candidates ?? vendorsFileCandidates() {
                if let data = try? Data(contentsOf: url), let fromFile = sttEndpointFromVendors(data) {
                    return fromFile
                }
            }
            return "http://127.0.0.1/v1"
        }

        /// Validates an optional user STT spec override so it can never inject CLI flags.
        public static func isValidSTTOverride(_ raw: String) -> Bool {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 128, !trimmed.hasPrefix("-") else { return false }
            guard let first = trimmed.unicodeScalars.first,
                  CharacterSet.alphanumerics.contains(first) else { return false }
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._:/-"))
            return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
        }

        /// Resolves the canonical local STT spec: explicit valid override, then selected on-device
        /// `LocalSpeechModel`, then staged route-row hearing (`local` -> `parakeet-mlx`), then native
        /// `parakeet:v3` (when `preferNativeLocal` is true) or legacy compat fallback.
        public static func resolvedLocalSTT(model: String = "", answerRoutes: String = "",
                                            sttOverride: String = "", preferNativeLocal: Bool = true) -> String {
            let override = sttOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            if isValidSTTOverride(override) { return override }
            if let m = LocalSpeechModel.named(model) { return m.id }
            if answerRoutes.hasPrefix("/") { return hearingSTT }
            return preferNativeLocal ? nativeLocalSTT : legacyLoopbackSTT
        }

        /// Shown in Settings > Voice; English names, ISO 639-1 codes accepted by local and cloud STT engines.
        public static let languages: [(code: String, name: String)] = [
            ("", "Detect automatically"), ("en", "English"), ("es", "Spanish"), ("fr", "French"),
            ("de", "German"), ("pt", "Portuguese (Brazil)"), ("ar", "Arabic"), ("hi", "Hindi"),
            ("zh", "Chinese"), ("ja", "Japanese"), ("ko", "Korean"), ("ru", "Russian"),
        ]

        /// Extra `serve` arguments. Only known codes and validated STT specs pass, so a stored value
        /// can never inject another flag.
        public var serveArguments: [String] {
            var out: [String] = []
            let override = sttOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            if Self.isValidSTTOverride(override) {
                out += ["--stt", override]
                if answerRoutes.hasPrefix("/") {
                    out += ["--answer-routes", answerRoutes]
                }
            } else if let m = LocalSpeechModel.named(model) {
                out += ["--stt", m.id]  // a speech model the brain runs itself (e.g. parakeet:v3)
                if answerRoutes.hasPrefix("/") {
                    out += ["--answer-routes", answerRoutes]  // fast local answerer, Silero VAD, end-of-turn model
                }
            } else if local {
                if answerRoutes.hasPrefix("/") {
                    out += ["--stt", Self.hearingSTT, "--answer-routes", answerRoutes]  // the answer row's hearing model (parakeet-mlx)
                } else if preferNativeLocal {
                    out += ["--stt", Self.nativeLocalSTT]  // native on-device Parakeet default (no legacy whisper server required)
                } else {
                    out += ["--stt", Self.localSTT]  // legacy compat fallback when no routes file and preferNativeLocal is false
                }
            }
            if Self.languages.contains(where: { $0.code == language && !$0.code.isEmpty }) {
                out += ["--stt-language", language]
            }
            return out
        }

        /// Whether the disclosure may say "your voice stays on this Mac" and
        /// leave out the Live model's company. The setting alone is not
        /// enough (a brain someone else started ignores it, and our own may
        /// not have restarted yet): true only when the connected brain
        /// reported local speech-to-text (`session.created.voice_local`).
        /// Before it reports, or for an older brain, false.
        public static func staysLocal(brainReported: Bool?) -> Bool { brainReported == true }
    }

    /// The answer routes file of this app: the hearing row staged into the bundle the way brain_tools stages every
    /// copied tool (scripts/dmg_brain.py stage_tools, src/xdive/brain_tools.json `route-model-calls`). Only the
    /// bundle is read at run time: never a Workshop place, a checkout or a home folder. nil when the bundle has none.
    public static func bundledAnswerRoutesFile(bundlePath: String, exists: (String) -> Bool) -> String? {
        guard bundlePath.hasPrefix("/") else { return nil }
        let routes = bundlePath + "/Contents/Resources/brain/tools/route-model-calls/src/model-routes.json"
        return exists(routes) ? routes : nil
    }

    /// Native arm64 Rust daemon shipped inside xdive.app (`Contents/MacOS/xdive-daemon` or
    /// `Contents/Resources/brain/xdive-daemon`) or built in the repo checkout
    /// (`crates/xdive-daemon/target/release/xdive-daemon`).
    public static func bundledRustDaemon(bundlePath: String) -> String {
        bundlePath + "/Contents/MacOS/xdive-daemon"
    }

    public static func rustDaemonCandidates(install: Install?, bundlePath: String) -> [String] {
        var out: [String] = []
        if bundlePath.hasPrefix("/") {
            out.append(bundledRustDaemon(bundlePath: bundlePath))
            out.append(bundlePath + "/" + bundledBrainDir + "/xdive-daemon")
            let nearRoot = rootNextTo(bundlePath: bundlePath)
            out.append(nearRoot + "/crates/xdive-daemon/target/release/xdive-daemon")
        }
        if let root = install?.root, !root.isEmpty {
            out.append(root + "/crates/xdive-daemon/target/release/xdive-daemon")
        }
        return out
    }

    /// Resolves a native arm64 Rust `xdive-daemon` command when available and not disabled
    /// via `XDIVE_ENGINE=python`. Returns `nil` when no native binary is installed or Python
    /// fallback was explicitly requested.
    public static func rustCommand(install: Install?, bundlePath: String,
                                   host: String, port: Int, providerSpec: String,
                                   extraArguments: [String] = [],
                                   environment: [String: String] = ProcessInfo.processInfo.environment,
                                   exists: (String) -> Bool) -> Command? {
        if let explicit = environment["XDIVE_ENGINE"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           explicit == "python" {
            return nil
        }
        let candidates = rustDaemonCandidates(install: install, bundlePath: bundlePath)
        guard let bin = candidates.first(where: exists) else { return nil }
        let args = ["serve", "--host", host, "--port", String(port), "--app-provider", providerSpec] + extraArguments
        let isBundled = bin.hasPrefix(bundlePath + "/Contents/")
        return Command(executable: bin, arguments: args, bundled: isBundled)
    }

    /// Pick the command: native arm64 Rust `xdive-daemon` when `XDIVE_ENGINE=rust` is enabled
    /// and a binary is present, otherwise the brain bundled in the app (DMG build), then the
    /// recorded venv Python, then the venv next to the app, then `uv run` in the repo.
    public static func command(install: Install?, bundlePath: String, uvCandidates: [String],
                               host: String, port: Int, providerSpec: String, extraArguments: [String] = [],
                               environment: [String: String] = ProcessInfo.processInfo.environment,
                               exists: (String) -> Bool) throws -> Command {
        if environment["XDIVE_ENGINE"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "rust",
           let rust = rustCommand(install: install, bundlePath: bundlePath, host: host, port: port,
                                  providerSpec: providerSpec, extraArguments: extraArguments,
                                  environment: environment, exists: exists) {
            return rust
        }
        let serve = ["-m", "xdive.cli", "serve", "--host", host, "--port", String(port), "--app-provider", providerSpec]
            + extraArguments
        return try pythonCommand(serve, install: install, bundlePath: bundlePath, uvCandidates: uvCandidates,
                                 exists: exists)
    }

    /// Any `xdive-client` subcommand (Settings > Voice runs `speech-model`), with the
    /// same Python as the brain: the one bundled in the app first.
    public static func tool(install: Install?, bundlePath: String, uvCandidates: [String], arguments: [String],
                            exists: (String) -> Bool) throws -> Command {
        try pythonCommand(["-m", "xdive.cli"] + arguments, install: install, bundlePath: bundlePath,
                          uvCandidates: uvCandidates, exists: exists)
    }

    /// The same interpreter search for any `python ARGS` (the updater runs
    /// `-m xdive.cli update ...` with it).
    public static func pythonCommand(_ pythonArguments: [String], install: Install?, bundlePath: String,
                                     uvCandidates: [String], exists: (String) -> Bool) throws -> Command {
        let cli = pythonArguments
        let bundled = bundledPython(bundlePath: bundlePath)
        if exists(bundled) {
            return Command(executable: bundled, arguments: bundledFlags + cli, bundled: true)
        }
        let nearRoot = rootNextTo(bundlePath: bundlePath)
        let roots = [install?.root, nearRoot].compactMap { $0 }.filter { exists($0 + "/pyproject.toml") }
        let pythons = [install?.python] + roots.map { $0 + "/.venv/bin/python" }
        if let py = pythons.compactMap({ $0 }).first(where: exists) {
            return Command(executable: py, arguments: cli)
        }
        if let root = roots.first, let uv = uvCandidates.first(where: exists) {
            return Command(executable: uv, arguments: ["run", "--quiet", "--project", root, "python"] + cli)
        }
        throw LaunchError.notInstalled
    }

    public static let notInstalledMessage =
        "xdive could not find its brain. In the xdive folder, run: make app"

    /// Turn the tail of the brain's log into one plain sentence. `bundled`:
    /// the brain shipped inside the app, so the fix is a fresh download, not
    /// `make app`.
    public static func explain(logTail: String, port: Int, bundled: Bool = false) -> String {
        let t = logTail
        if bundled && (t.contains("No module named") || t.contains("ModuleNotFoundError")
            || t.contains("Library not loaded") || t.contains("code signature")) {
            return "xdive's built-in brain is damaged. Download xdive again and replace the app."
        }
        if t.contains("No module named") || t.contains("ModuleNotFoundError") {
            return "The brain's Python setup is incomplete. In the xdive folder, run: make app"
        }
        if t.contains("already in use") || t.contains("Address already in use") || t.contains("Errno 48") {
            return "Port \(port) is taken by another program. Quit it, or change the brain URL in Settings."
        }
        if t.contains("must be private") {
            return "The folder ~/.xdive is shared with other users. Run: chmod 700 ~/.xdive"
        }
        if t.contains("requires a different Python") || t.contains("SyntaxError") {
            return "The brain needs Python 3.11 or newer. Run: make app"
        }
        let last = t.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }
        if let last, !last.isEmpty {
            return "The brain stopped: \(last.prefix(160))"
        }
        return "The brain did not start. See ~/Library/Logs/xdive/brain.log"
    }
}
