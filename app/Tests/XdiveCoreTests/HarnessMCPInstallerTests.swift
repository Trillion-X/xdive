import Foundation
import Testing
@testable import XdiveCore

@Test func harnessMCPInstallerLoadsCanonicalDataAndUsesNativeRustMCP() throws {
    // 1. Canonical agent-harnesses.json resolves cleanly and covers all expected harnesses & aliases.
    let catalogURL = HarnessMCPInstaller.resolveCatalogURL()
    #expect(catalogURL != nil, "Canonical agent-harnesses.json must resolve in checkout")

    let tmpHome = FileManager.default.temporaryDirectory
        .appendingPathComponent("xdive-core-mcp-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmpHome) }
    try FileManager.default.createDirectory(at: tmpHome, withIntermediateDirectories: true)

    let ids = ["claude-code", "codex", "antigravity", "t3-code", "cursor", "opencode", "windsurf", "claude-desktop", "gemini-cli", "hermes"]
    for id in ids {
        #expect(HarnessMCPInstaller.configPath(for: id, home: tmpHome.path) != nil, "Missing DATA row for \(id)")
        #expect(!HarnessMCPInstaller.isConnected(harnessID: id, home: tmpHome.path))
    }

    // Antigravity multi-target path split is fixed in DATA (both config files written & verified).
    let agyPaths = HarnessMCPInstaller.configPaths(for: "antigravity", home: tmpHome.path)
    #expect(agyPaths.count == 2)
    #expect(agyPaths.contains { $0.hasSuffix(".gemini/config/mcp_config.json") })
    #expect(agyPaths.contains { $0.hasSuffix(".gemini/antigravity/mcp_config.json") })

    // Alias lookup works from DATA without hardcoded switches.
    #expect(
        HarnessMCPInstaller.configPath(for: "cli:claude", home: tmpHome.path)
            == HarnessMCPInstaller.configPath(for: "claude-code", home: tmpHome.path)
    )
    #expect(
        HarnessMCPInstaller.configPath(for: "cli:codex", home: tmpHome.path)
            == HarnessMCPInstaller.configPath(for: "codex", home: tmpHome.path)
    )

    // Default command MUST be native 34-tool pure-Rust `xdive-daemon mcp` (fallback `xdive mcp`), never Python.
    let defaultCmd = HarnessMCPInstaller.defaultMCPCommand(home: tmpHome.path)
    #expect(defaultCmd.args == ["mcp"])
    #expect(!defaultCmd.command.contains("python"))

    let nativeCmd = ("/Applications/xdive.app/Contents/MacOS/xdive-daemon", ["mcp"])
    let outcomes = HarnessMCPInstaller.connectAll(
        harnessIDs: ids,
        home: tmpHome.path,
        commandOverride: nativeCmd
    )
    #expect(outcomes.allSatisfy { $0.connected })
    for id in ids {
        #expect(HarnessMCPInstaller.isConnected(harnessID: id, home: tmpHome.path))
    }

    // Verify both Antigravity targets exist and contain native xdive-daemon mcp.
    for p in agyPaths {
        let raw = try String(contentsOfFile: p, encoding: .utf8)
        #expect(raw.contains("xdive-daemon"))
        #expect(!raw.contains("xdive.cli"))
    }

    // Verify Codex TOML uses native xdive-daemon mcp with zero Python env pollution.
    let codexPath = try #require(HarnessMCPInstaller.configPath(for: "codex", home: tmpHome.path))
    let codexToml = try String(contentsOfFile: codexPath, encoding: .utf8)
    #expect(codexToml.contains("xdive-daemon"))
    #expect(codexToml.contains("args = [\"mcp\"]"))
    #expect(!codexToml.contains("xdive.cli"))
    #expect(!codexToml.contains("PYTHONDONTWRITEBYTECODE"))

    // 2. Adding a brand-new harness ONLY in DATA JSON works immediately with zero Swift code changes.
    let customCatalog = tmpHome.appendingPathComponent("custom-harnesses.json")
    let customJSON = """
    {
      "harnesses": [
        {
          "id": "future-harness",
          "aliases": ["cli:future"],
          "name": "Future Harness",
          "mcp_config": {
            "config_path": ".future/mcp.json",
            "format": "json",
            "servers_key": "mcpServers",
            "entry_style": "standard",
            "auto_attach": true
          }
        }
      ]
    }
    """
    try customJSON.write(to: customCatalog, atomically: true, encoding: .utf8)

    #expect(!HarnessMCPInstaller.isConnected(harnessID: "cli:future", home: tmpHome.path, catalogPath: customCatalog.path))
    let customOutcome = HarnessMCPInstaller.connect(
        harnessID: "cli:future",
        home: tmpHome.path,
        commandOverride: nativeCmd,
        catalogPath: customCatalog.path
    )
    #expect(customOutcome.connected)
    #expect(HarnessMCPInstaller.isConnected(harnessID: "future-harness", home: tmpHome.path, catalogPath: customCatalog.path))
    let customConfigPath = try #require(customOutcome.configPath)
    let customRaw = try String(contentsOfFile: customConfigPath, encoding: .utf8)
    #expect(customRaw.contains("xdive-daemon"))
    #expect(!customRaw.contains("xdive.cli"))
}
