import Foundation

/// "Signed in on this Mac": which agent CLIs are installed and signed in,
/// found by running each CLI's own status command. Onboarding shows these
/// first, so a user with a plan already set up does not paste a key.
///
/// Same boundary as `ChatGPTPlan`: xdive finds the CLI in the usual
/// install folders and absolute PATH folders, runs it only if `trustedExecutable`
/// passes, with a trimmed environment (no keys) and the home folder as working
/// folder. It never reads, copies or opens another tool's credential files or
/// tokens; the CLI keeps its own state. The status output is reduced to a
/// category and thrown away (it can hold an email address or a masked key).
/// The probes run at the same time, each with its own deadline.
/// Open DATA-driven CLI account descriptor loaded from canonical
/// `tools/route-model-calls/read-data/agent-harnesses.json` (`account_check` rows).
/// Zero closed enum cases: adding a harness account check is purely a DATA edit.
public struct AgentCLI: RawRepresentable, Hashable, Sendable, Codable, Identifiable {
    public let rawValue: String
    public var id: String { rawValue }

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    // Well-known DATA row keys (open identifiers, not a closed enum).
    public static let codex = AgentCLI(rawValue: "codex")
    public static let claude = AgentCLI(rawValue: "claude")
    public static let antigravity = AgentCLI(rawValue: "antigravity")

    /// All account-check CLIs loaded from canonical `agent-harnesses.json` DATA.
    public static var allCases: [AgentCLI] {
        let defs = HarnessCatalog.load()
        let rows = defs.compactMap { def -> (String, AccountCheckSpec)? in
            guard let spec = def.accountCheck else { return nil }
            return (spec.cardID, spec)
        }
        if !rows.isEmpty {
            return rows.map { AgentCLI(rawValue: $0.0) }
        }
        let cardKeys = AgentCards.rows.keys.sorted()
        return cardKeys.isEmpty ? [.codex, .claude, .antigravity] : cardKeys.map { AgentCLI(rawValue: $0) }
    }

    private var harnessEntry: HarnessDefinition? {
        HarnessCatalog.load().first { def in
            def.accountCheck?.cardID == rawValue || def.id == rawValue
        }
    }

    private var spec: AccountCheckSpec? {
        harnessEntry?.accountCheck
    }

    /// Canonical harness ID in `agent-harnesses.json`.
    public var harnessID: String {
        harnessEntry?.id ?? rawValue
    }

    /// Provider logo key from DATA.
    public var providerKey: String {
        spec?.providerKey ?? harnessEntry?.provider ?? rawValue
    }

    /// Human-facing display name from DATA.
    public var displayName: String {
        spec?.displayName ?? harnessEntry?.name ?? accountName
    }

    /// The executable's file name.
    public var binary: String {
        spec?.binary ?? harnessEntry?.binaries.first ?? rawValue
    }

    /// The CLI's own sign-in check. Never a login, never an interactive prompt.
    public var statusArguments: [String] {
        spec?.statusArgs ?? harnessEntry?.statusArgs ?? []
    }

    /// This CLI's card text: a row of agent-accounts.json (the app's data), never a string in code.
    public var card: AgentCard { AgentCards.rows[rawValue] ?? AgentCard(account_name: rawValue, button_title: "", card_line: "") }

    /// What the account is called on the card.
    public var accountName: String { card.account_name }

    /// An explicit path for this CLI (absolute; nothing else is tried).
    public var explicitVariable: String? { spec?.explicitEnv }

    /// What the card's button does.
    public var route: AgentRoute {
        guard let spec else { return .manual(accountName) }
        if spec.routeKind == "provider" {
            return .provider(spec.routeTarget)
        }
        return .manual(spec.routeTarget)
    }

    /// The card's one line under "Signed in on this Mac".
    public var cardLine: String { card.card_line }

    /// The card's button.
    public var buttonTitle: String { card.button_title }

    /// Status output -> a category. The text itself is never kept.
    public func classify(exitCode: Int32, output: String) -> AgentAccount {
        let classifier = spec?.classifier ?? "exit_zero"
        switch classifier {
        case "chatgpt_plan":
            switch ChatGPTPlan.classify(exitCode: exitCode, output: output) {
            case .chatgpt: return .signedIn
            case .apiKey: return .apiKeyOnly
            case .signedOut: return .signedOut
            default: return .unknown
            }
        case "json_logged_in":
            guard exitCode == 0 else { return .signedOut }
            guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"),
                  let data = String(output[start...end]).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let loggedIn = obj["loggedIn"] as? Bool
            else { return .unknown }
            return loggedIn ? .signedIn : .signedOut
        default:
            return exitCode == 0 ? .signedIn : .signedOut
        }
    }
}

/// DATA contract for per-harness CLI sign-in status probes in `agent-harnesses.json`.
public struct AccountCheckSpec: Codable, Sendable, Equatable {
    public var cardID: String
    public var binary: String
    public var statusArgs: [String]
    public var explicitEnv: String?
    public var routeKind: String
    public var routeTarget: String
    public var classifier: String
    public var providerKey: String?
    public var displayName: String?

    enum CodingKeys: String, CodingKey {
        case cardID = "card_id"
        case binary
        case statusArgs = "status_args"
        case explicitEnv = "explicit_env"
        case routeKind = "route_kind"
        case routeTarget = "route_target"
        case classifier
        case providerKey = "provider_key"
        case displayName = "display_name"
    }
}

/// What the card's button does.
public enum AgentRoute: Equatable, Sendable {
    /// Switch to this provider now (no key needed).
    case provider(String)
    /// Open Configure manually with this provider's key field.
    case manual(String)
}

public enum AgentAccount: Equatable, Sendable {
    case checking, missing, signedIn, apiKeyOnly, signedOut, unknown, timedOut

    /// Shown under "Signed in on this Mac".
    public var signedIn: Bool { self == .signedIn }
}

/// Runs a short status command and keeps at most `limit` bytes of its output.
///
/// The CLI starts in a process group of its own (posix_spawn with
/// POSIX_SPAWN_SETPGROUP), so a timeout stops the whole group: a child it
/// left behind is stopped too, as `run_status` does in src/xdive/accounts.py.
/// No other descriptor of this app reaches it (POSIX_SPAWN_CLOEXEC_DEFAULT).
public enum CLIProbe {
    public struct Result: Equatable, Sendable {
        public var exitCode: Int32
        public var output: String
    }

    /// nil when it could not start or ran past `timeout` (its whole process
    /// group is then stopped). `onStart` gets the process id (tests).
    public static func run(_ executable: String, _ arguments: [String], environment: [String: String],
                           directory: String, timeout: TimeInterval, limit: Int = 64 * 1024,
                           onStart: (pid_t) -> Void = { _ in }) -> Result? {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return nil }
        let (readEnd, writeEnd) = (fds[0], fds[1])

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 2)
        posix_spawn_file_actions_addchdir_np(&actions, directory)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setpgroup(&attr, 0)  // a new group led by the CLI
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        posix_spawnattr_setsigmask(&attr, &none)
        posix_spawnattr_setsigdefault(&attr, &all)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK
                                                | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT))

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable, &actions, &attr, argv, envp)
        close(writeEnd)
        guard spawned == 0 else {
            close(readEnd)
            return nil
        }
        onStart(pid)

        // Read until EOF (every holder of the pipe gone), and wait for the exit, on their own threads.
        let lock = NSLock()
        var buffer = Data()
        let eof = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)
        var status: Int32 = 0
        Thread.detachNewThread {
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(readEnd, &chunk, chunk.count)
                if n > 0 {
                    lock.lock()
                    if buffer.count < limit { buffer.append(contentsOf: chunk[0..<min(n, limit - buffer.count)]) }
                    lock.unlock()
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            close(readEnd)
            eof.signal()
        }
        Thread.detachNewThread {
            var s: Int32 = 0
            while waitpid(pid, &s, 0) == -1 && errno == EINTR {}
            lock.lock()
            status = s
            lock.unlock()
            ended.signal()
        }

        if ended.wait(timeout: .now() + timeout) == .timedOut {
            stopGroup(pid, waitingFor: ended)
            _ = eof.wait(timeout: .now() + 1)
            return nil
        }
        // Exited. A child it left behind may still hold the pipe: give it a
        // moment, then stop the group so nothing stays running.
        if eof.wait(timeout: .now() + 0.3) == .timedOut {
            killpg(pid, SIGKILL)
            _ = eof.wait(timeout: .now() + 1)
        }
        lock.lock()
        defer { lock.unlock() }
        let exited = status & 0x7f == 0
        return Result(exitCode: exited ? (status >> 8) & 0xff : 128 + (status & 0x7f),
                      output: String(decoding: buffer, as: UTF8.self))
    }

    /// SIGKILL to the whole group while its leader is not reaped yet (so the
    /// group id cannot belong to anything else), then wait for the leader.
    static func stopGroup(_ pid: pid_t, waitingFor ended: DispatchSemaphore) {
        if killpg(pid, SIGKILL) != 0 { kill(pid, SIGKILL) }
        _ = ended.wait(timeout: .now() + 1)
    }
}

public enum AgentAccounts {
    /// Seconds each status command may take. A CLI that hangs (a network
    /// check, a prompt) becomes `.timedOut` and never holds up the others.
    public static let timeout: TimeInterval = 5

    /// The first trusted executable for `cli`, as `ChatGPTPlan.find` does for Codex.
    public static func find(_ cli: AgentCLI, path: String?, home: String, explicit: String? = nil,
                            nvmBins: [String] = [], cwd: String? = FileManager.default.currentDirectoryPath,
                            isTrusted: (String) -> Bool) -> String? {
        if let explicit, !explicit.trimmingCharacters(in: .whitespaces).isEmpty {
            let p = (explicit as NSString).expandingTildeInPath
            return p.hasPrefix("/") && isTrusted(p) ? p : nil
        }
        var seen = Set<String>()
        for dir in ChatGPTPlan.candidateDirectories(home: home, nvmBins: nvmBins)
            + ChatGPTPlan.pathDirectories(path, cwd: cwd)
        where dir.hasPrefix("/") && seen.insert(dir).inserted {
            let candidate = (dir as NSString).appendingPathComponent(cli.binary)
            if isTrusted(candidate) { return candidate }
        }
        return nil
    }

    /// Environment variables a CLI keeps besides `ChatGPTPlan.childEnvironment`'s:
    /// where it keeps its own settings. Never a key.
    static let configVariables = ["CLAUDE_CONFIG_DIR"]

    /// The status of one CLI: find it, run its status command, classify.
    public static func check(_ cli: AgentCLI, env: [String: String], home: String, nvmBins: [String] = [],
                             timeout: TimeInterval = timeout,
                             isTrusted: (String) -> Bool = { ChatGPTPlan.trustedExecutable($0) }) -> AgentAccount {
        let explicit = cli.explicitVariable.flatMap { env[$0] }
        guard let exe = find(cli, path: env["PATH"], home: home, explicit: explicit, nvmBins: nvmBins, isTrusted: isTrusted)
        else { return .missing }
        var child = ChatGPTPlan.childEnvironment(env, codex: exe, home: home, nvmBins: nvmBins)
        for k in configVariables { if let v = env[k] { child[k] = v } }
        guard let r = CLIProbe.run(exe, cli.statusArguments, environment: child, directory: home, timeout: timeout)
        else { return .timedOut }
        return cli.classify(exitCode: r.exitCode, output: r.output)
    }

    /// Every CLI at once; returns when all answered or ran out of time.
    public static func detect(_ clis: [AgentCLI] = AgentCLI.allCases, env: [String: String], home: String,
                              nvmBins: [String] = [], timeout: TimeInterval = timeout,
                              isTrusted: @escaping @Sendable (String) -> Bool = { ChatGPTPlan.trustedExecutable($0) })
        -> [AgentCLI: AgentAccount] {
        let lock = NSLock()
        let group = DispatchGroup()
        var out: [AgentCLI: AgentAccount] = [:]
        // One thread each, so a busy queue never runs them one after another.
        for cli in clis {
            group.enter()
            Thread.detachNewThread {
                let r = check(cli, env: env, home: home, nvmBins: nvmBins, timeout: timeout, isTrusted: isTrusted)
                lock.lock()
                out[cli] = r
                lock.unlock()
                group.leave()
            }
        }
        group.wait()
        return out
    }

    /// The cards under "Signed in on this Mac", in a fixed order.
    public static func signedIn(_ found: [AgentCLI: AgentAccount]) -> [AgentCLI] {
        AgentCLI.allCases.filter { found[$0]?.signedIn == true }
    }
}

// MARK: - V80-7 Universal Agent Harnesses & BYO Models/Providers (DATA-driven)

/// One agent harness row loaded from canonical `route-model-calls/read-data/agent-harnesses.json`.
public struct HarnessDefinition: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var provider: String?
    public var category: String
    public var binaries: [String]
    public var appBundles: [String]
    public var protocols: [String]
    public var statusArgs: [String]
    public var connectHint: String
    public var defaultSocketEnv: String?
    public var accountCheck: AccountCheckSpec?

    enum CodingKeys: String, CodingKey {
        case id, name, provider, category, binaries, protocols
        case appBundles = "app_bundles"
        case statusArgs = "status_args"
        case connectHint = "connect_hint"
        case defaultSocketEnv = "default_socket_env"
        case accountCheck = "account_check"
    }

    public init(id: String, name: String, provider: String? = nil, category: String, binaries: [String] = [],
                appBundles: [String] = [], protocols: [String] = ["mcp"],
                statusArgs: [String] = [], connectHint: String = "",
                defaultSocketEnv: String? = nil, accountCheck: AccountCheckSpec? = nil) {
        self.id = id
        self.name = name
        self.provider = provider
        self.category = category
        self.binaries = binaries
        self.appBundles = appBundles
        self.protocols = protocols
        self.statusArgs = statusArgs
        self.connectHint = connectHint
        self.defaultSocketEnv = defaultSocketEnv
        self.accountCheck = accountCheck
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        category = try c.decodeIfPresent(String.self, forKey: .category) ?? "protocol"
        binaries = try c.decodeIfPresent([String].self, forKey: .binaries) ?? []
        appBundles = try c.decodeIfPresent([String].self, forKey: .appBundles) ?? []
        protocols = try c.decodeIfPresent([String].self, forKey: .protocols) ?? ["mcp"]
        statusArgs = try c.decodeIfPresent([String].self, forKey: .statusArgs) ?? []
        connectHint = try c.decodeIfPresent(String.self, forKey: .connectHint) ?? ""
        defaultSocketEnv = try c.decodeIfPresent(String.self, forKey: .defaultSocketEnv)
        accountCheck = try c.decodeIfPresent(AccountCheckSpec.self, forKey: .accountCheck)
    }
}

/// Non-invasive probe result for one agent harness.
public struct HarnessStatus: Sendable, Equatable, Identifiable {
    public var id: String { definition.id }
    public var definition: HarnessDefinition
    public var installed: Bool
    public var connectMode: String
    public var detectedBinary: String?
    public var detectedApp: String?
    public var socketConfigured: Bool

    public init(definition: HarnessDefinition, installed: Bool, connectMode: String,
                detectedBinary: String? = nil, detectedApp: String? = nil,
                socketConfigured: Bool = false) {
        self.definition = definition
        self.installed = installed
        self.connectMode = connectMode
        self.detectedBinary = detectedBinary
        self.detectedApp = detectedApp
        self.socketConfigured = socketConfigured
    }
}

/// DATA-driven universal agent harness catalog & non-invasive prober.
/// Reads `agent-harnesses.json` staged from canonical `tools/route-model-calls/read-data/`.
/// Never executes binaries and never reads credentials.
public enum HarnessCatalog {
    public static let fileName = "agent-harnesses.json"

    private struct CatalogFile: Codable {
        var harnesses: [HarnessDefinition]
    }

    public static func decode(_ data: Data) throws -> [HarnessDefinition] {
        if let wrapped = try? JSONDecoder().decode(CatalogFile.self, from: data) {
            return wrapped.harnesses
        }
        return try JSONDecoder().decode([HarnessDefinition].self, from: data)
    }

    public static func candidateURLs(
        bundlePath: String = Bundle.main.bundlePath,
        resourceURL: URL? = Bundle.main.resourceURL,
        env: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory()
    ) -> [URL] {
        var urls: [URL] = []
        let relPath = "tools/route-model-calls/read-data/\(fileName)"
        if let explicit = env["XDIVE_HARNESS_CATALOG"], !explicit.trimmingCharacters(in: .whitespaces).isEmpty {
            urls.append(URL(fileURLWithPath: explicit))
        }
        if bundlePath.hasPrefix("/") {
            urls.append(URL(fileURLWithPath: bundlePath)
                .appendingPathComponent("Contents/Resources/brain/\(relPath)"))
        }
        if let resourceURL {
            urls.append(resourceURL.appendingPathComponent("brain/\(relPath)"))
            urls.append(resourceURL.appendingPathComponent(fileName))
        }
        if let reg = env["XDIVE_TOOL_REGISTRY"] ?? XdiveDataMove.legacyEnv("TOOL_REGISTRY", in: env), !reg.trimmingCharacters(in: .whitespaces).isEmpty {
            urls.append(URL(fileURLWithPath: reg).appendingPathComponent(relPath))
        }
        for start in [URL(fileURLWithPath: FileManager.default.currentDirectoryPath), URL(fileURLWithPath: bundlePath)] {
            var dir = start.standardizedFileURL
            for _ in 0..<10 {
                let candidate = dir.appendingPathComponent(relPath)
                if !urls.contains(candidate) {
                    urls.append(candidate)
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        urls.append(URL(fileURLWithPath: "/Applications/xdive.app/Contents/Resources/brain/\(relPath)"))
        urls.append(URL(fileURLWithPath: home).appendingPathComponent("Applications/xdive.app/Contents/Resources/brain/\(relPath)"))
        return urls
    }

    public static func load(from urls: [URL] = candidateURLs()) -> [HarnessDefinition] {
        for url in urls {
            if let data = try? Data(contentsOf: url), let rows = try? decode(data), !rows.isEmpty {
                return rows
            }
        }
        return []
    }

    /// Loads canonical `agent-harnesses.json` DATA (zero duplicated hardcoded Swift fallback table).
    public static func loadOrDefault(from urls: [URL] = candidateURLs()) -> [HarnessDefinition] {
        load(from: urls)
    }

    public static func defaultExecutableCheck(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    public static func defaultAppBundleCheck(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Probes all definitions non-invasively for installed binaries, macOS `.app` bundles,
    /// and configured socket environment variables.
    public static func probe(
        _ definitions: [HarnessDefinition] = loadOrDefault(),
        env: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory(),
        nvmBins: [String] = [],
        appsDirs: [String]? = nil,
        isExecutable: (String) -> Bool = defaultExecutableCheck,
        isAppBundle: (String) -> Bool = defaultAppBundleCheck
    ) -> [HarnessStatus] {
        var searchDirs: [String] = []
        var seenDirs = Set<String>()
        for dir in ChatGPTPlan.candidateDirectories(home: home, nvmBins: nvmBins)
            + ChatGPTPlan.pathDirectories(env["PATH"], cwd: nil)
        where dir.hasPrefix("/") && seenDirs.insert(dir).inserted {
            searchDirs.append(dir)
        }

        let appSearchDirs: [String] = (appsDirs ?? ["/Applications", (home as NSString).appendingPathComponent("Applications")])
            .filter { $0.hasPrefix("/") }

        return definitions.map { def in
            var detectedBinary: String?
            for bin in def.binaries where !bin.isEmpty && !bin.contains("/") {
                for dir in searchDirs {
                    let candidate = (dir as NSString).appendingPathComponent(bin)
                    if isExecutable(candidate) {
                        detectedBinary = candidate
                        break
                    }
                }
                if detectedBinary != nil { break }
            }

            var detectedApp: String?
            for app in def.appBundles where !app.isEmpty && !app.contains("/") {
                for dir in appSearchDirs {
                    let candidate = (dir as NSString).appendingPathComponent(app)
                    if isAppBundle(candidate) {
                        detectedApp = candidate
                        break
                    }
                }
                if detectedApp != nil { break }
            }

            let socketConfigured: Bool = {
                guard let key = def.defaultSocketEnv, !key.isEmpty, let val = env[key] else { return false }
                return !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }()

            let installed = detectedBinary != nil || detectedApp != nil || socketConfigured
            let connectMode: String
            if socketConfigured {
                connectMode = "unix-socket"
            } else if installed || def.category == "protocol" {
                connectMode = def.protocols.first ?? "mcp"
            } else {
                connectMode = "not-installed"
            }

            return HarnessStatus(
                definition: def,
                installed: installed,
                connectMode: connectMode,
                detectedBinary: detectedBinary,
                detectedApp: detectedApp,
                socketConfigured: socketConfigured
            )
        }
    }

    /// Optional on-device model runtimes (Ollama, Apple MLX) surfaced alongside installed agent harnesses.
    public static let localRuntimeDefinitions: [HarnessDefinition] = [
        HarnessDefinition(
            id: "ollama",
            name: "Ollama",
            category: "local",
            binaries: ["ollama"],
            appBundles: ["Ollama.app"],
            protocols: ["openai-compat"],
            connectHint: "Runs local models privately on this Mac via Ollama."
        ),
        HarnessDefinition(
            id: "mlx",
            name: "MLX",
            category: "local",
            binaries: ["mlx_lm.server", "mlx_lm"],
            appBundles: [],
            protocols: ["openai-compat"],
            connectHint: "Runs Apple Silicon local models via MLX."
        ),
    ]

    /// Non-invasively detects all locally installed harnesses (and optional local model runtimes) on this Mac.
    public static func detectInstalled(
        _ definitions: [HarnessDefinition]? = nil,
        includeLocalRuntimes: Bool = true,
        env: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory(),
        nvmBins: [String] = [],
        appsDirs: [String]? = nil,
        isExecutable: (String) -> Bool = defaultExecutableCheck,
        isAppBundle: (String) -> Bool = defaultAppBundleCheck
    ) -> [HarnessStatus] {
        var defs = definitions ?? loadOrDefault()
        if includeLocalRuntimes {
            let existing = Set(defs.map(\.id))
            for runtime in localRuntimeDefinitions where !existing.contains(runtime.id) {
                defs.append(runtime)
            }
        }
        return probe(
            defs,
            env: env,
            home: home,
            nvmBins: nvmBins,
            appsDirs: appsDirs,
            isExecutable: isExecutable,
            isAppBundle: isAppBundle
        ).filter(\.installed)
    }
}

/// One BYO provider preset loaded from canonical `route-model-calls/read-data/byo-providers.json`.
public struct BYOProviderTemplate: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var kind: String
    public var defaultBaseURL: String
    public var apiStyle: String
    public var requiresAPIKey: Bool
    public var exampleModels: [String]
    public var license: String?
    public var notes: String?

    enum CodingKeys: String, CodingKey {
        case id, name, kind, license, notes
        case defaultBaseURL = "default_base_url"
        case apiStyle = "api_style"
        case requiresAPIKey = "requires_api_key"
        case exampleModels = "example_models"
    }

    public init(id: String, name: String, kind: String, defaultBaseURL: String,
                apiStyle: String, requiresAPIKey: Bool, exampleModels: [String] = [],
                license: String? = nil, notes: String? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.defaultBaseURL = defaultBaseURL
        self.apiStyle = apiStyle
        self.requiresAPIKey = requiresAPIKey
        self.exampleModels = exampleModels
        self.license = license
        self.notes = notes
    }
}

/// DATA-driven BYO model provider template catalog.
public enum BYOProviderCatalog {
    public static let fileName = "byo-providers.json"

    private struct CatalogFile: Codable {
        var providers: [BYOProviderTemplate]
    }

    public static func decode(_ data: Data) throws -> [BYOProviderTemplate] {
        if let wrapped = try? JSONDecoder().decode(CatalogFile.self, from: data) {
            return wrapped.providers
        }
        return try JSONDecoder().decode([BYOProviderTemplate].self, from: data)
    }

    public static func candidateURLs(
        bundlePath: String = Bundle.main.bundlePath,
        resourceURL: URL? = Bundle.main.resourceURL,
        env: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory()
    ) -> [URL] {
        var urls: [URL] = []
        let relPath = "tools/route-model-calls/read-data/\(fileName)"
        if bundlePath.hasPrefix("/") {
            urls.append(URL(fileURLWithPath: bundlePath)
                .appendingPathComponent("Contents/Resources/brain/\(relPath)"))
        }
        if let resourceURL {
            urls.append(resourceURL.appendingPathComponent("brain/\(relPath)"))
            urls.append(resourceURL.appendingPathComponent(fileName))
        }
        if let reg = env["XDIVE_TOOL_REGISTRY"] ?? XdiveDataMove.legacyEnv("TOOL_REGISTRY", in: env), !reg.trimmingCharacters(in: .whitespaces).isEmpty {
            urls.append(URL(fileURLWithPath: reg).appendingPathComponent(relPath))
        }
        for start in [URL(fileURLWithPath: FileManager.default.currentDirectoryPath), URL(fileURLWithPath: bundlePath)] {
            var dir = start.standardizedFileURL
            for _ in 0..<10 {
                let candidate = dir.appendingPathComponent(relPath)
                if !urls.contains(candidate) {
                    urls.append(candidate)
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        urls.append(URL(fileURLWithPath: "/Applications/xdive.app/Contents/Resources/brain/\(relPath)"))
        urls.append(URL(fileURLWithPath: home).appendingPathComponent("Applications/xdive.app/Contents/Resources/brain/\(relPath)"))
        return urls
    }

    public static func load(from urls: [URL] = candidateURLs()) -> [BYOProviderTemplate] {
        for url in urls {
            if let data = try? Data(contentsOf: url), let rows = try? decode(data), !rows.isEmpty {
                return rows
            }
        }
        return []
    }

    /// Canonical fallback provider presets matching `tools/route-model-calls/read-data/byo-providers.json`
    /// so featured quick-add presets remain available in standalone builds before the brain catalog is staged.
    public static let defaultTemplates: [BYOProviderTemplate] = [
        BYOProviderTemplate(id: "ollama", name: "Ollama", kind: "local", defaultBaseURL: "http://127.0.0.1:11434/v1", apiStyle: "openai-compatible", requiresAPIKey: false, exampleModels: ["qwen3:8b"]),
        BYOProviderTemplate(id: "mlx-local", name: "MLX Local", kind: "local", defaultBaseURL: "http://127.0.0.1:8080/v1", apiStyle: "openai-compatible", requiresAPIKey: false, exampleModels: ["mlx-community/Qwen4-35B-A3B-4bit", "mlx-community/Qwen3-8B-4bit"]),
        BYOProviderTemplate(id: "muse-glimmer-local", name: "Muse Glimmer 1.5 (30B Local)", kind: "local", defaultBaseURL: "http://127.0.0.1:8182/v1", apiStyle: "openai-compatible", requiresAPIKey: false, exampleModels: ["muse-glimmer-1.5-30b"], license: "Apache-2.0", notes: "1M context, computer-use + coding + vision"),
        BYOProviderTemplate(id: "openrouter", name: "OpenRouter", kind: "cloud", defaultBaseURL: "https://openrouter.ai/api/v1", apiStyle: "openai-compatible", requiresAPIKey: true, exampleModels: ["anthropic/claude-sonnet-4.5", "openai/gpt-5"]),
        BYOProviderTemplate(id: "groq", name: "Groq", kind: "cloud", defaultBaseURL: "https://api.groq.com/openai/v1", apiStyle: "openai-compatible", requiresAPIKey: true, exampleModels: ["qwen/qwen3-32b"]),
        BYOProviderTemplate(id: "deepseek", name: "DeepSeek", kind: "cloud", defaultBaseURL: "https://api.deepseek.com/v1", apiStyle: "openai-compatible", requiresAPIKey: true, exampleModels: ["deepseek-chat", "deepseek-reasoner"]),
        BYOProviderTemplate(id: "custom-openai-compatible", name: "Custom OpenAI-Compatible", kind: "custom", defaultBaseURL: "http://127.0.0.1:8080/v1", apiStyle: "openai-compatible", requiresAPIKey: false, exampleModels: ["my-custom-model"]),
    ]

    /// Loads `byo-providers.json` when staged, falling back to `defaultTemplates` otherwise.
    public static func loadOrDefault(from urls: [URL] = candidateURLs()) -> [BYOProviderTemplate] {
        let loaded = load(from: urls)
        return loaded.isEmpty ? defaultTemplates : loaded
    }
}

public enum BYOModelValidationError: Error, LocalizedError, Equatable, Sendable {
    case emptyDisplayName
    case emptyModelId
    case invalidModelId
    case invalidAPIStyle(String)
    case invalidBaseURL
    case embeddedCredentialsNotAllowed
    case nonLoopbackHTTPNotAllowed
    case invalidAPIKeyRef

    public var errorDescription: String? {
        switch self {
        case .emptyDisplayName:
            return "Display name is required."
        case .emptyModelId:
            return "Model ID is required."
        case .invalidModelId:
            return "Model ID must not contain whitespace or control characters."
        case .invalidAPIStyle(let style):
            return "Unsupported API style '\(style)'."
        case .invalidBaseURL:
            return "Base URL must be a valid https:// URL (or http:// on localhost / 127.0.0.1)."
        case .embeddedCredentialsNotAllowed:
            return "Base URL must not embed credentials."
        case .nonLoopbackHTTPNotAllowed:
            return "http:// is allowed only for loopback hosts (127.0.0.1, localhost, ::1); use https:// for remote endpoints."
        case .invalidAPIKeyRef:
            return "API key reference must be a safe Keychain account identifier."
        }
    }
}

/// One user-added BYO model/provider entry. Holds ONLY non-secret metadata + optional
/// opaque Keychain account ref (`apiKeyRef`); never stores plaintext API keys.
public struct BYOModelEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var displayName: String
    public var providerId: String
    public var baseURL: String
    public var modelId: String
    public var apiStyle: String
    public var apiKeyRef: String?
    public var enabled: Bool
    public var createdAt: String?
    public var updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, enabled
        case displayName = "display_name"
        case providerId = "provider_id"
        case baseURL = "base_url"
        case modelId = "model_id"
        case apiStyle = "api_style"
        case apiKeyRef = "api_key_ref"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public static let allowedAPIStyles: Set<String> = ["openai-compatible", "anthropic", "gemini"]

    public init(id: String = "", displayName: String, providerId: String = "custom-openai-compatible",
                baseURL: String, modelId: String, apiStyle: String = "openai-compatible",
                apiKeyRef: String? = nil, enabled: Bool = true,
                createdAt: String? = nil, updatedAt: String? = nil) {
        let resolvedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = resolvedId.isEmpty ? Self.makeId(providerId: providerId, modelId: modelId, displayName: displayName) : resolvedId
        self.displayName = displayName
        self.providerId = providerId
        self.baseURL = baseURL
        self.modelId = modelId
        self.apiStyle = apiStyle
        self.apiKeyRef = apiKeyRef
        self.enabled = enabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public static func slugify(_ raw: String, maxLength: Int = 64) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out = ""
        var prevDash = false
        for scalar in lowered.unicodeScalars {
            if (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57) {
                out.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
            if out.count >= maxLength { break }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out
    }

    public static func makeId(providerId: String, modelId: String, displayName: String) -> String {
        let base = slugify("\(providerId)-\(modelId.isEmpty ? displayName : modelId)", maxLength: 96)
        return base.isEmpty ? "custom-model" : base
    }

    /// Safe Keychain account identifier for a BYO model's API key (never plaintext secret).
    public static func makeKeychainAccount(for id: String) -> String {
        let clean = slugify(id, maxLength: 80).replacingOccurrences(of: "-", with: "_").uppercased()
        return "BYO_API_KEY_\(clean.isEmpty ? "CUSTOM" : clean)"
    }

    /// True ONLY for loopback hosts (`localhost`, `127.0.0.0/8`, `::1`, `::ffff:127.x.y.z`).
    public static func isLoopbackHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") { host.removeLast() }
        if host == "localhost" || host == "::1" { return true }
        if host.hasPrefix("::ffff:") {
            return isIPv4Loopback(String(host.dropFirst("::ffff:".count)))
        }
        return isIPv4Loopback(host)
    }

    private static func isIPv4Loopback(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.allSatisfy({ $0.isASCII && $0.isNumber }), let v = Int(p), (0...255).contains(v) else {
                return false
            }
            octets.append(v)
        }
        return octets[0] == 127
    }

    public func validated() -> Result<BYOModelEntry, BYOModelValidationError> {
        let cleanName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, cleanName.count <= 120 else { return .failure(.emptyDisplayName) }

        let cleanModel = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty, cleanModel.count <= 200 else { return .failure(.emptyModelId) }
        if cleanModel.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || $0.value < 0x20 }) {
            return .failure(.invalidModelId)
        }

        let cleanStyle = apiStyle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.allowedAPIStyles.contains(cleanStyle) else {
            return .failure(.invalidAPIStyle(cleanStyle))
        }

        let cleanURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: cleanURL),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty else {
            return .failure(.invalidBaseURL)
        }
        if components.user != nil || components.password != nil {
            return .failure(.embeddedCredentialsNotAllowed)
        }
        if scheme == "http" {
            guard Self.isLoopbackHost(host) else {
                return .failure(.nonLoopbackHTTPNotAllowed)
            }
        } else if scheme != "https" {
            return .failure(.invalidBaseURL)
        }

        var normalizedURL = cleanURL
        while normalizedURL.hasSuffix("/") { normalizedURL.removeLast() }

        let cleanKeyRef: String?
        if let rawRef = apiKeyRef?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRef.isEmpty {
            let validRef = rawRef.count <= 128 && rawRef.unicodeScalars.enumerated().allSatisfy { idx, s in
                let isAlphaNum = (s.value >= 65 && s.value <= 90) || (s.value >= 97 && s.value <= 122) || (s.value >= 48 && s.value <= 57)
                if idx == 0 { return isAlphaNum }
                return isAlphaNum || s == "." || s == "_" || s == ":" || s == "-"
            }
            guard validRef else { return .failure(.invalidAPIKeyRef) }
            cleanKeyRef = rawRef
        } else {
            cleanKeyRef = nil
        }

        let cleanProvider = Self.slugify(providerId, maxLength: 64)
        let resolvedProvider = cleanProvider.isEmpty ? "custom-openai-compatible" : cleanProvider
        let cleanId = Self.slugify(id, maxLength: 96)
        let resolvedId = cleanId.isEmpty ? Self.makeId(providerId: resolvedProvider, modelId: cleanModel, displayName: cleanName) : cleanId

        return .success(BYOModelEntry(
            id: resolvedId,
            displayName: cleanName,
            providerId: resolvedProvider,
            baseURL: normalizedURL,
            modelId: cleanModel,
            apiStyle: cleanStyle,
            apiKeyRef: cleanKeyRef,
            enabled: enabled,
            createdAt: createdAt,
            updatedAt: updatedAt
        ))
    }
}

/// Persistent file store for user-added BYO models (`~/.xdive/byo-models.json`, 0600).
/// Stores ONLY non-secret model entries; API keys stay strictly in macOS Keychain.
public struct BYOModelStore: Sendable {
    public let url: URL

    private struct StoreFile: Codable {
        var schema_version: Int = 1
        var models: [BYOModelEntry]
    }

    public init(url: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".xdive/byo-models.json")) {
        self.url = url
    }

    public func load() -> [BYOModelEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        if let wrapped = try? JSONDecoder().decode(StoreFile.self, from: data) {
            return wrapped.models
        }
        return (try? JSONDecoder().decode([BYOModelEntry].self, from: data)) ?? []
    }

    public func save(_ entries: [BYOModelEntry]) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(StoreFile(schema_version: 1, models: entries))
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        try data.write(to: tmp, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }

    @discardableResult
    public func upsert(_ entry: BYOModelEntry, now: Date = Date()) throws -> [BYOModelEntry] {
        let normalized: BYOModelEntry
        switch entry.validated() {
        case .success(let valid): normalized = valid
        case .failure(let err): throw err
        }

        let stamp = ISO8601DateFormatter().string(from: now)
        var models = load()
        if let idx = models.firstIndex(where: { $0.id == normalized.id }) {
            var updated = normalized
            updated.createdAt = models[idx].createdAt ?? stamp
            updated.updatedAt = stamp
            models[idx] = updated
        } else {
            var created = normalized
            created.createdAt = normalized.createdAt ?? stamp
            created.updatedAt = stamp
            models.append(created)
        }
        try save(models)
        return models
    }

    @discardableResult
    public func setEnabled(id: String, enabled: Bool, now: Date = Date()) throws -> [BYOModelEntry] {
        var models = load()
        guard let idx = models.firstIndex(where: { $0.id == id }) else { return models }
        models[idx].enabled = enabled
        models[idx].updatedAt = ISO8601DateFormatter().string(from: now)
        try save(models)
        return models
    }

    @discardableResult
    public func remove(id: String) throws -> [BYOModelEntry] {
        var models = load()
        models.removeAll { $0.id == id }
        try save(models)
        return models
    }
}
