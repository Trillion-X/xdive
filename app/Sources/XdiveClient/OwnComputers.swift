import Combine
import CoreGraphics
import Foundation
import ImageIO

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

    /// From `~/.xdive/computers.json`, in the person's order. No file, or one that can't be read, is no computers.
    public static func mine(_ file: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/computers.json")) -> [OwnComputer] {
        guard let data = try? Data(contentsOf: file), !data.isEmpty else { return [] }
        do { return try JSONDecoder().decode([OwnComputer].self, from: data) } catch {
            NSLog("xdive: %@ can't be read, so none of its computers is shown: %@", file.path, "\(error)")
            return []
        }
    }

    /// What runs there. It is sent as text, so nothing has to be installed.
    static let script = Bundle.xdiveClient.file("look-from-here.py", in: "Resources").flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    func command(_ script: String) -> [String] {
        struct Entry: Encodable { let jobs: String?, answers: [String: Int]? }
        let entry = (try? JSONEncoder().encode(Entry(jobs: jobs, answers: answers))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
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
    /// Only in memory.
    public var picture: CGImage?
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
        case wall(seen: Set<String>)
        case open(String)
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
    }

    private struct Wish: Equatable { let edge: Int, every: Double }

    @Published public internal(set) var all: [ComputerNow]
    private let pace: Pace
    private let script: String?
    private var wishes: [String: Wish] = [:]
    private var asking: [String: Task<Void, Never>] = [:]
    private var naps: [String: Task<Void, Never>] = [:]

    init(_ entries: [OwnComputer], pace: Pace = Pace(), script: String? = OwnComputer.script) {
        var names: Set<String> = []
        all = entries.filter { names.insert($0.name).inserted }.map { ComputerNow(entry: $0) }
        (self.pace, self.script) = (pace, script)
    }

    /// Says what somebody looks at now. Saying the same again changes nothing.
    public func look(_ now: Look) {
        let before = wishes
        switch now {
        case .nobody: wishes = [:]
        case .wall(let seen): wishes = Dictionary(uniqueKeysWithValues: seen.map { ($0, Wish(edge: 640, every: pace.wall)) })
        case .open(let name): wishes = [name: Wish(edge: 1728, every: pace.open)]
        }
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
                await withTaskCancellationHandler {
                    while let wish = wishes[name] {
                        let asked = ContinuousClock.now
                        guard let answer = await line.ask(entry.screen == true ? wish.edge : 0, within: pace.patience), !Task.isCancelled else { break }
                        tries = 0
                        change(name) { ($0.state, $0.last) = (.answers, answer) }
                        await rest(name, until: asked + .seconds(wishes[name]?.every ?? 0))
                    }
                } onCancel: { line.hangUp() }
                line.hangUp()
            }
            guard !Task.isCancelled else { return }
            change(name) { $0.state = .silent }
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
    func ask(_ edge: Int, within patience: Double) async -> ComputerAnswer? {
        let late = Task {
            guard (try? await Task.sleep(for: .seconds(patience))) != nil else { return }
            hangUp()
        }
        defer { late.cancel() }
        return await withCheckedContinuation { asker in
            let question = Array("{\"edge\": \(edge)}\n".utf8)
            let isAsked = lock.withLock {
                guard !isClosed, waiting == nil, write(into, question, question.count) == question.count else { return false }
                waiting = asker
                return true
            }
            if !isAsked { asker.resume(returning: nil) }
        }
    }

    /// The program ends by itself when nothing more can come in. One that doesn't is made to.
    func hangUp() {
        let asker: CheckedContinuation<ComputerAnswer?, Never>? = lock.withLock {
            guard !isClosed else { return nil }
            isClosed = true
            close(into)
            for (after, signal) in [(grace, SIGTERM), (2 * grace, SIGKILL)] {
                DispatchQueue.global().asyncAfter(deadline: .now() + after) { self.end(signal) }
            }
            defer { waiting = nil }
            return waiting
        }
        asker?.resume(returning: nil)
    }

    /// Only ever its own program: the number is forgotten in the same moment the system may give it to another.
    private func end(_ signal: Int32) {
        lock.withLock { if pid > 0 { _ = kill(pid, signal) } }
    }

    private func listen(_ from: Int32) {
        var bytes = Data()
        while let answer = autoreleasepool(invoking: { self.answer(from, &bytes) }) {
            // Something nobody asked for ends it too.
            guard let asker = lock.withLock({ defer { waiting = nil }; return waiting }) else { break }
            asker.resume(returning: answer)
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
    struct Job: Decodable { let what: String, seconds: Double?, lines: [String] }
    struct Program: Decodable { let name: String, share: Double, seconds: Double }
    let busy: Double, jobs: [Job], programs: [Program], ready: [String], picture: Int

    var answer: ComputerAnswer {
        ComputerAnswer(
            busy: Self.whole(busy, most: 100),
            jobs: jobs.prefix(20).map { ComputerAnswer.Job(what: Self.clean($0.what), seconds: $0.seconds, lines: $0.lines.prefix(20).map(Self.clean)) }.filter { !$0.what.isEmpty },
            programs: programs.prefix(20).map { ComputerAnswer.Program(name: Self.clean($0.name), share: Self.whole($0.share, most: 100_000), seconds: $0.seconds) }.filter { !$0.name.isEmpty },
            ready: ready.prefix(20).map(Self.clean).filter { !$0.isEmpty }
        )
    }

    private static func whole(_ number: Double, most: Double) -> Int { Int(min(most, max(0, number))) }

    private static func clean(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.lazy.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(200)))
    }
}
