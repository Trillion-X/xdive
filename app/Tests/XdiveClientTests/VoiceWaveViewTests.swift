import AppKit
import SwiftUI
import Testing
@testable import XdiveClient

/// The one voice wave, drawn offscreen at the hover card's size: flat when silent, moving with the voice.
@MainActor @Test func voiceWaveIsStillWhenSilentAndFollowsTheVoice() throws {
    func draw(_ level: Double, _ bands: [Double], _ name: String) throws -> [UInt8] {
        let view = VoiceWaveView(level: level, bands: bands)
            .frame(width: 180, height: ScreenLookControlMetrics.height)
            .padding(12)
            .background(Color(white: 0.13))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        let image = try #require(renderer.cgImage)
        if let dir = ProcessInfo.processInfo.environment["XDIVE_HOVER_PROOF_DIR"], !dir.isEmpty {
            let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("wave-\(name).png"))
        }
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let paper = try #require(CGContext(data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                               bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            paper.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return pixels
    }
    /// How far the two pixels are apart that differ most, of 255. macOS 15 can draw the same thing twice with a colour
    /// step between them.
    func apart(_ one: [UInt8], _ other: [UInt8]) -> Int {
        one.count == other.count ? zip(one, other).map { abs(Int($0) - Int($1)) }.max() ?? 0 : 255
    }
    let none = Array(repeating: 0.0, count: AudioSignalMeter.bandCount)
    let silent = try draw(0, none, "silent")
    let still = apart(try draw(0, none, "silent"), silent)
    let moved = apart(try draw(0.6, BuddyModel.fallbackBands(for: 0.6), "speaking"), silent)
    #expect(still <= 2, "silence never moves")
    #expect(moved > 60, "the wave follows the voice: \(moved)")
}
