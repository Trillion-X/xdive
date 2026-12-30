import AppKit
import Foundation
import SwiftUI
import Testing
@testable import XdiveApp

@Suite(.serialized) struct GesturePoolAndWalkthroughTests {
    private func tempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    @Test func openPoolLoadsCanonicalAndDropInPacksWithZeroClosedEnums() throws {
        let dir = try tempDir("gesture-pool-open")
        defer { try? FileManager.default.removeItem(at: dir) }

        let catalog = GesturePoolCatalog(xdiveDir: dir)
        #expect(catalog.templates.count >= 12)
        #expect(catalog.templates.contains { $0.id == "whistle_up" })
        #expect(catalog.templates.contains { $0.id == "whistle_down" })
        #expect(catalog.templates.contains { $0.id == "double_snap" })
        #expect(catalog.templates.contains { $0.id == "pinch" })

        // Install an unseen drop-in pack introducing a brand-new modality ("watch") with zero code changes.
        let packJSON = """
        {
          "schema": "trillion.gesture-pool.v1",
          "packs": [
            { "id": "watch-signals", "title": "Watch signals", "summary": "Wrist gestures while walking", "origin": "community" }
          ],
          "templates": [
            {
              "id": "wrist_double_tap",
              "title": "Wrist double tap",
              "cue": "Tap thumb and index twice on your watch hand",
              "use_for": "Answer a card while walking across the room.",
              "modality": "watch",
              "detector_ref": "watch:double_tap",
              "default_action": "toggle_live",
              "recommended_reps": 2,
              "stage_scene": "hand_spark",
              "symbol": "applewatch",
              "pack_id": "watch-signals",
              "origin": "community"
            }
          ]
        }
        """
        let incoming = dir.appendingPathComponent("incoming-watch-pack.json")
        try packJSON.write(to: incoming, atomically: true, encoding: .utf8)

        let installed = catalog.installPackFile(at: incoming)
        #expect(installed != nil)
        #expect(catalog.problem == nil)
        #expect(catalog.templates.contains { $0.id == "wrist_double_tap" && $0.modality == "watch" })
        #expect(catalog.availableModalities.contains("watch"))
    }

    @MainActor
    @Test func aGestureThatStandsInTheFileTwiceIsReadOnce() throws {
        let dir = try tempDir("gesture-habits-twice")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("gesture-habits.json")
        GestureHabitStore(fileURL: file).recordPracticeCompletion(templateId: "wave", reps: 2, targetReps: 2, isReal: true)
        var saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let record = try #require((saved["records"] as? [[String: Any]])?.first)
        saved["records"] = [record.merging(["templateId": "Wave", "practicedReps": 1]) { $1 }, record]
        try JSONSerialization.data(withJSONObject: saved).write(to: file)
        #expect(GestureHabitStore(fileURL: file).records.mapValues(\.practicedReps) == ["wave": 2])
    }

    @MainActor
    @Test func doItTwiceWalkthroughRequiresTwoMatchingRepsAndPersistsBindingAndHabit() throws {
        let dir = try tempDir("gesture-walkthrough-l247")
        defer { try? FileManager.default.removeItem(at: dir) }

        let catalog = GesturePoolCatalog(xdiveDir: dir)
        let habits = GestureHabitStore(fileURL: dir.appendingPathComponent("gesture-habits.json"))
        let triggers = ProfileTriggersStore(fileURL: dir.appendingPathComponent("profile-triggers.json"))
        let lesson = SoundLesson(ask: { _ in [:] }, listen: { _, _ in {} }, mayListen: { true })

        let session = GestureWalkthroughSession(
            catalog: catalog,
            habits: habits,
            triggers: triggers,
            soundLesson: lesson,
            askService: { _ in [:] },
            listenMic: { _, _ in {} },
            initialTemplateID: "whistle_up",
            isHeadlessStatic: true
        )
        defer { session.stopPractice() }

        session.selectedAction = "coordinator.focus"
        session.startPractice()
        #expect(session.phase == .practicing(rep: 0, target: 2, feedback: nil))

        // A wrong gesture during practice gives helpful feedback and does NOT advance rep count.
        let wrongConsumed = GestureWalkthroughEventBus.shared.intercept(modality: "sound", key: "desk_knock", label: "Desk knock")
        #expect(wrongConsumed == true)
        if case .practicing(let rep, _, let feedback) = session.phase {
            #expect(rep == 0)
            #expect(feedback?.contains("Desk knock") == true)
        } else {
            Issue.record("expected practicing phase after mismatch")
        }

        // Rep 1 succeeds -> transitions to Rep 2 with reduced scaffolding prompt (lesson:L247 #3).
        let rep1Consumed = GestureWalkthroughEventBus.shared.intercept(modality: "sound", key: "whistle_up", label: "Whistle up")
        #expect(rep1Consumed == true)
        if case .practicing(let rep, let target, let feedback) = session.phase {
            #expect(rep == 1)
            #expect(target == 2)
            #expect(feedback?.contains("One more time") == true)
        } else {
            Issue.record("expected rep 1 -> rep 2 state")
        }

        // Rep 2 succeeds -> completes walkthrough, binds trigger, persists habit, and releases intercept bus.
        let rep2Consumed = GestureWalkthroughEventBus.shared.intercept(modality: "sound", key: "whistle_up", label: "Whistle up")
        #expect(rep2Consumed == true)
        #expect(session.phase == .completed(realReps: 2))
        #expect(GestureWalkthroughEventBus.shared.activeHandler == nil)
        #expect(habits.isMastered("whistle_up") == true)
        #expect(habits.record(for: "whistle_up")?.completedRealWalkthrough == true)
        #expect(triggers.bindings.contains { $0.match_key == "whistle_up" && $0.operation == "coordinator.focus" && $0.enabled })

        // Reload habit store from disk to prove durability across restarts.
        let reloadedHabits = GestureHabitStore(fileURL: dir.appendingPathComponent("gesture-habits.json"))
        #expect(reloadedHabits.isMastered("whistle_up") == true)
    }

    @MainActor
    @Test func experiencedUsersCanTurnOnInOneClickAndImpulsiveSnapsNeverApprove() throws {
        let dir = try tempDir("gesture-bypass-safety")
        defer { try? FileManager.default.removeItem(at: dir) }

        let catalog = GesturePoolCatalog(xdiveDir: dir)
        let habits = GestureHabitStore(fileURL: dir.appendingPathComponent("gesture-habits.json"))
        let triggers = ProfileTriggersStore(fileURL: dir.appendingPathComponent("profile-triggers.json"))
        let lesson = SoundLesson(ask: { _ in [:] }, listen: { _, _ in {} }, mayListen: { true })

        let session = GestureWalkthroughSession(
            catalog: catalog,
            habits: habits,
            triggers: triggers,
            soundLesson: lesson,
            askService: { _ in [:] },
            listenMic: { _, _ in {} },
            initialTemplateID: "double_snap",
            isHeadlessStatic: true
        )

        let snap = try #require(session.selectedTemplate)
        #expect(snap.canApprove == false)

        // Attempting to bind approve_pending on an impulsive built-in snap is rejected safely.
        session.selectedAction = "approve_pending"
        session.turnOnWithoutPractice()
        let saved = try #require(triggers.bindings.first { $0.match_key == "double_snap" })
        #expect(saved.operation != "approve_pending")
        #expect(saved.enabled == true)
        // Turning on without practice does not fabricate false practice reps.
        #expect(habits.isMastered("double_snap") == false)
    }

    @MainActor
    @Test func gesturePoolStudioRendersCleanlyInLightAndDarkAppearances() throws {
        _ = NSApplication.shared
        let dir = try tempDir("gesture-studio-render")
        defer { try? FileManager.default.removeItem(at: dir) }

        let catalog = GesturePoolCatalog(xdiveDir: dir)
        let habits = GestureHabitStore(fileURL: dir.appendingPathComponent("gesture-habits.json"))
        let triggers = ProfileTriggersStore(fileURL: dir.appendingPathComponent("profile-triggers.json"))
        let lesson = SoundLesson(ask: { _ in [:] }, listen: { _, _ in {} }, mayListen: { true })
        let session = GestureWalkthroughSession(
            catalog: catalog,
            habits: habits,
            triggers: triggers,
            soundLesson: lesson,
            askService: { _ in [:] },
            listenMic: { _, _ in {} },
            initialTemplateID: "whistle_up",
            initialPhase: .practicing(rep: 1, target: 2, feedback: "Got it. One more time, your own way."),
            isHeadlessStatic: true
        )

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let view = GesturePoolStudioView(session: session, onClose: {})
                .environment(\.colorScheme, scheme)
                .environment(\.profileShotStatic, true)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let cg = try #require(renderer.cgImage, "failed rendering GesturePoolStudioView in \(scheme)")
            #expect(cg.width >= 1200 && cg.height >= 800)
        }
    }

    @MainActor
    @Test func brandCopyAndRegisteredSignHygieneHolds() throws {
        let dir = try tempDir("gesture-brand-hygiene")
        defer { try? FileManager.default.removeItem(at: dir) }

        let catalog = GesturePoolCatalog(xdiveDir: dir)
        // Registered ethös sign ("A light in a window") is never used for gesture reps.
        #expect(catalog.templates.allSatisfy { $0.stageScene != "window_lamp" })
        // Plain-English action copy reads cleanly without clunky wording.
        #expect(GestureActionCopy.label(for: "coordinator.focus") == "Open quick message")
        #expect(GestureActionCopy.verbPhrase(for: "coordinator.focus") == "open quick message")

        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // XdiveAppTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // app
            .appendingPathComponent("Sources/XdiveApp/GesturePoolAndWalkthrough.swift")
        let src = try String(contentsOf: sourceURL, encoding: .utf8)
        #expect(!src.contains("\"Gesture pool\""))
        #expect(!src.contains("Open the box to type in"))
    }
}
