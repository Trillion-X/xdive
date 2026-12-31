import AppKit
import Combine
import CoreGraphics
import Foundation
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveClient
import XdiveCore
@testable import XdiveApp

@Suite(.serialized) struct ScreenLookOverhaulTests {
    @MainActor
    @Test func screenLookLabelsEliminateRawMachineSlugs() {
        #expect(TriggerAction.name(of: "show_everyone") == "Open everything your AIs show")
        #expect(TriggerAction.name(of: "party_set_mode:lock") == "Let nobody else in")
        #expect(ScreenLookLabels.cleanVoiceLabel("Clive (Ming)") == "Clive")
        #expect(ScreenLookLabels.schedulePosture("dnd") == "Do Not Disturb")
        #expect(ScreenLookLabels.schedulePosture("lock") == "Locked")
        #expect(ScreenLookLabels.scheduleDays(["mon", "tue", "wed", "thu", "fri"]) == "Weekdays")
        #expect(ScreenLookLabels.scheduleDays(["mon", "tue", "wed", "thu", "fri", "sat", "sun"]) == "Every day")
        #expect(SoundFeedbackEngine.shared.chimeURI(forSavedName: "tink_clear") == "chime:gentle-bell")
        #expect(SoundFeedbackEngine.shared.chimeURI(forSavedName: "wood_knock") == "chime:wood-knock")
        #expect(SoundFeedbackEngine.shared.chimeURI(forSavedName: "drop_ping") == "chime:water-drop")
    }

    @MainActor
    @Test func createProfilePersistsNicknameAlongsideProfileName() async {
        let suite = "ai.xdive.tests.profile-nickname-create.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var value: [String: Any] = [:]
            func set(_ next: [String: Any]) { lock.lock(); value = next; lock.unlock() }
            func get() -> [String: Any] { lock.lock(); defer { lock.unlock() }; return value }
        }
        let capturedPayload = Box()
        let ctrl = ProfileSetupController(appState: state, transport: { payload in
            let op = payload["op"] as? String ?? ""
            if op == "profile_create" {
                capturedPayload.set(payload)
                return ["id": "human:jibran-test"]
            }
            if op == "profiles_list" {
                return [
                    "active_profile_id": "human:jibran-test",
                    "profiles": [
                        ["id": "human:jibran-test", "name": "Jibran", "active": true],
                    ],
                ]
            }
            return ["ok": true]
        })

        await ctrl.createProfile(name: "Jibran", nickname: "Jib")
        #expect(capturedPayload.get()["nickname"] as? String == "Jib")
        #expect(ProfileNicknameStore.nickname(for: "human:jibran-test", defaults: store) == "Jib")
    }

    @Test func historyPaginationAndSingleLineTitlePreventDumpWalls() {
        let base = Date()
        let repeatedWords = String(repeating: "word ", count: 25)
        let tasks: [TaskRecord] = (0..<60).map { idx in
            let started = base.addingTimeInterval(Double(-idx * 60))
            let ended = base.addingTimeInterval(Double(-idx * 60 + 3))
            let rawTitle = "Line one\nLine two\n\tExtra details \(idx) " + repeatedWords
            return TaskRecord(
                id: "t-\(idx)",
                title: rawTitle,
                state: "done",
                started: started,
                ended: ended,
                mode: "background"
            )
        }
        let firstPage = HistoryView.page(tasks, limit: SettingsHistoryPane.pageSize)
        #expect(firstPage.count == 25)
        let secondPage = HistoryView.page(tasks, limit: SettingsHistoryPane.pageSize * 2)
        #expect(secondPage.count == 50)

        let title = HistoryView.singleLineTitle(tasks[0].title)
        #expect(!title.contains("\n"))
        #expect(title.count <= 97)
    }

    @MainActor
    @Test func controlSocketUsesTheSameDataDirectoryAsPreferences() {
        let suite = "ai.xdive.socket.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(store: defaults)
        let key = "XDIVE_DATA_DIR"
        let previous = ProcessInfo.processInfo.environment[key]
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        let custom = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fallback = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive")
        for (value, directory) in [(custom.path, custom), ("", fallback)] {
            setenv(key, value, 1)
            #expect(state.controlSocketPath == directory.appendingPathComponent("control-\(state.controlSocketPort).sock").path)
            #expect(CapabilitiesSettingsStore.defaultFileURL.deletingLastPathComponent().path == directory.path)
        }
    }

    @MainActor
    @Test func externalDesktopChangesBroadcastOnceAndKeepOtherStoresInSync() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("capabilities-settings.json")
        let settings = CapabilitiesSettingsStore(fileURL: file)
        let other = CapabilitiesSettingsStore(fileURL: file)
        var changes: [Bool] = []
        let observer = NotificationCenter.default.publisher(for: AIDesktops.didChangeNotification)
            .sink { event in
                guard event.userInfo?["fileURL"] as? URL == file, let enabled = event.userInfo?["enabled"] as? Bool else { return }
                changes.append(enabled)
            }
        defer { observer.cancel() }
        try Data(#"{"ai_desktops_enabled":false}"#.utf8).write(to: file)
        settings.reload()
        #expect(!settings.aiDesktopsEnabled && !other.aiDesktopsEnabled)
        settings.reload()
        #expect(changes == [false])
        try Data("{".utf8).write(to: file)
        settings.reload()
        #expect(changes == [false] && !settings.aiDesktopsEnabled && !other.aiDesktopsEnabled)
        #expect(!CapabilitiesSettingsStore(fileURL: file).aiDesktopsEnabled)
        try Data(#"{"livestream_camera_quiet_mode":false}"#.utf8).write(to: file)
        settings.reload()
        #expect(settings.aiDesktopsEnabled && other.aiDesktopsEnabled)
        #expect(changes == [false, true])
    }

    @MainActor
    @Test func capabilitySavesRejectDamagedOrUnreadableFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("capabilities-settings.json")
        let settings = CapabilitiesSettingsStore(fileURL: file)
        for bytes in [Data(), Data(#"{"sibling":42,"#.utf8), Data("  ".utf8), Data("[]".utf8), Data("null".utf8), Data([0xff])] {
            try bytes.write(to: file)
            settings.setAIDesktopsEnabled(false)
            #expect(settings.problem != nil && settings.aiDesktopsEnabled)
            #expect(try Data(contentsOf: file) == bytes)
        }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: file)
        settings.setLivestreamQuietMode(false)
        #expect(settings.problem != nil && settings.livestreamCameraQuietMode)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == file.path)
        try FileManager.default.removeItem(at: file)
        settings.setAIDesktopsEnabled(false)
        #expect(settings.problem == nil && !AIDesktops.areOn(at: file))
    }

    @MainActor
    @Test func voiceSettingsAreKeptAndSpendCapsSupportMasterToggle() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-caps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let capURL = tempDir.appendingPathComponent("capabilities.json")
        let caps = CapabilitiesSettingsStore(fileURL: capURL)

        // Fresh user defaults to AI desktops ON (true) and toggles live without recompiling.
        #expect(caps.aiDesktopsEnabled == true)
        #expect(AIDesktops.areOn(at: capURL) == true)
        caps.setAIDesktopsEnabled(false)
        #expect(CapabilitiesSettingsStore(fileURL: capURL).aiDesktopsEnabled == false)
        #expect(AIDesktops.areOn(at: capURL) == false)
        caps.setAIDesktopsEnabled(true)
        #expect(CapabilitiesSettingsStore(fileURL: capURL).aiDesktopsEnabled == true)
        #expect(AIDesktops.areOn(at: capURL) == true)

        caps.setLivestreamQuietMode(false)
        #expect(CapabilitiesSettingsStore(fileURL: capURL).livestreamCameraQuietMode == false)

        // What the service keeps in the same file stays, so a no there never turns into a yes.
        try Data(#"{"coordinator_voice_engine_id": "kokoro", "long_horizon_fts5_enabled": false}"#.utf8).write(to: capURL)
        CapabilitiesSettingsStore(fileURL: capURL).setLivestreamQuietMode(false)
        let kept = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: capURL)) as? [String: Any])
        #expect(kept["coordinator_voice_engine_id"] as? String == "kokoro")
        #expect(kept["long_horizon_fts5_enabled"] as? Bool == false)
        #expect(kept["livestream_camera_quiet_mode"] as? Bool == false)

        // Single-key patching: stale in-memory store toggling ai_desktops_enabled must NOT clobber
        // externally modified livestream_camera_quiet_mode or sibling keys, and reload() reflects disk.
        let staleStore = CapabilitiesSettingsStore(fileURL: capURL)
        try Data(#"{"coordinator_voice_engine_id": "kokoro", "livestream_camera_quiet_mode": true, "ai_desktops_enabled": true}"#.utf8).write(to: capURL)
        staleStore.setAIDesktopsEnabled(false)
        let afterPatch = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: capURL)) as? [String: Any])
        #expect(afterPatch["livestream_camera_quiet_mode"] as? Bool == true, "must not clobber externally updated sibling key")
        #expect(afterPatch["coordinator_voice_engine_id"] as? String == "kokoro")
        #expect(afterPatch["ai_desktops_enabled"] as? Bool == false)
        staleStore.reload()
        #expect(staleStore.livestreamCameraQuietMode == true)
        #expect(staleStore.aiDesktopsEnabled == false)

        // Live toggle on SurfaceViewerWindowController + StepBack updates without restarting.
        let suite = "ai.xdive.live-toggle.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        defer { ud.removePersistentDomain(forName: suite) }
        let appState = AppState(store: ud)
        appState.overlay.opensWindows = false
        let mac = PretendMac()
        let desktops = AIDesktops.pretend(mac)
        let hub = ActorSurfaceStreamHub(desktops: desktops, captureBackend: mac)
        let viewerWindow = SurfaceViewerWindowController(state: appState, surfaceHub: hub)
        viewerWindow.syncAIDesktopsEnabled(true)
        let deskID = desktops.open(name: "Nova", ownerID: "present:nova")
        #expect(desktops[deskID] != nil)
        viewerWindow.syncAIDesktopsEnabled(false)
        #expect(!viewerWindow.controller.canOpenDesktops)
        #expect(desktops.all.isEmpty, "turning AI desktops OFF live tears down open desktops")
        viewerWindow.syncAIDesktopsEnabled(true)
        #expect(viewerWindow.controller.canOpenDesktops)
        let handOver = HandOver(viewer: viewerWindow.controller, places: mac, shelf: false)
        let stepBack = StepBack(window: nil, desktops: viewerWindow.controller, overlay: appState.overlay, handOver: nil)
        #expect(stepBack.handOver == nil)
        stepBack.setHandOver(handOver)
        #expect(stepBack.handOver != nil)
        handOver.stop()
        stepBack.setHandOver(nil)
        #expect(stepBack.handOver == nil && !handOver.isRunning)

        // The service reads this file, and starts from the same rules.
        let gateURL = tempDir.appendingPathComponent("gate.json")
        let gate = ToolRulesStore(fileURL: gateURL)
        let service = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../crates/xdive-service/read-data/action-rules.json")
        struct ServiceRules: Decodable { let starter: ToolRulesDocument }
        #expect(try JSONDecoder().decode(ServiceRules.self, from: Data(contentsOf: service)).starter.rules == gate.rules)
        gate.setDecision(ruleID: "gate-payments", decision: ToolGateRuleItem.decisionOff)
        #expect(ToolRulesStore(fileURL: gateURL).rules.first?.decision == "off")

        // Older versions also saved rules nothing could enforce.
        try Data(#"{"rules": [{"id": "gate-shell", "actor_scope": "*", "tool_id": "shell_exec", "label": "Run shell commands", "decision": "ask"}], "spend_caps": {"enabled": true}}"#.utf8)
            .write(to: gateURL)
        #expect(ToolRulesStore(fileURL: gateURL).rules.isEmpty)
    }

    @MainActor
    @Test func switchingLiveOffPausesListeningAllDayAndNeverChangesHowTheyTalk() throws {
        let suite = "ai.xdive.tests.live-toggle.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        state.talkModes = [
            TalkMode(
                id: "always-listening",
                name: "Always listening, sends when you pause",
                starts: [.connected, .keyDown, .woke],
                stops: [.keyDown],
                end_on_silence_ms: 800,
                keeps_listening: true,
                default: true
            ),
            TalkMode(id: "hold", name: "Hold to talk", starts: [.keyDown], stops: [.keyUp]),
        ]
        state.companion.talkMode = "always-listening"
        #expect(state.handsFree == true)
        #expect(state.live == false)

        // Switched off, nothing listens any more. How they talk is their own setting, so the next press listens all day again.
        state.setLive(false)
        #expect(state.live == false)
        #expect(state.handsFree && state.listeningOff)
    }

    @MainActor
    @Test func partyModesUsePlainEnglishLabelsAndHoverCardBridgeKeepsCardOpenAndRejectsBlackFrames() async throws {
        let modes = PartyModeDescriptor.defaultModes
        #expect(modes.first(where: { $0.id == "open" })?.plainLabel == "Open")
        #expect(modes.first(where: { $0.id == "knock" })?.plainLabel == "Ask first")
        #expect(modes.first(where: { $0.id == "lock" })?.plainLabel == "Locked")

        // Hover card bridge: pointer entering card cancels dismiss grace timer.
        let controller = ActorHoverGlanceController(hoverDelayMs: 0, dismissGraceMs: 40, captureSnapshot: { _, _ in nil })
        let actor = ActorSeen(id: "present:test", name: "Ada", voice: nil, working_on: "Reviewing", speaking: false, provider: "claude", on_call: true)
        controller.beginHover(actor: actor, anchorRect: CGRect(x: 400, y: 300, width: 80, height: 28), openPanelWindow: false)
        try await Task.sleep(for: .milliseconds(20))
        #expect(controller.isPresented == true)

        controller.endHover(actorID: actor.id)
        controller.cardHoverChanged(true)
        try await Task.sleep(for: .milliseconds(80))
        #expect(controller.isPresented == true, "Hover card must remain open while pointer is inside the card")

        controller.cardHoverChanged(false)
        for _ in 0..<200 where controller.isPresented { try await Task.sleep(for: .milliseconds(20)) }
        #expect(controller.isPresented == false)

        // Pure black frame (e.g. stale ChatGPT Dot window) is rejected cleanly.
        let blackCtx = try #require(CGContext(
            data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        blackCtx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        blackCtx.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        let blackImg = try #require(blackCtx.makeImage())
        #expect(ActorSurfaceGlanceCapturer.isMostlyBlankOrBlack(blackImg) == true)
    }

    @MainActor
    @Test func screenLookPrimitivesAndAllUpdatedViewsRenderCleanlyInDarkAndLight() throws {
        _ = NSApplication.shared
        let suite = "ai.xdive.tests.screen-look-render.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        state.keyIsSaved = { _ in false }
        state.status = .connected
        state.actors = [
            ActorSeen(id: "present:1", name: "Builder", voice: "af_heart", working_on: "Shipping", speaking: false, provider: "claude", on_call: true),
        ]

        #expect(ScreenLookMetrics.cornerRadius == 10)

        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let sample = VStack(spacing: 12) {
                ScreenLookSearchField(prompt: "Search settings", text: .constant(""), isStatic: true)
                ScreenLookSliderRow(value: .constant(0.5), minLabel: "Slow", maxLabel: "Fast", accessibilityLabel: "Speech rate")
                ScreenLookDropdown(
                    selection: .constant("cascaded_duplex"),
                    simpleOptions: [("auto", "Automatic"), ("cascaded_duplex", "Cascaded duplex")],
                    accessibilityLabel: "Voice transport"
                )
                MembershipCardSheet(model: HoloMembershipCardModel.previewSample(), isStatic: true)
            }
            .padding(16)
            .frame(width: 560)
            .environment(\.colorScheme, scheme)
            .environment(\.profileShotStatic, true)
            .environment(\.livingAvatarStatic, true)

            let renderer = ImageRenderer(content: sample)
            renderer.scale = 1
            let cg = try #require(renderer.cgImage, "ScreenLook sample failed to render in \(scheme)")
            #expect(cg.width >= 500 && cg.height >= 400)
        }
    }
}
