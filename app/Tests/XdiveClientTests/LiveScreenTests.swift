import CoreVideo
import Foundation
import ShareLiveData
import Testing
@testable import XdiveClient
@testable import XdiveCore

/// The screen in memory that the service on this computer looks at: what goes up, when, and what never does.
@Suite struct LiveScreenTests {
    /// Keeps what is put on it. Every picture counts as a new look unless `isStill`.
    final class Board: PictureBoard, @unchecked Sendable {
        let width: Int, height: Int
        var number: UInt64
        var isStill = false
        var puts: [(changed: [[Int32]]?, cover: [[Int32]], note: LivePictureNote)] = []
        var trueAt: UInt64 = 0
        /// The look after which any area changed last.
        var changes: UInt64 = 0
        var gone: () -> Void = {}
        init(_ width: Int, _ height: Int, _ after: UInt64) { (self.width, self.height, number) = (width, height, after) }
        deinit { gone() }

        func put(_ picture: CVPixelBuffer, changed: [LiveArea]?, cover: [LiveArea], note: LivePictureNote, noteIsNews: Bool) -> UInt64? {
            puts.append((changed.map(numbers), numbers(cover), note))
            if !isStill || noteIsNews || puts.count == 1 { number += 1 }
            return number
        }
        func stillTrue(at nanoseconds: UInt64) { trueAt = nanoseconds }
        func changed(after number: UInt64, in area: LiveArea) -> Bool { changes > number }
        func handOver(to socket: Int32, with line: String) -> Bool { Darwin.send(socket, line + "\n", line.utf8.count + 1, 0) > 0 }
    }

    /// Whoever looks, and every board they were given.
    final class Viewer: @unchecked Sendable {
        var boards: [Board] = []
        var wiped = 0
        var isThere = true
        lazy var screen = LiveScreen(after: 0) { [weak self] w, h, after in
            let board = Board(w, h, after)
            board.gone = { self?.wiped += 1 }
            return board
        }
        init() { look() }
        func look() {
            screen.isFor { [weak self] board in
                self?.boards.append(board as! Board)
                return self?.isThere ?? false
            }
        }
        /// Forgets the boards, so one that is taken away is really gone.
        func forget() { boards = [] }
        var board: Board { boards.last! }
    }

    static let area = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 320, heightPt: 200, scale: 2)
    static func picture(_ width: Int = 640, _ height: Int = 400) -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &made)
        return made!
    }
    static func numbers(_ areas: [LiveArea]) -> [[Int32]] { areas.map { [$0.x, $0.y, $0.w, $0.h] } }

    /// Pictures on their way to a screen. `verdict` is what the question about passwords answers.
    final class Road: @unchecked Sendable {
        let viewer = Viewer()
        let queue = DispatchQueue(label: "test.capture"), beside = DispatchQueue(label: "test.beside")
        var verdict = SecureFieldMask.Verdict.mask([])
        var windows: [LivePictures.Window]?
        var moment = LivePictures.Moment(front: 1, isSecret: false)
        var asked = 0, now = 100.0
        lazy var pictures: LivePictures = {
            // What waits for a safe picture goes on asking after the test ended.
            let p = LivePictures(viewer.screen, queue: queue, ask: { [weak self] _ in
                self?.asked += 1
                return .init(verdict: self?.verdict ?? .hold(.focusedUnknown), windows: self?.windows)
            }, fields: { if case .mask(let fields) = $0 { fields } else { nil } })
            p.beside = beside
            p.now = { [weak self] in self?.now ?? 0 }
            p.moment = { [weak self] in self?.moment ?? .init(front: nil, isSecret: false) }
            return p
        }()

        func take(changed: [LiveArea]? = [], at: UInt64 = 1, _ picture: CVPixelBuffer = LiveScreenTests.picture(), of area: DisplayGeometry = LiveScreenTests.area) {
            queue.sync { pictures.take(.init(pixels: picture, area: area, shownAt: at, changed: changed)) }
        }
        /// Until every question so far is answered.
        func settle() {
            for _ in 0..<3 { beside.sync {}; queue.sync {} }
        }
        func tick() { queue.sync { pictures.tick() } }
        var board: Board { viewer.board }
    }

    // MARK: What goes up

    @Test func nothingIsSeenBeforeItIsKnownWhatToHideAndThatIsBlack() {
        let road = Road()
        road.verdict = .mask([CGRect(x: 10, y: 20, width: 30, height: 10)])
        road.beside.suspend()
        road.take(at: 7)
        #expect(road.viewer.boards.isEmpty)
        road.beside.resume()
        road.settle()
        // Two pixels for each point, and a little more than the field on every side.
        #expect(road.board.puts.map(\.cover) == [[[14, 34, 72, 32]]])
        #expect(road.board.puts[0].changed == nil && road.board.puts[0].note.shown_at == 7)
        #expect(road.viewer.screen.mapping(of: 1)?.shotW == 640)
    }

    @Test func whileItCannotBeKnownTheLastSafePictureStays() {
        let road = Road()
        road.take()
        road.settle()
        road.verdict = .hold(.focusedUnknown)
        road.now += 1
        road.take(changed: [LiveArea(x: 0, y: 0, w: 8, h: 8)], at: 2)
        road.settle()
        #expect(road.board.puts.count == 1 && road.viewer.screen.isShown)
        // Known again: the newest goes up, with what changed in all that waited.
        road.verdict = .mask([])
        road.now += 1
        road.take(changed: [LiveArea(x: 64, y: 0, w: 8, h: 8)], at: 3)
        road.settle()
        #expect(road.board.puts.count == 2 && road.board.puts[1].note.shown_at == 3)
    }

    @Test func oneAnswerServesForAMomentAndWhatChangedMeanwhileIsKept() {
        let road = Road()
        road.take()
        road.settle()
        #expect(road.asked == 1)
        road.now += 0.05
        for x in 0..<3 { road.take(changed: [LiveArea(x: Int32(x) * 64, y: 0, w: 8, h: 8)]) }
        #expect(road.asked == 1 && road.board.puts.count == 4)
        // The answer is old: the next is asked for beside the pictures, and what comes meanwhile is put together.
        road.now += 0.1
        road.beside.suspend()
        for x in 0..<3 { road.take(changed: [LiveArea(x: Int32(x) * 64, y: 64, w: 8, h: 8)], at: UInt64(x)) }
        road.beside.resume()
        road.settle()
        #expect(road.asked == 2 && road.board.puts.count == 6)
        #expect(road.board.puts[4].changed == [[0, 64, 8, 8]])
        #expect(road.board.puts[5].changed == [[64, 64, 8, 8], [128, 64, 8, 8]])
    }

    @Test func theNextAnswerIsAskedForBeforeTheLastOneIsOldSoNoPictureWaits() {
        let road = Road()
        road.take()
        road.settle()
        road.now += 0.08
        road.beside.suspend()
        for _ in 0..<2 { road.take() }
        #expect(road.board.puts.count == 3, "shown with the answer there is")
        road.beside.resume()
        road.settle()
        road.now += 0.05
        road.take()
        #expect(road.asked == 2 && road.board.puts.count == 4, "the old answer is too old by now, and the new one is there")
        // The next answer says that nothing may be shown: from there on nothing is.
        road.verdict = .hold(.focusedUnknown)
        road.now += 0.03
        road.take()
        road.settle()
        road.now += 0.01
        road.take(changed: [LiveArea(x: 0, y: 0, w: 8, h: 8)], at: 9)
        road.settle()
        #expect(road.asked == 3 && road.board.puts.count == 5)
        road.verdict = .mask([])
        road.now += 0.2
        road.take()
        road.settle()
        #expect(road.board.puts.count == 6 && road.board.puts[5].changed == [[0, 0, 8, 8]], "and what changed meanwhile is not lost")
    }

    @Test func anotherAppInFrontOrASecretMakesTheAnswerVoid() {
        let road = Road()
        road.take()
        road.settle()
        road.moment.front = 2
        road.take()
        road.settle()
        #expect(road.asked == 2)
        road.moment.isSecret = true
        for _ in 0..<2 {
            road.now += 0.05
            road.take()
            road.settle()
        }
        #expect(road.asked == 4, "while a secret is typed every picture has its own answer")
    }

    @Test func everythingIsComparedOnceASecondAndOnceItIsQuiet() {
        let road = Road()
        let somewhere = [LiveArea(x: 0, y: 0, w: 8, h: 8)]
        road.take()
        road.settle()
        road.now += 0.05
        road.take(changed: somewhere)
        #expect(road.board.puts.map { $0.changed == nil } == [true, false], "macOS says where it changed")
        road.tick()
        #expect(road.board.puts.count == 2)
        road.now += 0.2
        road.tick()
        road.tick()
        #expect(road.board.puts.map { $0.changed == nil } == [true, false, true], "and misses some, so all is compared at rest, once")
        road.now += 1
        road.take(changed: somewhere)
        road.settle()
        #expect(road.board.puts.last?.changed == nil)
    }

    @Test func aPictureThatCannotBeUsedMakesTheNextOneCountEverywhere() {
        let road = Road()
        road.take()
        road.settle()
        road.now += 0.05
        road.queue.sync { road.pictures.lose() }
        road.take(changed: [LiveArea(x: 0, y: 0, w: 8, h: 8)])
        #expect(road.board.puts.last?.changed == nil && road.board.puts.last?.note.missed == 1)
    }

    @Test func outsideTheSharedAppEverythingIsBlack() {
        let road = Road()
        road.windows = [(x: 100, y: 50, w: 100, h: 100)]
        road.take()
        road.settle()
        let cover = road.board.puts[0].cover
        let black: Int32 = cover.map { $0[2] * $0[3] }.reduce(0, +)
        #expect(black == 640 * 400 - 200 * 200, "all but the window, and nothing twice")
        func isOutside(_ r: [Int32]) -> Bool { r[0] + r[2] <= 200 || r[0] >= 400 || r[1] + r[3] <= 100 || r[1] >= 300 }
        #expect(cover.allSatisfy(isOutside))
        // Its window went elsewhere: there is nothing to show, and what was there stays.
        road.windows = []
        road.now += 1
        road.take()
        road.settle()
        #expect(road.board.puts.count == 1)
    }

    // MARK: Who looks

    @Test func numbersGoOnWhenTheSharedPlaceChangesItsSize() {
        let road = Road()
        for _ in 0..<3 { road.take(); road.settle() }
        #expect(road.board.number == 3)
        road.viewer.forget()
        let small = DisplayGeometry(id: 1, x: 40, y: 10, widthPt: 100, heightPt: 100, scale: 2)
        road.now += 1
        road.take(Self.picture(200, 200), of: small)
        road.settle()
        #expect(road.viewer.wiped == 1 && road.board.number == 4)
        let screen = road.viewer.screen
        #expect(screen.mapping(of: 3)?.display == Self.area && screen.mapping(of: 4)?.display == small)
        #expect(screen.mapping(of: 5) == nil, "a look that never was")
    }

    @Test func whoMayNoLongerLookSeesNothingAtOnce() {
        let road = Road()
        road.take()
        road.settle()
        road.viewer.forget()
        road.viewer.screen.isFor(nil)
        #expect(road.viewer.wiped == 1 && !road.viewer.screen.isShown)
        road.now += 1
        road.take()
        road.settle()
        #expect(road.viewer.boards.isEmpty)
        // Somebody may look again, and sees it though nothing on the screen changes.
        road.viewer.look()
        road.now += 1
        road.tick()
        #expect(road.viewer.screen.isShown && road.board.number == 2)
        // The service went away while it was handed over.
        road.viewer.forget()
        road.queue.sync { road.pictures.rest() }
        road.viewer.isThere = false
        road.now += 1
        road.take()
        road.settle()
        #expect(!road.viewer.screen.isShown)
    }

    @Test func aCaptureThatEndedTakesOnlyItsOwnPicturesAway() {
        let viewer = Viewer(), old = NSObject(), new = NSObject()
        let show = { viewer.screen.show(Self.picture(), of: Self.area, changed: nil, cover: [], shownAt: 1, missed: 0, for: $0) }
        #expect(show(old) == 1)
        #expect(show(new) == 2 && viewer.boards.count == 2, "never on the board of the one before")
        viewer.screen.rest(for: old)
        #expect(viewer.screen.isShown)
        viewer.screen.rest(for: new)
        #expect(!viewer.screen.isShown)
    }

    @Test func aPlaceIsStaleOnceItChangedAndTheAICouldHaveSeenThat() {
        let viewer = Viewer(), whose = NSObject()
        let show = { (now: Double) in viewer.screen.show(Self.picture(), of: Self.area, changed: nil, cover: [], shownAt: 1, missed: 0, for: whose, now: now) }
        #expect(show(10) == 1)
        let isStale = { (look: UInt32, now: Double) in viewer.screen.isStale(look, at: (100, 100), ms: 1500, now: now) }
        #expect(!isStale(1, 99), "nothing changed since")
        #expect(show(11) == 2)
        viewer.board.changes = 2
        #expect(!isStale(1, 12) && isStale(1, 12.6) && !isStale(2, 99))
        viewer.board.changes = 1
        #expect(!isStale(1, 12.6), "elsewhere")
        viewer.screen.rest(for: whose)
        #expect(isStale(1, 12.6), "nobody can say")
    }

    @Test func aPictureHasAnEvenNumberOfPixelsAndSaysWhatItShows() {
        let odd = DisplayGeometry(id: 1, x: 8, y: 9, widthPt: 100.5, heightPt: 33, scale: 1)
        let (w, h, shows) = LiveScreen.pixels(of: odd)
        #expect((w, h) == (100, 32) && (shows.widthPt, shows.heightPt) == (100, 32) && (shows.x, shows.y) == (8, 9))
        // The Mac's own screen: every pixel of it, and the picture an AI gets is 1280 wide.
        let mac = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1728, heightPt: 1117, scale: 2)
        #expect(LiveScreen.pixels(of: mac).width == 3456 && LiveScreen.pixels(of: mac).height == 2234)
        let mapping = LiveScreen.mapping(width: 3456, height: 2234, area: mac)
        #expect((mapping.shotW, mapping.shotH) == (1280, 827))
    }

    // MARK: The line

    /// A service that answers one line, and then says and hears what it is told to.
    final class Service: @unchecked Sendable {
        let path: String
        private let listening: Int32
        private(set) var asked: [String: Any] = [:]
        private(set) var socket: Int32 = -1
        private var rest = Data()

        init(answer: @escaping ([String: Any]) -> String) {
            let path = NSTemporaryDirectory() + "live-\(UUID().uuidString.prefix(8)).sock"
            self.path = path
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
            listening = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            var on: Int32 = 1
            setsockopt(listening, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))  // whoever asked may be gone. Every line it takes has this from it.
            withUnsafePointer(to: &address) { _ = $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listening, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
            Darwin.listen(listening, 1)
            Thread.detachNewThread { [self] in  // on a busy Mac all the shared ones may be taken
                socket = accept(listening, nil, nil)
                asked = (try? JSONSerialization.jsonObject(with: Data(line().utf8))) as? [String: Any] ?? [:]
                say(answer(asked))
            }
        }
        deinit { close(); Darwin.close(listening); unlink(path) }
        func say(_ line: String) { _ = Darwin.send(socket, line + "\n", line.utf8.count + 1, 0) }
        func close() { if socket >= 0 { Darwin.close(socket); socket = -1 } }
        func line() -> String {
            while true {
                if let end = rest.firstIndex(of: 10) {
                    defer { rest = Data(rest[rest.index(after: end)...]) }
                    return String(decoding: rest[..<end], as: UTF8.self)
                }
                var some = [UInt8](repeating: 0, count: 256)
                let n = recv(socket, &some, some.count, 0)
                if n <= 0 { return "" }
                rest.append(contentsOf: some[..<n])
            }
        }
    }

    @Test func theLineProvesBothSidesAndThenHearsHowManyPicturesAreWanted() async throws {
        let token = BrainLaunch.newOwnerToken()
        let service = Service { ask in
            let nonce = ask["owner_nonce"] as! String
            let isIt = ask["owner_proof"] as? String == BrainLaunch.ownerProof(token: token, role: .app, nonce: nonce) && nonce.hasSuffix("livepicture")
            return isIt ? #"{"value":{"owner_proof":"\#(BrainLaunch.ownerProof(token: token, role: .brain, nonce: nonce))"}}"# + "\n" + #"{"value":{"pictures_a_second":0}}"# : "{}"
        }
        let line = try #require(LiveLine.open(service.path, session: "s1", token: token, waits: 60))
        #expect(service.asked["op"] as? String == "live_picture" && service.asked["session"] as? String == "s1")
        #expect(!(service.asked.values.contains { $0 as? String == token }), "the token itself is never sent")
        let (heard, hears) = AsyncStream.makeStream(of: Int.self)
        line.listen({ hears.yield($0) }, closed: { hears.yield(-1) })
        var wishes = heard.makeAsyncIterator()
        #expect(await wishes.next() == 0, "said together with the first answer")
        service.say(#"{"value":{"pictures_a_second":120}}"#)
        #expect(await wishes.next() == 120)
        #expect(line.give(Board(64, 64, 0)) && service.line() == #"{"board":"live"}"#)
        service.close()
        #expect(await wishes.next() == -1)
        #expect(!line.give(Board(64, 64, 0)), "nobody is there any more")
    }

    @Test func aLineToSomebodyElseIsNoLine() {
        let token = BrainLaunch.newOwnerToken()
        let wrong = Service { _ in #"{"value":{"owner_proof":"\#(String(repeating: "0", count: 64))"}}"# }
        #expect(LiveLine.open(wrong.path, session: "s1", token: token, waits: 60) == nil)
        let refuses = Service { _ in #"{"error":"There is no such session."}"# }
        #expect(LiveLine.open(refuses.path, session: "s1", token: nil, waits: 60) == nil)
        #expect(LiveLine.open("/nowhere/at/all.sock", session: "s1", token: nil) == nil)
    }
}
