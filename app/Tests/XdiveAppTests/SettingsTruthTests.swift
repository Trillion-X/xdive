import Foundation
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

@MainActor
@Suite(.serialized) struct SettingsTruthTests {
    private func makeTestState() -> AppState {
        let suite = "ai.xdive.tests.truth.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        KeychainStore.service = suite
        let state = AppState(store: defaults)
        state.keyIsSaved = { _ in false }
        return state
    }

    // MARK: - Offline/uninitialized profile summary NEVER fabricates active: true or customGestures count: 5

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

    // MARK: - Uninstalled protocol harnesses are NOT marked "Ready"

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
            defaultSocketEnv: nil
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
            connectHint: "Install it",
            defaultSocketEnv: nil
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

    @Test func renamedSettingsKeepTheirAddressAndOldSearchTerms() {
        typealias Pane = SettingsView.Pane
        let expectedAddresses: [Pane: String] = [
            .general: "screen:xdive/pane-general",
            .screen: "screen:xdive/pane-on-your-screen",
            .sharing: "screen:xdive/pane-sharing",
            .history: "screen:xdive/pane-history",
            .profiles: "screen:xdive/pane-profiles",
            .voice: "screen:xdive/pane-voice",
            .harnesses: "screen:xdive/pane-harnesses",
            .models: "screen:xdive/pane-models",
            .safety: "screen:xdive/pane-safety",
            .shortcuts: "screen:xdive/pane-shortcuts",
            .privacy: "screen:xdive/pane-privacy",
            .about: "screen:xdive/pane-about",
        ]
        #expect(Set(expectedAddresses.keys) == Set(Pane.allCases))
        for (pane, address) in expectedAddresses {
            #expect(pane.address == address, "\(pane.rawValue)")
        }
        let aliases: [Pane: [String]] = [
            .general: ["General", "Keep mouse", "In the background", "Cool Flat Animals", "Vibrant Critters"],
            .screen: ["On your screen"],
            .safety: ["Allow Drive mode", "Pointer tolerance", "Auto-approve & tool rules"],
            .sharing: ["Sharing", "Screen", "Display"],
            .profiles: ["Profiles", "Lock party & mute chimes", "Dismiss pending", "Reticle", "Dock popover to menu bar", "Not enrolled"],
            .harnesses: ["Harnesses", "Custom A2A Peer", "HarnessRouter (UHP)", "Your AI apps"],
            .models: ["Who answers", "Models"],
            .voice: ["Agent names", "Favorite call-names", "Voice & Ears Stack", "Audio format: Live mic stream", "How xdive hears you"],
            .privacy: ["Privacy", "System & App Protection Override"], .about: ["model-agnostic"]
        ]
        for (pane, terms) in aliases {
            for term in terms { #expect(Pane.matching(term).contains(pane)) }
        }
        var trigger = ProfileTriggerBinding(id: "starter-undock", label: "Float popover", match_key: "undock", operation: "undock")
        #expect(trigger.displayLabel == "Keep xdive on the screen")
        #expect(TriggerAction.name(of: "dismiss_pending") == "Say no to a question")
        let quiet = ProfileTriggerBinding(id: "starter-quiet-mode", label: "Lock party & mute chimes", match_key: "quiet mode", operation: "party_set_mode:lock")
        #expect(quiet.displayLabel == "Let nobody else in")
        trigger.label = "My shortcut"
        #expect(trigger.displayLabel == trigger.label)
    }

    // MARK: - Open at login

    @Test func openAtLoginIsOneSwitchAndSaysWhenMacOSWantsAWord() throws {
        final class FakeLoginService: LoginItemService {
            var state: LoginItemState = .off
            var calls: [String] = []
            func register() throws { calls.append("register"); state = .on }
            func unregister() throws { calls.append("unregister"); state = .off }
        }
        let suite = "ai.xdive.tests.login.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let service = FakeLoginService()
        let state = AppState(store: store, loginItem: LaunchAtLogin(service: service))
        #expect(!state.launchAtLoginEnabled)
        #expect(state.setLaunchAtLogin(true))
        #expect(state.loginItem.isOn && state.launchAtLoginEnabled)
        service.state = .needsApproval
        state.refreshLaunchAtLogin()
        #expect(state.launchAtLoginEnabled)
        #expect(state.launchAtLoginNote?.contains("Login Items") == true)
        #expect(state.setLaunchAtLogin(false))
        #expect(!state.launchAtLoginEnabled)
        #expect(service.calls == ["register", "unregister"])
    }

    // MARK: - MultimodalGazeGesturesStore persists toggles & custom N-blink detectors + preserves all skins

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

    @Test func settingsWindowStaysWholeOnSmallScreens() {
        let laptop1280 = NSRect(x: 0, y: 0, width: 1280, height: 775)
        let savedOldAtRight1280 = NSRect(x: 600, y: 80, width: 820, height: 600)
        let fit1280 = AppWindows.fittedSettingsFrame(savedOldAtRight1280, visible: laptop1280)
        #expect(fit1280.width == 820)
        #expect(fit1280.height == 600)
        #expect(fit1280.minX == 460)
        #expect(fit1280.maxX == laptop1280.maxX)

        let laptop1440 = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let savedNarrowAtRight1440 = NSRect(x: 780, y: 120, width: 740, height: 520)
        let fit1440 = AppWindows.fittedSettingsFrame(savedNarrowAtRight1440, visible: laptop1440)
        #expect(fit1440.width == SettingsMetrics.windowMinWidth)
        #expect(fit1440.minX == 1440 - SettingsMetrics.windowMinWidth)
        #expect(fit1440.maxX == laptop1440.maxX)
        #expect(fit1440.maxY <= laptop1440.maxY)

        let defaultWindow = NSRect(x: 100, y: 100, width: SettingsMetrics.windowWidth, height: SettingsMetrics.windowHeight)
        #expect(AppWindows.fittedSettingsFrame(defaultWindow, visible: laptop1440) == defaultWindow)
        #expect(SettingsMetrics.windowWidth == 884)
        #expect(SettingsMetrics.windowMinWidth == 814)
    }
}
