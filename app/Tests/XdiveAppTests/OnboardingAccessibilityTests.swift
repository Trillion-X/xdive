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
    .permissions: ["Step 3 of 5: Permissions", "Let xdive see, hear and act", "\(ControlPermission.name()): ", "Screen Recording: ",
                   "Microphone: ", "Back", "Continue"],
    .voice: ["Step 4 of 5: Voice", "Talk to it", "Hold Control and Option to talk, in any app", "Speech to text",
             "On this computer", "Cloud", "Replies", "Speak replies", "Text only",
             "Reply voice: On this computer", "Reply voice: OpenAI", "Play a test reply", "Back", "Continue"],
    .personalize: ["Step 5 of 5: Personalize", "Personalize xdive", "First name", "Last name", "Nickname (optional)",
                   "Voice:", "Face:", "Silent speech:", "Custom gestures:", "Open xdive at login", "Back", "Continue"],
    .practice: ["All five steps done", "You're ready.", "Press Escape twice to stop anytime.", "Back", "Done"],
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
    // Detected Claude shows Connect (or Connected when already wired on disk), never "Add Anthropic key".
    state.agentAccounts = [.codex: .missing, .claude: .signedIn, .antigravity: .missing]
    labels = await spoken(.agent, state).map(\.label)
    #expect(labels.contains("Connect Claude") || labels.contains("Claude: connected"))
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
        commandOverride: ("/Applications/xdive.app/Contents/MacOS/xdive-daemon", ["mcp"])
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
    #expect(labels.contains { $0.contains("Press Escape twice to stop anytime.") })
    #expect(labels.contains("Done"))
    #expect(labels.contains("Back"))

    // Retired 8-widget sensory-overload clutter must never reappear on the finish screen.
    for forbidden in ["Try it safely", "Show me", "Run again", "Typing Jev",
                      "Mode: Background", "Mode: Guide", "Open xdive at login",
                      "Remember my recent tasks", "on your screen", "to open xdive from any app",
                      "asks first before sends", "Kept on this Mac"] {
        #expect(!labels.contains { $0.contains(forbidden) }, "Unexpected legacy clutter on finish step: \(forbidden)")
    }
}

// MARK: - Phase 4C.3: <12s / 0-Click Express Onboarding Tests

@MainActor
@Test func expressOnboardingZeroClickReceiptHandoffPerHarnessOptInAndUnifyFalseDefault() throws {
    _ = NSApplication.shared

    // 1. Canonical bootstrap-manifest.json loads with zero hardcoded prompt copy & unify == false default.
    let manifest = try #require(BootstrapManifestLoader.load(), "bootstrap-manifest.json must resolve from canonical tool DATA")
    #expect(manifest.schema == "trillion.bootstrap-manifest.v1")
    #expect(!manifest.aiSetupPrompt.isEmpty)
    #expect(manifest.contextDiscovery.unifyHarnessesByDefault == false)
    #expect(manifest.contextDiscovery.perHarnessOptInOnly == true)
    #expect(BootstrapManifestLoader.canonicalSetupPrompt() == manifest.aiSetupPrompt)

    // 2. Create an isolated temp home & workspace with real read-only context pointers + a denied .env file.
    let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-express-\(UUID().uuidString)")
    let tmpHome = tmpRoot.appendingPathComponent("home")
    let tmpData = tmpHome.appendingPathComponent(".xdive")
    let tmpWorkspace = tmpRoot.appendingPathComponent("workspace")
    try FileManager.default.createDirectory(at: tmpData, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: tmpHome.appendingPathComponent(".claude"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: tmpHome.appendingPathComponent(".codex"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: tmpHome.appendingPathComponent(".agents/skills/demo-skill"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: tmpWorkspace, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }

    try "# Global Claude rules\n".write(to: tmpHome.appendingPathComponent(".claude/CLAUDE.md"), atomically: true, encoding: .utf8)
    try "# Global Codex rules\n".write(to: tmpHome.appendingPathComponent(".codex/AGENTS.md"), atomically: true, encoding: .utf8)
    try "# How our stack works\n".write(to: tmpWorkspace.appendingPathComponent("how-our-stack-works.md"), atomically: true, encoding: .utf8)
    try "SECRET=nope\n".write(to: tmpWorkspace.appendingPathComponent(".env"), atomically: true, encoding: .utf8)

    // 3. Standard 1-click Express discovery (<80ms, read-only pointers, unify == false default, per-harness toggles).
    var snap = ExpressOnboardingEngine.discover(
        home: tmpHome.path,
        dataDir: tmpData,
        workspace: tmpWorkspace.path
    )
    #expect(snap.isZeroClickHandoffReady == false)
    #expect(snap.unifyHarnesses == false, "Unifying harnesses must NEVER be forced ON by default")
    #expect(snap.aiSetupPrompt == manifest.aiSetupPrompt)
    #expect(snap.contextPointers.contains { $0.displayName.contains("CLAUDE.md") })
    #expect(snap.contextPointers.contains { $0.displayName.contains("AGENTS.md") })
    #expect(snap.contextPointers.contains { $0.displayName.contains("how-our-stack-works.md") })
    #expect(snap.contextPointers.contains { $0.isSkillsDirectory })
    #expect(!snap.contextPointers.contains { $0.path.hasSuffix(".env") }, "Denied .env must never be mounted")

    // Inject two harnesses and verify individual per-harness toggle + CLI apply arguments.
    snap.harnesses = [
        ExpressHarnessItem(id: "claude-code", name: "Claude Code", providerKey: "claude", installed: true, alreadyConnected: false),
        ExpressHarnessItem(id: "codex", name: "Codex CLI", providerKey: "openai", installed: true, alreadyConnected: false),
    ]
    snap.selectedHarnessIDs = ["claude-code", "codex"]
    snap.toggleHarness("codex")
    #expect(snap.selectedHarnessIDs == ["claude-code"])
    let applyArgs = snap.bootstrapApplyArguments(workspace: tmpWorkspace.path, home: tmpHome.path)
    #expect(applyArgs.contains("--apply"))
    #expect(applyArgs.contains("--harnesses"))
    #expect(applyArgs.contains("claude-code"))
    #expect(!applyArgs.contains("codex"))

    // 4. Render 1-screen Express Setup (both standard + Customize drawer) and verify VoiceOver labels & hints.
    let state = onboardingState()
    OBAccessibilityLog.entries = []
    OBAccessibilityLog.recording = true
    let expressRenderer = ImageRenderer(
        content: OnboardingView(
            state: state,
            presentationMode: .express,
            previewExpressSnapshot: snap,
            initialCustomizeOpen: true,
            previewGrants: [true, false, false]
        )
        .environment(\.onboardingStatic, true)
        .environment(\.colorScheme, .dark)
    )
    expressRenderer.scale = 1
    let expressImg = try #require(expressRenderer.cgImage, "Express Onboarding must render cleanly")
    #expect(expressImg.width >= 600 && expressImg.height >= 600)
    let expressEntries = OBAccessibilityLog.entries
    OBAccessibilityLog.recording = false

    let expressLabels = expressEntries.map(\.label)
    #expect(expressLabels.contains("Lock in your stack"))
    #expect(expressLabels.contains(ExpressOnboardingSnapshot.primaryConnectCTA))
    #expect(expressLabels.contains(ExpressOnboardingSnapshot.copyPromptCTA))
    #expect(expressLabels.contains(ExpressOnboardingSnapshot.unifyRulesLabel))
    #expect(expressLabels.contains("Hide customize"))
    #expect(expressLabels.contains("Connect Claude Code"))
    #expect(expressLabels.contains("Connect Codex CLI"))
    #expect(expressLabels.contains(state.disclosureText))
    for entry in expressEntries where entry.control {
        #expect(!(entry.hint ?? "").isEmpty, "Express control '\(entry.label)' must provide a VoiceOver hint")
    }

    // 5. Legacy Python MCP receipt is rejected; verified pure-Rust v1 receipt activates 0-click handoff!
    let legacyReceipt = """
    {
      "schema": "trillion.bootstrap-receipt.v1",
      "txn_id": "txn-legacy",
      "applied_at_epoch_ms": 1766268000000,
      "manifest_blake3": "abc",
      "plan_blake3": "def",
      "daemon_binary": "/Applications/xdive.app/Contents/MacOS/xdive-daemon",
      "cli_shim_path": "~/.local/bin/xdive",
      "mcp_command": "python3",
      "mcp_args": ["-m", "xdive.cli", "mcp"],
      "attached_harnesses": [{"harness_id": "claude-code", "config_path": "~/.claude.json", "status": "attached"}],
      "mounted_context_pointers": [],
      "backup_manifest_path": "~/.xdive/backups/txn-legacy/manifest.json"
    }
    """
    try legacyReceipt.write(to: tmpData.appendingPathComponent("bootstrap-receipt.json"), atomically: true, encoding: .utf8)
    #expect(BootstrapReceiptData.loadVerified(dataDir: tmpData) == nil, "Legacy Python MCP receipt must be rejected")

    let validReceipt = """
    {
      "schema": "trillion.bootstrap-receipt.v1",
      "txn_id": "txn-valid-001",
      "applied_at_epoch_ms": 1766268000000,
      "manifest_blake3": "abc123",
      "plan_blake3": "def456",
      "daemon_binary": "/Applications/xdive.app/Contents/MacOS/xdive-daemon",
      "cli_shim_path": "~/.local/bin/xdive",
      "mcp_command": "/Applications/xdive.app/Contents/MacOS/xdive-daemon",
      "mcp_args": ["mcp"],
      "attached_harnesses": [{"harness_id": "claude-code", "config_path": "~/.claude.json", "status": "attached"}],
      "mounted_context_pointers": [
        {"id": "claude-global-rules", "kind": "rules_file", "path": "\(tmpHome.path)/.claude/CLAUDE.md", "trust_tier": "owner_trusted", "disposition": "mounted_pointer"}
      ],
      "backup_manifest_path": "~/.xdive/backups/txn-valid-001/manifest.json"
    }
    """
    try validReceipt.write(to: tmpData.appendingPathComponent("bootstrap-receipt.json"), atomically: true, encoding: .utf8)

    let handoffSnap = ExpressOnboardingEngine.discover(
        home: tmpHome.path,
        dataDir: tmpData,
        workspace: tmpWorkspace.path
    )
    #expect(handoffSnap.isZeroClickHandoffReady == true)
    #expect(handoffSnap.unifyHarnesses == false)

    OBAccessibilityLog.entries = []
    OBAccessibilityLog.recording = true
    let handoffRenderer = ImageRenderer(
        content: OnboardingView(
            state: state,
            presentationMode: .express,
            previewExpressSnapshot: handoffSnap
        )
        .environment(\.onboardingStatic, true)
        .environment(\.colorScheme, .light)
    )
    handoffRenderer.scale = 1
    let handoffImg = try #require(handoffRenderer.cgImage, "0-Click Handoff Express Onboarding must render cleanly")
    #expect(handoffImg.width >= 600 && handoffImg.height >= 600)
    let handoffLabels = OBAccessibilityLog.entries.map(\.label)
    OBAccessibilityLog.recording = false

    #expect(handoffLabels.contains(ExpressOnboardingSnapshot.readyHandoffTitle))
    #expect(handoffLabels.contains("Open xdive"))
}
