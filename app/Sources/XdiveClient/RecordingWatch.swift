import AppKit
import Combine
import Darwin
import Foundation
import XdiveCore

/// Whether a window is seen by more people than the one in front of it. OBS films the screen all day for its own preview, so only its log says
/// whether that goes anywhere. For every other program it is enough that it films.
@MainActor
public final class RecordingWatch: ObservableObject {
    public enum Use: Hashable, Sendable {
        case stream, recording, camera
        /// OBS is open, and its log can't be read.
        case unknown
        case app(String)
        /// Nobody knows yet whether something films. macOS says it within a moment.
        case notYet
        /// macOS doesn't say it on this Mac, or not to this person.
        case nobodySays
    }
    @Published public private(set) var now: Set<Use> = []

    private static let obs = "com.obsproject.obs-studio"
    /// macOS's own programs for screenshots. Whoever films with them makes a film of their own.
    private static let ownFilm: Set<String> = ["com.apple.systemuiserver", "com.apple.screencaptureui"]

    private let films: WhoFilms?
    private var filming: Set<WhoFilms.App>?
    private var hearsWhoFilms: AnyCancellable?
    private let patience: Duration
    private var waits: Task<Void, Never>?
    private var waitedLong = false
    private var ofOBS: Set<Use> = []

    private let logs: URL
    private let running: @MainActor () -> [Date]
    private var workspace: AnyCancellable?
    private var folder: Watch?
    private var file: Watch? {
        didSet {
            active = []
            unfinished = Data()
        }
    }
    private var active: Set<Output> = []
    private var unfinished = Data()

    public init(
        logs: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/obs-studio/logs"),
        running: @escaping @MainActor () -> [Date] = RecordingWatch.startsOfOBS,
        films: WhoFilms? = nil,
        waits patience: Duration = .seconds(3)
    ) {
        (self.films, self.patience) = (films, patience)
        self.logs = logs
        self.running = running
    }

    /// When each OBS that runs now was started.
    public static func startsOfOBS() -> [Date] {
        NSRunningApplication.runningApplications(withBundleIdentifier: obs).map { one in
            ProcessIdentity.of(one.processIdentifier).map { Date(timeIntervalSince1970: Double($0.startSec) + Double($0.startUsec) / 1e6) } ?? .distantFuture
        }
    }

    public func start() {
        guard workspace == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        workspace = center.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .merge(with: center.publisher(for: NSWorkspace.didTerminateApplicationNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
        refresh()
        guard let films else { return }
        films.start()
        hearsWhoFilms = films.$apps.sink { [weak self] in self?.hears($0) }
    }

    private func hears(_ apps: Set<WhoFilms.App>?) {
        filming = apps
        if apps != nil {
            waits?.cancel()
            (waits, waitedLong) = (nil, false)
        } else if waits == nil {
            waits = Task { [weak self, patience] in
                try? await Task.sleep(for: patience)
                guard !Task.isCancelled else { return }
                self?.waitedLong = true
                self?.tell()
            }
        }
        tell()
    }

    public func stop() {
        waits?.cancel()
        (hearsWhoFilms, waits, filming, waitedLong, ofOBS) = (nil, nil, nil, false, [])
        workspace = nil
        folder = nil
        file = nil
        if !now.isEmpty { now = [] }
    }

    /// `started`: when the only OBS that runs was. Nil: none runs, or several, and nobody can say whose log is whose.
    private func findLog(started: Date?) {
        // If OBS hasn't made its folder yet, notice when it does.
        var parent = logs
        while !FileManager.default.fileExists(atPath: parent.path), parent.path != "/" {
            parent.deleteLastPathComponent()
        }
        if folder?.matches(parent) != true {
            folder = Watch(parent, directory: true) { [weak self] in self?.refresh() }
        }

        if let started, let url = log(ofTheOneStarted: started) {
            if file?.matches(url) != true {
                file = Watch(url, directory: false) { [weak self] in self?.refresh(wrote: true) }
            }
        } else {
            file = nil
        }
    }

    /// Its log is the first one made after it was started. A newer one is of an OBS that has ended since.
    private func log(ofTheOneStarted started: Date) -> URL? {
        var found: (url: URL, made: Date)?
        for name in (try? FileManager.default.contentsOfDirectory(atPath: logs.path)) ?? [] where name.hasSuffix(".txt") {
            let url = logs.appendingPathComponent(name)
            guard let made = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.creationDate] as? Date, made >= started else { continue }
            if found.map({ made < $0.made }) ?? true { found = (url, made) }
        }
        return found?.url
    }

    private func refresh(wrote: Bool = false) {
        guard workspace != nil else { return }
        let running = self.running()
        if !wrote || running.count != 1 || file?.stillOpen != true { findLog(started: running.count == 1 ? running[0] : nil) }

        let result: Set<Use>
        if running.isEmpty {
            result = []
        } else if let file {
            do {
                if let bytes = try file.handle.readToEnd() {
                    if unfinished.isEmpty { unfinished = bytes } else { unfinished.append(bytes) }
                    active = Self.outputs(in: unfinished, after: active)
                    // A split marker fits in 96 bytes. Keep one non-newline for a longer
                    // line so the next write can't look like the start of a new line.
                    let tail = unfinished.suffix(96)
                    if let newline = tail.lastIndex(of: 10) {
                        unfinished = Data(tail.suffix(from: newline + 1))
                    } else if unfinished.count > tail.count {
                        unfinished = Data([0])
                    }
                }
                result = Set(active.map(\.use))
            } catch {
                result = [.unknown]
            }
        } else {
            result = [.unknown]
        }
        ofOBS = result
        tell()
    }

    private func tell() {
        guard workspace != nil else { return }
        var uses = ofOBS
        if films != nil {
            if let filming {
                uses.formUnion(filming.filter { $0.id != Self.obs && $0.id != Bundle.main.bundleIdentifier }.map { Self.ownFilm.contains($0.id) ? .recording : .app($0.name) })
            } else {
                uses.insert(waitedLong ? .nobodySays : .notYet)
            }
        }
        if now != uses { now = uses }
    }

    // A replay buffer can keep recording after an ordinary recording stops.
    private enum Output: String, CaseIterable {
        case stream = "Streaming", recording = "Recording", replay = "Replay Buffer", camera = "Virtual Camera"

        var use: Use {
            switch self {
            case .stream: return .stream
            case .recording, .replay: return .recording
            case .camera: return .camera
            }
        }
    }

    nonisolated static func uses(in log: Data) -> Set<Use> {
        Set(outputs(in: log, after: []).map(\.use))
    }

    private nonisolated static func outputs(in log: Data, after previous: Set<Output>) -> Set<Output> {
        var active = previous
        var missing = Set(Output.allCases)
        let marker = Data(": ==== ".utf8)
        var end = log.endIndex
        while !missing.isEmpty, let hit = log.range(of: marker, options: .backwards, in: log.startIndex..<end) {
            end = hit.lowerBound
            // HH:mm:ss.SSS must start the line. A scene name can contain the whole message.
            let start = end - 12
            guard start >= log.startIndex, start == log.startIndex || log[start - 1] == 10,
                  log[start + 2] == 58, log[start + 5] == 58, log[start + 8] == 46,
                  [0, 1, 3, 4, 6, 7, 9, 10, 11].allSatisfy({ (48...57).contains(log[start + $0]) }) else { continue }
            let message = log[hit.upperBound...]
            for output in missing {
                if message.starts(with: "\(output.rawValue) Start ====".utf8) {
                    active.insert(output)
                } else if message.starts(with: "\(output.rawValue) Stop ====".utf8) {
                    active.remove(output)
                } else {
                    continue
                }
                missing.remove(output)
                break
            }
        }
        return active
    }

    private final class Watch {
        let url: URL
        let handle: FileHandle
        private let source: DispatchSourceFileSystemObject

        init?(_ url: URL, directory: Bool, changed: @escaping () -> Void) {
            let flags = directory ? O_EVTONLY | O_DIRECTORY : O_RDONLY | O_NOFOLLOW | O_NONBLOCK
            let fd = open(url.path, flags | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            var info = stat()
            guard fstat(fd, &info) == 0, directory || (info.st_mode & S_IFMT) == S_IFREG else {
                close(fd)
                return nil
            }
            self.url = url
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                eventMask: [.write, .extend, .attrib, .rename, .delete, .revoke], queue: .main)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { changed() }
            // Catch a write between the first read and the kernel installing the watch.
            source.setRegistrationHandler { changed() }
            source.resume()
        }

        deinit { source.cancel() }

        func matches(_ path: URL) -> Bool { url == path && stillOpen }

        // A new log can replace the old one at exactly the same path.
        var stillOpen: Bool {
            var opened = stat(), current = stat()
            let fd = handle.fileDescriptor
            guard fstat(fd, &opened) == 0, fstatat(AT_FDCWD, url.path, &current, 0) == 0,
                  opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else { return false }
            return (opened.st_mode & S_IFMT) == S_IFDIR || lseek(fd, 0, SEEK_CUR) <= opened.st_size
        }
    }
}
