import Foundation
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

@MainActor
@Suite(.serialized) struct OnboardingAndSettingsTruthTests {
    private func makeTestState() -> AppState {
        let suite = "ai.xdive.tests.truth.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        KeychainStore.service = suite
        let state = AppState(store: defaults)
        state.keyIsSaved = { _ in false }
        return state
    }

    // MARK: - 1. Default onboarding presentation mode is full multi-step wizard (not forced .express)

    @Test func defaultOnboardingPresentationModeIsFullWizard() {
        let state = makeTestState()
        #expect(OnboardingView.defaultPresentationMode == .customizeWizard)

        let viewDefault = OnboardingView(state: state)
        #expect(viewDefault.presentationMode == .customizeWizard)

        let viewWithFlow = OnboardingView(state: state, flow: OnboardingFlow())
        #expect(viewWithFlow.presentationMode == .customizeWizard)

        let viewExpress = OnboardingView(state: state, presentationMode: .express)
        #expect(viewExpress.presentationMode == .express)
    }

    @Test func expressApplyDoesNotCompleteOnFailureOrMissingPermissions() {
        let failedOutcome = ExpressOnboardingEngine.ApplyOutcome(
            ok: false,
            connectedHarnessIDs: [],
            usedDaemonCLI: false,
            note: "No harness configs modified"
        )
        #expect(OnboardingView.shouldCompleteExpressApply(outcome: failedOutcome, permissionsGranted: true) == false)
        let failedNote = OnboardingView.expressApplyStatusNote(outcome: failedOutcome, permissionsGranted: true)
        #expect(failedNote.failed == true)
        #expect(failedNote.note == "No harness configs modified")

        let okOutcome = ExpressOnboardingEngine.ApplyOutcome(
            ok: true,
            connectedHarnessIDs: ["claude-code"],
            usedDaemonCLI: true,
            note: "Connected via xdive-daemon bootstrap"
        )
        #expect(OnboardingView.shouldCompleteExpressApply(outcome: okOutcome, permissionsGranted: false) == false)
        #expect(OnboardingView.shouldCompleteExpressApply(outcome: okOutcome, unifyError: "Rollback triggered", permissionsGranted: true) == false)
        #expect(OnboardingView.shouldCompleteExpressApply(outcome: okOutcome, permissionsGranted: true) == true)
    }

    @Test func readyAiChipIsFalseWhenZeroAppsConnected() {
        let none = OnboardingView.aiReadyChip(connectedCount: 0)
        #expect(none.ready == false)
        #expect(none.text == "No AI app connected")

        let one = OnboardingView.aiReadyChip(connectedCount: 1)
        #expect(one.ready == true)
        #expect(one.text == "1 AI app ready")

        let two = OnboardingView.aiReadyChip(connectedCount: 2)
        #expect(two.ready == true)
        #expect(two.text == "2 AI apps ready")
    }

    @Test func isAppConnectedDoesNotFakeLocalOrProviderMatch() {
        let state = makeTestState()
        state.provider = "Local"
        let view = OnboardingView(state: state, flow: OnboardingFlow())
        let fakeLocalApp = OnboardingView.ConnectableApp(
            id: "nonexistent-local-harness-\(UUID().uuidString)",
            harnessID: "nonexistent-local-harness-\(UUID().uuidString)",
            logoKey: "ollama",
            name: "Fake Ollama",
            cli: nil,
            isLocalRuntime: true
        )
        #expect(view.isAppConnected(fakeLocalApp) == false)
    }

    // MARK: - 2. Offline/uninitialized profile summary NEVER fabricates active: true or customGestures count: 5

    @Test func offlineProfileSummaryIsHonestAndNeverFabricatesReadyState() async {
        let state = makeTestState()
        let settings = SettingsView(state: state, initialPane: .profiles)
        let summary = settings.sidebarProfileSummary
        #expect(summary.active == false)
        #expect(summary.voiceSamplesCount == 0)
        #expect(summary.faceSamplesCount == 0)
        #expect(summary.voiceSignature.completed == false)
        #expect(summary.faceRecognition.completed == false)
        #expect(summary.customGestures.completed == false)
        #expect(summary.customGestures.count == 0)
        #expect(summary.gestures.isEmpty)
        #expect(summary.voiceBands.isEmpty)

        // ProfileSetupController offline fallback must also never fabricate active: true or count: 5
        struct OfflineError: Error {}
        let controller = ProfileSetupController(
            appState: state,
            transport: { _ in throw OfflineError() }
        )
        await controller.refresh()
        let fallback = controller.activeProfile
        #expect(fallback != nil)
        #expect(fallback?.active == false)
        #expect(fallback?.voiceSamplesCount == 0)
        #expect(fallback?.faceSamplesCount == 0)
        #expect(fallback?.voiceSignature.completed == false)
        #expect(fallback?.faceRecognition.completed == false)
        #expect(fallback?.customGestures.completed == false)
        #expect(fallback?.customGestures.count == 0)
        #expect(fallback?.gestures.isEmpty == true)
    }

    // MARK: - 3. Uninstalled protocol harnesses are NOT marked "Ready"

    @Test func uninstalledProtocolHarnessIsNotMarkedReady() {
        let protoDef = HarnessDefinition(
            id: "acp-generic",
            name: "ACP Protocol",
            provider: nil,
            category: "protocol",
            binaries: [],
            appBundles: [],
            protocols: ["acp"],
            statusArgs: [],
            connectHint: "Connect via ACP",
            defaultSocketEnv: nil,
            accountCheck: nil
        )
        let uninstalledProto = HarnessStatus(definition: protoDef, installed: false, connectMode: "protocol", socketConfigured: false)
        let protoStatus = SettingsView.harnessDisplayStatus(for: uninstalledProto)
        #expect(protoStatus.label != "Ready")
        #expect(protoStatus.label == "Available")
        #expect(protoStatus.isPositive == false)

        let cliDef = HarnessDefinition(
            id: "some-cli",
            name: "Some CLI",
            provider: nil,
            category: "cli",
            binaries: ["some-cli"],
            appBundles: [],
            protocols: ["mcp"],
            statusArgs: [],
            connectHint: "Install CLI",
            defaultSocketEnv: nil,
            accountCheck: nil
        )
        let uninstalledCLI = HarnessStatus(definition: cliDef, installed: false, connectMode: "mcp", socketConfigured: false)
        let cliStatus = SettingsView.harnessDisplayStatus(for: uninstalledCLI)
        #expect(cliStatus.label == "Not installed")
        #expect(cliStatus.isPositive == false)

        let installedCLI = HarnessStatus(definition: cliDef, installed: true, connectMode: "mcp", socketConfigured: false)
        let installedStatus = SettingsView.harnessDisplayStatus(for: installedCLI)
        #expect(installedStatus.label == "Installed")
        #expect(installedStatus.isPositive == true)

        let connectedCLI = HarnessStatus(definition: cliDef, installed: true, connectMode: "mcp", socketConfigured: true)
        let connectedStatus = SettingsView.harnessDisplayStatus(for: connectedCLI)
        #expect(connectedStatus.label == "Connected")
        #expect(connectedStatus.isPositive == true)
    }

    @Test func audioFormatLabelIsDynamicAndNotHardcodedStaticString() {
        let state = makeTestState()
        state.voiceOn = false
        state.companion.microphoneUID = nil
        let idleLabel = SettingsView.audioFormatLabel(for: state)
        #expect(idleLabel == "Live mic stream")
        #expect(idleLabel != "24 kHz mono · 40 ms")

        state.voiceOn = true
        let liveLabel = SettingsView.audioFormatLabel(for: state)
        #expect(liveLabel.contains("Live mic stream"))
        #expect(liveLabel != "24 kHz mono · 40 ms")
    }

    // MARK: - 4. MultimodalGazeGesturesStore persists toggles & custom N-blink detectors + preserves all skins

    @Test func multimodalGazeGesturesPersistenceRoundTripsAndShowsAllSkins() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdive-gaze-persist-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let gesturesURL = tempDir.appendingPathComponent("gaze-gestures.json")
        let cursorURL = tempDir.appendingPathComponent("gaze-cursor.json")
        let cameraURL = tempDir.appendingPathComponent("camera-bus.json")
        let gazeState = GazeCursorState()
        gazeState.lastCalibrationReceipt = nil // simulate uncalibrated hardware

        // First session: toggle a baseline detector off and add a custom 5-blink detector
        let store1 = MultimodalGazeGesturesStore(
            gazeState: gazeState,
            gesturesFileURL: gesturesURL,
            gazeCursorFileURL: cursorURL,
            cameraBusFileURL: cameraURL
        )
        let baselineID = try #require(store1.detectors.first?.id)
        let initialEnabled = store1.detectors.first!.enabled
        store1.toggleDetector(id: baselineID, enabled: !initialEnabled)
        store1.customBlinkCount = 5
        store1.customBlinkAction = "decision.confirm"
        store1.addCustomNBlinkDetector()

        #expect(FileManager.default.fileExists(atPath: gesturesURL.path))

        // Verify uncalibrated hardware is NOT falsely marked calibrated on disk
        let savedData = try Data(contentsOf: gesturesURL)
        let savedDoc = try JSONDecoder().decode(GazeGesturesPersistenceDocument.self, from: savedData)
        #expect(savedDoc.calibrated == false)

        // Second session (simulated restart): reload from same temp file
        let gazeState2 = GazeCursorState()
        gazeState2.lastCalibrationReceipt = nil
        let store2 = MultimodalGazeGesturesStore(
            gazeState: gazeState2,
            gesturesFileURL: gesturesURL,
            gazeCursorFileURL: cursorURL,
            cameraBusFileURL: cameraURL
        )
        let reloadedBaseline = try #require(store2.detectors.first(where: { $0.id == baselineID }))
        #expect(reloadedBaseline.enabled == !initialEnabled)

        let reloadedCustom = try #require(store2.detectors.first(where: { $0.id == "blink_5x" }))
        #expect(reloadedCustom.blinkCount == 5)
        #expect(reloadedCustom.action == "decision.confirm")
        #expect(reloadedCustom.enabled == true)
        #expect(gazeState2.lastCalibrationReceipt == nil)

        // Verify cursorSkinOptions does NOT truncate with prefix(3)
        let fiveSkins = (1...5).map { idx in
            GazeCursorSkinOption(id: "skin_\(idx)", label: "Skin \(idx)")
        }
        let allOptions = MultimodalGazeGesturesSection.allCursorSkinOptions(from: fiveSkins)
        #expect(allOptions.count == 5)
    }
}
