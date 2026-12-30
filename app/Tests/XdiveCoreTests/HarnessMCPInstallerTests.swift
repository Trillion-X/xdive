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

    let nativeCmd = (try somewhere("xdive.app", in: tmpHome), ["mcp"])
    let outcomes = ids.map { HarnessMCPInstaller.connect(harnessID: $0, home: tmpHome.path, commandOverride: nativeCmd) }
    #expect(outcomes.allSatisfy { $0.connected })
    for id in ids {
        #expect(HarnessMCPInstaller.isConnected(harnessID: id, home: tmpHome.path))
    }

    // Verify both Antigravity targets exist and contain native xdive-service mcp.
    for p in agyPaths {
        let raw = try String(contentsOfFile: p, encoding: .utf8)
        #expect(raw.contains("xdive-service"))
        #expect(!raw.contains("xdive.cli"))
    }

    // Verify Codex TOML uses native xdive-service mcp with zero Python env pollution.
    let codexPath = try #require(HarnessMCPInstaller.configPath(for: "codex", home: tmpHome.path))
    let codexToml = try String(contentsOfFile: codexPath, encoding: .utf8)
    #expect(codexToml.contains("xdive-service"))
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
    #expect(customRaw.contains("xdive-service"))
    #expect(!customRaw.contains("xdive.cli"))
}

/// An app folder with a program in it that can be started.
private func somewhere(_ app: String, in folder: URL) throws -> String {
    let program = folder.appendingPathComponent("\(app)/Contents/MacOS/xdive-service")
    try FileManager.default.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
    #expect(FileManager.default.createFile(atPath: program.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755]))
    return program.path
}

/// Opened from the disk image, xdive wrote a path that was gone once the image was ejected, and went on saying Connected.
@Test func connectWritesOnlyAPlaceXdiveStaysAndNoticesWhenItIsGone() throws {
    #expect(!HarnessMCPInstaller.stays("/Volumes/xdive/xdive.app"))
    #expect(!HarnessMCPInstaller.stays("/private/var/folders/x/T/AppTranslocation/1A2B/d/xdive.app"))
    #expect(HarnessMCPInstaller.stays(NSHomeDirectory() + "/Downloads/xdive.app"))
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-connect-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    let program = try somewhere("Downloads/xdive.app", in: home)
    #expect(HarnessMCPInstaller.defaultMCPCommand(bundlePath: home.path + "/Downloads/xdive.app", home: home.path)?.command.hasSuffix("/xdive.app/Contents/MacOS/xdive-service") == true)
    for id in ["claude-code", "codex", "t3-code", "opencode"] {
        #expect(HarnessMCPInstaller.connect(harnessID: id, home: home.path, commandOverride: (program, ["mcp"])).connected, "\(id)")
    }
    try FileManager.default.removeItem(at: home.appendingPathComponent("Downloads"))
    for id in ["claude-code", "codex", "t3-code", "opencode"] {
        #expect(!HarnessMCPInstaller.isConnected(harnessID: id, home: home.path), "\(id) still says Connected")
    }
}

/// Until Dec 24 2026 a settings file with a comment in it was replaced: only xdive's own entry was left.
@Suite struct WhatIsYoursStays {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-yours-\(UUID().uuidString)")

    private func connect(_ id: String, _ text: String?) throws -> (outcome: HarnessMCPInstaller.InstallOutcome, text: String) {
        let path = try #require(HarnessMCPInstaller.configPath(for: id, home: home.path)), file = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let text { try text.write(to: file, atomically: true, encoding: .utf8) }
        let outcome = HarnessMCPInstaller.connect(harnessID: id, home: home.path, commandOverride: (try somewhere("xdive.app", in: home), ["mcp"]))
        return (outcome, (try? String(contentsOf: file, encoding: .utf8)) ?? "")
    }

    @Test func aCommentAndYourOrderStay() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let yours = """
        {
          // my own notes, with a "quote" and a } in them
          "zebra": [1, 2, { "a": "}" }],
          "mcpServers": {
            /* the one I use every day */
            "files": { "command": "npx", "args": ["-y", "files//here"] },
          },
          "apple": true,
        }

        """
        let first = try connect("cursor", yours)
        #expect(first.outcome.connected, "\(first.outcome.note ?? "")")
        let own = try #require(first.text.range(of: "\n    \"xdive\": {")), end = try #require(first.text.range(of: "    },", range: own.upperBound..<first.text.endIndex))
        var without = first.text
        without.removeSubrange(own.lowerBound..<end.upperBound)
        #expect(without == yours, "only xdive's own lines are new")
        // Once more: they are replaced, not added again.
        let again = try connect("cursor", first.text)
        #expect(again.outcome.connected && again.text == first.text)
    }

    @Test(arguments: ["{ \"mcpServers\": [] }", "[1, 2]", "{ \"a\": ", "not settings at all"]) func whatItCannotReadItLeavesAlone(text: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let result = try connect("cursor", text)
        #expect(!result.outcome.connected && result.text == text)
        #expect(result.outcome.note?.contains("nothing was changed") == true)
    }

    @Test(arguments: [nil, "", "{}", "{ }", "{\"mcpServers\": {}}", "{\n  \"theme\": \"dark\"\n}\n"] as [String?]) func itFindsItsPlace(text: String?) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(try connect("claude-code", text).outcome.connected)
    }

    @Test(arguments: ["cursor", "codex", "hermes"]) func aLinkToYourSettingsStaysALink(id: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let path = try #require(HarnessMCPInstaller.configPath(for: id, home: home.path)), real = home.appendingPathComponent("dotfiles/settings")
        for folder in [real.deletingLastPathComponent(), URL(fileURLWithPath: path).deletingLastPathComponent()] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try "".write(to: real, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: real.path)
        #expect(try connect(id, nil).outcome.connected)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: path) == real.path)
        #expect(try String(contentsOf: real, encoding: .utf8).contains("xdive"))
    }

    /// Letters another program saved in its own way cannot be read, and are not taken for an empty file.
    @Test(arguments: ["codex", "hermes", "cursor"]) func aFileInAnotherAlphabetStays(id: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let path = try #require(HarnessMCPInstaller.configPath(for: id, home: home.path)), bytes = Data([0x61, 0xFF, 0xFE, 0xC0, 0x62])
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: URL(fileURLWithPath: path))
        #expect(try !connect(id, nil).outcome.connected)
        #expect(FileManager.default.contents(atPath: path) == bytes)
    }

    /// Connects twice, the second time nothing is added again. `<xdive>` is the program in this test's folder.
    private func expect(_ id: String, _ before: String, becomes after: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let result = try connect(id, before), wanted = after.replacingOccurrences(of: "<xdive>", with: try somewhere("xdive.app", in: home))
        #expect(result.outcome.connected, "\(result.outcome.note ?? "")")
        #expect(result.text == wanted)
        let again = try connect(id, nil)
        #expect(again.outcome.connected && again.text == wanted)
    }

    /// Until Dec 25 2026 each of these got a second entry, and Codex could not read its settings any more.
    @Test(arguments: ["[mcp_servers.\"xdive\"]", "['mcp_servers'.xdive]", "[ mcp_servers . xdive ]", "[mcp_servers.xdive] # mine", "\t[mcp_servers.\"\\u0078dive\"]"])
    func codexFindsItsEntryHoweverItIsWritten(header: String) throws {
        try expect("codex", "a = 1\n\n\(header)\n\"command\" = \"/old\" # was here\nargs = [\n  [\"x\"], # ]\n]\nenv.A = \"b\"\n\n[z]\nb = 2\n",
                   becomes: "a = 1\n\n\(header)\ncommand = \"<xdive>\"\nargs = [\"mcp\"]\nenv.A = \"b\"\n\n[z]\nb = 2\n")
    }

    @Test func windowsLineEndsStay() throws {
        try expect("codex", "a = 1\r\n[mcp_servers.xdive]\r\ncommand = \"/old\"\r\nenabled = false\r\n\r\n[z]\r\nb = 2\r\n",
                   becomes: "a = 1\r\n[mcp_servers.xdive]\r\ncommand = \"<xdive>\"\r\nargs = [\"mcp\"]\r\nenabled = true\r\n\r\n[z]\r\nb = 2\r\n")
        try expect("codex", "a = 1\r\nb = 2", becomes: "a = 1\r\nb = 2\r\n\r\n[mcp_servers.xdive]\r\ncommand = \"<xdive>\"\r\nargs = [\"mcp\"]\r\n")
        try expect("hermes", "mcp_servers:\r\n  a:\r\n    command: x\r\nz: 1\r\n",
                   becomes: "mcp_servers:\r\n  a:\r\n    command: x\r\n  xdive:\r\n    command: \"<xdive>\"\r\n    args: [\"mcp\"]\r\nz: 1\r\n")
        try expect("hermes", "mcp_servers:\r\n  a: 1\r\n", becomes: "mcp_servers:\r\n  a: 1\r\n\r\n  xdive:\r\n    command: \"<xdive>\"\r\n    args: [\"mcp\"]\r\n")
    }

    @Test func hermesKeepsTheIndentationOfTheFile() throws {
        let entry = "    xdive:\n        command: \"<xdive>\"\n        args: [\"mcp\"]\n"
        try expect("hermes", "mcp_servers:\n    a:\n        command: x\nz: 1\n", becomes: "mcp_servers:\n    a:\n        command: x\n\(entry)z: 1\n")
        try expect("hermes", "\"mcp_servers\": # mine\n    'xdive': # old\n        command: /old\n    a:\n        command: x\n", becomes: "\"mcp_servers\": # mine\n\(entry)    a:\n        command: x\n")
    }

    @Test(arguments: ["{}", "{ }", "null", "~"]) func hermesFillsAnEmptyPart(empty: String) throws {
        let entry = "  xdive:\n    command: \"<xdive>\"\n    args: [\"mcp\"]\n"
        try expect("hermes", "a: 1\nmcp_servers: \(empty)\nz: 1\n", becomes: "a: 1\nmcp_servers:\n\(entry)z: 1\n")
        try expect("hermes", "mcp_servers: \(empty)  # none yet\nz: 1\n", becomes: "mcp_servers: # none yet\n\(entry)z: 1\n")
    }

    /// The same words inside a long text, or in somebody else's entry, are not xdive's place.
    @Test func theSameWordsElsewhereAreLeftAlone() throws {
        let toml = "a = '''\n[mcp_servers.xdive]\n'''\n", yaml = "c: |\n  mcp_servers:\nmcp_servers:\n  a:\n    xdive: 1\n"
        try expect("codex", toml, becomes: toml + "\n[mcp_servers.xdive]\ncommand = \"<xdive>\"\nargs = [\"mcp\"]\n")
        try expect("hermes", yaml + "z: 1\n", becomes: yaml + "  xdive:\n    command: \"<xdive>\"\n    args: [\"mcp\"]\nz: 1\n")
    }

    /// An entry somebody wrote by hand, for an app that is gone.
    @Test(arguments: [("codex", "[mcp_servers.'xdive']\ncommand = '/gone/xdive'\n"), ("hermes", "mcp_servers:\n  xdive:\n    command: /gone/xdive # mine\n")])
    func anAppThatIsGoneIsNotConnected(id: String, text: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(try connect(id, nil).outcome.connected)
        try text.write(toFile: try #require(HarnessMCPInstaller.configPath(for: id, home: home.path)), atomically: true, encoding: .utf8)
        #expect(!HarnessMCPInstaller.isConnected(harnessID: id, home: home.path))
        #expect(try connect(id, nil).outcome.connected)
    }

    /// Codex and Hermes could not read what came out, and xdive said Connected.
    @Test(arguments: [
        ("codex", "mcp_servers = { a = { command = \"x\" } }\n"), ("codex", "mcp_servers.xdive.command = \"/bin/ls\"\n"), ("codex", "\"mcp_servers\".a.command = \"x\"\n"),
        ("codex", "[mcp_servers]\nxdive = { command = \"/bin/ls\" }\n"), ("codex", "[mcp_servers]\nxdive.command = \"/bin/ls\"\n"), ("codex", "[[mcp_servers]]\na = 1\n"),
        ("codex", "[mcp_servers.xdive]\ncommand = \"/bin/ls\"\n[mcp_servers.\"xdive\"]\n"), ("codex", "[mcp_servers.xdive\n"), ("codex", "a = \"\"\"\nno end\n"), ("codex", "just words\n"),
        ("hermes", "mcp_servers: { a: { command: x } }\n"), ("hermes", "mcp_servers: &all\n  a:\n    command: x\n"), ("hermes", "mcp_servers:\n\ta:\n\t\tcommand: x\n"),
        ("hermes", "mcp_servers:\n- a\n"), ("hermes", "mcp_servers:\n    a: 1\n  b: 2\n"), ("hermes", "{ mcp_servers: {} }\n"), ("hermes", "a: 1\n---\nb: 2\n"), ("hermes", "  a: 1\n"),
        ("hermes", "mcp_servers:\n  xdive: &x\n    command: /bin/ls\nb: *x\n"), ("hermes", "mcp_servers: {}\nmcp_servers: {}\n"), ("hermes", "just words\n"),
    ]) func whatCannotBeChangedSafelyStays(id: String, text: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let result = try connect(id, text)
        #expect(!result.outcome.connected && result.text == text)
        #expect(result.outcome.note == JSONText.Unreadable().errorDescription)
    }

    /// What was right before stays the same to the letter.
    @Test func ordinarySettingsAreWrittenAsBefore() throws {
        let toml = "command = \"<xdive>\"\nargs = [\"mcp\"]\n", yaml = "  xdive:\n    command: \"<xdive>\"\n    args: [\"mcp\"]\n"
        try expect("codex", "", becomes: "\n[mcp_servers.xdive]\n\(toml)")
        try expect("codex", "a = 1\n[projects.\"/a.b/c\"]\nt = \"x\"", becomes: "a = 1\n[projects.\"/a.b/c\"]\nt = \"x\"\n\n[mcp_servers.xdive]\n\(toml)")
        try expect("codex", "[mcp_servers.xdive]\nenabled = false\n# mine\ntimeout = 3\n\n[mcp_servers.xdive.env]\nA = \"b\"\n",
                   becomes: "[mcp_servers.xdive]\n\(toml)enabled = true\n# mine\ntimeout = 3\n\n[mcp_servers.xdive.env]\nA = \"b\"\n")
        try expect("hermes", "", becomes: "mcp_servers:\n\(yaml)")
        try expect("hermes", "---\na:\n- b: 1\nc: {\n}\n", becomes: "---\na:\n- b: 1\nc: {\n}\nmcp_servers:\n\(yaml)")
        try expect("hermes", "mcp_servers:\n  a:\n    command: x\n\n# more: here\nz: 1\n", becomes: "mcp_servers:\n  a:\n    command: x\n\n\(yaml)# more: here\nz: 1\n")
        try expect("hermes", "mcp_servers:\n  xdive:\n    command: /old\n  a:\n    command: x\n", becomes: "mcp_servers:\n\(yaml)  a:\n    command: x\n")
    }
}

@Test func devinDesktopConnectsOnlyToTheInstalledEditorsSettings() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-devin-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    let cmd = (try somewhere("xdive.app", in: home), ["mcp"])
    let old = home.appendingPathComponent(".codeium/windsurf/mcp_config.json").path
    let new = home.appendingPathComponent(".config/devin/mcp_config.json").path
    func connect() -> HarnessMCPInstaller.InstallOutcome {
        HarnessMCPInstaller.connect(harnessID: "windsurf", home: home.path, commandOverride: cmd)
    }
    _ = try somewhere("Applications/Windsurf.app", in: home)
    #expect(connect().configPaths == [old])
    #expect(!FileManager.default.fileExists(atPath: new))
    let original = try String(contentsOfFile: old, encoding: .utf8)
    _ = try somewhere("Applications/Devin.app", in: home)
    #expect(!HarnessMCPInstaller.isConnected(harnessID: "windsurf", home: home.path))
    #expect(HarnessMCPInstaller.configPath(for: "windsurf", home: home.path) == new)
    let outcome = connect()
    #expect(outcome.connected && outcome.configPaths == [new])
    #expect(try String(contentsOfFile: old, encoding: .utf8) == original)
    try FileManager.default.removeItem(at: home.appendingPathComponent("Applications/Windsurf.app"))
    #expect(HarnessMCPInstaller.isConnected(harnessID: "windsurf", home: home.path))
    #expect(HarnessMCPInstaller.configPath(for: "devin-desktop", home: home.path) == new)
}
