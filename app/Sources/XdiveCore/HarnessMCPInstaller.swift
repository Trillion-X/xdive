import Foundation

/// Reads and writes real `xdive` MCP server registrations across local AI apps on this Mac.
/// Every `Connect` / `Connect all` button in Onboarding & Settings calls this directly so
/// `Connected` always reflects real on-disk MCP configuration — never fake UI state.
///
/// Single source of truth: every harness ID, alias, MCP config path, and config format is loaded
/// from canonical DATA (`tools/route-model-calls/read-data/agent-harnesses.json`, shared with
/// Python's `harness_attach.py`). Adding a harness requires editing ONE DATA file.
public enum HarnessMCPInstaller {
    public struct InstallOutcome: Equatable, Sendable {
        public let harnessID: String
        public let connected: Bool
        public let configPath: String?
        public let note: String?
    }

    public struct MCPConfigSpec: Codable, Equatable, Sendable {
        public let configPath: String
        public let format: String
        public let serversKey: String
        public let entryStyle: String
        public let autoAttach: Bool?

        enum CodingKeys: String, CodingKey {
            case configPath = "config_path"
            case format
            case serversKey = "servers_key"
            case entryStyle = "entry_style"
            case autoAttach = "auto_attach"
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

    public static func defaultPythonCommand(bundlePath: String = Bundle.main.bundlePath) -> (command: String, args: [String]) {
        let args = ["-I", "-B", "-m", "xdive.cli", "mcp"]
        let bundled = "/Applications/xdive.app/Contents/Resources/brain/python/bin/python3"
        if FileManager.default.isExecutableFile(atPath: bundled) {
            return (bundled, args)
        }
        let local = (bundlePath as NSString).appendingPathComponent("Contents/Resources/brain/python/bin/python3")
        if bundlePath.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: local) {
            return (local, args)
        }
        return (bundled, args)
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

    /// Canonical config file path on disk for a supported harness ID (loaded from DATA).
    public static func configPath(
        for harnessID: String,
        home: String = NSHomeDirectory(),
        catalogPath: String? = nil
    ) -> String? {
        guard let cfg = spec(for: harnessID, catalogPath: catalogPath) else {
            return nil
        }
        return (home as NSString).appendingPathComponent(cfg.configPath)
    }

    /// Truthful disk check: returns true only if `xdive` MCP is genuinely registered in the harness's config file.
    public static func isConnected(
        harnessID: String,
        home: String = NSHomeDirectory(),
        catalogPath: String? = nil
    ) -> Bool {
        guard let cfg = spec(for: harnessID, catalogPath: catalogPath) else {
            return false
        }
        let path = (home as NSString).appendingPathComponent(cfg.configPath)
        guard FileManager.default.fileExists(atPath: path) else {
            return false
        }
        switch cfg.format.lowercased() {
        case "toml":
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
            return text.contains("[\(cfg.serversKey).xdive]")
        case "yaml":
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
            return text.contains("\(cfg.serversKey):") && text.contains("xdive:")
        default:
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return false
            }
            let servers = root[cfg.serversKey] as? [String: Any]
            return servers?["xdive"] != nil
        }
    }

    /// Atomically installs the real `xdive` MCP server into the harness's native config file,
    /// preserving all existing MCP servers and user settings, then reads back to verify.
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
        let path = (home as NSString).appendingPathComponent(cfg.configPath)
        let cmdSpec = commandOverride ?? defaultPythonCommand()
        let url = URL(fileURLWithPath: path)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            switch cfg.format.lowercased() {
            case "toml":
                try installToml(at: url, serversKey: cfg.serversKey, command: cmdSpec.command, args: cmdSpec.args)
            case "yaml":
                try installYaml(at: url, serversKey: cfg.serversKey, command: cmdSpec.command, args: cmdSpec.args)
            default:
                try installJSON(spec: cfg, at: url, command: cmdSpec.command, args: cmdSpec.args)
            }
            let verified = isConnected(harnessID: harnessID, home: home, catalogPath: catalogPath)
            return InstallOutcome(harnessID: harnessID, connected: verified, configPath: path, note: nil)
        } catch {
            return InstallOutcome(harnessID: harnessID, connected: false, configPath: path, note: error.localizedDescription)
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
        var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let header = "[\(serversKey).xdive]"
        if text.contains(header) { return }
        let escapedArgs = args.map { "\"\($0.replacingOccurrences(of: "\"", with: "\\\""))\"" }.joined(separator: ", ")
        let escapedCmd = command.replacingOccurrences(of: "\"", with: "\\\"")
        let block = "\n\(header)\ncommand = \"\(escapedCmd)\"\nargs = [\(escapedArgs)]\nenv = { PYTHONDONTWRITEBYTECODE = \"1\" }\n"
        if !text.isEmpty && !text.hasSuffix("\n") { text.append("\n") }
        text.append(block)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func installYaml(at url: URL, serversKey: String, command: String, args: [String]) throws {
        var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        if text.contains("\(serversKey):") && text.contains("xdive:") { return }
        let escapedArgs = args.map { "\"\($0.replacingOccurrences(of: "\"", with: "\\\""))\"" }.joined(separator: ", ")
        let escapedCmd = command.replacingOccurrences(of: "\"", with: "\\\"")
        let block = text.contains("\(serversKey):")
            ? "  xdive:\n    command: \"\(escapedCmd)\"\n    args: [\(escapedArgs)]\n    env:\n      PYTHONDONTWRITEBYTECODE: \"1\"\n"
            : "\(serversKey):\n  xdive:\n    command: \"\(escapedCmd)\"\n    args: [\(escapedArgs)]\n    env:\n      PYTHONDONTWRITEBYTECODE: \"1\"\n"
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
                "environment": ["PYTHONDONTWRITEBYTECODE": "1"],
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
                "env": ["PYTHONDONTWRITEBYTECODE": "1"],
            ] as [String: Any]
        default:
            servers["xdive"] = [
                "command": command,
                "args": args,
                "env": ["PYTHONDONTWRITEBYTECODE": "1"],
            ] as [String: Any]
        }
        root[spec.serversKey] = servers
        let out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        var str = String(decoding: out, as: UTF8.self)
        if !str.hasSuffix("\n") { str.append("\n") }
        try str.write(to: url, atomically: true, encoding: .utf8)
    }
}
