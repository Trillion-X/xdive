// A moment as a film: a page of its own that nobody sees, on a clock that is set by hand (show/film.mjs). One picture
// of it for each frame, and the sounds laid under them where the page says they were asked for. Nothing is heard
// while it is made, and what plays on the stage or in a picture goes on untouched.
import AVFoundation
import AppKit
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox
import WebKit

public struct MomentFilmError: LocalizedError, Equatable {
    public let errorDescription: String?
    init(_ words: String) { errorDescription = words }
}

@MainActor public final class MomentFilm {
    public enum Kind: Sendable, Equatable {
        case video(width: Int, height: Int, fps: Int)
        case gif(width: Int, fps: Int)
    }

    /// `colour`: the moment's own, as on its tile. `clear`: nothing behind it, for people who cut videos.
    public enum Ground: String, Sendable { case colour, clear }

    /// The longer side of the screen the moment thinks it is on, however many pixels the film has.
    private static let screen = 1920.0

    private let files: OwnFiles
    private var learned: [String: [String: Any]] = [:]

    /// As for `MomentStage`: the player's folder, and where the app keeps the person's own pictures and sounds.
    public init(files: URL, own: URL? = nil) {
        self.files = OwnFiles(root: files, own: own)
    }

    /// The same rows the stage was taught.
    public func learn(_ rows: [String: [String: Any]]) {
        guard JSONSerialization.isValidJSONObject(rows) else { return }
        for (table, more) in rows { learned[table, default: [:]].merge(more) { _, new in new } }
    }

    /// Films the row as `play` would show it, filled in with the usual facts, and writes it to `url`, which must not be
    /// there yet. A clear video is a `.mov`, any other a `.mp4` or `.mov`. Cancelled or failed, no file is left.
    /// `with`: as for `play`, such as `blanks` or `pieces`.
    public func save(_ row: [String: Any], with: [String: Any] = [:], as kind: Kind, ground: Ground = .colour,
                     to url: URL, progress: @escaping (Double) -> Void = { _ in }) async throws {
        var given = with
        if let handed = given["pieces"] as? [String: Any] { given["pieces"] = files.hand(handed) }
        guard JSONSerialization.isValidJSONObject(row), JSONSerialization.isValidJSONObject(given) else {
            throw MomentFilmError("That is not a moment.")
        }
        guard !FileManager.default.fileExists(atPath: url.path) else { throw MomentFilmError("There is already a file there.") }

        let width: Int, height: Int, fps: Int, gif: Bool
        switch kind {
        case let .video(w, h, rate): (width, height, fps, gif) = (w / 2 * 2, h / 2 * 2, rate, false)
        case let .gif(w, rate): (width, height, fps, gif) = (w / 2 * 2, w * 9 / 16 / 2 * 2, rate, true)
        }
        guard width >= 64, height >= 64, fps >= 1, fps <= 60 else { throw MomentFilmError("That size can’t be filmed.") }
        let clear = ground == .clear
        if clear, !gif, url.pathExtension.lowercased() != "mov" { throw MomentFilmError("A film with nothing behind it is a .mov file.") }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("moment-film-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Nobody looks at the page, so the Mac would be free to slow it down.
        let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Making a film of a moment")
        let camera = Camera(files: files)
        defer {
            camera.close()
            ProcessInfo.processInfo.endActivity(awake)
            try? FileManager.default.removeItem(at: folder)
        }

        try await camera.open()
        if !learned.isEmpty { _ = try await camera.ask("window.moments.data(rows); return 1", ["rows": learned]) }
        // The view has just as many pixels as the film, whatever this display makes of a point.
        let sharp = camera.sharp
        let view = CGSize(width: CGFloat(width) / sharp, height: CGFloat(height) / sharp)
        camera.size(view)
        given["ground"] = ground.rawValue
        given["scale"] = min(1, Double(view.width) / (Self.screen * Double(width) / Double(max(width, height))))
        let made = try await camera.ask("""
            for (let i = 0; i < 100 && Math.abs(innerWidth - wide) > 1; i++) await new Promise(done => setTimeout(done, 10));
            const film = await window.moments.film(row, given);
            return { ms: film.ms, ceiling: film.ceiling, bits: film.bits };
            """, ["row": row, "given": given, "wide": Double(view.width)]) as? [String: Any]
        guard let made, let ms = (made["ms"] as? NSNumber)?.doubleValue, let bits = (made["bits"] as? NSNumber)?.doubleValue,
              let ceiling = (made["ceiling"] as? NSNumber)?.floatValue else { throw MomentFilmError("The moment could not be filmed.") }

        let type: AVFileType = url.pathExtension.lowercased() == "mov" ? .mov : .mp4
        let picture = folder.appendingPathComponent(gif ? "picture.gif" : "picture.\(type == .mov ? "mov" : "mp4")")
        // Starting the video coder takes long enough to be felt, so it is not done on the main thread.
        let reel: Reel = try await Task.detached(priority: .userInitiated) {
            try gif ? GifReel(url: picture, width: width, height: height, fps: fps) as Reel
                : VideoReel(url: picture, type: type, width: width, height: height, fps: fps, clear: clear, bits: bits)
        }.value
        let count = max(1, Int((ms * Double(fps) / 1000).rounded(.up)))
        var frames = 0
        // One picture is written while the next is drawn.
        var writing: Task<Void, Error>?
        do {
            while frames < count {
                try Task.checkCancellation()
                let done = try await camera.ask("return (await window.momentFilm.at(t)).done", ["t": Double(frames) * 1000 / Double(fps)])
                let shot = try await camera.shoot()
                try await writing?.value
                let number = frames
                writing = Task.detached(priority: .userInitiated) { try await reel.add(shot, frame: number) }
                frames += 1
                progress(0.9 * Double(frames) / Double(count))
                if (done as? NSNumber)?.boolValue == true { break }
            }
            try await writing?.value
            try await reel.finish(frames: frames)
        } catch {
            writing?.cancel()
            _ = await writing?.result
            reel.cancel()
            throw error
        }

        var result = picture
        if !gif {
            let long = Double(frames) * 1000 / Double(fps)
            let answer = try await camera.ask("return window.momentFilm.end(ms)", ["ms": long]) as? [String: Any]
            let sounds = (answer?["sounds"] as? [[String: Any]] ?? []).compactMap { Heard($0, files: files) }
            try Task.checkCancellation()
            if let samples = try await Soundtrack.mix(sounds, ms: long, ceiling: ceiling) {
                result = folder.appendingPathComponent("film.\(type == .mov ? "mov" : "mp4")")
                try await Soundtrack.join(picture, samples, to: result, as: type)
            }
        }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: result, to: url)
        progress(1)
    }
}

// MARK: - The page nobody sees

/// A page of its own, in a window far outside every display that WebKit still takes for one that can be seen.
@MainActor private final class Camera {
    private var page: Page?
    private var window: NSWindow?
    private let files: OwnFiles
    private var ready: ((Error?) -> Void)?

    init(files: OwnFiles) { self.files = files }

    /// Pixels for each point, as the window has them.
    var sharp: CGFloat { window?.backingScaleFactor ?? 1 }

    func open() async throws {
        let all = NSScreen.screens.reduce(CGRect.zero) { $0.union($1.frame) }
        let far = CGRect(x: all.minX - 8000, y: all.minY - 8000, width: 640, height: 360)
        let window = NSWindow(contentRect: far, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.isOpaque = false
        window.hasShadow = false
        window.backgroundColor = .clear
        self.window = window

        try await once(20, "The page for the film did not open.") { done in
            self.ready = done
            let page = Page(number: 1, files: files, size: far.size, prepare: { web in
                // A window no display shows counts as hidden, and a hidden page draws nothing.
                if web.responds(to: NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")) {
                    web.setValue(false, forKey: "windowOcclusionDetectionEnabled")
                }
            }, receive: { [weak self] page, message in
                guard message["c"] as? String == "ready" else { return }
                page.becameReady {}
                self?.ready?(nil)
            }, died: { [weak self] _ in
                self?.ready?(MomentFilmError("The page for the film stopped."))
            })
            self.page = page
            window.contentView = page.webView
            window.orderFrontRegardless()
            page.load(ownOnly: true) { done(MomentFilmError("The page for the film did not open.")) }
        }
        ready = nil
    }

    func size(_ size: CGSize) {
        window?.setContentSize(size)
        page?.webView.frame = CGRect(origin: .zero, size: size)
    }

    /// Waits for one answer, never for ever.
    private func once(_ seconds: Double, _ late: String, _ start: (@escaping (Error?) -> Void) -> Void) async throws {
        _ = try await value(seconds, late) { done in start { done($0.map { .failure($0) } ?? .success(())) } }
    }

    private func value<T>(_ seconds: Double, _ late: String, _ start: (@escaping (Result<T, Error>) -> Void) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { (answer: CheckedContinuation<T, Error>) in
            var waiting: CheckedContinuation<T, Error>? = answer
            let timer = DispatchWorkItem {
                waiting?.resume(throwing: MomentFilmError(late))
                waiting = nil
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: timer)
            start { result in
                timer.cancel()
                waiting?.resume(with: result)
                waiting = nil
            }
        }
    }

    func ask(_ script: String, _ arguments: [String: Any] = [:]) async throws -> Any {
        guard let page else { throw MomentFilmError("The page for the film stopped.") }
        return try await value(30, "The moment took too long to draw.") { done in
            page.call(script, arguments) { result in
                done(result.mapError { error in
                    MomentFilmError((error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription)
                })
            }
        }
    }

    /// What the page shows now.
    func shoot() async throws -> CGImage {
        guard let web = page?.webView else { throw MomentFilmError("The page for the film stopped.") }
        return try await value(10, "A picture of the moment could not be taken.") { done in
            let how = WKSnapshotConfiguration()
            how.afterScreenUpdates = true
            web.takeSnapshot(with: how) { image, error in
                if let picture = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) { done(.success(picture)) }
                else { done(.failure(error ?? MomentFilmError("A picture of the moment could not be taken."))) }
            }
        }
    }

    func close() {
        page?.dead = true
        page?.end()
        page = nil
        window?.orderOut(nil)
        window?.contentView = nil
        window?.close()
        window = nil
    }
}

// MARK: - The pictures

/// Takes the pictures one after the other, off the main thread.
private protocol Reel: AnyObject, Sendable {
    func add(_ picture: CGImage, frame: Int) async throws
    func finish(frames: Int) async throws
    func cancel()
}

private func canvas(_ data: UnsafeMutableRawPointer?, _ width: Int, _ height: Int, _ bytesPerRow: Int) -> CGContext? {
    CGContext(data: data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
              space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
}

/// H.264, or HEVC with its see-through kept.
private final class VideoReel: Reel, @unchecked Sendable {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let width: Int, height: Int, fps: Int

    init(url: URL, type: AVFileType, width: Int, height: Int, fps: Int, clear: Bool, bits: Double) throws {
        (self.width, self.height, self.fps) = (width, height, fps)
        writer = try AVAssetWriter(outputURL: url, fileType: type)
        var how: [String: Any] = [
            AVVideoAverageBitRateKey: Int(bits * Double(width * height * fps)),
            AVVideoExpectedSourceFrameRateKey: fps,
        ]
        if clear {
            how[kVTCompressionPropertyKey_TargetQualityForAlpha as String] = 0.9
            how[kVTCompressionPropertyKey_AlphaChannelMode as String] = kVTAlphaChannelMode_PremultipliedAlpha
        } else {
            how[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: clear ? AVVideoCodecType.hevcWithAlpha : AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: how,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        input.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? MomentFilmError("The film could not be written.") }
        writer.startSession(atSourceTime: .zero)
    }

    func add(_ picture: CGImage, frame: Int) async throws {
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else { throw writer.error ?? MomentFilmError("The film could not be written.") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        var made: CVPixelBuffer?
        if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) }
        guard let buffer = made else { throw MomentFilmError("The film could not be written.") }
        CVPixelBufferLockBaseAddress(buffer, [])
        let pen = canvas(CVPixelBufferGetBaseAddress(buffer), width, height, CVPixelBufferGetBytesPerRow(buffer))
        let whole = CGRect(x: 0, y: 0, width: width, height: height)
        pen?.clear(whole)
        pen?.draw(picture, in: whole)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard pen != nil, adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)))
        else { throw writer.error ?? MomentFilmError("The film could not be written.") }
    }

    func finish(frames: Int) async throws {
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(fps)))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? MomentFilmError("The film could not be written.") }
    }

    func cancel() {
        if writer.status == .writing { writer.cancelWriting() }
    }
}

private final class GifReel: Reel, @unchecked Sendable {
    private let url: URL
    private let width: Int, height: Int, fps: Int
    private var pictures: [CGImage] = []

    init(url: URL, width: Int, height: Int, fps: Int) throws {
        (self.url, self.width, self.height, self.fps) = (url, width, height, fps)
    }

    func add(_ picture: CGImage, frame: Int) async throws {
        guard let pen = canvas(nil, width, height, 0) else { throw MomentFilmError("The GIF could not be written.") }
        pen.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let kept = pen.makeImage() else { throw MomentFilmError("The GIF could not be written.") }
        pictures.append(kept)
    }

    func finish(frames: Int) async throws {
        try await Task.detached(priority: .userInitiated) { [self] in
            guard let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, pictures.count, nil)
            else { throw MomentFilmError("The GIF could not be written.") }
            CGImageDestinationSetProperties(file, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
            for (i, picture) in pictures.enumerated() {
                // A GIF counts in hundredths of a second, so the rounding is shared out.
                let time = Double((i + 1) * 100 / fps - i * 100 / fps) / 100
                CGImageDestinationAddImage(file, picture, [kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: time, kCGImagePropertyGIFUnclampedDelayTime: time,
                ]] as CFDictionary)
            }
            guard CGImageDestinationFinalize(file) else { throw MomentFilmError("The GIF could not be written.") }
        }.value
    }

    func cancel() { pictures = [] }
}

// MARK: - The sounds

/// One line of the page's list, see show/film.mjs. Times are ms.
private struct Heard: Sendable {
    var file: URL
    var from, at, until, loud, speed, round, fade: Double
    var loop: Bool

    @MainActor init?(_ line: [String: Any], files: OwnFiles) {
        func number(_ name: String) -> Double { (line[name] as? NSNumber)?.doubleValue ?? 0 }
        guard let name = line["file"] as? String,
              let file = files.sound(name, kind: line["kind"] as? String ?? "sound"), number("until") > number("at") else { return nil }
        self.file = file
        (from, at, until, loud) = (number("from"), number("at"), number("until"), number("loud"))
        (speed, round, fade) = (number("speed"), number("round"), number("fade"))
        if speed <= 0 { speed = 1 }
        loop = line["loop"] as? Bool ?? false
    }
}

private enum Soundtrack {
    private static let rate = 48_000.0

    private static func time(_ ms: Double) -> CMTime {
        CMTime(value: CMTimeValue((ms * rate / 1000).rounded()), timescale: CMTimeScale(rate))
    }

    /// Each sound laid where it belongs: both ears of the whole film, one after the other. Nil when there is nothing to hear.
    static func mix(_ sounds: [Heard], ms: Double, ceiling: Float) async throws -> [Float]? {
        let composition = AVMutableComposition()
        var levels: [AVMutableAudioMixInputParameters] = []
        // Kept until the mix is read: see `join`.
        var opened: [AVURLAsset] = []
        defer { withExtendedLifetime(opened) {} }
        for sound in sounds {
            let asset = AVURLAsset(url: sound.file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            opened.append(asset)
            guard let source = try? await asset.loadTracks(withMediaType: .audio).first else { continue }
            let whole = try await source.load(.timeRange)
            guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            let length = whole.duration.seconds * 1000
            // How much of the file is heard, before it is sped up.
            let wanted = (sound.until - sound.at) * sound.speed
            var laid = 0.0
            repeat {
                // A sound that goes round a part of its file starts every round where the part does.
                let from = min(sound.from, length)
                let round = sound.loop && sound.round > 0 ? min(sound.round, length - from) : length - from
                let take = min(round, wanted - laid)
                if take < 1 { break }
                try track.insertTimeRange(CMTimeRange(start: whole.start + time(from), duration: time(take)), of: source, at: time(sound.at + laid))
                laid += take
            } while sound.loop
            if laid == 0 { composition.removeTrack(track); continue }
            if sound.speed != 1 {
                track.scaleTimeRange(CMTimeRange(start: time(sound.at), duration: time(laid)), toDuration: time(laid / sound.speed))
            }
            let level = AVMutableAudioMixInputParameters(track: track)
            level.audioTimePitchAlgorithm = .varispeed
            level.setVolume(Float(sound.loud), at: .zero)
            if sound.fade > 0 {
                let start = max(sound.at, sound.until - sound.fade)
                level.setVolumeRamp(fromStartVolume: Float(sound.loud), toEndVolume: 0, timeRange: CMTimeRange(start: time(start), duration: time(sound.until - start)))
            }
            levels.append(level)
        }
        guard !levels.isEmpty else { return nil }

        let reader = try AVAssetReader(asset: composition)
        reader.timeRange = CMTimeRange(start: .zero, duration: time(ms))
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        let mixed = AVAssetReaderAudioMixOutput(audioTracks: composition.tracks(withMediaType: .audio), audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
            AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        let mix = AVMutableAudioMix()
        mix.inputParameters = levels
        mixed.audioMix = mix
        mixed.audioTimePitchAlgorithm = .varispeed
        reader.add(mixed)
        guard reader.startReading() else { throw reader.error ?? MomentFilmError("The sounds could not be mixed.") }

        // Silence to the end, with the sounds in their places.
        var samples = [Float](repeating: 0, count: Int((ms * rate / 1000).rounded()) * 2)
        while let piece = mixed.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(piece) else { continue }
            let first = max(0, Int((CMSampleBufferGetPresentationTimeStamp(piece).seconds * rate).rounded())) * 2
            let bytes = min(CMBlockBufferGetDataLength(block), max(0, samples.count - first) * 4)
            if bytes == 0 { continue }
            samples.withUnsafeMutableBytes { into in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: into.baseAddress! + first * 4)
            }
        }
        guard reader.status == .completed else { throw reader.error ?? MomentFilmError("The sounds could not be mixed.") }
        limit(&samples, to: ceiling)
        return samples
    }

    /// Never over the ceiling: turned down just before a peak and back up after it, and otherwise untouched.
    static func limit(_ samples: inout [Float], to ceiling: Float) {
        let frames = samples.count / 2
        var gain = [Float](repeating: 1, count: frames)
        var over = false
        for i in 0..<frames {
            let peak = max(abs(samples[2 * i]), abs(samples[2 * i + 1]))
            if peak > ceiling { gain[i] = ceiling / peak; over = true }
        }
        guard over else { return }
        let down = Float(1 / (0.005 * rate))
        let up = Float(1 - exp(-1 / (0.08 * rate)))
        var now: Float = 1
        for i in stride(from: frames - 1, through: 0, by: -1) {
            now = min(gain[i], now + down)
            gain[i] = now
        }
        now = 1
        for i in 0..<frames {
            now = min(gain[i], now + (1 - now) * up)
            samples[2 * i] *= now
            samples[2 * i + 1] *= now
        }
    }

    /// The pictures as they are and the sound as AAC, written by one writer. It alone knows how much silence the coder
    /// puts in front and says so in the file; glued on afterwards, every sound came 44 ms late.
    static func join(_ picture: URL, _ samples: [Float], to url: URL, as type: AVFileType) async throws {
        // A track holds its file only weakly, so the file is held here.
        let asset = AVURLAsset(url: picture)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw MomentFilmError("The film could not be put together.") }
        let shapes = try await track.load(.formatDescriptions)
        let reader = try AVAssetReader(asset: asset)
        let pictures = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(pictures)

        let writer = try AVAssetWriter(outputURL: url, fileType: type)
        writer.shouldOptimizeForNetworkUse = true
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: shapes.first)
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000,
        ])
        for input in [video, audio] {
            input.expectsMediaDataInRealTime = false
            writer.add(input)
        }
        var format: CMAudioFormatDescription?
        var kind = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &kind, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        func failed() -> Error { writer.error ?? reader.error ?? MomentFilmError("The film could not be put together.") }
        guard let format, reader.startReading(), writer.startWriting() else { throw failed() }
        writer.startSession(atSourceTime: .zero)

        let frames = samples.count / 2
        var laid = 0
        var pictured = false
        // Whichever the writer asks for next: it waits for one while it has too much of the other.
        while !pictured || laid < frames {
            try Task.checkCancellation()
            var moved = false
            if !pictured, video.isReadyForMoreMediaData {
                if let piece = pictures.copyNextSampleBuffer() {
                    // Some only mark a place and hold no picture.
                    if CMSampleBufferGetNumSamples(piece) > 0, !video.append(piece) { throw failed() }
                } else {
                    video.markAsFinished()
                    pictured = true
                }
                moved = true
            }
            if laid < frames, audio.isReadyForMoreMediaData {
                let count = min(4800, frames - laid)
                guard audio.append(try sound(samples, from: laid, count: count, format: format)) else { throw failed() }
                laid += count
                if laid == frames { audio.markAsFinished() }
                moved = true
            }
            if !moved {
                guard writer.status == .writing else { throw failed() }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        await writer.finishWriting()
        guard writer.status == .completed, reader.status == .completed else { throw failed() }
    }

    private static func sound(_ samples: [Float], from start: Int, count: Int, format: CMAudioFormatDescription) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: count * 8, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: count * 8, flags: 0, blockBufferOut: &block)
        guard let block else { throw MomentFilmError("The sounds could not be written.") }
        samples.withUnsafeBytes { from in
            _ = CMBlockBufferReplaceDataBytes(with: from.baseAddress! + start * 8, blockBuffer: block, offsetIntoDestination: 0, dataLength: count * 8)
        }
        var piece: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: count,
            presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: CMTimeScale(rate)),
            packetDescriptions: nil, sampleBufferOut: &piece)
        guard let piece else { throw MomentFilmError("The sounds could not be written.") }
        return piece
    }
}
