import CryptoKit
import Foundation

/// Pure logic for starting the local brain from the app: which keys, which
/// command, and what to tell the user when it fails.
/// The process itself lives in XdiveClient/BrainProcess.swift.
public enum BrainLaunch {
    /// A company whose models can think for xdive, and the Keychain account (= the name of the variable) its key is saved under.
    public struct Maker: Equatable, Sendable {
        public let name: String
        public let account: String
    }

    /// From `vendors.json`, the rows that the service reads too: everybody with models who needs a key.
    public static let makers: [Maker] = {
        let rows = XdiveDataRegistry.loadVendorsDocument()["vendors"] as? [String: [String: Any]] ?? [:]
        return rows.values.compactMap { row -> (Int, Maker)? in
            guard row["chat_path"] != nil, let name = row["label"] as? String, let account = (row["key_env"] as? [String])?.first else { return nil }
            return (row["app_order"] as? Int ?? .max, Maker(name: name, account: account))
        }
        .sorted { ($0.0, $0.1.name) < ($1.0, $1.1.name) }.map(\.1)
    }()

    /// What a change of a key or a voice setting does to a running setup.
    public enum SettingsChange: Equatable, Sendable {
        /// Nothing is connected: the next connect uses the new settings.
        case nothing
        /// A brain someone else started: reopen the session.
        case reconnect
        /// The brain the app started: stop it and start it again with the new settings and keys.
        case restart
    }

    public static func settingsChange(brainRunning: Bool, sessionOpen: Bool) -> SettingsChange {
        if brainRunning { return .restart }
        return sessionOpen ? .reconnect : .nothing
    }

    /// The mode a session really gets: Drive needs consent.
    public static func effectiveMode(requested: InputMode, driveConsent: Bool) -> InputMode {
        requested == .drive && !driveConsent ? .background : requested
    }

    /// Every account of a maker's key (Settings > Models > API keys). The saved ones are handed to the brain the app starts.
    public static var keyAccounts: [String] { makers.map(\.account) }

    /// The account of a key for a server of the person's own. The service makes the same name from the server's id and takes no other
    /// (`key_name_of_server` in crates/xdive-daemon/src/voice/thinks_with.rs).
    public static func keyAccount(ofServer id: String) -> String {
        serverKeys + String(decoding: id.utf8.map { (97...122).contains($0) ? $0 - 32 : $0 == 45 ? 95 : $0 }, as: UTF8.self)
    }

    public static let serverKeys = "BYO_API_KEY_"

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
        let existingWorkspace = env["XDIVE_WORKSPACE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if existingWorkspace.isEmpty || existingWorkspace == "/" {
            let home = (base["HOME"]?.isEmpty == false) ? base["HOME"]! : FileManager.default.homeDirectoryForCurrentUser.path
            let safeHome = home == "/" ? FileManager.default.temporaryDirectory.path : home
            env["XDIVE_WORKSPACE_DIR"] = (safeHome as NSString).appendingPathComponent(".xdive/workspace")
        }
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
    /// being replayed as the brain's.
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

    /// The switch and the place in Settings that the sentences below send a person to.
    public static let startsByItself = "\"Start xdive's service by itself\"", advanced = "Settings > Models > Advanced"

    /// What the app says when another program holds the port of the brain it
    /// would start. That program gets no session.
    public static func foreignListenerNote(url: String) -> String {
        let place = localEndpoint(url).map { "port \($0.port)" } ?? "xdive's port"
        return "Another program uses \(place). Quit it. If it's yours, turn off \(startsByItself) in \(advanced)."
    }

    /// The brain URL's port and the next `count` are all held by other programs.
    public static func portsTakenMessage(port: Int, count: Int) -> String {
        "Port \(port) and the next \(count) are used by other programs, so xdive's service "
            + "could not start. Quit one of them (to see which: lsof -nP -iTCP:\(port) -sTCP:LISTEN), "
            + "or set another port in \(advanced)."
    }

    /// What the app says when auto-start is on but the brain it started is
    /// not there to prove itself; it opens no session then.
    public static let ownBrainMissingNote = "xdive's service is not running, so nothing is connected. Try again. "
        + "If you run your own, turn off \(startsByItself) in \(advanced)."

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

    /// Plain words when the app talks to a brain it did not start: keys saved in the app are not pushed to it.
    public static func externalBrainNote(brainURL: String, hasKeys: Bool) -> String {
        "Using the service already running at \(brainURL)." + (hasKeys ? " It was started outside xdive, so it doesn't get the keys you saved here." : "")
    }

    /// Auth schemes beyond Bearer and Basic: after `Authorization:` the token is the word after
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

    /// Every Keychain account a key may be saved under: each maker's and any other the app stored (`stored`, read from the
    /// Keychain). A report scrubs them all.
    public static func everyKeyAccount(stored: [String]) -> [String] {
        var out: [String] = []
        for a in keyAccounts + stored where !a.isEmpty && !out.contains(a) { out.append(a) }
        return out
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
        /// True when `executable` is the native arm64 Rust `xdive-daemon` front-door.
        public var isRustDaemon = false
    }

    /// The resources directory shipped inside xdive.app (`Contents/Resources/brain`).
    public static let bundledBrainDir = "Contents/Resources/brain"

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
    /// default `parakeet:v3`), or the service's own `whisper-local` row. `language`
    /// is an ISO 639-1 code, "" = detect. Command and setting names stay English
    /// whatever it is.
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

    /// The answer routes file of this app: the hearing row staged into the bundle by
    /// scripts/stage-tool-data.sh. Only the bundle is read at run time: never a Workshop place, a checkout or a home folder. nil when the bundle has none.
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

    /// Resolves the native arm64 Rust `xdive-daemon` command when available.
    /// Returns `nil` when no native binary is installed.
    public static func rustCommand(install: Install?, bundlePath: String,
                                   host: String, port: Int, extraArguments: [String] = [],
                                   environment: [String: String] = ProcessInfo.processInfo.environment,
                                   exists: (String) -> Bool) -> Command? {
        _ = environment
        let candidates = rustDaemonCandidates(install: install, bundlePath: bundlePath)
        guard let bin = candidates.first(where: exists) else { return nil }
        let args = ["serve", "--host", host, "--port", String(port)] + extraArguments
        let isBundled = bin.hasPrefix(bundlePath + "/Contents/")
        return Command(executable: bin, arguments: args, bundled: isBundled, isRustDaemon: true)
    }

    /// Pick the pure-Rust `xdive-daemon` command. Never falls back to Python or `uv`.
    public static func command(install: Install?, bundlePath: String, uvCandidates: [String],
                               host: String, port: Int, extraArguments: [String] = [],
                               environment: [String: String] = ProcessInfo.processInfo.environment,
                               exists: (String) -> Bool) throws -> Command {
        _ = uvCandidates
        if let rust = rustCommand(install: install, bundlePath: bundlePath, host: host, port: port,
                                  extraArguments: extraArguments,
                                  environment: environment, exists: exists) {
            return rust
        }
        throw LaunchError.notInstalled
    }

    /// A subcommand of the service, such as `speech-model status`, run with the same program the app starts.
    public static func tool(install: Install?, bundlePath: String, uvCandidates: [String], arguments: [String],
                            exists: (String) -> Bool) throws -> Command {
        var c = try command(install: install, bundlePath: bundlePath, uvCandidates: uvCandidates, host: "127.0.0.1",
                            port: 8765, exists: exists)
        c.arguments = arguments
        return c
    }

    public static let notInstalledMessage =
        "xdive could not find its service (xdive-daemon). Download xdive again or build crates/xdive-daemon."

    /// Turn the tail of the brain's log into one plain sentence. `bundled`:
    /// the brain shipped inside the app, so the fix is a fresh download.
    public static func explain(logTail: String, port: Int, bundled: Bool = false) -> String {
        let t = logTail
        if bundled && (t.contains("Library not loaded") || t.contains("code signature")) {
            return "xdive's service is damaged. Download xdive again and replace the app."
        }
        if t.contains("already in use") || t.contains("Address already in use") || t.contains("Errno 48") {
            return "Port \(port) is taken by another program. Quit it, or set another port in \(advanced)."
        }
        if t.contains("must be private") {
            return "The folder ~/.xdive is shared with other users. Run: chmod 700 ~/.xdive"
        }
        let last = t.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }
        if let last, !last.isEmpty {
            return "xdive's service stopped: \(last.prefix(160))"
        }
        return "xdive's service did not start. See ~/Library/Logs/xdive/brain.log"
    }
}
