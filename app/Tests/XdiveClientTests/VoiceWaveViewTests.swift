import AppKit
import SwiftUI
import Testing
@testable import XdiveClient

/// The one voice wave, drawn offscreen at the hover card's size: flat when silent, moving with the voice.
@MainActor @Test func voiceWaveIsStillWhenSilentAndFollowsTheVoice() throws {
    func draw(_ level: Double, _ bands: [Double], _ name: String) throws -> Data {
        let view = VoiceWaveView(level: level, bands: bands)
            .frame(width: 180, height: ScreenLookControlMetrics.height)
            .padding(12)
            .background(Color(white: 0.13))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        let image = try #require(renderer.cgImage)
        let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        if let dir = ProcessInfo.processInfo.environment["XDIVE_HOVER_PROOF_DIR"], !dir.isEmpty {
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("wave-\(name).png"))
        }
        return png
    }
    let none = Array(repeating: 0.0, count: AudioSignalMeter.bandCount)
    let silent = try draw(0, none, "silent")
    #expect(try draw(0, none, "silent") == silent, "silence never moves")
    #expect(try draw(0.6, BuddyModel.fallbackBands(for: 0.6), "speaking") != silent)
}
