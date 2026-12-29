import AppKit
import Combine

/// Which programs film this Mac's screen. macOS keeps that list for the sign in its menu bar, and writes each change of it into its log.
@MainActor
public final class WhoFilms: ObservableObject {
    public struct App: Hashable, Sendable {
        /// As macOS shows it, like "zoom.us".
        public let name: String
        public let id: String
    }

    /// nil until macOS has said it, or when what it says can't be read. It does so as soon as anybody begins to film, xDive too. Whoever takes a
    /// screenshot stands here for a moment, about 0.1 seconds after the picture was taken.
    @Published public private(set) var apps: Set<App>?

    private let command: [String]
    private var reader: Process?
    private let workspace: NotificationCenter
    private var hears: Set<AnyCancellable> = []
    private var unfinished = Data()

    public nonisolated static let macOSTells = [
        "/usr/bin/log", "stream", "--style", "ndjson", "--predicate",
        #"subsystem == "com.apple.controlcenter" AND category == "sensor-indicators" AND eventMessage BEGINSWITH "Sorted active attributions""#,
    ]

    public init(command: [String] = WhoFilms.macOSTells, workspace: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        (self.command, self.workspace) = (command, workspace)
    }

    /// Reads on until xDive ends: macOS only tells what changes, and whoever stops listening no longer knows who films.
    public func start() {
        guard reader == nil else { return }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let bytes = handle.availableData
            if bytes.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.heard(bytes) } }
        }
        do { try process.run() } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            return NSLog("xdive: macOS can't be asked who films the screen: %@", "\(error)")
        }
        reader = process
        hears = [NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification).sink { [weak process] _ in process?.terminate() }]
        // Who films may have changed while the Mac slept or somebody else used it. Nobody knows until macOS says it again.
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.publisher(for: name).sink { [weak self] _ in self?.apps = nil }.store(in: &hears)
        }
    }

    deinit { reader?.terminate() }

    private func heard(_ bytes: Data) {
        // Only an administrator may read that log. For anybody else it ends at once.
        guard !bytes.isEmpty else {
            (reader, hears, unfinished, apps) = (nil, [], Data(), nil)
            return
        }
        unfinished.append(bytes)
        while let end = unfinished.firstIndex(of: 10) {
            if let list = Self.list(in: unfinished[..<end]) {
                let now = Self.apps(in: list)
                if now != apps { apps = now }
            }
            unfinished = Data(unfinished[(end + 1)...])
        }
    }

    /// nil when the line is another one.
    nonisolated static func list(in line: Data) -> String? {
        guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let message = event["eventMessage"] as? String else { return nil }
        return message.hasPrefix("Sorted active attributions") ? message : nil
    }

    /// `… update: [[mic] node (), [scr] OBS Studio (com.obsproject.obs-studio)]`. nil unless every one of them can be read: one that can't may film.
    nonisolated static func apps(in list: String) -> Set<App>? {
        guard let open = list.range(of: ": ["), list.hasSuffix("]") else { return nil }
        let all = list[open.upperBound...].dropLast(), entries = all.matches(of: #/\[(\w+)\] (.*?) \(([^()]*)\)(?=, \[\w+\] |$)/#)
        guard entries.map({ String($0.0) }).joined(separator: ", ") == all else { return nil }
        return Set(entries.filter { $0.1 == "scr" }.map { App(name: String($0.2), id: String($0.3)) })
    }
}
