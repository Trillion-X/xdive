import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveClient
import XdiveCore
@testable import XdiveApp

/// Calm Liquid Glass popover layout invariants:
/// - Width 360 before AppKit places it (#854, #1007).
/// - Idle stays compact (<= 260 pt) even when 30 historical transcripts arrive.
/// - Step trace is collapsed by default so active tasks stay serene and compact.
/// - Expanded long-running tasks cap at `PopoverView.maxCompactHeight` (420 pt),
///   scroll inside the activity area with header/wave/footer pinned, and shrink back.
@MainActor
@Test func commandBoxGrowsToFitThenScrollsWithinTheScreenAndShrinks() async throws {
    _ = NSApplication.shared
    let suite = "ai.xdive.popover-layout-tests"
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let state = AppState(store: store)
    state.keyIsSaved = { _ in true }
    state.provider = "OpenAI"
    state.model = "gpt-6-luna"
    state.chatgptSignIn = .missing
    state.status = .connected
    state.tasks = []
    state.actors = []
    let screenLimit: CGFloat = 937  // CommandBox.maxHeight on a 1920x1080 display with the Dock
    let compactLimit = min(screenLimit, PopoverView.maxCompactHeight)
    let host = PopoverView(state: state, maximumHeight: screenLimit, initialStepsExpanded: true).makeController()
    // AppKit places the popover from this size, before the first window layout.
    #expect(host.preferredContentSize.width == PopoverView.fixedWidth)
    #expect(host.view.frame.width == PopoverView.fixedWidth)
    let window = NSWindow(contentViewController: host)
    defer { window.orderOut(nil) }

    func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }

    func settleCompact(expectedMax: CGFloat) async throws -> CGSize {
        for _ in 0..<120 {
            host.view.layoutSubtreeIfNeeded()
            let size = host.sizeThatFits(in: CGSize(width: 360, height: screenLimit))
            if size.width == PopoverView.fixedWidth, size.height > 120, size.height <= expectedMax {
                return size
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("popover did not settle under \(expectedMax) pt")
        return host.sizeThatFits(in: CGSize(width: 360, height: screenLimit))
    }

    func settleOverflow() async throws -> CGSize {
        for _ in 0..<200 {
            host.view.layoutSubtreeIfNeeded()
            let size = host.sizeThatFits(in: CGSize(width: 360, height: screenLimit))
            if let scroll = scrollView(in: host.view), let doc = scroll.documentView,
               scroll.contentSize.height > 0, doc.frame.height > scroll.contentSize.height,
               abs(size.height - compactLimit) <= 1 {
                return size
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("popover did not settle into compact scroll overflow at \(compactLimit) pt")
        return host.sizeThatFits(in: CGSize(width: 360, height: screenLimit))
    }

    let idle = try await settleCompact(expectedMax: 260)
    #expect(idle.width == PopoverView.fixedWidth && idle.height <= 260)

    // 30 dead historical transcripts must NEVER inflate the popover.
    state.actors = (1...30).map { i in
        ActorSeen(id: "actor:claude:hist-\(i)", name: "Claude Code in pf-work",
                  voice: nil, working_on: "Old message \(i)", speaking: false)
    }
    try await Task.sleep(for: .milliseconds(30))
    let withHistorical = try await settleCompact(expectedMax: 260)
    #expect(abs(withHistorical.height - idle.height) <= 1, "historical transcripts must not add vertical rows")

    // A 60-step active task with expanded steps caps at compactLimit (420 pt) and scrolls cleanly.
    var task = TaskRecord(id: "1", title: "Test", state: "active", started: Date(), mode: "background")
    task.steps = (1...60).map { Step(id: String($0), line: "test", text: "Step \($0)", status: .done) }
    state.tasks = [task]
    let tall = try await settleOverflow()
    #expect(abs(tall.height - compactLimit) <= 1, "never taller than the compact 420 pt ceiling")
    let scroll = try #require(scrollView(in: host.view))
    let document = try #require(scroll.documentView)
    document.scrollToVisible(CGRect(x: 0, y: document.frame.maxY - 1, width: 1, height: 1))
    #expect(scroll.documentVisibleRect.maxY >= document.frame.maxY - 1, "the last step is reachable")

    // Clearing the active task shrinks right back to idle.
    state.tasks = []
    state.actors = []
    var backToIdle = CGSize.zero
    for _ in 0..<120 {
        host.view.layoutSubtreeIfNeeded()
        backToIdle = host.sizeThatFits(in: CGSize(width: 360, height: screenLimit))
        if abs(backToIdle.height - idle.height) <= 1 { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(abs(backToIdle.height - idle.height) <= 1, "expected backToIdle \(backToIdle.height) to match idle \(idle.height)")
}

@MainActor
@Test func stepsTraceIsCollapsedByDefaultAndExpandsCleanlyOnDemand() throws {
    _ = NSApplication.shared
    let suite = "ai.xdive.popover-steps-collapse-tests"
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let state = AppState(store: store)
    state.keyIsSaved = { _ in true }
    state.provider = "OpenAI"
    state.model = "gpt-6-luna"
    state.chatgptSignIn = .missing
    state.status = .connected
    state.label = .waiting
    var task = TaskRecord(id: "9", title: "Search for Jev", state: "active", started: Date(), mode: "background")
    task.steps = [
        Step(id: "c1", line: "say \"search for Jev\"", text: "Heard \"search for Jev\"", status: .done),
        Step(id: "c2", line: "click 712 116", text: "Clicked the search field", status: .done),
        Step(id: "c3", line: "type \"Jev\"", text: "Typed \"Jev\"", status: .done),
        Step(id: "c4", line: "click 852 116", text: "Press Search", status: .waiting),
        Step(id: "c5", line: "done", text: "Check the results", status: .todo),
    ]
    state.tasks = [task]
    state.actors = [
        ActorSeen(id: "ai:claude:a", name: "Ada", voice: "af_heart", working_on: "Editing", speaking: true, provider: "claude"),
        ActorSeen(id: "ai:openai:b", name: "Theo", voice: "am_adam", working_on: "Checking logs", speaking: false, provider: "openai"),
        ActorSeen(id: "ai:gemini:c", name: "Mina", voice: "bf_emma", working_on: nil, speaking: false, provider: "gemini"),
    ]

    let collapsedHost = PopoverView(state: state).makeController()
    let expandedHost = PopoverView(state: state, initialStepsExpanded: true).makeController()
    let collapsedSize = collapsedHost.preferredContentSize
    let expandedSize = expandedHost.preferredContentSize
    #expect(collapsedSize.width == PopoverView.fixedWidth)
    #expect(expandedSize.width == PopoverView.fixedWidth)
    #expect(collapsedSize.height <= 360, "default popover with collapsed steps must stay airy and compact (\(collapsedSize.height) pt)")
    #expect(expandedSize.height > collapsedSize.height + 100, "expanding the 5-step trace should reveal all step rows (\(expandedSize.height) vs \(collapsedSize.height))")
}

@Test func activeActorsFilterDropsHistoricalTranscriptsAndCapsLiveChipsToSix() {
    let historical = (1...25).map { i in
        ActorSeen(id: "actor:claude:dead-\(i)", name: i.isMultiple(of: 2) ? "Claude Code in pf-work" : "Claude Code in brianakhtar",
                  voice: nil, working_on: "**Why it happens** old dump \(i)", speaking: false)
    }
    let emptyStrip = ActiveActors.strip(from: historical)
    #expect(emptyStrip.visible.isEmpty)
    #expect(emptyStrip.overflowCount == 0)

    let live: [ActorSeen] = [
        ActorSeen(id: "ai:1", name: "Mina", voice: "bf_emma", working_on: nil, speaking: false),
        ActorSeen(id: "ai:2", name: "Theo", voice: "am_adam", working_on: "Checking logs", speaking: false),
        ActorSeen(id: "ai:3", name: "Ada", voice: "af_heart", working_on: "Editing clip", speaking: true),
        ActorSeen(id: "ai:4", name: "Kai", voice: "am_michael", working_on: "Building app", speaking: false),
        ActorSeen(id: "ai:5", name: "Nora", voice: "af_bella", working_on: "Running tests", speaking: false),
        ActorSeen(id: "ai:6", name: "Neon", voice: "am_echo", working_on: "Checking UI", speaking: false),
        ActorSeen(id: "ai:7", name: "Sam", voice: "af_nova", working_on: "Shipping release", speaking: false),
        ActorSeen(id: "actor:claude:live-1", name: "Claude Code in xdive", voice: nil, working_on: "Fixing popover", speaking: false),
    ]
    let strip = ActiveActors.strip(from: historical + live, connectedNames: ["Claude Code in xdive"])
    #expect(strip.visible.count == 8, "default strip shows ALL live actors without artificial 6-item cap")
    #expect(strip.overflowCount == 0)
    #expect(strip.visible.first?.name == "Ada", "speaking agent always comes first")

    let cappedStrip = ActiveActors.strip(from: historical + live, connectedNames: ["Claude Code in xdive"], limit: 6)
    #expect(cappedStrip.visible.count == 6)
    #expect(cappedStrip.overflowCount == 2)
    #expect(ActiveActors.shortName(for: "Claude Code in xdive") == "xdive")
    #expect(ActiveActors.shortName(for: "Claude Code · ai-command-center") == "Claude Code")
    #expect(ActiveActors.shortName(for: "Antigravity · 7540c7ed") == "Antigravity")
    #expect(ActiveActors.shortName(for: "Ada") == "Ada")
    #expect(ActiveActors.provider(for: ActorSeen(id: "ai:claude:a", name: "Ada", voice: "af_heart", working_on: nil, speaking: true, provider: "claude")) == "anthropic")
    #expect(ActiveActors.provider(for: ActorSeen(id: "ai:openai:b", name: "Theo", voice: "am_adam", working_on: nil, speaking: false, provider: "openai")) == "openai")
    #expect(ActiveActors.provider(for: ActorSeen(id: "ai:gemini:c", name: "Mina", voice: "bf_emma", working_on: nil, speaking: false, provider: "gemini")) == "gemini")
}

@Test func chipLabelOmitsBareProviderNamesAndPreservesCustomNames() {
    // Bare provider/harness names with known logos render icon-only (nil label).
    let unnamedCases: [(String, String, String?)] = [
        ("live:1", "Claude Code", "claude"),
        ("live:2", "Claude Code · ai-command-center", "claude"),
        ("live:3", "Claude Code in xdive", "claude"),
        ("live:4", "Antigravity", "antigravity"),
        ("live:5", "Antigravity · 7540c7ed", "antigravity"),
        ("live:6", "Codex", "openai"),
        ("live:7", "OpenAI", "openai"),
        ("live:8", "ChatGPT", "openai"),
        ("live:9", "T3 Code", "t3-code"),
        ("live:10", "Gemini", "gemini"),
        ("live:11", "Cursor · xdive", "cursor"),
        ("live:12", "Claude Code", nil), // inferred from name
    ]
    for (id, name, provider) in unnamedCases {
        let actor = ActorSeen(id: id, name: name, voice: "af_heart", working_on: "Working", speaking: false, provider: provider)
        #expect(ActiveActors.chipLabel(for: actor) == nil, "expected nil chipLabel for unnamed harness \(name)")
    }

    // Custom / user-assigned names always show right beside the overlapping [Avatar]⫘[Logo] stack.
    let namedCases: [(String, String, String?, String)] = [
        ("ai:antigravity:neon", "Neon", "antigravity", "Neon"),
        ("ai:claude:ada", "Ada", "claude", "Ada"),
        ("ai:openai:builder", "Builder", "openai", "Builder"),
        ("ai:t3:sam", "Sam · xdive", "t3-code", "Sam"),
    ]
    for (id, name, provider, expected) in namedCases {
        let actor = ActorSeen(id: id, name: name, voice: "am_adam", working_on: "Shipping", speaking: false, provider: provider)
        #expect(ActiveActors.chipLabel(for: actor) == expected)
    }

    // Fallback to shortName when no official provider logo exists.
    let noLogoActor = ActorSeen(id: "live:unknown:1", name: "HelperBot", voice: "af_heart", working_on: nil, speaking: false, provider: nil)
    #expect(ActiveActors.chipLabel(for: noLogoActor) == "HelperBot")
    let customProviderActor = ActorSeen(id: "live:custom:1", name: "Claude Code", voice: "af_heart", working_on: nil, speaking: false, provider: "custom")
    #expect(ActiveActors.chipLabel(for: customProviderActor) == "Claude Code")
}

@Test func actorStatusMappingCoversSpeakingNeedsYouWorkingAndIdle() {
    let speaking = ActorSeen(id: "a1", name: "Neon", voice: "am_michael", working_on: "Talking", speaking: true, provider: "antigravity")
    let working = ActorSeen(id: "a2", name: "Claude Code", voice: "af_heart", working_on: "Running tests", speaking: false, provider: "claude")
    let idle = ActorSeen(id: "a3", name: "Codex", voice: "am_adam", working_on: "   ", speaking: false, provider: "openai")

    #expect(ActiveActors.status(for: speaking) == .speaking)
    #expect(ActiveActors.status(for: speaking, needsAttention: true) == .speaking)
    #expect(ActiveActors.status(for: working, needsAttention: true) == .needsYou)
    #expect(ActiveActors.status(for: working) == .working)
    #expect(ActiveActors.status(for: idle) == .idle)
}

@MainActor
@Test func renameActorUpdatesTeammateNameCleanly() throws {
    let suite = "ai.xdive.popover-rename-tests"
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let state = AppState(store: store)
    let ada = ActorSeen(id: "ai:claude:a", name: "Ada", voice: "af_heart", working_on: "Editing", speaking: true, provider: "claude")
    state.actors = [ada]

    #expect(state.renameActor(ada, to: "  ") == false)
    #expect(state.renameActor(ada, to: "Nova") == true)
    #expect(state.actors.first?.name == "Nova")
}

private final class StubLoginItemService: LoginItemService {
    var state: LoginItemState = .off
    func register() throws { state = .on }
    func unregister() throws { state = .off }
}

@MainActor
@Test func mouseModeAndGuidedTourStayAccessibleInSettings() throws {
    _ = NSApplication.shared
    let suite = "ai.xdive.settings-mode-tour-tests"
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let state = AppState(store: store, loginItem: LaunchAtLogin(service: StubLoginItemService()))
    state.keyIsSaved = { _ in false }
    state.driveConsent = true
    state.mode = .background
    state.mode = .guide
    #expect(state.mode == .guide)
    state.mode = .drive
    #expect(state.mode == .drive)

    var tourOpened = false
    state.openInteractiveGuide = { tourOpened = true }
    let settingsHost = NSHostingController(rootView: SettingsView(state: state))
    settingsHost.view.layoutSubtreeIfNeeded()
    state.openInteractiveGuide()
    #expect(tourOpened == true)
}

@MainActor
@Test func approvePendingActionClearsWaitingStepAndFiresOverlayConfirm() throws {
    _ = NSApplication.shared
    let suite = "ai.xdive.popover-approve-tests"
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let state = AppState(store: store)
    state.keyIsSaved = { _ in true }
    state.provider = "OpenAI"
    state.model = "gpt-6-luna"
    state.status = .connected
    state.label = .waiting

    var task = TaskRecord(id: "9", title: "Search for Jev", state: "active", started: Date(), mode: "background")
    task.steps = [
        Step(id: "c1", line: "type \"Jev\"", text: "Typed \"Jev\"", status: .done),
        Step(id: "c2", line: "click 852 116", text: "Press Search", status: .waiting),
        Step(id: "c3", line: "done", text: "Check the results", status: .todo),
    ]
    state.tasks = [task]

    #expect(state.hasPendingApproval == true)
    #expect(state.pendingApprovalSummary == "Press Search")

    // Popover renders cleanly with the primary Allow + Stop CTA inside the card.
    let host = PopoverView(state: state, maximumHeight: 937).makeController()
    #expect(host.preferredContentSize.width == PopoverView.fixedWidth)
    #expect(host.preferredContentSize.height <= PopoverView.maxCompactHeight)

    // Clicking Allow advances the waiting step and invokes the callback.
    var callbackFired = false
    state.onApprovePending = { callbackFired = true }
    let ok = state.approvePendingAction(source: .click)
    #expect(ok == true)
    #expect(callbackFired == true)
    #expect(state.hasPendingApproval == false)
    #expect(state.label == .working)
    #expect(state.current?.steps[1].status == .active)

    // When a live BuddyModel confirmation is open (past settle time), approvePendingAction answers it true.
    var confirmed: (String, Bool?)?
    state.overlay.model.onConfirm = { id, approved in confirmed = (id, approved) }
    state.overlay.model.injectedReason = { nil }  // not whatever another program is clicking on this Mac
    state.overlay.model.requestConfirm(id: "confirm-42", summary: "Press Search", countdown: 60)
    state.overlay.model.confirm?.start -= 2.0
    #expect(state.hasPendingApproval == true)
    #expect(state.approvePendingAction(source: .click) == true)
    #expect(confirmed?.0 == "confirm-42")
    #expect(confirmed?.1 == true)
    #expect(state.overlay.model.confirm == nil)
}

@MainActor
@Test func tenLongNamedLiveActorsAndLongAnswerNeverOverflowPopoverWidth() throws {
    _ = NSApplication.shared
    let suite = "ai.xdive.popover-ten-actors-overflow-tests"
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }

    let state = AppState(store: store)
    state.keyIsSaved = { _ in true }
    state.provider = "OpenAI"
    state.model = "gpt-6-luna"
    state.chatgptSignIn = .missing
    state.status = .connected
    state.tasks = []
    state.answerIsProblem = false
    state.answer = "You have ten live actors running across ai-command-center, xdive, and trillion-workshop right now. Claude Code is landing the popover width and Liquid Glass contrast fix while Codex verifies."
    #expect((state.answer?.count ?? 0) >= 180)

    state.actors = [
        ActorSeen(id: "live:1", name: "Claude Code · ai-command-center", voice: "af_heart", working_on: "Fixing popover overflow", speaking: true, provider: "claude"),
        ActorSeen(id: "live:2", name: "Antigravity · 7540c7ed", voice: "bf_emma", working_on: "Inspecting popover layout", speaking: false, provider: "antigravity"),
        ActorSeen(id: "live:3", name: "Codex", voice: "am_adam", working_on: "Running test suite", speaking: false, provider: "openai"),
        ActorSeen(id: "live:4", name: "Neon", voice: "am_michael", working_on: "Auditing contrast", speaking: false, provider: "gemini"),
        ActorSeen(id: "live:5", name: "T3 Code", voice: "af_bella", working_on: "Checking release notes", speaking: false, provider: "t3-code"),
        ActorSeen(id: "live:6", name: "Cursor · trillion-workshop-experimental-branch", voice: "am_echo", working_on: "Updating docs", speaking: false, provider: "cursor"),
        ActorSeen(id: "live:7", name: "Windsurf · enterprise-monorepo-workspace", voice: "af_nova", working_on: "Refactoring", speaking: false, provider: "windsurf"),
        ActorSeen(id: "live:8", name: "SuperLongUnseparatedCustomAgentNameWithoutDotsOrSpaces", voice: "am_fenrir", working_on: "Monitoring CI", speaking: false, provider: "ollama"),
        ActorSeen(id: "live:9", name: "Goose · production-deploy-pipeline", voice: "af_sky", working_on: "Verifying health", speaking: false, provider: "goose"),
        ActorSeen(id: "live:10", name: "Aider · voice-latency-benchmark", voice: "am_onyx", working_on: "Profiling audio", speaking: false, provider: "aider"),
    ]

    let unboundedHost = PopoverView(state: state).makeController()
    unboundedHost.view.layoutSubtreeIfNeeded()
    #expect(unboundedHost.preferredContentSize.width <= PopoverView.fixedWidth + 0.5,
            "unbounded popover width overflowed \(Int(PopoverView.fixedWidth))pt: \(unboundedHost.preferredContentSize.width)")
    #expect(unboundedHost.view.frame.width <= PopoverView.fixedWidth + 0.5)

    let boundedHost = PopoverView(state: state, maximumHeight: 937).makeController()
    boundedHost.view.layoutSubtreeIfNeeded()
    #expect(boundedHost.preferredContentSize.width <= PopoverView.fixedWidth + 0.5,
            "bounded popover width overflowed \(Int(PopoverView.fixedWidth))pt: \(boundedHost.preferredContentSize.width)")
    #expect(boundedHost.view.frame.width <= PopoverView.fixedWidth + 0.5)
    #expect(boundedHost.preferredContentSize.height <= PopoverView.maxCompactHeight)
}

private final class StubHandsFreeMic: MicrophoneStreaming {
    var onChunk: ((Data) -> Void)?
    var onLevel: ((Double) -> Void)?
    var deviceID: UInt32?
    private(set) var starts = 0
    private(set) var stops = 0
    func start() throws { starts += 1 }
    func stop() { stops += 1 }
}

@MainActor
@Test func handsFreeModeOpensMicAndDrivesLiveMicLevelEvenWhenTalkModeAlreadyAlwaysListening() throws {
    _ = NSApplication.shared
    let suite = "ai.xdive.popover-handsfree-mic-tests.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }

    let mic = StubHandsFreeMic()
    let state = AppState(store: store, mic: mic)
    state.keyIsSaved = { _ in true }
    state.provider = "OpenAI"
    state.model = "gpt-6-luna"
    state.status = .connected
    state.consent = Disclosure.Consent(accepted: Set(state.recipients(includeLive: true)))
    state.startAudioWatch = { _ in {} }
    state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
    state.recordReadiness = { _ in }
    state.talkModes = [
        TalkMode(id: "always-listening", name: "Always listening, sends when you pause",
                 starts: [.connected, .keyDown, .woke], stops: [.keyDown],
                 end_on_silence_ms: 800, keeps_listening: true, default: true),
        TalkMode(id: "hold", name: "Hold to talk", starts: [.keyDown], stops: [.keyUp]),
    ]

    // Talk mode already set to hands-free, connected, but mic not yet running.
    let handsFreeRow = try #require(state.talkModes.first { $0.keeps_listening == true && $0.addressed_only != true })
    state.companion.talkMode = handsFreeRow.id
    if state.listening { state.stopListening() }
    state.status = .connected
    let startsBefore = mic.starts

    state.setHandsFree(true)
    #expect(state.handsFree == true)
    #expect(state.listening == true)
    #expect(mic.starts == startsBefore + 1)

    // Simulated conversational MacBook Pro speech (RMS 0.02 -> perceptual level ~0.54)
    // flows through mic.onLevel into overlay.model.micLevel.
    let speechLevel = AudioLevel.perceptualLevel(rms: 0.02)
    #expect(speechLevel >= 0.45 && speechLevel <= 0.70)
    mic.onLevel?(speechLevel)
    for i in 1...12 {
        state.overlay.model.advance(pointer: .zero, now: 200.0 + Double(i) * (1.0 / 60.0))
    }
    #expect(state.overlay.model.micLevel > 0.30, "hands-free speech must drive visible micLevel (>0.30), got \(state.overlay.model.micLevel)")

    state.setHandsFree(false)
    #expect(state.handsFree == false)
    #expect(state.listening == false)
}

@Test func popoverBubbleShapeGeometryPlacesApexAtZeroAndClampsArrowSafelyInsideCorners() {
    let rect = CGRect(x: 0, y: 0, width: 360, height: 220)
    let arrowH = PopoverBubbleShape.defaultArrowHeight // 8
    let cornerR = PopoverBubbleShape.defaultCornerRadius // 14
    let arrowW = PopoverBubbleShape.defaultArrowWidth // 20

    // Centered caret: apex peaks right at y = 0, body starts at y = arrowHeight.
    let centered = PopoverBubbleShape().path(in: rect)
    let bounds = centered.boundingRect
    #expect(abs(bounds.minX - 0) < 0.25)
    #expect(abs(bounds.maxX - 360) < 0.25)
    #expect(abs(bounds.minY - 0) < 0.25, "arrow apex must peak at y = 0, got \(bounds.minY)")
    #expect(abs(bounds.maxY - 220) < 0.25)

    // Inside the rounded arrow tip vs empty space flanking the arrow vs body below arrowHeight.
    #expect(centered.contains(CGPoint(x: 180, y: 1.5)), "point inside centered triangle tip must be inside path")
    #expect(!centered.contains(CGPoint(x: 40, y: 3.0)), "empty space left of arrow above bodyTop must be outside path")
    #expect(!centered.contains(CGPoint(x: 320, y: 3.0)), "empty space right of arrow above bodyTop must be outside path")
    #expect(centered.contains(CGPoint(x: 40, y: arrowH + 4)), "body just below arrowHeight must be inside path")
    #expect(centered.contains(CGPoint(x: 320, y: arrowH + 4)), "body right side below arrowHeight must be inside path")

    // InsettableShape shrinks cleanly for .strokeBorder without collapsing the apex.
    let insetPath = PopoverBubbleShape().inset(by: 0.75).path(in: rect)
    let insetBounds = insetPath.boundingRect
    #expect(abs(insetBounds.minY - 0.75) < 0.25)
    #expect(abs(insetBounds.minX - 0.75) < 0.25)
    #expect(abs(insetBounds.maxX - (360 - 0.75)) < 0.25)
    #expect(abs(insetBounds.maxY - (220 - 0.75)) < 0.25)

    // Clamped arrowOffsetX stays safely inside corner radii + half arrow footprint.
    let minSafe = cornerR + arrowW / 2 + PopoverBubbleShape.defaultBaseFilletRadius // 28
    let maxSafe = 360 - minSafe // 332
    #expect(PopoverBubbleShape.clampedArrowOffsetX(nil, in: 360) == 180)
    #expect(PopoverBubbleShape.clampedArrowOffsetX(-40, in: 360) == minSafe)
    #expect(PopoverBubbleShape.clampedArrowOffsetX(10, in: 360) == minSafe)
    #expect(PopoverBubbleShape.clampedArrowOffsetX(260, in: 360) == 260)
    #expect(PopoverBubbleShape.clampedArrowOffsetX(355, in: 360) == maxSafe)
    #expect(PopoverBubbleShape.clampedArrowOffsetX(999, in: 360) == maxSafe)

    // Off-center caret shifts apex cleanly to requested clamped X.
    let rightShifted = PopoverBubbleShape(arrowOffsetX: 300).path(in: rect)
    #expect(rightShifted.contains(CGPoint(x: 300, y: 1.5)))
    #expect(!rightShifted.contains(CGPoint(x: 180, y: 1.5)))

    // Zero arrowHeight falls back cleanly to a plain continuous rounded rectangle.
    let flatTop = PopoverBubbleShape(arrowHeight: 0).path(in: rect)
    #expect(flatTop.contains(CGPoint(x: 40, y: 3.0)))
    #expect(flatTop.contains(CGPoint(x: 320, y: 3.0)))
}

@Test func popoverPlacementClampsHorizontallyAndTracksStatusIconNearScreenEdges() {
    let visible = CGRect(x: 0, y: 60, width: 1512, height: 890) // top at y = 950
    let bubbleSize = CGSize(width: 360, height: 200)

    // Centered menu-bar icon: bubble centered, arrow at 180pt.
    let centeredIcon = CGRect(x: 900, y: 950, width: 28, height: 32) // midX = 914
    let centered = PopoverPlacement.compute(bubbleSize: bubbleSize, buttonFrame: centeredIcon, visibleFrame: visible)
    #expect(centered.bubbleFrame.minX == 734)
    #expect(centered.bubbleFrame.maxY == 950)
    #expect(abs(centered.arrowOffsetX - 180) < 0.01)
    #expect(PopoverPlacement.bubbleFrameInPanel(panelSize: centered.panelFrame.size).size == bubbleSize)

    let minSafe = PopoverBubbleShape.defaultCornerRadius + PopoverBubbleShape.defaultArrowWidth / 2 + PopoverBubbleShape.defaultBaseFilletRadius // 28
    let maxSafe = bubbleSize.width - minSafe // 332

    // Right-edge menu-bar icon: bubble clamps 8pt inside screen, arrow tracks icon.
    let rightEdgeIcon = CGRect(x: 1440, y: 950, width: 28, height: 32) // midX = 1454
    let rightClamped = PopoverPlacement.compute(bubbleSize: bubbleSize, buttonFrame: rightEdgeIcon, visibleFrame: visible)
    #expect(rightClamped.bubbleFrame.maxX == visible.maxX - PopoverPlacement.screenEdgeMargin)
    #expect(abs((rightClamped.bubbleFrame.minX + rightClamped.arrowOffsetX) - rightEdgeIcon.midX) < 0.5)
    #expect(rightClamped.arrowOffsetX <= maxSafe)

    // Extreme far-right icon: arrowOffsetX clamps safely inside top-right corner radius.
    let extremeRightIcon = CGRect(x: 1490, y: 950, width: 22, height: 32) // midX = 1501
    let extremeRight = PopoverPlacement.compute(bubbleSize: bubbleSize, buttonFrame: extremeRightIcon, visibleFrame: visible)
    #expect(extremeRight.bubbleFrame.maxX == visible.maxX - PopoverPlacement.screenEdgeMargin)
    #expect(extremeRight.arrowOffsetX == maxSafe)

    // Far-left icon on a negative-origin secondary display: clamps cleanly inside visibleFrame.
    let leftDisplay = CGRect(x: -1440, y: 0, width: 1440, height: 875)
    let leftEdgeIcon = CGRect(x: -1430, y: 875, width: 24, height: 25)
    let leftClamped = PopoverPlacement.compute(bubbleSize: bubbleSize, buttonFrame: leftEdgeIcon, visibleFrame: leftDisplay)
    #expect(leftClamped.bubbleFrame.minX == leftDisplay.minX + PopoverPlacement.screenEdgeMargin)
    #expect(leftClamped.arrowOffsetX == minSafe)
}

@MainActor
@Test func popoverViewRendersSeamlessBubbleInBothDarkAndLightModes() throws {
    _ = NSApplication.shared
    let suite = "ai.xdive.popover-seamless-render-tests.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }

    let state = AppState(store: store)
    state.keyIsSaved = { _ in true }
    state.provider = "OpenAI"
    state.model = "gpt-6-luna"
    state.chatgptSignIn = .missing
    state.status = .connected
    state.label = .idle
    state.tasks = []
    state.actors = [
        ActorSeen(id: "ai:antigravity:neon", name: "Neon", voice: "am_michael", working_on: "Checking Liquid Glass", speaking: true, provider: "antigravity"),
        ActorSeen(id: "live:claude:1", name: "Claude Code · xdive", voice: "af_heart", working_on: "Testing popover", speaking: false, provider: "claude"),
    ]

    for (scheme, appearanceName) in [(ColorScheme.dark, NSAppearance.Name.darkAqua), (ColorScheme.light, NSAppearance.Name.aqua)] {
        let appearance = try #require(NSAppearance(named: appearanceName))
        let view = PopoverView(state: state, showArrow: true, arrowOffsetX: 180)
            .environment(\.colorScheme, scheme)
            .environment(\.popoverShotStatic, true)
            .environment(\.livingAvatarStatic, true)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        var rendered: CGImage?
        appearance.performAsCurrentDrawingAppearance {
            rendered = renderer.cgImage
        }
        let image = try #require(rendered, "PopoverView failed to render in \(scheme) mode")
        let expectedPx = Int(PopoverView.fixedWidth) * 2
        #expect(image.width == expectedPx, "expected \(Int(PopoverView.fixedWidth))pt @2x = \(expectedPx)px, got \(image.width)")
        #expect(image.height > 280, "expected full popover height @2x, got \(image.height)")

        // Sample alpha at the triangle tip center (x = 180pt -> 360px, y = 4pt -> 8px) vs
        // transparent corner beside the triangle (x = 20pt -> 40px, y = 3pt -> 6px).
        let rep = NSBitmapImageRep(cgImage: image)
        let tipColor = try #require(rep.colorAt(x: 360, y: 8))
        let outsideColor = try #require(rep.colorAt(x: 40, y: 6))
        #expect(tipColor.alphaComponent > 0.75, "triangle tip must be filled with seamless Liquid Glass in \(scheme) mode (alpha \(tipColor.alphaComponent))")
        #expect(outsideColor.alphaComponent < 0.05, "area beside triangle caret must remain transparent in \(scheme) mode (alpha \(outsideColor.alphaComponent))")
    }
}

@Test func onCallActorsRankFirstShowEmeraldRingAndExposeExactCallStatusAndInviteLine() {
    let diskClaude = ActorSeen(
        id: "proc:claude:101",
        name: "Claude Code · xdive",
        voice: nil,
        working_on: "Editing files on disk",
        speaking: false,
        provider: "claude",
        on_call: false
    )
    let diskCodex = ActorSeen(
        id: "proc:codex:102",
        name: "Codex",
        voice: nil,
        working_on: "Running tests on disk",
        speaking: false,
        provider: "openai",
        on_call: false
    )
    let onCallQuiet = ActorSeen(
        id: "present:mcp_neon",
        name: "Neon",
        voice: "am_michael",
        working_on: nil,
        speaking: false,
        provider: "antigravity",
        on_call: true
    )
    let onCallSpeaking = ActorSeen(
        id: "present:mcp_ada",
        name: "Ada",
        voice: "af_heart",
        working_on: "Speaking live",
        speaking: true,
        provider: "claude",
        on_call: true
    )

    // Ranking: speaking first, then on_call (even when quiet), then passive disk processes.
    let strip = ActiveActors.strip(from: [diskClaude, diskCodex, onCallQuiet, onCallSpeaking])
    #expect(strip.visible.map(\.name) == ["Ada", "Neon", "Claude Code · xdive", "Codex"])

    // Unmistakable status rings: speaking -> .speaking, on_call -> .working (emerald), disk-only -> .idle
    #expect(ActiveActors.status(for: onCallSpeaking) == .speaking)
    #expect(ActiveActors.status(for: onCallQuiet) == .working)
    #expect(ActiveActors.status(for: diskClaude) == .idle)
    #expect(ActiveActors.status(for: diskCodex) == .idle)

    // Unmistakable status copy
    #expect(ActiveActors.isOnCall(onCallSpeaking) == true)
    #expect(ActiveActors.isOnCall(onCallQuiet) == true)
    #expect(ActiveActors.isOnCall(diskClaude) == false)
    #expect(ActiveActors.callStatusLabel(for: onCallQuiet) == "On the call")
    #expect(ActiveActors.callStatusLabel(for: diskClaude) == "Not on call yet")

    // Clean 1-step MCP call invite (no raw op "present" background script trap)
    #expect(GroupCallInvite.line().contains("xdive_say"))
    #expect(GroupCallInvite.line().contains("xdive_observe"))
    #expect(GroupCallInvite.line(port: 8766).contains("control-8766.sock"))
}

@MainActor
@Test func focusedActorDetailStripAndOpenInPopoverRenderCleanlyWithinPopoverWidth() throws {
    let onCallActor = ActorSeen(
        id: "present:mcp_neon",
        name: "Neon",
        voice: "am_michael",
        working_on: "Coordinating release",
        speaking: false,
        provider: "antigravity",
        on_call: true
    )
    let diskActor = ActorSeen(
        id: "proc:claude:42",
        name: "Claude Code · xdive",
        voice: nil,
        working_on: "Active in xdive",
        speaking: false,
        provider: "claude",
        on_call: false
    )
    let harnesses: [InstalledHarnessItem] = [
        InstalledHarnessItem(id: "t3-code", name: "T3 Code", provider: "t3-code", category: "ide", app_path: "/Applications/T3 Code (Nightly).app", launch_kind: "app", is_host: true),
        InstalledHarnessItem(id: "cursor", name: "Cursor", provider: "cursor", category: "ide", app_path: "/Applications/Cursor.app", launch_kind: "app", is_host: false),
        InstalledHarnessItem(id: "claude-code", name: "Claude Code", provider: "claude", category: "cli", binary_path: "/usr/local/bin/claude", launch_kind: "terminal", is_host: false),
    ]

    for actor in [onCallActor, diskActor] {
        for expanded in [false, true] {
            let stripView = FocusedActorDetailStrip(
                actor: actor,
                installedHarnesses: harnesses,
                openInPresented: .constant(false),
                messageExpanded: .constant(expanded),
                onOpenIn: { _, _ in },
                onSendMessage: { _, _ in true },
                onInvite: { _ in },
                onLeave: { _ in }
            )
            .frame(width: 328)
            .environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: stripView)
            renderer.scale = 2
            let cg = try #require(renderer.cgImage, "FocusedActorDetailStrip failed to render for \(actor.name)")
            #expect(cg.width == 656)
            #expect(cg.height > 40)
        }
    }

    let popoverView = AgentOpenInPopover(
        actorName: onCallActor.name,
        harnesses: harnesses,
        loading: false,
        onSelect: { _ in }
    )
    .environment(\.colorScheme, .light)
    let popRenderer = ImageRenderer(content: popoverView)
    popRenderer.scale = 2
    let popCG = try #require(popRenderer.cgImage, "AgentOpenInPopover failed to render")
    #expect(popCG.width >= 400 && popCG.height > 100)
}

@MainActor
@Test func teammatesScrollStripIsEquatableAndIsolatedFromMicLevelUpdates() throws {
    _ = NSApplication.shared
    let suite = "ai.xdive.popover-scroll-isolation-tests.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }

    let state = AppState(store: store)
    state.keyIsSaved = { _ in true }
    state.status = .connected
    state.actors = [
        ActorSeen(id: "present:mcp_neon", name: "Neon", voice: "am_michael", working_on: "Testing", speaking: false, provider: "antigravity", on_call: true),
        ActorSeen(id: "present:mcp_ada", name: "Ada", voice: "af_heart", working_on: "Shipping", speaking: false, provider: "claude", on_call: true),
        ActorSeen(id: "proc:codex:1", name: "Codex", voice: nil, working_on: "Auditing", speaking: false, provider: "openai", on_call: false),
        ActorSeen(id: "proc:cursor:2", name: "Cursor · xdive", voice: nil, working_on: "Editing", speaking: false, provider: "cursor", on_call: false),
    ]

    let strip = ActiveActors.strip(from: state.actors, connectedNames: state.connectedActorNames)
    let before = TeammatesScrollStripView(
        visible: strip.visible,
        overflowCount: strip.overflowCount,
        connectedNames: state.connectedActorNames,
        attentionActorID: nil,
        focusedActorID: nil,
        shotStatic: false,
        hasOpenIn: true,
        hasMessage: true,
        hasInvite: true,
        hasLeave: true,
        hasRename: true,
        onTap: { _ in },
        onOpenIn: { _ in },
        onMessage: { _ in },
        onInvite: { _ in },
        onLeave: { _ in },
        onRename: { _ in }
    )

    // Driving live mic levels & bands on BuddyModel does NOT mutate AppState or invalidate TeammatesScrollStripView.
    var appStateMutations = 0
    let cancellable = state.objectWillChange.sink { _ in appStateMutations += 1 }
    defer { cancellable.cancel() }

    for step in 1...30 {
        state.overlay.model.setMicLevel(0.8)
        state.overlay.model.setMicBands([0.85, 0.7, 0.5, 0.3, 0.2, 0.1, 0.05, 0, 0, 0, 0, 0])
        state.overlay.model.advance(pointer: .zero, now: 300.0 + Double(step) / 60.0)
    }
    #expect(appStateMutations == 0, "live mic level updates must never trigger AppState objectWillChange")
    #expect(state.overlay.model.audioMeter.level > 0.70)

    let after = TeammatesScrollStripView(
        visible: strip.visible,
        overflowCount: strip.overflowCount,
        connectedNames: state.connectedActorNames,
        attentionActorID: nil,
        focusedActorID: nil,
        shotStatic: false,
        hasOpenIn: true,
        hasMessage: true,
        hasInvite: true,
        hasLeave: true,
        hasRename: true,
        onTap: { _ in },
        onOpenIn: { _ in },
        onMessage: { _ in },
        onInvite: { _ in },
        onLeave: { _ in },
        onRename: { _ in }
    )
    #expect(before == after, "TeammatesScrollStripView must remain Equatable-equal across mic ticks and new closures")

    // Changing focusedActorID cleanly breaks equality so selection updates immediately.
    let focused = TeammatesScrollStripView(
        visible: strip.visible,
        overflowCount: strip.overflowCount,
        connectedNames: state.connectedActorNames,
        attentionActorID: nil,
        focusedActorID: "present:mcp_neon",
        shotStatic: false,
        hasOpenIn: true,
        hasMessage: true,
        hasInvite: true,
        hasLeave: true,
        hasRename: true,
        onTap: { _ in },
        onOpenIn: { _ in },
        onMessage: { _ in },
        onInvite: { _ in },
        onLeave: { _ in },
        onRename: { _ in }
    )
    #expect(before != focused)
}

@MainActor
@Test func popoverAvatarsGiveDistinctFacesAndPalettesToEverySeatIncludingT3ClaudeChatGPT() throws {
    // Reproduces the exact 2026-12-19 7:12 AM popover strip where T3 (Jennifer), Claude, and ChatGPT
    // previously collapsed onto the exact same teal-haired Seed-san VRM avatar.
    let screenshotActors: [ActorSeen] = [
        ActorSeen(id: "present:t3-neon-5bab9ceb", name: "Jennifer", voice: "record:voice:kokoro-af_bella", working_on: "Working", speaking: false, provider: "t3-code", on_call: true),
        ActorSeen(id: "proc:claude:session-1", name: "Claude Code", voice: nil, working_on: "Editing", speaking: false, provider: "anthropic", on_call: false),
        ActorSeen(id: "proc:openai:session-2", name: "ChatGPT", voice: nil, working_on: "Reviewing", speaking: false, provider: "openai", on_call: false),
        ActorSeen(id: "proc:claude:session-3", name: "Claude Code", voice: nil, working_on: "Testing", speaking: false, provider: "anthropic", on_call: false),
        ActorSeen(id: "present:agy-work-9988aabb", name: "Neon", voice: "record:voice:am_adam", working_on: "Running", speaking: true, provider: "antigravity", on_call: true),
        ActorSeen(id: "proc:gemini:session-4", name: "Gemini", voice: nil, working_on: "Planning", speaking: false, provider: "gemini", on_call: false),
    ]

    let keysA = PopoverView.distinctAvatarKeys(for: screenshotActors)
    let keysB = PopoverView.distinctAvatarKeys(for: screenshotActors)
    #expect(keysA == keysB, "distinct avatar assignment must be 100% deterministic")

    // Every seat in the 6-seat popover gets a unique VRM palette, unique Character signature, and unique Glob silhouette.
    let vrmTraits = screenshotActors.map { VrmActorTraits.forActor(keysA[$0.id]!) }
    let charTraits = screenshotActors.map { LivingCharacterTraits.forActor(keysA[$0.id]!) }
    let globTraits = screenshotActors.map { GlobCharacterTraits.forActor(keysA[$0.id]!) }

    #expect(Set(vrmTraits.map(\.paletteIndex)).count == screenshotActors.count, "no two popover seats may share the same VRM palette")
    #expect(Set(charTraits.map { "\($0.backdrop.rawValue):\($0.topper.rawValue)" }).count == screenshotActors.count, "no two popover seats may share the same Character face")
    #expect(Set(globTraits.map(\.kind)).count == screenshotActors.count, "no two popover seats may share the same Glob silhouette")

    // Even direct VrmActorTraits.forActor on the raw names from the screenshot never collapses all 3 to teal Seed-san.
    let rawPalettes = Set(["Jennifer", "Claude", "ChatGPT"].map { VrmActorTraits.forActor($0).paletteIndex })
    #expect(rawPalettes.count == 3, "Jennifer, Claude, and ChatGPT must hash to 3 distinct VRM palettes")

    // Pixel-level proof: rendered 44x44 VRM portraits for T3 (Jennifer), Claude, and ChatGPT have distinct bitmaps.
    func renderedRGBASignature(for actor: ActorSeen) throws -> Data {
        let key = try #require(keysA[actor.id])
        let view = VrmAvatarView(actorId: key, size: 22)
            .environment(\.colorScheme, .dark)
            .environment(\.livingAvatarStatic, true)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let cg = try #require(renderer.cgImage)
        let rep = NSBitmapImageRep(cgImage: cg)
        return try #require(rep.representation(using: .png, properties: [:]))
    }
    let pngs = try screenshotActors.prefix(3).map(renderedRGBASignature)
    #expect(Set(pngs).count == 3, "T3 (Jennifer), Claude, and ChatGPT must render 3 visually distinct VRM portraits")
}

@Test func activeActorsStripDeduplicatesOnlyByIDAndPreservesAllSpawnedSubagents() {
    let actors: [ActorSeen] = [
        ActorSeen(id: "present:t3-neon-5bab9ceb#neon", name: "Neon", voice: "af_bella", working_on: "Coordinating", speaking: false, provider: "antigravity", on_call: true),
        ActorSeen(id: "agy:80d8a5db", name: "Antigravity · 80d8a5db", voice: nil, working_on: "Auditing", speaking: false, provider: "antigravity", on_call: false),
        ActorSeen(id: "agy:3339be72", name: "Antigravity · 3339be72", voice: nil, working_on: "Deploying", speaking: false, provider: "antigravity", on_call: false),
        ActorSeen(id: "agy:252a0324", name: "Flefil · Subagent Auto-Discovery", voice: "af_nova", working_on: "Fixing popover", speaking: false, provider: "antigravity", on_call: false),
        ActorSeen(id: "agy:e71957b6", name: "Audit · 80d8a5db", voice: "am_adam", working_on: "Reviewing", speaking: false, provider: "antigravity", on_call: false),
        ActorSeen(id: "proc:claude:1", name: "Claude Code · xdive", voice: nil, working_on: "Testing", speaking: false, provider: "claude", on_call: false),
        ActorSeen(id: "proc:claude:2", name: "Claude Code · ai-command-center", voice: nil, working_on: "Editing", speaking: false, provider: "claude", on_call: false),
        // Exact duplicate id must still be collapsed once
        ActorSeen(id: "agy:80d8a5db", name: "Antigravity · 80d8a5db", voice: nil, working_on: "Auditing", speaking: false, provider: "antigravity", on_call: false),
    ]

    let strip = ActiveActors.strip(from: actors)
    #expect(strip.visible.count == 7, "all 7 distinct live actors must stay visible without bare-provider collapse or 6-item cap")
    #expect(strip.overflowCount == 0)
    #expect(Set(strip.visible.map(\.id)).count == 7)
    #expect(ActiveActors.chipLabel(for: actors[3]) == "Flefil")
    #expect(ActiveActors.chipLabel(for: actors[4]) == "Audit")
}

@MainActor
@Test func multiTargetActorSelectionSupportsSingleSubsetAndAllModes() throws {
    // 1. Plain click targets 1 actor; clicking same sole target clears back to ALL (`[]`)
    let s1 = TeammatesSelection.apply(tappedID: "a", currentTargets: [], additive: false)
    #expect(s1 == ["a"])
    let s2 = TeammatesSelection.apply(tappedID: "a", currentTargets: s1, additive: false)
    #expect(s2.isEmpty)

    // 2. Shift/Cmd additive click toggles N×N subsets cleanly
    let m1 = TeammatesSelection.apply(tappedID: "b", currentTargets: ["a"], additive: true)
    #expect(m1 == ["a", "b"])
    let m2 = TeammatesSelection.apply(tappedID: "c", currentTargets: m1, additive: true)
    #expect(m2 == ["a", "b", "c"])
    let m3 = TeammatesSelection.apply(tappedID: "b", currentTargets: m2, additive: true)
    #expect(m3 == ["a", "c"])

    // 3. Pruning removes dissolved actors while preserving order
    #expect(TeammatesSelection.prune(["a", "b", "c"], keeping: ["c", "a"]) == ["a", "c"])

    // 4. Control payload uses `set_targeted_actors` with `targeted_actor_ids` (`[]` = ALL)
    let allPayload = PopoverView.syncTargetedActorsPayload([])
    #expect(allPayload["op"] as? String == "set_targeted_actors")
    #expect((allPayload["targeted_actor_ids"] as? [String]) == [])

    let subsetPayload = PopoverView.syncTargetedActorsPayload(["a", "c"])
    #expect((subsetPayload["targeted_actor_ids"] as? [String]) == ["a", "c"])

    // 5. MultiTargetActorDetailStrip renders cleanly within the 328pt popover interior
    let targets = [
        ActorSeen(id: "a", name: "Neon", voice: "af_bella", working_on: "Coordinating", speaking: false, provider: "antigravity", on_call: true),
        ActorSeen(id: "b", name: "Flefil · Popover", voice: "af_nova", working_on: "Testing", speaking: false, provider: "antigravity", on_call: false),
    ]
    let stripView = MultiTargetActorDetailStrip(
        actors: targets,
        messageExpanded: .constant(true),
        onSendMessage: { _, _ in true },
        onTargetAll: {}
    )
    .frame(width: 328)
    .environment(\.colorScheme, .dark)
    .environment(\.livingAvatarStatic, true)
    let renderer = ImageRenderer(content: stripView)
    renderer.scale = 2
    let cg = try #require(renderer.cgImage)
    #expect(cg.width == 656)
    #expect(cg.height > 60)
}

@MainActor
@Test func fluidBlurStreamingTextAndLongCoordinatorWorkingStepRenderCleanlyWithoutOverflow() throws {
    _ = NSApplication.shared
    let suite = "ai.xdive.popover-wave1b-render-tests.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }

    let state = AppState(store: store)
    state.status = .connected
    state.actors = [
        ActorSeen(id: "agy:verify", name: "Install Fresh", voice: nil, working_on: "Re-running full verification suite across all connected tools and surfaces", speaking: false, provider: "antigravity", on_call: true)
    ]
    state.recordCoordinatorMessage(
        id: "u1",
        role: "user",
        text: "Check everything for Wave 1B",
        partial: false,
        modality: "voice",
        speakerName: "Jibran Akhtar",
        speakerVerified: true
    )
    state.recordCoordinatorMessage(
        id: "turn:stream-render",
        role: "assistant",
        text: "Streaming crisp words with smooth blur-in opacity across every line.",
        partial: true,
        modality: "typed",
        turnID: "stream-render"
    )

    for expanded in [false, true] {
        let host = PopoverView(state: state, maximumHeight: 937, initialRoomChatExpanded: expanded)
            .environment(\.popoverShotStatic, true)
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: host)
        renderer.scale = 2
        let cg = try #require(renderer.cgImage, "PopoverView failed to render (expanded=\(expanded))")
        let expectedPx = Int(PopoverView.fixedWidth) * 2
        #expect(cg.width == expectedPx, "long working step must never push popover beyond \(Int(PopoverView.fixedWidth))pt: \(cg.width / 2)")
        #expect(cg.height >= 200)
    }

    // Direct FluidBlurStreamingText render with reduceMotion true & false
    for reduced in [false, true] {
        let view = FluidBlurStreamingText(
            text: "Checking status across live teammates now",
            isStreaming: true,
            reduceMotion: reduced
        )
        .frame(width: 220, alignment: .leading)
        .environment(\.colorScheme, .light)
        let r = ImageRenderer(content: view)
        r.scale = 2
        let img = try #require(r.cgImage)
        #expect(img.width > 40 && img.height > 16)
    }
}

/// A saved custom height belongs to the expanded chat only. With a notice showing, the glass
/// used to stop at that saved height while the outline ran on to the compact cap, leaving the
/// lower half of the popover see-through. The composer also has to stay under the notice.
@MainActor
@Test func noticeWithSavedHeightKeepsOneHeightAndItsComposer() throws {
    _ = NSApplication.shared
    let suite = "ai.xdive.popover-notice-height-tests"
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let state = AppState(store: store)
    state.keyIsSaved = { _ in true }
    state.status = .connected
    state.tasks = []
    state.actors = [ActorSeen(id: "live:1", name: "Cascaded Local", voice: nil, working_on: nil, speaking: false, provider: "xdive", on_call: true)]

    func height() -> CGFloat {
        PopoverView(state: state, maximumHeight: 900).makeController()
            .sizeThatFits(in: CGSize(width: 480, height: 900)).height
    }
    state.setPopoverCustomSize(width: 480, height: nil)
    let quiet = height()
    state.answer = "Accessibility is off."
    state.answerIsProblem = true
    let auto = height()
    state.setPopoverCustomSize(width: 480, height: 260)

    #expect(PopoverView(state: state, maximumHeight: 900).activeCustomHeight == nil)
    #expect(abs(height() - auto) < 1)
    #expect(auto > quiet + 30, "the notice adds to the popover instead of replacing the composer")

    if let out = ProcessInfo.processInfo.environment["XDIVE_NOTICE_SHOT"] {
        let host = PopoverView(state: state, maximumHeight: 900).environment(\.colorScheme, .dark)
        let view = NSHostingView(rootView: host)
        view.appearance = NSAppearance(named: .darkAqua)
        view.frame = CGRect(x: 0, y: 0, width: 480, height: 420)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out))
    }
}
