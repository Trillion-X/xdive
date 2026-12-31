import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import XdiveClient
@testable import XdiveCore

/// What friends see of a shared screen or window: every picture, black where a password is.
@Suite struct SafePicturesTests {
    static let nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, bgra = kCVPixelFormatType_32BGRA
    static let area = DisplayGeometry(id: 1, x: 100, y: 50, widthPt: 64, heightPt: 40, scale: 2)
    static let field = CGRect(x: 110, y: 60, width: 20, height: 8)

    /// A picture that is light everywhere.
    static func picture(_ format: OSType = nv12, _ width: Int = 128, _ height: Int = 80) -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        CVPixelBufferLockBaseAddress(made!, [])
        for plane in 0..<max(1, CVPixelBufferGetPlaneCount(made!)) {
            memset(CVPixelBufferGetBaseAddressOfPlane(made!, plane)!, 200, CVPixelBufferGetBytesPerRowOfPlane(made!, plane) * CVPixelBufferGetHeightOfPlane(made!, plane))
        }
        CVPixelBufferUnlockBaseAddress(made!, [])
        return made!
    }

    static func sample(_ picture: CVPixelBuffer, at seconds: Double = 5) -> CMSampleBuffer {
        var format: CMVideoFormatDescription?, made: CMSampleBuffer?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: picture, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 1000), decodeTimeStamp: .invalid)
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: picture, formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &made)
        return made!
    }

    /// The first value of each pixel: its light, or its blue.
    static func light(_ picture: CVPixelBuffer) -> [[UInt8]] {
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        let from = CVPixelBufferGetBaseAddressOfPlane(picture, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(picture, 0)
        let step = CVPixelBufferIsPlanar(picture) ? 1 : 4
        return (0..<CVPixelBufferGetHeight(picture)).map { y in
            let line = UnsafeRawBufferPointer(start: from + y * row, count: CVPixelBufferGetWidth(picture) * step)
            return step == 1 ? Array(line) : stride(from: 0, to: line.count, by: step).map { line[$0] }
        }
    }

    /// A share, what is known about passwords in it, and what friends got.
    final class Road: @unchecked Sendable {
        let queue = DispatchQueue(label: "test.share"), beside = DispatchQueue(label: "test.share.beside")
        var found = SecureFieldMask.Found.mask([])
        var windows: [pid_t: [PictureGate.Window]] = [:]
        var moment = PictureGate.Moment(front: 42, isSecret: false)
        var before: UInt64 = 0, now = 100.0, shown = 0.0, leavesOut = false, newer = 0
        var newerComes = true, isOver: (() -> Void)?
        /// Where a shared window is, each time somebody asks. The last one stays.
        var frames = [CGRect(x: 100, y: 50, width: 64, height: 40)]
        var asked: [SecureFieldMask.Scope] = [], got: [CVPixelBuffer] = []
        let shared: SafePictures.Shared
        lazy var safe: SafePictures = {
            let safe = SafePictures(shared, queue: queue, isLeftOut: { $0.pid == 9 }, look: { [weak self] scope, shown, _, isLeftOut in
                                        self?.asked.append(scope)
                                        self?.shown = shown
                                        self?.leavesOut = isLeftOut(.init(pid: 9, rect: .zero)) && !isLeftOut(.init(pid: 8, rect: .zero))
                                        return self?.found ?? .hold(.focusedUnknown)
                                    },
                                    windows: { [weak self] in self?.windows[$0] ?? [] },
                                    frame: { [weak self] _ in self.map { $0.frames.count > 1 ? $0.frames.removeFirst() : $0.frames[0] } },
                                    display: { _ in SafePicturesTests.area }, isFromBefore: { [weak self] in $0 < self?.before ?? 0 },
                                    onPicture: { [weak self] picture, _ in self?.got.append(picture) })
            safe.gate.beside = beside
            safe.gate.getNewer = { [weak self] isOver in
                self?.newer += 1
                self?.isOver = isOver
                if self?.newerComes == true { isOver() }
            }
            safe.gate.rests = 1_000_000
            safe.gate.now = { [weak self] in self?.now ?? 0 }
            safe.gate.moment = { [weak self] in self?.moment ?? .init(front: nil, isSecret: false) }
            return safe
        }()
        init(_ shared: SafePictures.Shared = .display(1)) { self.shared = shared }

        /// Gives it a picture a second later, and what friends got of it.
        func take(_ picture: CVPixelBuffer = SafePicturesTests.picture(), at seconds: Double = 5, later: Double = 1) -> CVPixelBuffer? {
            got = []
            queue.sync { now += later }
            safe.take(SafePicturesTests.sample(picture, at: seconds))
            for _ in 0..<3 { queue.sync {}; beside.sync {}; queue.sync {} }
            return got.last
        }
    }

    /// What leaves this Mac goes through the check, or nowhere. What the person sees of their own screens doesn't need it.
    @Test func whatFriendsGetIsChecked() {
        final class Got: @unchecked Sendable { var friends = 0, own = 0 }
        let got = Got(), road = Road(), picture = Self.sample(Self.picture())
        func adapter(_ output: ActorSurfaceOutput, _ safe: SafePictures? = nil) -> IsolatedSCStreamAdapter {
            IsolatedSCStreamAdapter(actorID: "a", providerID: "virtual_display", appName: "", windowTitle: nil, windowID: 0, displayID: 1,
                                    isIsolatedSurface: true, output: output, safe: safe, onEnded: { _ in })
        }
        adapter(.own { _ in got.own += 1 }).take(picture)
        adapter(.buffers { _, _ in got.friends += 1 }).take(picture)
        #expect(got.own == 1 && got.friends == 0, "nobody checked it")
        road.found = .mask([Self.field])
        adapter(.buffers { _, _ in got.friends += 1 }, road.safe).take(picture)
        for _ in 0..<3 { road.queue.sync {}; road.beside.sync {}; road.queue.sync {} }
        #expect(got.friends == 0 && road.got.count == 1 && road.asked.count == 1, "only what the check hands on")
    }

    @Test func aPictureWithNothingToHideIsHandedOnAsItIs() {
        let road = Road(), picture = Self.picture()
        #expect(road.take(picture) === picture)
        #expect(road.asked == [.screen(front: 42)] && road.shown == 5 && road.leavesOut, "whoever is asked knows when it was taken, and which windows are not in it")
    }

    @Test(arguments: [nv12, bgra]) func aPasswordIsBlackAndNothingElse(format: OSType) throws {
        let road = Road(), picture = Self.picture(format)
        road.found = .mask([Self.field])
        let got = try #require(road.take(picture))
        #expect(got !== picture && CVPixelBufferGetPixelFormatType(got) == format)
        let black = CGRect(x: 14, y: 14, width: 52, height: 28)  // two pixels a point, and three points more on every side
        let dark: UInt8 = format == Self.nv12 ? 16 : 0
        let light = Self.light(got)
        for y in 0..<80 {
            for x in 0..<128 { if light[y][x] != (black.contains(CGPoint(x: x, y: y)) ? dark : 200) { Issue.record("\(x) \(y) is \(light[y][x])"); return } }
        }
        #expect(Self.light(picture).allSatisfy { $0.allSatisfy { $0 == 200 } }, "ScreenCaptureKit goes on with its own")
    }

    @Test func theVideoGoesOnWhileNobodyCanTell() throws {
        let road = Road(), picture = Self.picture()
        for why in [SecureFieldMask.Hold.focusedUnknown, .webFieldUnknown] {
            road.found = .hold(why)
            #expect(road.take(picture) === picture)
        }
        // Without Accessibility nothing is known of any app, so friends see nothing.
        road.found = .hold(.noAccess)
        #expect(Self.light(try #require(road.take(picture))).allSatisfy { $0.allSatisfy { $0 == 16 } })
        // What is known is black all the same.
        road.found = .init(verdict: .hold(.webPageHidden), known: [Self.field])
        #expect(Self.light(try #require(road.take(picture)))[20][20] == 16)
    }

    /// The share begins, and a password is found only a moment after the first picture was taken. Its window may have moved in between.
    @Test func aPictureFromBeforeAPasswordWasFoundIsNeverSeen() throws {
        let road = Road(), picture = Self.picture()
        (road.found, road.found.isTooOld) = (.mask([Self.field]), true)
        #expect(road.take(at: 5) == nil)
        for _ in 0..<200 where road.queue.sync(execute: { road.newer }) < 2 { Thread.sleep(forTimeInterval: 0.01) }
        #expect(road.queue.sync { road.newer } >= 2, "nothing moves, so no other one comes by itself: it is asked for until one does")
        #expect(road.take(at: 5.05) == nil)
        road.found.isTooOld = false
        #expect(road.take(at: 4) == nil, "one that took longer than the one after it")
        #expect(Self.light(try #require(road.take(picture, at: 6)))[20][20] == 16)
    }

    /// On a busy Mac a new picture takes seconds. One was asked for every tenth of a second all the same, and memory grew to a gigabyte.
    @Test func whileANewerPictureIsOnItsWayNoOtherOneIsAskedFor() {
        let road = Road()
        (road.found, road.found.isTooOld, road.newerComes) = (.mask([Self.field]), true, false)
        func newer(_ enough: Int) -> Int {
            for _ in 0..<60 where road.queue.sync(execute: { road.newer }) < enough { Thread.sleep(forTimeInterval: 0.01) }
            return road.queue.sync { road.newer }
        }
        #expect(road.take(at: 5) == nil)
        #expect(newer(2) == 1, "the first one isn't there yet")
        road.queue.sync { road.isOver }?()
        #expect(newer(2) == 2, "it brought nothing that may be seen, so one more")
        // One that never comes doesn't end it.
        road.queue.sync { road.now += PictureGate.newerAtMost }
        #expect(newer(3) == 3)
    }

    @Test func whileASecretIsTypedNobodyKnowsWhereThatAppIsBlack() throws {
        let road = Road()
        road.windows[42] = [(x: 100, y: 50, w: 32, h: 40)]
        road.found = .hold(.focusedUnknown)
        road.moment.isSecret = true
        let light = Self.light(try #require(road.take()))
        #expect(light[40][10] == 16 && light[40][120] == 200)
        // A password field that doesn't say where it is.
        road.moment.isSecret = false
        road.found = .hold(.noBounds)
        #expect(Self.light(try #require(road.take()))[40][10] == 16)
    }

    @Test func aSharedWindowIsBlackOnlyForItsOwnSecrets() {
        let now = PictureGate.Moment(front: 42, isSecret: true)
        let windows: (pid_t) -> [PictureGate.Window] = { _ in [(x: 1, y: 2, w: 3, h: 4)] }
        #expect(SafePictures.unknown(.focusedUnknown, now, in: .app(7), windows).isEmpty, "it is typed elsewhere")
        #expect(SafePictures.unknown(.focusedUnknown, now, in: .app(42), windows) == [CGRect(x: 1, y: 2, width: 3, height: 4)])
        #expect(SafePictures.unknown(.focusedUnknown, .init(front: 42, isSecret: false), in: .app(42), windows).isEmpty)
        #expect(SafePictures.unknown(.appUnknown, .init(front: 42, isSecret: false), in: .app(7), windows).count == 1, "nobody knows that app yet")
        for scope in [SecureFieldMask.Scope.screen(front: 42), .app(7)] {
            let all = SafePictures.unknown(.noAccess, .init(front: 42, isSecret: false), in: scope, windows)
            let black = PictureGate.covers(fields: all, width: 3456, height: 2234, area: DisplayGeometry(id: 1, x: -1728, y: 200, widthPt: 1728, heightPt: 1117, scale: 2))
            #expect(black?.map(\.rect) == [CGRect(x: 0, y: 0, width: 3456, height: 2234)], "without Accessibility nobody can say where a password is")
        }
        #expect(SafePictures.unknown(.appUnknown, .init(front: 42, isSecret: false), in: .screen(front: 42), windows).isEmpty, "the ones nobody knows are named")
    }

    /// The window went on by 300 points between its picture and the look at it. In the picture the password is where it always is in it.
    @Test func aPasswordIsBlackWhereItIsInAWindowThatMoves() throws {
        let road = Road(.window(9, of: 42)), picture = Self.picture()
        let light = { (seconds: Double) in Self.light(try #require(road.take(picture, at: seconds))) }
        road.found = .mask([Self.field])
        let still = try light(5)
        #expect(still[20][30] == 16 && still[60][30] == 200)
        (road.frames, road.found) = ([road.frames[0].offsetBy(dx: 300, dy: 0)], .mask([Self.field.offsetBy(dx: 300, dy: 0)]))
        #expect(try light(6) == still)
        // It moves in the middle of the look, while the letters can be read.
        road.found.servesOnce = true
        road.frames = [road.frames[0], road.frames[0], road.frames[0].offsetBy(dx: 8, dy: 0)]
        #expect(road.take(picture, at: 7) == nil)
        #expect(try light(8).contains { $0.contains(16) }, "the one after that is seen again")
    }

    @Test func aPictureFromBeforeTheKeepOutChoiceIsNotShown() {
        let road = Road()
        road.before = 6_000_000_000
        #expect(road.take(at: 5) == nil)
        #expect(road.take(at: 7) != nil)
    }

    @Test func nothingGoesOutAfterTheEnd() {
        let road = Road()
        #expect(road.take() != nil)
        road.beside.suspend()
        road.got = []
        road.queue.sync { road.now += 1 }
        road.safe.take(Self.sample(Self.picture()))
        road.queue.sync {}
        road.safe.close()
        road.beside.resume()
        for _ in 0..<3 { road.queue.sync {}; road.beside.sync {}; road.queue.sync {} }
        #expect(road.got.isEmpty)
        #expect(road.take() == nil)
    }

    /// As macOS wrote it beside a picture of a window of 800 x 600 points, drawn at half its size in the middle of a wider picture.
    @Test func whereAWindowIsInItsPicture() throws {
        let info: [SCStreamFrameInfo: Any] = [.contentRect: CGRect(x: 50, y: 0, width: 400, height: 300).dictionaryRepresentation, .scaleFactor: 2.0, .contentScale: 0.5]
        let area = try #require(SafePictures.area(info, 1000, 600))
        #expect(area.x == -100 && area.y == 0 && area.widthPt == 1000 && area.heightPt == 600)
        #expect(SafePictures.area([:], 1000, 600) == nil)
    }
}
