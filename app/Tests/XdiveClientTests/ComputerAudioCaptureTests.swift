import AVFoundation
@testable import CaptureTheScreen
import Foundation
import ScreenCaptureKit
import Testing
@testable import XdiveClient

@MainActor @Suite struct ComputerAudioCaptureTests {
    @Test func soundOnlyWithoutVoicesOrScreenFrames() {
        let config = ComputerAudioCapture.config
        let stream = config.makeStreamConfiguration()
        #expect(!config.mode.capturesScreen)
        #expect(stream.capturesAudio && stream.excludesCurrentProcessAudio)
        if #available(macOS 15, *) { #expect(!stream.captureMicrophone) }
        #expect(config.audioFormat.bytesPerChunk == 960)
    }

    @Test func sharingUsesOnlyKnownOpenAppsOutsideTheKeepOutList() {
        let apps = ["xdive", "Music", "Private", "Hidden window", "coreaudio-player-f43a9",
                    "xdive-voice", "Passwords", "No bundle", "Private"].enumerated().map { i, name in
            ScreenKeepOutApp(processID: Int32(i + 1), bundleID: i == 7 ? nil : "com.apple." + name, name: name)
        }
        var hidden = ScreenKeepOutInputs(bundleIDs: ["com.apple.Private"], windowIDs: [10])
        let windows = [ScreenKeepOutWindow(windowID: 10, processID: 4, title: "")]
        let allowed = ComputerAudioCapture.allowed(apps, windows, &hidden, ownPID: 1)
        #expect(allowed == [2])
        let relaunched = apps.map { ScreenKeepOutApp(processID: $0.processID + 10, bundleID: $0.bundleID, name: $0.name) }
        let opened = ScreenKeepOutApp(processID: 20, bundleID: "media.video", name: "Video")
        let refreshed = ComputerAudioCapture.allowed(relaunched + [opened], [], &hidden, ownPID: 11)
        #expect(refreshed == [12, 20])
    }

    @Test func aFailedStopRetainsOwnershipUntilMacOSConfirmsShutdown() async {
        var attempts = 0, delays: [Bool] = []
        await ComputerAudioCapture.shutDown(reportDelay: { delays.append($0) }, retry: .zero) {
            attempts += 1
            return attempts == 3
        }
        #expect(attempts == 3)
        #expect(delays == [true, false])
    }

    @Test func stereoMixBecomesTwentyMillisecondFrames() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        buffer.frameLength = 4800
        let stereo = try #require(buffer.floatChannelData)
        for i in 0..<4800 {
            stereo[0][i] = 0.5
            stereo[1][i] = 0
        }
        let converter = SystemAudioConverter(outputFormat: ComputerAudioCapture.format)
        let frames = converter.processBuffer(buffer, hostTimeNs: 0)
        #expect(frames.count >= 4)
        for frame in frames {
            #expect(frame.pcm16LE.count == 960)
            #expect(frame.channels == 1 && frame.sampleRate == 24000)
            #expect((-13 ... -11).contains(frame.rmsDbfs))
        }
    }
}

/// A first stop finishes while start is suspended. The compensating stop fails, then a retry succeeds.
private final class LateCaptureDriver: CaptureStreamDriver, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var starting = false
    private let gate = AsyncStream<Void>.makeStream()
    var inStart: Bool { lock.withLock { starting } }
    var stops: Int { lock.withLock { count } }
    func completeStart() { gate.continuation.finish() }
    func startCapture() async throws {
        lock.withLock { starting = true }
        for await _ in gate.stream {}
    }
    func stopCapture() async throws {
        let n = lock.withLock { count += 1; return count }
        if n == 2 { throw CancellationError() }
    }
    func addStreamOutput(_ output: any SCStreamOutput, type: SCStreamOutputType, sampleHandlerQueue: DispatchQueue?) throws {}
    func removeStreamOutput(_ output: any SCStreamOutput, type: SCStreamOutputType) throws {}
    func updateConfiguration(_ streamConfig: SCStreamConfiguration) async throws {}
}

extension ComputerAudioCaptureTests {
    @Test func shutdownWaitsForTheLateStartAndRetriesItsFailedStop() async throws {
        let driver = LateCaptureDriver()
        defer { driver.completeStart() }
        let session = MacCaptureSession(config: ComputerAudioCapture.config, consentCheck: { true },
            permissionCheck: { _ in true }, tapTracker: AudioTapTracker(), tapListReader: { [] },
            tapOwnerPIDReader: { _ in nil }, streamFactory: { _, _, _ in (driver, nil, 1) })
        let source = ComputerAudioCapture(session: session)
        let task = Task { try await source.start(samples: { _ in }, ended: {}) }
        for _ in 0..<100 where !driver.inStart { try await Task.sleep(for: .milliseconds(10)) }
        try #require(driver.inStart)
        var reports = [Bool]()
        source.stop { reports.append($0) }
        for _ in 0..<100 where !reports.contains(true) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!session.isSettled)
        #expect(driver.stops == 1 && reports == [true])
        driver.completeStart()
        _ = await task.result
        for _ in 0..<150 where reports.last != false { try await Task.sleep(for: .milliseconds(20)) }
        #expect(session.isSettled && driver.stops == 3)
        #expect(reports == [true, false])
    }
}
