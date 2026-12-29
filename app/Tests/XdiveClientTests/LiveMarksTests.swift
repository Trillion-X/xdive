import CoreGraphics
import Foundation
import ScreenLookMacChrome
import Testing
import XdiveCore
@testable import XdiveClient

/// Marks, with time that only passes when a test says so. The hand, the looks and the colours are the test's own.
@MainActor
final class MarkDay {
    static let look = MacLook.current.rows(MarkLook.self)
    static let card = MacLook.current.rows(CursorLook.self).card
    static let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000)

    let marks: LiveMarks
    var now = 100.0
    var led: [(by: String, to: CGPoint)] = []
    var pens: [(by: String, at: CGPoint?)] = []

    init() {
        marks = LiveMarks(look: MarkDay.look, card: MarkDay.card)
        marks.runLook = { work, back in back(work()) }
        marks.screens = [MarkDay.screen]
        marks.lead = { [self] by, to in
            led.append((by, to))
            return 0.5
        }
        marks.pen = { [self] by, at in pens.append((by, at)) }
    }

    /// Lets time pass a frame at a time.
    func pass(_ seconds: Double) {
        let end = now + seconds
        while now < end {
            now = min(end, now + 1.0 / 60)
            marks.step(now: now)
        }
    }

    static func spot(_ x: Double, _ y: Double, _ w: Double = 120, _ h: Double = 40) -> MarkSpot {
        MarkSpot(rect: CGRect(x: x, y: y, width: w, height: h))
    }

    static func circle(_ id: String, by: String = "chat-Ada", at: MarkSpot, seconds: Double? = nil) -> NewMark {
        NewMark(id: id, by: by, kind: .circle, at: [at], seconds: seconds, says: "Circled \(id)")
    }
}

/// A place that a test changes while the marks look at it.
final class MarkPlaceBox: @unchecked Sendable {
    var place: MarkPlace

    init(_ place: MarkPlace) {
        self.place = place
    }
}

/// How many times a look was asked.
final class MarkCount: @unchecked Sendable {
    private(set) var count = 0

    func add() {
        count += 1
    }
}

@MainActor
@Suite(.motion(reduced: false)) struct LiveMarksTests {
    @Test func theLayerReceivesInkAndThenTheHandRests() throws {
        let day = MarkDay()
        var rows = [[String: Any]]()
        day.marks.layer = { rows += $0 }
        day.marks.show([MarkDay.circle("ring", by: "pen", at: MarkDay.spot(100, 100))], now: day.now)
        day.pass(3)
        #expect(rows.first?["lines"] != nil)
        #expect(rows.last?["save"] as? Bool == true)
        #expect(rows.last?["part"] as? Double == 1)
        #expect(day.marks.shown.isEmpty)
        let count = rows.count
        day.pass(4)
        #expect(rows.count == count)
        #expect(JSONSerialization.isValidJSONObject(rows))
        day.marks.show([MarkDay.circle("pointer", at: MarkDay.spot(200, 100), seconds: 6)], now: day.now)
        day.pass(9)
        #expect(rows.last?["gone"] as? Bool == true)
        #expect(rows.filter { $0["save"] as? Bool == true }.count == 1)
    }

    @Test func theFrameKeepsThePenAndPlacesTheStepAndWords() throws {
        let day = MarkDay()
        let words = "Send the message"
        var rows = [[String: Any]]()
        day.marks.layer = { rows += $0 }
        day.marks.show([NewMark(id: "ring", by: "pen", kind: .circle, at: [MarkDay.spot(100, 120)],
                                text: words, number: 2, says: words, width: 6)], now: day.now)
        day.pass(3)
        let saved = try #require(rows.last)
        #expect(JSONSerialization.isValidJSONObject(saved))
        let ink = try #require(saved["ink"] as? [String: Any])
        #expect(ink["width"] as? Double == 6)
        #expect(ink["pressure"] as? Double == MarkDay.look.ink.pressure)
        #expect(ink["edge_width"] as? Double == MarkDay.look.ink.casingWidth)
        #expect(ink["thin_ends"] as? Double == MarkDay.look.ink.thinEnds)
        let labels = try #require(saved["labels"] as? [[Any]])
        try #require(labels.count == 2 && labels[0].count == 7 && labels[1].count == 6)
        #expect(labels[0][0] as? String == "2")
        #expect(labels[0][1] as? CGFloat == 88)
        #expect(labels[0][2] as? CGFloat == 108)
        #expect(labels[0][6] as? String == "step")
        let size = MarkWords.size(words, card: MarkDay.card, fontSize: 14)
        #expect(labels[1][3] as? CGFloat == 14)
        #expect(labels[1][4] as? CGFloat == size.width)
        #expect(labels[1][5] as? CGFloat == size.height)
        #expect(size != MarkWords.size(words, card: MarkDay.card, fontSize: 16))
    }

    @Test func marksOfOneAIAreDrawnOneAfterAnother() {
        let day = MarkDay()
        day.marks.lead = nil
        day.marks.show([MarkDay.circle("m1", at: MarkDay.spot(100, 100)), MarkDay.circle("m2", at: MarkDay.spot(400, 100))], now: day.now)
        day.pass(0.05)
        let first = day.marks.shown[0], second = day.marks.shown[1]
        #expect(first.drawn > 0 && first.drawn < 1)
        #expect(second.drawn == 0, "the second mark waits for the first")
        day.pass(3)
        #expect(first.drawn == 1 && second.drawn == 1)
    }

    @Test func aStrokeLiesWhereItLiesInThePicture() throws {
        let day = MarkDay()
        func ends(_ path: String, _ view: CGSize?) throws -> [CGPoint] {
            day.marks.show([NewMark(id: path, by: "chat-Ada", kind: .draw, at: [MarkDay.spot(100, 50, 590, 382)], path: path, view: view, says: "Drawn")], now: day.now)
            let line = try #require(day.marks.shown.last?.shape.strokes.first)
            return [line[0], line[line.count - 1]]
        }
        #expect(try ends("M 0 0 L 1180 764", CGSize(width: 1180, height: 764)) == [CGPoint(x: 100, y: 50), CGPoint(x: 690, y: 432)])
        // Without its size it was made in a square, and that lies in the middle.
        #expect(try ends("M 0 0 L 100 100", nil) == [CGPoint(x: 204, y: 50), CGPoint(x: 586, y: 432)])
    }

    @Test func marksOfTwoAIsAreDrawnAtTheSameTime() {
        let day = MarkDay()
        day.marks.lead = nil
        day.marks.show([MarkDay.circle("a", by: "chat-Ada", at: MarkDay.spot(100, 100)),
                        MarkDay.circle("b", by: "chat-Neon", at: MarkDay.spot(400, 100))], now: day.now)
        day.pass(0.05)
        #expect(day.marks.shown.allSatisfy { $0.drawn > 0 })
    }

    @Test func theHandIsLedToTheMarkFirstAndThePenFollowsItsInk() {
        let day = MarkDay()
        day.marks.show([MarkDay.circle("m1", at: MarkDay.spot(100, 100))], now: day.now)
        let mark = day.marks.shown[0]
        let start = mark.shape.pen(at: 0)
        day.pass(0.3)
        #expect(mark.drawn == 0, "the hand is still on its way")
        #expect(day.pens.isEmpty)
        #expect(day.led.first?.to == start, "the hand is led to the start of the ink")
        day.pass(0.4)
        #expect(mark.drawn > 0)
        #expect(day.pens.last?.at == mark.shape.pen(at: mark.drawn))
        day.pass(5)
        #expect(day.pens.last?.at == nil, "the pen is put away once its last mark is done")
    }

    @Test func withoutACursorTheInkDrawsItselfAtOnce() {
        let day = MarkDay()
        day.marks.lead = nil
        day.marks.show([MarkDay.circle("m1", at: MarkDay.spot(100, 100))], now: day.now)
        day.pass(0.05)
        #expect(day.marks.shown[0].drawn > 0)
        #expect(day.pens.isEmpty, "nothing is there to hold the pen")
    }

    @Test func aCoverIsOpaqueFromItsFirstMoment() {
        let day = MarkDay()
        day.marks.lead = nil
        day.marks.show([NewMark(id: "c", by: "chat-Ada", kind: .cover, at: [MarkDay.spot(100, 100)], says: "Hidden")], now: day.now)
        day.pass(0.01)
        #expect(day.marks.shown[0].drawn == 1 && day.marks.shown[0].opacity == 1)
    }

    @Test func aMarkMovesAlongWithItsThing() {
        let day = MarkDay()
        day.marks.lead = nil
        let box = MarkPlaceBox(.at(CGRect(x: 100, y: 100, width: 120, height: 40)))
        let spot = MarkSpot(rect: CGRect(x: 100, y: 100, width: 120, height: 40), look: { box.place })
        day.marks.show([NewMark(id: "m1", by: "chat-Ada", kind: .circle, at: [spot], says: "Moves")], now: day.now)
        let mark = day.marks.shown[0]
        let before = mark.shape.bounds
        box.place = .at(CGRect(x: 150, y: 130, width: 120, height: 40))
        day.pass(0.3)
        #expect(mark.thing == CGRect(x: 150, y: 130, width: 120, height: 40))
        #expect(abs(mark.shape.bounds.minX - before.minX - 50) < 0.001)
        #expect(abs(mark.shape.bounds.minY - before.minY - 30) < 0.001)
    }

    @Test func aMarkHidesWhileSomethingLiesOverItAndComesBack() {
        let day = MarkDay()
        day.marks.lead = nil
        let rect = CGRect(x: 100, y: 100, width: 120, height: 40)
        let box = MarkPlaceBox(.at(rect))
        let spot = MarkSpot(rect: rect, look: { box.place })
        day.marks.show([NewMark(id: "m1", by: "chat-Ada", kind: .circle, at: [spot], says: "Hides")], now: day.now)
        day.pass(0.5)
        box.place = .hidden
        day.pass(0.5)
        #expect(day.marks.shown[0].opacity == 0)
        box.place = .at(rect)
        day.pass(0.5)
        #expect(day.marks.shown[0].opacity == 1, "it comes back when its thing does")
        #expect(day.marks.shown.count == 1)
    }

    @Test func aMarkLeavesWhenItsThingIsGone() {
        let day = MarkDay()
        day.marks.lead = nil
        let rect = CGRect(x: 100, y: 100, width: 120, height: 40)
        let box = MarkPlaceBox(.at(rect))
        let spot = MarkSpot(rect: rect, look: { box.place })
        day.marks.show([NewMark(id: "m1", by: "chat-Ada", kind: .circle, at: [spot], says: "Goes")], now: day.now)
        day.pass(0.5)
        box.place = .gone
        day.pass(0.5)
        #expect(day.marks.shown.isEmpty)
    }

    @Test func aMarkLeavesAfterItsSecondsAndStaysWithoutThem() {
        let day = MarkDay()
        day.marks.lead = nil
        day.marks.show([MarkDay.circle("a", at: MarkDay.spot(100, 100), seconds: 1), MarkDay.circle("b", at: MarkDay.spot(400, 100))], now: day.now)
        day.pass(6)
        #expect(day.marks.shown.map { $0.id } == ["b"])
    }

    @Test func aDrawingKeepsItsFirstMark() {
        let day = MarkDay()
        day.marks.lead = nil
        day.marks.show((1...13).map { MarkDay.circle("m\($0)", at: MarkDay.spot(100, 100)) }, now: day.now)
        day.pass(0.5)
        #expect(day.marks.shown.count == 13)
        #expect(day.marks.shown.first?.id == "m1")
    }

    /// A finished drawing belongs to the page. What covers something stays with the hand, which keeps it black for friends, until it is taken off.
    @Test func whatCoversSomethingIsNeverHandedOver() throws {
        let day = MarkDay(), mask = SecureFieldMask()
        var rows = [[String: Any]]()
        day.marks.layer = { rows += $0 }
        weak var held: SecureFieldMask.Cover?
        do {
            let cover = mask.cover(.init(covering: [MarkDay.spot(100, 100)], room: 2)) { _ in }
            held = cover
            day.marks.show([NewMark(id: "c", by: "pen", kind: .cover, at: [MarkDay.spot(100, 100)], says: "Hidden", cover: cover)], now: day.now)
        }
        day.pass(4)
        #expect(day.marks.shown.map(\.id) == ["c"] && held != nil)
        #expect(rows.allSatisfy { $0["save"] as? Bool != true })
        day.marks.tookOff(ids: ["c"], batches: [try #require(rows.first?["batch"] as? String)])
        #expect(day.marks.shown.isEmpty && held == nil)
    }

    @Test func stoppingABatchLeavesItsCoverInPlaceAndCarriesSheetName() throws {
        let day = MarkDay(), mask = SecureFieldMask()
        var rows = [[String: Any]]()
        day.marks.layer = { rows += $0 }
        day.marks.lead = nil
        weak var held: SecureFieldMask.Cover?
        do {
            let cover = mask.cover(.init(covering: [MarkDay.spot(300, 100)], room: 2)) { _ in }
            held = cover
            day.marks.show([
                NewMark(id: "s1", by: "pen", kind: .circle, at: [MarkDay.spot(100, 100)], says: "First", on: "drawing:12345678"),
                NewMark(id: "c1", by: "pen", kind: .cover, at: [MarkDay.spot(300, 100)], says: "Hidden", cover: cover),
            ], now: day.now)
        }
        day.pass(0.05)
        let batch = try #require(rows.first?["batch"] as? String)
        #expect(rows.first?["on"] as? String == "drawing:12345678")
        day.marks.tookOff(ids: ["s1"], batches: [batch])
        #expect(day.marks.shown.map(\.id) == ["c1"] && held != nil)
        day.marks.tookOff(ids: ["c1"], batches: [batch])
        #expect(day.marks.shown.isEmpty && held == nil)
    }

    /// A busy app doesn't answer in time.
    @Test func aMarkStaysWhereItIsWhileItsAppSaysNothing() {
        let day = MarkDay()
        day.marks.lead = nil
        let box = MarkPlaceBox(.at(CGRect(x: 100, y: 100, width: 120, height: 40))), further = CGRect(x: 150, y: 130, width: 120, height: 40)
        let spot = MarkSpot(rect: CGRect(x: 100, y: 100, width: 120, height: 40), look: { box.place })
        day.marks.show([NewMark(id: "c", by: "chat-Ada", kind: .cover, at: [spot], says: "Hidden")], now: day.now)
        box.place = .at(further)
        day.pass(0.5)
        box.place = .silent
        day.pass(3)
        #expect(day.marks.shown.first?.thing == further && day.marks.shown.first?.opacity == 1)
        box.place = .gone
        day.pass(0.5)
        #expect(day.marks.shown.isEmpty)
    }

    /// In the pictures friends get it is black as long as the mark can be seen.
    @Test func whatItCoversIsLetGoWithTheMark() {
        let day = MarkDay(), mask = SecureFieldMask()
        day.marks.lead = nil
        weak var held: SecureFieldMask.Cover?
        do {
            let cover = mask.cover(.init(covering: [MarkDay.spot(100, 100)], room: 2)) { _ in }
            held = cover
            day.marks.show([NewMark(id: "c", by: "chat-Ada", kind: .cover, at: [MarkDay.spot(100, 100)], says: "Hidden", cover: cover)], now: day.now)
        }
        day.pass(0.5)
        day.marks.clear(by: "chat-Ada", ids: [])
        #expect(held != nil, "it only begins to fade")
        day.pass(1)
        #expect(day.marks.shown.isEmpty && held == nil)
    }

    @Test func clearTakesOnlyThisAIsMarks() {
        let day = MarkDay()
        day.marks.lead = nil
        day.marks.show([MarkDay.circle("a", by: "chat-Ada", at: MarkDay.spot(100, 100)),
                        MarkDay.circle("b", by: "chat-Neon", at: MarkDay.spot(400, 100))], now: day.now)
        #expect(day.marks.clear(by: "chat-Ada", ids: [], in: CGRect(x: 360, y: 60, width: 300, height: 200)) == 0, "hers lies somewhere else")
        #expect(day.marks.clear(by: "chat-Ada", ids: [], in: CGRect(x: 60, y: 60, width: 300, height: 200)) == 1)
        day.pass(0.5)
        #expect(day.marks.shown.map { $0.id } == ["b"])
    }

    @Test func withoutMarksNothingIsAsked() {
        let day = MarkDay()
        day.marks.lead = nil
        let asked = MarkCount()
        let spot = MarkSpot(rect: CGRect(x: 100, y: 100, width: 120, height: 40), look: {
            asked.add()
            return .at(CGRect(x: 100, y: 100, width: 120, height: 40))
        })
        day.marks.show([NewMark(id: "m1", by: "chat-Ada", kind: .circle, at: [spot], says: "Asked")], now: day.now)
        day.pass(1)
        #expect(asked.count > 0)
        day.marks.clearAll()
        day.pass(1)
        let after = asked.count
        day.pass(3)
        #expect(asked.count == after, "once the marks are gone, nothing is asked")
        #expect(day.marks.shown.isEmpty)
    }

    @Test func aNoteWithoutAThingStandsInTheUpperThirdOfTheScreen() {
        let day = MarkDay()
        day.marks.lead = nil
        day.marks.show([NewMark(id: "n", by: "chat-Ada", kind: .label, text: "Hello", says: "A note")], now: day.now)
        day.pass(0.05)
        let note = day.marks.shown[0]
        #expect(note.labelAt != nil)
        #expect(note.labelAt?.y == MarkDay.screen.minY + MarkDay.screen.height * CGFloat(MarkDay.look.live.noteFromTop))
    }
}

@MainActor
@Suite(.motion(reduced: true)) struct LiveMarksReducedMotionTests {
    @Test func underReduceMotionTheWholeMarkFadesInAndThereIsNoPen() {
        let day = MarkDay()
        day.marks.show([MarkDay.circle("m1", at: MarkDay.spot(100, 100))], now: day.now)
        day.pass(0.05)
        let mark = day.marks.shown[0]
        #expect(mark.drawn == 1, "the pen does not travel")
        #expect(mark.opacity > 0 && mark.opacity < 1, "the mark is fading in")
        #expect(day.pens.allSatisfy { $0.at == nil })
    }
}

/// The words of a mark: right of its ink first, then left, under and above, never over its ink or another label.
@MainActor
@Suite struct MarkWordsPlacementTests {
    static let thing = CGRect(x: 500, y: 400, width: 100, height: 50)
    static let size = CGSize(width: 80, height: 20)
    static let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000)

    @Test func wordsGoRightOfTheInkFirst() {
        let at = MarkWords.place(size: Self.size, beside: Self.thing, avoiding: [], within: Self.screen, gap: 8)
        #expect(at == CGPoint(x: 608, y: 415))
    }

    @Test func wordsGoLeftWhenRightIsOffTheScreen() {
        let narrow = CGRect(x: 0, y: 0, width: 590, height: 1000)
        let at = MarkWords.place(size: Self.size, beside: Self.thing, avoiding: [], within: narrow, gap: 8)
        #expect(at == CGPoint(x: 412, y: 415))
    }

    @Test func wordsGoUnderWhenBothSidesAreTaken() {
        let right = CGRect(x: 608, y: 415, width: 80, height: 20)
        let left = CGRect(x: 412, y: 415, width: 80, height: 20)
        let at = MarkWords.place(size: Self.size, beside: Self.thing, avoiding: [right, left], within: Self.screen, gap: 8)
        #expect(at == CGPoint(x: 510, y: 458))
    }

    @Test func wordsGoAboveWhenUnderIsTaken() {
        let right = CGRect(x: 608, y: 415, width: 80, height: 20)
        let left = CGRect(x: 412, y: 415, width: 80, height: 20)
        let under = CGRect(x: 510, y: 458, width: 80, height: 20)
        let at = MarkWords.place(size: Self.size, beside: Self.thing, avoiding: [right, left, under], within: Self.screen, gap: 8)
        #expect(at == CGPoint(x: 510, y: 372))
    }

    @Test func wordsGoLeftWhenAnotherLabelIsRight() {
        let other = CGRect(x: 600, y: 400, width: 200, height: 60)
        let at = MarkWords.place(size: Self.size, beside: Self.thing, avoiding: [other], within: Self.screen, gap: 8)
        #expect(at == CGPoint(x: 412, y: 415))
    }

    @Test func wordsHideTheLeastOfWhatIsThere() {
        let button = CGRect(x: 610, y: 400, width: 100, height: 50), list = CGRect(x: 300, y: 400, width: 195, height: 50)
        let page = CGRect(x: 0, y: 455, width: 1600, height: 500), title = CGRect(x: 480, y: 360, width: 140, height: 36)
        let row = CGRect(x: 0, y: 390, width: 1600, height: 65)
        func at(_ things: CGRect...) -> CGPoint { MarkWords.place(size: Self.size, beside: Self.thing, avoiding: [], hiding: things, within: Self.screen, gap: 8) }
        #expect(at(row) == CGPoint(x: 608, y: 415), "what it lies in itself doesn't count")
        #expect(at(row, button) == CGPoint(x: 412, y: 415))
        #expect(at(row, button, list) == CGPoint(x: 510, y: 458))
        #expect(at(row, button, list, page) == CGPoint(x: 510, y: 372))
        #expect(at(row, button, list, page, title) == CGPoint(x: 510, y: 458), "rather on a page than on a small thing")
    }

    @Test func whatIsAroundAMarkComesAlongWithIt() throws {
        let day = MarkDay(), box = MarkPlaceBox(.at(CGRect(x: 500, y: 400, width: 100, height: 40)))
        var circle = MarkDay.circle("m1", at: MarkSpot(rect: CGRect(x: 500, y: 400, width: 100, height: 40), look: { box.place }))
        circle.text = "Click here"
        day.marks.show([circle], around: [CGRect(x: 620, y: 400, width: 100, height: 40)], now: day.now)
        let mark = day.marks.shown[0], left = try #require(mark.labelAt)
        #expect(left.x < 500, "a button is on the right")
        box.place = .at(CGRect(x: 500, y: 700, width: 100, height: 40))
        day.pass(3)
        let now = try #require(mark.labelAt)
        #expect(abs(now.x - left.x) < 0.01 && abs(now.y - left.y - 300) < 0.01, "the page was scrolled")
    }
}

/// The messages as the contract writes them.
@Suite struct MarkMessagesTests {
    @Test func theMarkShowExampleOfTheContractDecodes() throws {
        let text = #"""
        { "cmd_id": "c_000000000031", "by": "chat-Ada", "marks": [
          { "id": "m12", "kind": "circle", "at": [{ "x": 1, "y": 1, "w": 1, "h": 1, "table": "e7", "n": 3, "words": "five days" }],
            "to": null, "text": "Click here", "number": 2, "draw": "M 0 0 L 100 50", "seconds": 6, "says": "Circled" } ] }
        """#
        let show = try JSONDecoder().decode(MarkShow.self, from: Data(text.utf8))
        #expect(show.cmd_id == "c_000000000031" && show.by == "chat-Ada")
        let mark = try #require(show.marks.first)
        #expect(mark.id == "m12" && mark.kind == .circle && mark.to == nil)
        #expect(mark.at?.first?.table == "e7" && mark.at?.first?.n == 3 && mark.at?.first?.words == "five days")
        #expect(mark.seconds == 6 && mark.number == 2)
    }

    /// Before xDive may look at the screen the service has no picture of it, and measures in one of another size than the app would.
    @Test func aPlaceLiesWhereItWasMeasured() throws {
        let screen = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1728, heightPt: 1117, scale: 2)
        let session = ClientSession(config: SessionConfig()), newest = Mapping(shotW: 1280, shotH: 827, display: screen)
        func isTheRightHalf(_ text: String) throws -> Bool {
            let place = session.markSource(try JSONDecoder().decode(MarkSpotWire.self, from: Data(text.utf8)), newest).rect
            return abs(place.minX - 864) < 1 && place.minY < 1 && abs(place.maxX - 1728) < 1 && abs(place.maxY - 1117) < 1
        }
        #expect(try isTheRightHalf(#"{ "x": 864, "y": 0, "w": 864, "h": 1117, "of": [1728, 1117] }"#))
        #expect(try isTheRightHalf(#"{ "x": 640, "y": 0, "w": 640, "h": 827 }"#), "in the newest picture, when it doesn't say")
    }

    @Test func aDrawingOnTheLeftScreenKeepsItsPoints() throws {
        let text = #"{ "x": -1400.5, "y": 50, "w": 1240, "h": 775, "drawing": "drawing:ab12cd34" }"#
        let spot = try JSONDecoder().decode(MarkSpotWire.self, from: Data(text.utf8))
        let session = ClientSession(config: SessionConfig())
        let screen = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1728, heightPt: 1117, scale: 2)
        #expect(spot.drawing == "drawing:ab12cd34" && spot.of == nil)
        for (width, height) in [(1280, 827), (3456, 2234)] {
            let newest = Mapping(shotW: width, shotH: height, display: screen)
            #expect(session.markSource(spot, newest).rect == CGRect(x: -1400.5, y: 50, width: 1240, height: 775))
        }
    }

    @Test func theMarkClearExampleOfTheContractDecodes() throws {
        let text = #"{ "cmd_id": "c_1", "by": "chat-Ada", "ids": ["m12"] }"#
        let clear = try JSONDecoder().decode(MarkClear.self, from: Data(text.utf8))
        #expect(clear.ids == ["m12"] && clear.in == nil)
        let page = #"{ "cmd_id": "c_2", "by": "chat-Ada", "ids": [], "in": [-125, 5.5, 400, 200] }"#
        #expect(try JSONDecoder().decode(MarkClear.self, from: Data(page.utf8)).in == [-125, 5.5, 400, 200])
    }

    @Test func anUnknownKindIsNotAMark() {
        let text = #"{ "cmd_id": "c_1", "by": "chat-Ada", "marks": [{ "id": "m1", "kind": "scribble", "says": "x" }] }"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(MarkShow.self, from: Data(text.utf8)) }
    }

    @Test func theAnswerToAShowEncodesAsTheContractWritesIt() throws {
        let result = MarkResult(marks: [MarkOutcome(id: "m12", ok: true), MarkOutcome(id: "m13", ok: false, why: "gone", spot: 0)], cleared: nil)
        let expected = #"{ "marks": [ { "id": "m12", "ok": true }, { "id": "m13", "ok": false, "why": "gone", "spot": 0 } ] }"#
        let encoded = try JSONValue.from(result)
        let wanted = try JSONDecoder().decode(JSONValue.self, from: Data(expected.utf8))
        #expect(encoded == wanted)
    }

    @Test func theAnswerToAClearEncodesAsTheContractWritesIt() throws {
        let encoded = try JSONValue.from(MarkResult(marks: nil, cleared: 2))
        let wanted = try JSONDecoder().decode(JSONValue.self, from: Data(#"{ "cleared": 2 }"#.utf8))
        #expect(encoded == wanted)
    }
}

extension LiveMarksTests {
    @Test func movingOnlyOneEndDoesNotDragTheOther() throws {
        let day = MarkDay(), start = MarkDay.spot(200,200), end = MarkDay.spot(800,200)
        let box = MarkPlaceBox(.at(start.rect))
        day.marks.lead = nil
        day.marks.show([NewMark(id:"line", by:"pen", kind:.line, at:[MarkSpot(rect:start.rect, look:{ box.place })],
                                to:end, says:"Line")], now:day.now)
        day.pass(1)
        let line = try #require(day.marks.shown.first)
        let tip = line.shape.pen(at: 1)
        box.place = .at(start.rect.offsetBy(dx: 90, dy: 0))
        day.pass(1)
        #expect(abs(line.shape.pen(at: 1).x - tip.x) < 3)
    }
}

extension LiveMarksTests {
    @Test func aFollowedTargetCanBecomePrivateOrLeaveTheDisplay() {
        let rect = CGRect(x: 100, y: 200, width: 60, height: 40)
        let sight = MarkSight(displays: [MarkDay.screen])
        #expect(sight.tracked(rect, covered: false, fields: []) == .at(rect))
        #expect(sight.tracked(rect, covered: false, fields: [rect.offsetBy(dx: 20, dy: 0)]) == .hidden)
        #expect(sight.tracked(rect, covered: true, fields: []) == .hidden)
        #expect(sight.tracked(rect.offsetBy(dx: 1800, dy: 0), covered: false, fields: []) == .hidden)
    }
}

extension LiveMarksTests {
    @MainActor @Test func takingOffAnUnfinishedLineStopsOnlyThatRequest() throws {
        let day = MarkDay()
        var rows = [[String: Any]]()
        day.marks.layer = { rows += $0 }
        let spot = MarkDay.spot(100, 100)
        day.marks.show([MarkDay.circle("first", at: spot), MarkDay.circle("next", at: spot)], now: day.now)
        day.marks.show([MarkDay.circle("other", at: spot)], now: day.now)
        day.pass(0.55)
        let batch = try #require(rows.first?["batch"] as? String)
        #expect(day.marks.shown[0].drawn < 1)
        day.marks.tookOff(ids: ["first"], batches: [batch])
        #expect(day.marks.shown.map(\.id) == ["other"])
        #expect(day.pens.last?.at == nil)
        rows.removeAll()
        day.pass(4)
        #expect(!rows.isEmpty && rows.allSatisfy { $0["id"] as? String == "other" })
    }

    @MainActor @Test func aLateLookCannotBringBackALineThatFollowedAWindow() throws {
        let day = MarkDay()
        day.marks.lead = nil
        let rect = CGRect(x: 100, y: 100, width: 120, height: 40)
        var rows = [[String: Any]]()
        day.marks.layer = { rows += $0 }
        var answer: (@MainActor ([MarkLookAnswer]) -> Void)?
        day.marks.runLook = { _, back in answer = back }
        day.marks.show([MarkDay.circle("following", at: MarkSpot(rect: rect, look: { .at(rect) }))], now: day.now)
        day.pass(2)
        let late = try #require(answer)
        let batch = try #require(rows.first?["batch"] as? String)
        day.marks.tookOff(ids: ["following"], batches: [batch])
        #expect(rows.last?["gone"] as? Bool == true)
        let count = rows.count
        late([MarkLookAnswer(id: "following", places: [.at(rect.offsetBy(dx: 100, dy: 100))])])
        day.pass(2)
        #expect(day.marks.shown.isEmpty && rows.count == count)
    }
}
