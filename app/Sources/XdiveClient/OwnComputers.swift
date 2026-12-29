import Combine
import CoreGraphics
import Foundation
import ImageIO
import XdiveCore

/// One of the person's own computers, as they wrote it down.
public struct OwnComputer: Decodable, Equatable, Sendable {
    public var name: String
    /// The whole command that reaches it, with its arguments. Nil is this Mac.
    public var ssh: [String]? = nil
    /// Its screen is shown too, not only its work.
    public var screen: Bool? = nil
    /// What is started there to answer, for a computer without Python. It speaks as look-from-here.py does.
    public var reader: String? = nil
    /// A command there that prints its named jobs.
    public var jobs: String? = nil
    /// What it is ready for, and the port that answers when it is.
    public var answers: [String: Int]? = nil

    /// Where the person, or an AI for them, writes down the computers. Each of them has their own.
    public static let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/computers.json")

    /// In the person's order. No file is no computers; nil is one that can't be read.
    static func mine(_ file: URL) -> [OwnComputer]? {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        do {
            let data = try Data(contentsOf: file)
            return data.isEmpty ? [] : try JSONDecoder().decode([OwnComputer].self, from: data)
        } catch {
            NSLog("xdive: %@ can't be read, so its computers stay as they were: %@", file.path, "\(error)")
            return nil
        }
    }

    /// This Mac is always one of them, and comes first when they didn't say where it stands. Another one with its name gets a number.
    public static func withThisMac(_ all: [OwnComputer]) -> [OwnComputer] {
        all.contains(where: \.isThisMac) ? all : [OwnComputer(name: "This Mac")] + all.map { one in
            var one = one
            if one.name == "This Mac" { one.name = "This Mac 2" }
            return one
        }
    }

    public var isThisMac: Bool { ssh == nil }
    /// One that only shows up because an AI has a line to it is never spoken to.
    public var isAsked: Bool { ssh?.isEmpty != true }
    /// There is a screen to look at. One without is only ever shown as who works there.
    public var hasScreen: Bool { isThisMac || screen == true }
    /// Own remote computer with a screen and authenticated SSH command supports owner remote control.
    public var supportsRemoteControl: Bool { hasScreen && !isThisMac && isAsked }

    /// What runs there. It is sent as text, so nothing has to be installed.
    static let script = Bundle.xdiveClient.file("look-from-here.py", in: "Resources").flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    /// Where its line goes: ssh's last word without who signs in there, and the port when it isn't the usual one. look-from-here.py says it the same way.
    var address: String? {
        guard let ssh, ssh.count > 1, let last = ssh.last?.split(separator: "@").last else { return nil }
        let host = String((last.hasPrefix("ssh://") ? last.dropFirst(6) : last).prefix { $0 != "/" })
        let port = ssh.lastIndex(of: "-p").flatMap { $0 + 1 < ssh.count ? ssh[$0 + 1] : nil } ?? ssh.last { $0.hasPrefix("-p") && Int($0.dropFirst(2)) != nil }.map { String($0.dropFirst(2)) }
        guard let port, !host.contains(":") else { return host.hasSuffix(":22") ? String(host.dropLast(3)) : host }
        return port == "22" ? host : "\(host):\(port)"
    }

    func command(_ script: String) -> [String] {
        struct Entry: Encodable { let jobs: String?, answers: [String: Int]? }
        let said = Entry(jobs: jobs, answers: answers)
        let entry = (try? JSONEncoder().encode(said)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let words = ["-I", "-u", "-c", script, entry]
        guard let ssh else { return ["/usr/bin/python3"] + words }
        if let reader { return ssh + [reader] }
        // ssh hands one text to the shell over there.
        return ssh + [(["python3"] + words).map { "'" + $0.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }.joined(separator: " ")]
    }
}

/// What a computer said last. All of it comes from another computer: it is cut short, and only ever shown.
public struct ComputerAnswer: @unchecked Sendable {
    public struct Job: Equatable, Sendable {
        public let what: String
        public let seconds: Double?
        public let lines: [String]
        /// The chat that started it, when the computer says so.
        public var chat: String? = nil
    }
    public struct Program: Equatable, Sendable {
        public let name: String
        /// Percent of one processor.
        public let share: Int
        public let seconds: Double
    }

    public var at = Date()
    public var busy = 0
    public var jobs: [Job] = []
    public var programs: [Program] = []
    public var ready: [String] = []
    /// Said by this Mac: the AIs with a line to each of the others, by the process that holds their connection.
    public var reached: [String: Set<Int32>] = [:]
    /// Only in memory.
    public var picture: CGImage?
    /// Result of an explicit owner-initiated remote input event sent over this computer's SSH channel.
    public var inputOK: Bool? = nil
    public var inputError: String? = nil
}

/// One of the person's computers as it is now.
public struct ComputerNow: Identifiable, Equatable, @unchecked Sendable {
    public enum State: Sendable { case asking, answers, silent }

    public let entry: OwnComputer
    public internal(set) var state = State.asking
    /// Nil until it answered once. It stays when the computer goes silent.
    public internal(set) var last: ComputerAnswer?
    /// Goes up with every change, so nobody has to compare pictures.
    public internal(set) var version = 0

    public var id: String { entry.name }
    public var isAtWork: Bool { state == .answers && last.map { !$0.jobs.isEmpty || !$0.programs.isEmpty } == true }

    public static func == (a: ComputerNow, b: ComputerNow) -> Bool { a.entry == b.entry && a.version == b.version }
}

/// The person's own computers, live. A line to one is open only while somebody looks at it.
@MainActor
public final class OwnComputers: ObservableObject {
    public enum Look: Equatable {
        case nobody
        /// `known` are asked too, but for no picture: what runs there says which AI is on it.
        case wall(seen: Set<String>, known: Set<String> = [])
        case open(String?, known: Set<String> = [])
    }

    /// In seconds.
    struct Pace {
        var wall = 2.0
        var open = 0.1
        /// This long without an answer, and the line is given up.
        var patience = 10.0
        var again = [5.0, 15, 30]
        /// What still runs this long after its line was closed is ended.
        var grace = 2.0
        /// This long an AI still counts as working where it was seen last.
        var remembers = 90.0
    }

    private struct Wish: Equatable { let edge: Int, every: Double }

    @Published public internal(set) var all: [ComputerNow]
    /// The processes that hold the AIs' connections now. This Mac is asked which computers they reach.
    public var ais: () -> [Int32] = { [] }
    /// When each of them was last seen with a line to which computer. Most lines are short: one that just closed still counts for a while.
    private var lines: [Int32: [String: Date]] = [:]
    /// Which computers do a job for a chat, and when each of them last said so.
    private var jobs: [String: [String: Date]] = [:]
    /// The person's list, and when its file changed last. It is read again whenever it did, so a computer comes and goes while xDive runs.
    private var listed: [OwnComputer] { didSet { names = Self.names(listed) } }
    /// What each of them is called, by the address its line goes to.
    private var names: [String: String]
    private let file: URL?
    private var changedAt: Date?
    private let pace: Pace
    private let script: String?
    private var wishes: [String: Wish] = [:]
    private var asking: [String: Task<Void, Never>] = [:]
    private var activeLines: [String: ComputerLine] = [:]
    private var naps: [String: Task<Void, Never>] = [:]

    init(_ entries: [OwnComputer], pace: Pace = Pace(), script: String? = OwnComputer.script, file: URL? = nil) {
        var names: Set<String> = []
        let listed = entries.filter { names.insert($0.name).inserted }
        (self.listed, self.names) = (listed, Self.names(listed))
        all = listed.map { ComputerNow(entry: $0) }
        (self.pace, self.script, self.file) = (pace, script, file)
    }

    /// This Mac and whatever the person's own list says, now and later.
    public convenience init(following file: URL) {
        self.init(OwnComputer.withThisMac([]), file: file)
        readAgain()
    }

    private func readAgain() {
        guard let file else { return }
        let changed = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        guard changed != changedAt else { return }
        changedAt = changed
        if let mine = OwnComputer.mine(file) { have(OwnComputer.withThisMac(mine)) }
    }

    /// These are the person's computers now, and after them the ones only an AI has a line to. Whichever stays keeps its own line and its picture.
    func have(_ entries: [OwnComputer]) {
        var names: Set<String> = []
        listed = entries.filter { names.insert($0.name).inserted }
        let met = Set(lines.values.flatMap(\.keys)).subtracting(names).sorted().map { OwnComputer(name: $0, ssh: []) }
        let now = listed + met
        guard now != all.map(\.entry) else { return }
        let before = Dictionary(all.map { ($0.id, $0) }) { first, _ in first }
        all = now.map { entry in before[entry.name].flatMap { $0.entry == entry ? $0 : nil } ?? ComputerNow(entry: entry) }
        let stays = Set(all.filter { before[$0.id]?.entry == $0.entry }.map(\.id))
        for name in Array(wishes.keys) where !stays.contains(name) { stopAsking(name) }
    }

    private func stopAsking(_ name: String) {
        wishes[name] = nil
        asking.removeValue(forKey: name)?.cancel()
        naps.removeValue(forKey: name)?.cancel()
        forgetJobs(on: name)
    }

    private func forgetJobs(on name: String) { jobs = jobs.mapValues { $0.filter { $0.key != name } }.filter { !$0.value.isEmpty } }

    private static func names(_ entries: [OwnComputer]) -> [String: String] {
        Dictionary(entries.compactMap { one in one.address.map { ($0, one.name) } }) { first, _ in first }
    }

    /// Where this AI works, besides here: it has a line to there, or had one a moment ago, or a job there says it is from its chat.
    public func places(of actor: ActorSeen) -> Set<String> {
        let reached = actor.activity?.pid.flatMap { lines[$0] } ?? [:]
        let chats = [actor.sessionId, actor.activity?.id, actor.activity?.session].compactMap { $0 }
        return Set(([reached] + chats.compactMap { jobs[$0] }).flatMap { $0.filter { counts($0.value) }.keys })
    }

    public func isAt(_ computer: ComputerNow, _ actor: ActorSeen) -> Bool { places(of: actor).contains(computer.id) }

    private func counts(_ seen: Date) -> Bool { -seen.timeIntervalSinceNow < pace.remembers }

    private func keep(_ answer: ComputerAnswer, from entry: OwnComputer) {
        let chats = Set(answer.jobs.compactMap(\.chat)), now = Date()
        forgetJobs(on: entry.name)
        for chat in chats { jobs[chat, default: [:]][entry.name] = now }
        guard entry.isThisMac else { return }
        // One nobody wrote down goes by its address.
        for (address, ais) in answer.reached { for ai in ais { lines[ai, default: [:]][names[address] ?? address] = now } }
        lines = lines.mapValues { $0.filter { counts($0.value) } }.filter { !$0.value.isEmpty }
        have(listed)
    }

    /// `/usr/bin/python3` only stands in for Apple's developer tools until they are there, and calling it would ask the person to install them.
    private static let hasPython = ["/Library/Developer/CommandLineTools", "/Applications/Xcode.app/Contents/Developer"]
        .contains { FileManager.default.isExecutableFile(atPath: $0 + "/usr/bin/python3") }

    /// Says what somebody looks at now. Saying the same again changes nothing.
    public func look(_ now: Look) {
        if now != .nobody { readAgain() }
        let before = wishes
        switch now {
        case .nobody: wishes = [:]
        case .wall(let seen, let known): wishes = Dictionary(uniqueKeysWithValues: known.union(seen).map { ($0, Wish(edge: seen.contains($0) ? 640 : 0, every: pace.wall)) })
        case .open(let name, let known):
            wishes = Dictionary(uniqueKeysWithValues: known.map { ($0, Wish(edge: 0, every: pace.wall)) })
            if let name { wishes[name] = Wish(edge: 1728, every: pace.open) }
        }
        for computer in all where !computer.entry.isAsked || computer.entry.isThisMac && !Self.hasPython { wishes[computer.id] = nil }
        for name in before.keys where wishes[name] == nil {
            asking.removeValue(forKey: name)?.cancel()
            naps.removeValue(forKey: name)?.cancel()
        }
        for computer in all where wishes[computer.id] != before[computer.id] {
            guard wishes[computer.id] != nil else { continue }
            // One that is opened from the wall keeps its line, and is asked again at once.
            if before[computer.id] != nil { naps[computer.id]?.cancel() } else {
                asking[computer.id] = Task { [weak self] in await self?.ask(computer.entry) }
            }
        }
    }

    private func ask(_ entry: OwnComputer) async {
        let name = entry.name
        // What it said long ago isn't what it does now.
        if all.first(where: { $0.id == name })?.last.map({ -$0.at.timeIntervalSinceNow > pace.patience }) ?? true { change(name) { $0.state = .asking } }
        var tries = 0
        while !Task.isCancelled {
            if let line = script.flatMap({ ComputerLine(entry.command($0), grace: pace.grace) }) {
                activeLines[name] = line
                await withTaskCancellationHandler {
                    while let wish = wishes[name] {
                        let asked = ContinuousClock.now
                        // This Mac's own screen comes from the app: a program of its own may not look at it.
                        let edge = entry.hasScreen && !entry.isThisMac ? wish.edge : 0
                        guard let answer = await line.ask(edge, ais: entry.isThisMac ? ais() : [], within: pace.patience), !Task.isCancelled else { break }
                        tries = 0
                        keep(answer, from: entry)
                        change(name) { ($0.state, $0.last) = (.answers, answer) }
                        await rest(name, until: asked + .seconds(wishes[name]?.every ?? 0))
                    }
                } onCancel: { line.hangUp() }
                if activeLines[name] === line { activeLines[name] = nil }
                line.hangUp()
            }
            guard !Task.isCancelled else { return }
            change(name) { $0.state = .silent }
            forgetJobs(on: name)
            let wait = pace.again[min(tries, pace.again.count - 1)]
            tries += 1
            await rest(name, until: .now + .seconds(wait))
        }
    }

    private func rest(_ name: String, until: ContinuousClock.Instant) async {
        guard !Task.isCancelled else { return }
        let nap = Task<Void, Never> { _ = try? await Task.sleep(until: until, clock: .continuous) }
        naps[name] = nap
        await nap.value
    }

    private func change(_ name: String, _ how: (inout ComputerNow) -> Void) {
        guard let n = all.firstIndex(where: { $0.id == name }) else { return }
        var computer = all[n]
        how(&computer)
        computer.version += 1
        all[n] = computer
    }

    /// Sends one explicit owner-initiated input event to an own remote computer over its open SSH line.
    public func sendInput(_ event: SurfaceInputEvent, to computerName: String) async throws {
        guard let computer = all.first(where: { $0.id == computerName }),
              computer.entry.supportsRemoteControl else {
            throw SurfaceInputAccessError.unsupportedInputTarget(providerID: "own_computer")
        }
        guard let line = activeLines[computerName] else {
            throw SurfaceInputAccessError.remoteControlFailed("\(computerName) isn't connected right now")
        }
        var payload: [String: Any] = [
            "kind": event.kind.rawValue,
            "button": event.button == .right ? "right" : "left",
            "clicks": event.clicks,
            "dx": event.dx,
            "dy": event.dy,
            "modifiers": event.modifiers,
        ]
        if let u = event.u { payload["u"] = Double(u) }
        if let v = event.v { payload["v"] = Double(v) }
        if let u2 = event.u2 { payload["u2"] = Double(u2) }
        if let v2 = event.v2 { payload["v2"] = Double(v2) }
        if let key = event.key { payload["key"] = key }
        if let text = event.text { payload["text"] = text }

        guard let answer = await line.sendInput(payload, within: pace.patience) else {
            throw SurfaceInputAccessError.remoteControlFailed("\(computerName) didn't answer")
        }
        if answer.inputOK == false {
            let reason = answer.inputError ?? "Couldn't control \(computerName)"
            throw SurfaceInputAccessError.remoteControlFailed(reason)
        }
        // Wake the open screen loop right away so the person sees the click/type take effect immediately.
        naps[computerName]?.cancel()
    }
}

extension OwnComputers: RemoteSurfaceInputTransport {
    public nonisolated func send(_ event: SurfaceInputEvent, to computerID: String) async throws {
        try await MainActor.run { self }.sendInput(event, to: computerID)
    }
}

/// One program that answers for a computer: a question in, an answer out. It is read on its own thread, and always ended and cleared away.
final class ComputerLine: @unchecked Sendable {
    private typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
    /// Makes the program answer for itself, so it never works with xDive's own permissions for the screen and other apps. -2 is every library that is loaded.
    private static let disclaim = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim").map { unsafeBitCast($0, to: Disclaim.self) }
    private static let longestHeader = 1 << 20, biggestPicture = 30 << 20

    private let lock = NSLock()
    private let grace: Double
    private let into: Int32
    private var pid: pid_t
    private var waiting: CheckedContinuation<ComputerAnswer?, Never>?
    private var pendingWrites: [(bytes: [UInt8], continuation: CheckedContinuation<ComputerAnswer?, Never>)] = []
    private var isClosed = false

    /// Nil when it can't be started, or not without xDive's permissions.
    init?(_ words: [String], grace: Double) {
        guard let disclaim = Self.disclaim else { return nil }
        var there: [Int32] = [0, 0], back: [Int32] = [0, 0]
        guard pipe(&there) == 0 else { return nil }
        guard pipe(&back) == 0 else {
            there.forEach { close($0) }
            return nil
        }
        // No other program xDive starts holds these open, and one that is gone doesn't take xDive with it.
        (there + back).forEach { _ = fcntl($0, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(there[1], F_SETNOSIGPIPE, 1)
        var files: posix_spawn_file_actions_t?, how: posix_spawnattr_t?
        posix_spawn_file_actions_init(&files)
        posix_spawnattr_init(&how)
        posix_spawn_file_actions_adddup2(&files, there[0], 0)
        posix_spawn_file_actions_adddup2(&files, back[1], 1)
        posix_spawn_file_actions_addopen(&files, 2, "/dev/null", O_WRONLY, 0)
        posix_spawnattr_setflags(&how, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        let arguments: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        let surroundings: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        var child: pid_t = 0
        let runs = disclaim(&how, 1) == 0 && posix_spawnp(&child, words[0], &files, &how, arguments, surroundings) == 0
        (arguments + surroundings).forEach { free($0) }
        posix_spawn_file_actions_destroy(&files)
        posix_spawnattr_destroy(&how)
        close(there[0])
        close(back[1])
        guard runs else {
            close(there[1])
            close(back[0])
            return nil
        }
        (self.grace, into, pid) = (grace, there[1], child)
        let from = back[0]
        Thread.detachNewThread { self.listen(from) }
    }

    /// Nil when it doesn't answer in time or has ended. Then the line is closed.
    func ask(_ edge: Int, ais: [Int32] = [], within patience: Double) async -> ComputerAnswer? {
        let question = Array("{\"edge\": \(edge)\(ais.isEmpty ? "" : ", \"ais\": \(ais)")}\n".utf8)
        return await roundTrip(question, within: patience)
    }

    /// Sends one fast owner-initiated remote input request over the same serialized SSH stdin/stdout pipe.
    func sendInput(_ inputPayload: [String: Any], within patience: Double) async -> ComputerAnswer? {
        let envelope: [String: Any] = ["edge": 0, "fast": true, "input": inputPayload]
        guard let data = try? JSONSerialization.data(withJSONObject: envelope, options: []),
              var line = String(data: data, encoding: .utf8) else { return nil }
        line.append("\n")
        return await roundTrip(Array(line.utf8), within: patience)
    }

    private func roundTrip(_ question: [UInt8], within patience: Double) async -> ComputerAnswer? {
        let late = Task {
            guard (try? await Task.sleep(for: .seconds(patience))) != nil else { return }
            hangUp()
        }
        defer { late.cancel() }
        return await withCheckedContinuation { asker in
            let enqueued = lock.withLock { () -> Bool in
                guard !isClosed else { return false }
                if waiting == nil {
                    guard write(into, question, question.count) == question.count else { return false }
                    waiting = asker
                    return true
                }
                pendingWrites.append((question, asker))
                return true
            }
            if !enqueued { asker.resume(returning: nil) }
        }
    }

    /// The program ends by itself when nothing more can come in. One that doesn't is made to.
    func hangUp() {
        let stranded: [CheckedContinuation<ComputerAnswer?, Never>] = lock.withLock {
            guard !isClosed else { return [] }
            isClosed = true
            close(into)
            for (after, signal) in [(grace, SIGTERM), (2 * grace, SIGKILL)] {
                DispatchQueue.global().asyncAfter(deadline: .now() + after) { self.end(signal) }
            }
            var all: [CheckedContinuation<ComputerAnswer?, Never>] = []
            if let waiting { all.append(waiting) }
            all.append(contentsOf: pendingWrites.map(\.continuation))
            waiting = nil
            pendingWrites.removeAll()
            return all
        }
        for asker in stranded { asker.resume(returning: nil) }
    }

    /// Only ever its own program: the number is forgotten in the same moment the system may give it to another.
    private func end(_ signal: Int32) {
        lock.withLock { if pid > 0 { _ = kill(pid, signal) } }
    }

    private func listen(_ from: Int32) {
        var bytes = Data()
        while let answer = autoreleasepool(invoking: { self.answer(from, &bytes) }) {
            // Something nobody asked for ends it too.
            let next: (current: CheckedContinuation<ComputerAnswer?, Never>?, failed: CheckedContinuation<ComputerAnswer?, Never>?) = lock.withLock {
                let current = waiting
                waiting = nil
                while !isClosed, !pendingWrites.isEmpty {
                    let queued = pendingWrites.removeFirst()
                    if write(into, queued.bytes, queued.bytes.count) == queued.bytes.count {
                        waiting = queued.continuation
                        return (current, nil)
                    } else {
                        return (current, queued.continuation)
                    }
                }
                return (current, nil)
            }
            guard let asker = next.current else { break }
            asker.resume(returning: answer)
            if let failed = next.failed {
                failed.resume(returning: nil)
                break
            }
        }
        close(from)
        hangUp()
        let child = lock.withLock { pid }
        var info = siginfo_t()
        while waitid(P_PID, id_t(child), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}
        lock.withLock {
            waitpid(child, nil, 0)
            pid = 0
        }
    }

    /// Nil when it ended, was closed, or says something that isn't an answer.
    private func answer(_ from: Int32, _ bytes: inout Data) -> ComputerAnswer? {
        while !bytes.contains(10) { guard bytes.count <= Self.longestHeader, more(from, &bytes) else { return nil } }
        guard let end = bytes.firstIndex(of: 10), end <= Self.longestHeader, let said = try? JSONDecoder().decode(Said.self, from: Data(bytes[..<end])),
              (0...Self.biggestPicture).contains(said.picture) else { return nil }
        bytes = Data(bytes[(end + 1)...])
        while bytes.count < said.picture { guard more(from, &bytes) else { return nil } }
        var answer = said.answer
        if said.picture > 0 {
            guard let picture = Self.picture(Data(bytes.prefix(said.picture))) else { return nil }
            answer.picture = picture
            bytes = Data(bytes.dropFirst(said.picture))
        }
        return answer
    }

    /// False when it ended, or nobody wants it any more. A program that holds the line open can't keep this waiting.
    private func more(_ from: Int32, _ bytes: inout Data) -> Bool {
        var one = pollfd(fd: from, events: Int16(POLLIN), revents: 0)
        repeat { if lock.withLock({ isClosed }) { return false } } while poll(&one, 1, 250) <= 0
        var piece = [UInt8](repeating: 0, count: 1 << 16)
        let count = read(from, &piece, piece.count)
        guard count > 0 else { return false }
        bytes.append(contentsOf: piece[..<count])
        return true
    }

    /// Unpacked here, not when it is first drawn. Only a JPEG, and never bigger than any screen needs.
    private static func picture(_ jpeg: Data) -> CGImage? {
        let how: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 4096, kCGImageSourceShouldCacheImmediately: true]
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil), let type = CGImageSourceGetType(source), type as String == "public.jpeg" else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, how as CFDictionary)
    }
}

/// The line of JSON before the picture.
private struct Said: Decodable {
    struct Job: Decodable { let what: String, seconds: Double?, lines: [String], chat: String? }
    struct Program: Decodable { let name: String, share: Double, seconds: Double }
    let busy: Double, jobs: [Job], programs: [Program], ready: [String], reached: [String: [Int32]]?, picture: Int
    let input_ok: Bool?, input_error: String?

    var answer: ComputerAnswer {
        ComputerAnswer(
            busy: Self.whole(busy, most: 100),
            jobs: jobs.prefix(20).map { ComputerAnswer.Job(what: Self.clean($0.what), seconds: $0.seconds, lines: $0.lines.prefix(20).map(Self.clean), chat: $0.chat) }.filter { !$0.what.isEmpty },
            programs: programs.prefix(20).map { ComputerAnswer.Program(name: Self.clean($0.name), share: Self.whole($0.share, most: 100_000), seconds: $0.seconds) }.filter { !$0.name.isEmpty },
            ready: ready.prefix(20).map(Self.clean).filter { !$0.isEmpty },
            reached: (reached ?? [:]).mapValues(Set.init),
            inputOK: input_ok,
            inputError: input_error.map(Self.clean)
        )
    }

    private static func whole(_ number: Double, most: Double) -> Int { Int(min(most, max(0, number))) }

    private static func clean(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.lazy.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(200)))
    }
}
