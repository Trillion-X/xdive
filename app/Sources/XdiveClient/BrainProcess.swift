import CryptoKit
import Darwin
import Foundation
import Network
import XdiveCore

/// Starts the local brain when nothing listens on the brain port, and stops it
/// when the app quits. Keys come in as environment variables for the child
/// only (never arguments, files, logs or the WebSocket), and are read from the
/// Keychain only when this class starts or checks its own brain: a brain
/// someone else runs never gets them. Output goes to
/// ~/Library/Logs/xdive/brain.log; the three logs before it stay as
/// brain.1.log to brain.3.log (`BrainLogs`). The child exits when the app goes away
/// (its stdin closes), so a crash never leaves a brain with stale keys behind.
public final class BrainProcess {
    public enum Outcome: Equatable {
        case alreadyRunning  // someone else's brain answered; we use it as is
        case started
        case failed(String)  // plain words for the UI
    }

    /// Updated on the main queue with the matching launch outcome.
    public private(set) var otherProgram: String?
    public private(set) var process: Process?
    public private(set) var args: [String] = []
    /// The command of the brain this object started last (nil before the first start).
    public private(set) var lastCommand: BrainLaunch.Command?
    private(set) var keysPrint: Int?
    private var stdinPipe: Pipe?
    /// The owner token of the brain this object started, and where it
    /// listens (public #958). Behind a lock: start() runs on `queue` and can
    /// take seconds, while sessions read the token on the main thread.
    private let tokenLock = NSLock()
    /// `port`: where the brain listens. `requested`: the port of the brain
    /// URL; they differ when another program held it (public #1048).
    private var owner: (token: String, host: String, port: Int, requested: Int)?
    /// Is the program on host:port a xdive brain? Replaced in tests.
    public var isXdiveBrain: (String, Int) -> Bool = { BrainProcess.probe(host: $0, port: $1) }
    /// A busy reply comes after only 750 ms. Give our service the same recovery time as three silent checks.
    public var stillAnswers: (String, Int) -> Bool = { host, port in
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        var misses = 0
        while misses < 3 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            switch BrainProcess.check(host: host, port: port, timeout: min(5, remaining)) {
            case .healthy: return true
            case .busy: misses = 0
            case .other: misses += 1
            }
        }
        return false
    }
    /// How many ports after the brain URL's port are tried when another
    /// program holds it (8766 to 8775 for the default 8765).
    public static let fallbackPorts = 10
    public var startTimeout: TimeInterval = 25
    /// Overrides for tests; the app uses the defaults.
    public var install: BrainLaunch.Install? = BrainProcess.readInstall()
    public var bundlePath = Bundle.main.bundlePath
    public var logURL = BrainProcess.defaultLogURL
    public var baseEnvironment = ProcessInfo.processInfo.environment
    let queue = DispatchQueue(label: "ai.xdive.brain")

    public static var defaultLogURL: URL {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/xdive")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("brain.log")
    }

    /// ~/Library/Application Support/xdive/brain.json, written by `make app`.
    public static var installURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let primary = appSupport.appendingPathComponent("xdive/brain.json")
        if FileManager.default.fileExists(atPath: primary.path) { return primary }
        let legacy = XdiveDataMove.legacyBrainInstallURL(appSupport: appSupport)
        return FileManager.default.fileExists(atPath: legacy.path) ? legacy : primary
    }

    public static func readInstall() -> BrainLaunch.Install? {
        guard let d = try? Data(contentsOf: installURL) else { return nil }
        return try? JSONDecoder().decode(BrainLaunch.Install.self, from: d)
    }

    public static var uvCandidates: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/.local/bin/uv", "/opt/homebrew/bin/uv", "/usr/local/bin/uv", home + "/.cargo/bin/uv"]
    }

    /// A subcommand of the service, such as `speech-model status`.
    public static func tool(_ arguments: [String]) throws -> BrainLaunch.Command {
        try BrainLaunch.tool(install: readInstall(), bundlePath: Bundle.main.bundlePath, uvCandidates: uvCandidates,
                             arguments: arguments, exists: { FileManager.default.fileExists(atPath: $0) })
    }

    public init() {}

    public var running: Bool { process?.isRunning == true }

    /// The owner token for a session to `brainURL`, only when that is the
    /// brain this object started and it still runs; never for a remote brain
    /// or one someone else started.
    public func ownerToken(for brainURL: URL) -> String? {
        ownerConnection(for: brainURL)?.token
    }

    /// The session URL and owner token for the brain this object started:
    /// the URL names the literal address that brain bound (127.0.0.1, not
    /// "localhost"), so the name cannot resolve to another listener such
    /// as one on [::1] that would relay the proof. nil for any other brain.
    public func ownerConnection(for brainURL: URL) -> (url: URL, token: String)? {
        // A restart must never pair the old token with a different port.
        guard let ep = BrainLaunch.localEndpoint(brainURL.absoluteString),
              let own = tokenLock.withLock({ running ? owner : nil }),
              own.host == ep.host, own.port == ep.port || own.requested == ep.port,
              var c = URLComponents(url: brainURL, resolvingAgainstBaseURL: false) else { return nil }
        c.percentEncodedHost = own.host.contains(":") ? "[\(own.host)]" : own.host
        c.port = own.port
        guard let url = c.url else { return nil }
        return (url, own.token)
    }

    /// Where the brain this object started listens, while it runs.
    public var listeningPort: Int? {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        return running ? owner?.port : nil
    }

    /// The brain URL's port is held by another program and our brain listens
    /// on the next free one: one sentence for Settings, else nil.
    public var movedNote: String? {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        guard running, let o = owner, o.port != o.requested else { return nil }
        return "Port \(o.requested) is used by another program, so xdive's service "
            + "listens on \(o.port) this time."
    }

    private func setOwner(_ value: (token: String, host: String, port: Int, requested: Int)?) {
        tokenLock.lock()
        owner = value
        tokenLock.unlock()
    }

    /// True when something accepts TCP connections on host:port.
    public static func listening(host: String, port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr(host == "::1" ? "127.0.0.1" : host)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return r == 0
    }

    /// Only for an occupied local endpoint, on the launch queue. With more than one possible owner, name none.
    static func listenerName(port: Int) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "+c", "0", "-a", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fc"]
        return listenerName(from: process)
    }

    static func listenerName(from process: Process) -> String? {
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.environment = [:]
        // Both the pipe and the process can keep us waiting, even after the other has closed.
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        let deadline = DispatchTime.now() + 3
        do { try process.run() } catch { return nil }
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            try? output.fileHandleForReading.close()
        }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            guard DispatchTime.now() < deadline else { return nil }
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                data.append(contentsOf: buffer.prefix(n))
            } else if n == 0 && !process.isRunning {
                break
            } else if n < 0 && errno != EAGAIN && errno != EINTR {
                return nil
            } else {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        guard process.terminationStatus == 0 else { return nil }
        let names = Set(String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.first == "c" }.map { String($0.dropFirst()) })
        return names.count == 1 ? names.first : nil
    }

    /// Make sure a brain answers at `brainURL`. Starts one when the URL is
    /// local and nothing listens; restarts our own child when a key changed. `keys` (the Keychain read) is called only for
    /// a brain this object starts or already owns. Calls `done` on the main queue.
    public func ensure(brainURL: String,
                       keys: @escaping () -> [String: String], done: @escaping (Outcome) -> Void) {
        guard let ep = BrainLaunch.localEndpoint(brainURL) else {
            DispatchQueue.main.async { done(.alreadyRunning) }  // remote brain: not ours to start
            return
        }
        queue.async { [self] in
            var current: [String: String]?
            if running {
                let k = keys()
                current = k
                if keysPrint != BrainLaunch.fingerprint(k) { stopNow() }
            }
            // The brain URL changed (another port) while our brain runs, maybe
            // on the port it moved to: it is not the brain for this URL, and a
            // session there would get no owner token. Stop it; one starts below.
            if running, let u = URL(string: brainURL), ownerToken(for: u) == nil { stopNow() }
            // start() waits for the first listener on this same serial queue.
            if running, let port = listeningPort, Self.listening(host: ep.host, port: port), stillAnswers(ep.host, port) {
                DispatchQueue.main.async { done(.started) }
                return
            }
            if running { stopNow() }  // hung or no longer listening
            var port = ep.port
            if Self.listening(host: ep.host, port: ep.port) {
                if isXdiveBrain(ep.host, ep.port) {
                    // A xdive brain someone else runs: never given our keys.
                    let name = Self.listenerName(port: ep.port)
                    DispatchQueue.main.async { self.otherProgram = name; done(.alreadyRunning) }
                    return
                }
                // Another program holds the port (Docker Desktop, public #1048):
                // never used as the brain. Ours starts on the next free port.
                let next = Self.nextFreePort(after: ep.port, count: Self.fallbackPorts) {
                    !Self.listening(host: ep.host, port: $0)
                }
                guard let next else {
                    let why = BrainLaunch.foreignListenerNote(program: Self.listenerName(port: ep.port))
                    DispatchQueue.main.async { done(.failed(why)) }
                    return
                }
                port = next
            }
            let outcome = start(host: ep.host, port: port, requested: ep.port,
                                keys: current ?? keys())
            DispatchQueue.main.async { done(outcome) }
        }
    }

    /// The first port after `port` (up to `count` of them) that `isFree` accepts.
    static func nextFreePort(after port: Int, count: Int, isFree: (Int) -> Bool) -> Int? {
        guard port < 65535, count > 0 else { return nil }
        return (port + 1...min(port + count, 65535)).first(where: isFree)
    }

    /// Both replies identify xDive before a session is opened or any keys are read.
    public static func probe(host: String, port: Int, timeout: TimeInterval = 2) -> Bool {
        check(host: host, port: port, timeout: timeout) != .other
    }

    private enum Reply { case healthy, busy, other }

    private static func check(host: String, port: Int, timeout: TimeInterval) -> Reply {
        guard let number = UInt16(exactly: port), let endpoint = NWEndpoint.Port(rawValue: number),
              ["127.0.0.1", "localhost", "::1"].contains(host) else { return .other }
        // URLSession can discard close code 1013. Read the single close frame xDive sends before disconnecting.
        let line = NWConnection(host: NWEndpoint.Host(host), port: endpoint, using: .tcp)
        defer { line.cancel() }
        let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let authority = host == "::1" ? "[::1]" : host
        let request = "GET /v1/xdive-probe HTTP/1.1\r\nHost: \(authority):\(port)\r\n"
            + "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n"
        let finished = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var answer = Reply.other
        line.start(queue: .global())
        line.send(content: Data(request.utf8), completion: .idempotent)
        line.receive(minimumIncompleteLength: 4096, maximumLength: 4096) { data, _, _, _ in
            defer { finished.signal() }
            guard let data, let split = data.range(of: Data("\r\n\r\n".utf8)) else { return }
            let headers = String(decoding: data[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let challenge = Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
            let accept = Data(Insecure.SHA1.hash(data: challenge)).base64EncodedString()
            guard headers.first?.hasPrefix("HTTP/1.1 101 ") == true,
                  headers.contains("Sec-WebSocket-Accept: " + accept) else { return }
            let frame = data[split.upperBound...]
            guard frame.count >= 4, frame.first == 0x88, frame.dropFirst().first.map(Int.init) == frame.count - 2 else { return }
            let code = frame.dropFirst(2).prefix(2).reduce(0) { $0 * 256 + Int($1) }
            let reason = String(decoding: frame.dropFirst(4), as: UTF8.self)
            lock.withLock {
                switch (code, reason) {
                case (1008, "expected /v1/session"): answer = .healthy
                case (1013, "state unavailable"): answer = .busy
                default: answer = .other
                }
            }
        }
        guard finished.wait(timeout: .now() + timeout) == .success else { return .other }
        return lock.withLock { answer }
    }

    func start(host: String, port: Int, requested: Int? = nil,
               keys: [String: String]) -> Outcome {
        let cmd: BrainLaunch.Command
        do {
            cmd = try BrainLaunch.command(
                install: install ?? Self.readInstall(), bundlePath: bundlePath, uvCandidates: Self.uvCandidates,
                host: host, port: port,
                exists: { FileManager.default.fileExists(atPath: $0) })
        } catch {
            return .failed(BrainLaunch.notInstalledMessage)
        }
        lastCommand = cmd
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cmd.executable)
        p.arguments = cmd.arguments
        let token = BrainLaunch.newOwnerToken()
        let env = BrainLaunch.childEnvironment(base: baseEnvironment, keys: keys, ownerToken: token)
        if let workspace = env["XDIVE_WORKSPACE_DIR"], !workspace.isEmpty, workspace != "/" {
            try? FileManager.default.createDirectory(atPath: workspace, withIntermediateDirectories: true)
            p.currentDirectoryURL = URL(fileURLWithPath: workspace)
        }
        p.environment = env
        let log = logURL
        // Owner-only log (0600): it never holds keys, but it holds what the brain said.
        // The last run's log moves to brain.1.log first, so a restart after the
        // brain stopped keeps the error that stopped it.
        BrainLogs.rotate(log)
        if let h = try? FileHandle(forWritingTo: log) {
            p.standardOutput = h
            p.standardError = h
        }
        let pipe = Pipe()  // we keep the write end; it closes when this app exits
        p.standardInput = pipe
        do {
            try p.run()
        } catch {
            return .failed("xdive's service (\(cmd.executable)) could not start: \(error.localizedDescription)")
        }
        process = p
        setOwner((token, host, port, requested ?? port))
        keysPrint = BrainLaunch.fingerprint(keys)
        stdinPipe = pipe
        let deadline = Date().addingTimeInterval(startTimeout)
        while Date() < deadline {
            if Self.listening(host: host, port: port) { return .started }
            if !p.isRunning { break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        let tail = BrainLaunch.redact(logTail(), secrets: Array(keys.values))
        stopNow()
        return .failed(BrainLaunch.explain(logTail: tail, port: port, bundled: cmd.bundled))
    }

    /// The app went away without quitting cleanly (tests only): close the
    /// brain's stdin as a crash would, and forget the child.
    func simulateAppExit() {
        try? stdinPipe?.fileHandleForWriting.close()
        stdinPipe = nil
    }

    func logTail(bytes: Int = 4000) -> String {
        guard let d = try? Data(contentsOf: logURL) else { return "" }
        return String(decoding: d.suffix(bytes), as: UTF8.self)
    }

    func stopNow() {
        guard let p = process else { return }
        if p.isRunning {
            func waitForExit(seconds: Int) {
                let deadline = DispatchTime.now() + .seconds(seconds)
                while p.isRunning, DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            }
            p.terminate()
            waitForExit(seconds: 3)
            if p.isRunning {
                kill(p.processIdentifier, SIGKILL)
                waitForExit(seconds: 1)
            }
        }
        try? stdinPipe?.fileHandleForWriting.close()
        stdinPipe = nil
        process = nil
        setOwner(nil)
        keysPrint = nil
    }

    /// Stop the brain we started (no-op for a brain someone else runs).
    public func stop() { queue.sync { stopNow() } }
}
