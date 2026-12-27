// Verifies the real Mac stage renders painted WebGL2 pictures, effects, words and sounds (not words only),
// and optionally films the 5 verification moments from start to end when XDIVE_FUN_FILM_OUT is set.
import AppKit
import WebKit
import XCTest
@testable import MomentStage

@MainActor final class StagePicturesTests: XCTestCase {
    private func toolRoot() -> URL {
        URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../..").standardizedFileURL
    }

    private func loadMoments() throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: toolRoot().appendingPathComponent("built-stored-bytes/data.json"))
        let all = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(all["moments"] as? [String: [String: Any]])
    }

    private func snapshot(_ web: WKWebView, rig: Rig) throws -> NSBitmapImageRep {
        var image: NSImage?
        web.takeSnapshot(with: nil) { img, _ in image = img }
        XCTAssertTrue(rig.until(8) { image != nil }, "snapshot timed out")
        return try XCTUnwrap(image?.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
    }

    /// Proves Window snake and Sea pong draw real painted pictures + effects on MomentStage (not words only).
    func testMacStageRendersPaintedPicturesAndEffectsNotWordsOnly() throws {
        let moments = try loadMoments()
        let snake = try XCTUnwrap(moments["window-snake"])
        let seaPong = try XCTUnwrap(moments["sea-pong"])

        let rig = try Rig(files: toolRoot())
        defer { rig.close() }

        // 1. Window snake: green pixel snake + red apple + sound
        XCTAssertTrue(rig.stage.play(snake, with: ["key": "snake", "own": true]))
        XCTAssertTrue(rig.until(15) { rig.stage.live.first?.ready == true })
        rig.pause(2.0)
        let web1 = try XCTUnwrap(rig.stage.live.first?.webView)
        let rep1 = try snapshot(web1, rig: rig)
        var greenSnake = 0
        var redApple = 0
        for y in stride(from: 0, to: rep1.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: rep1.pixelsWide, by: 2) {
                guard let c = rep1.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.5 else { continue }
                if c.greenComponent > 0.55 && c.greenComponent > c.redComponent + 0.15 && c.greenComponent > c.blueComponent + 0.15 {
                    greenSnake += 1
                }
                if c.redComponent > 0.7 && c.redComponent > c.greenComponent + 0.25 && c.blueComponent < 0.5 {
                    redApple += 1
                }
            }
        }
        XCTAssertGreaterThan(greenSnake, 30, "Window snake must draw green snake pixels on MomentStage, got \(greenSnake)")
        XCTAssertGreaterThan(redApple, 15, "Window snake must draw red apple pixels on MomentStage, got \(redApple)")
        XCTAssertTrue(rig.sounds.contains { $0.name == "arcade" || $0.name == "arcade-coin" }, "Window snake must ask host for audio")

        // 2. Sea pong: pink crab + blue ocean water effect + words
        rig.stage.stop()
        rig.pause(0.3)
        XCTAssertTrue(rig.stage.game(seaPong, with: ["id": "sp1", "me": "Juno", "from": "Juno", "people": ["Juno"]]))
        rig.pause(2.0)
        let web2 = try XCTUnwrap(rig.stage.live.first?.webView)
        let rep2 = try snapshot(web2, rig: rig)
        var blueWater = 0
        var pinkCrab = 0
        for y in stride(from: 0, to: rep2.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: rep2.pixelsWide, by: 2) {
                guard let c = rep2.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.35 else { continue }
                if y > Int(Double(rep2.pixelsHigh) * 0.72) && c.blueComponent > 0.5 && c.blueComponent > c.redComponent + 0.1 {
                    blueWater += 1
                }
                if c.redComponent > 0.75 && c.blueComponent > 0.35 && c.greenComponent < 0.45 {
                    pinkCrab += 1
                }
            }
        }
        XCTAssertGreaterThan(blueWater, 500, "Sea pong must draw blue water effect on MomentStage, got \(blueWater)")
        XCTAssertGreaterThan(pinkCrab, 40, "Sea pong must draw pink crab picture on MomentStage, got \(pinkCrab)")
    }

    /// Films Window snake, Sea pong, Desk golf, one song (conga), and one effect (crack-and-mend) on the Mac stage
    /// when XDIVE_FUN_FILM_OUT is set.
    func testFilmFiveMomentsOnMacStage() async throws {
        guard let outPath = ProcessInfo.processInfo.environment["XDIVE_FUN_FILM_OUT"], !outPath.isEmpty else { return }
        let outDir = URL(fileURLWithPath: outPath)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let moments = try loadMoments()
        let film = MomentFilm(files: toolRoot())
        let targets = ["window-snake", "sea-pong", "desk-golf", "conga", "crack-and-mend"]
        for id in targets {
            let row = try XCTUnwrap(moments[id], "missing moment \(id)")
            let mp4 = outDir.appendingPathComponent("\(id).mp4")
            try? FileManager.default.removeItem(at: mp4)
            try await film.save(row, with: ["people": ["Juno", "Maya"]], as: .video(width: 960, height: 600, fps: 15), ground: .colour, to: mp4)
            let attrs = try FileManager.default.attributesOfItem(atPath: mp4.path)
            let bytes = (attrs[.size] as? NSNumber)?.intValue ?? 0
            print("FILMED \(id): \(mp4.path) (\(bytes) bytes)")
            XCTAssertGreaterThan(bytes, 10_000, "\(id).mp4 should be non-trivial")
        }
    }
}
