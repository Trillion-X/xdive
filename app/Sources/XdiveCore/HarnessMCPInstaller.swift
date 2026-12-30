import Foundation

/// Reads and writes real native pure-Rust `xdive-service mcp` (34+ tools) registrations across
/// local AI apps on this Mac. Every `Connect` button in Settings and the first minute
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
        public fileprivate(set) var configPath: String
        let configByApp: [String: String]?
        public let targets: [String]?
        public let format: String
        public let serversKey: String
        public let entryStyle: String
        public let autoAttach: Bool?

        enum CodingKeys: String, CodingKey {
            case configPath = "config_path"
            case configByApp = "config_by_app"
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
        let appBundles: [String]?
        public let mcpConfig: MCPConfigSpec?

        enum CodingKeys: String, CodingKey {
            case id
            case aliases
            case name
            case appBundles = "app_bundles"
            case mcpConfig = "mcp_config"
        }
    }

    private struct CatalogDocument: Codable {
        let harnesses: [CatalogEntry]
    }

    private static let catalogRelPath = "tools/route-model-calls/read-data/agent-harnesses.json"
    public static let nativeMCPArgs = ["mcp"]
    /// Shown when xdive runs from a place it will be gone from.
    public static let moveFirst = "Move xdive to Applications, then connect"

    /// A disk image is ejected, and macOS runs a fresh download from a folder it makes up.
    static func stays(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.hasPrefix("/Volumes/") && !path.contains("/AppTranslocation/")
    }

    /// How an AI app starts xdive's tools: the program in the app, where the app stays. Nil when there is no such place yet.
    public static func defaultMCPCommand(
        bundlePath: String = Bundle.main.bundlePath,
        home: String = NSHomeDirectory()
    ) -> (command: String, args: [String])? {
        let apps = ["/Applications/xdive.app", bundlePath, (home as NSString).appendingPathComponent("Applications/xdive.app")]
        return apps.filter(stays).map { $0 + "/Contents/MacOS/xdive-service" }
            .first(where: FileManager.default.isExecutableFile(atPath:)).map { ($0, nativeMCPArgs) }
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
        bundlePath: String = Bundle.main.bundlePath,
        home: String = NSHomeDirectory()
    ) -> MCPConfigSpec? {
        let needle = harnessID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        for entry in loadCatalog(catalogPath: catalogPath, bundlePath: bundlePath) {
            guard var cfg = entry.mcpConfig,
                  entry.id.lowercased() == needle || entry.aliases?.contains(where: { $0.lowercased() == needle }) == true else { continue }
            // When both versions are installed the first bundle in the catalog wins.
            if let paths = cfg.configByApp {
                let folders = ["\(home)/Applications"] + (home == NSHomeDirectory() ? ["/Applications"] : [])
                let installed = entry.appBundles?.first { app in
                    folders.contains { HarnessCatalog.defaultAppBundleCheck("\($0)/\(app)") }
                }
                if let installed, let path = paths[installed] { cfg.configPath = path }
            }
            return cfg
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
        guard let cfg = spec(for: harnessID, catalogPath: catalogPath, home: home) else {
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
        guard let cfg = spec(for: harnessID, catalogPath: catalogPath, home: home) else {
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
        guard let command = command(in: path, cfg: cfg), !command.contains("xdive.cli") else { return false }
        // The app may have been moved or thrown away since.
        return !command.hasPrefix("/") || FileManager.default.isExecutableFile(atPath: command)
    }

    /// The program this file starts for xdive, or nil when xdive is not in it.
    private static func command(in path: String, cfg: MCPConfigSpec) -> String? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let format = cfg.format.lowercased()
        guard format == "toml" || format == "yaml" else {
            let root = JSONText.read(text)
            guard let entry = (root?[cfg.serversKey] as? [String: Any])?["xdive"] as? [String: Any] else { return nil }
            let says = (entry["transport"] as? [String: Any]) ?? entry
            let whole = [says["command"] as? String].compactMap { $0 } + ((says["command"] as? [String]) ?? []) + ((says["args"] as? [String]) ?? [])
            // An old entry started Python with our module as an argument.
            return whole.contains { $0.contains("xdive.cli") } ? "xdive.cli" : whole.first ?? ""
        }
        guard !text.contains("xdive.cli") else { return nil }
        let lines = split(text).lines, says: Substring?
        if format == "toml" {
            guard let own = try? tomlTable(in: lines, serversKey: cfg.serversKey) else { return nil }
            says = own.parts.first { $0.key == ["command"] }.flatMap { try? tomlNames(lines[$0.at.lowerBound][...]).rest.dropFirst() }
        } else {
            guard let own = try? yamlServers(in: lines, serversKey: cfg.serversKey)?.own,
                  let head = try? yamlKey(lines[own.lowerBound]), yamlValue(head.rest).value.isEmpty else { return nil }
            says = own.dropFirst().lazy.compactMap { try? yamlKey(lines[$0]) }.first { $0.name == "command" }?.rest
        }
        guard let says = says?.drop(while: isBlank) else { return "" }
        return (try? quoted(says)?.text) ?? yamlValue(says).value
    }

    /// Atomically installs the native pure-Rust `xdive-service mcp` server into every target config
    /// file for the harness, preserving all existing MCP servers and user settings, then reads back.
    @discardableResult
    public static func connect(
        harnessID: String,
        home: String = NSHomeDirectory(),
        commandOverride: (command: String, args: [String])? = nil,
        catalogPath: String? = nil
    ) -> InstallOutcome {
        guard let cfg = spec(for: harnessID, catalogPath: catalogPath, home: home) else {
            return InstallOutcome(harnessID: harnessID, connected: false, configPath: nil, note: "Uses live invite link")
        }
        let paths = cfg.allRelativePaths.map { (home as NSString).appendingPathComponent($0) }
        guard let cmdSpec = commandOverride ?? defaultMCPCommand(home: home) else {
            return InstallOutcome(harnessID: harnessID, connected: false, configPath: paths.first, configPaths: paths, note: moveFirst)
        }
        do {
            for path in paths {
                // Some people keep their settings elsewhere and have only a link here: the link stays.
                let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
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

    private static func installToml(at url: URL, serversKey: String, command: String, args: [String]) throws {
        var (lines, cr) = try split(words(at: url))
        let escapedArgs = args.map { "\"\($0.replacingOccurrences(of: "\"", with: "\\\""))\"" }.joined(separator: ", ")
        let escapedCmd = command.replacingOccurrences(of: "\"", with: "\\\"")
        let cmdLine = "command = \"\(escapedCmd)\""
        let argsLine = "args = [\(escapedArgs)]"

        if let own = try tomlTable(in: lines, serversKey: serversKey) {
            var kept: [String] = []
            var replacedCmd = false
            var replacedArgs = false
            for part in own.parts {
                switch part.key {
                case ["command"]:
                    if !replacedCmd { kept.append(cmdLine + cr); replacedCmd = true }
                case ["args"]:
                    if !replacedArgs { kept.append(argsLine + cr); replacedArgs = true }
                case ["enabled"] where lines[part.at.lowerBound].contains("false"):
                    kept.append("enabled = true" + cr)
                default:
                    kept += lines[part.at]
                }
            }
            if !replacedCmd { kept.insert(cmdLine + cr, at: 0) }
            if !replacedArgs { kept.insert(argsLine + cr, at: min(1, kept.count)) }
            lines.replaceSubrange((own.header + 1)..<(own.parts.last?.at.upperBound ?? own.header + 1), with: kept)
        } else {
            if lines.last == "" { lines.removeLast() }
            lines += ["", "[\(serversKey).xdive]", cmdLine, argsLine].map { $0 + cr }
        }
        try write(lines, to: url)
    }

    private static func installYaml(at url: URL, serversKey: String, command: String, args: [String]) throws {
        var (lines, cr) = try split(words(at: url))
        let servers = try yamlServers(in: lines, serversKey: serversKey), pad = String(repeating: " ", count: servers?.indent ?? 2)
        let escapedArgs = args.map { "\"\($0.replacingOccurrences(of: "\"", with: "\\\""))\"" }.joined(separator: ", ")
        let escapedCmd = command.replacingOccurrences(of: "\"", with: "\\\"")
        let xdiveEntry = [
            "\(pad)xdive:",
            "\(pad)\(pad)command: \"\(escapedCmd)\"",
            "\(pad)\(pad)args: [\(escapedArgs)]",
        ].map { $0 + cr }

        if let servers {
            if let own = servers.own {
                // A part with a name (&name) may be used again elsewhere in the file.
                guard !lines[own].contains(where: { $0.contains(" &") }) else { throw JSONText.Unreadable() }
                lines.replaceSubrange(own, with: xdiveEntry)
            } else {
                if servers.end == lines.count, lines.last == "" { lines[servers.end - 1] = cr }
                lines.insert(contentsOf: xdiveEntry, at: servers.end)
                if let emptied = servers.emptied { lines[servers.header] = emptied + cr }
            }
        } else {
            if lines.last == "" { lines.removeLast() }
            lines += ["\(serversKey):" + cr] + xdiveEntry
        }
        try write(lines, to: url)
    }

    // MARK: Reading TOML and YAML
    // Only headers and keys are read, line by line. What is not understood is an error, and then nothing is written.

    /// The lines of a file, and what each has before its line break: nothing, or a return in a file with Windows line ends.
    private static func split(_ text: String) -> (lines: [String], cr: String) {
        var lines = text.utf8.split(separator: 10, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        let cr = lines[0].hasSuffix("\r") ? "\r" : ""
        if lines[lines.count - 1] != "" { lines[lines.count - 1] += cr }
        return (lines, cr)
    }

    private static func write(_ lines: [String], to url: URL) throws {
        try (lines.last == "" ? lines : lines + [""]).joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private static func isBlank(_ character: Character) -> Bool { character == " " || character == "\t" || character == "\r" }

    /// Nothing or a comment.
    private static func isDone(_ rest: Substring) -> Bool { rest.drop(while: isBlank).first.map { $0 == "#" } ?? true }

    /// The text in the quotes `line` begins with, and what stands behind them. Nil when it begins with none.
    private static func quoted(_ line: Substring) throws -> (text: String, rest: Substring)? {
        guard let quote = line.first, quote == "\"" || quote == "'" else { return nil }
        var end = line.index(after: line.startIndex)
        while end < line.endIndex, line[end] != quote {
            end = line.index(end, offsetBy: quote == "\"" && line[end] == "\\" ? 2 : 1, limitedBy: line.endIndex) ?? line.endIndex
        }
        guard end < line.endIndex else { throw JSONText.Unreadable() }
        let rest = line[line.index(after: end)...], inside = line[..<end].dropFirst()
        guard quote == "\"", inside.contains("\\") else { return (String(inside), rest) }
        guard let text = try? JSONSerialization.jsonObject(with: Data("\"\(inside)\"".utf8), options: .fragmentsAllowed) as? String else { throw JSONText.Unreadable() }
        return (text, rest)
    }

    /// The names in `mcp_servers."xdive"`, and what stands behind them.
    private static func tomlNames(_ line: Substring) throws -> (names: [String], rest: Substring) {
        var names: [String] = [], rest = line
        repeat {
            rest = (names.isEmpty ? rest : rest.dropFirst()).drop(while: isBlank)
            let bare = rest.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
            let name = try quoted(rest) ?? (String(bare), rest[bare.endIndex...])
            guard !bare.isEmpty || rest.startIndex < name.rest.startIndex else { throw JSONText.Unreadable() }
            names.append(name.text)
            rest = name.rest.drop(while: isBlank)
        } while rest.first == "."
        return (names, rest)
    }

    /// The lines that begin something. The others go on with a list or a long text from a line above.
    private static func tomlStarts(in lines: [String]) throws -> [Int] {
        var starts: [Int] = [], open = "", deep = 0
        for (at, line) in lines.enumerated() {
            if open.isEmpty && deep == 0 { starts.append(at) }
            var rest = line[...]
            while let now = rest.first, !(open.isEmpty && now == "#") {
                if !open.isEmpty {
                    guard rest.hasPrefix(open) else { rest = rest.dropFirst(now == "\\" && open.first == "\"" ? 2 : 1); continue }
                    // A long text may end with quotes of its own.
                    rest = open.count == 3 ? rest.drop { $0 == now } : rest.dropFirst()
                    open = ""
                    continue
                }
                switch now {
                case "\"", "'": open = String(repeating: now, count: rest.hasPrefix(String(repeating: now, count: 3)) ? 3 : 1)
                case "[", "{": deep += 1
                case "]", "}": deep -= 1
                default: break
                }
                rest = rest.dropFirst(max(1, open.count))
            }
            guard open.count != 1, deep >= 0 else { throw JSONText.Unreadable() }
        }
        guard open.isEmpty, deep == 0 else { throw JSONText.Unreadable() }
        return starts
    }

    /// xdive's own table: the line of its header, and what stands below it with the lines each part takes. Nil when there is none.
    private static func tomlTable(in lines: [String], serversKey: String) throws -> (header: Int, parts: [(key: [String], at: Range<Int>)])? {
        let own = [serversKey, "xdive"], starts = try tomlStarts(in: lines)
        var table: [String] = [], found: (header: Int, parts: [(key: [String], at: Range<Int>)])?
        for (at, next) in zip(starts, starts.dropFirst() + [lines.count]) {
            let line = lines[at].drop(while: isBlank)
            if line.hasPrefix("[") {
                let ends = line.hasPrefix("[[") ? "]]" : "]", header = try tomlNames(line.dropFirst(ends.count))
                guard header.rest.hasPrefix(ends), isDone(header.rest.dropFirst(ends.count)), ends == "]" || !own.starts(with: header.names),
                      header.names != own || found == nil else { throw JSONText.Unreadable() }
                table = header.names
                if table == own { found = (at, []) }
                continue
            }
            var key: [String] = []
            if !isDone(line) {
                let entry = try tomlNames(line)
                key = entry.names
                // `mcp_servers = { … }`, `mcp_servers.xdive.command = …` and `xdive = { … }` leave no room for a table.
                guard entry.rest.hasPrefix("="), !(table.isEmpty && key[0] == own[0]), !(table == [own[0]] && key[0] == own[1]) else { throw JSONText.Unreadable() }
            }
            if table == own { found?.parts.append((key, at..<next)) }
        }
        return found
    }

    /// The key a line begins with, and what stands behind its colon. Nil for a line of a list, or one that closes something.
    private static func yamlKey(_ line: String) throws -> (name: String, rest: Substring)? {
        let text = line.drop(while: isBlank)
        if text.hasPrefix("}") || text.hasPrefix("]") || text.hasPrefix("-") && text.dropFirst().first.map(isBlank) ?? true { return nil }
        let own = try quoted(text), from = own?.rest ?? text
        let colon = from.indices.first { from[$0] == ":" && from[from.index(after: $0)...].first.map(isBlank) ?? true }
        guard let colon, let first = text.first, own != nil || !"&*!?{[|>%@`,\u{FEFF}".contains(first) else { throw JSONText.Unreadable() }
        let bare = from[..<colon].trimmingCharacters(in: .whitespaces)
        guard own == nil || bare.isEmpty, !bare.contains(" #") else { throw JSONText.Unreadable() }
        return (own?.text ?? bare, from[from.index(after: colon)...])
    }

    /// What stands behind a colon, and the comment behind that.
    private static func yamlValue(_ rest: Substring) -> (value: String, comment: String) {
        let sign = rest.indices.first { rest[$0] == "#" && (rest[..<$0].last.map(isBlank) ?? false) } ?? rest.endIndex
        return (rest[..<sign].trimmingCharacters(in: .whitespacesAndNewlines), rest[sign...].trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The servers' part of the file: the line it begins with, that line without its value when the value says there are none,
    /// how far its entries are indented, xdive's own lines, and where a new entry goes. Nil when there is no such part.
    private static func yamlServers(in lines: [String], serversKey: String) throws -> (header: Int, emptied: String?, indent: Int, own: Range<Int>?, end: Int)? {
        func depth(_ at: Int) -> Int { lines[at].prefix { $0 == " " }.count }
        let real = lines.indices.filter { !isDone(lines[$0][...]) }
        var keys: [(at: Int, name: String, rest: Substring)] = []
        for at in real where !(at == real[0] && lines[at].trimmingCharacters(in: .whitespacesAndNewlines) == "---") {
            if depth(at) == 0, let key = try yamlKey(lines[at]) { keys.append((at, key.name, key.rest)) }
            guard let last = keys.last, last.name != "<<", !lines[at].hasPrefix("\t") else { throw JSONText.Unreadable() }
        }
        guard let first = keys.firstIndex(where: { $0.name == serversKey }) else { return nil }
        let (header, _, rest) = keys[first], stop = first + 1 < keys.count ? keys[first + 1].at : lines.count
        let below = real.filter { $0 > header && $0 < stop }, indent = below.first.map(depth) ?? 2, (value, comment) = yamlValue(rest)
        guard !keys[(first + 1)...].contains(where: { $0.name == serversKey }), indent > 0,
              value.isEmpty || below.isEmpty && ["{}", "null", "~"].contains(value.filter { $0 != " " }),
              below.allSatisfy({ depth($0) >= indent && lines[$0].dropFirst(depth($0)).first != "\t" }) else { throw JSONText.Unreadable() }
        let entries = try below.filter { depth($0) == indent }.compactMap { at in try yamlKey(lines[at]).map { (at: at, name: $0.name) } }
        let own = entries.indices.filter { entries[$0].name == "xdive" }
        guard entries.first?.at == below.first, own.count < 2 else { throw JSONText.Unreadable() }
        /// A comment at the edge that has a colon in it stays below what is written, unless an entry goes on after it.
        func end(from: Int, to: Int) -> Int {
            (from..<to).first { at in
                guard !lines[at].isEmpty, depth(at) == 0, lines[at].contains(":") else { return false }
                guard let next = below.first(where: { $0 > at && $0 < to }) else { return true }
                return entries.contains { $0.at == next }
            } ?? to
        }
        let mine = own.first.map { entries[$0].at..<end(from: entries[$0].at + 1, to: $0 + 1 < entries.count ? entries[$0 + 1].at : stop) }
        let emptied = value.isEmpty ? nil : lines[header][..<rest.startIndex] + (comment.isEmpty ? "" : " " + comment)
        return (header, emptied.map(String.init), indent, mine, end(from: header + 1, to: stop))
    }

    private static func installJSON(spec: MCPConfigSpec, at url: URL, command: String, args: [String]) throws {
        let entry: [String: Any] = switch spec.entryStyle {
        case "opencode_local": ["type": "local", "command": [command] + args, "enabled": true]
        case "t3_transport": ["enabled": true, "transport": ["type": "stdio", "command": command, "args": args, "env": [Any]()] as [String: Any]]
        case "stdio_type": ["type": "stdio", "command": command, "args": args]
        default: ["command": command, "args": args]
        }
        try JSONText.put(entry, as: "xdive", in: spec.serversKey, of: words(at: url)).write(to: url, atomically: true, encoding: .utf8)
    }

    /// What stands in a settings file: nothing when there is none. One that is there and cannot be read is never taken for empty,
    /// or xdive's line would replace everything in it.
    private static func words(at url: URL) throws -> String {
        FileManager.default.fileExists(atPath: url.path) ? try String(contentsOf: url, encoding: .utf8) : ""
    }
}
