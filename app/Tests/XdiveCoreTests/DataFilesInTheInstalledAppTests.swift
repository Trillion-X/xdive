import XCTest
@testable import XdiveCore

/// An installed app has no checkout beside it, so every data file must be found inside the app.
final class DataFilesInTheInstalledAppTests: XCTestCase {
    func testTheInstalledAppsOwnFileIsFoundBeforeTheCheckouts() throws {
        let path = "tools/capture-and-play-live-audio/read-data/sound-design-catalog.json"
        let resources = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: resources) }
        let packaged = resources.appendingPathComponent("brain").appendingPathComponent(path)
        try FileManager.default.createDirectory(at: packaged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: packaged)

        XCTAssertEqual(XdiveDataRegistry.find(path, resources: resources)?.path, packaged.path)
    }
}
