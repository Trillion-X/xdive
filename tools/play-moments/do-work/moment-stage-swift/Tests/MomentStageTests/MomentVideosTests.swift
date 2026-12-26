import XCTest
@testable import MomentStage

final class MomentVideosTests: XCTestCase {
    func testAVideoNeverGoesOverAnOlderOneAndItsNameIsAlwaysAFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("moment-videos-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func name(_ words: String) -> String { MomentFilm.place(for: words, type: "mp4", in: folder).lastPathComponent }
        XCTAssertEqual(name("Gold rain"), "Gold rain.mp4")
        for taken in ["Gold rain.mp4", "Gold rain 2.mp4"] { try Data().write(to: folder.appendingPathComponent(taken)) }
        XCTAssertEqual(name("Gold rain"), "Gold rain 3.mp4")
        XCTAssertEqual(name("Rain / snow: both"), "Rain   snow  both.mp4")
        XCTAssertEqual(name("../../secret"), "secret.mp4")
        XCTAssertEqual(name(" . "), "Moment.mp4")
        XCTAssertEqual(name(""), "Moment.mp4")
        XCTAssertEqual(name(String(repeating: "a", count: 300)).count, 84)
    }
}
