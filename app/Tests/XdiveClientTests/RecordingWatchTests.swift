import Foundation
import Testing
@testable import XdiveClient

@MainActor @Suite final class RecordingWatchTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("recording-watch-\(UUID().uuidString)")
    private var log: URL { folder.appendingPathComponent("2026-12-28 18-32-03.txt") }

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    private func line(_ event: String) -> String {
        "18:32:03.390: ==== \(event) ===============================================\n"
    }

    private func append(_ text: String) throws {
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    private func wait(_ watch: RecordingWatch, for expected: Set<RecordingWatch.Use>) async throws {
        let limit = ContinuousClock.now + .seconds(2)
        while watch.now != expected && ContinuousClock.now < limit {
            await Task.yield()
        }
        try #require(watch.now == expected)
    }

    @Test func lastEventForEachOutputWins() {
        let kinds: [String: RecordingWatch.Use] = [
            "Recording": .recording, "Replay Buffer": .recording, "Streaming": .stream, "Virtual Camera": .camera
        ]
        for (kind, use) in kinds {
            let start = line("\(kind) Start"), stop = line("\(kind) Stop")
            #expect(RecordingWatch.uses(in: Data((start + stop).utf8)).isEmpty)
            #expect(RecordingWatch.uses(in: Data((start + stop + start).utf8)) == [use])
        }
        let all = kinds.keys.map { line("\($0) Start") }.joined()
        for kind in ["Recording", "Replay Buffer"] {
            let log = all + line("\(kind) Stop")
            #expect(RecordingWatch.uses(in: Data(log.utf8)) == [.stream, .recording, .camera])
        }
    }

    @Test func onlyAtTheStartOfATimestampedLine() {
        #expect(RecordingWatch.uses(in: Data()).isEmpty)
        let scene = "18:32:03.390: Switched to scene '==== Recording Start ===='\n"
        let fake = "18:32:03.390: Scene: " + line("Streaming Start")
        let noTime = "==== Virtual Camera Start ====\n"
        #expect(RecordingWatch.uses(in: Data((scene + fake + noTime).utf8)).isEmpty)
    }

    @Test func twentyMegabytesWithOneEventAtTheBeginning() {
        var data = Data(line("Recording Start").utf8)
        data.append(Data(repeating: 120, count: 20 * 1024 * 1024))
        let start = ContinuousClock.now
        let result = RecordingWatch.uses(in: data)
        let elapsed = ContinuousClock.now - start
        #expect(result == [.recording])
        #expect(elapsed < .milliseconds(500))
    }

    @Test func followsWritesIncludingOneLineInTwoParts() async throws {
        try Data(line("Recording Start").utf8).write(to: log)
        let watch = RecordingWatch(logs: folder, running: { [.distantPast] })
        watch.start()
        defer { watch.stop() }
        #expect(watch.now == [.recording])
        watch.start()

        // The stream confirms that the first half was read before we write the rest.
        try append(line("Streaming Start") + "18:32:04.010: ==== Replay Buf")
        try await wait(watch, for: [.recording, .stream])
        try append("fer Start ==========\n" + line("Recording Stop") + line("Streaming Stop"))
        try await wait(watch, for: [.recording])
        try append(line("Replay Buffer Stop"))
        try await wait(watch, for: [])
        try append(line("Virtual Camera Start"))
        try await wait(watch, for: [.camera])
        watch.stop()
        #expect(watch.now.isEmpty)
    }

    @Test func aCrashLeavesAStartBehindAndTheNextRunHasItsOwnLog() async throws {
        try Data(line("Streaming Start").utf8).write(to: log)
        var running: [Date] = []
        let watch = RecordingWatch(logs: folder, running: { running })
        watch.start()
        defer { watch.stop() }
        #expect(watch.now.isEmpty)

        running = [Date()]
        let next = folder.appendingPathComponent("2026-12-28 19-00-00.txt")
        try Data(line("Recording Start").utf8).write(to: next)
        try await wait(watch, for: [.recording])
        running = []
        // Wake the watcher without posting a fake workspace notification to other tests.
        try FileManager.default.removeItem(at: log)
        try await wait(watch, for: [])
        running = [Date()]
        let later = folder.appendingPathComponent("2026-12-28 20-00-00.txt")
        try Data(line("Virtual Camera Start").utf8).write(to: later)
        try await wait(watch, for: [.camera])
    }

    /// The newest log is of the one that started last. The other one may record.
    @Test func withTwoOfThemNobodyKnowsAndTheOneThatStaysHasItsOwnLog() async throws {
        let first = Date()
        try Data(line("Recording Start").utf8).write(to: log)
        try await Task.sleep(for: .milliseconds(20))
        let second = Date()
        var running = [first, second]
        let newest = folder.appendingPathComponent("2026-12-28 19-00-00.txt")
        try Data(line("Virtual Camera Start").utf8).write(to: newest)
        let watch = RecordingWatch(logs: folder, running: { running })
        watch.start()
        defer { watch.stop() }
        #expect(watch.now == [.unknown])
        // Wake the watcher without posting a fake workspace notification to other tests.
        func wake() throws { try Data().write(to: folder.appendingPathComponent(UUID().uuidString)) }
        running = [first]
        try wake()
        try await wait(watch, for: [.recording])
        running = [second]
        try wake()
        try await wait(watch, for: [.camera])
        running = [Date().addingTimeInterval(60)]
        try wake()
        try await wait(watch, for: [.unknown])
    }

    @Test func followsTheFolderWhenItDisappearsAndComesBack() async throws {
        let logs = folder.appendingPathComponent("logs")
        let watch = RecordingWatch(logs: logs, running: { [.distantPast] })
        watch.start()
        defer { watch.stop() }
        #expect(watch.now == [.unknown])

        let file = logs.appendingPathComponent(log.lastPathComponent)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data().write(to: file)
        try await wait(watch, for: [])
        try FileManager.default.removeItem(at: file)
        try await wait(watch, for: [.unknown])
        try Data(line("Streaming Start").utf8).write(to: file)
        try await wait(watch, for: [.stream])
        try FileManager.default.removeItem(at: logs)
        try await wait(watch, for: [.unknown])
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data(line("Recording Start").utf8).write(to: file)
        try await wait(watch, for: [.recording])
    }
}
