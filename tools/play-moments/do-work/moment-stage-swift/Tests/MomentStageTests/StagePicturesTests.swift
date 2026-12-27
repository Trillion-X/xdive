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

    /// Films a real interactive Window snake playthrough on the Mac stage when XDIVE_FILM_SNAKE names a folder:
    /// eats 3 apples and grows, bumps 3 times, shows how the round ends and how the next round begins.
    func testFilmWindowSnakePlaythrough() throws {
        guard let outPath = ProcessInfo.processInfo.environment["XDIVE_FILM_SNAKE"], !outPath.isEmpty else { return }
        let outDir = URL(fileURLWithPath: outPath)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let moments = try loadMoments()
        let snake = try XCTUnwrap(moments["window-snake"])
        let rig = try Rig(files: toolRoot())
        defer { rig.close() }

        let screen = rig.screens[0].frame
        // Two desktop windows as walls (top-left and mid-left, leaving plenty of room to play).
        rig.windows = [
            [kCGWindowBounds as String: ["X": screen.minX + 60, "Y": 90, "Width": 180, "Height": 140], kCGWindowLayer as String: 0, kCGWindowOwnerPID as String: 1001],
        ]

        XCTAssertTrue(rig.stage.play(snake, with: ["key": "snake-1", "own": true]))
        XCTAssertTrue(rig.until(15) { rig.stage.live.first?.ready == true })
        let web = try XCTUnwrap(rig.stage.live.first?.webView)
        // Give the stage a dark-green desktop backdrop so transparent PNGs film cleanly with high contrast.
        web.evaluateJavaScript("document.documentElement.style.background='#2f6b3c';document.body.style.background='#2f6b3c';", completionHandler: nil)

        var soundLog: [[String: Any]] = []
        var loggedSounds = 0
        var frameIndex = 0
        let t0 = ProcessInfo.processInfo.systemUptime
        var phase = "eat" // eat -> bump -> waitEnd -> round2 -> done
        var phaseEnteredAt = t0
        var lastBonkAt = t0 - 5.0
        var round2Started = false

        func recordSounds() {
            while loggedSounds < rig.sounds.count {
                let s = rig.sounds[loggedSounds]
                loggedSounds += 1
                if let file = s.file?.path {
                    soundLog.append([
                        "t": ProcessInfo.processInfo.systemUptime - t0,
                        "name": s.name,
                        "kind": s.kind,
                        "file": file,
                        "loud": s.loud,
                        "loop": s.loop,
                    ])
                }
            }
        }

        func captureFrame() throws -> NSBitmapImageRep {
            let rep = try snapshot(web, rig: rig)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            let file = outDir.appendingPathComponent(String(format: "f_%04d.png", frameIndex))
            try png.write(to: file)
            frameIndex += 1
            return rep
        }

        // Fast raw-buffer scan for red apple centroid (skipping the top-right ♥ hearts HUD).
        func findApple(in rep: NSBitmapImageRep) -> CGPoint? {
            guard let ptr = rep.bitmapData else { return nil }
            let bpp = rep.bitsPerPixel / 8
            let bpr = rep.bytesPerRow
            let pw = rep.pixelsWide
            let ph = rep.pixelsHigh
            guard bpp >= 4, pw > 0, ph > 0 else { return nil }
            let sx = screen.width / CGFloat(pw)
            let sy = screen.height / CGFloat(ph)
            var sumX = 0.0, sumY = 0.0, count = 0.0
            for y in stride(from: Int(Double(ph) * 0.08), to: ph, by: 4) {
                let row = ptr + y * bpr
                for x in stride(from: 0, to: pw, by: 4) {
                    if y < Int(Double(ph) * 0.24) && x > Int(Double(pw) * 0.65) { continue }
                    let p = row + x * bpp
                    let r = Int(p[0]), g = Int(p[1]), b = Int(p[2]), a = Int(p[3])
                    if a > 150 && r > 180 && g < 95 && b < 95 {
                        sumX += Double(x) * sx
                        sumY += Double(y) * sy
                        count += 1
                    }
                }
            }
            guard count >= 4 else { return nil }
            return CGPoint(x: sumX / count, y: sumY / count)
        }

        func steerTo(_ pt: CGPoint) {
            rig.mouse = CGPoint(x: screen.minX + pt.x, y: screen.maxY - pt.y)
            web.evaluateJavaScript("window.moments.pointer([\(pt.x), \(pt.y)])", completionHandler: nil)
        }

        let deadline = t0 + 42.0
        var lastBonkCount = 0
        while ProcessInfo.processInfo.systemUptime < deadline && phase != "done" {
            let now = ProcessInfo.processInfo.systemUptime
            let rep = try captureFrame()
            recordSounds()

            let crunches = rig.sounds.filter { $0.name == "crunch" }.count
            let bonks = rig.sounds.filter { $0.name == "bonk" }.count
            if bonks > lastBonkCount {
                lastBonkCount = bonks
                lastBonkAt = now
            }

            switch phase {
            case "eat":
                if crunches >= 3 {
                    phase = "bump"
                    phaseEnteredAt = now
                    lastBonkAt = now - 5.0
                } else if let apple = findApple(in: rep) {
                    steerTo(apple)
                }
            case "bump":
                if bonks >= 3 {
                    phase = "waitEnd"
                    phaseEnteredAt = now
                } else if now - lastBonkAt < 0.7 {
                    steerTo(CGPoint(x: screen.width * 0.65, y: screen.height * 0.5))
                } else {
                    steerTo(CGPoint(x: screen.width - 2, y: screen.height * 0.5))
                }
            case "waitEnd":
                let ended = rig.told.contains { $0.word == "ended" && ($0.body["key"] as? String) == "snake-1" }
                if ended || now - phaseEnteredAt > 5.8 {
                    phase = "round2"
                    phaseEnteredAt = now
                    if !round2Started {
                        round2Started = true
                        XCTAssertTrue(rig.stage.play(snake, with: ["key": "snake-2", "own": true]))
                    }
                }
            case "round2":
                if let apple = findApple(in: rep) {
                    steerTo(apple)
                }
                if now - phaseEnteredAt > 2.8 {
                    phase = "done"
                }
            default:
                break
            }
            rig.pause(0.10)
        }

        recordSounds()
        let crunches = rig.sounds.filter { $0.name == "crunch" }.count
        let bonks = rig.sounds.filter { $0.name == "bonk" }.count
        let meta: [String: Any] = [
            "frames": frameIndex,
            "duration": ProcessInfo.processInfo.systemUptime - t0,
            "crunches": crunches,
            "bonks": bonks,
            "round2": round2Started,
            "sounds": soundLog,
        ]
        let metaData = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted])
        try metaData.write(to: outDir.appendingPathComponent("meta.json"))
        print("SNAKE_PLAYTHROUGH: frames=\(frameIndex) crunches=\(crunches) bonks=\(bonks) round2=\(round2Started)")
        XCTAssertGreaterThanOrEqual(crunches, 3, "snake must eat at least 3 apples")
        XCTAssertGreaterThanOrEqual(bonks, 3, "snake must bump at least 3 times")
        XCTAssertTrue(round2Started, "next round must begin after round 1 ends")
    }
}
