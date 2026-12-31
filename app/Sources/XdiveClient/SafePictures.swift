import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import ShareLiveData
import XdiveCore

/// The pictures of a screen or a window on their way to friends. The video never stops: where a password is, or a mark that covers
/// something, it is black.
///
/// Sometimes the app can't tell where a secret goes that somebody types. Then the windows of the app that has the keyboard are
/// black for as long as the Mac says that one is typed.
///
/// Everything here runs on `queue`.
final class SafePictures: @unchecked Sendable {
    /// What is shared.
    enum Shared {
        case display(CGDirectDisplayID)
        case window(CGWindowID, of: pid_t)
    }

    let shared: Shared
    let gate: PictureGate
    /// A picture that the screen showed then may have something in it that is kept out.
    private let isFromBefore: (UInt64) -> Bool
    private let onPicture: (CVPixelBuffer, UInt64) -> Void
    private let frame: (CGWindowID) -> CGRect?
    private let display: (CGDirectDisplayID) -> DisplayGeometry?
    private let black = Blackener()
    private let queue: DispatchQueue

    /// `isLeftOut`: a window that is not in these pictures.
    init(_ shared: Shared, queue: DispatchQueue, mask: SecureFieldMask = .shared, isLeftOut: @escaping (SecureFieldMask.Window) -> Bool = { $0.pid == getpid() },
         look: ((SecureFieldMask.Scope, _ shown: Double, _ changed: [CGRect]?, (SecureFieldMask.Window) -> Bool) -> SecureFieldMask.Found)? = nil,
         windows: @escaping (pid_t) -> [PictureGate.Window] = { ScreenCapturer.windowBounds(pid: $0) },
         frame: @escaping (CGWindowID) -> CGRect? = { RoomVideoSender.windowFrame($0) },
         display: @escaping (CGDirectDisplayID) -> DisplayGeometry? = { Displays.geometry(for: $0) },
         isFromBefore: @escaping (UInt64) -> Bool = { _ in false }, onPicture: @escaping (CVPixelBuffer, UInt64) -> Void) {
        (self.shared, self.queue, self.frame, self.display, self.isFromBefore, self.onPicture) = (shared, queue, frame, display, isFromBefore, onPicture)
        let look = look ?? { mask.look($0, since: $1, changed: $2, without: $3) }
        gate = PictureGate(queue: queue, mask: mask, isForPeople: true, ask: { now, shown, changed in
            func found(_ scope: SecureFieldMask.Scope, _ changed: [CGRect]?) -> SecureFieldMask.Found {
                var found = look(scope, shown, changed, isLeftOut)
                if case .hold(let why) = found.verdict { found.verdict = .mask(found.known + Self.unknown(why, now, in: scope, windows)) }
                return found
            }
            guard case .window(let id, let app) = shared else { return .init(found: found(.screen(front: now.front), changed)) }
            // It may be moved between a picture and the look, so everything in it is counted from its own corner.
            guard let place = frame(id) else { return .init(found: .mask([Self.everything])) }
            var its = found(.app(app), nil)
            if its.servesOnce, frame(id) != place { its.isTooOld = true }  // or in the middle of the look
            return .init(found: its.counted(from: place.origin))
        }, fields: { if case .mask(let fields) = $0.verdict { fields } else { nil } })
        gate.pass = { [weak self] picture, cover in self?.hand(picture, cover) ?? false }
    }

    static let everything = CGRect(x: -1e6, y: -1e6, width: 2e6, height: 2e6)

    /// What else is black while nobody can tell where a secret goes: every window of the app that has the keyboard, or of the
    /// only app that is shared as long as that one isn't known. Everything, while macOS lets nobody look for passwords.
    static func unknown(_ why: SecureFieldMask.Hold, _ now: PictureGate.Moment, in scope: SecureFieldMask.Scope,
                        _ windows: (pid_t) -> [PictureGate.Window]) -> [CGRect] {
        if why == .noAccess { return [everything] }
        var app = now.isSecret || why == .noBounds ? now.front : nil
        if case .app(let only) = scope, app != only { app = why == .appUnknown ? only : nil }  // it is typed elsewhere
        return app.map(windows)?.map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) } ?? []
    }

    /// A picture as it came from ScreenCaptureKit, from any thread but `queue`. `asked`: when somebody asked for it, on the computer's own
    /// clock. The screen didn't show it before that.
    func take(_ sample: CMSampleBuffer, asked: UInt64? = nil) { queue.async { self.add(sample, asked: asked) } }

    /// The same, on `queue`.
    func add(_ sample: CMSampleBuffer, asked: UInt64? = nil) {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let (w, h) = (CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels))
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        guard w >= 2, h >= 2, let area = area(info, w, h) else { return }
        let shown = CMSampleBufferGetPresentationTimeStamp(sample)
        gate.take(.init(pixels: pixels, area: area, shownAt: asked ?? Self.nanoseconds(shown), changed: LiveArea.changed(info)))
    }

    /// Nobody gets anything after this.
    func close() {
        queue.async { [self] in
            gate.pass = { _, _ in false }
            gate.rest()
        }
    }

    /// False: nobody gets it.
    private func hand(_ picture: PictureGate.Picture, _ cover: [LiveArea]) -> Bool {
        guard !isFromBefore(picture.shownAt), let safe = cover.isEmpty ? picture.pixels : black.copy(of: picture.pixels, black: cover) else { return false }
        onPicture(safe, picture.shownAt)
        return true
    }

    /// The computer's own clock. An unknown time cannot prove the picture used a newer filter.
    static func nanoseconds(_ time: CMTime) -> UInt64 {
        let ns = CMTimeConvertScale(time, timescale: 1_000_000_000, method: .default)
        return ns.isNumeric && ns.value > 0 ? UInt64(ns.value) : 0
    }

    // MARK: Where a picture is

    /// On the screen. What is only one window is counted from its own corner.
    private func area(_ info: [SCStreamFrameInfo: Any]?, _ w: Int, _ h: Int) -> DisplayGeometry? {
        switch shared {
        case .display(let id): return display(id)
        case .window(let id, _):
            if let area = info.flatMap({ Self.area($0, w, h) }) { return area }
            // A picture taken by itself doesn't say it. It has the size the window had then, and fills it.
            guard let frame = frame(id), frame.width > 0, frame.height > 0 else { return nil }
            return DisplayGeometry(id: 0, x: 0, y: 0, widthPt: frame.width, heightPt: frame.height, scale: Double(w) / frame.width)
        }
    }

    /// As macOS says it beside a picture of one window: where in the picture it is drawn, and how large.
    static func area(_ info: [SCStreamFrameInfo: Any], _ w: Int, _ h: Int) -> DisplayGeometry? {
        guard let drawn = (info[.contentRect] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }), let pixels = (info[.scaleFactor] as? NSNumber)?.doubleValue,
              let fits = (info[.contentScale] as? NSNumber)?.doubleValue, pixels > 0, fits > 0 else { return nil }
        let perPoint = pixels * fits
        return DisplayGeometry(id: 0, x: -drawn.minX / fits, y: -drawn.minY / fits, widthPt: Double(w) / perPoint, heightPt: Double(h) / perPoint, scale: perPoint)
    }
}

extension SecureFieldMask.Found {
    func counted(from corner: CGPoint) -> Self {
        func all(_ places: [CGRect]) -> [CGRect] { places.map { $0.offsetBy(dx: -corner.x, dy: -corner.y) } }
        var its = self
        (its.known, its.hidden) = (all(known), all(hidden))
        if case .mask(let fields) = verdict { its.verdict = .mask(all(fields)) }
        return its
    }
}

/// Copies of pictures with black areas in them. The picture itself belongs to ScreenCaptureKit, which goes on using it.
final class Blackener {
    private var pool: CVPixelBufferPool?
    private var made: [Int] = []

    /// Nil: there was no room for one. Then nobody gets this picture.
    func copy(of picture: CVPixelBuffer, black areas: [LiveArea]) -> CVPixelBuffer? {
        guard let copy = fresh(like: picture), CVPixelBufferLockBaseAddress(picture, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        guard CVPixelBufferLockBaseAddress(copy, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(copy, []) }
        let planes = CVPixelBufferIsPlanar(picture) ? CVPixelBufferGetPlaneCount(picture) : 0
        guard planes == 0 || planes == 2 else { return nil }
        for plane in 0..<max(1, planes) {
            guard let from = CVPixelBufferGetBaseAddressOfPlane(picture, plane), let to = CVPixelBufferGetBaseAddressOfPlane(copy, plane) else { return nil }
            let (a, b) = (CVPixelBufferGetBytesPerRowOfPlane(picture, plane), CVPixelBufferGetBytesPerRowOfPlane(copy, plane))
            let rows = CVPixelBufferGetHeightOfPlane(picture, plane)
            if a == b { memcpy(to, from, a * rows) } else { for row in 0..<rows { memcpy(to + row * b, from + row * a, min(a, b)) } }
            // Two by two pixels share a colour, so there the area is half as large, and never too small.
            let (by, bytes) = (plane == 1 ? 2 : 1, planes == 0 ? 4 : 1 + plane)
            let columns = CVPixelBufferGetWidthOfPlane(picture, plane)
            for area in areas {
                let (left, top) = (max(0, Int(area.x) / by), max(0, Int(area.y) / by))
                let right = min(columns, (Int(area.x + area.w) + by - 1) / by), bottom = min(rows, (Int(area.y + area.h) + by - 1) / by)
                guard left < right, top < bottom else { continue }
                for row in top..<bottom {
                    let at = to + row * b + left * bytes
                    if planes == 0 {
                        at.bindMemory(to: UInt32.self, capacity: right - left).update(repeating: 0xFF00_0000, count: right - left)  // BGRA
                    } else {
                        memset(at, plane == 0 ? 16 : 128, (right - left) * bytes)
                    }
                }
            }
        }
        CVBufferPropagateAttachments(picture, copy)
        return copy
    }

    private func fresh(like picture: CVPixelBuffer) -> CVPixelBuffer? {
        let format = CVPixelBufferGetPixelFormatType(picture)
        guard [kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange].contains(format) else { return nil }
        let kind = [CVPixelBufferGetWidth(picture), CVPixelBufferGetHeight(picture), Int(format)]
        if kind != made {
            pool = nil
            let what = [kCVPixelBufferWidthKey: kind[0], kCVPixelBufferHeightKey: kind[1], kCVPixelBufferPixelFormatTypeKey: kind[2],
                        kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as [CFString: Any]
            CVPixelBufferPoolCreate(nil, nil, what as CFDictionary, &pool)
            made = kind
        }
        var copy: CVPixelBuffer?
        // As many as are on their way at once, and no more.
        if let pool { CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, [kCVPixelBufferPoolAllocationThresholdKey: 12] as CFDictionary, &copy) }
        return copy
    }
}
