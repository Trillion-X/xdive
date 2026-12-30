import Foundation

/// One agent harness row loaded from canonical `route-model-calls/read-data/agent-harnesses.json`.
public struct HarnessDefinition: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var provider: String?
    public var aliases: [String]?
    public var category: String
    public var binaries: [String]
    public var appBundles: [String]
    public var protocols: [String]
    public var statusArgs: [String]
    public var connectHint: String
    public var defaultSocketEnv: String?
    public var capabilities: [String]?
    /// It can be asked one question without any of its tools, so it can sort new chats.
    public private(set) var canSortChats = false
    /// Its AI can run commands.
    public var hasShell: Bool { capabilities?.contains("cli_exec") == true }

    enum CodingKeys: String, CodingKey {
        case id, name, provider, aliases, category, binaries, protocols, capabilities
        case appBundles = "app_bundles"
        case statusArgs = "status_args"
        case connectHint = "connect_hint"
        case defaultSocketEnv = "default_socket_env"
    }

    private enum OnlyWhetherItIsThere: String, CodingKey { case ask }

    public init(id: String, name: String, provider: String? = nil, category: String, binaries: [String] = [],
                appBundles: [String] = [], protocols: [String] = ["mcp"],
                statusArgs: [String] = [], connectHint: String = "",
                defaultSocketEnv: String? = nil) {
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
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        aliases = try c.decodeIfPresent([String].self, forKey: .aliases)
        category = try c.decodeIfPresent(String.self, forKey: .category) ?? "protocol"
        binaries = try c.decodeIfPresent([String].self, forKey: .binaries) ?? []
        appBundles = try c.decodeIfPresent([String].self, forKey: .appBundles) ?? []
        protocols = try c.decodeIfPresent([String].self, forKey: .protocols) ?? ["mcp"]
        statusArgs = try c.decodeIfPresent([String].self, forKey: .statusArgs) ?? []
        connectHint = try c.decodeIfPresent(String.self, forKey: .connectHint) ?? ""
        defaultSocketEnv = try c.decodeIfPresent(String.self, forKey: .defaultSocketEnv)
        capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities)
        canSortChats = try decoder.container(keyedBy: OnlyWhetherItIsThere.self).contains(.ask)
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
        // The usual install folders come before PATH, so an earlier PATH folder can't shadow a normal install.
        let usual = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.npm-global/bin",
                     "\(home)/.bun/bin", "\(home)/.volta/bin", "\(home)/.cargo/bin"] + nvmBins.sorted(by: >)
        for dir in usual + (env["PATH"] ?? "").split(separator: ":").map(String.init)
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
