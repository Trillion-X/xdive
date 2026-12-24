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
            (0..<CVPixelBufferGetWidth(picture)).map { from.load(fromByteOffset: y * row + $0 * step, as: UInt8.self) }
        }
    }

    /// A share, what is known about passwords in it, and what friends got.
    final class Road: @unchecked Sendable {
        let queue = DispatchQueue(label: "test.share"), beside = DispatchQueue(label: "test.share.beside")
        var found = SecureFieldMask.Found.mask([])
        var windows: [pid_t: [PictureGate.Window]] = [:]
        var moment = PictureGate.Moment(front: 42, isSecret: false)
        var before: UInt64 = 0, now = 100.0, shown = 0.0, leavesOut = false, managersRun = false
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
                                    managers: ManagerWindows(windows: { [] }, isOne: { _ in [] }, areRunning: { [weak self] in self?.managersRun ?? false }), display: { _ in SafePicturesTests.area },
                                    isFromBefore: { [weak self] in $0 < self?.before ?? 0 }, onPicture: { [weak self] in self?.got.append($0) })
            safe.gate.beside = beside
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

    /// A password manager may open or be dragged between two pictures, with no other app coming to the front.
    @Test func whileAPasswordManagerRunsEveryPictureIsAskedAbout() throws {
        for (runs, asked) in [(false, 1), (true, 3)] {
            let road = Road()
            road.managersRun = runs
            for _ in 0..<3 { _ = try #require(road.take(later: 0.02)) }
            #expect(road.asked.count == asked)
        }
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
        #expect(SafePictures.unknown(.appUnknown, .init(front: 42, isSecret: false), in: .screen(front: 42), windows).isEmpty, "the ones nobody knows are named")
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

    /// As macOS wrote it beside a picture of a window at 200 100, 800 x 600 points, drawn at half its size in the middle of a wider picture.
    @Test func whereAWindowIsInItsPicture() throws {
        func rect(_ r: CGRect) -> CFDictionary { r.dictionaryRepresentation }
        let info: [SCStreamFrameInfo: Any] = [.screenRect: rect(CGRect(x: 200, y: 100, width: 800, height: 600)), .contentRect: rect(CGRect(x: 50, y: 0, width: 400, height: 300)),
                                              .scaleFactor: 2.0, .contentScale: 0.5]
        let area = try #require(SafePictures.area(info, 1000, 600))
        #expect(area.x == 100 && area.y == 100 && area.widthPt == 1000 && area.heightPt == 600)
        #expect(SafePictures.area([:], 1000, 600) == nil)
    }
}
