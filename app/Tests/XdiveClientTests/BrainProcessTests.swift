import Darwin
import Foundation
import Testing
@testable import XdiveClient
@testable import XdiveCore

/// Starting the local brain the way xdive.app does. The live tests need the
/// repo's .venv (`make app` or `scripts/install.sh --brain`) and are skipped
/// without it. They bind 127.0.0.1 only and use the scripted demo model or a
/// synthetic key with no network call.
@Suite(.serialized) struct BrainProcessTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().path
    static let venvPython = root + "/.venv/bin/python"
    static var hasVenv: Bool { FileManager.default.isExecutableFile(atPath: venvPython) }
    static let syntheticKey = "sk-or-v1-synthetic-\(UUID().uuidString)"

    func scratchLog(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("freefall-test-\(name)-\(UUID().uuidString).log")
    }

    func freePort() -> Int {
        for _ in 0..<20 {
            let p = Int.random(in: 20000...40000)
            if !BrainProcess.listening(host: "127.0.0.1", port: p) { return p }
        }
        return 28765
    }

    /// A brain like the app's, with no key in its inherited environment, so
    /// the only way a key can reach the child is the `keys` we hand it.
    func repoBrain(_ name: String) -> BrainProcess {
        let b = BrainProcess()
        b.install = BrainLaunch.Install(python: Self.venvPython, root: Self.root)
        b.logURL = scratchLog(name)
        b.baseEnvironment = ProcessInfo.processInfo.environment.filter { !$0.key.hasSuffix("_API_KEY") }
        return b
    }

    /// `ensure` calls back on the main queue; wait for it from any thread.
    func ensure(_ b: BrainProcess, url: String, keys: @escaping () -> [String: String]) -> BrainProcess.Outcome {
        let lock = NSLock()
        var out: BrainProcess.Outcome?
        b.ensure(brainURL: url, keys: keys) { o in lock.withLock { out = o } }
        let deadline = Date().addingTimeInterval(30)
        while lock.withLock({ out }) == nil, Date() < deadline {
            if Thread.isMainThread { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) } else { Thread.sleep(forTimeInterval: 0.02) }
        }
        return lock.withLock { out } ?? .failed("timeout")
    }

    func ensure(_ b: BrainProcess, port: Int, keys: @escaping () -> [String: String]) -> BrainProcess.Outcome {
        ensure(b, url: "ws://127.0.0.1:\(port)/v1/session", keys: keys)
    }

    /// argv of a running process (KERN_PROCARGS2), what `ps` shows.
    func arguments(of pid: pid_t) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        let parts = buf[4..<size].split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
        return Array(parts.dropFirst().prefix(argc))  // drop the exec path
    }

    /// A TCP listener standing in for a brain someone else started.
    func foreignListener(port: Int) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        listen(fd, 4)
        return fd
    }

    @Test func notInstalledSaysWhatToRun() {
        let b = BrainProcess()
        b.install = BrainLaunch.Install(python: "/nonexistent/python", root: "/nonexistent")
        b.bundlePath = "/nonexistent/app/build/xdive.app"
        b.logURL = scratchLog("missing")
        #expect(b.start(host: "127.0.0.1", port: freePort(), keys: [:])
            == .failed(BrainLaunch.notInstalledMessage))
        #expect(!b.running)
    }

    @Test func brainThatExitsIsExplained() throws {
        let tmpBundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdive-exits-\(UUID().uuidString).app", isDirectory: true)
        let macOSDir = tmpBundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpBundle) }
        try FileManager.default.createSymbolicLink(
            at: macOSDir.appendingPathComponent("xdive-service"),
            withDestinationURL: URL(fileURLWithPath: "/usr/bin/false")
        )

        let b = BrainProcess()
        b.install = BrainLaunch.Install(python: nil, root: nil)
        b.bundlePath = tmpBundle.path
        b.logURL = scratchLog("exits")
        b.startTimeout = 5
        guard case .failed(let why) = b.start(host: "127.0.0.1", port: freePort(), keys: [:]) else {
            Issue.record("expected a failure")
            return
        }
        #expect(why.contains("brain.log") || why.hasPrefix("xdive's service stopped"), "why: \(why)")
        #expect(!b.running)
    }

    @Test(arguments: [false, true]) func aStuckListenerLookupEndsAfterThreeSeconds(closesOutput: Bool) {
        let lookup = Process()
        lookup.executableURL = URL(fileURLWithPath: "/bin/sh")
        let sleep = closesOutput ? "exec /bin/sleep 6 >&-" : "exec /bin/sleep 6"
        lookup.arguments = ["-c", "echo cUnfinished; " + sleep]
        let start = ProcessInfo.processInfo.systemUptime
        let name = BrainProcess.listenerName(from: lookup)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        #expect(name == nil)
        #expect(elapsed >= 2.9 && elapsed < 5)
        let until = Date().addingTimeInterval(1)
        while lookup.isRunning && Date() < until { Thread.sleep(forTimeInterval: 0.01) }
        #expect(!lookup.isRunning)
    }


    /// A loopback service that replies to the app's real WebSocket check, then ignores a polite stop.
    @Test func aBusyServiceKeepsItsPortUntilItHasTimeToRecover() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("busy-\(UUID()).app")
        let programs = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: app) }
        let service = programs.appendingPathComponent("xdive-service")
        try Data(#"""
        #!/usr/bin/python3
        import base64, hashlib, http.server, signal, struct, sys, time
        class Probe(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def do_GET(self):
                key = self.headers['Sec-WebSocket-Key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
                self.send_response_only(101, 'Switching Protocols')
                self.send_header('Upgrade', 'websocket')
                self.send_header('Connection', 'Upgrade')
                self.send_header('Sec-WebSocket-Accept', base64.b64encode(hashlib.sha1(key.encode()).digest()).decode())
                self.end_headers()
                code, reason = self.server.replies.pop(0) if self.server.replies else (1013, b'state unavailable')
                if code == 1013: time.sleep(0.75)
                self.close_connection = True
                self.wfile.write(struct.pack('!BBH', 0x88, 2 + len(reason), code) + reason)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        server = http.server.HTTPServer(('127.0.0.1', int(sys.argv[sys.argv.index('--port') + 1])), Probe)
        server.replies = [(1013, b'try later'), (1008, b'expected /v1/session')]
        server.serve_forever()
        """#.utf8).write(to: service)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: service.path)
        let owner = BrainProcess(), visitor = BrainProcess(), port = freePort()
        owner.bundlePath = app.path
        owner.install = .init(python: nil, root: nil)
        owner.logURL = app.appendingPathComponent("probe.log")
        owner.baseEnvironment = ["XDIVE_WORKSPACE_DIR": app.path]
        visitor.bundlePath = "/nonexistent/app"
        visitor.install = .init(python: "/nonexistent/python", root: "/nonexistent")
        defer { owner.stop(); visitor.stop() }
        let host = "127.0.0.1"
        try #require(owner.start(host: host, port: port, keys: [:]) == .started)
        let child = try #require(owner.process)
        #expect(!visitor.isXdiveBrain(host, port), "an unrelated 1013 does not identify our service")
        #expect(owner.stillAnswers(host, port), "1008 means healthy")
        var asked = false
        #expect(ensure(visitor, port: port, keys: { asked = true; return [:] }) == .alreadyRunning)
        #expect(!asked && !visitor.running)
        let start = ProcessInfo.processInfo.systemUptime
        #expect(!owner.stillAnswers(host, port))
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        #expect(elapsed >= 14 && elapsed < 18)
        owner.stop()
        #expect(!child.isRunning, "stop must wait even after a forced exit")
        #expect(!BrainProcess.listening(host: host, port: port))
    }

    /// A service that hangs still runs and still holds its port, so a new line to it leads nowhere for good.
    @Test func ourServiceThatHangsIsEndedAndStartedAgain() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-hangs-\(UUID().uuidString).app", isDirectory: true)
        let programs = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: app) }
        // It takes every line and never says a word.
        let service = programs.appendingPathComponent("xdive-service")
        try Data("""
        #!/bin/sh
        while [ $# -gt 0 ]; do [ "$1" = --port ] && port=$2; shift; done
        exec /usr/bin/nc -k -l 127.0.0.1 "$port"
        """.utf8).write(to: service)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: service.path)
        let b = BrainProcess()
        b.install = BrainLaunch.Install(python: nil, root: nil)
        b.bundlePath = app.path
        b.logURL = scratchLog("hangs")
        defer { b.stop() }
        let port = freePort()
        #expect(ensure(b, port: port, keys: { [:] }) == .started)
        let first = try #require(b.process)
        b.stillAnswers = { _, _ in true }
        #expect(ensure(b, port: port, keys: { [:] }) == .started && b.process === first, "one that answers stays")
        var asked: [Int] = []
        b.stillAnswers = { asked.append($1); return false }
        #expect(ensure(b, port: port, keys: { [:] }) == .started)
        #expect(asked == [port] && b.process !== first && b.running && !first.isRunning)
        #expect(b.listeningPort == port, "the next one gets the same port")
    }

    @Test(arguments: [false, true]) func replaceOnlyAServiceThatStoppedListening(stillStarting: Bool) throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-listener-\(UUID()).app")
        let programs = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: app) }
        let service = programs.appendingPathComponent("xdive-service")
        // One starts slowly. The other closes its port after the startup check but keeps running.
        try Data("""
        #!/bin/sh
        while [ $# -gt 0 ]; do [ "$1" = --port ] && port=$2; shift; done
        echo $$ >> "$0.starts"
        if [ "\(stillStarting)" = true ]; then
            sleep 0.5
            exec /usr/bin/nc -k -l 127.0.0.1 "$port"
        fi
        /usr/bin/nc -l 127.0.0.1 "$port"
        exec /bin/sleep 30
        """.utf8).write(to: service)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: service.path)
        let b = BrainProcess(), port = freePort()
        b.install = BrainLaunch.Install(python: nil, root: nil)
        b.bundlePath = app.path
        b.logURL = scratchLog("lost-listener")
        defer { b.stop() }
        if stillStarting {
            b.stillAnswers = { _, _ in true }
            b.ensure(brainURL: "ws://127.0.0.1:\(port)/v1/session", keys: { [:] }) { result in
                #expect(result == .started)
            }
            #expect(ensure(b, port: port, keys: { [:] }) == .started)
            let starts = try String(contentsOfFile: service.path + ".starts", encoding: .utf8)
            #expect(starts.split(separator: "\n").count == 1 && b.running)
            return
        }
        try #require(ensure(b, port: port, keys: { [:] }) == .started)
        let first = try #require(b.process)
        defer { if first.isRunning { first.terminate() } }
        let until = Date().addingTimeInterval(2)
        while BrainProcess.listening(host: "127.0.0.1", port: port), Date() < until { Thread.sleep(forTimeInterval: 0.02) }
        try #require(first.isRunning && !BrainProcess.listening(host: "127.0.0.1", port: port))
        #expect(ensure(b, port: port, keys: { [:] }) == .started)
        #expect(!first.isRunning && b.process !== first && b.running)
    }

    @Test func userRunBrainGetsNoKeys() {
        let b = BrainProcess()
        b.isXdiveBrain = { _, _ in true }  // a xdive brain someone else started
        b.logURL = scratchLog("foreign")
        let port = freePort()
        let fd = foreignListener(port: port)
        defer { close(fd) }
        var asked = false
        #expect(ensure(b, port: port, keys: { asked = true; return ["OPENROUTER_API_KEY": Self.syntheticKey] })
            == .alreadyRunning)
        #expect(b.otherProgram?.isEmpty == false)
        #expect(!asked, "the Keychain must not even be read for a brain we did not start")
        #expect(!b.running && b.process == nil)
        // A remote brain: same.
        #expect(ensure(b, url: "wss://brain.example.com/v1/session",
                       keys: { asked = true; return [:] }) == .alreadyRunning)
        #expect(!asked && b.process == nil)
    }

    // MARK: Only a real Freefall brain on the port

    /// A port whose next one is free too, for the moved-brain tests.
    func freePortPair() -> Int {
        for _ in 0..<40 {
            let p = Int.random(in: 20000...40000)
            if !BrainProcess.listening(host: "127.0.0.1", port: p), !BrainProcess.listening(host: "127.0.0.1", port: p + 1) {
                return p
            }
        }
        return 28765
    }

    @Test func theNextFreePortIsTheFirstFreeOneAfterTheURLsPort() {
        #expect(BrainProcess.nextFreePort(after: 8765, count: 10) { _ in true } == 8766)
        #expect(BrainProcess.nextFreePort(after: 8765, count: 10) { $0 >= 8770 } == 8770)
        #expect(BrainProcess.nextFreePort(after: 8765, count: 10) { $0 == 8776 } == nil, "never past the tenth")
        #expect(BrainProcess.nextFreePort(after: 65535, count: 10) { _ in true } == nil)
        #expect(BrainProcess.fallbackPorts == 10)
    }

    @Test func aPlainListenerOrNothingIsNotAFreefallBrain() {
        let port = freePort()
        #expect(!BrainProcess.probe(host: "127.0.0.1", port: port), "nothing listens")
        let fd = foreignListener(port: port)
        defer { close(fd) }
        let start = Date()
        #expect(!BrainProcess.probe(host: "127.0.0.1", port: port), "accepts TCP, never answers the WebSocket")
        #expect(Date().timeIntervalSince(start) < 2.5, "the check is capped")
    }

    @Test func anotherProgramOnThePortIsNotUsedAndAllPortsTakenSaysSo() {
        let b = BrainProcess()
        b.logURL = scratchLog("taken")
        b.install = BrainLaunch.Install(python: "/nonexistent/python", root: "/nonexistent")
        b.bundlePath = "/nonexistent/app/build/xdive.app"
        b.isXdiveBrain = { _, _ in false }
        let port = freePortPair()
        let fd = foreignListener(port: port)
        defer { close(fd) }
        // Not a Freefall brain: never .alreadyRunning; ours is started next to
        // it (here the brain is not installed, so the start says so).
        #expect(ensure(b, port: port, keys: { [:] }) == .failed(BrainLaunch.notInstalledMessage))
        #expect(b.lastCommand == nil)
    }

    @Test(.enabled(if: BrainProcessTests.hasVenv)) func aProgramOnThePortMovesOurBrainToTheNextPort() throws {
        let b = repoBrain("moved")
        let port = freePortPair()
        let fd = foreignListener(port: port)  // Docker Desktop on the brain's port (public #1048)
        defer { close(fd) }
        var asked = 0
        let url = "ws://127.0.0.1:\(port)/v1/session"
        #expect(ensure(b, url: url, keys: { asked += 1; return [:] }) == .started, "log: \(b.logTail())")
        #expect(b.listeningPort == port + 1)
        #expect(asked == 1, "our own brain gets its keys")
        // The session goes to where our brain listens, with our proof.
        let asked8765 = try #require(URL(string: url))
        let own = try #require(b.ownerConnection(for: asked8765))
        #expect(own.url.absoluteString == "ws://127.0.0.1:\(port + 1)/v1/session")
        #expect(b.movedNote?.contains("Port \(port) is used by another program") == true)
        #expect(b.movedNote?.contains("listens on \(port + 1)") == true)
        // Our brain answers the check; the other program never did.
        #expect(BrainProcess.probe(host: "127.0.0.1", port: port + 1))
        #expect(!BrainProcess.probe(host: "127.0.0.1", port: port))
        // Asked again for the same URL: the same brain, not a third port.
        let pid = b.process?.processIdentifier
        #expect(ensure(b, url: url, keys: { [:] }) == .started)
        #expect(b.process?.processIdentifier == pid && b.listeningPort == port + 1)
        b.stop()
        #expect(b.listeningPort == nil && b.movedNote == nil)
    }

    /// The user picks another port in Settings while our brain runs
    /// on the port it moved to: that brain is not the one for the new URL
    /// (no owner token there), so it stops and ours starts on the new port.
    @Test(.enabled(if: BrainProcessTests.hasVenv)) func aNewBrainPortWhileOurMovedBrainRunsStartsItThere() throws {
        let b = repoBrain("moved-then-port")
        let port = freePortPair()
        let fd = foreignListener(port: port)
        defer { close(fd) }
        #expect(ensure(b, url: "ws://127.0.0.1:\(port)/v1/session", keys: { [:] }) == .started,
                "log: \(b.logTail())")
        #expect(b.listeningPort == port + 1)
        var other = freePort()
        while other == port || other == port + 1 { other = freePort() }
        let newURL = "ws://127.0.0.1:\(other)/v1/session"
        #expect(ensure(b, url: newURL, keys: { [:] }) == .started, "log: \(b.logTail())")
        #expect(b.listeningPort == other)
        let asked = try #require(URL(string: newURL))
        let own = try #require(b.ownerConnection(for: asked))
        #expect(own.url.absoluteString == newURL)
        #expect(b.movedNote == nil)
        b.stop()
    }

    @Test(.enabled(if: BrainProcessTests.hasVenv)) func aFreefallBrainSomeoneElseStartedIsRecognisedAndGetsNoKeys() {
        let theirs = repoBrain("theirs")
        let port = freePort()
        #expect(theirs.start(host: "127.0.0.1", port: port, keys: [:]) == .started)
        defer { theirs.stop() }
        #expect(BrainProcess.probe(host: "127.0.0.1", port: port))
        let b = repoBrain("ours")
        var asked = false
        #expect(ensure(b, port: port, keys: { asked = true; return [:] }) == .alreadyRunning)
        #expect(!asked && !b.running)
    }

    @Test(.enabled(if: BrainProcessTests.hasVenv)) func startsTheRepoBrainAndStopsIt() {
        let b = repoBrain("live")
        let port = freePort()
        let out = b.start(host: "127.0.0.1", port: port, keys: ["OPENAI_API_KEY": ""])
        #expect(out == .started, "log: \(b.logTail())")
        #expect(b.running)
        #expect(BrainProcess.listening(host: "127.0.0.1", port: port))
        b.stop()
        #expect(!b.running)
        Thread.sleep(forTimeInterval: 0.3)
        #expect(!BrainProcess.listening(host: "127.0.0.1", port: port))
    }

    @Test(.enabled(if: BrainProcessTests.hasVenv)) func keychainKeyReachesTheChildOnly() throws {
        let b = repoBrain("key")
        let port = freePort()
        // The injected reader stands in for the Keychain.
        let reader: (String) -> String? = { $0 == "OPENROUTER_API_KEY" ? Self.syntheticKey : nil }
        let out = ensure(b, port: port, keys: { KeychainStore.keys(for: BrainLaunch.keyAccounts, read: reader) })
        #expect(out == .started, "log: \(b.logTail())")
        let pid = try #require(b.process?.processIdentifier)
        // The brain found the key in its environment and says so by name.
        let log = b.logTail()
        #expect(log.contains("uses OPENROUTER_API_KEY, from xdive.app (Keychain)"), "log: \(log)")
        // Never in the log, never in ps-visible arguments.
        #expect(!log.contains(Self.syntheticKey))
        let argv = arguments(of: pid)
        #expect(argv.contains("serve") && !argv.joined(separator: " ").contains(Self.syntheticKey), "argv: \(argv)")
        let attrs = try FileManager.default.attributesOfItem(atPath: b.logURL.path)
        #expect((attrs[.posixPermissions] as? Int) == 0o600)
        b.stop()
    }

    @Test(.enabled(if: BrainProcessTests.hasVenv)) func ownerTokenGoesOnlyToTheBrainWeStarted() throws {
        let b = repoBrain("owner")
        let port = freePort()
        #expect(b.start(host: "127.0.0.1", port: port, keys: [:]) == .started,
                "log: \(b.logTail())")
        let ours = try #require(URL(string: "ws://127.0.0.1:\(port)/v1/session"))
        let token = try #require(b.ownerToken(for: ours))
        #expect(token.count == 64)
        #expect(b.ownerToken(for: try #require(URL(string: "ws://localhost:\(port)/v1/session"))) == token)
        // The session goes to the literal address the brain bound, never a
        // name that could resolve to another listener (such as one on [::1]).
        let named = try #require(URL(string: "ws://localhost:\(port)/v1/session"))
        let own = try #require(b.ownerConnection(for: named))
        #expect(own.url.absoluteString == "ws://127.0.0.1:\(port)/v1/session" && own.token == token)
        let remote = try #require(URL(string: "ws://brain.example.com:\(port)/v1/session"))
        #expect(b.ownerConnection(for: remote) == nil)
        // Never for a remote brain or another port, never in argv or the log.
        #expect(b.ownerToken(for: try #require(URL(string: "ws://brain.example.com:\(port)/v1/session"))) == nil)
        #expect(b.ownerToken(for: try #require(URL(string: "ws://127.0.0.1:\(port + 1)/v1/session"))) == nil)
        let pid = try #require(b.process?.processIdentifier)
        #expect(!arguments(of: pid).joined(separator: " ").contains(token))
        #expect(!b.logTail().contains(token))
        b.stop()
        #expect(b.ownerToken(for: ours) == nil)  // the next brain gets a new one
    }

    @Test(.enabled(if: BrainProcessTests.hasVenv)) func changedKeyRestartsOurBrain() throws {
        let b = repoBrain("restart")
        let port = freePort()
        var key = "sk-or-v1-first-\(UUID().uuidString)"
        #expect(ensure(b, port: port, keys: { ["OPENROUTER_API_KEY": key] }) == .started)
        let first = try #require(b.process?.processIdentifier)
        #expect(ensure(b, port: port, keys: { ["OPENROUTER_API_KEY": key] }) == .started)
        #expect(b.process?.processIdentifier == first, "same key, same brain")
        key = "sk-or-v1-second-\(UUID().uuidString)"
        #expect(ensure(b, port: port, keys: { ["OPENROUTER_API_KEY": key] }) == .started)
        #expect(b.process?.processIdentifier != first, "a new key restarts the brain")
        b.stop()
    }

    @Test(.enabled(if: BrainProcessTests.hasVenv)) func brainExitsWhenTheAppGoesAway() throws {
        let b = repoBrain("orphan")
        let port = freePort()
        #expect(b.start(host: "127.0.0.1", port: port, keys: [:]) == .started)
        let p = try #require(b.process)
        b.simulateAppExit()  // what a crash or force quit does to the pipe
        let deadline = Date().addingTimeInterval(5)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        #expect(!p.isRunning, "an orphaned brain would keep stale keys and block the port")
        b.stop()
    }
}

/// Real Keychain round trip on a throwaway service. Opt in with
/// FREEFALL_KEYCHAIN_TESTS=1 (it writes to the login Keychain, then deletes).
@Suite(.serialized) struct KeychainStoreTests {
    static var enabled: Bool { ProcessInfo.processInfo.environment["FREEFALL_KEYCHAIN_TESTS"] == "1" }

    @Test(.enabled(if: KeychainStoreTests.enabled)) func roundTripOnATestService() {
        let saved = KeychainStore.service
        KeychainStore.service = "ai.xdive.test.\(UUID().uuidString)"
        defer { KeychainStore.service = saved }
        let account = "OPENROUTER_API_KEY"
        #expect(!KeychainStore.has(account: account))
        #expect(KeychainStore.save("sk-or-v1-synthetic-roundtrip", account: account))
        #expect(KeychainStore.has(account: account))
        #expect(KeychainStore.keys(for: [account, "OPENAI_API_KEY"]) == [account: "sk-or-v1-synthetic-roundtrip"])
        #expect(KeychainStore.delete(account: account))
        #expect(!KeychainStore.has(account: account))
    }

    @Test func keysSkipsMissingAndEmpty() {
        let read: (String) -> String? = { ["A": "x", "B": ""][$0] }
        #expect(KeychainStore.keys(for: ["A", "B", "C"], read: read) == ["A": "x"])
    }
}
