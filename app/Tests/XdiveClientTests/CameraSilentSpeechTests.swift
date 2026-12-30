import Combine
import CoreGraphics
import CoreVideo
import Foundation
import SharedCameraBus
import Testing
@testable import XdiveClient
import XdiveCore
import os

@Suite struct CameraSilentSpeechTests {
    private let outer = [
        CGPoint(x: -5, y: 0), CGPoint(x: 0, y: 2),
        CGPoint(x: 5, y: 0), CGPoint(x: 0, y: -2),
    ]

    private func geometry(aperture: CGFloat) throws -> MouthLandmarkGeometry {
        try #require(MouthLandmarkGeometry.measure(
            outerLips: outer,
            innerLips: [CGPoint(x: 0, y: aperture), CGPoint(x: 0, y: -aperture)]
        ))
    }

    @Test func geometryMeasuresBothLipContoursAndIgnoresRollAndScale() throws {
        let inner = [CGPoint(x: 0, y: 1), CGPoint(x: 0, y: -1)]
        let original = try geometry(aperture: 1)
        #expect(abs(original.aspectRatio - 0.4) < 1e-10)
        #expect(abs(original.apertureRatio - 0.2) < 1e-10)

        let transform = CGAffineTransform(translationX: 50, y: 90).rotated(by: 0.7).scaledBy(x: 3, y: 3)
        let moved = try #require(MouthLandmarkGeometry.measure(
            outerLips: outer.map { $0.applying(transform) },
            innerLips: inner.map { $0.applying(transform) }
        ))
        #expect(abs(moved.aspectRatio - original.aspectRatio) < 1e-10)
        #expect(abs(moved.apertureRatio - original.apertureRatio) < 1e-10)
        #expect(MouthLandmarkGeometry.measure(outerLips: [.zero, .zero, .zero], innerLips: inner) == nil)
        #expect(MouthLandmarkGeometry.measure(outerLips: outer, innerLips: []) == nil)
    }

    @Test func segmenterRequiresOnsetAndQuietOffsetWindows() throws {
        let closed = try geometry(aperture: 0.15)
        let open = try geometry(aperture: 0.95)
        var segmenter = LipActivitySegmenter()
        #expect(!segmenter.ingest(closed, timestampMs: 0).isMoving)
        #expect(!segmenter.ingest(closed, timestampMs: 40).isMoving)
        let opening = segmenter.ingest(open, timestampMs: 80)
        #expect(opening.isMoving)
        #expect(abs(opening.apertureDelta - 0.16) < 1e-10)
        #expect(!opening.speechStarted)
        #expect(segmenter.ingest(closed, timestampMs: 120).speechStarted)
        let quiet = segmenter.ingest(closed, timestampMs: 359)
        #expect(!quiet.isMoving)
        #expect(!quiet.speechEnded)
        #expect(segmenter.ingest(closed, timestampMs: 360).speechEnded)
        #expect(!segmenter.ingest(closed, timestampMs: 400).speechEnded)
    }

    @Test func separatedMovementsAndMissingFaceDoNotCreateUtterances() throws {
        let closed = try geometry(aperture: 0.15)
        let open = try geometry(aperture: 0.95)
        var segmenter = LipActivitySegmenter()
        _ = segmenter.ingest(closed, timestampMs: 0)
        _ = segmenter.ingest(open, timestampMs: 40)
        #expect(!segmenter.ingest(closed, timestampMs: 230).speechStarted)
        #expect(segmenter.ingest(open, timestampMs: 260).speechStarted)
        #expect(!segmenter.ingest(nil, timestampMs: 300).speechEnded)
        #expect(!segmenter.ingest(closed, timestampMs: 550).isMoving)
        #expect(!segmenter.ingest(open, timestampMs: 1_050).isMoving)
    }

    @Test func configLoadsLocalAndHTTPAndFallsBackForMissingOrInvalidFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(SilentSpeechProviderConfig.load(from: url) == .disabled)
        let json = """
        {"schema":"silent-speech-providers.v1","confidenceThreshold":0.71,"providers":[
            {"id":"lipflow","kind":"local"},
            {"id":"skysilent","kind":"http","endpoint":"http://127.0.0.1:7474/read",
             "weight":2,"confidenceScale":1.2,"confidenceBias":-0.1}
        ]}
        """
        try Data(json.utf8).write(to: url)
        let config = SilentSpeechProviderConfig.load(from: url)
        #expect(config.confidenceThreshold == 0.71)
        #expect(config.providers.map(\.id) == ["lipflow", "skysilent"])
        #expect(config.providers.first?.confidenceScale == 1)
        #expect(config.providers.last?.weight == 2)
        #expect(config.providers.last?.endpoint?.path == "/read")

        for invalid in [
            "{",
            json.replacingOccurrences(of: "silent-speech-providers.v1", with: "unknown"),
            json.replacingOccurrences(of: "skysilent", with: "lipflow"),
            json.replacingOccurrences(of: "http://127.0.0.1:7474/read", with: "file:///read"),
        ] {
            try Data(invalid.utf8).write(to: url)
            #expect(SilentSpeechProviderConfig.load(from: url) == .disabled)
        }
    }

    private func provider(_ id: String, scale: Double = 1, bias: Double = 0) throws -> SilentSpeechProviderConfig.Provider {
        let json = """
        {"id":"\(id)","kind":"local","confidenceScale":\(scale),"confidenceBias":\(bias)}
        """
        return try JSONDecoder().decode(SilentSpeechProviderConfig.Provider.self, from: Data(json.utf8))
    }

    @Test func fusionUsesAgreementAcrossNBestListsAndCalibratesBeforeThreshold() throws {
        let results: [SilentSpeechNBestFusion.Result] = [
            .init(provider: try provider("lipflow"), hypotheses: [
                .init(text: "Stop", confidence: 0.98),
                .init(text: "Open Notes", confidence: 0.81),
                .init(text: "open notes", confidence: 0.70),
            ]),
            .init(provider: try provider("custom", scale: 1.2, bias: -0.1), hypotheses: [
                .init(text: "Next", confidence: 0.97),
                .init(text: " open  notes ", confidence: 0.75),
                .init(text: "Stop", confidence: .infinity),
            ]),
        ]
        let fused = try #require(SilentSpeechNBestFusion.fuse(results, vocabularyHints: ["Stop"]))
        #expect(fused.word == "Open Notes")
        #expect(abs(fused.confidence - 0.805) < 1e-10)
        #expect(abs(fused.distance - 0.195) < 1e-10)
        #expect(SilentSpeechNBestFusion.fuse(Array(results.reversed())) == fused)
        #expect(SilentSpeechNBestFusion.fuse(results, vocabularyHints: ["Open Notes"], confidenceThreshold: 0.81) == nil)
    }

    @Test func contextBreaksTiesWithoutTurningWeakGuessesIntoMatches() throws {
        let results: [SilentSpeechNBestFusion.Result] = [
            .init(provider: try provider("room"), hypotheses: [
                .init(text: "Next", confidence: 0.84),
                .init(text: "Open", confidence: 0.84),
            ]),
        ]
        #expect(SilentSpeechNBestFusion.fuse(results)?.word == "Next")
        #expect(SilentSpeechNBestFusion.fuse(results, vocabularyHints: [" open "])?.word == "Open")
        #expect(SilentSpeechNBestFusion.fuse(results, vocabularyHints: ["Open"], confidenceThreshold: 0.9) == nil)
    }

    private func localConfig() throws -> SilentSpeechProviderConfig {
        try JSONDecoder().decode(SilentSpeechProviderConfig.self, from: Data("""
        {"schema":"silent-speech-providers.v1","providers":[{"id":"reader","kind":"local"}]}
        """.utf8))
    }

    @MainActor
    @Test func bridgeSharesTheConfiguredCaptureSessionAndReleasesItsSubscription() async throws {
        let bus = SharedCameraBus(
            config: CameraBusConfig(preferredDeviceUID: "room-input"),
            backend: SilentSpeechTestCamera()
        )
        let existing = try bus.subscribe(consumerId: "test.gaze", modalities: ["eye_gaze"]) { _ in }
        defer { bus.unsubscribe(existing) }
        let bridge = CameraSilentSpeechBridge(
            cameraBus: bus, config: try localConfig(), localProviders: ["reader": { _ in [] }],
            analyze: { _ in nil }
        )
        defer { bridge.stop() }

        bridge.start()
        for _ in 0..<100 where bus.snapshot().subscriberCount < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let running = bus.snapshot()
        #expect(running.activeDeviceUID == "room-input")
        #expect(running.activeSessionCount == 1)
        #expect(running.activeModalities == ["eye_gaze", "silent_speech_camera"])

        bridge.stop()
        for _ in 0..<100 where bus.snapshot().subscriberCount > 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(bus.snapshot().activeModalities == ["eye_gaze"])
        #expect(bus.snapshot().activeSessionCount == 1)
    }

    @MainActor
    @Test func telemetryTracksRealMotionAndRecognitionWithoutACamera() async throws {
        let config = try localConfig()
        let unavailable = CameraSilentSpeechBridge(config: config)
        unavailable.start()
        #expect(unavailable.telemetryState == .unavailable)

        let closed = try geometry(aperture: 0.15)
        let open = try geometry(aperture: 0.95)
        let analyzed = OSAllocatedUnfairLock(initialState: Set<Double>())
        let bridge = CameraSilentSpeechBridge(
            cameraBus: nil, config: config,
            localProviders: ["reader": { request in
                guard request.sourceID == "room-camera", request.vocabularyHints == ["Open Notes"],
                      request.frames.count >= 3 else { return [] }
                return [.init(text: "Open Notes", confidence: 0.93)]
            }],
            analyze: { packet in
                analyzed.withLock { _ = $0.insert(packet.timestampMs) }
                return .init(timestampMs: packet.timestampMs,
                             geometry: packet.timestampMs == 40 ? open : closed, jpeg: Data([1]))
            }
        )
        var observed: [CapabilityTelemetryState] = []
        let observation = bridge.$telemetryState.sink { observed.append($0) }
        defer {
            observation.cancel()
            bridge.stop()
        }
        var emitted: SilentSpeechMatch?
        var stateAtEmission: CapabilityTelemetryState?
        bridge.onWordDetected = { [weak bridge] match in
            emitted = match
            stateAtEmission = bridge?.telemetryState
        }
        bridge.vocabularyHints = ["Open Notes"]
        bridge.start(externalOnly: true)
        #expect(bridge.telemetryState == .enabled)

        var storage: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_32BGRA, nil, &storage)
        try #require(status == kCVReturnSuccess)
        let buffer = try #require(storage)

        func feed(_ timestamp: Double, until received: () -> Bool) async throws {
            // The worker may drop frames while delivering the previous update.
            // Wait for this timestamp before feeding the next part of the movement.
            for _ in 0..<100 {
                bridge.ingestExternalFrame(buffer, timestampMs: timestamp, sourceID: "room-camera")
                try await Task.sleep(for: .milliseconds(10))
                if analyzed.withLock({ $0.contains(timestamp) }) && received() { return }
            }
            Issue.record("Frame at \(timestamp) ms did not reach its expected state")
        }

        try await feed(0) { bridge.telemetryState == .enabled }
        #expect(!observed.contains(.tracking))
        try await feed(40) { bridge.telemetryState == .tracking }
        try await feed(80) { bridge.telemetryState == .tracking }
        try await feed(120) { bridge.telemetryState == .enabled }
        try await feed(360) { emitted != nil && bridge.telemetryState == .enabled }

        #expect(emitted?.word == "Open Notes")
        #expect(stateAtEmission == .acting)
        #expect(observed.contains(.recognizing))
        #expect(observed.contains(.acting))
        #expect(bridge.telemetryState == .enabled)

        bridge.checkForStalledInput(at: ProcessInfo.processInfo.systemUptime + 2)
        #expect(bridge.telemetryState == .interrupted)
        try await feed(400) { bridge.telemetryState == .enabled }
        bridge.stop()
        #expect(bridge.telemetryState == .available)
        #expect(observed == [.available, .enabled, .tracking, .enabled, .recognizing, .acting, .enabled, .interrupted, .enabled, .available])
    }
}

private final class SilentSpeechTestCamera: CameraCaptureBackend {
    private(set) var activeDeviceUID: String?
    private(set) var currentFPS = 0.0
    var isRunning: Bool { activeDeviceUID != nil }
    var activeSessionCount: Int { isRunning ? 1 : 0 }

    func availableDevices() -> [CameraDeviceDescriptor] {
        [.init(uniqueID: "room-input", localizedName: "Room Camera", isExternal: true)]
    }

    func start(
        device: CameraDeviceDescriptor,
        config: CameraBusConfig,
        onFrame: @escaping @Sendable (CVPixelBuffer, Double) -> Void
    ) throws {
        activeDeviceUID = device.uniqueID
        currentFPS = config.fpsActive
    }

    func setTargetFPS(_ fps: Double) {
        currentFPS = fps
    }

    func stopAndRelease() {
        activeDeviceUID = nil
    }
}
