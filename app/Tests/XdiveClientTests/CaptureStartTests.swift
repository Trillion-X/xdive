import Foundation
import ScreenCaptureKit
import Testing
@testable import XdiveClient
import XdiveCore

/// No screen capture or system permission prompt. Only exercise the failure callback.
@MainActor
@Suite struct CaptureStartTests {
    /// On a Mac where the program that started the tests may record, too.
    @Test func theTestsNeverRecordTheScreen() async {
        do {
            _ = try await ScreenCapturer.screenContent()
            Issue.record("macOS was asked for the screen")
        } catch { #expect((error as? SCStreamError)?.code == .userDeclined) }
    }

    /// Also where macOS would allow it.
    @Test func beforeThePersonsYesMacOSIsNotEvenAsked() async {
        var asked = 0
        for mayLook in [false, true] {
            _ = try? await ScreenCapturer.screenContent(mayLook: mayLook) { _, _ in
                asked += 1
                throw SCStreamError(.userDeclined)
            }
            #expect(asked == (mayLook ? 1 : 0))
        }
        #expect(!ScreenConsent.isGiven, "only the app's own state gives it")
    }

    @Test func reportsOneActionableErrorPerFailureAndAllowsRetry() {
        var config = SessionConfig()
        config.captureMode = .app
        config.targetApp = "PrivateTestTarget"
        let session = ClientSession(config: config)
        let source = ScreenCapturer(options: session.configCapture(), clock: session.clock) { _ in }
        session.capturer = source
        session.capturing = true
        var errors: [ErrorEvent] = []
        var logs: [String] = []
        session.events.error = { errors.append($0) }
        session.events.log = { logs.append($0) }
        let refused = NSError(domain: "xdive", code: 2, userInfo: [NSLocalizedDescriptionKey: "PrivateTestTarget"])
        session.captureStartFailed(source, error: refused, permitted: false)
        session.captureStartFailed(source, error: refused, permitted: false)
        #expect(!session.capturing)
        #expect(errors == [ErrorEvent(code: "capture_start", message: "Check Screen Recording permission")])
        session.captureStartFailed(source, error: refused, permitted: true)
        #expect(errors.last?.message == "Show the shared app's window")
        #expect(!logs.joined().contains("PrivateTestTarget"))
        #expect(session.configCapture().mode == .app)
        #expect(session.configCapture().targetApp == config.targetApp)
    }

    @Test func distinguishesMissingSelectionFromOtherCaptureFailures() {
        var config = SessionConfig()
        config.captureMode = .app
        let session = ClientSession(config: config)
        let source = ScreenCapturer(options: session.configCapture(), clock: session.clock) { _ in }
        session.capturer = source
        var errors: [String] = []
        session.events.error = { errors.append($0.message) }
        session.captureStartFailed(source, error: NSError(domain: "xdive", code: 2), permitted: true)
        session.captureStartFailed(source, error: NSError(domain: "Different", code: 2), permitted: true)
        #expect(errors == ["Choose an app to share", "Screen capture failed. Try reconnecting."])
        #expect(session.configCapture().mode == .app && session.configCapture().targetApp == nil)
    }

    @Test func ignoresLateFailureAfterReplacementOrClose() {
        let session = ClientSession(config: SessionConfig())
        let old = ScreenCapturer(options: CaptureOptions(), clock: session.clock) { _ in }
        let current = ScreenCapturer(options: CaptureOptions(), clock: session.clock) { _ in }
        session.capturer = current
        session.capturing = true
        var errors: [ErrorEvent] = []
        session.events.error = { errors.append($0) }
        let failure = NSError(domain: "Test", code: 1)
        session.captureStartFailed(old, error: failure, permitted: false)
        #expect(session.capturing && errors.isEmpty)
        session.close()
        session.captureStartFailed(current, error: failure, permitted: true)
        #expect(session.capturing && errors.isEmpty)
    }
}
