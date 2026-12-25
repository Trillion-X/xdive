import AVFoundation
import Accelerate
import AppKit
import CoreMedia
import WebRTC

/// Draws one screen somebody in the room shares. It takes pictures only while it is in a window.
@MainActor
public final class RoomScreenView: NSView {
    private let track: RTCVideoTrack
    private let picture = RoomPictureLayer()
    private(set) var isDrawing = false

    public init(_ screen: RoomScreen) {
        track = screen.track
        super.init(frame: .zero)
        layer = picture.layer
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("made in code only") }

    // The mouse is for whoever holds this view, not for the picture in it.
    public override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point).map { _ in self } }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard isDrawing != (window != nil) else { return }
        isDrawing = window != nil
        if isDrawing { track.add(picture) } else { track.remove(picture) }
    }
}

/// Shows each picture as soon as it is there, straight from the thread it arrives on: a busy interface holds none up, and nothing
/// copies what the Mac's video chip decoded. As many a second as the screen has.
final class RoomPictureLayer: NSObject, RTCVideoRenderer, @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    /// Only on the thread the pictures arrive on.
    private var format: CMVideoFormatDescription?
    private var pool: CVPixelBufferPool?, poolSize = CGSize.zero

    override init() {
        super.init()
        layer.videoGravity = .resize
        layer.preventsDisplaySleepDuringVideoPlayback = false
    }

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame, let pixels = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer ?? copy(frame.buffer.toI420()), let sample = sample(pixels) else { return }
        let renderer = layer.sampleBufferRenderer
        // After the Mac slept, or when it was hidden for long.
        if renderer.status == .failed || !renderer.isReadyForMoreMediaData { renderer.flush() }
        renderer.enqueue(sample)
    }

    private func sample(_ pixels: CVPixelBuffer) -> CMSampleBuffer? {
        // What nobody says about their colours is meant this way by every program (WebRTC, browsers).
        if CVBufferCopyAttachment(pixels, kCVImageBufferYCbCrMatrixKey, nil) == nil {
            CVBufferSetAttachment(pixels, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
            CVBufferSetAttachment(pixels, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(pixels, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        }
        if format.map({ !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: pixels) }) ?? true {
            format = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
        }
        guard let format else { return nil }
        let now = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        guard let sample = try? CMSampleBuffer(imageBuffer: pixels, formatDescription: format, sampleTiming: now) else { return nil }
        sample.sampleAttachments[0][.displayImmediately] = true
        return sample
    }

    /// What an encoder on somebody's processor made comes in three parts. The layer takes it in two.
    private func copy(_ picture: any RTCI420BufferProtocol) -> CVPixelBuffer? {
        let size = CGSize(width: Int(picture.width), height: Int(picture.height))
        if pool == nil || size != poolSize {
            (pool, poolSize) = (nil, size)
            let what: [CFString: Any] = [kCVPixelBufferWidthKey: Int(picture.width), kCVPixelBufferHeightKey: Int(picture.height), kCVPixelBufferIOSurfacePropertiesKey: [:],
                                         kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferMetalCompatibilityKey: true]
            CVPixelBufferPoolCreate(nil, nil, what as CFDictionary, &pool)
        }
        var made: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let made, CVPixelBufferLockBaseAddress(made, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(made, []) }
        guard let light = CVPixelBufferGetBaseAddressOfPlane(made, 0), let colour = CVPixelBufferGetBaseAddressOfPlane(made, 1) else { return nil }
        func part(_ data: UnsafePointer<UInt8>, _ stride: Int32, _ width: Int32, _ height: Int32) -> vImage_Buffer {
            vImage_Buffer(data: UnsafeMutableRawPointer(mutating: data), height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: Int(stride))
        }
        var y = part(picture.dataY, picture.strideY, picture.width, picture.height)
        var to = vImage_Buffer(data: light, height: y.height, width: y.width, rowBytes: CVPixelBufferGetBytesPerRowOfPlane(made, 0))
        guard vImageCopyBuffer(&y, &to, 1, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        var u = part(picture.dataU, picture.strideU, picture.chromaWidth, picture.chromaHeight), v = part(picture.dataV, picture.strideV, picture.chromaWidth, picture.chromaHeight)
        let row = CVPixelBufferGetBytesPerRowOfPlane(made, 1)
        let isDone = withUnsafePointer(to: &u) { u in
            withUnsafePointer(to: &v) { v in
                var from: [UnsafePointer<vImage_Buffer>?] = [u, v], into: [UnsafeMutableRawPointer?] = [colour, colour + 1]
                return vImageConvert_PlanarToChunky8(&from, &into, 2, 2, u.pointee.width, u.pointee.height, row, vImage_Flags(kvImageNoFlags))
            }
        }
        return isDone == kvImageNoError ? made : nil
    }
}

/// Reads the shape of the pictures that arrive, and tells each change.
final class RoomScreenShape: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let changed: @Sendable (CGSize) -> Void
    init(_ changed: @escaping @Sendable (CGSize) -> Void) { self.changed = changed }
    func setSize(_ size: CGSize) { changed(size) }
    func renderFrame(_ frame: RTCVideoFrame?) {}
}
