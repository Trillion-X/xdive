import Foundation
import Testing
@testable import XdiveClient
@testable import XdiveCore

/// R146: the brain's mic.state sets the app's paused state; a paused app sends no frame or audio, and
/// the pause or resume it sends goes out even while paused (it is how the app resumes).
@MainActor @Suite struct MicPauseTests {
    func session() -> ClientSession {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.inputTap = false
        cfg.captureEnabled = false
        return ClientSession(config: cfg, overlay: OverlayController())
    }

    @Test func theBrainsMicStateSetsPausedAndItsChangesReachTheApp() {
        let s = session()
        var seen: [Bool] = []
        s.onMicState = { seen.append($0) }
        #expect(!s.micPaused)
        s.handle(Envelope(type: EventType.micState, ts: 0, data: ["state": .string("paused"), "how": .string("voice")]))
        #expect(s.micPaused && !s.mayTalk)
        s.handle(Envelope(type: EventType.micState, ts: 0, data: ["state": .string("open"), "how": .string("app")]))
        #expect(!s.micPaused && s.mayTalk)
        #expect(seen == [true, false])
    }

    @Test func aPausedAppTakesNoFrameAndAudioOutOfItsMic() {
        let s = session()
        s.setMicPaused(true)
        #expect(s.micPaused && !s.mayTalk)
        s.sendAudio(Data([0, 1, 2, 3]), seq: 1)  // dropped before the connection: nothing to assert but no crash
        s.setMicPaused(false)
        #expect(!s.micPaused && s.mayTalk)
    }

    /// Whoever switches the microphone off gets no question from macOS about listening on. Where that is allowed already, the words that
    /// switch it on again are heard.
    @Test func pausingNeverMakesMacOSAsk() {
        let s = session()
        var asked = 0
        s.spotter.isAllowed = {
            asked += 1
            return false
        }
        s.handle(Envelope(type: EventType.micState, ts: 0, data: ["state": .string("paused"), "how": .string("app"), "resume_phrases": .array([.string("resume xdive")])]))
        #expect(s.micPaused && s.micResumePhrases == ["resume xdive"])
        #expect(asked == 1 && !s.spotter.listening, "it only looks whether it may")
    }

    /// Only somebody who has spoken is asked whether their words may be heard: on the Mac while xdive's own ears aren't there yet, and on
    /// the phone.
    @Test func onlySpokenWordsMakeMacOSAsk() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources").standardizedFileURL
        let all = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        let asking = all.filter { $0.pathExtension == "swift" && (try? String(contentsOf: $0, encoding: .utf8))?.contains("SFSpeechRecognizer.requestAuthorization") == true }
        #expect(Set(asking.map(\.lastPathComponent)) == ["OnDeviceSpeech.swift", "VoiceCaptureEngine.swift"])
    }

    /// Somebody who keeps listening off still has AIs that work on the screen.
    @Test func whileItIsPausedOtherAIsGoOnWorking() {
        let s = session()
        var sent: [String] = []
        s.connection.sentTap = { sent.append($0.type) }
        s.setMicPaused(true)
        s.publishState(force: true)
        s.handle(Envelope(type: EventType.commands, ts: 0, data: ["cmds": .array([.object(["cmd_id": .string("c1"), "line": .string("wait 1")])])]))
        #expect(sent.starts(with: [EventType.micSet, EventType.clientState]) && sent.contains(EventType.commandResults))
        // Nothing that comes from the microphone.
        sent = []
        s.endAudio()
        s.sendAudio(Data([0, 1]), seq: 1)
        #expect(sent.isEmpty)
        s.setMicPaused(false)
        s.endAudio()
        #expect(sent == [EventType.micSet, EventType.inputAudioEnd])
    }

    @Test func theMicStateRoundTripsItsWireShape() throws {
        let row = try JSONValue.from(MicState(state: "paused", how: "app"))
        let back = try row.decode(MicState.self)
        #expect(back == MicState(state: "paused", how: "app"))
        #expect(EventType.micSet == "mic.set" && EventType.micState == "mic.state")
    }
}
