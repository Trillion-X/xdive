import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

@Suite(.serialized) struct ScreenLookOverhaulTests {
    @MainActor
    @Test func speechRecognitionHidesPhantomCloudWithoutKeyAndVoiceTooltipReflectsCascadedDuplex() {
        let localOnly = SpeechRecognitionSection.recognitionOptions(
            cloudConfigured: false,
            readyModels: [LocalSpeechModel.all[0]],
            selectedModelID: LocalSpeechModel.all[0].id
        )
        #expect(!localOnly.contains { $0.label == "Cloud" })
        #expect(localOnly.contains { $0.label.contains("(on this computer)") })
        #expect(!localOnly.contains { $0.label.contains("on this Mac") })

        let withCloud = SpeechRecognitionSection.recognitionOptions(
            cloudConfigured: true,
            readyModels: [LocalSpeechModel.all[0]],
            selectedModelID: ""
        )
        #expect(withCloud.contains { $0.label == "Cloud" })

        let help = SettingsHelpCatalog.voiceLocal
        #expect(help.title == "Voice stays on this computer")
        let summary = help.summary ?? ""
        #expect(!summary.contains("Live streaming stays off"))
        #expect(summary.contains("cascaded_duplex"))
    }

    @Test func screenLookLabelsEliminateRawMachineSlugs() {
        #expect(ScreenLookLabels.triggerOperation("show_everyone") == "Open all actor surfaces")
        #expect(ScreenLookLabels.triggerOperation("party_set_mode:lock") == "Lock screen access")
        #expect(ScreenLookLabels.schedulePosture("dnd") == "Do Not Disturb")
        #expect(ScreenLookLabels.schedulePosture("lock") == "Locked")
        #expect(ScreenLookLabels.scheduleDays(["mon", "tue", "wed", "thu", "fri"]) == "Weekdays")
        #expect(ScreenLookLabels.scheduleDays(["mon", "tue", "wed", "thu", "fri", "sat", "sun"]) == "Every day")
        #expect(ScreenLookLabels.cleanVoiceLabel("Clive (Ming)") == "Clive")
        #expect(ChimeAudioCatalog.canonicalPresetID(for: "tink_clear") == "chime:gentle-bell")
        #expect(ChimeAudioCatalog.canonicalPresetID(for: "wood_knock") == "chime:wood-knock")
        #expect(ChimeAudioCatalog.canonicalPresetID(for: "drop_ping") == "chime:water-drop")
    }

    @Test func chimeCatalogLoadsRealPresetsAndSynthesizesValidWAVPreview() {
        let presets = ChimeAudioCatalog.loadPresets()
        #expect(presets.count >= 4)
        let canonical = ChimeAudioCatalog.canonicalPresetID(for: "glass_soft")
        #expect(canonical == "chime:soft-marimba")

        let wav = ChimeAudioPreviewPlayer.synthesizeWAV(notes: presets[0].notes)
        #expect(wav.count > 44)
        #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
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
    @Test func voiceAndMemorySettingsAreKeptAndSpendCapsSupportMasterToggle() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-caps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let capURL = tempDir.appendingPathComponent("capabilities.json")
        let caps = CapabilitiesSettingsStore(fileURL: capURL)

        // Changing another setting must not start remembering quiet turns.
        #expect(caps.rememberQuietTurns == false)
        caps.setLivestreamQuietMode(false)
        caps.setLongHorizonFTS5(false)
        let reloadedCaps = CapabilitiesSettingsStore(fileURL: capURL)
        #expect(reloadedCaps.livestreamCameraQuietMode == false)
        #expect(reloadedCaps.longHorizonFTS5Enabled == false)

        // The service writes only the settings it was sent.
        try Data(#"{"remember_quiet_turns": true, "livestream_camera_quiet_mode": false}"#.utf8).write(to: capURL)
        let partly = CapabilitiesSettingsStore(fileURL: capURL)
        #expect(partly.rememberQuietTurns == true)
        #expect(partly.livestreamCameraQuietMode == false)
        #expect(partly.longHorizonFTS5Enabled == true)

        // What the service keeps in the same file stays.
        try Data(#"{"coordinator_voice_engine_id": "kokoro"}"#.utf8).write(to: capURL)
        CapabilitiesSettingsStore(fileURL: capURL).setLivestreamQuietMode(false)
        let kept = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: capURL)) as? [String: Any])
        #expect(kept["coordinator_voice_engine_id"] as? String == "kokoro")
        #expect(kept["livestream_camera_quiet_mode"] as? Bool == false)

        // The service reads this file, and starts from the same rules.
        let gateURL = tempDir.appendingPathComponent("gate.json")
        let gate = ToolRulesStore(fileURL: gateURL)
        let service = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../crates/xdive-daemon/read-data/action-rules.json")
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
    @Test func setLiveFalseTurnsOffHandsFreeSoLiveButtonNeverGetsStuck() throws {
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

        // Clicking Live while handsFree == true and live == false MUST toggle off cleanly (never no-op!).
        state.setLive(false)
        #expect(state.live == false)
        #expect(state.handsFree == false)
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
                ScreenLookSliderRow(title: "Speech rate", value: .constant(0.5), minLabel: "Slow", maxLabel: "Fast")
                ScreenLookDropdown(
                    selection: .constant("cascaded_duplex"),
                    simpleOptions: [("auto", "Automatic"), ("cascaded_duplex", "Cascaded duplex")],
                    accessibilityLabel: "Voice transport"
                )
                LayersStackMiniPreview(
                    layers: SpaceLayersController.previewSample().layers,
                    activeLayerID: "layer:me",
                    soloLayerID: nil,
                    onSelectLayer: { _ in }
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
