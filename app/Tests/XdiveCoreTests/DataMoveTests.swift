import Foundation
#if canImport(Darwin)
import Darwin
#endif
import Testing
import XdiveCore

private func makeTempHome() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("xdive-datamove-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func bindUnixSocket(at path: String, listenBacklog: Int32 = 4) -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8CString)
    guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
        close(fd)
        return nil
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for i in 0..<bytes.count {
            raw[i] = UInt8(bitPattern: bytes[i])
        }
    }
    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    let bound = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            bind(fd, sa, len)
        }
    }
    guard bound == 0 else {
        close(fd)
        return nil
    }
    if listenBacklog > 0 {
        guard listen(fd, listenBacklog) == 0 else {
            close(fd)
            return nil
        }
    }
    return fd
}

@Test
func migrateConfigDirCopiesAllFilesRewritesStale8182AndIsIdempotent() throws {
    let home = try makeTempHome()
    defer { try? FileManager.default.removeItem(at: home) }

    let fm = FileManager.default
    let oldDir = home.appendingPathComponent(".config/freefall", isDirectory: true)
    try fm.createDirectory(at: oldDir, withIntermediateDirectories: true)

    let legacyToml = """
    # Local Meta Muse Glimmer 1.5 (30B) on M5 Max (:8182)
    provider = "openai-compatible:muse-glimmer-1.5-30b"
    reasoning_effort = "low"

    [base_urls]
    openai-compatible = "http://127.0.0.1:8182/v1"
    """
    let seatNames = """
    {
      "names": [
        {"name": "Lisa", "sex": "female"},
        {"name": "Cassandra", "sex": "female"},
        {"name": "Jennifer", "sex": "female"},
        {"name": "Robbie", "sex": "male"},
        {"name": "Alec", "sex": "male"},
        {"name": "Linda", "sex": "female"}
      ]
    }
    """
    let seats = #"{"client:mcp_1":{"name":"Lisa","voice":"record:voice:kokoro-af_alloy"}}"#
    let speed = #"{"rows":{"speech.seat.Lisa":{"speed":1.25}}}"#

    try legacyToml.write(to: oldDir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
    try seatNames.write(to: oldDir.appendingPathComponent("seat-names.json"), atomically: true, encoding: .utf8)
    try seats.write(to: oldDir.appendingPathComponent("seats.json"), atomically: true, encoding: .utf8)
    try speed.write(to: oldDir.appendingPathComponent("speech-speed.json"), atomically: true, encoding: .utf8)

    // First run migrates all 4 files
    let migrated = XdiveDataMove.migrateConfigDir(home: home, fm: fm)
    #expect(migrated == true)

    let newDir = home.appendingPathComponent(".config/xdive", isDirectory: true)
    let migratedToml = try String(contentsOf: newDir.appendingPathComponent("config.toml"), encoding: .utf8)
    #expect(migratedToml.contains("http://127.0.0.1:8181/v1"))
    #expect(!migratedToml.contains(":8182"))
    #expect(migratedToml.contains("mlx-community/Qwen4-35B-A3B-4bit"))

    let migratedNames = try String(contentsOf: newDir.appendingPathComponent("seat-names.json"), encoding: .utf8)
    for expected in ["Lisa", "Cassandra", "Jennifer", "Robbie", "Alec", "Linda"] {
        #expect(migratedNames.contains(expected))
    }
    #expect(fm.fileExists(atPath: newDir.appendingPathComponent("seats.json").path))
    #expect(fm.fileExists(atPath: newDir.appendingPathComponent("speech-speed.json").path))
    #expect(fm.fileExists(atPath: oldDir.appendingPathComponent(".migrated-to-xdive").path))

    // Legacy backup remains intact
    let backupToml = try String(contentsOf: oldDir.appendingPathComponent("config.toml"), encoding: .utf8)
    #expect(backupToml.contains(":8182"))

    // Second run is idempotent and does NOT overwrite user edits in ~/.config/xdive
    let customToml = "# User edited config\nprovider = \"openai-compatible:custom\"\n"
    try customToml.write(to: newDir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
    let migratedAgain = XdiveDataMove.migrateConfigDir(home: home, fm: fm)
    #expect(migratedAgain == false)
    let preservedToml = try String(contentsOf: newDir.appendingPathComponent("config.toml"), encoding: .utf8)
    #expect(preservedToml == customToml)
}

@Test
func sweepStaleControlSocketsRemovesOnlyDeadSocketsAndPreservesLiveOnes() throws {
    let home = try makeTempHome()
    defer { try? FileManager.default.removeItem(at: home) }

    let fm = FileManager.default
    let xdiveDir = home.appendingPathComponent(".xdive", isDirectory: true)
    try fm.createDirectory(at: xdiveDir, withIntermediateDirectories: true)

    // Keep path short enough for sockaddr_un.sun_path (104 bytes on macOS)
    let shortRoot = URL(fileURLWithPath: "/tmp/xd-sw-\(Int.random(in: 1000...9999))", isDirectory: true)
    defer { try? fm.removeItem(at: shortRoot) }
    let shortXdive = shortRoot.appendingPathComponent(".xdive", isDirectory: true)
    try fm.createDirectory(at: shortXdive, withIntermediateDirectories: true)

    // 1. Live listening socket (must survive!)
    let liveSock = shortXdive.appendingPathComponent("control-8765.sock")
    let liveFd = try #require(bindUnixSocket(at: liveSock.path))
    defer { close(liveFd) }

    // 2. Three dead/orphaned sockets (bound then closed — must be swept!)
    var deadSocks: [URL] = []
    for port in [20101, 20102, 20103] {
        let sock = shortXdive.appendingPathComponent("control-\(port).sock")
        let fd = try #require(bindUnixSocket(at: sock.path))
        close(fd)
        deadSocks.append(sock)
    }

    // 3. Regular file matching name pattern? Must NOT be deleted because it's not a socket!
    let regularFile = shortXdive.appendingPathComponent("control-not-a-socket.sock")
    try "hello".write(to: regularFile, atomically: true, encoding: .utf8)

    // 4. Unrelated state file (must survive!)
    let stateFile = shortXdive.appendingPathComponent("seats.json")
    try "{}".write(to: stateFile, atomically: true, encoding: .utf8)

    let swept = XdiveDataMove.sweepStaleControlSockets(home: shortRoot, fm: fm)
    #expect(swept == 3)

    #expect(fm.fileExists(atPath: liveSock.path))
    for dead in deadSocks {
        #expect(!fm.fileExists(atPath: dead.path))
    }
    #expect(fm.fileExists(atPath: regularFile.path))
    #expect(fm.fileExists(atPath: stateFile.path))
}
