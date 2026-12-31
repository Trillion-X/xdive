import ApplicationServices
import CoreVideo
import Foundation
import ScreenLookMacChrome
import Testing
@testable import XdiveClient
@testable import XdiveCore

/// What an AI covers on your screen, in the pictures that friends get of it. Their pixels are looked at, while the thing under the cover
/// moves, hides, falls silent and goes.
@Suite struct CoveredForFriendsTests {
    /// The whole screen, the screen with one app on it and nothing else, or one window.
    enum Share: CaseIterable { case screen, oneApp, window }

    /// A screen with a window, and a thing in it that is told from everything else by its light. A friend watches. The time is the
    /// computer's own.
    final class Watched: @unchecked Sendable {
        struct Scene {
            var window = SecureFieldMask.Window(id: 7, pid: 42, rect: CGRect(x: 140, y: 80, width: 200, height: 120))
            /// Where the thing is in its window, and what its app says of it when that isn't where it is.
            var thing = CGRect(x: 30, y: 40, width: 40, height: 16), says: SecureFieldMask.Field.Now?
            /// Another app's window in front of it.
            var front: SecureFieldMask.Window?
            /// The friend holds on to every picture, until there is no room for another black one.
            var isHeld = false
            var place: CGRect { thing.offsetBy(dx: window.rect.minX, dy: window.rect.minY) }
        }
        static let secret: UInt8 = 120, paper: UInt8 = 200, other: UInt8 = 180
        let mask = SecureFieldMask(), share: Share, format: OSType, area: DisplayGeometry, pixels: (Int, Int)
        /// How long a mark holds on to what it covers.
        var cover: SecureFieldMask.Cover?
        /// False: macOS gives no newer picture.
        var givesNewer = true
        private let lock = NSLock(), queue = DispatchQueue(label: "test.watched")
        private var scene = Scene(), got: [[[UInt8]]] = [], held: [CVPixelBuffer] = []

        init(_ share: Share, _ format: OSType = SafePicturesTests.nv12, area: DisplayGeometry? = nil) {
            (self.share, self.format) = (share, format)
            self.area = area ?? DisplayGeometry(id: 1, x: 100, y: 50, widthPt: 320, heightPt: 200, scale: 1)
            pixels = share == .window ? (200, 120) : (320, 200)
            mask.trusted = { true }
            mask.focused = { _ in .none }
            mask.inFocus = { nil }
            mask.isRunning = { _ in true }
            mask.scan = { _ in .init(fields: []) }
            mask.scanAll = mask.scan
            mask.windows = { [weak self] in self?.now { [$0.front, $0.window].compactMap(\.self) } ?? [] }
            mask.window = { [weak self] id in self?.mask.windows().first { $0.id == id } }
        }

        lazy var safe: SafePictures = {
            let safe = SafePictures(share == .window ? .window(7, of: 42) : .display(1), queue: queue, mask: mask,
                                    isLeftOut: { [share] in share == .oneApp && $0.pid != 42 }, windows: { _ in [] },
                                    frame: { [weak self] _ in self?.now(\.window.rect) }, display: { [area] _ in area },
                                    onPicture: { [weak self] picture, _ in self?.gets(picture) })
            safe.gate.moment = { .init(front: 42, isSecret: false) }
            safe.gate.getNewer = { [weak self] isOver in
                DispatchQueue.global(qos: .userInitiated).async {
                    if self?.givesNewer == true { self?.film() }
                    isOver()
                }
            }
            return safe
        }()

        private func now<T>(_ what: (Scene) -> T) -> T { lock.withLock { what(scene) } }
        func change(_ how: (inout Scene) -> Void) { lock.withLock { how(&scene) } }

        /// The thing, as a mark finds it.
        var spot: MarkSpot {
            MarkSpot(rect: now(\.place), look: { [weak self] in self?.now { $0.front?.rect.intersects($0.place) == true ? .hidden : .at($0.place) } ?? .gone },
                     now: { [weak self] in self?.now { $0.says ?? .here($0.place, isSecure: false) } ?? .gone }, app: 42)
        }

        /// macOS takes a picture of how it looks at this moment.
        func film() {
            lock.lock()
            let picture = SafePicturesTests.picture(format, pixels.0, pixels.1), at = ProcessInfo.processInfo.systemUptime
            let corner = share == .window ? scene.window.rect.origin : CGPoint(x: area.x, y: area.y)
            let scale = share == .window ? CGSize(width: 1, height: 1) : CGSize(width: Double(pixels.0) / area.widthPt, height: Double(pixels.1) / area.heightPt)
            draw(scene.place, Self.secret, on: picture, corner, scale)
            if share == .screen, let front = scene.front { draw(front.rect, Self.other, on: picture, corner, scale) }
            lock.unlock()
            safe.take(SafePicturesTests.sample(picture, at: at))
        }

        private func draw(_ rect: CGRect, _ light: UInt8, on picture: CVPixelBuffer, _ corner: CGPoint, _ scale: CGSize) {
            let its = rect.offsetBy(dx: -corner.x, dy: -corner.y).applying(CGAffineTransform(scaleX: scale.width, y: scale.height))
                .integral.intersection(CGRect(x: 0, y: 0, width: pixels.0, height: pixels.1))
            guard !its.isEmpty else { return }
            CVPixelBufferLockBaseAddress(picture, [])
            defer { CVPixelBufferUnlockBaseAddress(picture, []) }
            let from = CVPixelBufferGetBaseAddressOfPlane(picture, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(picture, 0), bytes = CVPixelBufferIsPlanar(picture) ? 1 : 4
            for y in Int(its.minY)..<Int(its.maxY) { memset(from + y * row + Int(its.minX) * bytes, Int32(light), Int(its.width) * bytes) }
        }

        /// Films it for so long, about as often as a screen shows something new.
        func film(for seconds: Double, _ change: @escaping (inout Scene, Double) -> Void = { _, _ in }) async {
            let began = ProcessInfo.processInfo.systemUptime
            while true {
                let t = ProcessInfo.processInfo.systemUptime - began
                guard t < seconds else { return }
                self.change { change(&$0, t) }
                film()
                try? await Task.sleep(for: .milliseconds(8))
            }
        }

        /// Covers it like a mark, and comes back once that says how it went.
        func hide(_ spots: [MarkSpot]? = nil, within limit: Double = 20) async -> Bool {
            let field = SecureFieldMask.Field(covering: spots ?? [spot], room: 2)
            return await withCheckedContinuation { done in cover = mask.cover(field, within: limit) { done.resume(returning: $0) } }
        }

        private func gets(_ picture: CVPixelBuffer) {
            let light = SafePicturesTests.light(picture)
            lock.withLock {
                got.append(light)
                held = scene.isHeld ? held + [picture] : []
            }
        }

        /// The pictures a friend got so far: the light of each pixel.
        var pictures: [[[UInt8]]] { lock.withLock { got } }
        var holds: Int { lock.withLock { held.count } }
        func letGo() { lock.withLock { held = [] } }
        /// Whether anything of the thing can be seen in a picture.
        static func isIn(_ light: [[UInt8]]) -> Bool { light.contains { $0.contains(secret) } }
        /// Whether the friend sees it right now.
        var isSeen: Bool { pictures.last.map(Self.isIn) ?? false }

        /// Waits until this is so. On a busy Mac everything takes longer.
        func waits(for what: () -> Bool) async -> Bool {
            for _ in 0..<2000 {
                if what() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return false
        }

        /// The friend sees the thing before anybody covers it.
        func begins() async { film(); #expect(await waits { isSeen }) }

        /// Exactly this is black in the newest picture, in its pixels.
        func isBlack(_ black: CGRect) -> Bool {
            guard let light = pictures.last else { return false }
            let dark: UInt8 = format == SafePicturesTests.nv12 ? 16 : 0
            return light.indices.allSatisfy { y in light[y].indices.allSatisfy { x in (light[y][x] == dark) == black.contains(CGPoint(x: x, y: y)) } }
        }
    }

    // MARK: Before the AI hears that it is covered

    @Test(arguments: Share.allCases, [SafePicturesTests.nv12, SafePicturesTests.bgra])
    func nobodySeesItOnceTheAIHearsThatItIsCovered(_ share: Share, _ format: OSType) async {
        let screen = Watched(share, format)
        await screen.begins()
        #expect(await screen.hide())
        #expect(!screen.isSeen, "the picture the friend has at that very moment")
        let black = share == .window ? CGRect(x: 25, y: 35, width: 50, height: 26) : CGRect(x: 65, y: 65, width: 50, height: 26)
        #expect(await screen.waits { screen.isBlack(black) }, "and everything else can be seen")
        screen.cover = nil
        #expect(await screen.waits { screen.isSeen }, "taken off, it is there again, though nothing on the screen changed")
        #expect(screen.isBlack(.null))
    }

    @Test(arguments: Share.allCases) func whatWasCoveredBeforeTheShareBeganIsInNoPicture(_ share: Share) async {
        let screen = Watched(share)
        #expect(await screen.hide(), "nobody watches yet")
        await screen.film(for: 0.3)
        #expect(await screen.waits { !screen.pictures.isEmpty })
        #expect(!screen.pictures.contains(where: Watched.isIn))
    }

    /// macOS gives no newer picture, and nobody can say where the thing was in the one the friend has.
    @Test func whoeverMayStillSeeItIsNotForgotten() async {
        let screen = Watched(.screen)
        await screen.begins()
        screen.givesNewer = false
        #expect(await !screen.hide(within: 0.4))
    }

    /// There is no room for a picture with more black in it, so the friend keeps the one from before.
    @Test func whatCouldNotBeMadeBlackIsNotSaidToBe() async {
        let screen = Watched(.screen)
        await screen.begins()
        #expect(await screen.hide([MarkSpot(rect: CGRect(x: 300, y: 60, width: 40, height: 16))]))
        let other = screen.cover
        screen.change { $0.isHeld = true }
        #expect(await screen.waits { screen.film(); return screen.holds == 12 })
        #expect(await !screen.hide(within: 0.4))
        #expect(screen.isSeen)
        screen.change { $0.isHeld = false }
        screen.letGo()
        screen.film()
        #expect(await screen.waits { !screen.isSeen }, "there is room again")
        withExtendedLifetime(other) {}
    }

    /// No picture of the screen may come to an AI for minutes, and people don't see those.
    @Test func nobodyWaitsForThePictureOfAnAI() async {
        let screen = Watched(.screen), queue = DispatchQueue(label: "test.watched.ai")
        let gate = PictureGate(queue: queue, mask: screen.mask, ask: { _, _, _ in .init(found: .mask([])) }, fields: { _ in nil })
        queue.suspend()
        #expect(await screen.hide())
        queue.resume()
        withExtendedLifetime(gate) {}
    }

    // MARK: Wherever it goes

    /// Its window is dragged across the screen while the page in it scrolls to and fro.
    @Test(arguments: Share.allCases) func itStaysBlackWhereverItGoes(_ share: Share) async {
        let screen = Watched(share)
        await screen.begins()
        #expect(await screen.hide())
        let before = screen.pictures.count
        await screen.film(for: 1.5) { scene, t in
            scene.window.rect.origin.x = 140 + 60 * sin(t * 5)
            scene.thing.origin.y = 40 + 30 * sin(t * 11)
        }
        #expect(await screen.waits { screen.pictures.count > before + 3 }, "the video goes on")
        #expect(!screen.pictures.dropFirst(before).contains(where: Watched.isIn))
        // It rests again.
        screen.change { ($0.window.rect.origin.x, $0.thing.origin.y) = (120, 60) }
        await screen.film(for: 0.5)
        let black = share == .window ? CGRect(x: 25, y: 55, width: 50, height: 26) : CGRect(x: 45, y: 85, width: 50, height: 26)
        #expect(await screen.waits { screen.isBlack(black) })
    }

    /// Another app's window comes over it. That one can be seen, and what it leaves behind when it goes can't.
    @Test(arguments: [Share.screen, .oneApp]) func behindAnotherWindowItIsNotBlackAndThenItIsAgain(_ share: Share) async {
        let screen = Watched(share)
        await screen.begins()
        #expect(await screen.hide())
        let before = screen.pictures.count, front = SecureFieldMask.Window(id: 8, pid: 43, rect: CGRect(x: 120, y: 60, width: 260, height: 170))
        screen.change { $0.front = front }
        await screen.film(for: 0.6)
        if share == .screen {
            #expect(await screen.waits { screen.film(); return screen.isBlack(.null) }, "the window in front hides it from everybody")
        } else {
            #expect(await screen.waits { screen.isBlack(CGRect(x: 65, y: 65, width: 50, height: 26)) }, "that window is not in the picture, so the thing would be")
        }
        screen.change { $0.front = nil }
        await screen.film(for: 0.6)
        #expect(await screen.waits { screen.isBlack(CGRect(x: 65, y: 65, width: 50, height: 26)) })
        #expect(!screen.pictures.dropFirst(before).contains(where: Watched.isIn))
    }

    /// An app that is busy says nothing, and goes on showing the thing somewhere in its window.
    @Test func whileItsAppSaysNothingTheWholeWindowIsBlack() async {
        let screen = Watched(.screen)
        await screen.begins()
        #expect(await screen.hide())
        await screen.film(for: 0.2)
        let before = screen.pictures.count
        screen.change { $0.says = .silent }
        await screen.film(for: 1.5) { scene, t in scene.thing.origin.x = 30 + 20 * t }
        #expect(await screen.waits { screen.isBlack(CGRect(x: 37, y: 27, width: 206, height: 126)) }, "its window, and three points more")
        #expect(!screen.pictures.dropFirst(before).contains(where: Watched.isIn))
    }

    /// A page builds the thing anew, and the one that was covered is gone. What stands there looks the same.
    @Test func whatStandsThereStaysBlackAsLongAsTheMarkIsThere() async {
        let screen = Watched(.screen)
        await screen.begins()
        #expect(await screen.hide())
        screen.change { $0.says = .gone }
        await screen.film(for: 0.5)
        #expect(await screen.waits { screen.isBlack(CGRect(x: 65, y: 65, width: 50, height: 26)) })
        #expect(!screen.isSeen)
    }

    /// A place in the picture that nothing stands at.
    @Test(arguments: Share.allCases) func whatLiesOnNoThingIsBlackWhereItLies(_ share: Share) async {
        let screen = Watched(share)
        await screen.begins()
        #expect(await screen.hide([MarkSpot(rect: CGRect(x: 170, y: 120, width: 40, height: 16))]))
        #expect(!screen.isSeen)
    }

    /// Another app's window lies over the one that is shared, and something in that one is covered.
    @Test(arguments: [Share.oneApp, .window]) func whatIsNotInThePictureLeavesNothingBlackInIt(_ share: Share) async {
        let screen = Watched(share), place = CGRect(x: 200, y: 100, width: 60, height: 20)
        await screen.begins()
        screen.change { $0.front = .init(id: 8, pid: 43, rect: CGRect(x: 160, y: 90, width: 120, height: 60)) }
        #expect(await screen.hide([MarkSpot(rect: place, look: { .at(place) }, now: { .here(place, isSecure: false) }, app: 43)]))
        #expect(await screen.waits { screen.film(); return screen.isBlack(.null) })
        #expect(screen.isSeen, "what nobody covered")
    }

    // MARK: A mark, from what the AI asks to what the friend sees

    private struct Answer { var ok: Bool, why: String?, isSeen: Bool }

    /// An AI asks for a cover over the thing. What it hears, and whether the friend saw the thing at that moment.
    @MainActor private func ask(_ session: ClientSession, _ screen: Watched) async throws -> Answer {
        var answer: Answer?
        session.connection.sentTap = { sent in
            guard sent.type == EventType.commandResults, let its = sent.data["results"]?.array?.first?["observed"]?["marks"]?.array?.first else { return }
            answer = Answer(ok: its["ok"]?.bool == true, why: its["why"]?.string, isSeen: screen.isSeen)
        }
        let area = screen.area, place = CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.1)
        let mapping = Mapping(shotW: 1000, shotH: 1000, display: area)
        session.latest = mapping
        let spot = MarkSpotWire(x: place.minX * 1000, y: place.minY * 1000, w: place.width * 1000, h: place.height * 1000)
        session.showMarks(MarkShow(cmd_id: UUID().uuidString, by: "chat-Juno", marks: [MarkWire(id: "m1", kind: .cover, at: [spot], says: "Covered it")]))
        #expect(await screen.waits { answer != nil })
        return try #require(answer)
    }

    @MainActor private func session(_ overlay: OverlayController?, _ screen: Watched) -> ClientSession {
        var config = SessionConfig()
        (config.mode, config.inputTap) = (.guide, false)
        let session = ClientSession(config: config, overlay: overlay)
        session.mask = screen.mask
        session.drawLookup = { _, _, _ in (nil, []) }
        return session
    }

    /// The thing at the same place of the real screen, where the test runs.
    private func onThisScreen() -> Watched {
        let area = Displays.main, screen = Watched(.screen, area: area)
        screen.change {
            $0.window.rect = CGRect(x: area.x, y: area.y, width: area.widthPt, height: area.heightPt)
            $0.thing = CGRect(x: 0.4 * area.widthPt, y: 0.4 * area.heightPt, width: 0.2 * area.widthPt, height: 0.1 * area.heightPt)
        }
        return screen
    }

    @MainActor @Test func anAIHearsThatItIsCoveredOnceNoFriendSeesIt() async throws {
        let screen = onThisScreen(), overlay = OverlayController(), session = session(overlay, screen)
        await screen.begins()
        let answer = try await ask(session, screen)
        #expect(answer.ok && !answer.isSeen)
        #expect(overlay.marks.shown.map(\.kind) == [.cover])
        overlay.marks.clearAll()
        var now = BuddyModel.now
        #expect(await screen.waits { now += 1; overlay.marks.step(now: now); return screen.isSeen }, "taken off, the friend sees it again")
    }

    @MainActor @Test func anAIHearsThatSomebodyCouldStillSeeIt() async throws {
        let screen = onThisScreen(), overlay = OverlayController(), session = session(overlay, screen), somebody = NSObject()
        screen.mask.news(for: somebody) { _ in }  // a share that never says that it is black
        let answer = try await ask(session, screen)
        #expect(!answer.ok && answer.why == "seen")
        #expect(overlay.marks.shown.isEmpty)
        screen.film()
        #expect(await screen.waits { screen.isSeen }, "and nothing stays black that nobody was told of")
    }

    @MainActor @Test func whereNothingIsDrawnNothingIsSaidToBeCovered() async throws {
        let answer = try await ask(session(nil, Watched(.screen)), Watched(.screen))
        #expect(!answer.ok && answer.why == "seen")
    }

    // MARK: What of a thing is meant

    @Test func allThatMayBeMeantIsHidden() {
        func look(isWhole: Bool) -> MarkThingLook {
            MarkThingLook(node: AXNode(AXUIElementCreateSystemWide()), share: CGRect(x: 0, y: 0, width: 1, height: 0.5), isWhole: isWhole,
                          size: CGSize(width: 100, height: 40), sight: MarkSight(displays: []))
        }
        let place = CGRect(x: 10, y: 20, width: 100, height: 40), larger = CGRect(x: 10, y: 20, width: 100, height: 60)
        #expect(look(isWhole: false).part(of: place) == CGRect(x: 10, y: 20, width: 100, height: 20), "these words of it")
        #expect(look(isWhole: false).part(of: larger) == larger, "in a text that runs differently by now they may be anywhere")
        #expect(look(isWhole: true).part(of: place) == place, "only its upper half was in sight")
    }
}
