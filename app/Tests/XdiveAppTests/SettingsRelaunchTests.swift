import AVFoundation
import Foundation
import XdiveClient
import Testing
@testable import XdiveApp
import XdiveCore

/// Run twice with the same temporary defaults suite, in separate test processes.
/// The second must find the first process's marker before checking the saved switches.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["XDIVE_RELAUNCH_SUITE"] != nil))
struct SettingsRelaunchTests {
    @Test func withdrawalSurvivesRelaunch() throws {
        let env = ProcessInfo.processInfo.environment
        let id = try #require(env["XDIVE_RELAUNCH_SUITE"].flatMap(UUID.init(uuidString:)))
        let suite = "ai.xdive.tests.relaunch.\(id.uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        let writing = env["XDIVE_RELAUNCH_PHASE"] == "write"
        if writing {
            store.removePersistentDomain(forName: suite)
            store.set(true, forKey: "disclosureAccepted")
        }
        let state = AppState(store: store)
        state.keyIsSaved = { _ in false }
        state.ensureBrain = { _, _ in }
        var asked = 0, allowed = false
        state.letScreenBeSeen = { if $0 { allowed = true } }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        if writing { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let quiet = CapabilitiesSettingsStore(fileURL: folder.appendingPathComponent("capabilities.json"))
        let sounds = SoundFeedbackEngine(defaults: store, userSoundsDir: folder)
        sounds.checkOnly = true
        let triggers = ProfileTriggersStore(fileURL: folder.appendingPathComponent("triggers.json"))
        let eyes = GazeCursorState()
        let camera = MultimodalGazeGesturesStore(
            gazeState: eyes, visionTracker: VisionMultimodalTracker(gazeState: eyes, permission: { .denied }),
            gesturesFileURL: folder.appendingPathComponent("gestures.json"), gazeCursorFileURL: folder.appendingPathComponent("gaze.json"),
            cameraBusFileURL: folder.appendingPathComponent("camera.json")
        )
        state.showDisclosure = { asked += 1 }
        let switches: [ReferenceWritableKeyPath<AppState, Bool>] = [
            \.showFloatingVoiceOrb, \.showsWhoJoins, \.followCursor, \.updateDaily,
            \.driveConsent, \.confirmRisky, \.autoStartBrain, \.letModelSeeXdive, \.voiceOn,
            \.drawingOn, \.drawingsVisible
        ]
        func values() -> [Bool] {
            switches.map { state[keyPath: $0] } + [
                quiet.livestreamCameraQuietMode, sounds.enabled, sounds.headphonesOnly,
                eyes.gazeEnabled, eyes.showGazeCursor, camera.handGesturesEnabled
            ]
        }
        if writing {
            try #require(state.consent.accepted != nil)
            let before = values()
            quiet.setLivestreamQuietMode(!quiet.livestreamCameraQuietMode)
            sounds.enabled.toggle()
            sounds.headphonesOnly.toggle()
            camera.setGazeEnabled(!eyes.gazeEnabled)
            camera.setShowGazeCursor(!eyes.showGazeCursor)
            camera.setHandGesturesEnabled(!camera.handGesturesEnabled)
            try #require(!camera.detectors.isEmpty && !triggers.rows.isEmpty)
            for row in camera.detectors { camera.toggleDetector(id: row.id, enabled: !row.enabled) }
            for var row in triggers.rows {
                row.enabled.toggle()
                try #require(triggers.keep(row))
            }
            store.set(camera.detectors.map(\.enabled), forKey: "detectors")
            store.set(triggers.rows.map(\.enabled), forKey: "triggers")
            for key in switches { state[keyPath: key].toggle() }
            state.letAIsSee(false)
            #expect(values() == before.map { !$0 })
            store.set(values(), forKey: "expected")
            store.set(Int(ProcessInfo.processInfo.processIdentifier), forKey: "writer")
            #expect(store.synchronize())
            return
        }
        defer {
            store.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let writer = try #require(store.object(forKey: "writer") as? Int)
        #expect(writer != Int(ProcessInfo.processInfo.processIdentifier))
        let expected = try #require(store.array(forKey: "expected") as? [Bool])
        #expect(values() == expected)
        #expect(camera.detectors.map(\.enabled) == store.array(forKey: "detectors") as? [Bool])
        #expect(triggers.rows.map(\.enabled) == store.array(forKey: "triggers") as? [Bool])
        #expect(store.object(forKey: "disclosureAccepted") == nil)
        #expect(state.consent.accepted == nil && !state.disclosureAccepted)
        state.connect()
        #expect(asked == 0 && state.session == nil)
        state.startListening()
        #expect(asked == 1 && state.needsDisclosure && !state.listening && state.session == nil && !allowed)
    }
}
