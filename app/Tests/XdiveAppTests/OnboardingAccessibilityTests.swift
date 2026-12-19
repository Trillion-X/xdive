import AppKit
import XdiveClient
import XdiveCore
import SwiftUI
import Testing
@testable import XdiveApp

// MARK: - Contrast (WCAG 2.1 AA)

@Test func onboardingTextMeetsAAContrastInLightAndDark() {
    #expect(abs(OB.contrast(0x000000, 0xFFFFFF) - 21) < 0.01)
    for p in OB.textPairs {
        let light = OB.contrast(p.text.light, p.on.light)
        let dark = OB.contrast(p.text.dark, p.on.dark)
        #expect(light >= 4.5, "\(p.name), light: \(light)")
        #expect(dark >= 4.5, "\(p.name), dark: \(dark)")
    }
}

@Test func heroTextAndControlsStandOut() {
    // The welcome's words sit on the sky; every stop of it passes AA.
    for stop in OB.skyLight { #expect(OB.contrast(OB.heroInkHex.light, stop) >= 4.5) }
    for stop in OB.skyDark { #expect(OB.contrast(OB.heroInkHex.dark, stop) >= 4.5) }
    // Buttons and selected borders against the page: 3:1 for non-text (WCAG 1.4.11).
    #expect(OB.contrast(OB.actionHex.light, OB.surfaceHex.light) >= 3)
    #expect(OB.contrast(OB.actionHex.dark, OB.surfaceHex.dark) >= 3)
    #expect(OB.contrast(OB.okHex.light, OB.cardHex.light) >= 3)
    #expect(OB.contrast(OB.okHex.dark, OB.cardHex.dark) >= 3)
}

// MARK: - VoiceOver labels on every screen
//
// SwiftUI builds its AppKit accessibility tree only for a connected
// accessibility client, so a test process sees an empty tree. Instead every
// onboarding control sets its label and hint through `obControl` (and every
// heading or status through `obLabel`), which records what it set while the
// real view body runs. Each screen is rendered once and the record checked.

@MainActor
func onboardingState() -> AppState {
    KeychainStore.service = "ai.xdive.onboarding-tests"  // never the real keys
    let suite = "ai.xdive.app.onboarding-tests"
    let store = UserDefaults(suiteName: suite)!  // never the real settings
    store.removePersistentDomain(forName: suite)
    let s = AppState(store: store)
    s.keyIsSaved = { _ in false }
    s.chatgptSignIn = .chatgpt  // no `codex` process in tests
    s.agentAccounts = [.codex: .signedIn, .claude: .missing, .antigravity: .missing]  // no CLI runs in tests
    s.speechModel = ""
    s.provider = "OpenAI"
    s.model = "gpt-6-luna"
    s.captureMode = .screen
    s.voiceOn = true
    s.consent = Disclosure.Consent(accepted: Set(s.recipients(includeLive: false)))
    return s
}

/// Renders one screen and returns what it gave VoiceOver. Yields the main
/// actor first, so tests in other suites waiting on the main queue keep running.
@MainActor
func spoken(_ step: OnboardingStep, _ state: AppState) async -> [OBAccessibilityLog.Entry] {
    try? await Task.sleep(nanoseconds: 2_000_000)
    _ = NSApplication.shared
    OBAccessibilityLog.entries = []
    OBAccessibilityLog.recording = true
    defer { OBAccessibilityLog.recording = false }
    var install = SpeechInstall()  // no brain is asked in tests
    for m in LocalSpeechModel.all { install.status(line: "\(m.id) missing") }
    let r = ImageRenderer(content: OnboardingView(state: state, flow: .walked(to: step), previewGrants: [true, false, false],
                                                  speechPreview: install)
        .environment(\.onboardingStatic, true))
    r.scale = 0.25  // only the view bodies matter here, not the pixels
    let image = r.cgImage
    #expect(image != nil, "\(step.name): did not render")
    return OBAccessibilityLog.entries
}

/// What each screen must give VoiceOver, controls and text.
let expectedLabels: [OnboardingStep: [String]] = [
    .welcome: ["Step 1 of 5: Welcome", "Meet xdive", "Lightspeed comparison", "Continue"],
    .agent: ["Step 2 of 5: Agent", "Connect any AI", "Copy invite link", "Connect all", "Use your own API key instead", "Back", "Continue"],
    .share: ["Step 2 of 5: Agent, what is sent", "What is sent, and to whom", "xdive sends your screen",
             "Share: Whole screen", "Share: Private mode: one app", "Back", "I understand"],
    .permissions: ["Step 3 of 5: Permissions", "Let xdive see, hear and act", "Accessibility: ", "Screen Recording: ",
                   "Microphone: ", "Back", "Continue"],
    .voice: ["Step 4 of 5: Voice", "Talk to it", "Hold Control and Option to talk, in any app", "Speech to text",
             "On this Mac", "Cloud", "Replies", "Speak replies", "Text only",
             "Reply voice: On this Mac", "Reply voice: OpenAI", "Play a test reply", "Back", "Continue"],
    .personalize: ["Step 5 of 5: Personalize", "Personalize xdive", "First name", "Last name",
                   "Voice:", "Face:", "Silent speech:", "Custom gestures:", "Back", "Continue"],
    .practice: ["All five steps done", "You're ready.", "Press Escape twice anytime to stop", "Back", "Done"],
]

@MainActor
@Test func everyOnboardingScreenGivesVoiceOverLabelsAndHints() async {
    let state = onboardingState()
    for step in OnboardingStep.allCases {
        let entries = await spoken(step, state)
        let labels = entries.map(\.label)
        #expect(entries.contains { $0.control }, "\(step.name): no controls")
        for want in expectedLabels[step] ?? [] {
            #expect(labels.contains { $0.contains(want) }, "\(step.name): nothing labelled \"\(want)\"")
        }
        for e in entries {
            #expect(!e.label.isEmpty, "\(step.name): an element with no label")
            if e.control { #expect(!(e.hint ?? "").isEmpty, "\(step.name): \"\(e.label)\" has no hint") }
        }
    }
}

@MainActor
@Test func skipIsNeverOfferedOnAnyOnboardingStep() async {
    let state = onboardingState()
    for step in OnboardingStep.allCases {
        let offersSkip = await spoken(step, state).contains { $0.control && $0.label == "Skip" }
        #expect(!offersSkip, "\(step.name) must never offer Skip")
        #expect(!OnboardingFlow.walked(to: step).canSkip, "\(step.name)")
    }
}

@MainActor
@Test func theDisclosureShownIsTheDisclosureTextWordForWord() async {
    let state = onboardingState()
    let entries = await spoken(.share, state)
    #expect(entries.contains { $0.label == state.disclosureText })
}

@MainActor
@Test func theAgentPagePrioritizesUniversalConnectAndMultiConnectOverApiKeys() async throws {
    let state = onboardingState()
    var labels = await spoken(.agent, state).map(\.label)
    #expect(labels.contains("Connect any AI"))
    #expect(labels.contains("Copy invite link"))
    #expect(labels.contains("Connect all"))
    #expect(labels.contains("Use your own API key instead"))
    // Stripped legacy Freefall clutter must never reappear on Connect any AI.
    for forbidden in ["Pick your agent", "Add Anthropic key", "Add Gemini key", "Signed in on this Mac",
                      "Check again", "Configure manually", "Just looking? Use the Demo model",
                      "See it work first", "Skip", "Lightspeed"] {
        #expect(!labels.contains { $0.contains(forbidden) }, "Unexpected legacy clutter on agent step: \(forbidden)")
    }
    // API key wall stays collapsed by default (even when nothing is signed in locally).
    #expect(!labels.contains("OpenAI API key"))
    state.agentAccounts = [.codex: .signedOut, .claude: .missing, .antigravity: .timedOut]
    labels = await spoken(.agent, state).map(\.label)
    #expect(labels.contains("Copy invite link"))
    #expect(!labels.contains("OpenAI API key"))
    // Detected Claude shows Connect (real MCP install), never "Add Anthropic key".
    state.agentAccounts = [.codex: .missing, .claude: .signedIn, .antigravity: .missing]
    labels = await spoken(.agent, state).map(\.label)
    #expect(labels.contains("Connect Claude"))
    #expect(!labels.contains("Add Anthropic key"))

    // Verify HarnessMCPInstaller writes & verifies real on-disk MCP configs across all major harnesses.
    let tmpHome = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-mcp-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmpHome) }
    try FileManager.default.createDirectory(at: tmpHome, withIntermediateDirectories: true)
    let ids = ["claude-code", "codex", "antigravity", "t3-code", "cursor", "opencode", "windsurf"]
    for id in ids {
        #expect(!HarnessMCPInstaller.isConnected(harnessID: id, home: tmpHome.path))
    }
    let outcomes = HarnessMCPInstaller.connectAll(
        harnessIDs: ids,
        home: tmpHome.path,
        commandOverride: ("/usr/bin/python3", ["-I", "-m", "xdive.cli", "mcp"])
    )
    #expect(outcomes.allSatisfy { $0.connected })
    for id in ids {
        #expect(HarnessMCPInstaller.isConnected(harnessID: id, home: tmpHome.path))
    }
}

@MainActor
@Test func finalOnboardingStepIsCalmWithoutRetiredClutter() async {
    let state = onboardingState()
    let entries = await spoken(.practice, state)
    let labels = entries.map(\.label)

    #expect(labels.contains("You're ready."))
    #expect(labels.contains { $0.contains("Press Escape twice anytime to stop") })
    #expect(labels.contains { $0.contains("asks before sending, deleting, or paying") })
    #expect(labels.contains("Done"))
    #expect(labels.contains("Back"))

    // Retired 8-widget sensory-overload clutter must never reappear on the finish screen.
    for forbidden in ["Try it safely", "Show me", "Run again", "Typing Jev",
                      "Mode: Background", "Mode: Guide", "Open xdive at login",
                      "Remember my recent tasks", "on your screen", "to open xdive from any app"] {
        #expect(!labels.contains { $0.contains(forbidden) }, "Unexpected legacy clutter on finish step: \(forbidden)")
    }
}
