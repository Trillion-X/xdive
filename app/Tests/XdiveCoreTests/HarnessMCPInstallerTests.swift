import Foundation
import Testing
@testable import XdiveCore

@Test func harnessMCPInstallerLoadsCanonicalDataAndCustomHarnessRow() throws {
    // 1. Canonical agent-harnesses.json resolves cleanly and covers all expected harnesses & aliases.
    let catalogURL = HarnessMCPInstaller.resolveCatalogURL()
    #expect(catalogURL != nil, "Canonical agent-harnesses.json must resolve in checkout")

    let tmpHome = FileManager.default.temporaryDirectory
        .appendingPathComponent("xdive-core-mcp-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmpHome) }
    try FileManager.default.createDirectory(at: tmpHome, withIntermediateDirectories: true)

    let ids = ["claude-code", "codex", "antigravity", "t3-code", "cursor", "opencode", "windsurf", "claude-desktop"]
    for id in ids {
        #expect(HarnessMCPInstaller.configPath(for: id, home: tmpHome.path) != nil, "Missing DATA row for \(id)")
        #expect(!HarnessMCPInstaller.isConnected(harnessID: id, home: tmpHome.path))
    }

    // Alias lookup works from DATA without hardcoded switches.
    #expect(
        HarnessMCPInstaller.configPath(for: "cli:claude", home: tmpHome.path)
            == HarnessMCPInstaller.configPath(for: "claude-code", home: tmpHome.path)
    )
    #expect(
        HarnessMCPInstaller.configPath(for: "cli:codex", home: tmpHome.path)
            == HarnessMCPInstaller.configPath(for: "codex", home: tmpHome.path)
    )

    // 0. Default bundled Python MCP invocation MUST include -B so Python never writes
    //    __pycache__/*.pyc inside the signed /Applications/xdive.app bundle.
    let defaultCmd = HarnessMCPInstaller.defaultPythonCommand()
    #expect(defaultCmd.args == ["-I", "-B", "-m", "xdive.cli", "mcp"])
    #expect(defaultCmd.args.contains("-B"))

    let outcomes = HarnessMCPInstaller.connectAll(
        harnessIDs: ids,
        home: tmpHome.path,
        commandOverride: ("/usr/bin/python3", ["-I", "-B", "-m", "xdive.cli", "mcp"])
    )
    #expect(outcomes.allSatisfy { $0.connected })
    for id in ids {
        #expect(HarnessMCPInstaller.isConnected(harnessID: id, home: tmpHome.path))
    }
    let codexPath = try #require(HarnessMCPInstaller.configPath(for: "codex", home: tmpHome.path))
    let codexToml = try String(contentsOfFile: codexPath, encoding: .utf8)
    #expect(codexToml.contains("\"-B\""))
    #expect(codexToml.contains("PYTHONDONTWRITEBYTECODE"))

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
        commandOverride: ("/usr/bin/python3", ["-I", "-B", "-m", "xdive.cli", "mcp"]),
        catalogPath: customCatalog.path
    )
    #expect(customOutcome.connected)
    #expect(HarnessMCPInstaller.isConnected(harnessID: "future-harness", home: tmpHome.path, catalogPath: customCatalog.path))
    let customConfigPath = try #require(customOutcome.configPath)
    let customRaw = try String(contentsOfFile: customConfigPath, encoding: .utf8)
    #expect(customRaw.contains("\"-B\""))
    #expect(customRaw.contains("PYTHONDONTWRITEBYTECODE"))
}
