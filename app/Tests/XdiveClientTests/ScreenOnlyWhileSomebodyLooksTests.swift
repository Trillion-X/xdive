import Foundation
import Testing
import XdiveCore
@testable import XdiveClient

/// No screen is captured here: the sessions have no permission asked and no service, only a capturer that never started.
@MainActor @Suite struct ScreenOnlyWhileSomebodyLooksTests {
    private func session(private isPrivate: Bool = false) -> ClientSession {
        var config = SessionConfig()
        if isPrivate { (config.captureMode, config.targetApp) = (.app, "PrivateTestTarget") }
        let session = ClientSession(config: config)
        session.capturer = ScreenCapturer(options: CaptureOptions(), clock: session.clock) { _ in }
        session.capturing = true
        return session
    }

    @Test func itRestsWhenTheTimeIsOver() async throws {
        let session = session(), first = try #require(session.capturer)
        session.applySessionConfigure(SessionConfigure(screen_for_s: 1))
        #expect(session.capturer === first && !first.stopped, "it goes on with the one it has")
        for _ in 0..<200 where session.capturer != nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(session.capturer == nil && first.stopped)
        session.close()
    }

    @Test func askingAgainMovesTheEnd() async throws {
        let session = session()
        session.applySessionConfigure(SessionConfigure(screen_for_s: 1))
        session.applySessionConfigure(SessionConfigure(screen_for_s: 60))
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(session.capturer != nil)
        session.close()
    }

    @Test func privateModeNeverRests() {
        let session = session(private: true)
        session.restScreen()
        #expect(session.capturer != nil, "there the capture says which window input may reach")
        session.close()
    }

    @Test func aRestIsNoMissingPermission() {
        let session = session()
        #expect(session.lastScreenFrameAt == nil)
        session.noteScreenFrame(at: Date(timeIntervalSinceNow: -60))
        #expect(!InputReadiness.framesSeen(lastFrame: session.lastScreenFrameAt))
        session.restScreen()
        #expect(InputReadiness.framesSeen(lastFrame: session.lastScreenFrameAt))
        session.close()
    }
}
