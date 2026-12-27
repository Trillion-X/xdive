// A stage that shows far outside every display. The host's closures record, and the test answers for the
// pointer, the screens and the keys: nothing is seen, heard or taken from the person.
import AppKit
import WebKit
@testable import MomentStage

@MainActor final class Rig {
    let root: URL
    private(set) var stage: MomentStage!
    var screens: [Screen]
    var mouse: CGPoint
    var buttons = 0
    var windows: [[String: Any]] = []
    var programs: [pid_t: String] = [:]
    var reduceMotion = false
    var lowPower = false
    var keysTaken = 0
    var keysDropped = 0
    var seen = true
    var kept: [[String: Any]]?

    var sounds: [MomentSound] = []
    var hushes: [(piece: Int?, at: Double)] = []
    var told: [(word: String, body: [String: Any])] = []
    var apps: [[String: Any]] = []
    var sent: [(message: [String: Any], lane: String, to: String?)] = []
    var drawn: [(ms: Double, cold: Bool)] = []

    /// A place for windows that no display reaches.
    static func nowhere(_ step: CGFloat = 0) -> CGRect {
        let all = NSScreen.screens.reduce(CGRect.zero) { $0.union($1.frame) }
        let frame = CGRect(x: all.minX - 4000 + step * 900, y: all.minY - 3000, width: 800, height: 600)
        precondition(NSScreen.screens.allSatisfy { !$0.frame.intersects(frame) }, "a test window would be seen")
        return frame
    }

    private var temp: URL?

    /// With no folder, a copy of the stand-in page.
    init(waits: Waits = Waits(), ownOnly: Bool = true, files: URL? = nil) throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        if let files {
            root = files
        } else {
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("moment-stage-\(UUID().uuidString)")
            self.temp = temp
            root = temp.appendingPathComponent("tool")
            try Self.standIn(in: temp, at: root)
        }
        screens = [Screen(id: 1, frame: Self.nowhere())]
        mouse = CGPoint(x: screens[0].frame.midX, y: screens[0].frame.midY)

        var mac = Mac.real
        mac.screens = { [unowned self] in screens }
        mac.mouse = { [unowned self] in mouse }
        mac.buttons = { [unowned self] in buttons }
        mac.windows = { [unowned self] in windows }
        mac.program = { [unowned self] in programs[$0] }
        mac.reduceMotion = { [unowned self] in reduceMotion }
        mac.lowPower = { [unowned self] in lowPower }
        mac.hot = { false }
        // A window far outside every display counts as covered, so the test says what is seen.
        mac.visible = { [unowned self] view in
            view.window != nil && !view.isHiddenOrHasHiddenAncestor && !view.bounds.isEmpty && seen
        }
        mac.tap = { _ in }
        mac.takeKeys = { [unowned self] _ in keysTaken += 1 }
        mac.dropKeys = { [unowned self] _ in keysDropped += 1 }

        let host = MomentStage.Host(
            sound: { [unowned self] in sounds.append($0) },
            hush: { [unowned self] in hushes.append(($0, ProcessInfo.processInfo.systemUptime)) },
            say: { _, _, _, _ in },
            app: { [unowned self] in apps.append($0) },
            told: { [unowned self] in told.append(($0, $1)) },
            send: { [unowned self] in sent.append(($0, $1, $2)) })
        stage = MomentStage(files: root, own: root.deletingLastPathComponent().appendingPathComponent("my-own"), host: host, mac: mac)
        stage.waits = waits
        stage.ownOnly = ownOnly
        stage.drawn = { [unowned self] in drawn.append(($0, $1)) }
        // A window no display shows counts as hidden, and a hidden page draws no frames.
        stage.prepare = { web in
            if web.responds(to: NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")) {
                web.setValue(false, forKey: "windowOcclusionDetectionEnabled")
            }
        }
    }

    private static func standIn(in temp: URL, at root: URL) throws {
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Bundle.module.url(forResource: "page", withExtension: nil)!, to: root)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("pieces/sounds"), withIntermediateDirectories: true)
        try Data("not a sound".utf8).write(to: root.appendingPathComponent("pieces/sounds/pop.wav"))
        try Data("secret".utf8).write(to: temp.appendingPathComponent("secret.txt"))
        try FileManager.default.createDirectory(at: temp.appendingPathComponent("my-own"), withIntermediateDirectories: true)
        try Data("my dog".utf8).write(to: temp.appendingPathComponent("my-own/ab12.png"))
    }

    func close() {
        stage.drawn = nil
        stage.shutDown()
        if let temp { try? FileManager.default.removeItem(at: temp) }
    }

    @discardableResult func until(_ seconds: Double = 8, _ done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > end { return false }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004))
        }
        return true
    }

    func pause(_ seconds: Double) { until(seconds) { false } }

    /// Moves the test's pointer to a point of the first panel, from its top left.
    func point(_ x: CGFloat, _ y: CGFloat) {
        let frame = screens[0].frame
        mouse = CGPoint(x: frame.minX + x, y: frame.maxY - y)
        stage.mouseChanged()
    }

    /// A window on the first display, from its top left.
    func window(_ x: CGFloat, _ y: CGFloat, _ wide: CGFloat, _ tall: CGFloat, layer: Int = 0, of program: pid_t = 1) -> [String: Any] {
        let display = screens[0].frame
        let top = CGDisplayBounds(CGMainDisplayID()).height - display.maxY
        return [kCGWindowLayer as String: layer, kCGWindowOwnerPID as String: program,
                kCGWindowBounds as String: CGRect(x: display.minX + x, y: top + y, width: wide, height: tall).dictionaryRepresentation]
    }

    var panel: MomentPanel? { stage.live.first?.panel }

    func tells(_ word: String) -> [[String: Any]] {
        told.filter { $0.word == "tell" && $0.body["word"] as? String == word }.compactMap { $0.body["facts"] as? [String: Any] }
    }

    func ended(_ why: String) -> [[String: Any]] {
        told.filter { $0.word == "ended" && $0.body["why"] as? String == why }.map(\.body)
    }
}

/// Listens on this Mac only and counts who knocks.
final class Door: @unchecked Sendable {
    private let socket: Int32
    private let lock = NSLock()
    private var knocks = 0
    let port: UInt16

    var count: Int { lock.withLock { knocks } }

    init() {
        let listening = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                precondition(Darwin.bind(listening, $0, length) == 0)
                precondition(Darwin.listen(listening, 32) == 0)
                precondition(getsockname(listening, $0, &length) == 0)
            }
        }
        socket = listening
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [weak self] in
            while true {
                let caller = Darwin.accept(listening, nil, nil)
                if caller < 0 { return }
                self?.lock.withLock { self?.knocks += 1 }
                let answer = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = answer.withCString { Darwin.send(caller, $0, strlen($0), 0) }
                Darwin.close(caller)
            }
        }
    }

    deinit { Darwin.close(socket) }
}
