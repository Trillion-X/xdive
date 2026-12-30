import Foundation
import Testing
@testable import XdiveClient

/// How often the chats' titles are read from the programs' own databases. One of them was 21 GB, read every six seconds all day.
struct ChatTitlesTests {
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var times = 0
        var count: Int { lock.withLock { times } }
        func read() -> [String: HarnessSessionMetadata] { lock.withLock { times += 1 }; return [:] }
    }

    @Test func titlesAreReadOftenOnlyWhileSomebodyIsNew() async throws {
        let reads = Reads(), titles = HarnessSessionMetadataResolver(load: { reads.read() }), start = Date().addingTimeInterval(1000)
        /// The list comes every second, as the service sends it.
        func passes(_ seconds: Range<Int>, _ ids: [String]) async throws -> Int {
            let before = reads.count
            for second in seconds {
                _ = titles.currentSnapshotAndRefreshIfNeeded(for: ids, now: start.addingTimeInterval(Double(second)))
                try await Task.sleep(for: .milliseconds(10))
            }
            return reads.count - before
        }
        #expect(try await passes(0..<60, ["ada"]) >= 8, "whoever just came gets a title soon")
        #expect(try await passes(60..<240, ["ada"]) <= 7, "after that it rests")
        #expect(try await passes(240..<300, ["ada", "bo"]) >= 8, "somebody new, so it looks often again")
    }
}
