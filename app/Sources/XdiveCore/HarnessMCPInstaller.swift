import Foundation

/// Reads and writes real native pure-Rust `xdive-daemon mcp` (34+ tools) registrations across
/// local AI apps on this Mac. Every `Connect` / `Connect all` button in Onboarding & Settings
/// calls this directly so `Connected` always reflects real on-disk MCP configuration — never
/// fake UI state, and never legacy Python MCP.
///
/// Single source of truth: every harness ID, alias, MCP config path/targets, and config format
/// is loaded from canonical DATA (`tools/route-model-calls/read-data/agent-harnesses.json`,
/// shared with Rust `bootstrap-workspace` and `harness_attach.rs`).
public enum HarnessMCPInstaller {
    public struct InstallOutcome: Equatable, Sendable {
        public let harnessID: String
        public let connected: Bool
        public let configPath: String?
        public let configPaths: [String]
        public let note: String?

        public init(
            harnessID: String,
            connected: Bool,
            configPath: String?,
            configPaths: [String] = [],
            note: String?
        ) {
            self.harnessID = harnessID
            self.connected = connected
            self.configPath = configPath
            self.configPaths = configPaths.isEmpty ? (configPath.map { [$0] } ?? []) : configPaths
            self.note = note
        }
    }

    public struct MCPConfigSpec: Codable, Equatable, Sendable {
        public let configPath: String
        public let targets: [String]?
        public let format: String
        public let serversKey: String
        public let entryStyle: String
        public let autoAttach: Bool?

        enum CodingKeys: String, CodingKey {
            case configPath = "config_path"
            case targets
            case format
            case serversKey = "servers_key"
            case entryStyle = "entry_style"
            case autoAttach = "auto_attach"
        }

        public var allRelativePaths: [String] {
            var out: [String] = []
            if let targets {
                for t in targets where !t.isEmpty && !out.contains(t) {
                    out.append(t)
                }
            }
            if !configPath.isEmpty && !out.contains(configPath) {
                out.insert(configPath, at: 0)
            }
            return out
        }
    }

    public struct CatalogEntry: Codable, Equatable, Sendable {
        public let id: String
        public let aliases: [String]?
        public let name: String?
        public let mcpConfig: MCPConfigSpec?

        enum CodingKeys: String, CodingKey {
            case id
            case aliases
            case name
            case mcpConfig = "mcp_config"
        }
    }

    private struct CatalogDocument: Codable {
        let harnesses: [CatalogEntry]
    }

    private static let catalogRelPath = "tools/route-model-calls/read-data/agent-harnesses.json"
    public static let bundledDaemonPath = "/Applications/xdive.app/Contents/MacOS/xdive-daemon"
    public static let fallbackCommand = "xdive"
    public static let nativeMCPArgs = ["mcp"]

    /// Native pure-Rust 34-tool MCP stdio command (`xdive-daemon mcp`, fallback `xdive mcp`).
    public static func defaultMCPCommand(
        bundlePath: String = Bundle.main.bundlePath,
        home: String = NSHomeDirectory()
    ) -> (command: String, args: [String]) {
        let fm = FileManager.default
        if fm.isExecutableFile(atPath: bundledDaemonPath) {
            return (bundledDaemonPath, nativeMCPArgs)
        }
        let inBundle = (bundlePath as NSString).appendingPathComponent("Contents/MacOS/xdive-daemon")
        if bundlePath.hasPrefix("/"), fm.isExecutableFile(atPath: inBundle) {
            return (inBundle, nativeMCPArgs)
        }
        let userApp = (home as NSString).appendingPathComponent("Applications/xdive.app/Contents/MacOS/xdive-daemon")
        if fm.isExecutableFile(atPath: userApp) {
            return (userApp, nativeMCPArgs)
        }
        return (fallbackCommand, nativeMCPArgs)
    }

    /// Locate canonical `tools/route-model-calls/read-data/agent-harnesses.json` without hardcoded build paths.
    public static func resolveCatalogURL(
        explicitPath: String? = nil,
        bundlePath: String = Bundle.main.bundlePath
    ) -> URL? {
        let fm = FileManager.default
        if let explicit = explicitPath, !explicit.isEmpty, fm.fileExists(atPath: explicit) {
            return URL(fileURLWithPath: explicit)
        }
        let env = ProcessInfo.processInfo.environment
        if let envCatalog = env["XDIVE_HARNESS_CATALOG"], !envCatalog.isEmpty, fm.fileExists(atPath: envCatalog) {
            return URL(fileURLWithPath: envCatalog)
        }
        if let envReg = env["XDIVE_TOOL_REGISTRY"] ?? env["TOOL_REGISTRY_DIR"], !envReg.isEmpty {
            let candidate = (envReg as NSString).appendingPathComponent(catalogRelPath)
            if fm.fileExists(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        let bundledInMain = (bundlePath as NSString)
            .appendingPathComponent("Contents/Resources/brain/\(catalogRelPath)")
        if bundlePath.hasPrefix("/"), fm.fileExists(atPath: bundledInMain) {
            return URL(fileURLWithPath: bundledInMain)
        }
        // Checkout / swift test discovery: walk up from cwd and bundle URL.
        for startURL in [URL(fileURLWithPath: fm.currentDirectoryPath), URL(fileURLWithPath: bundlePath)] {
            var dir = startURL.standardizedFileURL
            for _ in 0..<10 {
                let candidate = dir.appendingPathComponent(catalogRelPath)
                if fm.fileExists(atPath: candidate.path) {
                    return candidate
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        let installedApp = "/Applications/xdive.app/Contents/Resources/brain/\(catalogRelPath)"
        if fm.fileExists(atPath: installedApp) {
            return URL(fileURLWithPath: installedApp)
        }
        return nil
    }

    /// Load canonical harness entries from `agent-harnesses.json`.
    public static func loadCatalog(
        catalogPath: String? = nil,
        bundlePath: String = Bundle.main.bundlePath
    ) -> [CatalogEntry] {
        guard let url = resolveCatalogURL(explicitPath: catalogPath, bundlePath: bundlePath),
              let data = try? Data(contentsOf: url),
              let doc = try? JSONDecoder().decode(CatalogDocument.self, from: data) else {
            return []
        }
        return doc.harnesses
    }

    /// Look up the canonical `MCPConfigSpec` for a harness ID or alias from DATA.
    public static func spec(
        for harnessID: String,
        catalogPath: String? = nil,
        bundlePath: String = Bundle.main.bundlePath
    ) -> MCPConfigSpec? {
        let needle = harnessID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        for entry in loadCatalog(catalogPath: catalogPath, bundlePath: bundlePath) {
            guard let cfg = entry.mcpConfig else { continue }
            if entry.id.lowercased() == needle {
                return cfg
            }
            if let aliases = entry.aliases, aliases.contains(where: { $0.lowercased() == needle }) {
                return cfg
            }
        }
        return nil
    }

    /// Primary config file path on disk for a supported harness ID (loaded from DATA).
    public static func configPath(
        for harnessID: String,
        home: String = NSHomeDirectory(),
        catalogPath: String? = nil
    ) -> String? {
        configPaths(for: harnessID, home: home, catalogPath: catalogPath).first
    }

    /// All config file paths on disk for a harness (supports multi-target harnesses such as Antigravity).
    public static func configPaths(
        for harnessID: String,
        home: String = NSHomeDirectory(),
        catalogPath: String? = nil
    ) -> [String] {
        guard let cfg = spec(for: harnessID, catalogPath: catalogPath) else {
            return []
        }
        return cfg.allRelativePaths.map { (home as NSString).appendingPathComponent($0) }
    }

    /// Truthful disk check: returns true only if `xdive` MCP is registered in all target config files.
    public static func isConnected(
        harnessID: String,
        home: String = NSHomeDirectory(),
        catalogPath: String? = nil
    ) -> Bool {
        guard let cfg = spec(for: harnessID, catalogPath: catalogPath) else {
            return false
        }
        let paths = cfg.allRelativePaths.map { (home as NSString).appendingPathComponent($0) }
        guard !paths.isEmpty else { return false }
        return paths.allSatisfy { isTargetConnected(path: $0, cfg: cfg) }
    }

    private static func isTargetConnected(path: String, cfg: MCPConfigSpec) -> Bool {
        guard FileManager.default.fileExists(atPath: path) else {
            return false
        }
        switch cfg.format.lowercased() {
        case "toml":
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
            return text.contains("[\(cfg.serversKey).xdive]") && !text.contains("xdive.cli")
        case "yaml":
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
            return text.contains("\(cfg.serversKey):") && text.contains("xdive:") && !text.contains("xdive.cli")
        default:
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return false
            }
            let servers = root[cfg.serversKey] as? [String: Any]
            guard let entry = servers?["xdive"] else { return false }
            if let entryData = try? JSONSerialization.data(withJSONObject: entry),
               let entryStr = String(data: entryData, encoding: .utf8),
               entryStr.contains("xdive.cli") {
                return false
            }
            return true
        }
    }

    /// Atomically installs the native pure-Rust `xdive-daemon mcp` server into every target config
    /// file for the harness, preserving all existing MCP servers and user settings, then reads back.
    @discardableResult
    public static func connect(
        harnessID: String,
        home: String = NSHomeDirectory(),
        commandOverride: (command: String, args: [String])? = nil,
        catalogPath: String? = nil
    ) -> InstallOutcome {
        guard let cfg = spec(for: harnessID, catalogPath: catalogPath) else {
            return InstallOutcome(harnessID: harnessID, connected: false, configPath: nil, note: "Uses live invite link")
        }
        let paths = cfg.allRelativePaths.map { (home as NSString).appendingPathComponent($0) }
        let cmdSpec = commandOverride ?? defaultMCPCommand(home: home)
        do {
            for path in paths {
                let url = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                switch cfg.format.lowercased() {
                case "toml":
                    try installToml(at: url, serversKey: cfg.serversKey, command: cmdSpec.command, args: cmdSpec.args)
                case "yaml":
                    try installYaml(at: url, serversKey: cfg.serversKey, command: cmdSpec.command, args: cmdSpec.args)
                default:
                    try installJSON(spec: cfg, at: url, command: cmdSpec.command, args: cmdSpec.args)
                }
            }
            let verified = isConnected(harnessID: harnessID, home: home, catalogPath: catalogPath)
            return InstallOutcome(
                harnessID: harnessID,
                connected: verified,
                configPath: paths.first,
                configPaths: paths,
                note: nil
            )
        } catch {
            return InstallOutcome(
                harnessID: harnessID,
                connected: false,
                configPath: paths.first,
                configPaths: paths,
                note: error.localizedDescription
            )
        }
    }

    /// Connects every supported harness in `harnessIDs` in one pass and returns all verified outcomes.
    @discardableResult
    public static func connectAll(
        harnessIDs: [String],
        home: String = NSHomeDirectory(),
        commandOverride: (command: String, args: [String])? = nil,
        catalogPath: String? = nil
    ) -> [InstallOutcome] {
        harnessIDs.map { connect(harnessID: $0, home: home, commandOverride: commandOverride, catalogPath: catalogPath) }
    }

    private static func installToml(at url: URL, serversKey: String, command: String, args: [String]) throws {
        let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let header = "[\(serversKey).xdive]"
        let escapedArgs = args.map { "\"\($0.replacingOccurrences(of: "\"", with: "\\\""))\"" }.joined(separator: ", ")
        let escapedCmd = command.replacingOccurrences(of: "\"", with: "\\\"")
        let cmdLine = "command = \"\(escapedCmd)\""
        let argsLine = "args = [\(escapedArgs)]"

        var lines = existing.components(separatedBy: "\n")
        if let hIdx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == header }) {
            var endIdx = lines.count
            for i in (hIdx + 1)..<lines.count {
                if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("[") {
                    endIdx = i
                    break
                }
            }
            var kept: [String] = []
            var replacedCmd = false
            var replacedArgs = false
            for i in (hIdx + 1)..<endIdx {
                let s = lines[i].trimmingCharacters(in: .whitespaces)
                if s.hasPrefix("command") && s.dropFirst("command".count).trimmingCharacters(in: .whitespaces).hasPrefix("=") {
                    if !replacedCmd { kept.append(cmdLine); replacedCmd = true }
                    continue
                }
                if s.hasPrefix("args") && s.dropFirst("args".count).trimmingCharacters(in: .whitespaces).hasPrefix("=") {
                    if !replacedArgs { kept.append(argsLine); replacedArgs = true }
                    continue
                }
                if s.hasPrefix("enabled") && s.contains("false") {
                    kept.append("enabled = true")
                    continue
                }
                kept.append(lines[i])
            }
            if !replacedCmd { kept.insert(cmdLine, at: 0) }
            if !replacedArgs { kept.insert(argsLine, at: min(1, kept.count)) }
            lines.replaceSubrange((hIdx + 1)..<endIdx, with: kept)
            var out = lines.joined(separator: "\n")
            if !out.hasSuffix("\n") { out.append("\n") }
            try out.write(to: url, atomically: true, encoding: .utf8)
            return
        }

        var text = existing
        let block = "\n\(header)\n\(cmdLine)\n\(argsLine)\n"
        if !text.isEmpty && !text.hasSuffix("\n") { text.append("\n") }
        text.append(block)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func installYaml(at url: URL, serversKey: String, command: String, args: [String]) throws {
        var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let escapedArgs = args.map { "\"\($0.replacingOccurrences(of: "\"", with: "\\\""))\"" }.joined(separator: ", ")
        let escapedCmd = command.replacingOccurrences(of: "\"", with: "\\\"")
        let xdiveEntry = [
            "  xdive:",
            "    command: \"\(escapedCmd)\"",
            "    args: [\(escapedArgs)]",
        ]

        var lines = text.isEmpty ? [] : text.components(separatedBy: "\n")
        if let mIdx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("\(serversKey):") }) {
            var endIdx = lines.count
            for i in (mIdx + 1)..<lines.count {
                let l = lines[i]
                if !l.isEmpty && !l.hasPrefix(" ") && l.contains(":") {
                    endIdx = i
                    break
                }
            }
            if let xIdx = ((mIdx + 1)..<endIdx).first(where: { lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("xdive:") }) {
                let xIndent = lines[xIdx].prefix { $0 == " " }.count
                var xEnd = endIdx
                for j in (xIdx + 1)..<endIdx {
                    let s = lines[j].trimmingCharacters(in: .whitespaces)
                    if s.isEmpty || s.hasPrefix("#") { continue }
                    let jIndent = lines[j].prefix { $0 == " " }.count
                    if jIndent <= xIndent {
                        xEnd = j
                        break
                    }
                }
                lines.replaceSubrange(xIdx..<xEnd, with: xdiveEntry)
            } else {
                lines.insert(contentsOf: xdiveEntry, at: endIdx)
            }
            var out = lines.joined(separator: "\n")
            if !out.hasSuffix("\n") { out.append("\n") }
            try out.write(to: url, atomically: true, encoding: .utf8)
            return
        }

        let block = "\(serversKey):\n" + xdiveEntry.joined(separator: "\n") + "\n"
        if !text.isEmpty && !text.hasSuffix("\n") { text.append("\n") }
        text.append(block)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func installJSON(spec: MCPConfigSpec, at url: URL, command: String, args: [String]) throws {
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: url), !data.isEmpty,
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            root = parsed
        }
        var servers = (root[spec.serversKey] as? [String: Any]) ?? [:]
        switch spec.entryStyle {
        case "opencode_local":
            servers["xdive"] = [
                "type": "local",
                "command": [command] + args,
                "enabled": true,
            ] as [String: Any]
        case "t3_transport":
            servers["xdive"] = [
                "enabled": true,
                "transport": [
                    "type": "stdio",
                    "command": command,
                    "args": args,
                    "env": [] as [Any],
                ] as [String: Any],
            ] as [String: Any]
        case "stdio_type":
            servers["xdive"] = [
                "type": "stdio",
                "command": command,
                "args": args,
            ] as [String: Any]
        default:
            servers["xdive"] = [
                "command": command,
                "args": args,
            ] as [String: Any]
        }
        root[spec.serversKey] = servers
        let out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        var str = String(decoding: out, as: UTF8.self)
        if !str.hasSuffix("\n") { str.append("\n") }
        try str.write(to: url, atomically: true, encoding: .utf8)
    }
}
