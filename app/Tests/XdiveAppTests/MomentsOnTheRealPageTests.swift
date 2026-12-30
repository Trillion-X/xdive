import AppKit
import SwiftUI
import Testing
import WebKit
import MomentMaker
@testable import MomentStage
@testable import XdiveApp
import XdiveClient
import XdiveCore

/// The real page in the real stage, in a window far outside every display. What it says back arrives as messages for the service.
@Suite(.serialized) @MainActor struct MomentsOnTheRealPageTests {
    /// A place for windows that no display reaches.
    static func nowhere() -> CGRect {
        let all = NSScreen.screens.reduce(CGRect.zero) { $0.union($1.frame) }
        let frame = CGRect(x: all.minX - 6000, y: all.minY - 5000, width: 1440, height: 900)
        precondition(NSScreen.screens.allSatisfy { !$0.frame.intersects(frame) }, "a test window would be seen")
        return frame
    }

    static func keep(_ picture: NSBitmapImageRep, as name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["XDIVE_WORLD_PICTURES"] else { return }
        try #require(picture.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }

    /// Every sound a moment can ask for is a file that ships.
    @Test func everySoundHasItsFile() throws {
        let sounds = try #require(Moments.rows["sounds"] as? [String: Any])
        let tables = MomentTables(files: try #require(Moments.player))
        for id in sounds.keys {
            let sound = tables.sound("sound:\(id)")
            #expect(sound.map { FileManager.default.fileExists(atPath: $0.file.path) } == true, "\(id)")
        }
        #expect(tables.sound("sound:no-such-thing") == nil)
    }

    /// The made-up app with the real stage. Sound is only written down, and the pointer, screens and windows are made up.
    static func real(_ app: MadeUpApp, own: URL? = nil, around given: Moments.App? = nil, on place: CGRect? = nil, mouse: (() -> CGPoint)? = nil) throws -> (moments: Moments, stage: MomentStage) {
        NSApplication.shared.setActivationPolicy(.accessory)
        let folder = try #require(Moments.player)
        let screen = Screen(id: 1, frame: place ?? Self.nowhere())
        var mac = Mac.real
        mac.screens = { [screen] }
        mac.mouse = mouse ?? { CGPoint(x: screen.frame.midX, y: screen.frame.midY) }
        mac.buttons = { 0 }
        mac.windows = { [] }
        mac.reduceMotion = { false }
        mac.lowPower = { false }
        mac.hot = { false }
        mac.visible = { $0.window != nil }
        mac.tap = { _ in }
        // Only what stands on a real display can be clicked and typed into.
        if place != nil {
            mac.buttons = Mac.real.buttons
        } else {
            mac.takeKeys = { _ in }
            mac.dropKeys = { _ in }
        }
        var made: MomentStage?
        var around = given ?? app.moments.app
        around.stage = { host in
            made = MomentStage(files: folder, own: own, host: host, mac: mac)
            // A window no display shows counts as hidden, and a hidden page draws no frames.
            made?.prepare = { web in
                if web.responds(to: NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")) {
                    web.setValue(false, forKey: "windowOcclusionDetectionEnabled")
                }
            }
            return made
        }
        around.tables = MomentTables(files: folder, own: own)
        let moments = Moments(app: around)
        moments.isMenu = { _ in true }
        (moments.wheel.show, moments.wheel.take) = (app.moments.wheel.show, app.moments.wheel.take)
        _ = moments.pictures
        return (moments, try #require(made))
    }

    private func message(_ id: String) throws -> [String: Any] {
        let row = try #require((Moments.rows["moments"] as? [String: [String: Any]])?[id])
        let on = (row["when"] as? [[String: Any]])?.first?["on"] as? String ?? "tap"
        var event = (Moments.rows["events"] as? [String: [String: Any]])?[on]?["try"] as? [String: Any] ?? [:]
        event["on"] = on
        return ["run_key": "run-\(id)", "row": row, "event": event]
    }

    /// What a page shows now, kept as a picture.
    @discardableResult static func shot(_ web: WKWebView, as name: String) async throws -> NSBitmapImageRep {
        let image: NSImage? = await withCheckedContinuation { done in web.takeSnapshot(with: nil) { image, _ in done.resume(returning: image) } }
        let bits = try #require(image?.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        try keep(bits, as: name)
        return bits
    }

    /// How many colours there are in it, looked at in 1,600 places. An empty page has one.
    static func colours(_ bits: NSBitmapImageRep) -> Set<String> {
        Set((0..<1_600).map { at in
            bits.colorAt(x: bits.pixelsWide * (at % 40) / 40, y: bits.pixelsHigh * (at / 40) / 40).map { "\($0)" } ?? ""
        })
    }

    /// The screen stands still as itself, and once more as it is then. Where it may not be taken, the rest plays without it.
    @Test func freezeFrameShowsThisScreen() async throws {
        let app = MadeUpApp()
        defer { app.forget() }
        let made = app.moments.app
        var taken: [CGDirectDisplayID] = []
        var paints: [NSColor?] = [NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1), NSColor(srgbRed: 0, green: 1, blue: 1, alpha: 1), nil]
        var around = made
        around.still = { display in
            taken.append(display)
            guard let paint = paints.removeFirst() else { return nil }
            // In sRGB by name: an NSImage takes the colors of whatever screen is there, and then the magenta is another one.
            let page = CGContext(data: nil, width: 2880, height: 1800, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            page?.setFillColor(paint.cgColor)
            page?.fill(CGRect(x: 0, y: 0, width: 2880, height: 1800))
            return page?.makeImage().map(NSBitmapImageRep.init(cgImage:))?.representation(using: .jpeg, properties: [:])
        }
        let (moments, stage) = try Self.real(app, around: around)
        defer { stage.shutDown() }
        // The still by itself: no light on it, and nothing over it.
        let row: [String: Any] = ["id": "still", "name": "Still", "words": "Still.", "do": [["play": "live:screen-still", "for": 4000, "with": ["size": 1, "place": "middle", "speed": 0]]]]
        for (nth, expected) in [(1, (1, 0, 1)), (2, (0, 1, 1)), (3, nil)] as [(Int, (CGFloat, CGFloat, CGFloat)?)] {
            moments.hear("moment:play", ["run_key": "still-\(nth)", "row": row])
            #expect(await app.until(15) { taken.count == nth }, "\(nth): the page never asked")
            try? await Task.sleep(for: .milliseconds(600))
            let web = try #require(stage.live.first?.webView)
            // colorAt calls every colour a calibrated one, whatever the picture says. So the picture is sRGB first, and its numbers are read as they are.
            var bits = try #require(try await Self.shot(web, as: "real-still-\(nth)").converting(to: .sRGB, renderingIntent: .default))
            // A Mac without a graphics chip, as GitHub's are, needs longer until the picture is painted, or the one before has faded.
            func isThere() -> Bool {
                let seen = bits.colorAt(x: bits.pixelsWide / 2, y: bits.pixelsHigh / 2)?.alphaComponent ?? 0
                return expected == nil ? seen < 0.01 : seen > 0.98
            }
            for _ in 0..<12 where !isThere() {
                try? await Task.sleep(for: .milliseconds(200))
                bits = try #require(try await Self.shot(web, as: "real-still-\(nth)").converting(to: .sRGB, renderingIntent: .default))
            }
            for (across, down) in [(0.5, 0.5), (0.02, 0.03), (0.98, 0.97)] {
                let spot = try #require(bits.colorAt(x: Int(CGFloat(bits.pixelsWide) * across), y: Int(CGFloat(bits.pixelsHigh) * down)))
                guard let expected else { #expect(spot.alphaComponent < 0.01, "nothing stands in for it"); continue }
                let off = max(abs(spot.redComponent - expected.0), abs(spot.greenComponent - expected.1), abs(spot.blueComponent - expected.2))
                #expect(off < 0.12 && spot.alphaComponent > 0.98, "\(nth) at \(across), \(down): \(spot)")
            }
            #expect(await app.until(10) { moments.running.isEmpty })
        }
        #expect(taken == [1, 1, 1])
    }

    @Test func threeRealMomentsPlayAndTheServiceHearsOfThem() async throws {
        let app = MadeUpApp()
        defer { app.forget() }
        let (moments, stage) = try Self.real(app)
        defer { stage.shutDown() }
        for id in ["cha-ching", "stop-press", "coin-pile"] {
            app.asked = []
            let began = Date()
            moments.hear("moment:play", try message(id))
            #expect(moments.running.map(\.key) == ["run-\(id)"])
            #expect(await app.until(15) { stage.live.first?.panel != nil && stage.live.first?.ready == true }, "\(id): the page never got ready")
            #expect(NSScreen.screens.allSatisfy { screen in stage.live.allSatisfy { !($0.panel?.frame.intersects(screen.frame) ?? false) } })
            try? await Task.sleep(for: .milliseconds(1_800))
            if let web = stage.live.first?.webView { try await Self.shot(web, as: "real-\(id)") }
            if id == "coin-pile" {
                #expect(await app.until(10) { !app.heard("moment:count").isEmpty }, "it counts its coins")
                let count = app.heard("moment:count").first
                #expect(count?["row"] as? String == id && (count?["boxes"] as? [String: Any])?["coins"] as? Int == 25)
                // It stays until it is switched off.
                moments.hear("moment:end", ["run_key": "run-\(id)"])
            }
            #expect(await app.until(25) { !app.heard("moment:ended").isEmpty }, "\(id) never ended")
            #expect(app.heard("moment:ended").compactMap { $0["run_key"] as? String } == ["run-\(id)"])
            #expect(moments.running.isEmpty)
            print("MEASURED \(id) said \(app.ops) in \(-began.timeIntervalSinceNow) s")
        }
    }

    /// The page is caught in a loop that never ends. The key still empties the screen.
    @Test func theKeyEmptiesTheScreenWhileThePageHangs() async throws {
        let app = MadeUpApp()
        defer { app.forget() }
        let (moments, stage) = try Self.real(app)
        defer { stage.shutDown() }
        for round in 1...3 {
            moments.hear("moment:stop", [:])
            moments.hear("moment:play", try message("cha-ching"))
            #expect(await app.until(15) { stage.live.first?.ready == true })
            try? await Task.sleep(for: .milliseconds(500))
            let page = try #require(stage.live.first)
            let panel = try #require(page.panel)
            #expect(panel.isVisible)
            page.webView.evaluateJavaScript("while (true) {}", completionHandler: nil)
            try? await Task.sleep(for: .milliseconds(200))
            _ = app.sounds.hold(round, file: URL(fileURLWithPath: "/tmp/song.m4a"), from: 0, to: nil, back: 0, loud: 1, speed: 1, loops: true, round: nil)
            let key = ProcessInfo.processInfo.systemUptime
            #expect(moments.stops(escape(key)))
            let took = (ProcessInfo.processInfo.systemUptime - key) * 1000
            #expect(!panel.isVisible && !stage.playing && app.sounds.held.isEmpty && !moments.isOn)
            print("MEASURED round \(round), a page that hangs: \(took) ms from the key to an empty screen")
            #expect(took < 50)
        }
    }

    /// The card's picture gets lower when a picker opens, and higher again. The moment in it goes on.
    @Test func theBigPictureFollowsItsSizeWithoutStartingOver() async throws {
        final class Box: ObservableObject { @Published var tall: CGFloat = 322 }
        struct Card: View {
            @ObservedObject var box: Box
            let picture: () -> AnyView
            var body: some View {
                VStack(spacing: 0) {
                    picture().frame(width: 516, height: box.tall)
                    Spacer(minLength: 0)
                }
            }
        }
        let app = MadeUpApp()
        defer { app.forget() }
        let (moments, stage) = try Self.real(app)
        defer { stage.shutDown() }
        let row = MomentValue(any: (Moments.rows["moments"] as? [String: Any])?["cha-ching"])
        let (box, host) = (Box(), moments.host)
        // A window that was never put anywhere draws no frames, so nothing in it would move. This one is outside every display.
        let window = MomentPanel(frame: CGRect(origin: Self.nowhere().origin, size: CGSize(width: 516, height: 330)))
        defer { window.close() }
        window.contentView = NSHostingView(rootView: Card(box: box) { host.view(.init(kind: "moment", value: row, alive: true, size: .desktop)) })
        window.orderFrontRegardless()
        #expect(NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) })
        #expect(await app.until(15) { stage.pictureHolder?.playing == true && stage.picturePage?.webView.alphaValue == 1 }, "it never played")
        let (page, began) = (try #require(stage.picturePage), Date())
        let sent = page.sent
        _ = try await page.webView.evaluateJavaScript("window.stillHere = true")
        func shot(_ name: String) async throws {
            var seen = Self.colours(try await Self.shot(page.webView, as: name)).count
            for _ in 0..<20 where seen <= 20 {
                try? await Task.sleep(for: .milliseconds(300))
                seen = Self.colours(try await Self.shot(page.webView, as: name)).count
            }
            #expect(seen > 20, "\(name) shows nothing")
        }
        try? await Task.sleep(for: .milliseconds(1_800))
        try await shot("desktop-tall")
        for tall in [258, 200, 152, 200, 322, 152] as [CGFloat] {
            box.tall = tall
            #expect(await app.until { page.webView.frame.height == tall }, "\(tall)")
            try? await Task.sleep(for: .milliseconds(150))
            let inside = try await page.webView.evaluateJavaScript("[innerWidth, innerHeight, window.stillHere ? 1 : 0]") as? [Int]
            #expect(inside == [516, Int(tall), 1], "the page has the new size and is the same page")
        }
        try await shot("desktop-low")
        #expect(stage.picturePage === page && page.sent == sent, "nothing was played again")
        #expect(stage.pictureHolder?.playing == true)
        #expect(await app.until(20) { stage.pictureHolder?.playing != true }, "it comes to its own end")
        print("MEASURED a picture that changed its height six times: \(page.sent - sent) new plays, over after \(-began.timeIntervalSinceNow) s")
        #expect(app.sounds.held.isEmpty && app.ops.allSatisfy { $0 == "moment:state" }, "a picture makes no sound and counts nothing")
    }

    @Test func theMenuGetsNoTallerThanItsScreen() {
        #expect(PopoverView.maxHeightCeiling(screenMaxHeight: 1_000, makerOpen: true, expandedSectionOpen: false, customHeight: nil) == MakerInMenu.tall)
        #expect(PopoverView.maxHeightCeiling(screenMaxHeight: 600, makerOpen: true, expandedSectionOpen: true, customHeight: 300) == 600)
        #expect(PopoverView.maxHeightCeiling(screenMaxHeight: 1_000, expandedSectionOpen: false, customHeight: nil) == PopoverView.maxCompactHeight)
    }
}
