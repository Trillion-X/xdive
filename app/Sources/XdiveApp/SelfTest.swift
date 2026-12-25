import AppKit
import Darwin
import XdiveClient
import XdiveCore

/// `xdive --self-test DIR`: proves this copy of the app works on this Mac,
/// the way a first launch would, without touching the user's setup.
///
/// It asks for a session before anybody agreed to what is sent: the gate must
/// hold (no brain, no session, so no frame). It then agrees the way "I
/// understand" does, and the waiting session opens: the app starts its own
/// brain (the bundled one in a DMG build) on a free loopback port and connects
/// to it. Settings live in a throwaway defaults suite, history is off, no
/// Keychain item is read, and the session runs without screen capture or the
/// input tap (it sends plain gray frames), so no permission is asked, nothing
/// on screen is recorded, and nothing is clicked or typed. No window opens.
///
/// Writes DIR/result.json and DIR/brain.log. Exits 0 when the session is open.
enum SelfTest {
    static let suite = "ai.xdive.app.selftest"
    static var started = Date()
    static var result: [String: Any] = [:]

    static func run(outDir: String, timeout: TimeInterval = 90) {
        let out = URL(fileURLWithPath: outDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        guard let store = UserDefaults(suiteName: suite) else { exit(2) }
        store.removePersistentDomain(forName: suite)
        let port = freePort()
        store.set("ws://127.0.0.1:\(port)/v1/session", forKey: "brainURL")
        AppState.store = store
        AppState.memoryDirectory = out.appendingPathComponent("memory", isDirectory: true)
        HistoryStore.enabled = false

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let state = AppState.shared
        state.brainKeys = { _ in [:] }
        state.savedKeyAccounts = { [] }
        state.quietSessions = true
        state.brain.logURL = out.appendingPathComponent("brain.log")
        result = ["bundle": Bundle.main.bundlePath, "port": port, "ok": false]

        var disclosureRequests = 0
        state.showDisclosure = { disclosureRequests += 1 }
        result["disclosure_accepted_at_start"] = state.disclosureAccepted
        state.connect()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            let held = !state.disclosureAccepted && state.session == nil && !state.brain.running
                && state.brain.lastCommand == nil && state.needsDisclosure && disclosureRequests > 0
            result["disclosure_gate_held"] = held
            started = Date()
            state.acceptDisclosure()
            poll(state, out: out, deadline: Date().addingTimeInterval(timeout))
        }
        app.run()
    }

    static func poll(_ state: AppState, out: URL, deadline: Date) {
        if state.status != .connected && Date() < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { poll(state, out: out, deadline: deadline) }
            return
        }
        result["seconds"] = (Date().timeIntervalSince(started) * 10).rounded() / 10
        result["ok"] = state.status == .connected && result["disclosure_gate_held"] as? Bool == true
        result["session"] = "\(state.status)"
        if let cmd = state.brain.lastCommand {
            result["brain_executable"] = cmd.executable
            result["brain_arguments"] = cmd.arguments
            result["brain_bundled"] = cmd.bundled
        }
        state.session?.close()
        state.brain.stop()
        UserDefaults.standard.removePersistentDomain(forName: suite)
        if let d = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: out.appendingPathComponent("result.json"))
            FileHandle.standardOutput.write(d + Data("\n".utf8))
        }
        exit(result["ok"] as? Bool == true ? 0 : 1)
    }

    /// A loopback port nobody listens on, so the test starts its own brain
    /// even when another brain already runs on 8765.
    static func freePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) } }
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}
