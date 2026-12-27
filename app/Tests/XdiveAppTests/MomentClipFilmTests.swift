import AVFoundation
import AppKit
import Testing
@testable import MomentStage
@testable import XdiveApp

/// A part of a video, filmed by the real page: a made-up video whose every frame says its number in twelve black and white
/// blocks along the bottom, and whose sound beeps at every full second.
@Suite(.serialized) @MainActor struct MomentClipFilmTests {
    static let fps = 30

    static func video(seconds: Int, width: Int = 640, height: Int = 360, to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: 60],
        ])
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for number in 0..<(seconds * fps) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            var made: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try #require(pixels.pixelBufferPool), &made)
            let buffer = try #require(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)), row = CVPixelBufferGetBytesPerRow(buffer)
            memset(base, Int32(60 + (number / fps) % 12 * 14), row * height)
            for down in (height * 8 / 9)..<height {
                for bit in 0..<12 { memset(base + down * row + bit * (width / 12) * 4, number >> bit & 1 == 1 ? 235 : 16, width / 12 * 4) }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            #expect(pixels.append(buffer, withPresentationTime: CMTime(value: Int64(number), timescale: CMTimeScale(fps))))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    static func beeps(seconds: Int, to url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * 48_000)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData)[0]
        for sample in 0..<(seconds * 48_000) { samples[sample] = sample % 48_000 < 2_400 ? 0.5 * sin(Float(sample % 48) / 48 * 2 * .pi) : 0 }
        try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16]).write(from: buffer)
    }

    /// The number a picture says (sampling inside the card's video rect, clear of the card frame border).
    static func number(_ image: CGImage) throws -> Int {
        var row = [UInt8](repeating: 0, count: 48)
        let left = Int(Double(image.width) * 0.062)
        let wide = max(12, image.width - left * 2)
        let down = Int(Double(image.height) * 0.87)
        let strip = try #require(image.cropping(to: CGRect(x: left, y: down, width: wide, height: 1)))
        try row.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(data: bytes.baseAddress, width: 12, height: 1, bitsPerComponent: 8, bytesPerRow: 48,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .low
            context.draw(strip, in: CGRect(x: 0, y: 0, width: 12, height: 1))
        }
        return (0..<12).reduce(0) { $0 + (row[$1 * 4] > 127 ? 1 << $1 : 0) }
    }

    /// Where each beep begins, in seconds.
    static func starts(_ file: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: file)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        #expect(reader.startReading())
        var (starts, quiet) = ([Double](), 48_000)
        while let buffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buffer) {
            let begins = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            var samples = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(block) / 2)
            samples.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
            for (place, sample) in samples.enumerated() {
                guard abs(Int(sample)) > 3_000 else { quiet += 1; continue }
                if quiet > 24_000 { starts.append(begins + Double(place) / 48_000) }
                quiet = 0
            }
        }
        return starts
    }

    @Test func theFilmOfAPartShowsAndSoundsThatPart() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("moment-clip-film-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await Self.video(seconds: 30, to: folder.appendingPathComponent("timed.mp4"))
        try Self.beeps(seconds: 30, to: folder.appendingPathComponent("timed.wav"))
        let film = MomentFilm(files: try #require(Moments.player), own: folder)
        film.learn(["videos": ["timed": ["words": "Timed", "file": "own/timed.mp4", "ms": 30_000, "takes": [["file": "own/timed.wav", "ms": 30_000]]]]])
        let row: [String: Any] = [
            "id": "cut", "name": "Cut", "words": "It plays a part.", "how": ["loud": 1],
            "do": [["play": "video:timed", "move": "appear", "with": ["cut": [8_000, 21_000], "size": 1, "place": [0.5, 0.5]]]],
        ]
        let made = folder.appendingPathComponent("film.mp4"), began = Date()
        try await film.save(row, as: .video(width: 480, height: 270, fps: Self.fps), to: made)

        let asset = AVURLAsset(url: made), exact = AVAssetImageGenerator(asset: asset)
        (exact.requestedTimeToleranceBefore, exact.requestedTimeToleranceAfter) = (.zero, .zero)
        var shown: [Int] = []
        // It comes in for less than half a second, so the first one is read when it stands still.
        for frame in [15, 16, 195, 388, 389] {
            let image = try await exact.image(at: CMTime(value: Int64(frame), timescale: CMTimeScale(Self.fps))).image
            if frame == 15 || frame == 389 { try MomentsOnTheRealPageTests.keep(NSBitmapImageRep(cgImage: image), as: "clip-film-\(frame)") }
            shown.append(try Self.number(image))
        }
        let starts = try await Self.starts(made)
        print("MEASURED film of a part: made in \(Int(Date().timeIntervalSince(began))) s, \(try await asset.load(.duration).seconds) s long, frames \(shown), "
            + "\(starts.count) beeps at \(starts.map { String(format: "%.3f", $0) }.joined(separator: " "))")
        #expect(shown == [255, 256, 435, 628, 629], "each just as far in as the film is after 8.0, up to the last one before 21.0")
        #expect(starts.count == 13)
        for (second, start) in starts.enumerated() { #expect(abs(start - Double(second)) < 0.02) }
    }

    /// Saves one real clip of a running Snake recording via MomentFilm and extracts 5 frames when XDIVE_SNAKE_CLIP_SRC & XDIVE_SNAKE_CLIP_OUT are set.
    @Test func realSnakeClipFiveFrames() async throws {
        guard let srcPath = ProcessInfo.processInfo.environment["XDIVE_SNAKE_CLIP_SRC"], !srcPath.isEmpty,
              let outPath = ProcessInfo.processInfo.environment["XDIVE_SNAKE_CLIP_OUT"], !outPath.isEmpty else { return }
        NSApplication.shared.setActivationPolicy(.accessory)
        let outDir = URL(fileURLWithPath: outPath)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("snake-clip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let srcURL = URL(fileURLWithPath: srcPath)
        let localMP4 = folder.appendingPathComponent("snake.mp4")
        try FileManager.default.copyItem(at: srcURL, to: localMP4)

        let film = MomentFilm(files: try #require(Moments.player), own: folder)
        film.learn(["videos": ["snake": ["words": "Window snake clip", "file": "own/snake.mp4", "ms": 23_000]]])
        let row: [String: Any] = [
            "id": "snake-clip", "name": "Snake clip", "words": "Window snake clip.", "how": ["loud": 1],
            "do": [["play": "video:snake", "move": "appear", "with": ["cut": [2_000, 12_000], "size": 1, "place": [0.5, 0.5]]]],
        ]
        let made = outDir.appendingPathComponent("snake-clip.mp4")
        try? FileManager.default.removeItem(at: made)
        try await film.save(row, as: .video(width: 960, height: 600, fps: 15), to: made)

        let asset = AVURLAsset(url: made)
        let gen = AVAssetImageGenerator(asset: asset)
        (gen.requestedTimeToleranceBefore, gen.requestedTimeToleranceAfter) = (.zero, .zero)
        let dur = try await asset.load(.duration).seconds
        for (i, frac) in [0.1, 0.3, 0.5, 0.7, 0.9].enumerated() {
            let img = try await gen.image(at: CMTime(seconds: dur * frac, preferredTimescale: 600)).image
            let png = try #require(NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]))
            try png.write(to: outDir.appendingPathComponent("snake-clip-frame-\(i + 1).png"))
        }
    }
}
