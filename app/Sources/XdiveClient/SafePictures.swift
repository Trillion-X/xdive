import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import XdiveCore

/// The pictures of a screen or a window on their way to friends. The video never stops: where a password is, it is black.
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
    private let managers: ManagerWindows
    let gate: PictureGate
    /// A picture this old may show what the person keeps out by now.
    private let isFromBefore: (UInt64) -> Bool
    private let onPicture: (CVPixelBuffer) -> Void
    private let display: (CGDirectDisplayID) -> DisplayGeometry?
    private let black = Blackener()
    private let queue: DispatchQueue

    /// `isLeftOut`: a window that is not in these pictures.
    init(_ shared: Shared, queue: DispatchQueue, isLeftOut: @escaping (SecureFieldMask.Window) -> Bool = { $0.pid == getpid() },
         look: @escaping (SecureFieldMask.Scope, _ shown: Double, _ changed: [CGRect]?, (SecureFieldMask.Window) -> Bool) -> SecureFieldMask.Found = {
             SecureFieldMask.shared.look($0, since: $1, changed: $2, without: $3)
         },
         windows: @escaping (pid_t) -> [PictureGate.Window] = { ScreenCapturer.windowBounds(pid: $0) },
         managers: ManagerWindows = ManagerWindows(), display: @escaping (CGDirectDisplayID) -> DisplayGeometry? = { Displays.geometry(for: $0) },
         isFromBefore: @escaping (UInt64) -> Bool = { _ in false }, onPicture: @escaping (CVPixelBuffer) -> Void) {
        (self.shared, self.queue, self.managers, self.display, self.isFromBefore, self.onPicture) = (shared, queue, managers, display, isFromBefore, onPicture)
        gate = PictureGate(queue: queue, ask: { now, shown, changed in
            let scope: SecureFieldMask.Scope = if case .window(_, let app) = shared { .app(app) } else { .screen(front: now.front) }
            var found = look(scope, shown, changed, isLeftOut)
            if case .hold(let why) = found.verdict { found.verdict = .mask(found.known + Self.unknown(why, now, in: scope, windows)) }
            if case .display = shared, case .mask(let fields) = found.verdict { 
                found.verdict = .mask(fields + managers.toCover(without: isLeftOut))
                // One may open or be dragged while no other app comes to the front, so each picture is asked about.
                if managers.areRunning() { found.servesOnce = true }
            }
            return .init(found: found)
        }, fields: { if case .mask(let fields) = $0.verdict { fields } else { nil } })
        gate.pass = { [weak self] picture, cover in self?.hand(picture, cover) }
    }

    /// What else is black while nobody can tell where a secret goes: every window of the app that has the keyboard, or of the
    /// only app that is shared as long as that one isn't known.
    static func unknown(_ why: SecureFieldMask.Hold, _ now: PictureGate.Moment, in scope: SecureFieldMask.Scope,
                        _ windows: (pid_t) -> [PictureGate.Window]) -> [CGRect] {
        if why == .noAccess { return [CGRect(x: -1e6, y: -1e6, width: 2e6, height: 2e6)] }  // nobody can say where a password is: all of it
        var app = now.isSecret || why == .noBounds ? now.front : nil
        if case .app(let only) = scope, app != only { app = why == .appUnknown ? only : nil }  // it is typed elsewhere
        return app.map(windows)?.map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) } ?? []
    }

    /// A picture as it came from ScreenCaptureKit, from any thread but `queue`.
    func take(_ sample: CMSampleBuffer) { queue.async { self.add(sample) } }

    /// The same, on `queue`.
    func add(_ sample: CMSampleBuffer) {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let (w, h) = (CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels))
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        guard w >= 2, h >= 2, let area = area(info, w, h) else { return }
        let shown = CMSampleBufferGetPresentationTimeStamp(sample)
        gate.take(.init(pixels: pixels, area: area, shownAt: Self.nanoseconds(shown), changed: LiveArea.changed(info)))
    }

    /// Nobody gets anything after this.
    func close() {
        queue.async { [self] in
            gate.pass = { _, _ in }
            gate.rest()
        }
    }

    private func hand(_ picture: PictureGate.Picture, _ cover: [LiveArea]) {
        guard !isFromBefore(picture.shownAt) else { return }
        guard !cover.isEmpty else { return onPicture(picture.pixels) }
        if let safe = black.copy(of: picture.pixels, black: cover) { onPicture(safe) }
    }

    static func windowFrame(_ window: CGWindowID) -> CGRect? {
        guard let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], window) as? [[String: Any]],
              let bounds = info.first?[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }

    /// The computer's own clock. A time that is none counts as now.
    static func nanoseconds(_ time: CMTime) -> UInt64 {
        let ns = CMTimeConvertScale(time, timescale: 1_000_000_000, method: .default)
        return ns.isNumeric && ns.value > 0 ? UInt64(ns.value) : clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    // MARK: Where a picture is on the screen

    private func area(_ info: [SCStreamFrameInfo: Any]?, _ w: Int, _ h: Int) -> DisplayGeometry? {
        switch shared {
        case .display(let id): return display(id)
        case .window(let id, _):
            if let area = info.flatMap({ Self.area($0, w, h) }) { return area }
            // A picture taken by itself doesn't say it. It has the size the window had then, and fills it.
            guard let frame = Self.windowFrame(id), frame.width > 0, frame.height > 0 else { return nil }
            return DisplayGeometry(id: 0, x: frame.minX, y: frame.minY, widthPt: frame.width, heightPt: frame.height, scale: Double(w) / frame.width)
        }
    }

    /// As macOS says it beside a picture of one window: where the window is, where in the picture it is drawn, and how large.
    static func area(_ info: [SCStreamFrameInfo: Any], _ w: Int, _ h: Int) -> DisplayGeometry? {
        func rect(_ key: SCStreamFrameInfo) -> CGRect? { (info[key] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } }
        guard let on = rect(.screenRect), let drawn = rect(.contentRect), let pixels = (info[.scaleFactor] as? NSNumber)?.doubleValue,
              let fits = (info[.contentScale] as? NSNumber)?.doubleValue, pixels > 0, fits > 0 else { return nil }
        let perPoint = pixels * fits
        return DisplayGeometry(id: 0, x: on.minX - drawn.minX / fits, y: on.minY - drawn.minY / fits, widthPt: Double(w) / perPoint, heightPt: Double(h) / perPoint, scale: perPoint)
    }
}

/// The windows of password managers: friends see them black on a shared screen. Whoever wants to show one shares that app.
/// Asked by one thread at a time.
final class ManagerWindows {
    private let windows: () -> [SecureFieldMask.Window]
    private let isOne: ([pid_t]) -> Set<pid_t>
    private let now: () -> Double
    let areRunning: () -> Bool
    /// Where one was a moment ago, for pictures that are still on their way.
    private var before: [(rect: CGRect, at: Double)] = []
    static let onItsWay = 1.0

    init(windows: @escaping () -> [SecureFieldMask.Window] = { SecureFieldMask.windowsOnScreen() },
         isOne: @escaping ([pid_t]) -> Set<pid_t> = { PasswordManagers.among($0) }, areRunning: @escaping () -> Bool = { !PasswordManagers.running().isEmpty },
         now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        (self.windows, self.isOne, self.areRunning, self.now) = (windows, isOne, areRunning, now)
    }

    /// What can be seen of them: what is behind another window is left alone. `isLeftOut`: a window that is not in the picture.
    func toCover(without isLeftOut: (SecureFieldMask.Window) -> Bool = { $0.pid == getpid() }) -> [CGRect] {
        let all = windows(), its = isOne(Array(Set(all.map(\.pid)))), t = now()
        var here = [CGRect](), over = [CGRect]()
        for window in all where !isLeftOut(window) {
            if its.contains(window.pid) { here += over.reduce([window.rect]) { rest, hidden in rest.flatMap { PictureGate.outside($0, hidden) } } }
            over += window.hidden
        }
        before = before.filter { t - $0.at < Self.onItsWay && !here.contains($0.rect) } + here.map { ($0, t) }
        return before.map(\.rect)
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
