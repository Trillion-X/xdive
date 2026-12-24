import Foundation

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
    public var capabilities: [String]?
    /// Its AI can run commands.
    public var hasShell: Bool { capabilities?.contains("cli_exec") == true }

    enum CodingKeys: String, CodingKey {
        case id, name, provider, category, binaries, protocols, capabilities
        case appBundles = "app_bundles"
        case statusArgs = "status_args"
        case connectHint = "connect_hint"
        case defaultSocketEnv = "default_socket_env"
    }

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
        category = try c.decodeIfPresent(String.self, forKey: .category) ?? "protocol"
        binaries = try c.decodeIfPresent([String].self, forKey: .binaries) ?? []
        appBundles = try c.decodeIfPresent([String].self, forKey: .appBundles) ?? []
        protocols = try c.decodeIfPresent([String].self, forKey: .protocols) ?? ["mcp"]
        statusArgs = try c.decodeIfPresent([String].self, forKey: .statusArgs) ?? []
        connectHint = try c.decodeIfPresent(String.self, forKey: .connectHint) ?? ""
        defaultSocketEnv = try c.decodeIfPresent(String.self, forKey: .defaultSocketEnv)
        capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities)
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
        BYOProviderTemplate(id: "mlx-local", name: "MLX Local", kind: "local", defaultBaseURL: "http://127.0.0.1:8080/v1", apiStyle: "openai-compatible", requiresAPIKey: false, exampleModels: ["mlx-community/Qwen3-8B-4bit"]),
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
