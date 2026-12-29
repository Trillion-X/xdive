import AppKit
import Metal
import QuartzCore
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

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

    @Test func `the wallpaper is read only where macOS does not ask`() {
        let home = "/home-of-somebody"
        for free in ["/System/Library/Desktop Pictures/Sonoma.heic", home + "/Pictures/sea.jpg"] { #expect(ShowDesktop.mayRead(URL(fileURLWithPath: free), home: home), "\(free)") }
        for asked in ["/Desktop/sea.jpg", "/Documents/a/sea.png", "/Downloads/sea.png", "/Library/Mobile Documents/x/sea.png", "/Library/Containers/app/Data/sea.png", "/Pictures/Photos Library.photoslibrary/originals/1.heic"] {
            #expect(!ShowDesktop.mayRead(URL(fileURLWithPath: home + asked), home: home), "\(asked)")
        }
        #expect(!ShowDesktop.mayRead(URL(fileURLWithPath: "/Volumes/Disk/sea.jpg"), home: home))
    }
}
