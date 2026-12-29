import ApplicationServices
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Testing
@testable import XdiveClient
@testable import XdiveCore

extension SecureFieldMask.Scan {
    /// Password fields that are here and stay as they are.
    init(rects: [CGRect], capped: Bool = false) {
        self.init(fields: rects.enumerated().map { i, rect in
            SecureFieldMask.Field(pid: 0, id: i, isSecure: true, rect: rect)
        }, capped: capped)
    }
}

/// Password fields are blacked out before a frame is encoded; when the
/// focused one cannot be checked or hidden, the frame is held.
@Suite struct SecureFieldMaskTests {
    typealias Read = SecureFieldMask.AXRead
    /// A white 160x120 pixel frame of an 80x60 pt area at (-240, 40), scale 2.
    static let area = DisplayGeometry(id: 1, x: -240, y: 40, widthPt: 80, heightPt: 60, scale: 2)
    static let field = CGRect(x: -220, y: 45, width: 20, height: 12)

    static func white() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 160, 120, kCVPixelFormatType_32BGRA, nil, &buffer)
        let pixels = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels), 255, CVPixelBufferGetBytesPerRow(pixels) * 120)
        CVPixelBufferUnlockBaseAddress(pixels, [])
        return pixels
    }

    // MARK: Pixels

    @Test func screenFramesHideThePasswordFields() throws {
        var frames = [CapturedFrame]()
        let capture = ScreenCapturer(options: CaptureOptions(), clock: SessionClock()) { frames.append($0) }
        var scopes: [SecureFieldMask.Scope] = []
        capture.secureFields = { scope, _, _ in
            scopes.append(scope)
            // One field inside the frame, one half off its left edge, one off the frame, one NaN.
            return .mask([Self.field, CGRect(x: -250, y: 80, width: 20, height: 15),
                          CGRect(x: 500, y: 500, width: 50, height: 20), CGRect(x: -230, y: 50, width: CGFloat.nan, height: 10)])
        }
        capture.emit(try Self.white(), width: 160, height: 120, changed: [], area: Self.area)
        let frame = try #require(frames.first)
        let luma = MaskTests.luma(frame.jpeg)
        #expect(luma.px[20 * 160 + 60] < 10)  // (-220, 45) pt -> (40, 10) px, 40x24 px
        #expect(luma.px[96 * 160 + 8] < 10)  // the visible part of the half-off field
        #expect(luma.px[96 * 160 + 60] > 240 && luma.px[5 * 160 + 150] > 240)
        // Whole screen: the system-wide focus decides, the front app is only scanned.
        guard case .screen = try #require(scopes.first) else {
            Issue.record("whole-screen capture must ask with the screen scope")
            return
        }
    }

    @Test func noFieldsLeavesTheFrameAsIs() {
        let img = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 160, height: 120))
        #expect(ScreenCapturer.redacted(img, fields: [], width: 160, height: 120, area: Self.area) === img)
        let off = ScreenCapturer.redacted(img, fields: [CGRect(x: 0, y: 0, width: 10, height: 10)], width: 160, height: 120, area: Self.area)
        #expect(off.extent == img.extent)
    }

    @Test func heldFramesAreNotSentAndSayWhyOnce() throws {
        var frames = [CapturedFrame]()
        var logs = [String](), errors = [String]()
        let capture = ScreenCapturer(options: CaptureOptions(), clock: SessionClock()) { frames.append($0) }
        capture.onLog = { logs.append($0) }
        capture.onError = { errors.append($0) }
        var verdict = SecureFieldMask.Found.hold(.noBounds)
        capture.secureFields = { _, _, _ in verdict }
        for _ in 0..<3 { capture.emit(try Self.white(), width: 160, height: 120, changed: [], area: Self.area) }
        #expect(frames.isEmpty)
        #expect(logs == ["frame held: focused password field has no bounds"])
        #expect(errors.isEmpty)
        // No Accessibility: held, and the user is told once.
        verdict = .hold(.noAccess)
        for _ in 0..<3 { capture.emit(try Self.white(), width: 160, height: 120, changed: [], area: Self.area) }
        #expect(frames.isEmpty && errors == [ScreenCapturer.needsAccessibility])
        // Back: frames flow, masked.
        verdict = .mask([Self.field])
        capture.emit(try Self.white(), width: 160, height: 120, changed: [], area: Self.area)
        let frame = try #require(frames.first)
        #expect(MaskTests.luma(frame.jpeg).px[20 * 160 + 60] < 10)
        #expect(logs.last == "frames resumed: password fields can be hidden again")
    }

    // MARK: The focused element: every error class

    static let secureField = CGRect(x: 10, y: 20, width: 100, height: 22)

    static func classify(focus: Read<Int> = .value(1), role: Read<String> = .value("AXTextField"),
                         subrole: Read<String> = .value("AXSecureTextField"), frame: Read<CGRect> = .value(secureField))
        -> SecureFieldMask.FocusedField {
        SecureFieldMask.classify(focus: focus, role: { _ in role }, subrole: { _ in subrole }, frame: { _ in frame })
    }

    @Test func onlyNoValueAndUnsupportedCountAsAbsent() {
        func read(_ e: AXError) -> Read<Int> { Read(e, nil) }
        for e in [AXError.noValue, .attributeUnsupported] {
            guard case .absent = read(e) else { Issue.record("\(e.rawValue) should be absent"); continue }
        }
        for e in [AXError.cannotComplete, .failure, .apiDisabled, .invalidUIElement, .notImplemented, .illegalArgument] {
            guard case .failed(let got) = read(e), got == e else { Issue.record("\(e.rawValue) should fail"); continue }
        }
        guard case .failed = Read<Int>(.success, nil) else { Issue.record("success with no value cannot be trusted"); return }
    }

    @Test func aPasswordFieldWithBoundsIsMasked() {
        #expect(Self.classify() == .secure(Self.secureField))
        #expect(Self.classify(role: .value("AXSecureTextField"), subrole: .absent) == .secure(Self.secureField))
    }

    @Test func nothingFocusedOrAnOrdinaryFieldIsNone() {
        #expect(Self.classify(focus: .absent) == SecureFieldMask.FocusedField.none)
        #expect(Self.classify(subrole: .absent) == SecureFieldMask.FocusedField.none)
        #expect(Self.classify(role: .value("AXButton"), subrole: .value("")) == SecureFieldMask.FocusedField.none)
    }

    @Test(arguments: [AXError.cannotComplete, .failure, .invalidUIElement, .notImplemented, .illegalArgument])
    func anyOtherErrorIsUnknown(error: AXError) {
        #expect(Self.classify(focus: .failed(error)) == .unknown)  // includes the timeout (cannotComplete)
        #expect(Self.classify(role: .failed(error)) == .unknown)  // an unreadable role
        #expect(Self.classify(subrole: .failed(error)) == .unknown)
    }

    @Test func noAccessibilityIsItsOwnCase() {
        #expect(Self.classify(focus: .failed(.apiDisabled)) == .noAccess)
        #expect(Self.classify(role: .failed(.apiDisabled)) == .noAccess)
        #expect(Self.classify(frame: .failed(.apiDisabled)) == .noAccess)
    }

    @Test(arguments: [CGRect(x: 1, y: 1, width: CGFloat.nan, height: 10), CGRect(x: CGFloat.nan, y: 1, width: 10, height: 10),
                      CGRect(x: 1, y: CGFloat.infinity, width: 10, height: 10), CGRect(x: 1, y: 1, width: 0, height: 10),
                      CGRect(x: 1, y: 1, width: 10, height: -3)])
    func badBoundsHoldTheFrame(rect: CGRect) {
        #expect(Self.classify(frame: .value(rect)) == .noBounds)
    }

    @Test func missingOrFailedBoundsHoldTheFrame() {
        #expect(Self.classify(frame: .absent) == .noBounds)
        #expect(Self.classify(frame: .failed(.cannotComplete)) == .noBounds)
    }

    // MARK: Verdicts

    final class Box: @unchecked Sendable {
        var t = 0.0, trusted = true, scans = 0
        var queued: [() -> Void] = []
        /// What runs again and again while a password that can be read is followed.
        var step: (() -> Bool)?
    }

    func mask(focused: @escaping (SecureFieldMask.Scope) -> SecureFieldMask.FocusedField) -> (SecureFieldMask, Box) {
        let m = SecureFieldMask()
        let box = Box()
        m.now = { box.t }
        m.trusted = { box.trusted }
        m.background = { $0 ? $1() : box.queued.append($1) }
        m.focused = focused
        m.inFocus = { nil }
        (m.windows, m.isRunning) = ({ [] }, { _ in true })
        (m.window, m.often) = ({ [unowned m] id in m.windows().first { $0.id == id } }, { box.step = $0 })
        m.scan = { pid in box.scans += 1; return .init(rects: pid == 42 ? [CGRect(x: 10, y: 10, width: 5, height: 5)] : []) }
        return (m, box)
    }

    // MARK: A password that is shown

    /// A text field somebody can move, switch to show its letters, or take away.
    final class Typed: @unchecked Sendable {
        let id: Int, pid: pid_t
        var now: SecureFieldMask.Field.Now
        var isSeen = true
        var isNamedSo = false
        var isAsked: () -> Void = {}
        init(_ id: Int, of pid: pid_t = 42, _ rect: CGRect, isSecure: Bool) { (self.id, self.pid, now) = (id, pid, .here(rect, isSecure: isSecure)) }
        var field: SecureFieldMask.Field? {
            guard case .here(let rect, let isSecure) = now else { return nil }
            return .init(pid: pid, id: id, isSecure: isSecure, isNamedSo: isNamedSo, rect: rect, now: { self.isAsked(); return self.now }, isSeen: { self.isSeen })
        }
    }

    static let here = CGRect(x: 10, y: 10, width: 100, height: 20), further = CGRect(x: 10, y: 60, width: 100, height: 20)

    /// A mask over these fields of app 42, its time, and a way to scan now.
    func watching(_ fields: Typed..., capped: @escaping () -> Bool = { false }) -> (SecureFieldMask, Box, () -> Void) {
        let (m, box) = mask { _ in .none }
        m.scan = { pid in .init(fields: fields.filter { $0.pid == pid }.compactMap(\.field), capped: capped()) }
        let scan = {
            box.t += 1
            _ = m.look(.screen(front: 42))
            while !box.queued.isEmpty { box.queued.removeFirst()() }
        }
        scan()
        return (m, box, scan)
    }

    @Test func aPasswordStaysCoveredWhenItsLettersAreShown() {
        let password = Typed(1, Self.here, isSecure: true), name = Typed(2, Self.further, isSecure: false)
        let (m, box, scan) = watching(password, name)
        #expect(m.look(.screen(front: 42)) == .mask([Self.here]))
        // The page switches it, and it moves a little as it does. A picture on its way may show it at either place.
        let moved = Self.here.offsetBy(dx: 4, dy: 2)
        password.now = .here(moved, isSecure: false)
        box.t += 0.05
        let shown = m.look(.screen(front: 42))
        #expect(shown.servesOnce && shown.verdict == .mask([Self.here.union(moved.offsetBy(dx: 4, dy: 2))]))
        scan()
        #expect(m.look(.screen(front: 42)).verdict == .mask([moved]), "it is still the same field, whatever it says it is")
        password.now = .here(moved, isSecure: true)
        #expect(m.look(.screen(front: 42)).servesOnce, "a picture with its letters may still be on its way")
        scan()
        scan()
        #expect(m.look(.screen(front: 42)) == .mask([moved]))
    }

    @Test func aFieldThatTakesThePlaceOfAPasswordIsCoveredBeforeAnybodySeesIt() {
        let password = Typed(1, Self.here, isSecure: true), other = Typed(2, Self.here.offsetBy(dx: 2, dy: 0), isSecure: false)
        let (m, box, scan) = watching(password)
        // Some pages put another field there to show the letters.
        password.now = .gone
        m.scan = { _ in box.scans += 1; return .init(fields: [other.field!]) }
        let shown = m.look(.screen(front: 42))
        #expect(box.scans == 1 && shown.servesOnce, "it is found out at once")
        #expect(shown.known.contains { $0.contains(other.field!.rect) })
        // The page went on to something else.
        other.now = .gone
        m.scan = { _ in .init(fields: []) }
        for _ in 0..<2 { scan() }
        #expect(m.look(.screen(front: 42)) == .mask([]))
    }

    @Test func aPlaceStaysCoveredUntilALaterScanHasSeenWhatStandsThereNow() {
        let password = Typed(1, Self.here, isSecure: true), name = Typed(2, Self.here.offsetBy(dx: 0, dy: 30), isSecure: false)
        let (m, box, scan) = watching(password, name)
        var its = Self.its
        m.windows = { [its] }
        _ = m.look(.screen(front: 7))
        // The page switches, and doesn't say yet what is there now. Its window goes on moving.
        password.now = .gone
        for _ in 0..<4 {
            box.t += 0.12
            its.rect.origin.x += 10
            let found = m.look(.screen(front: 7))
            #expect(found.servesOnce && found.known.contains { $0.contains(Self.here.offsetBy(dx: its.rect.minX, dy: 0)) })
            while !box.queued.isEmpty { box.queued.removeFirst()() }
        }
        // There it is, and shows its letters. The one beside it was there all the time, so it isn't that one.
        let other = Typed(3, Self.here.offsetBy(dx: 42, dy: 0), isSecure: false)
        m.scan = { _ in .init(fields: [name.field!, other.field!]) }
        box.t += 0.12
        _ = m.look(.screen(front: 7))
        while !box.queued.isEmpty { box.queued.removeFirst()() }
        box.t += 0.3
        _ = m.look(.screen(front: 7))
        #expect(m.look(.screen(front: 7)).known == [Self.here.offsetBy(dx: 42, dy: 0)])
        _ = scan
    }

    @Test func aScanFromBeforeAFieldWentAwaySaysNothingOfWhatStandsThereNow() {
        let password = Typed(1, Self.here, isSecure: true), other = Typed(2, Self.here, isSecure: false)
        let (m, box, _) = watching(password)
        box.t += 1
        m.scan = { _ in
            // It has seen the page as it was. Meanwhile the page switches.
            if box.scans == 0 {
                password.now = .gone
                box.t += 0.01
                m.scan = { _ in box.scans += 1; return .init(fields: [other.field!]) }
                _ = m.look(.app(42))
            }
            return .init(fields: [])
        }
        _ = m.look(.screen(front: 42))
        while !box.queued.isEmpty { box.queued.removeFirst()() }
        #expect(m.look(.screen(front: 42)).verdict == .mask([Self.here]) && box.scans == 1)
    }

    @Test func whateverStoodThereOneAfterTheOtherIsCoveredInAPictureFromThen() {
        func at(_ y: Double) -> CGRect { Self.here.offsetBy(dx: 0, dy: y) }
        let first = Typed(1, at(0), isSecure: true), second = Typed(2, at(15), isSecure: true), third = Typed(3, at(30), isSecure: true)
        let (m, box, _) = watching(first)
        func isCovered(_ y: Double, _ since: Double) -> Bool { m.look(.screen(front: 42), since: since).known.contains { $0.contains(at(y)) } }
        // The Mac is so busy that the page scrolls and switches twice before anybody asks again. Only a scan was there meanwhile.
        box.t = 2
        _ = m.look(.screen(front: 42))
        m.scan = { _ in .init(fields: [second.field!]) }
        while !box.queued.isEmpty { box.queued.removeFirst()() }
        (first.now, second.now) = (.gone, .gone)
        m.scan = { _ in .init(fields: [third.field!]) }
        box.t = 2.4
        #expect(isCovered(0, 2.1) && isCovered(15, 2.1) && isCovered(30, 2.1), "a picture that waited since then shows the first one")
        box.t = 2.9
        _ = m.look(.screen(front: 42))
        #expect(m.look(.screen(front: 42)).verdict == .mask([at(30)]))
    }

    @Test func aPictureFromBeforeAPasswordWentAwayIsCoveredHoweverLateItComes() {
        let password = Typed(1, Self.here, isSecure: true)
        let (m, box, scan) = watching(password)
        box.t = 5
        _ = m.look(.screen(front: 42))
        password.now = .gone
        for _ in 0..<2 { scan() }  // nothing stands there now
        #expect(m.look(.screen(front: 42)) == .mask([]))
        #expect(m.look(.screen(front: 42), since: 5).known == [Self.here])
        // It comes back somewhere else.
        password.now = .here(Self.further, isSecure: false)
        scan()
        box.t += 0.3
        #expect(m.look(.screen(front: 42)).verdict == .mask([Self.further]), "it is still the same one")
    }

    @Test func whatAScanFindsWhereAPasswordWasIsNoOrdinaryField() {
        let password = Typed(1, Self.here, isSecure: true), other = Typed(2, Self.here, isSecure: false)
        let (m, box, scan) = watching(password)
        box.t += 1
        _ = m.look(.screen(front: 42))
        // Before the scan that is due comes to it, the page puts another one there, which says nothing of itself.
        password.now = .gone
        m.scan = { _ in .init(fields: [other.field!]) }
        while !box.queued.isEmpty { box.queued.removeFirst()() }
        for _ in 0..<3 {
            #expect(m.look(.screen(front: 42)).verdict == .mask([Self.here]))
            scan()
        }
    }

    // MARK: What is in front of it

    typealias Window = SecureFieldMask.Window
    /// The window that all these fields are in.
    static let its = Window(id: 1, pid: 42, rect: CGRect(x: 0, y: 0, width: 400, height: 300))
    static let over = Window(id: 2, pid: 7, rect: CGRect(x: -100, y: -100, width: 400, height: 400))

    @Test func aPasswordInAnAppBehindIsCoveredAsLongAsItCanBeSeen() {
        let password = Typed(1, Self.here, isSecure: true)
        let (m, box, _) = watching(password)
        m.windows = { [Self.its] }
        #expect(m.look(.screen(front: 7)) == .mask([Self.here]), "it may be switched to letters at any time")
        password.now = .here(Self.here, isSecure: false)
        #expect(m.look(.screen(front: 7)).servesOnce)
        #expect(m.look(.app(7)) == .mask([]), "only that app is shared")
        // Another window comes over it. A picture on its way may be from before that.
        m.windows = { [Self.over, Self.its] }
        box.t += 0.1
        #expect(m.look(.screen(front: 7)).verdict == .mask([Self.here]))
        box.t += 0.25
        #expect(m.look(.screen(front: 7)) == .init(verdict: .mask([]), hidden: [Self.here]), "its letters are there, and nobody sees them")
        m.windows = { [Self.its, Self.over] }
        #expect(m.look(.screen(front: 7)).verdict == .mask([Self.here]), "back at once")
        // A program that hangs is left alone for a moment. Its field stays where it was.
        var asked = 0
        password.now = .silent
        password.isAsked = { asked += 1 }
        for _ in 0..<5 {
            box.t += 0.1
            #expect(m.look(.screen(front: 7)).verdict == .mask([Self.here]))
        }
        #expect(asked == 1)
    }

    @Test func onlyWhatHidesAllOfItHidesIt() {
        let password = Typed(1, Self.here, isSecure: true)
        func isCovered(_ windows: [Window], without isLeftOut: (Window) -> Bool = { _ in false }) -> Bool {
            let (m, box, _) = watching(password)
            m.windows = { windows }
            box.t += 9
            _ = m.look(.screen(front: 7), without: isLeftOut)
            box.t += 9
            return m.look(.screen(front: 7), without: isLeftOut).verdict != .mask([])
        }
        #expect(!isCovered([Self.over, Self.its]))
        #expect(isCovered([Self.over, Self.its], without: { $0.id == 2 }), "that one is not in the picture")
        #expect(!isCovered([Self.its], without: { $0.pid == 42 }), "nor is this one, so its place shows something else")
        #expect(!isCovered([Self.over]), "its window is not on the screen")
        var clear = Self.over
        clear.hides = false
        #expect(isCovered([clear, Self.its]))
        // Two that hide one half each, and one that leaves a part free.
        let left = Window(pid: 7, rect: CGRect(x: -100, y: -100, width: 170, height: 400)), right = Window(pid: 8, rect: CGRect(x: 0, y: -100, width: 300, height: 400))
        #expect(!isCovered([left, right, Self.its]) && isCovered([left, Self.its]))
        // Something shows at a round corner.
        #expect(isCovered([Window(pid: 7, rect: CGRect(x: 8, y: 8, width: 400, height: 400)), Self.its]))
        // Another window of the same app may be over it, or another tab in front. Only the app knows.
        let two = [Window(id: 3, pid: 42, rect: Self.its.rect), Self.its]
        password.isSeen = false
        #expect(!isCovered(two))
        password.isSeen = true
        #expect(isCovered(two))
    }

    @Test func aPasswordOnItsWayIsCoveredWhereverAPictureMayShowIt() {
        let password = Typed(1, Self.here, isSecure: false)
        password.isNamedSo = true
        let (m, box, _) = watching(password)
        let looks = { (places: [CGRect]) in
            for place in places {
                password.now = .here(place, isSecure: false)
                box.t += 0.05
                _ = m.look(.screen(front: 42))
            }
            box.t += 0.05
            guard case .mask(let covered) = m.look(.screen(front: 42)).verdict else { return [CGRect]() }
            return covered
        }
        // The page scrolls: everything between the last places, and right before them, is covered.
        let steps = (0...3).map { Self.here.offsetBy(dx: 0, dy: Double($0) * 60) }
        let covered = looks(steps)
        for y in 10..<210 { #expect(covered.contains { $0.contains(CGRect(x: 10, y: y, width: 100, height: 1)) }, "\(y)") }
        // What the page says is a moment late: it is further by now.
        #expect(covered.contains { $0.contains(CGRect(x: 10, y: 215, width: 100, height: 10)) } && !covered.contains { $0.maxY > 280 })
        // It jumps.
        box.t += 1
        _ = m.look(.screen(front: 42))
        let far = Self.here.offsetBy(dx: 0, dy: 900), jumped = looks([far])
        #expect([steps[3], far].allSatisfy { place in jumped.contains { $0.contains(place) } } && jumped.allSatisfy { $0.minX == 10 && $0.width == 100 })
        box.t += 1
        #expect(m.look(.screen(front: 42)).verdict == .mask([far]), "it is at rest")
    }

    @Test func aPictureThatWaitedLongIsCoveredWhereItWasTaken() {
        let password = Typed(1, Self.here, isSecure: true)
        let (m, box, _) = watching(password)
        for y in stride(from: 0.0, through: 400, by: 40) {
            password.now = .here(Self.here.offsetBy(dx: 0, dy: y), isSecure: true)
            box.t += 0.1
            _ = m.look(.screen(front: 42))
        }
        func isCovered(_ y: Double, _ since: Double?) -> Bool { m.look(.screen(front: 42), since: since).known.contains { $0.contains(Self.here.offsetBy(dx: 0, dy: y)) } }
        #expect(!isCovered(200, nil) && isCovered(360, nil))
        #expect(isCovered(200, box.t - 0.5) && !isCovered(40, box.t - 0.5), "from where it was then")
        box.t += 3
        _ = m.look(.screen(front: 42))
        #expect(m.look(.screen(front: 42), since: 0).known == [Self.here.offsetBy(dx: 0, dy: 400)], "no picture is older than that")
    }

    /// A share with four pictures a second, or a screen where nothing changed for long: between two pictures a password may go anywhere,
    /// and be back by the next look. So it is followed all the time, and no picture goes out from when it wasn't.
    @Test(arguments: [SecureFieldMask.Scope.screen(front: 42), .app(42)]) func aPasswordThatCanBeReadIsFollowed(_ scope: SecureFieldMask.Scope) throws {
        let password = Typed(1, Self.here, isSecure: true)
        let (m, box, _) = watching(password)
        let window = Movable()
        m.windows = { [window.now] }
        /// It scrolls to and fro in a window that is dragged on, and stands there at that time.
        func place(_ t: Double) -> CGRect { Self.here.offsetBy(dx: 100 * t, dy: 50 * abs(sin(t * 4))) }
        func goOn(_ seconds: Double, isSecure: Bool = false) {
            box.t += seconds
            window.now.rect.origin.x = 100 * box.t
            password.now = .here(place(box.t), isSecure: isSecure)
        }
        func follow(_ steps: Int) throws { for _ in 0..<steps { goOn(0.016); let step = try #require(box.step); #expect(step()) } }
        /// The look at a picture that the screen showed a moment ago.
        func look(isSecure: Bool = false) -> (SecureFieldMask.Found, isRight: Bool) {
            let shown = box.t
            goOn(0.012, isSecure: isSecure)
            let found = m.look(scope, since: shown)
            while !box.queued.isEmpty { box.queued.removeFirst()() }
            return (found, !found.isTooOld && found.known.contains { $0.contains(place(shown)) })
        }
        #expect(!look(isSecure: true).0.isTooOld && box.step == nil, "dots tell nobody anything")
        goOn(0.25)
        #expect(look().0.isTooOld, "now it can be read, and nobody knows where it was a moment ago")
        for _ in 0..<12 {
            try follow(15)
            #expect(look().isRight)
        }
        // The Mac was busy.
        goOn(0.15)
        #expect(look().0.isTooOld)
        try follow(3)
        #expect(look().isRight)
        // Its page shows dots, then letters in another field, and nobody has to wait for that one.
        goOn(0.016, isSecure: true)
        try follow(2)
        let other = Typed(2, place(box.t), isSecure: false)
        password.now = .gone
        m.scan = { _ in box.scans += 1; return .init(fields: [other.field!]) }
        let scans = box.scans
        for _ in 0..<4 { box.t += 0.016; let step = try #require(box.step); #expect(step()) }
        #expect(box.scans == scans + 1)
        #expect(!m.look(scope, since: box.t - 0.004).isTooOld && m.look(scope).known.contains { $0.contains(other.field!.rect) })
        // Nobody looks any more.
        box.t += 1.1
        let last = try #require(box.step)
        #expect(!last())
        box.step = nil
        #expect(m.look(scope).isTooOld && box.step != nil, "until somebody does again")
    }

    /// Its page may go on while its app is too busy to say so.
    @Test func whileAnAppSaysNothingOfAPasswordThatCouldBeReadItsWindowIsBlack() throws {
        let password = Typed(1, Self.here, isSecure: false)
        password.isNamedSo = true
        let (m, box, _) = watching(password)
        m.windows = { [Self.its] }
        func look(after seconds: Double) throws -> SecureFieldMask.Found {
            for _ in 0..<Int(seconds / 0.016) { box.t += 0.016; _ = box.step?() }
            return m.look(.screen(front: 42), since: box.t - 0.004)
        }
        _ = try look(after: 0)
        #expect(try look(after: 0.1).known == [Self.here])
        password.now = .silent
        #expect(try look(after: 0.2).isTooOld, "it may only be a moment")
        let black = try look(after: 0.5)
        #expect(!black.isTooOld && black.known.contains(Self.its.rect), "the video goes on")
        password.now = .here(Self.further, isSecure: false)
        _ = try look(after: 0.1)
        #expect(try look(after: 0.3).known == [Self.further])
    }

    final class Movable: @unchecked Sendable { var now = Window(id: 1, pid: 42, rect: CGRect(x: 0, y: 0, width: 400, height: 300)) }

    /// An app says where a field is a moment after its window went on, and the page may put another field in its place just then.
    @Test func aFieldGoesWithItsWindowBeforeItsAppSaysSo() {
        let password = Typed(1, Self.here, isSecure: false), other = Typed(2, Self.here.offsetBy(dx: 200, dy: 0), isSecure: false)
        password.isNamedSo = true
        let (m, box) = mask { _ in .none }
        let window = Movable()
        m.windows = { [window.now] }
        m.scan = { _ in .init(fields: [password.field].compactMap(\.self)) }
        _ = m.look(.screen(front: 42))
        box.t += 0.02
        window.now.rect.origin.x = 200
        #expect(m.look(.screen(front: 42)).known.contains { $0.contains(Self.here.offsetBy(dx: 200, dy: 0)) })
        box.t += 0.02
        m.scan = { _ in .init(fields: [other.field].compactMap(\.self)) }
        password.now = .gone
        #expect(m.look(.screen(front: 42)).known.contains { $0.contains(Self.here.offsetBy(dx: 200, dy: 0)) })
        box.t += 5
        #expect(m.look(.screen(front: 42)).verdict == .mask([Self.here.offsetBy(dx: 200, dy: 0)]), "nothing says of it that it takes a password, but it stands where one stood")
    }

    @Test func nobodyKnowsWhereAPasswordWasBeforeItWasFound() {
        let password = Typed(1, Self.here, isSecure: true)
        let (m, box) = mask { _ in .none }
        m.scan = { _ in .init(fields: [password.field!]) }
        box.t = 10
        #expect(m.look(.screen(front: 42), since: 9.9).isTooOld)
        #expect(!m.look(.screen(front: 42), since: 10).isTooOld)
        // Another one that takes its place is known from where that one was.
        let other = Typed(2, Self.here, isSecure: true)
        password.now = .gone
        m.scan = { _ in .init(fields: [other.field!]) }
        box.t = 11
        let found = m.look(.screen(front: 42), since: 10.9)
        #expect(!found.isTooOld && found.known.contains { $0.contains(Self.here) })
    }

    @Test func whileAPasswordMovesNoAnswerServesTwice() {
        let password = Typed(1, Self.here, isSecure: true)
        let (m, box, _) = watching(password)
        #expect(!m.look(.screen(front: 42)).servesOnce)
        password.now = .here(Self.further, isSecure: true)
        #expect(m.look(.screen(front: 42)).servesOnce, "it may be somewhere else by the next picture")
        box.t += 0.1
        #expect(m.look(.screen(front: 42)).servesOnce)
        box.t += 0.3
        _ = m.look(.screen(front: 42))
        #expect(!m.look(.screen(front: 42)).servesOnce, "dots at rest")
    }

    @Test func aFieldThatSaysItsNameIsAPasswordIsCoveredThoughNobodySawItsDots() {
        let password = Typed(1, Self.here, isSecure: false), name = Typed(2, Self.further, isSecure: false)
        password.isNamedSo = true
        #expect(watching(password, name).0.look(.screen(front: 42)).verdict == .mask([Self.here]))
        for word in ["Password", "new-password", "Repeat your PASSWORD", "Contrasena", "Mot de passe", "パスワードを入力"] { #expect(SecureFieldMask.namesAPassword(["", word]), "\(word)") }
        for word in ["Search", "Passport number", "E-mail", "Pass the salt"] { #expect(!SecureFieldMask.namesAPassword([word]), "\(word)") }
    }

    @Test func aFieldTheScanDidNotComeAcrossStaysCoveredWhileItCanBeSeen() {
        let password = Typed(1, Self.here, isSecure: true)
        var isCapped = false
        let (m, box, scan) = watching(password, capped: { isCapped })
        isCapped = true
        m.scan = { _ in .init(fields: [], capped: isCapped) }
        scan()
        #expect(m.look(.screen(front: 42)).verdict == .mask([Self.here]))
        // Its page is behind another tab, and there it is switched to show its letters.
        isCapped = false
        password.isSeen = false
        password.now = .here(Self.here, isSecure: false)
        scan()
        box.t += 0.3
        #expect(m.look(.screen(front: 42)).verdict == .mask([]))
        password.isSeen = true
        #expect(m.look(.screen(front: 42)).verdict == .mask([Self.here]), "back in its tab, nobody forgot what it is")
        password.now = .gone
        for _ in 0..<2 { scan() }
        #expect(m.look(.screen(front: 42)) == .mask([]))
    }

    @Test func theFieldInFocusIsRememberedWhateverAScanFinds() {
        let password = Typed(1, Self.here, isSecure: true)
        let (m, box) = mask { _ in if case .here(let rect, true) = password.now { .secure(rect) } else { .none } }
        m.inFocus = { password.field }
        m.scan = { _ in .init(fields: []) }  // it is in a panel that the app does not list
        #expect(m.look(.screen(front: 42)) == .mask([Self.here]))
        password.now = .here(Self.here, isSecure: false)
        box.t = 9
        #expect(m.look(.screen(front: 42)).verdict == .mask([Self.here]))
    }

    // MARK: What nobody looked at before

    @Test func nothingOfAnAppIsSeenBeforeItsFirstScan() {
        let password = Typed(1, Self.here, isSecure: true)
        let (m, box) = mask { _ in .none }
        m.scan = { _ in box.scans += 1; return .init(fields: [password.field!]) }
        #expect(m.look(.screen(front: 42)) == .mask([Self.here]) && box.scans == 1, "waited for")
        box.t = 1
        #expect(m.look(.screen(front: 42)) == .mask([Self.here]) && box.scans == 1 && box.queued.count == 1, "the next ones run beside the pictures")
    }

    /// Says nothing of what is in it.
    static let nothing: SecureFieldMask.Scan = { var scan = SecureFieldMask.Scan(fields: []); scan.isPart = true; return scan }()

    @Test func nothingOfAnAppIsSeenUntilItSaidEverything() {
        let password = Typed(1, of: 7, Self.here, isSecure: false)
        password.isNamedSo = true
        let front = Window(id: 1, pid: 42, rect: CGRect(x: 0, y: 200, width: 400, height: 300)), behind = Window(id: 2, pid: 7, rect: CGRect(x: 0, y: 0, width: 400, height: 300))
        let (m, box) = mask { _ in .none }
        m.windows = { [front, behind] }
        m.scan = { pid in pid == 7 ? Self.nothing : .init(fields: []) }
        func looks(_ from: Double, _ to: Double) -> SecureFieldMask.Found {
            for t in stride(from: from, through: to, by: 0.05) {
                box.t = t
                _ = m.look(.screen(front: 42))
                while !box.queued.isEmpty { box.queued.removeFirst()() }
            }
            return m.look(.screen(front: 42))
        }
        // An AI waits, and a friend sees its window black, but not the one in front of it.
        let found = looks(0, 1)
        #expect(found.verdict == .hold(.appUnknown))
        func isBlack(_ x: Double, _ y: Double) -> Bool { found.known.contains { $0.contains(CGPoint(x: x, y: y)) } }
        #expect(isBlack(5, 5) && isBlack(395, 195) && !isBlack(200, 250))
        #expect(m.look(.app(42)).verdict == .mask([]), "only that app is shared")
        // Then it does.
        m.scan = { pid in .init(fields: pid == 7 ? [password.field!] : []) }
        #expect(looks(1.05, 1.3).verdict == .mask([Self.here]))
        // One that never says it is like any other after a while.
        let (n, nbox) = mask { _ in .none }
        n.scan = { _ in nbox.scans += 1; return Self.nothing }
        for i in 0..<100 {
            nbox.t = Double(i) * 0.05
            #expect(n.look(.app(42)).verdict == (nbox.t < 3.1 ? .hold(.appUnknown) : .mask([])), "\(nbox.t)")
            while !nbox.queued.isEmpty { nbox.queued.removeFirst()() }
        }
    }

    @Test func aPlaceStaysCoveredWhileItsAppSaysNothing() {
        let password = Typed(1, Self.here, isSecure: true)
        let (m, box, scan) = watching(password)
        password.now = .gone
        m.scan = { _ in Self.nothing }
        for _ in 0..<9 {
            scan()
            #expect(m.look(.screen(front: 42)).known == [Self.here])
        }
        m.scan = { _ in .init(fields: []) }
        scan()
        box.t += 0.3
        #expect(m.look(.screen(front: 42)).verdict == .mask([]))
    }

    @Test func aFieldFoundTooLateIsCoveredThoughItsWindowWentAway() {
        let password = Typed(1, Self.here, isSecure: true)
        let (m, box) = mask { _ in .none }
        // When the picture was taken, its window was in front. Now another one is.
        m.windows = { [Self.over, Self.its] }
        m.scan = { pid in .init(fields: pid == 42 ? [password.field!] : []) }
        box.t = 10
        let found = m.look(.screen(front: 7), since: 9.9)
        #expect(found.known == [Self.here] && found.isTooOld)
        #expect(m.look(.screen(front: 7), since: 10).verdict == .mask([]))
    }

    /// The first scan of app 42 goes on until it is told to end, beside whoever waits for it.
    func slow() -> (SecureFieldMask, Box, began: DispatchSemaphore, goOn: DispatchSemaphore) {
        let (m, box) = mask { _ in .none }, began = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0), password = Typed(1, Self.here, isSecure: true)
        m.background = { DispatchQueue.global().async(execute: $1) }
        m.windows = { [Self.its] }
        m.scan = { _ in began.signal(); goOn.wait(); return .init(fields: [password.field!]) }
        return (m, box, began, goOn)
    }

    @Test func whoeverComesWhileAnAppIsScannedForTheFirstTimeWaitsToo() {
        let (m, _, _, goOn) = slow()
        m.firstWait = 0
        #expect(m.look(.app(42)).verdict == .hold(.appUnknown))
        m.firstWait = 600  // so that no slow Mac makes this one red
        goOn.signal()
        #expect(m.look(.app(42)).verdict == .mask([Self.here]))
    }

    /// On a busy Mac an app may take long to say what is in it, and one that hangs never does.
    @Test func nothingOfAnAppIsSeenHoweverLongItsFirstScanTakes() {
        let (m, box, began, goOn) = slow()
        m.firstWait = 0.01
        func isBlack(_ found: SecureFieldMask.Found) -> Bool { found.known == [Self.its.rect] && found.servesOnce }
        for t in [0, 0.5, 2.9] {
            box.t = t
            let found = m.look(.screen(front: 42))
            #expect(found.verdict == .hold(.appUnknown) && isBlack(found), "black for a friend, and an AI waits")
        }
        for t in [3.0, 60] {
            box.t = t
            let found = m.look(.screen(front: 42))
            #expect(found.verdict == .mask([Self.its.rect]) && isBlack(found), "an AI sees the rest by now")
            #expect(m.look(.app(42)).verdict == .hold(.appUnknown), "here there is no rest")
        }
        began.wait()
        #expect(began.wait(timeout: .now()) == .timedOut, "one scan at a time")
        goOn.signal()
        m.firstWait = 600
        #expect(m.look(.app(42)).verdict == .mask([Self.here]) && m.look(.screen(front: 42)).verdict == .mask([Self.here]))
    }

    @Test func anAppThatStoppedAnsweringStaysBlackUntilItAnswers() {
        let (m, box) = mask { _ in .none }, password = Typed(1, Self.here, isSecure: true)
        var cut = SecureFieldMask.Scan(fields: [], isPart: true, isCut: true)
        m.windows = { [Self.its] }
        m.scan = { _ in cut }
        func look(at t: Double) -> SecureFieldMask.Found {
            box.t = t
            _ = m.look(.screen(front: 42))
            while !box.queued.isEmpty { box.queued.removeFirst()() }
            return m.look(.screen(front: 42))
        }
        for t in [0, 2.9] { #expect(look(at: t).verdict == .hold(.appUnknown)) }
        for t in [3.1, 60, 600] { #expect(look(at: t).verdict == .mask([Self.its.rect])) }
        cut = .init(fields: [password.field!])
        #expect(look(at: 601).verdict == .mask([Self.here]))
        // Once it is known it stays so. It only says nothing new while it hangs.
        cut = .init(fields: [], isPart: true, isCut: true)
        #expect(look(at: 700).verdict == .mask([Self.here]))
    }

    @Test func rowsOutOfSightAreScannedNowAndThenAndWhenAWindowOpens() {
        let (m, box) = mask { _ in .none }, below = Typed(1, Self.further, isSecure: true), here = Typed(2, Self.here, isSecure: true)
        var open = [Self.its], all = [Double]()
        m.windows = { open }
        m.scan = { _ in .init(fields: [here.field!], isShort: true) }
        m.scanAll = { _ in all.append(box.t); box.t += 0.1; return .init(fields: [below.field!], capped: true, isPart: true, isCut: true) }
        func look() -> Set<CGFloat> { Set(m.look(.screen(front: 42)).known.map(\.minY)) }
        #expect(look() == [Self.here.minY, Self.further.minY])
        for t in 1...20 {
            box.t = Double(t)
            if t == 5 { open.append(Window(id: 9, pid: 42, rect: Self.its.rect)) }
            #expect(look() == [Self.here.minY, Self.further.minY])
            while !box.queued.isEmpty { box.queued.removeFirst()() }
        }
        #expect(all == [0, 5, 16])
    }

    @Test func anAppBehindIsScannedWhenSomethingChangesInItsWindows() {
        let (m, box) = mask { _ in .none }
        let front = Window(id: 1, pid: 42, rect: CGRect(x: 0, y: 200, width: 400, height: 300)), behind = Window(id: 2, pid: 7, rect: CGRect(x: 0, y: 0, width: 400, height: 500))
        m.windows = { [front, behind] }
        var took = 0.0
        m.scan = { pid in if pid == 7 { box.scans += 1; box.t += took }; return .init(fields: []) }
        func looks(_ seconds: Double, changed: [CGRect]?) -> Int {
            box.scans = 0
            for _ in 0..<Int(seconds / 0.05) {
                box.t += 0.05
                _ = m.look(.screen(front: 42), changed: changed)
                while !box.queued.isEmpty { box.queued.removeFirst()() }
            }
            return box.scans
        }
        _ = looks(100, changed: [])
        #expect(looks(10, changed: []) == 0)
        #expect(looks(10, changed: [CGRect(x: 100, y: 300, width: 50, height: 50)]) == 0, "that is in the window in front of it")
        #expect((13...20).contains(looks(10, changed: [CGRect(x: 100, y: 100, width: 50, height: 50)])))
        #expect((13...20).contains(looks(10, changed: nil)), "nobody knows where")
        took = 0.1
        #expect((4...6).contains(looks(10, changed: nil)), "a long one is made more rarely")
        // What changed while nobody looked for it isn't forgotten.
        took = 0
        _ = looks(9, changed: [])
        _ = m.look(.screen(front: 42), changed: [CGRect(x: 100, y: 100, width: 1, height: 1)])
        #expect(looks(1, changed: []) == 1)
    }

    @Test func everyOtherAppInSightIsScannedBeforeItIsSeenAndThenEverMoreRarely() {
        let shown = Typed(1, of: 7, Self.here, isSecure: false)
        shown.isNamedSo = true  // it showed its letters before anybody looked
        let (m, box) = mask { _ in .none }
        let lock = NSLock()
        var scanned: [pid_t: [Double]] = [:]
        m.windows = { [(42, 0), (7, 0), (8, 3), (9, 25)].map { Window(pid: $0.0, rect: CGRect(x: 0, y: 0, width: 400, height: 300), layer: $0.1) } }
        m.scan = { pid in lock.withLock { scanned[pid, default: []].append(box.t) }; return .init(fields: pid == 7 ? [shown.field!] : []) }
        #expect(m.look(.screen(front: 42)).verdict == .mask([Self.here]) && scanned.count == 3)
        #expect(m.look(.app(42)).verdict == .mask([]), "only that app is shared")
        for t in 1...200 {
            box.t = Double(t)
            _ = m.look(.screen(front: 42), changed: [])
            while !box.queued.isEmpty { box.queued.removeFirst()() }
        }
        #expect(scanned[8] == [0, 1, 3, 7, 15, 31, 63, 123, 183] && scanned[7] == scanned[8])
        #expect(scanned[42]?.count == 201)
    }

    @Test func anAppBehindIsScannedAtOnceWhenItOpensAWindow() {
        let (m, box) = mask { _ in .none }
        var open = [Window(id: 1, pid: 42, rect: Self.its.rect), Window(id: 2, pid: 7, rect: Self.its.rect)]
        m.windows = { open }
        m.scan = { pid in if pid == 7 { box.scans += 1 }; return .init(fields: []) }
        func looks(_ times: Int) {
            for _ in 0..<times {
                box.t += 0.25
                _ = m.look(.screen(front: 42), changed: [])
                while !box.queued.isEmpty { box.queued.removeFirst()() }
            }
        }
        looks(40)
        #expect(box.scans == 4, "at 0, 1, 3 and 7 seconds")
        open.append(Window(id: 3, pid: 7, rect: Self.over.rect))
        looks(1)
        #expect(box.scans == 5)
        looks(4)
        #expect(box.scans == 6, "and a second later")
        open.append(Window(id: 4, pid: 7, rect: Self.over.rect, layer: 101))
        looks(2)
        #expect(box.scans == 6, "a menu is no window")
    }

    @Test func whoShowsPicturesHearsWhenThereIsMoreToHide() {
        var fields: [CGRect] = []
        let (m, box) = mask { _ in .none }
        m.scan = { _ in .init(rects: fields) }
        let who = Box()
        m.news(for: who) { _ in who.scans += 1 }
        let scan = {
            box.t += 1
            _ = m.look(.app(42))
            while !box.queued.isEmpty { box.queued.removeFirst()() }
        }
        scan()
        #expect(who.scans == 0, "nothing is news")
        fields = [Self.here]
        scan()
        #expect(who.scans == 1)
        scan()
        #expect(who.scans == 1)
        m.news(for: who, nil)
        fields = []
        scan()
        #expect(who.scans == 1)
    }

    @Test func aHeldFrameSaysWhichFieldsAreKnown() {
        let password = Typed(1, Self.here, isSecure: true)
        let (m, _, _) = watching(password)
        m.focused = { _ in .unknown }
        let found = m.look(.screen(front: 42))
        #expect(found.verdict == .hold(.focusedUnknown) && found.known == [Self.here])
    }

    /// Public #1280: our own windows are scanned on main (a worker walking our
    /// SwiftUI children could wait for main while holding the Accessibility
    /// lock the next focus check needs), in both capture modes. The focused
    /// field is masked on every frame meanwhile; other apps stay in the background.
    @Test func ownWindowsAreScannedOnMainInBothCaptureModes() async {
        let pid = getpid()
        let other = CGRect(x: 50, y: 90, width: 80, height: 20)
        for scope in [SecureFieldMask.Scope.screen(front: pid), .app(pid)] {
            let (m, box) = mask { _ in .secure(Self.secureField) }
            m.scan = { target in
                #expect(target == pid)
                #expect(Thread.isMainThread)
                return .init(rects: [other])
            }
            // Somebody waits for the first one, so main has to be free for it.
            _ = await Task.detached { m.verdict(scope) }.value
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            #expect(box.queued.isEmpty)
            #expect(m.verdict(scope) == .mask([Self.secureField, other]))
            // A different process keeps its background scan and its own mask.
            m.scan = { _ in .init(rects: []) }
            #expect(m.verdict(.app(pid + 1)) == .mask([Self.secureField]))
            box.t = 1
            #expect(m.verdict(.app(pid + 1)) == .mask([Self.secureField]))
            #expect(box.queued.count == 1)
        }
    }

    /// The holds do not change for our own app: no Accessibility, or a focus
    /// that cannot be checked, still holds the frame before any scan.
    @Test func ownWindowsStillHoldWhenFocusIsUnknown() {
        let pid = getpid()
        let (m, box) = mask { _ in .unknown }
        m.scan = { _ in Issue.record("no scan before a hold"); return .init(rects: []) }
        #expect(m.verdict(.app(pid)) == .hold(.focusedUnknown))
        box.trusted = false
        let (n, nbox) = mask { _ in .none }
        nbox.trusted = false
        #expect(n.verdict(.screen(front: pid)) == .hold(.noAccess))
        #expect(box.queued.isEmpty && nbox.queued.isEmpty)
    }

    @Test func theFocusedFieldIsMaskedOnEveryFrameAndTheScanIsCached() {
        let (m, box) = mask { _ in .secure(CGRect(x: 1, y: 1, width: 5, height: 5)) }
        guard case .mask(let two) = m.verdict(.screen(front: 42)) else { Issue.record("held"); return }
        #expect(two.count == 2 && box.scans == 1)
        box.queued.removeAll()
        box.t = 0.2
        #expect(m.verdict(.screen(front: 42)) == .mask(two) && box.queued.isEmpty)
        box.t = 0.6
        _ = m.verdict(.screen(front: 42))
        #expect(box.queued.count == 1)  // stale: rescans in the background, old result meanwhile
        box.queued.removeAll()
        #expect(m.verdict(.app(7)) == .mask([CGRect(x: 1, y: 1, width: 5, height: 5)]))  // never another app's fields
    }

    @Test func wholeScreenAsksSystemWideFocusEvenWithoutAFrontApp() {
        // A password prompt in a non-activating panel: the front app is unknown
        // or another one, but the system-wide focus is that prompt.
        var asked: [SecureFieldMask.Scope] = []
        let (m, _) = mask { scope in asked.append(scope); return .secure(Self.secureField) }
        #expect(m.verdict(.screen(front: nil)) == .mask([Self.secureField]))
        #expect(asked == [.screen(front: nil)])
    }

    @Test func eachFocusedFailureHoldsTheFrame() {
        let cases: [(SecureFieldMask.FocusedField, SecureFieldMask.Hold)] = [(.unknown, .focusedUnknown), (.noBounds, .noBounds),
                                                                             (.noAccess, .noAccess)]
        for (focused, hold) in cases {
            let (m, box) = mask { _ in focused }
            #expect(m.verdict(.screen(front: 42)) == .hold(hold))
            #expect(m.verdict(.app(42)) == .hold(hold))
            #expect(box.queued.isEmpty)  // nothing else is read for a held frame
        }
    }

    @Test func withoutAccessibilityEveryFrameIsHeld() {
        var probes = 0
        let (m, box) = mask { _ in probes += 1; return .none }
        box.trusted = false
        #expect(m.verdict(.screen(front: 42)) == .hold(.noAccess))
        #expect(m.verdict(.app(42)) == .hold(.noAccess))
        #expect(probes == 0)
        // Allowed later: frames flow once the cached answer is a second old.
        box.trusted = true
        box.t = 1.5
        #expect(m.verdict(.screen(front: nil)) == .mask([]))
    }

    // MARK: A hold that lasts

    @Test func aRestartedCaptureContinuesTheFrameNumbering() {
        var cfg = SessionConfig()
        cfg.captureEnabled = false
        cfg.inputTap = false
        let s = ClientSession(config: cfg)
        #expect(s.newCapturer().seq == 0)
        s.lastFrameSeq = 40
        #expect(s.newCapturer().seq == 40)  // the next frame is 41, which the brain accepts
    }

    @Test func aLastingHoldIsReportedOncePerReasonAndClearedWhenFramesFlow() throws {
        let capture = ScreenCapturer(options: CaptureOptions(), clock: SessionClock()) { _ in }
        var reports: [SecureFieldMask.Hold?] = []
        capture.onHold = { why, _ in reports.append(why) }
        var verdict = SecureFieldMask.Found.hold(.noBounds)
        capture.secureFields = { _, _, _ in verdict }
        // Under the threshold (2 s by default): nothing reported yet.
        capture.emit(try Self.white(), width: 160, height: 120, changed: [], area: Self.area)
        #expect(reports.isEmpty && capture.holdSince != nil)
        capture.holdReportAfter = 0
        for _ in 0..<3 { capture.emit(try Self.white(), width: 160, height: 120, changed: [], area: Self.area) }
        #expect(reports == [.noBounds])
        verdict = .hold(.noAccess)
        capture.emit(try Self.white(), width: 160, height: 120, changed: [], area: Self.area)
        #expect(reports == [.noBounds, .noAccess])
        verdict = .mask([])
        capture.emit(try Self.white(), width: 160, height: 120, changed: [], area: Self.area)
        #expect(reports == [.noBounds, .noAccess, nil] && capture.holdSince == nil)
    }

    @Test func theSessionTellsTheBrainFramesAreHeld() {
        var cfg = SessionConfig()
        cfg.captureEnabled = false
        cfg.inputTap = false
        let s = ClientSession(config: cfg)
        var sent: [Envelope] = []
        s.connection.sentTap = { sent.append($0) }
        s.heldFrames(.noBounds, since: 4.5)
        let held = sent.last { $0.type == EventType.clientState }
        guard case .object(let o) = held?.data else { Issue.record("no client.state"); return }
        #expect(o["frames_held"] == .string(SecureFieldMask.Hold.noBounds.rawValue))
        #expect(o["frames_held_since"] == .number(4.5))
        s.heldFrames(nil, since: 0)
        guard case .object(let after) = sent.last(where: { $0.type == EventType.clientState })?.data else { Issue.record("no client.state"); return }
        #expect(after["frames_held"] == nil)
    }

    @Test func aCappedScanIsLoggedOncePerApp() {
        let (m, box) = mask { _ in .none }
        m.scan = { _ in .init(rects: [], capped: true) }
        var logs: [String] = []
        m.onLog = { logs.append($0) }
        _ = m.verdict(.app(42))
        box.t = 1
        _ = m.verdict(.app(42))
        box.queued.removeFirst()()
        #expect(logs.count == 1 && logs[0].contains("stopped at its limit"))
    }

    // MARK: A hung app

    @Test func aHungProbeNeverStallsCapture() {
        let prober = Prober()
        let release = DispatchSemaphore(value: 0)
        let start = Date()
        // The app does not answer (as under kill -STOP): the frame is held after the limit.
        #expect(prober.run(limit: 0.1) { release.wait(); return .none } == .unknown)
        #expect(Date().timeIntervalSince(start) < 0.5)
        // While that probe is still stuck, the next frames are held at once.
        let again = Date()
        #expect(prober.run(limit: 0.1) { .none } == .unknown)
        #expect(Date().timeIntervalSince(again) < 0.05)
        // Once it returns, probes answer again.
        release.signal()
        var answered = SecureFieldMask.FocusedField.unknown
        for _ in 0..<50 where answered == .unknown {
            answered = prober.run(limit: 0.1) { .secure(Self.secureField) }
            if answered == .unknown { usleep(10_000) }
        }
        #expect(answered == .secure(Self.secureField))
    }
}
