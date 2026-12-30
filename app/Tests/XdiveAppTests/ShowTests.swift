import AppKit
import Metal
import QuartzCore
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore
import XdiveRoomKit

/// The film of the first minute: its rows hold together on every screen, and every way through it ends where the person goes on.
@Suite struct ShowTests {
    private static let show: Show = {
        let file = Bundle.xdiveClient.file("show.json", in: "mac-look-app")!
        return try! JSONDecoder().decode(Show.self, from: Data(contentsOf: file))
    }()
    private var show: Show { Self.show }
    /// A laptop, a wide screen, a very wide one, one that stands on its side, and a small one.
    private static let screens = [CGSize(width: 1728, height: 1117), CGSize(width: 2560, height: 1440), CGSize(width: 3440, height: 1440), CGSize(width: 1080, height: 1920), CGSize(width: 1024, height: 768)]

    private func stage(_ size: CGSize, x: Double = 0.4, y: Double = 0.42) -> ShowStage {
        ShowStage(size: size, pointer: CGPoint(x: size.width * x, y: size.height * y))
    }

    @Test @MainActor func `every row speaks of somebody who is in it, and of a motion there is`() throws {
        let people = Set(show.cast.keys), motions: MotionsLook = MacLook.current.rows(), known = Set(motions.rows.keys)
        for who in show.moves.map(\.who) + show.acts.map(\.who) + show.cards.map(\.who) { #expect(people.contains(who) || who == "you", "\(who)") }
        for does in show.acts.compactMap(\.does) { #expect(known.contains(does), "\(does)") }
        for player in show.cast.values {
            let portrait = player.picture.map { AvatarStyleRegistry.bundledPacksDirectoryURL()?.appendingPathComponent($0.replacingOccurrences(of: "/", with: "/avatars/") + ".webp").path ?? "" }
            #expect(player.logo.map { ProviderBrand($0).hasLogo } ?? portrait.map(FileManager.default.fileExists(atPath:)) == true, "\(player.name) has no face in the app")
        }
    }

    @Test(arguments: screens) func `everybody stays on the screen once they have come`(size: CGSize) {
        let stage = stage(size), all = CGRect(origin: .zero, size: size)
        for time in stride(from: 16.0, to: 60.9, by: 0.1) {
            for one in show.seen(at: time, alive: time, on: stage) where one.here == 1 && show.moves.contains(where: { $0.who == one.who && $0.at + $0.takes < time }) {
                #expect(all.contains(one.tip), "\(one.who) at \(time) is at \(one.tip)")
            }
        }
    }

    /// Every word on every card is on the screen: a card without room on the right turns to the left.
    @Test(arguments: screens) func `no card runs off the screen`(size: CGSize) throws {
        let look: CursorLook = MacLook.current.rows(), stage = stage(size), all = CGRect(origin: .zero, size: size), big = show.size * stage.unit
        for card in show.cards where card.who != "you" && show.back(at: card.at) == nil {
            let name = try #require(show.cast[card.who]?.name), wide = ShowPicture.wide(name, says: card.says, look, size: big)
            for time in stride(from: card.at + 0.3, to: card.until, by: 0.1) {
                guard let one = show.seen(at: time, alive: time, on: stage).first(where: { $0.who == card.who }), one.speed.dx.magnitude < 400 * stage.unit else { continue }
                let side = show.side(of: card.who, at: time, on: stage) { ShowPicture.wide(name, says: $0.says, look, size: big) }
                let near = look.sized(big).arrow.width, from = side > 0.5 ? one.tip.x + near - wide : one.tip.x, to = side > 0.5 ? one.tip.x + near : one.tip.x + wide
                #expect(from >= 0 && to <= all.maxX, "\(name)'s \"\(card.says ?? name)\" at \(time) runs from \(from) to \(to) of \(size.width)")
            }
        }
    }

    /// Its words run away from the arrow, and the face stays there. In the first film it lay on the first letters of the name.
    @Test @MainActor func `a card that turns to the left keeps the face at its arrow`() throws {
        let size = Self.screens[0], stage = stage(size), look: CursorLook = MacLook.current.rows(), big = show.size * stage.unit
        let card = try #require(show.cards.first { $0.who == "codex" && $0.says != nil }), time = card.at + 1, now = ShowNow(show, at: time, on: stage, name: "Sam")
        #expect(show.side(of: card.who, at: time, on: stage) { ShowPicture.wide("Codex", says: $0.says, look, size: big) } == 1, "it turns here")
        let tip = try #require(now.seen.first { $0.who == card.who }).tip, at = ShowPicture.face(look, big, onLeft: true), wide = look.card.face * big
        let picture = NSBitmapImageRep(cgImage: try #require(ImageRenderer(content: ShowPicture(show: show, now: now, isStill: true)).cgImage))
        // The logo is light and its ground is dark: both are found where the face belongs.
        let light = (0..<144).map { part in
            let x = tip.x + at.x + (Double(part % 12) - 5.5) / 12 * wide, y = tip.y + at.y + (Double(part / 12) - 5.5) / 12 * wide
            return picture.colorAt(x: Int(x), y: Int(y))?.brightnessComponent ?? 0
        }
        #expect(light.filter { $0 > 0.7 }.count > 15 && light.filter { $0 < 0.4 }.count > 15, "the face isn't there")
    }

    /// Wherever their pointer is, even in a corner.
    @Test(arguments: [(0.0, 0.0), (1.0, 1.0), (0.5, 0.99), (0.01, 0.5)]) func `at the end everybody finds room around the pointer`(at: (Double, Double)) {
        let stage = stage(Self.screens[0], x: at.0, y: at.1), all = CGRect(origin: .zero, size: stage.size)
        for one in show.seen(at: show.holds, alive: 60, on: stage) { #expect(all.insetBy(dx: 20, dy: 20).contains(one.tip), "\(one.who)") }
    }

    @Test func `the ring around them has one gap, and their click closes it`() throws {
        let stage = stage(Self.screens[0]), waits = show.ink(at: show.holds - 0.01, on: stage), closed = show.ink(at: show.holds + 0.31, on: stage)
        #expect(waits.count == 5 && closed.count == 6 && closed.allSatisfy { $0.drawn == 1 })
        func near(_ a: CGPoint, _ b: CGPoint) -> Bool { hypot(a.x - b.x, a.y - b.y) < 8 }
        // Each line begins where the one before it ended.
        for (one, next) in zip(waits, waits.dropFirst()) { #expect(near(one.points.last!, next.points[0])) }
        #expect(!near(waits.last!.points.last!, waits[0].points[0]))
        let yours = try #require(closed.first { $0.who == "you" })
        #expect(near(yours.points[0], waits.last!.points.last!) && near(yours.points.last!, waits[0].points[0]))
    }

    @Test func `whoever draws holds the pen`() {
        let stage = stage(Self.screens[0])
        for leg in show.moves where leg.ink != nil && leg.who != "you" {
            let middle = leg.at + leg.takes / 2, tip = show.place(of: leg.who, at: middle, on: stage)!
            let line = show.ink(at: middle, on: stage).last { $0.who == leg.who }!
            let end = line.points[Int((line.drawn * Double(line.points.count - 1)).rounded())]
            #expect(hypot(tip.x - end.x, tip.y - end.y) < 14 * stage.unit, "\(leg.who) at \(leg.at)")
        }
    }

    // MARK: What there is to see

    /// It waits there as long as they like, over whatever they have open. They can guess their windows, and nothing on them can be read.
    @Test @MainActor func `while it waits for them their desktop is only guessed`() throws {
        let (wide, high) = (1200, 800), space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let page = try #require(CGContext(data: nil, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: wide * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        page.setFillColor(gray: 0.3, alpha: 1)
        page.fill(CGRect(x: 0, y: 0, width: wide, height: high))
        // One bright window behind the ring, full of lines as high as words are.
        page.setFillColor(gray: 1, alpha: 1)
        page.fill(CGRect(x: 200, y: 200, width: 700, height: 500))
        page.setFillColor(gray: 0, alpha: 1)
        for line in stride(from: 206, to: 700, by: 18) { page.fill(CGRect(x: 220, y: line, width: 660, height: 8)) }
        let desk = try #require(page.makeImage())
        // A Mac without a graphics card draws no light.
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        func stands(at time: Double) throws -> (words: Double, window: Double) {
            let drawn = try #require(SampleFirstMinute.film(at: time, on: CGSize(width: wide, height: high), desk: desk)), seen = try #require(drawn.dataProvider?.data as Data?)
            let wideAs = drawn.bitsPerPixel / 8
            func light(_ columns: Range<Int>, _ rows: Range<Int>) -> Double {
                var sum = 0
                for y in rows {
                    let line: Int = y * drawn.bytesPerRow + 1
                    for x in columns { sum += Int(seen[line + x * wideAs]) }
                }
                return Double(sum) / Double(columns.count * rows.count)
            }
            // In the ring, beside their own pointer: each row against the ones half a line above and below it, so that neither the lamp
            // nor its dust counts. Then the window and the desktop, away from everybody.
            var rows: [Double] = [], words = 0.0
            for y in 250..<330 { rows.append(light(400..<460, y..<(y + 1))) }
            for row in 9..<71 {
                let beside: Double = (rows[row - 9] + rows[row + 9]) / 2
                words = max(words, abs(rows[row] - beside))
            }
            let onWindow = light(830..<850, 300..<372), beside = light(1090..<1110, 300..<372)
            return (words, onWindow - beside)
        }
        let waits = try stands(at: show.holds), before = try stands(at: 33)
        #expect(waits.words < 4, "words behind the ring stand out by \(waits.words) of 255")
        // A stranger chose among three: with a dark of 0.82 this window stands out by 6 of 255, with 0.68 by 11, and in between was right (0.76: 8.6).
        #expect((7...10.5).contains(waits.window), "they can still guess their window, and it doesn't draw the eye: \(waits.window) of 255")
        #expect(before.words > 40, "in the scenes before it their desktop is as sharp as it is: \(before.words)")
    }

    @Test func `what stands there while it waits for them is all there`() {
        let there = (show.words + [show.button]).filter { $0.at < show.holds && $0.until > show.holds }
        #expect(there.count == 2, "the words and the button")
        for words in there { #expect(Show.shown(words, at: show.holds) == 1, "\"\(words.say)\" is only \(Show.shown(words, at: show.holds)) there") }
    }

    @Test func `only where it waits for them it is soft, and the steps go on from there`() {
        let stage = stage(Self.screens[0]), ends = ShowNow(show, at: show.ends, on: stage, name: "")
        for time in stride(from: 0.0, through: show.hall.until, by: 0.1) {
            let light = show.light(at: time, on: stage)
            #expect(light.soft == 0, "the room comes home to the desktop that is in its picture, and that one is sharp: \(time)")
            if time < show.hall.home { #expect(light.lifts == 1, "\(time)") }
        }
        #expect(ends.light.soft == 1 && ends.light.lifts == 1, "after their click the light takes away as much of the dark as everywhere")
        #expect(StepsLight(after: ends, isLit: true).soft.share > 0.999, "it never gets sharp in between")
    }

    @Test @MainActor func `the picture on their page is there, on paper that is torn`() throws {
        let dinner = try #require(ShowPage.dinner)
        #expect(dinner.width >= 1400 && ![.none, .noneSkipFirst, .noneSkipLast].contains(dinner.alphaInfo))
    }

    @Test func `every friend whose screen stands in the room has something on it`() throws {
        for screen in show.hall.screens {
            let desk = try #require(show.cast[screen.who]?.desk, "\(screen.who)"), picture = try #require(ShowPainting.named(desk), "\(desk)")
            #expect(picture.width >= 1120, "as wide as it is drawn: \(desk)")
        }
    }

    // MARK: Ways through it

    /// Somebody who has never seen it doesn't know that the gap in the ring is theirs. After a second the middle of the ring says it.
    @Test func `who waits and wonders is shown where to click, until they do`() {
        let cue = show.cue
        var clock = ShowClock(show, began: 100)
        let waits = 100 + show.holds
        #expect(clock.waited(at: waits - 0.1) == nil && cue.shown(waited: clock.waited(at: waits - 0.1)) == 0, "nothing while it plays")
        #expect(cue.shown(waited: clock.waited(at: waits + 0.9)) == 0 && cue.circles(waited: 0.9).isEmpty, "whoever clicks at once never sees it")
        #expect(cue.shown(waited: clock.waited(at: waits + 1.5)) == 1 && cue.shown(waited: clock.waited(at: waits + 300)) == 1, "and it stays")
        #expect(cue.circles(waited: 1.5).count == 1 && cue.circles(waited: 300).count == 2)
        let went = clock.press(at: waits + 2)
        #expect(went && clock.waited(at: waits + 2) == nil, "gone with their click")
        var skips = ShowClock(show, began: 0)
        let skipped = skips.press(at: 12), wait = skips.waited(at: 12 + ShowClock.dark + 1.5) ?? 0
        #expect(skipped && abs(wait - 1.5) < 0.001, "after a skip it counts from there: \(wait)")
    }

    @Test(arguments: screens) @MainActor func `where to click stands in the middle of the ring, clear of its line`(size: CGSize) throws {
        try #require(ShowType.isHere, "asking loads the film's type, whichever test runs first")
        let cue = show.cue, stage = stage(size), ring = show.ink(at: show.holds, on: stage).flatMap(\.points)
        let inside = ring.map { hypot($0.x - stage.gather.x, $0.y - stage.gather.y) }.min() ?? 0
        #expect(ShowType.isHere)
        let font = try #require(NSFont(name: "CalSans-Regular", size: cue.size * stage.unit)), words = (cue.say as NSString).size(withAttributes: [.font: font])
        #expect(cue.far * stage.unit < inside - 20 * stage.unit)
        #expect(hypot(words.width / 2, cue.up * stage.unit + words.height / 2) < inside - 10 * stage.unit)
        #expect(cue.far * stage.unit < cue.up * stage.unit - words.height / 2, "no circle runs through the words")
    }

    @Test @MainActor func `where to click is drawn, and only after a while`() throws {
        func light(_ waited: Double, isCalm: Bool = false) throws -> Int {
            let size = CGSize(width: 1470, height: 956), drawn = try #require(SampleFirstMinute.film(at: show.holds, waited: waited, isCalm: isCalm, on: size)), seen = try #require(drawn.dataProvider?.data as Data?)
            // The pointer of the sample is at 0.4 and 0.42 of the stage.
            return (300..<500).reduce(0) { sum, y in sum + (490..<686).filter { x in (0..<3).allSatisfy { seen[y * drawn.bytesPerRow + x * 4 + $0] > 200 } }.count }
        }
        let before = try light(0.5), after = try light(2.2), calm = try light(2.2, isCalm: true)
        #expect(after > before + 400 && calm > before + 400, "\(before), \(after), \(calm)")
    }

    @Test func `it plays, waits for them, and goes on after their click`() {
        var clock = ShowClock(show, began: 100)
        #expect(clock.time(at: 90) == 0 && clock.time(at: 110) == 10 && clock.part(at: 110) == .plays)
        #expect(clock.time(at: 500) == show.holds && clock.part(at: 500) == .waits && clock.alive(at: 500) == 400)
        let went = clock.press(at: 500)
        #expect(went)
        #expect(clock.part(at: 501) == .goesOn && clock.time(at: 501) == show.holds + 1)
        #expect(clock.part(at: 510) == .isOver)
    }

    @Test func `who has seen enough comes to where it waits, and two quick presses are one`() {
        var clock = ShowClock(show, began: 0)
        let skips = clock.press(at: 12)
        #expect(skips)
        #expect(clock.time(at: 12.1) < 13 && clock.veil(at: 12.12) > 0.4)
        #expect(clock.time(at: 12 + ShowClock.dark) == show.holds && clock.veil(at: 12 + ShowClock.dark) > 0.99)
        let twice = [clock.press(at: 12.2), clock.press(at: 12.5)]
        #expect(twice == [false, false], "the second press of a double click must not click the button")
        let goes = clock.press(at: 13.2)
        #expect(clock.veil(at: 13) == 0 && goes && clock.part(at: 13.3) == .goesOn)
    }

    @Test func `before its pictures come steadily it stands at the first one, and a skip counts already`() {
        var clock = ShowClock(show, began: .infinity)
        #expect(clock.time(at: 900) == 0 && clock.part(at: 900) == .plays && clock.alive(at: 900) == 0)
        var early = clock
        let skips = early.press(at: 900)
        early.begin(at: 901)
        #expect(skips && early.time(at: 902) == show.holds && early.alive(at: 902) == 1)
        clock.begin(at: 901)
        #expect(clock.time(at: 900.5) == 0 && clock.time(at: 903) == 2)
    }

    @Test func `with less motion every line of it still has its picture`() {
        for line in show.words where line.at < show.holds {
            let shown = show.still(at: (line.at + min(line.until, show.holds)) / 2).0
            #expect(line.at <= shown && shown < line.until, "\(line.say) would stand over another picture")
        }
    }

    /// Whoever leaves early has the last card at daybreak, with its bell. The music takes five seconds to fade, and that bell four.
    @Test @MainActor func `a bell never cuts off what fades, and a fade no bell`() {
        let sound = ShowSound { _ in nil }, began = CACurrentMediaTime()
        sound.rest(over: 5)
        sound.ring(.last)
        #expect(abs(sound.heardUntil - began - 5) < 0.5 && sound.isResting)
        sound.ring(0, after: 3)
        #expect(abs(sound.heardUntil - began - 3 - ShowSound.space) < 0.5)
    }

    @Test @MainActor func `when nothing is heard any more the loudspeaker is left alone, and one more bell can come`() async {
        let sound = ShowSound { _ in nil }, began = CACurrentMediaTime()
        func rings(_ seconds: Double) { sound.ring(0, after: seconds - ShowSound.space) }
        func silence() async { while sound.isResting, CACurrentMediaTime() - began < 20 { try? await Task.sleep(for: .seconds(0.05)) } }
        rings(0.1)
        #expect(!sound.isResting, "on the stage it stays awake")
        sound.rest(over: 0.4)
        await silence()
        #expect(CACurrentMediaTime() - began >= 0.4 && !sound.isResting && !sound.isRunning)
        let rang = CACurrentMediaTime()
        rings(0.3)
        #expect(sound.isResting)
        await silence()
        #expect(CACurrentMediaTime() - rang >= 0.3 && !sound.isResting && !sound.isRunning)
    }

    @Test @MainActor func `the three fall from the sky hole into a ring, click tip-on-tip, look at whoever clicks, and lean from the sky hole`() throws {
        let stage = stage(Self.screens[0])
        // The shared motion file for the three cursors.
        let motion = LivingCursorAssets.motion
        #expect(motion.rest.turn == -36 && motion.rest.tilt == 5 && motion.rest.sway == 3 && motion.rest.float.far == 0.03)
        #expect(motion.fly.lean.most == 15 && motion.fly.lean.at == 8 && motion.fly.bend == 0.14 && motion.fly.stretch == 0.07)
        #expect(motion.eyes.quick == 22 && motion.ring.gap == 0.2 && motion.ring.lean == 14 && motion.ring.turn == 24 && motion.ring.sway.far == 0.03)
        #expect(motion.click.far == 0.27)

        // Before t=5, nothing yet.
        #expect(show.trio(at: 4.5, alive: 4.5, on: stage, motion: motion).seen == 0)
        let layers = LivingCursorAssets.layers
        #expect(layers.rim != nil && layers.sky != nil && layers.ground != nil, "painted sky-hole layers must be bundled")

        // Falling out of the torn daylight sky hole and circling, with the 4th free slot.
        let spiralA = show.trio(at: 6.4, alive: 6.4, on: stage, motion: motion)
        let spiralB = show.trio(at: 7.8, alive: 7.8, on: stage, motion: motion)
        #expect(spiralA.cursors.count == 3 && spiralB.cursors.count == 3)
        #expect(spiralA.holeOpen > 0.7 && spiralA.daylight > 0.4)
        #expect(spiralB.freeSlot != nil && (spiralB.freeSlot?.seen ?? 0) > 0.5, "4th free slot opens for the person")
        #expect(spiralA.cursors.allSatisfy { hypot($0.speed.dx, $0.speed.dy) > 20 * stage.unit }, "a picture of one moment knows how fast each goes")
        for id in ["blue", "pink", "orange"] {
            let a = try #require(spiralA.cursors.first { $0.id == id })
            let b = try #require(spiralB.cursors.first { $0.id == id })
            #expect(hypot(a.tip.x - b.tip.x, a.tip.y - b.tip.y) > 25 * stage.unit, "\(id) must fall and circle")
        }

        // Sequential tip-on-tip clicks and the triple click at t=10.0 with wide faces.
        let click10 = show.trio(at: 10.01, alive: 10.01, on: stage, motion: motion)
        #expect(click10.isWhole && click10.spark != nil)
        #expect(click10.cursors.allSatisfy { hypot($0.tip.x - click10.middle.x, $0.tip.y - click10.middle.y) < 35 * stage.unit })
        #expect(click10.cursors.allSatisfy { $0.clickPulse > 0.7 && $0.ringProgress != nil && $0.face == .wide })
        for (time, clicker, target) in [(8.76, "blue", "pink"), (9.38, "pink", "orange"), (15.19, "blue", "pink"), (17.69, "pink", "orange"), (20.19, "orange", "blue")] {
            let hit = show.trio(at: time, alive: time, on: stage, motion: motion)
            let c = try #require(hit.cursors.first { $0.id == clicker })
            let t = try #require(hit.cursors.first { $0.id == target })
            #expect(c.clickPulse > 0.7 && c.face == .wide && t.face == .wide && hit.spark != nil, "\(clicker) clicks \(target) tip-on-tip at \(time)")
            #expect(hypot(c.tip.x - t.tip.x, c.tip.y - t.tip.y) < 55 * stage.unit, "\(clicker) tip meets \(target) tip")
            // Just before, the others look at whoever is about to click.
            let before = show.trio(at: time - 0.4, alive: time - 0.4, on: stage, motion: motion)
            let about = try #require(before.cursors.first { $0.id == clicker })
            #expect(about.lookAt == nil, "\(clicker) looks where it goes")
            for other in before.cursors where other.id != clicker { #expect(other.lookAt == about.tip, "\(other.id) looks at \(clicker) before \(time)") }
        }

        // Reduce Motion: the three stand poised in their ring and the click is a change of light.
        let calmRing = show.trio(at: 10.0, alive: 10.0, on: stage, isCalm: true, motion: motion)
        #expect(calmRing.isCalm && calmRing.cursors.allSatisfy { $0.ringProgress == nil && $0.lookAt == nil } && calmRing.spark != nil)

        // At the top of the light the scene points them down the beam, after the light, and they look at the person's pointer.
        let lightLeft = show.light(at: 23.6, on: stage), lightRight = show.light(at: 26.2, on: stage)
        let lampLeft = show.trio(at: 23.6, alive: 23.6, on: stage, light: lightLeft, motion: motion)
        let lampRight = show.trio(at: 26.2, alive: 26.2, on: stage, light: lightRight, motion: motion)
        #expect(lampLeft.lampFactor > 0.99 && lampLeft.cursors.count == 3)
        for c in lampLeft.cursors + lampRight.cursors {
            #expect((10...170).contains(c.aimDeg), "\(c.id) at sky hole must point down into the stage, got \(c.aimDeg)")
            #expect(c.lookAt == stage.pointer, "\(c.id) looks at whoever clicks next: the person")
        }
        let meanLeft = lampLeft.cursors.map(\.aimDeg).reduce(0, +) / 3, meanRight = lampRight.cursors.map(\.aimDeg).reduce(0, +) / 3
        #expect(meanLeft > meanRight + 10, "they follow the light: left=\(meanLeft), right=\(meanRight)")

        // Canonical blue-left, orange-center-front (largest), pink-right seat order matching `xdive-mark.png`.
        let blue = try #require(lampLeft.cursors.first { $0.id == "blue" })
        let orange = try #require(lampLeft.cursors.first { $0.id == "orange" })
        let pink = try #require(lampLeft.cursors.first { $0.id == "pink" })
        #expect(blue.tip.x < orange.tip.x && orange.tip.x < pink.tip.x, "seat order matches xdive-mark.png: blue < orange < pink")
        #expect(orange.tall > blue.tall && orange.tall > pink.tall && orange.zOrder > blue.zOrder && orange.zOrder > pink.zOrder)

        // Clean non-overlapping lanes during the `to-the-steps` ascent (`t = 21.9..23.5`).
        for time in stride(from: 22.0, through: 23.5, by: 0.1) {
            let rise = show.trio(at: time, alive: time, on: stage, light: show.light(at: time, on: stage), motion: motion)
            let cs = rise.cursors
            for i in cs.indices {
                for j in (i + 1)..<cs.count {
                    let sep = hypot(cs[i].tip.x - cs[j].tip.x, cs[i].tip.y - cs[j].tip.y)
                    #expect(sep > 42 * stage.unit, "\(cs[i].id) and \(cs[j].id) overlap at \(time): \(sep)")
                }
            }
        }
        // Each cursor's `alive` clock stays strictly continuous across the hero -> lamp ascent boundary (no ±1.9s jump or FaceHerd reset).
        var lastAlive: [String: Double] = [:]
        let dt = 1.0 / 120.0
        for step in 0...220 {
            let t = 21.8 + Double(step) * dt
            let trio = show.trio(at: t, alive: t, on: stage, light: show.light(at: t, on: stage), motion: motion)
            for cursor in trio.cursors {
                if let prev = lastAlive[cursor.id] {
                    #expect(abs((cursor.alive - prev) - dt) < 0.001, "\(cursor.id) alive jumped at \(t): \(prev) -> \(cursor.alive)")
                }
                lastAlive[cursor.id] = cursor.alive
            }
        }
    }

    @Test func `one smooth spotlight leads the gaze across the onboarding film and yields to the hall`() throws {
        let stage = stage(Self.screens[0])
        #expect(show.spotlight(at: 0.1, on: stage) == nil)
        let onPointer = try #require(show.spotlight(at: 3.5, on: stage))
        let pointerFrame = try #require(onPointer.frame)
        #expect(onPointer.blur > 0.99 && onPointer.shade > 0.99 && hypot(pointerFrame.midX - stage.pointer.x, pointerFrame.midY - stage.pointer.y) < 1)
        let onHero = try #require(show.spotlight(at: 10.5, on: stage))
        #expect(onHero.frame == nil && onHero.blur > 0.99 && onHero.shade == 0 && onHero.yieldsDaylight < 0.01, "hero ring keeps soft backdrop + daylight shaft without desktop cutout")
        let onClaude = try #require(show.spotlight(at: 16.8, on: stage))
        let claudeLight = show.light(at: 16.8, on: stage), codexLight = show.light(at: 19.3, on: stage)
        #expect(onClaude.frame == nil && onClaude.blur > 0.99 && onClaude.yieldsDaylight > 0.99 && claudeLight.on.x < stage.middle.x && codexLight.on.x > stage.middle.x)
        let onDraw = try #require(show.spotlight(at: 33.0, on: stage))
        #expect(onDraw.frame != nil && onDraw.blur > 0.99 && onDraw.shade > 0.99, "desktop drawing scene opens a real LightOn spotlight on the desktop")
        let onPage = try #require(show.spotlight(at: 38.0, on: stage))
        #expect(onPage.frame == nil && onPage.blur > 0.99 && onPage.shade == 0 && onPage.yieldsDaylight > 0.99, "opaque Friday dinner card stays over soft blurred dark backdrop")
        #expect(show.spotlight(at: 45.2, on: stage) == nil && show.spotlight(at: 60.0, on: stage) == nil, "yields cleanly to hall and waiting ring")

        // 120 Hz sweep across the entire film: neither blur nor cutout shade jumps at any beat boundary.
        var lastBlur = 0.0, lastShade = 0.0
        for step in 0...5520 {
            let t = Double(step) / 120.0
            let spot = show.spotlight(at: t, on: stage)
            let blur = spot?.blur ?? 0, shade = spot?.shade ?? 0
            #expect(abs(blur - lastBlur) < 0.04, "blur jumped at \(t): \(lastBlur) -> \(blur)")
            #expect(abs(shade - lastShade) < 0.04, "shade jumped at \(t): \(lastShade) -> \(shade)")
            (lastBlur, lastShade) = (blur, shade)
        }
    }

    // MARK: The three cursors with a face

    private static let faces = CursorFaces.shared

    /// One cursor alone on a transparent picture whose y goes down, as in the app.
    @MainActor private static func drawn(_ poses: [CursorFaces.Pose], size: CGSize, scale: CGFloat = 2) throws -> CGContext {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let page = try #require(CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        page.translateBy(x: 0, y: size.height * scale)
        page.scaleBy(x: scale, y: -scale)
        for pose in poses { faces.draw(pose, in: page) }
        return page
    }

    /// Red, green, blue and alpha at a point of `drawn`, 0 to 255.
    private static func colour(_ page: CGContext, at point: CGPoint, scale: CGFloat = 2) -> [Int] {
        let row = Int(point.y * scale), column = Int(point.x * scale)
        guard let data = page.data, row >= 0, column >= 0, row < page.height, column < page.width else { return [0, 0, 0, 0] }
        let at = data.assumingMemoryBound(to: UInt8.self).advanced(by: row * page.bytesPerRow + column * 4)
        return (0..<4).map { Int(at[$0]) }
    }

    @Test func `every picture of the three is there, decodes, and is no bigger than a Retina screen needs`() throws {
        #expect(Self.faces.isReady)
        let names = Set(Self.faces.pictures)
        for who in CursorFaces.Who.allCases {
            for mood in CursorFaces.Mood.allCases { #expect(names.contains("\(who.rawValue)-\(mood.rawValue)"), "\(who) \(mood)") }
            for mood in ["open", "wide"] { for part in ["holes", "iris-0", "iris-1"] { #expect(names.contains("\(who.rawValue)-\(mood)-\(part)"), "\(who) \(mood) \(part)") } }
        }
        for name in names {
            let picture = try #require(Self.faces.picture(name), "\(name)")
            #expect(picture.width > 4 && picture.height > 4 && picture.width <= 640 && picture.height <= 640, "\(name): \(picture.width) x \(picture.height)")
        }
        let folder = try #require(Bundle(for: CursorFaces.self).bundleURL.deletingLastPathComponent().appendingPathComponent("xdive_XdiveRoomKit.bundle").path as String?)
        let files = try #require(FileManager.default.subpaths(atPath: folder)).filter {
            ("/" + $0).contains("/faces/") && ($0.hasSuffix(".webp") || $0.hasSuffix(".json"))
        }
        let bytes = try files.map { try FileManager.default.attributesOfItem(atPath: folder + "/" + $0)[.size] as? Int ?? 0 }.reduce(0, +)
        #expect(files.count == 2 && bytes < 1_500_000, "\(files): \(bytes) bytes")
    }

    @Test(arguments: CursorFaces.Who.allCases) @MainActor func `the tip lies exactly where the scene wants it, in every mood`(who: CursorFaces.Who) throws {
        let tip = Self.faces.tip(of: who)
        for mood in CursorFaces.Mood.allCases {
            for (turn, bend, across, along) in [(0.0, 0.0, 1.0, 1.0), (0.84, 0.13, 1.13, 0.83), (-0.84, -0.13, 0.9, 1.07)] {
                var pose = CursorFaces.Pose(who: who, tip: CGPoint(x: 140.3, y: 97.6), tall: 120)
                (pose.turn, pose.bend, pose.across, pose.along) = (turn, bend, across, along)
                (pose.shut, pose.wide, pose.laugh) = (mood == .shut ? 1 : 0, mood == .wide ? 1 : 0, mood == .laugh ? 1 : 0)
                let at = tip.applying(Self.faces.placement(pose))
                #expect(hypot(at.x - pose.tip.x, at.y - pose.tip.y) < 0.5, "\(who) \(mood) at \(turn): \(at)")
            }
            // And the painted tip is there: paint just inside it, none just beyond it.
            var pose = CursorFaces.Pose(who: who, tip: CGPoint(x: 60, y: 60), tall: 120)
            (pose.shut, pose.wide, pose.laugh) = (mood == .shut ? 1 : 0, mood == .wide ? 1 : 0, mood == .laugh ? 1 : 0)
            let page = try Self.drawn([pose], size: CGSize(width: 240, height: 240))
            #expect(Self.colour(page, at: CGPoint(x: 61.5, y: 61.5))[3] > 200, "\(who) \(mood): its tip is painted")
            #expect(Self.colour(page, at: CGPoint(x: 58.5, y: 58.5))[3] < 40, "\(who) \(mood): nothing beyond its tip")
        }
    }

    @Test(arguments: CursorFaces.Who.allCases) func `the eyes stay inside their holes, also at the farthest look`(who: CursorFaces.Who) {
        for mood in [CursorFaces.Mood.open, .wide] {
            for step in 0..<24 {
                let way = Double(step) / 24 * 2 * .pi, gaze = CGVector(dx: 1.6 * cos(way), dy: 1.6 * sin(way))
                for turn in [-Double.pi, -2.1, -0.84, 0, 0.84, 2.1, Double.pi] {
                    let eyes = Self.faces.eyes(of: who, mood, gaze: gaze, turn: turn)
                    #expect(eyes.count == 2)
                    for eye in eyes { #expect(eye.hole.contains(eye.iris), "\(who) \(mood) looking \(step) at \(turn): \(eye.iris) outside \(eye.hole)") }
                }
            }
        }
    }

    @Test @MainActor func `tips point radially inward during orbit and aim along the spotlight beam at the top`() {
        let motion = LivingCursorAssets.motion
        func angleDiffDeg(_ a: Double, _ b: Double) -> Double {
            var d = (a - b).truncatingRemainder(dividingBy: 360)
            if d > 180 { d -= 360 }
            if d < -180 { d += 360 }
            return abs(d)
        }
        // 1. Tip anchor stays pinned at `pose.tip` across the entire first minute and steps at every 360° rotation.
        for size in Self.screens {
            let stage = stage(size), herd = FaceHerd()
            var time = 5.0
            while time < show.holds + 2 {
                let trio = show.trio(at: time, alive: time, on: stage, light: show.light(at: time, on: stage), motion: motion, pointer: stage.pointer)
                for pose in herd.poses(for: trio, motion: motion, isStill: false) + FaceHerd().poses(for: trio, motion: motion, isStill: true) {
                    let tip = Self.faces.tip(of: pose.who).applying(Self.faces.placement(pose))
                    #expect(hypot(tip.x - pose.tip.x, tip.y - pose.tip.y) < 0.5)
                }
                time += 1 / 30
            }
        }

        // 2. Orbit & punch phase (`t = 7.6..13.8`): both still AND live-stepped `FaceHerd` poses aim radially inward at circle center!
        let stage = stage(Self.screens[0])
        let liveHerd = FaceHerd()
        var liveT = 7.0
        let checkTimes = [7.6, 8.2, 9.7, 9.95, 11.2, 12.6, 13.8]
        var nextCheck = 0
        while liveT <= 13.85 {
            let trio = show.trio(at: liveT, alive: liveT, on: stage, light: show.light(at: liveT, on: stage), motion: motion)
            let livePoses = liveHerd.poses(for: trio, motion: motion, isStill: false)
            if nextCheck < checkTimes.count, abs(liveT - checkTimes[nextCheck]) < 0.01 {
                let time = checkTimes[nextCheck]
                nextCheck += 1
                let calmTrio = show.trio(at: time, alive: time, on: stage, light: show.light(at: time, on: stage), isCalm: true, motion: motion)
                for pose in livePoses {
                    let dir = Self.faces.tipDirection(pose)
                    let actualDeg = atan2(dir.dy, dir.dx) * 180 / .pi
                    let wantDeg = atan2(trio.middle.y - pose.tip.y, trio.middle.x - pose.tip.x) * 180 / .pi
                    #expect(angleDiffDeg(actualDeg, wantDeg) < 10.0, "live \(pose.who) at \(time) should aim radially inward: got \(actualDeg)°, want \(wantDeg)°")
                }
                for pose in FaceHerd().poses(for: calmTrio, motion: motion, isStill: true) {
                    let dir = Self.faces.tipDirection(pose)
                    let actualDeg = atan2(dir.dy, dir.dx) * 180 / .pi
                    let wantDeg = atan2(calmTrio.middle.y - pose.tip.y, calmTrio.middle.x - pose.tip.x) * 180 / .pi
                    #expect(angleDiffDeg(actualDeg, wantDeg) < 2.0, "Reduce Motion \(pose.who) at \(time) should aim strictly inward: got \(actualDeg)°, want \(wantDeg)°")
                }
            }
            liveT += 1.0 / 60.0
        }
        #expect(nextCheck == checkTimes.count)

        // 3. Top perch shining the spotlight beam: all 3 cursor tips dynamically aim right along the beam at left, center, and right targets (including `step-eyes-on` switch and above-left targets).
        let sampleStage = self.stage(CGSize(width: 1470, height: 956))
        let perch = CGPoint(x: sampleStage.size.width / 2, y: sampleStage.size.height * 0.056)
        let targets = [
            ("above-left", CGPoint(x: sampleStage.size.width * 0.12, y: 20)),
            ("left", CGPoint(x: sampleStage.size.width * 0.18, y: sampleStage.size.height * 0.48)),
            ("center", CGPoint(x: sampleStage.size.width * 0.50, y: sampleStage.size.height * 0.55)),
            ("right-switch", CGPoint(x: 918, y: 311)),
        ]
        var meanAngles: [String: Double] = [:]
        for (label, target) in targets {
            for isCalm in [false, true] {
                let lamp = Show.TrioNow.atLamp(middle: perch, size: 46 * sampleStage.unit, seen: 1, aimAt: target, alive: 70, unit: sampleStage.unit, isCalm: isCalm, pointer: nil, motion: motion)
                let poses = FaceHerd().poses(for: lamp, motion: motion, isStill: true)
                var sum = 0.0
                for pose in poses {
                    let dir = Self.faces.tipDirection(pose)
                    let actualDeg = atan2(dir.dy, dir.dx) * 180 / .pi
                    let dx = target.x - pose.tip.x
                    let dy = max(target.y - pose.tip.y, max(abs(dx) * 0.268, 1))
                    let wantDeg = atan2(dy, dx) * 180 / .pi
                    let tol = isCalm ? 2.0 : 6.0
                    #expect(angleDiffDeg(actualDeg, wantDeg) < tol, "\(pose.who) at top perch (\(label), calm=\(isCalm)) should aim along beam: got \(actualDeg)°, want \(wantDeg)°")
                    sum += actualDeg
                }
                if !isCalm { meanAngles[label] = sum / Double(poses.count) }
            }
        }
        #expect((meanAngles["above-left"] ?? 0) > 155, "above-left target clamps to 165° (left), never 15° (right): \(meanAngles)")
        #expect((meanAngles["left"] ?? 0) > (meanAngles["center"] ?? 0) + 20, "left target aims markedly further left than center: \(meanAngles)")
        #expect((meanAngles["center"] ?? 0) > (meanAngles["right-switch"] ?? 0) + 20, "right switch target aims markedly further right than center: \(meanAngles)")

        // 4. Continuity sweeps: zero 180° seam jumps during top-perch burst and menu-bar fly-home morph.
        var lastBurst: [String: Double] = [:]
        for step in 0...106 {
            let bf = Double(step) / 120.0
            let lamp = Show.TrioNow.atLamp(middle: perch, size: 46 * sampleStage.unit, seen: 1, aimAt: CGPoint(x: 918, y: 311), alive: 70 + bf, unit: sampleStage.unit, burstSince: bf, motion: motion)
            for c in lamp.cursors {
                if let prev = lastBurst[c.id] { #expect(angleDiffDeg(c.aimDeg, prev) < 25, "burst jump on \(c.id) at \(bf): \(prev) -> \(c.aimDeg)") }
                lastBurst[c.id] = c.aimDeg
            }
        }
        var lastMorph: [String: Double] = [:]
        for step in 0...120 {
            let w = Double(step) / 120.0
            let at = Show.mix(perch, CGPoint(x: sampleStage.size.width - 60, y: 14), w)
            let lamp = Show.TrioNow.atLamp(middle: at, size: Show.mix(46, 20, w) * sampleStage.unit, seen: 1, aimAt: CGPoint(x: 918, y: 311), alive: 70 + w, unit: sampleStage.unit, motion: motion, markBlend: w)
            for c in lamp.cursors {
                if let prev = lastMorph[c.id] { #expect(angleDiffDeg(c.aimDeg, prev) < 15, "fly-home morph jump on \(c.id) at \(w): \(prev) -> \(c.aimDeg)") }
                lastMorph[c.id] = c.aimDeg
            }
        }
    }

    @Test @MainActor func `blue wears its sunglasses, and at the person's press all three laugh`() throws {
        #expect(Self.faces.wears(.blue) && !Self.faces.wears(.orange) && !Self.faces.wears(.pink))
        // Over the white of its eye (below the lens highlight stripe), blue is dark glass. The others show their eyes.
        for who in CursorFaces.Who.allCases {
            let pose = CursorFaces.Pose(who: who, tip: CGPoint(x: 20, y: 20), tall: 200), page = try Self.drawn([pose], size: CGSize(width: 240, height: 260))
            let hole = try #require(Self.faces.eyes(of: who, .open, gaze: .zero).first).hole
            let sampleY = hole.minY + 0.72 * hole.height
            let light = [0.08, 0.14, 0.2].map { share in
                Self.colour(page, at: CGPoint(x: hole.minX + share * hole.width, y: sampleY).applying(Self.faces.placement(pose))).prefix(3).reduce(0, +)
            }.sorted()[1]
            #expect((light < 240) == (who == .blue), "\(who) over the white of its eye: \(light)")
        }
        let stage = stage(Self.screens[0]), motion = LivingCursorAssets.motion
        let waits = show.trio(at: show.holds, alive: show.holds, on: stage, motion: motion)
        let pressed = show.trio(at: show.holds + 0.3, alive: show.holds + 0.3, on: stage, motion: motion)
        let after = show.trio(at: show.holds + 1.6, alive: show.holds + 1.6, on: stage, motion: motion)
        #expect(waits.cursors.count == 3 && !waits.cursors.contains { $0.face == .laugh }, "nobody laughs before the press")
        #expect(pressed.cursors.count == 3 && pressed.cursors.allSatisfy { $0.face == .laugh }, "all three laugh at the press")
        #expect(!after.cursors.contains { $0.face == .laugh })
        #expect(FaceHerd().poses(for: pressed, motion: motion, isStill: true).allSatisfy { $0.laugh == 1 })
        #expect(waits.cursors.allSatisfy { $0.lookAt == stage.pointer }, "while it waits, they look at the one who clicks next")
    }

    @Test @MainActor func `with less motion the three stand still and whole`() throws {
        let stage = stage(Self.screens[0]), motion = LivingCursorAssets.motion, herd = FaceHerd()
        for time in [8.0, 12.0, 30.0, show.holds] {
            let first = herd.poses(for: show.trio(at: time, alive: time, on: stage, isCalm: true, motion: motion), motion: motion, isStill: false)
            let later = herd.poses(for: show.trio(at: time, alive: time + 0.7, on: stage, isCalm: true, motion: motion), motion: motion, isStill: false)
            #expect(first.count == 3 && first == later, "nothing moves at \(time)")
            #expect(first.allSatisfy { $0.gaze == .zero && $0.bend == 0 && $0.across == 1 && $0.along == 1 && $0.shut == 0 && $0.alpha == 1 })
            let picture = try Self.drawn(first, size: stage.size, scale: 1)
            for pose in first { #expect(Self.colour(picture, at: Self.faces.eyes(of: pose.who, .open, gaze: .zero)[0].iris.applying(Self.faces.placement(pose)), scale: 1)[3] == 255, "\(pose.who) has its eyes at \(time)") }
        }
        let silent = ShowSound { _ in nil }
        #expect(!silent.hasLoadedAudio && !silent.isRunning, "ShowSound { _ in nil } must not load bundled click notes or prepare AVAudioEngine")
    }

    @Test func `no retired names or old mark remain in the first minute or orb`() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let retired = [
            "sha" + "rk", "octo" + "pus", "s" + "un", "crea" + "tures?", "ani" + "mals?",
            "ta" + "ils?", "fi" + "ns?", "wi" + "ngs?", "f" + "ur", "joi" + "nts?",
            "par" + "rot", "gold" + "fish", "f" + "ox",
        ]
        let banned = try Regex("(?i)\\b(" + retired.joined(separator: "|") + ")\\b")
        var places: [String] = [
            "Sources/XdiveCore/Show.swift",
            "Sources/XdiveClient/mac-look-app/show.json",
            "Sources/XdiveRoomKit/CursorFaces.swift",
            "Sources/XdiveRoomKit/XDiveOrbView.swift",
            "Sources/XdiveRoomKit/WatchRoomDeckView.swift",
            "Sources/XdiveRoomKit/CursorHandoffOverlay.swift",
            "Sources/XdiveRoomKit/Resources/faces/faces.json",
            "licences/first-minute.txt",
            "Package.swift",
        ]
        let appEntries = (try? FileManager.default.contentsOfDirectory(atPath: app.appendingPathComponent("Sources/XdiveApp").path)) ?? []
        places.append(contentsOf: appEntries.filter { $0.hasPrefix("Show") || $0.hasPrefix("FirstMinuteSample") }.map { "Sources/XdiveApp/\($0)" })
        let cursorEntries = (try? FileManager.default.contentsOfDirectory(atPath: app.appendingPathComponent("Sources/XdiveApp/Resources/living-cursors").path)) ?? []
        places.append(contentsOf: cursorEntries.filter { $0.hasSuffix(".json") }.map { "Sources/XdiveApp/Resources/living-cursors/\($0)" })
        #expect(places.count > 14)
        for place in places {
            let text = try String(contentsOf: app.appendingPathComponent(place), encoding: .utf8)
            #expect(text.firstMatch(of: banned) == nil, "\(place): \(text.firstMatch(of: banned).map { String($0.output[0].substring ?? "") } ?? "")")
        }
        let files = try #require(FileManager.default.subpaths(atPath: app.appendingPathComponent("Sources").path))
        let retiredFile = "crea" + "ture"
        #expect(!files.contains { $0.localizedCaseInsensitiveContains(retiredFile) }, "no retired cursor file remains")

        let orbSource = try String(contentsOf: app.appendingPathComponent("Sources/XdiveRoomKit/XDiveOrbView.swift"), encoding: .utf8)
        for gone in ["XDiveMarkShape", "CursorFaces", "metallicHighlight", "metallicMid", "metallicDeep", "drawSheen"] {
            #expect(!orbSource.contains(gone), "XDiveOrbView must not contain \(gone)")
        }
        for kitFile in ["WatchRoomDeckView.swift", "CursorHandoffOverlay.swift"] {
            let text = try String(contentsOf: app.appendingPathComponent("Sources/XdiveRoomKit/\(kitFile)"), encoding: .utf8)
            #expect(!text.contains("XDiveMarkShape"), "\(kitFile) must not reference XDiveMarkShape")
        }
    }

    @Test func `zero old two-arrowhead X shader geometry remains in onboarding`() throws {
        let metalURL = try #require(Bundle.xdiveApp.url(forResource: "ShowLight", withExtension: "metal"))
        let source = try String(contentsOf: metalURL, encoding: .utf8)
        for banned in ["chevron(", "upperAt", "lowerAt", "inHalf("] {
            #expect(!source.contains(banned), "old 2-arrowhead X code \(banned) must not remain in ShowLight.metal")
        }
    }

    @Test func `the wallpaper is read only where macOS does not ask`() {
        let home = "/home-of-somebody"
        for free in ["/System/Library/Desktop Pictures/Sonoma.heic", home + "/Pictures/sea.jpg"] { #expect(ShowDesktop.mayRead(URL(fileURLWithPath: free), home: home), "\(free)") }
        for asked in ["/Desktop/sea.jpg", "/Documents/a/sea.png", "/Downloads/sea.png", "/Library/Mobile Documents/x/sea.png", "/Library/Containers/app/Data/sea.png", "/Pictures/Photos Library.photoslibrary/originals/1.heic"] {
            #expect(!ShowDesktop.mayRead(URL(fileURLWithPath: home + asked), home: home), "\(asked)")
        }
        #expect(!ShowDesktop.mayRead(URL(fileURLWithPath: "/Volumes/Disk/sea.jpg"), home: home))
    }
}
