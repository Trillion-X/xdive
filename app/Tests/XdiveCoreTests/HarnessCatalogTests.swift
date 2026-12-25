import Foundation
import Testing
@testable import XdiveCore

@Suite struct HarnessCatalogTests {
    @Test func decodeAndProbeHarnessesNonInvasively() throws {
        let json = """
        {
          "schema_version": 1,
          "harnesses": [
            {
              "id": "opencode",
              "name": "OpenCode",
              "category": "cli",
              "binaries": ["opencode"],
              "app_bundles": [],
              "protocols": ["mcp", "acp"],
              "status_args": ["--version"],
              "connect_hint": "Connect via MCP",
              "default_socket_env": "OPENCODE_SOCKET"
            },
            {
              "id": "cursor",
              "name": "Cursor",
              "category": "ide",
              "binaries": ["cursor"],
              "app_bundles": ["Cursor.app"],
              "protocols": ["mcp"],
              "status_args": ["--version"],
              "connect_hint": "Add MCP in Cursor",
              "default_socket_env": "CURSOR_SOCKET"
            },
            {
              "id": "aider",
              "name": "Aider",
              "category": "cli",
              "binaries": ["aider"],
              "app_bundles": [],
              "protocols": ["openai-compat"],
              "status_args": ["--version"],
              "connect_hint": "Point Aider at local endpoint",
              "default_socket_env": "AIDER_SOCKET"
            },
            {
              "id": "custom-acp",
              "name": "Custom ACP",
              "category": "protocol",
              "binaries": [],
              "app_bundles": [],
              "protocols": ["acp"],
              "status_args": [],
              "connect_hint": "Any ACP harness",
              "default_socket_env": "CUSTOM_ACP_SOCKET"
            }
          ]
        }
        """

        let defs = try HarnessCatalog.decode(Data(json.utf8))
        #expect(defs.count == 4)

        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("xdive-v80-7-\(UUID().uuidString)")
        let binDir = root.appendingPathComponent("bin")
        let appsDir = root.appendingPathComponent("Applications")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let marker = root.appendingPathComponent("must-not-execute")
        let opencodeBin = binDir.appendingPathComponent("opencode")
        try "#!/bin/sh\necho ran > \"\(marker.path)\"\n".write(to: opencodeBin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: opencodeBin.path)

        let aiderNonExec = binDir.appendingPathComponent("aider")
        try "#!/bin/sh\nexit 0\n".write(to: aiderNonExec, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: aiderNonExec.path)

        let cursorApp = appsDir.appendingPathComponent("Cursor.app")
        try FileManager.default.createDirectory(at: cursorApp, withIntermediateDirectories: true)

        let probed = HarnessCatalog.probe(
            defs,
            env: ["PATH": binDir.path, "CUSTOM_ACP_SOCKET": "/tmp/acp.sock"],
            home: root.path,
            appsDirs: [appsDir.path],
            isExecutable: { $0.hasPrefix(root.path) && HarnessCatalog.defaultExecutableCheck($0) },
            isAppBundle: { $0.hasPrefix(root.path) && HarnessCatalog.defaultAppBundleCheck($0) }
        )
        let byId = Dictionary(uniqueKeysWithValues: probed.map { ($0.id, $0) })

        #expect(byId["opencode"]?.installed == true)
        #expect(byId["opencode"]?.connectMode == "mcp")
        #expect(byId["opencode"]?.detectedBinary == opencodeBin.path)

        #expect(byId["cursor"]?.installed == true)
        #expect(byId["cursor"]?.detectedApp == cursorApp.path)

        #expect(byId["aider"]?.installed == false)
        #expect(byId["aider"]?.connectMode == "not-installed")

        #expect(byId["custom-acp"]?.installed == true)
        #expect(byId["custom-acp"]?.connectMode == "unix-socket")

        #expect(!FileManager.default.fileExists(atPath: marker.path))

        let installedOnly = HarnessCatalog.detectInstalled(
            defs,
            includeLocalRuntimes: false,
            env: ["PATH": binDir.path, "CUSTOM_ACP_SOCKET": "/tmp/acp.sock"],
            home: root.path,
            appsDirs: [appsDir.path],
            isExecutable: { $0.hasPrefix(root.path) && HarnessCatalog.defaultExecutableCheck($0) },
            isAppBundle: { $0.hasPrefix(root.path) && HarnessCatalog.defaultAppBundleCheck($0) }
        )
        #expect(Set(installedOnly.map(\.id)) == ["opencode", "cursor", "custom-acp"])
    }

    @Test func canonicalRegistryCatalogLoadsWhenPresent() {
        let harnesses = HarnessCatalog.load()
        if !harnesses.isEmpty {
            #expect(harnesses.count >= 15)
            #expect(harnesses.contains(where: { $0.id == "opencode" }))
            #expect(harnesses.contains(where: { $0.id == "pi" }))
            #expect(harnesses.contains(where: { $0.id == "hermes" }))
        }
    }
}
