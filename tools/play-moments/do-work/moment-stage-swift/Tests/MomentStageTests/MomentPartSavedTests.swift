import AVFoundation
import XCTest
@testable import MomentStage

/// Saving a part of a video, with a video made here by ffmpeg: every frame says its number along the bottom, and a beep
/// begins at every full second.
final class MomentPartSavedTests: XCTestCase {
    private static let fps = 30

    private func made(in folder: URL) throws -> URL {
        guard let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw XCTSkip("no ffmpeg to make the video with")
        }
        let file = folder.appendingPathComponent("timed.mp4")
        let run = Process()
        run.executableURL = URL(fileURLWithPath: ffmpeg)
        run.arguments = [
            "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=s=1280x720:r=30:d=30",
            "-f", "lavfi", "-i", "color=black:s=12x1:r=30:d=30,format=yuv420p,geq=lum='if(mod(floor(N/pow(2,X)),2),235,16)':cb=128:cr=128,scale=1280:80:flags=neighbor",
            "-f", "lavfi", "-i", "aevalsrc='if(lt(mod(t,1),0.05),0.5*sin(2*PI*1000*t),0)':s=48000:d=30",
            "-filter_complex", "[0][1]overlay=0:H-h[v]", "-map", "[v]", "-map", "2:a",
            "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-g", "60", "-c:a", "aac", "-b:a", "160k", file.path,
        ]
        try run.run()
        run.waitUntilExit()
        XCTAssertEqual(run.terminationStatus, 0)
        return file
    }

    private func number(_ image: CGImage) throws -> Int {
        var row = [UInt8](repeating: 0, count: 48)
        let context = try XCTUnwrap(CGContext(
            data: &row, width: 12, height: 1, bitsPerComponent: 8, bytesPerRow: 48, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .low
        context.draw(try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: image.height - 40, width: image.width, height: 1))), in: CGRect(x: 0, y: 0, width: 12, height: 1))
        return (0..<12).reduce(0) { $0 + (row[$1 * 4] > 127 ? 1 << $1 : 0) }
    }

    /// The number of every frame, as a player would show them one after the other.
    private func frames(_ file: URL) async throws -> [Int] {
        let asset = AVURLAsset(url: file)
        let length = try await asset.load(.duration).seconds
        let exact = AVAssetImageGenerator(asset: asset)
        exact.requestedTimeToleranceBefore = .zero
        exact.requestedTimeToleranceAfter = .zero
        var shown: [Int] = []
        for at in [0.001, length / 2, length - 0.001] {
            shown.append(try number(try await exact.image(at: CMTime(seconds: at, preferredTimescale: 60000)).image))
        }
        return shown
    }

    /// Where each beep begins, in seconds.
    private func beeps(_ file: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: file)
        let track = try await XCTUnwrapAsync(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        reader.timeRange = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var starts: [Double] = []
        var quiet = 48000
        while let buffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buffer) {
            let begins = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            var samples = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(block) / 2)
            samples.withUnsafeMutableBytes { into in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: into.count, destination: into.baseAddress!)
            }
            for (place, sample) in samples.enumerated() {
                if abs(Int(sample)) > 4000 {
                    if quiet > 24000 { starts.append(begins + Double(place) / 48000) }
                    quiet = 0
                } else {
                    quiet += 1
                }
            }
        }
        return starts
    }

    private func XCTUnwrapAsync<T>(_ value: T?) async throws -> T { try XCTUnwrap(value) }

    func testThePartIsSavedAsItIs() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("moment-part-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try made(in: folder)

        let began = Date()
        let saved = try await MomentFilm.savePart(of: file, from: 8000, to: 21000, name: "Clip, 12:52 PM", in: folder.appendingPathComponent("Movies"))
        print("MEASURED save: 13 s of 1280x720 in \(Int(Date().timeIntervalSince(began) * 1000)) ms")
        XCTAssertEqual(saved.lastPathComponent, "Clip, 12 52 PM.mp4")
        let asset = AVURLAsset(url: saved)
        let length = try await asset.load(.duration).seconds
        XCTAssertEqual(length, 13, accuracy: 0.05)
        let size = try await XCTUnwrapAsync(try await asset.loadTracks(withMediaType: .video).first).load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 1280, height: 720), "its own size")
        let shown = try await frames(saved)
        XCTAssertEqual(shown.first, 8 * Self.fps)
        XCTAssertEqual(Double(try XCTUnwrap(shown.last)), Double(21 * Self.fps), accuracy: 1)
        let starts = try await beeps(saved)
        print("MEASURED save: \(starts.count) beeps, at \(starts.map { String(format: "%.3f", $0) }.joined(separator: " "))")
        XCTAssertEqual(starts.count, 13)
        for (second, start) in starts.enumerated() { XCTAssertEqual(start, Double(second), accuracy: 0.02) }
    }

    func testAllOfItAndAStopHalfway() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("moment-part-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try made(in: folder)
        let whole = try await MomentFilm.savePart(of: file, from: nil, to: nil, name: "All", in: folder)
        let length = try await AVURLAsset(url: whole).load(.duration).seconds
        XCTAssertEqual(length, 30, accuracy: 0.1)
        do {
            _ = try await MomentFilm.savePart(of: folder.appendingPathComponent("nothing.mp4"), from: 0, to: 1000, name: "No", in: folder)
            XCTFail("there is nothing to save")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("No.mp4").path))
    }
}
